"""The memory soak (T13, `aaa soak`). The hour itself is not run here: rows made up for the verdict, and some seconds
of the real game for the counters. Neither says anything about an hour on a GPU."""

from __future__ import annotations

import json
import shutil
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import cli, process, soak
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
MB = 1024 * 1024
GPU = "NVIDIA GeForce RTX 3080"
STEADY = {
    "static_bytes": 200 * MB,
    "process_bytes": 500 * MB,
    "video_bytes": 800 * MB,
    "texture_bytes": 300 * MB,
    "tiles": 28,
    "objects": 16000,
    "nodes": 7000,
    "resources": 340,
    "orphans": 0,
}


def _rows(minutes: float = 66.0, *, ended: bool = True, machine: dict[str, Any] | None = None, **change: Any) -> list:
    """A soak of a lap a minute. ``change`` maps a quantity to its value at minute m; the first five minutes, the
    warm-up, always climb from a tenth lower, and between checkpoints memory is a fifth higher."""
    about = {"gpu": GPU, "adapter": "discrete", "headless": False, "renderer": "forward_plus", "size": [1920, 1080]}
    about |= {
        "driver": "vulkan",
        "gpu_api": "1.4.312",
        "engine": "4.7.2",
        "cpu": "AMD Ryzen 9 5900X, 24 threads",
        "os": "Linux 24.04",
    } | (machine or {})
    rows: list[dict[str, Any]] = [{"kind": "machine", "t": 1.0, **about}]
    for minute in range(1, int(minutes) + 1):
        now = {key: change[key](minute) if key in change else value for key, value in STEADY.items()}
        if minute < 5:
            now = {key: value and round(value * (0.9 + 0.02 * minute)) for key, value in now.items()}
        for kind, t, share in (("sample", minute * 60.0 - 30.0, 1.2), ("checkpoint", minute * 60.0, 1.0)):
            row = {key: value and round(value * share) for key, value in now.items()}
            peaks = {f"{key}_peak_bytes": row[f"{key}_bytes"] for key in ("static", "video", "texture")}
            rows.append({"kind": kind, "t": t, "cycle": minute, "reloads": minute // 4, **row, **peaks})
    return [*rows, {"kind": "end", "t": minutes * 60.0}] if ended else rows


def _failed(report: dict[str, Any]) -> list[str]:
    return [line["name"] for line in report["lines"] if line["status"] == "fail"]


def test_a_steady_hour_on_a_gpu_passes_whatever_the_warm_up_did(tmp_path: Path) -> None:
    rows = _rows()
    report = soak.analyse(rows, soak.SoakConfig())
    assert report["status"] == "pass" and report["gaps"] == [] and report["measured_minutes"] == 61.0
    ram = report["lines"][0]
    assert (ram["start"], ram["end"], ram["peak"]) == (200 * MB, 200 * MB, 240 * MB)
    assert ram["growth_percent"] == ram["trend_percent"] == 0
    text = soak.render_text(report)
    assert text.startswith("SOAK: PASS\n") and "240.0 MB" in text
    assert soak.plot(rows, report, tmp_path / "soak.png").stat().st_size > 1000


@pytest.mark.parametrize("name", [name for name in STEADY if name != "orphans"])
def test_each_quantity_fails_on_its_own_slow_leak(name: str) -> None:
    leak = {name: lambda minute: STEADY[name] * (1 + 0.013 * minute / 60)}
    # Small counts move in whole steps: a tile more in 28 is over the limit already.
    if name == "tiles":
        leak = {name: lambda minute: 28 + minute // 25}
    report = soak.analyse(_rows(**leak), soak.SoakConfig())
    assert report["status"] == "fail" and _failed(report) == [name]


def test_a_peak_between_two_samples_counts() -> None:
    rows = _rows()
    rows[40]["video_peak_bytes"] = 2000 * MB
    video = next(line for line in soak.analyse(rows, soak.SoakConfig())["lines"] if line["name"] == "video_bytes")
    assert video["peak"] == 2000 * MB and video["status"] == "pass"


def test_growth_within_the_limit_passes() -> None:
    report = soak.analyse(_rows(static_bytes=lambda m: 200 * MB * (1 + 0.008 * m / 60)), soak.SoakConfig())
    assert report["status"] == "pass" and 0.5 < report["lines"][0]["growth_percent"] < 0.8


def test_the_trend_sees_a_leak_that_the_last_laps_hide() -> None:
    def climbs_then_drops(minute: int) -> float:
        return 200 * MB * (1.0 if minute > 63 else 1 + 0.02 * minute / 60)

    report = soak.analyse(_rows(static_bytes=climbs_then_drops), soak.SoakConfig())
    assert report["lines"][0]["growth_percent"] < 1 < report["lines"][0]["trend_percent"]
    assert report["status"] == "fail"


def test_one_odd_lap_is_not_a_leak() -> None:
    report = soak.analyse(_rows(static_bytes=lambda m: 200 * MB * (1.3 if m == 40 else 1.0)), soak.SoakConfig())
    assert report["status"] == "pass" and report["lines"][0]["peak"] > 300 * MB


def test_orphan_nodes_out_of_nothing_fail() -> None:
    report = soak.analyse(_rows(orphans=lambda minute: minute // 10), soak.SoakConfig())
    assert _failed(report) == ["orphans"] and report["lines"][-1]["growth_percent"] is None
    json.dumps(report, allow_nan=False)


@pytest.mark.parametrize(
    ("rows", "config", "reason"),
    [
        (_rows(30), soak.SoakConfig(), "of 60 minutes"),
        (_rows(machine={"gpu": "llvmpipe", "adapter": "cpu"}), soak.SoakConfig(), "software renderer"),
        (_rows(machine={"size": [1152, 648]}), soak.SoakConfig(), "drawn at 1152x648"),
        (_rows(), soak.SoakConfig(scene=soak.Scene(cells=8)), "fixed scene"),
        (_rows(machine={"gpu": "", "headless": True}, video_bytes=lambda _: 0), soak.SoakConfig(), "headless"),
    ],
)
def test_a_steady_soak_that_is_not_the_one_asked_for_never_passes(
    rows: list, config: soak.SoakConfig, reason: str
) -> None:
    report = soak.analyse(rows, config)
    assert report["status"] == "cannot_tell" and reason in " ".join(report["gaps"])


def test_a_counter_that_did_not_count_is_no_pass() -> None:
    release = soak.analyse(_rows(static_bytes=lambda _: 0), soak.SoakConfig())
    assert release["status"] == "cannot_tell" and "release build" in release["lines"][0]["note"]
    windows = soak.analyse(_rows(process_bytes=lambda _: None, machine={"os": "Windows 11"}), soak.SoakConfig())
    assert windows["status"] == "pass" and windows["lines"][1]["status"] == "not_checked"
    assert "not checked" in soak.render_text(windows)


@pytest.mark.parametrize("value", [None, float("nan"), float("inf"), -1, "12", True])
@pytest.mark.parametrize("names", [(name,) for name in STEADY] + [tuple(STEADY)])
def test_a_missing_or_broken_counter_never_passes(tmp_path: Path, names: tuple[str, ...], value: Any) -> None:
    rows = _rows()
    for row in rows[1:-1]:
        row.update(dict.fromkeys(names, value))
    report = soak.analyse(rows, soak.SoakConfig())
    assert report["status"] == "cannot_tell" and report["gaps"] == []
    assert {line["name"] for line in report["lines"] if line["status"] == "cannot_tell"} == set(names)
    json.dumps(report, allow_nan=False)
    assert "did not record it" in soak.render_text(report)
    assert soak.plot(rows, report, tmp_path / "soak.png").is_file()


def test_counters_left_out_of_the_rows_never_pass() -> None:
    rows = [{key: value for key, value in row.items() if key not in STEADY} for row in _rows()]
    report = soak.analyse(rows, soak.SoakConfig())
    assert report["status"] == "cannot_tell" and {line["status"] for line in report["lines"]} == {"cannot_tell"}
    once = _rows()
    del once[60]["nodes"]
    assert soak.analyse(once, soak.SoakConfig())["status"] == "cannot_tell", "one checkpoint is enough"


@pytest.mark.parametrize(
    "machine", [{"gpu": ""}, {"gpu": None}, {"gpu": "Unknown GPU"}, {"gpu": "none"}, {"gpu": " "}, {"headless": None}]
)
def test_a_gpu_that_was_not_named_never_passes(machine: dict[str, Any]) -> None:
    report = soak.analyse(_rows(machine=machine), soak.SoakConfig())
    assert report["status"] == "cannot_tell" and report["gaps"] == ["the game did not say which GPU drew it"]


@pytest.mark.parametrize(
    ("machine", "reason"),
    [
        ({"gpu": "llvmpipe (LLVM 20.1.2, 256 bits)"}, "software renderer"),  # though it calls itself discrete
        ({"gpu": "SwiftShader Device (Subzero)"}, "software renderer"),
        ({"gpu": "Microsoft Basic Render Driver", "driver": "d3d12", "os": "Windows 11"}, "software renderer"),
        ({"adapter": "cpu"}, "software renderer"),
        ({"adapter": "virtual"}, "type is virtual"),
        ({"adapter": "other"}, "type is other"),
        ({"adapter": None}, "type is None"),
        ({"renderer": "gl_compatibility", "driver": "opengl3"}, "gl_compatibility on opengl3"),
        ({"renderer": "unknown"}, "drawn by unknown"),
        ({"driver": "dummy"}, "on dummy"),
        ({"gpu_api": ""}, "API unknown"),
        ({"os": "unknown"}, "not a system"),
        ({"os": None}, "not a system"),
        ({"os": "Linuxish 1"}, "not a system"),
        ({"engine": "unknown"}, "did not say its engine"),
        ({"cpu": ""}, "did not say its cpu"),
    ],
)
def test_a_machine_that_is_not_proven_real_never_passes(machine: dict[str, Any], reason: str) -> None:
    report = soak.analyse(_rows(machine=machine), soak.SoakConfig())
    assert report["status"] == "cannot_tell" and len(report["gaps"]) == 1 and reason in report["gaps"][0]


@pytest.mark.parametrize(
    "field", ["gpu", "adapter", "headless", "renderer", "driver", "gpu_api", "os", "engine", "cpu"]
)
def test_each_field_of_the_machine_is_needed(field: str) -> None:
    rows = _rows()
    del rows[0][field]
    assert soak.analyse(rows, soak.SoakConfig())["status"] == "cannot_tell"


@pytest.mark.parametrize("system", ["Linux 24.04", "unknown", "", None, "FreeBSD 14", "Windowsish"])
def test_process_memory_may_only_be_missing_where_it_cannot_be_read(system: Any) -> None:
    report = soak.analyse(_rows(process_bytes=lambda _: None, machine={"os": system}), soak.SoakConfig())
    assert report["status"] == "cannot_tell" and report["lines"][1]["status"] == "cannot_tell"


def test_a_machine_row_that_says_nothing_never_passes() -> None:
    rows = _rows()
    rows[0] = {"kind": "machine", "t": 1.0}
    report = soak.analyse(rows, soak.SoakConfig())
    assert report["status"] == "cannot_tell" and "unknown" in soak.render_text(report)


@pytest.mark.parametrize("time", [None, float("nan"), "60", 10.0])
def test_times_that_are_no_clock_are_refused(time: Any) -> None:
    rows = _rows()
    rows[50]["t"] = time
    with pytest.raises(AaaError) as refused:
        soak.analyse(rows, soak.SoakConfig())
    assert refused.value.code == "bad_samples"


def test_an_hour_with_a_hole_in_it_never_passes() -> None:
    rows = [row for row in _rows() if not 1200 < row["t"] < 1500]
    report = soak.analyse(rows, soak.SoakConfig())
    assert report["status"] == "cannot_tell" and "nothing was sampled for 300 s" in report["gaps"][0]


def test_a_peak_that_was_not_recorded_is_not_within_the_budget(tmp_path: Path) -> None:
    file = tmp_path / "budget.toml"
    file.write_text(BUDGET.format(ram=250), encoding="utf-8")
    rows = _rows()
    rows[30]["video_peak_bytes"] = None
    report = soak.analyse(rows, soak.SoakConfig(), budget=file)
    assert report["status"] == "cannot_tell"
    assert [line["status"] for line in report["budget_lines"]] == ["pass", "cannot_tell"]


def test_an_aborted_soak_fails_with_what_it_measured() -> None:
    aborted = {"code": "script_failed", "message": "hung", "errors": ["ERROR: seeded"], "log": "godot.log"}
    report = soak.analyse(_rows(ended=False), soak.SoakConfig(), aborted=aborted)
    assert report["status"] == "fail" and _failed(report) == [] and report["checkpoints_measured"] == 62
    text = soak.render_text(report)
    assert "ABORTED   hung" in text and "ERROR: seeded" in text and "godot.log" in text
    assert soak.analyse(_rows(ended=False), soak.SoakConfig())["aborted"]["code"] == "soak_failed"
    with pytest.raises(AaaError) as nothing:
        soak.analyse([], soak.SoakConfig())
    assert nothing.value.code == "soak_failed"


def test_only_a_cut_last_row_is_forgiven(tmp_path: Path) -> None:
    file = tmp_path / "samples.jsonl"
    assert soak.read_rows(file) == []
    file.write_text('{"kind": "machine"}\n{"kind": "sam', encoding="utf-8")
    assert soak.read_rows(file) == [{"kind": "machine"}]
    file.write_text('{"kind": "mach\n{"kind": "sample"}\n', encoding="utf-8")
    with pytest.raises(AaaError):
        soak.read_rows(file)


BUDGET = """
[limits]
frame_p95_ms = 16
[platforms.desktop]
gpu = "RTX 3080"
limits = {{ ram_mb = {ram}, video_memory_mb = 1000 }}
"""


def test_a_budget_holds_the_peak_of_the_whole_soak(tmp_path: Path) -> None:
    file = tmp_path / "budget.toml"
    file.write_text(BUDGET.format(ram=250), encoding="utf-8")
    good = soak.analyse(_rows(), soak.SoakConfig(), budget=file)
    assert good["status"] == "pass" and good["platform"] == "desktop"
    assert [(line["name"], line["measured"]) for line in good["budget_lines"]] == [
        ("ram_mb", 240.0),
        ("video_memory_mb", 960.0),
    ]
    file.write_text(BUDGET.format(ram=230), encoding="utf-8")
    over = soak.analyse(_rows(), soak.SoakConfig(), budget=file)
    assert over["status"] == "fail" and "the peak is over the budget" in soak.render_text(over)


def test_another_machines_budget_is_said_and_not_applied(tmp_path: Path) -> None:
    file = tmp_path / "budget.toml"
    file.write_text(BUDGET.format(ram=1), encoding="utf-8")
    report = soak.analyse(_rows(machine={"gpu": GPU + " Ti"}), soak.SoakConfig(), budget=file)
    assert report["status"] == "cannot_tell" and "no platform for" in report["gaps"][0]


@pytest.mark.parametrize(
    "config",
    [
        soak.SoakConfig(minutes=0),
        soak.SoakConfig(minutes=float("nan")),
        soak.SoakConfig(warmup_minutes=-1),
        soak.SoakConfig(sample_seconds=0),
        soak.SoakConfig(resolution=(0, 1080)),
    ],
)
def test_bad_soaks_are_refused_before_godot_starts(settings: Settings, config: soak.SoakConfig) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).soak(config)
    assert refused.value.code == "bad_request"


@pytest.mark.parametrize(("status", "code"), [("pass", 0), ("fail", 1), ("cannot_tell", 3)])
def test_the_cli_passes_its_options_on_and_exits_by_the_verdict(
    monkeypatch: pytest.MonkeyPatch, status: str, code: int
) -> None:
    seen: list[Any] = []

    def fake(_: Platform, config: soak.SoakConfig, **rest: Any) -> dict[str, Any]:
        seen.append((config, rest))
        return {"ok": True, "status": status, "report": []}

    monkeypatch.setattr(Platform, "soak", fake)
    arguments = ["--minutes", "2", "--warmup-minutes", "1", "--resolution", "640x360", "--headless"]
    assert cli.main(["soak", *arguments]) == code
    assert seen == [(soak.SoakConfig(2.0, 1.0, 5.0, (640, 360), True), {"budget": None, "out": None})]


@pytest.mark.parametrize("stop", [KeyboardInterrupt(), AaaError("stalled", "printed nothing", log="godot.log")])
def test_a_stopped_soak_leaves_its_report(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, stop: BaseException
) -> None:
    manifest = tmp_path / "manifest.json"
    manifest.write_text(json.dumps({"cell_size": 128, "tiles": {"0,0": "a.tscn"}}), encoding="utf-8")
    platform = Platform(settings)
    written: list[dict[str, Any]] = []

    def run(_: str, arguments: list[str], **__: Any) -> dict[str, Any]:
        out = Path(json.loads(Path(arguments[0]).read_text(encoding="utf-8"))["out"])
        out.write_text("".join(json.dumps(row) + "\n" for row in written), encoding="utf-8")
        raise stop

    monkeypatch.setattr(platform, "_city", lambda *_: manifest)
    monkeypatch.setattr(platform.godot, "run_script", run)
    monkeypatch.setattr(process, "stop_running", lambda: None)
    with pytest.raises(type(stop)):  # nothing measured yet: the failure itself
        platform.soak(out=str(tmp_path / "early"))
    written += _rows(20, ended=False)
    if isinstance(stop, AaaError):
        report = platform.soak(out=str(tmp_path / "late"))
        assert report["status"] == "fail" and report["aborted"]["log"] == "godot.log"
    else:
        with pytest.raises(KeyboardInterrupt):
            platform.soak(out=str(tmp_path / "late"))
    saved = json.loads((tmp_path / "late" / "soak.json").read_text(encoding="utf-8"))
    assert saved["aborted"]["code"] in ("stalled", "interrupted") and saved["checkpoints"] == 20


# --- the game, for seconds ------------------------------------------------------------------------------------------

SMALL = soak.Scene(
    cells=8,
    cell_size=64,
    texture_pixels=64,
    lap_metres=240,
    speed=240,
    load_radius=64,
    unload_radius=128,
    reload_every=3,
)
CHECKPOINT = '		_sample("checkpoint")\n'


def _small_soak(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, defect: str = "", **config: Any) -> dict[str, Any]:
    """The soak in a project of only what it needs, with ``defect`` run at the end of each lap."""
    project = tmp_path / "project"
    for part in ("addons/aaa_world", "slices/world"):
        shutil.copytree(ROOT / "game" / part, project / part)
    (project / "project.godot").write_text('config_version=5\n[application]\nconfig/name="soak"\n', encoding="utf-8")
    script = project / "addons" / "aaa_world" / "world_soak.gd"
    text = script.read_text(encoding="utf-8")
    assert text.count(CHECKPOINT) == 1
    script.write_text(text.replace(CHECKPOINT, defect + CHECKPOINT) + "\nvar _held: Array = []\n", encoding="utf-8")
    monkeypatch.setenv("AAA_PROJECT", str(project))
    asked = soak.SoakConfig(minutes=0.3, warmup_minutes=0.02, sample_seconds=0.2, scene=SMALL, **config)
    return Platform(Settings.load()).soak(asked, out=str(tmp_path / "soak"))


@pytest.mark.godot
def test_a_leak_put_into_the_game_is_found(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    leak = "		_held.append(PackedByteArray())\n		_held[-1].resize(2 << 20)\n		_held[-1].fill(1)\n"
    report = _small_soak(tmp_path, monkeypatch, leak, headless=True)
    assert report["aborted"] is None and report["status"] == "fail"
    lines = {line["name"]: line for line in report["lines"]}
    assert lines["static_bytes"]["status"] == "fail" and lines["static_bytes"]["growth_percent"] > 5
    assert lines["tiles"]["status"] == lines["nodes"]["status"] == "pass"
    assert lines["video_bytes"]["status"] == "cannot_tell"


@pytest.mark.godot
def test_the_game_without_a_leak_is_level(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    report = _small_soak(tmp_path, monkeypatch, headless=True)
    lines = {line["name"]: line for line in report["lines"]}
    # Not the whole process: it is still filling its heap in the first seconds.
    level = ("static_bytes", "tiles", "objects", "nodes", "resources", "orphans")
    assert {name: lines[name]["status"] for name in level} == dict.fromkeys(level, "pass"), report["report"]
    assert report["reloads"] > 0 and lines["tiles"]["start"] == lines["tiles"]["end"] > 4
    assert report["aborted"] is None and report["status"] != "pass", "seconds are not an hour"
    for name in ("report.txt", "soak.json", "soak.png", "samples.jsonl"):
        assert (tmp_path / "soak" / name).stat().st_size > 0


@pytest.mark.godot
def test_a_game_that_crashes_is_reported(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    report = _small_soak(
        tmp_path, monkeypatch, '		if _cycle == 5:\n			OS.crash("seeded")\n', headless=True
    )
    assert report["status"] == "fail" and report["aborted"]["code"] == "script_failed"
    assert report["checkpoints"] == 4 and Path(report["aborted"]["log"]).is_file()


@pytest.mark.render
def test_a_video_memory_leak_is_found(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    image = "Image.create_empty(512, 512, false, Image.FORMAT_RGBA8)"
    leak = f"		_held.append(ImageTexture.create_from_image({image}))\n"
    report = _small_soak(tmp_path, monkeypatch, leak, resolution=(320, 180))
    lines = {line["name"]: line for line in report["lines"]}
    machine = report["machine"]
    assert machine["size"] == [320, 180] and report["aborted"] is None
    assert machine["adapter"] in soak.REAL_ADAPTERS or machine["software"], machine
    assert machine["renderer"] in soak.RENDERERS and machine["driver"] in soak.DRIVERS and machine["gpu_api"], machine
    assert lines["video_bytes"]["status"] == lines["texture_bytes"]["status"] == "fail"
    assert lines["tiles"]["status"] == "pass"
