"""aaa/engine/gi_compare: bounce light against Blender Cycles, region by region, with nothing scaled to match."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import math
import shutil
import subprocess
import sys
from pathlib import Path
from types import ModuleType
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import process
from aaa_platform.blender import Blender
from aaa_platform.config import Settings

FOLDER = Path(__file__).resolve().parents[1] / "engine" / "gi_compare"
SIZE = (160, 90)  # width, height
REGIONS = {
    "left": {"box": [0.05, 0.1, 0.3, 0.9], "shows": "one shade"},
    "right": {"box": [0.7, 0.1, 0.95, 0.9], "shows": "another"},
}
ROOM: dict[str, Any] = {"shapes": [], "sky": [0.5, 0.5, 0.5], "sun": None}


@pytest.fixture
def report(monkeypatch: pytest.MonkeyPatch) -> ModuleType:
    monkeypatch.syspath_prepend(str(FOLDER))  # it imports measure.py beside it, as `python3 report.py` does
    spec = importlib.util.spec_from_file_location("gi_report", FOLDER / "report.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _light() -> np.ndarray:
    light = np.full((SIZE[1], SIZE[0], 3), 0.2)
    light[:, SIZE[0] // 2 :] = 0.1
    return light


def _reference(
    tmp_path: Path, light: np.ndarray, noise: np.ndarray | None = None, direct: np.ndarray | None = None
) -> Path:
    folder = tmp_path / "cycles"
    folder.mkdir()
    empty = np.zeros_like(light)
    for name, values in (("reference", light), ("noise", noise), ("direct", direct)):
        np.save(folder / f"{name}.npy", (empty if values is None else values).astype(np.float32))
    digest = hashlib.sha256((folder / "reference.npy").read_bytes()).hexdigest()
    (folder / "reference.json").write_text(json.dumps({"room": ROOM, "size": list(SIZE), "sha256": digest}))
    return folder


def _picture(tmp_path: Path, light: np.ndarray, name: str = "probes", **changes: Any) -> Path:
    path = tmp_path / f"{name}.png"
    srgb = np.where(light <= 0.0031308, light * 12.92, 1.055 * np.maximum(light, 0.0031308) ** (1 / 2.4) - 0.055)
    Image.fromarray((srgb.clip(0, 1) * 255 + 0.5).astype(np.uint8)).save(path)
    run = {
        "room": ROOM,
        "size": list(SIZE),
        "method": name,
        "engine": {"hash": "abc", "string": "4.7.2"},
        "adapter": {"name": "llvmpipe", "type": 4},
        "settings": {},
        "perf": None,
    }
    path.with_suffix(".json").write_text(json.dumps({**run, **changes}))
    return path


def _measure(report: ModuleType, reference: Path, picture: Path) -> dict[str, Any]:
    result, _ = report.build(report.Reference(reference), [picture], REGIONS)
    method: dict[str, Any] = result["methods"][picture.stem]
    return method


def _verdicts(method: dict[str, Any]) -> tuple[str, str]:
    return method["stops"]["medium"]["verdict"], method["stops"]["high"]["verdict"]


def test_the_same_light_passes(report: ModuleType, tmp_path: Path) -> None:
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, _light()))
    assert _verdicts(method) == ("pass", "pass")
    assert all(abs(region["stops"]) < 0.03 for region in method["regions"].values())


def test_a_picture_too_dark_everywhere_fails(report: ModuleType, tmp_path: Path) -> None:
    """Matching the brightness of the two first, as `aaa reference` does for its grid, would hide this."""
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, _light() * 0.4))
    assert _verdicts(method) == ("fail", "fail")
    assert method["regions"]["left"]["stops"] == pytest.approx(math.log2(0.4), abs=0.03)


def test_one_wrong_region_is_named_and_judged_by_each_limit(report: ModuleType, tmp_path: Path) -> None:
    light = _light()
    light[:, SIZE[0] // 2 :] *= 2**0.7
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, light))
    assert _verdicts(method) == ("pass", "fail")
    assert method["regions"]["right"]["stops"] == pytest.approx(0.7, abs=0.03)
    assert abs(method["regions"]["left"]["stops"]) < 0.03


def test_the_limit_is_applied_before_rounding(report: ModuleType) -> None:
    assert report.verdict({"a": {"stops": 0.5}}, 0.5) == "pass"
    assert report.verdict({"a": {"stops": -0.5004}}, 0.5) == "fail"


def test_a_sunlit_patch_does_not_count(report: ModuleType, tmp_path: Path) -> None:
    light, direct, wrong = _light(), np.zeros_like(_light()), _light()
    patch = (slice(30, 50), slice(15, 30))
    light[patch], direct[patch], wrong[patch] = 0.8, 0.6, 0.3
    method = _measure(report, _reference(tmp_path, light, direct=direct), _picture(tmp_path, wrong))
    assert _verdicts(method) == ("pass", "pass")
    assert method["regions"]["left"]["used"] < 0.9


def test_a_picture_that_clips_where_the_reference_does_not_still_counts(report: ModuleType, tmp_path: Path) -> None:
    method = _measure(report, _reference(tmp_path, _light()), _picture(tmp_path, np.ones_like(_light())))
    assert method["regions"]["left"]["used"] == 1.0
    assert _verdicts(method) == ("fail", "fail")


@pytest.mark.parametrize("fault", ["sunlit", "noisy"])
def test_a_region_nothing_can_be_said_about_never_passes(report: ModuleType, tmp_path: Path, fault: str) -> None:
    left = np.zeros_like(_light())
    left[:, : SIZE[0] // 2] = 0.1
    reference = _reference(tmp_path, _light(), **{"direct" if fault == "sunlit" else "noise": left})
    method = _measure(report, reference, _picture(tmp_path, _light()))
    assert _verdicts(method) == ("unavailable", "unavailable")
    assert method["regions"]["left"]["stops"] is None
    assert method["regions"]["left"]["reason"]


def test_noise_that_averages_out_still_shifts_stops(report: ModuleType, tmp_path: Path) -> None:
    """The mean of a logarithm is not the logarithm of a mean: speckle darkens a region in stops."""
    speckle = np.random.default_rng(1).choice([-0.15, 0.15], size=(SIZE[1], SIZE[0], 1)).repeat(3, axis=2)
    method = _measure(report, _reference(tmp_path, _light(), noise=speckle / 2), _picture(tmp_path, _light()))
    assert method["regions"]["left"]["reference_noise"] > 0.05


def test_another_room_or_a_changed_reference_is_refused(report: ModuleType, tmp_path: Path) -> None:
    reference = _reference(tmp_path, _light())
    with pytest.raises(SystemExit, match="differ in room"):
        _measure(report, reference, _picture(tmp_path, _light(), room={**ROOM, "sky": [1, 1, 1]}))
    np.save(reference / "reference.npy", (_light() * 2).astype(np.float32))
    with pytest.raises(SystemExit, match="not the one its receipt describes"):
        report.Reference(reference)


CARD, FULL = "NVIDIA GeForce RTX 3080", [2560, 1440]
SETTINGS: dict[str, Any] = {
    "GI_SUN": "1",
    "GI_FRAMES": "200",
    "GI_SKY_LINEAR": "0",
    "GI_PERF": "10",
    "vsync": 0,
    "renderer": "forward_plus",
    "GI_GATHER": "1",
    "ray_tracing": False,
}


def _timed(ms: float, method: str = "probes", card: str = CARD, kind: int = 2, **changes: Any) -> dict[str, Any]:
    names = ("Render GI", "Final Gather", "Tonemap")
    run = {
        "method": method,
        "room": ROOM,
        "adapter": {"name": card, "type": kind},
        "size": FULL,
        "engine": {"hash": "abc"},
        "settings": SETTINGS,
        "perf": {
            "samples": {"render_gpu_ms": [0.0, 0.0] + [ms] * 40},
            "passes_gpu_ms": [{"pass": f"viewport 0/{name}", "median": 1.0, "p95": 1.1} for name in names],
        },
    }
    return {**run, **changes}


def _without(**changes: Any) -> dict[str, Any]:
    return {"none": _timed(3.5, "none", **changes)}


def test_a_matched_time_is_judged_and_names_its_baseline(report: ModuleType) -> None:
    result = report.gi_time(_timed(6.0, settings={**SETTINGS, "ray_tracing": True}), _without())
    assert (result["verdict"], result["gi_ms"], result["frame_ms"]) == ("pass", 2.5, 6.0)
    assert result["baseline"] == {"name": "none", "frame_ms": 3.5, "settings": SETTINGS}
    assert [row["pass"] for row in result["passes"]] == ["viewport 0/Render GI", "viewport 0/Final Gather"]
    assert report.gi_time(_timed(6.1), _without())["verdict"] == "fail"


@pytest.mark.parametrize(
    ("changes", "timed"),
    [
        ({"size": [960, 540]}, True),
        ({"card": "NVIDIA GeForce RTX 3080 Ti"}, True),
        ({"card": "llvmpipe (LLVM 20.1.2, 256 bits)", "kind": 4}, False),
    ],
)
def test_only_the_reference_card_is_held_to_the_budget(
    report: ModuleType, changes: dict[str, Any], timed: bool
) -> None:
    result = report.gi_time(_timed(6.0, **changes), _without(**changes))
    assert result["verdict"] == "unavailable"
    assert ("gi_ms" in result) == timed  # another card's time is kept, a software renderer's is not


@pytest.mark.parametrize(
    ("changes", "named"),
    [
        ({"room": {**ROOM, "sun": {"energy": 3.0}}}, "room"),
        ({"size": [960, 540]}, "size"),
        ({"engine": {"hash": "stock"}}, "engine"),
        ({"adapter": {"name": CARD, "type": 2, "driver": ["another"]}}, "adapter"),
        *(
            ({"settings": {**SETTINGS, key: "other"}}, key)
            for key in SETTINGS
            if key not in ("GI_GATHER", "ray_tracing")
        ),
        ({"settings": {**SETTINGS, "msaa": 4}}, "msaa"),
    ],
)
def test_a_baseline_drawn_another_way_is_not_compared(report: ModuleType, changes: dict[str, Any], named: str) -> None:
    result = report.gi_time(_timed(3.6), _without(**changes))
    assert result["verdict"] == "unavailable"
    assert result["differences"] == {"none": [named]}


def test_a_condition_neither_run_recorded_is_not_a_match(report: ModuleType) -> None:
    settings = {key: value for key, value in SETTINGS.items() if key != "GI_SUN"}
    result = report.gi_time(_timed(3.6, settings=settings), _without(settings=settings))
    assert (result["verdict"], result["differences"]) == ("unavailable", {"none": ["GI_SUN"]})


def test_the_matching_baseline_is_picked_and_two_are_too_many(report: ModuleType) -> None:
    sky = _timed(1.0, "none", settings={**SETTINGS, "GI_SUN": "0"})
    assert report.gi_time(_timed(6.0), {**_without(), "sky": sky})["gi_ms"] == 2.5
    assert report.gi_time(_timed(6.0), {**_without(), "again": _timed(3.5, "none")})["verdict"] == "unavailable"
    assert report.gi_time(_timed(6.0), {})["verdict"] == "unavailable"


@pytest.mark.parametrize("ms", [3.5, 3.0])
def test_bounce_light_that_seems_free_never_passes(report: ModuleType, ms: float) -> None:
    result = report.gi_time(_timed(ms), _without())
    assert (result["verdict"], result["gi_ms"]) == ("unavailable", ms - 3.5)
    assert report.gi_time(_timed(3.5, "none"), _without())["verdict"] == "unavailable"


@pytest.mark.parametrize("broken", ["run", "baseline"])
@pytest.mark.parametrize(
    "samples",
    [
        None,
        [],
        [3.6] * 29,
        [0.0] * 41 + [3.6] * 40,
        [3.6] * 40 + [-0.1],
        [3.6] * 40 + [math.nan],
        [3.6] * 40 + [math.inf],
        [3.6] * 40 + [None],
        [3.6] * 40 + ["3.6"],
    ],
    ids=["missing", "empty", "few", "zeros", "negative", "nan", "infinite", "null", "text"],
)
def test_a_faulty_recording_gives_no_time(report: ModuleType, broken: str, samples: Any) -> None:
    perf = {**_timed(3.6)["perf"], "samples": {} if samples is None else {"render_gpu_ms": samples}}
    run = _timed(3.6, perf=perf) if broken == "run" else _timed(3.6)
    result = report.gi_time(run, _without(perf=perf) if broken == "baseline" else _without())
    assert result["verdict"] == "unavailable"
    assert "gi_ms" not in result


@pytest.mark.parametrize("passes", [None, [], [{"pass": "Render GI", "median": -1.0, "p95": 1.0}], [{"pass": "GI"}]])
def test_faulty_pass_times_give_no_time(report: ModuleType, passes: Any) -> None:
    run = _timed(3.6)
    run["perf"]["passes_gpu_ms"] = passes
    assert report.gi_time(run, _without())["verdict"] == "unavailable"
    assert report.gi_time(_timed(3.6, perf=None), _without())["verdict"] == "unavailable"


def test_the_command_writes_its_evidence_and_reports_a_miss_as_a_result(tmp_path: Path) -> None:
    dark = _picture(tmp_path, _light() * 0.4)
    command = [sys.executable, str(FOLDER / "report.py"), str(_reference(tmp_path, _light())), str(tmp_path / "out")]
    done = subprocess.run([*command, str(dark)], capture_output=True, text=True)
    assert done.returncode == 0, done.stderr
    assert "| medium, within 1 | fail |" in done.stdout
    assert {path.name for path in (tmp_path / "out").iterdir()} == {"report.json", "sheet.png", "crops.png"}


def _cycles(settings: Settings, tmp_path: Path, name: str, **room: Any) -> np.ndarray:
    """A grey floor seen from above, without gloss: its light can be worked out by hand."""
    floor = {"size": [20.0, 0.2, 20.0], "at": [0.0, -0.1, 0.0], "color": [0.5, 0.5, 0.5]}
    camera = {"position": [0.0, 2.0, 0.0], "fov": 60.0, "x": [1, 0, 0], "y": [0, 0, -1], "z": [0, 1, 0]}
    described = {"size": [32, 18], "room": {"shapes": [floor], "sun": None, "camera": camera, **room}}
    (tmp_path / f"{name}.json").write_text(json.dumps(described))
    script = FOLDER / "cycles_room.py"
    Blender(settings).run_script(script, [str(tmp_path / f"{name}.json"), str(tmp_path / name), "16", "--matte"])
    light: np.ndarray = np.load(tmp_path / name / "reference.npy")
    return light


@pytest.mark.blender
def test_cycles_gets_godots_units(settings: Settings, tmp_path: Path) -> None:
    """Godot lights a surface to albedo x energy x cosine, and sRGB colours are not linear light."""
    grey = ((0.5 + 0.055) / 1.055) ** 2.4
    toward = [0.0, math.cos(math.radians(30)), math.sin(math.radians(30))]
    sun = _cycles(settings, tmp_path, "sun", sky=[0.0, 0.0, 0.0], sun={"energy": 3.0, "toward": toward})
    assert sun.mean() == pytest.approx(grey * 3.0 * toward[1], rel=0.01)
    assert np.load(tmp_path / "sun" / "direct.npy").mean() == pytest.approx(sun.mean(), rel=0.01)
    sky = _cycles(settings, tmp_path, "sky", sky=[0.5, 0.5, 0.5])
    assert sky.mean() == pytest.approx(grey * grey, rel=0.01)
    assert not np.load(tmp_path / "sky" / "direct.npy").any()


@pytest.mark.godot
@pytest.mark.render
def test_stock_godot_draws_and_describes_the_room(settings: Settings, tmp_path: Path) -> None:
    """The room loads without our engine's classes, and asking stock Godot for them is an error, not a black picture."""
    project = tmp_path / "project"
    shutil.copytree(FOLDER, project)

    def draw(method: str) -> process.Completed:
        command = process.display_prefix(settings.display, (320, 180))
        command += [str(settings.godot), "--path", str(project), "--resolution", "320x180", "--audio-driver", "Dummy"]
        environment = {"GI_OUT": str(tmp_path / method), "GI_METHOD": method, "GI_FRAMES": "3"}
        return process.run([*command, "--rendering-driver", "vulkan"], timeout=300, env=environment)

    drawn = draw("none")
    assert drawn.returncode == 0, drawn.output
    run = json.loads((tmp_path / "none.json").read_text())
    assert len(run["room"]["shapes"]) == 44
    assert run["room"]["sun"]["energy"] == 3.0
    assert (run["settings"]["GI_SUN"], run["settings"]["GI_FRAMES"]) == ("1", "3")  # a default, and what was asked for
    assert Image.open(tmp_path / "none.png").size == (320, 180)
    refused = draw("probes")
    assert refused.returncode == 1
    assert not (tmp_path / "probes.png").exists()
