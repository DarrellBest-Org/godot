"""The performance gate: what it catches, what it must not claim, what it refuses, on simulated and on real runs."""

from __future__ import annotations

import copy
import json
import shutil
import statistics
import time
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from mcp import Client

from aaa_platform import cli, mcp_server, perf_gate
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
NOISE = json.loads((Path(__file__).parent / "data" / "perf_noise" / "frames.json").read_text(encoding="utf-8"))["runs"]
BUDGET = """
[limits]
frame_median_ms = 16.6
gpu_median_ms = 14.0
process_median_ms = 4.0
draw_calls = 2000
load_ms = 8000

[passes."Shadows"]
limit_ms = 2.0
passes = ["Render Directional/SpotLight Shadows"]
"""


def stats(values: Any) -> dict[str, float]:
    array = np.asarray(values, dtype=float)
    named = {"median": 0.5, "p95": 0.95, "p99": 0.99}
    return {key: float(np.quantile(array, q)) for key, q in named.items()} | {"mean": float(array.mean())}


def perf(frames: Any, gpu: Any, process: Any) -> dict[str, Any]:
    """A perf summary as perf_recorder.gd writes it."""
    shadows = float(np.median(gpu)) * 0.15
    return {
        "frames": len(frames),
        "frame_ms": stats(frames),
        "gpu_total_ms": stats(gpu),
        "render_cpu_ms": stats([1.0] * len(frames)),
        "process_ms": stats(process),
        "physics_ms": stats([0.3] * len(frames)),
        "physics_frames": len(frames),
        "threads": {"main_ms_per_frame": float(np.mean(process)), "all_ms_per_frame": 6.0},
        "main_viewport": "viewport 0",
        "passes_gpu_ms": [
            {"pass": "viewport 0/Render Opaque Pass", "median": float(np.median(gpu)) * 0.5},
            {"pass": "viewport 0/Render Directional/SpotLight Shadows", "median": shadows},
            {"pass": "viewport 1/Render Opaque Pass", "median": 0.4},
            {"pass": "frame/Render ReflectionProbes", "median": 0.1},
        ],
        "memory": {"video_peak_bytes": 900 << 20, "texture_peak_bytes": 500 << 20},
        "scene": {"draw_calls_max": 1200},
        "first_frame_ms": 3000.0,
        "samples": {"frame_ms": [float(value) for value in frames]},
        "conditions": {
            "during": "idle", "route": "", "seconds": 10.0, "spot": "", "overrides": [], "vsync": False, "max_fps": 0,
        },
    }  # fmt: skip


RUN = {
    "scene": "res://main.tscn", "engine": "4.7.2-stable (custom)", "engine_hash": "abc", "debug_build": True,
    "renderer": "forward_plus on ACME 3080", "quality": "high", "render_size": [2560, 1440], "revision": "r1",
    "hardware": {
        "gpu": "ACME 3080", "gpu_api": "1.3", "gpu_is_software": False,
        "cpu": "CPU", "cpu_threads": 16, "os": "Linux 1",
    },
}  # fmt: skip


def simulate(rng: np.random.Generator, slow: float, spread: float, drift: float, source: int) -> dict[str, Any]:
    """One 10 s run of 900 frames shaped like the recorded run ``source`` (blocks of 20 of its frames, so slow frames
    keep coming in clusters), times this run's own luck and the session's. The slowdown is the GPU's."""
    index = (rng.integers(0, 130, 45)[:, None] + np.arange(20)).ravel()
    luck = float(np.exp(rng.normal(0.0, spread))) * drift

    def series(key: str, base: float) -> Any:
        real = np.asarray(NOISE[source][key])
        return real[index % len(real)] / np.median(real) * base * luck

    # The main thread takes the shape of the render CPU's samples: its own were cut into by the compile beside them.
    return perf(series("frame_ms", 11.0) * slow, series("gpu_total_ms", 10.0) * slow, series("render_cpu_ms", 2.0))


def records(perfs: list[dict[str, Any]], prefix: str, **run: Any) -> list[perf_gate.Record]:
    return [
        perf_gate.read_record({**RUN, "run_id": f"{prefix}{index}", **run}, item) for index, item in enumerate(perfs)
    ]


def trials(slow: float, spread: float, session: float, seed: int, *, busy: bool = False) -> dict[str, int]:
    """200 gates of 7 runs against a baseline of 10. ``busy``: every run takes its shape from another recorded run
    (what else the machine did); else all runs of a trial share one, as repeats of one game on its own machine do."""
    rng = np.random.default_rng(seed)
    found = {"pass": 0, "fail": 0, "cannot_tell": 0}
    for _ in range(200):
        drifts = np.exp(rng.normal(0.0, session, 2))
        shapes = rng.integers(len(NOISE), size=17) if busy else np.full(17, rng.integers(len(NOISE)))
        old = records([simulate(rng, 1.0, spread, drifts[0], shape) for shape in shapes[:10]], "old")
        new = records([simulate(rng, slow, spread, drifts[1], shape) for shape in shapes[10:]], "new")
        found[perf_gate.judge(new, None, old)["status"]] += 1
    return found


# --- what it catches -------------------------------------------------------------------------------------------------


@pytest.fixture(scope="module")
def quiet() -> dict[str, dict[str, int]]:
    """A dedicated machine: runs 1 % apart, sessions 0.5 %, on the frames of real runs."""
    return {"same": trials(1.0, 0.01, 0.005, 1), "slower": trials(1.1, 0.01, 0.005, 2)}


def test_a_ten_percent_slowdown_is_caught_and_an_unchanged_game_passes(quiet: dict[str, dict[str, int]]) -> None:
    print("quiet machine, 200 trials each:", quiet)
    assert quiet["same"]["fail"] <= 4 and quiet["same"]["pass"] >= 160, quiet
    assert quiet["slower"]["pass"] <= 2 and quiet["slower"]["fail"] >= 190, quiet


def test_on_a_noisy_machine_it_cannot_tell_rather_than_passes() -> None:
    """The run-to-run spread of the recorded runs themselves: a compile was using the machine."""
    medians = np.log([np.median(row["frame_ms"]) for row in NOISE])
    spread = float(medians.std(ddof=1))
    same, slower = trials(1.0, spread, 0.0, 3, busy=True), trials(1.1, spread, 0.0, 4, busy=True)
    print(f"busy machine (runs {spread:.1%} apart), 200 trials each: same {same}, 10 % slower {slower}")
    assert same["fail"] <= 10, same
    assert slower["pass"] <= 10, slower  # the promise: 5 %, whatever the noise


def test_an_uneven_baseline_lets_no_slowdown_pass_and_approve_warns(game: Path, tmp_path: Path) -> None:
    """Half the baseline's runs came from a slow stretch of the machine, the runs at hand from a quiet one."""
    rng = np.random.default_rng(6)
    found = {"pass": 0, "fail": 0, "cannot_tell": 0}
    for _ in range(300):
        scale = np.where(rng.random(10) < 0.5, 1.0, rng.uniform(1.2, 1.55, 10)) * rng.normal(1.0, 0.01, 10)
        old = [perf([10.0] * 300, [9.0], [6.1 * float(luck)]) for luck in scale]
        new = [perf([10.0] * 300, [9.0], [6.8 * float(luck)]) for luck in rng.normal(1.0, 0.01, 7)]
        verdict = perf_gate.judge(records(new, "new"), None, records(old, "old"))
        found[next(line["status"] for line in verdict["lines"] if line["name"] == "process_median_ms")] += 1
    print("uneven baseline, 11 % slower, 300 trials:", found)
    assert found["pass"] <= 6, found

    def approve(prefix: str, process: Any) -> list[str]:
        made = [write(tmp_path, f"{prefix}{i}", perf([10.0] * 300, [9.0], [ms])) for i, ms in enumerate(process)]
        return list(Platform().perf_approve(made)["warnings"])

    assert approve("quiet", np.linspace(6.1, 6.2, 10)) == []
    warned = approve("uneven", np.linspace(6.1, 9.5, 10))
    assert len(warned) == 2 and "main thread, scripts and nodes median: 6.10 to 9.50 ms" in warned[0], warned


def test_a_pass_over_the_tolerance_says_so() -> None:
    old = records([perf([10.0] * 300, [9.0], [ms]) for ms in np.linspace(5.8, 6.2, 10)], "old")
    new = records([perf([10.0] * 300, [9.0], [ms]) for ms in np.linspace(6.0, 6.4, 7)], "new")
    line = next(row for row in perf_gate.judge(new, None, old)["lines"] if row["name"] == "process_median_ms")
    assert line["status"] == "pass" and line["measured"] > line["limit"], line
    assert line["headroom"] is None and "not surely slower" in line["note"], line


def test_ten_runs_are_judged_in_two_seconds(tmp_path: Path) -> None:
    rng = np.random.default_rng(5)
    gate = perf_gate.PerfGate(Settings.load())
    ids = [write(tmp_path, f"new{i}", simulate(rng, 1.0, 0.01, 1.0, 0)) for i in range(10)]
    old = [write(tmp_path, f"old{i}", simulate(rng, 1.0, 0.01, 1.0, 0)) for i in range(10)]
    budget = tmp_path / "b.toml"
    budget.write_text(BUDGET)
    began = time.perf_counter()
    gate.check(ids, budget=budget, against=old)
    took = time.perf_counter() - began
    print(f"judging 10 runs, the report and the chart: {took:.2f} s")
    assert took < 2.0


def test_the_interval_is_the_exact_one() -> None:
    from scipy.stats import mannwhitneyu

    tail = perf_gate._rank_sum_tail(5, 7)
    for u in (0, 3, 10, 35):
        # scipy's exact p-value for a sample with that U: any arrangement of 5 against 7 with it will do.
        assert tail[-1] == pytest.approx(1.0) and 0 < tail[u] <= 1
    low = [1.0, 2.0, 3.0, 4.0, 5.0]
    high = [6.0, 7.0, 8.0, 9.0, 10.0, 11.0, 12.0]
    assert tail[0] == pytest.approx(mannwhitneyu(low, high, alternative="less", method="exact").pvalue)
    assert perf_gate.order_interval([3, 1, 2, 5, 4]) == (1, 5)
    assert perf_gate.order_interval([3, 1, 2, 4]) is None, "four runs cannot give a 95 % limit"


# --- verdicts --------------------------------------------------------------------------------------------------------


def write(artifacts: Path, run_id: str, summary: dict[str, Any] | None = None, status: str = "pass", **run: Any) -> str:
    """A finished --perf run on disk."""
    folder = artifacts / "runs" / run_id
    folder.mkdir(parents=True)
    described = {**copy.deepcopy(RUN), "run_id": run_id, **run}
    (folder / "result.json").write_text(json.dumps({"status": status, "run": described, "steps": [], "log": {}}))
    summary = summary or perf([10.0] * 300, [9.0] * 300, [2.0] * 300)
    (folder / "perf.json").write_text(json.dumps({"run": described, "perf": summary}))
    return run_id


@pytest.fixture
def receipt() -> dict[str, Any]:
    return {
        "run": {
            **RUN,
            "run_id": "native-receipt",
            "revision": "a" * 12,
            "engine_hash": "b" * 40,
            "engine_sha256": "c" * 64,
            "display_server": "X11",
            "rendering_driver": "vulkan",
            "hardware": {**RUN["hardware"], "gpu_driver": ["nvidia", "580.95.05"]},
        },
        "perf": {
            "ok": True,
            "during": "route",
            "frames": 100,
            "gpu_frames": 80,
            "main_viewport": "viewport 0",
            "passes_gpu_ms": [
                {"pass": "viewport 0/Render Directional/SpotLight Shadows", "median": 1.0, "p95": 1.25, "frames": 75},
                {"pass": "viewport 0/Render Opaque Pass", "median": 3.0, "p95": 3.5, "frames": 80},
                {"pass": "frame/Frame Begin", "median": 0.0, "p95": 0.0, "frames": 80},
            ],
            "conditions": {
                "during": "route", "route": "", "route_actual": "PoolWalk", "route_ok": True,
                "spot": "", "seconds": 30, "overrides": [], "vsync": False, "max_fps": 0,
            },
        },
    }  # fmt: skip


def test_native_receipt_cli_accepts_and_preserves_named_pass_timings(
    receipt: dict[str, Any], tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    path = tmp_path / "perf.json"
    path.write_text(json.dumps(receipt))
    pass_id = "viewport 0/Render Directional/SpotLight Shadows"
    assert cli.main(["perf-receipt", str(path), "--require-pass", pass_id]) == 0
    result = json.loads(capsys.readouterr().out)
    assert result["status"] == "pass"
    assert result["run"]["engine_sha256"] == "c" * 64
    assert result["conditions"]["route_actual"] == "PoolWalk"
    assert result["passes_gpu_ms"] == receipt["perf"]["passes_gpu_ms"]

    assert cli.main(["perf-receipt", str(path), "--require-pass", "viewport 0/Render Sky"]) == 1
    assert "Render Sky" in json.loads(capsys.readouterr().out)["error"]["message"]


@pytest.mark.parametrize(
    ("path", "value", "message"),
    [
        (("perf", "passes_gpu_ms"), None, "passes_gpu_ms"),
        (("perf", "passes_gpu_ms"), [], "passes_gpu_ms"),
        (("perf", "passes_gpu_ms", 0, "pass"), "viewport 0/ ", "pass"),
        (("perf", "passes_gpu_ms", 0, "median"), float("nan"), "median"),
        (("perf", "passes_gpu_ms", 0, "median"), True, "median"),
        (("perf", "passes_gpu_ms", 0, "p95"), float("inf"), "p95"),
        (("perf", "passes_gpu_ms", 0, "p95"), 0.5, "p95"),
        (("perf", "passes_gpu_ms", 0, "p95"), None, "p95"),
        (("perf", "passes_gpu_ms", 0, "frames"), 0, "frames"),
        (("perf", "passes_gpu_ms", 0, "frames"), 81, "frames"),
        (("perf", "passes_gpu_ms", 0, "frames"), 1, "one sample"),
        (("perf", "gpu_frames"), 0, "gpu_frames"),
        (("perf", "during"), None, "during"),
        (("perf", "conditions", "during"), "idle", "during"),
        (("perf", "conditions", "route"), "RequiredTestRoute", "route"),
        (("perf", "conditions", "route"), None, "route"),
        (("perf", "samples"), {"frame_ms": [], "gpu_total_ms": []}, "samples.frame_ms"),
        (("perf", "samples"), {"frame_ms": [10] * 100, "gpu_total_ms": []}, "samples.gpu_total_ms"),
        (("perf", "samples"), {"frame_ms": [10] * 100, "gpu_total_ms": [5] * 79}, "samples.gpu_total_ms"),
        (("perf", "samples"), {"frame_ms": [10] * 100, "gpu_total_ms": [0] * 80}, "samples.gpu_total_ms"),
        (
            ("perf", "samples"),
            {"frame_ms": [10] * 100, "gpu_total_ms": [5] * 79 + [float("nan")]},
            "samples.gpu_total_ms",
        ),
        (("perf", "main_viewport"), "viewport 9", "main_viewport"),
        (("perf", "conditions", "route_ok"), False, "route"),
        (("perf", "conditions", "vsync"), None, "vsync"),
        (("run", "render_size"), [0, 1440], "render_size"),
        (("run", "display_server"), "  HeAdLeSs  ", "headless"),
        (("run", "rendering_driver"), " SwiftShader ", "rendering_driver"),
        (("run", "rendering_driver"), "DUMMY", "rendering_driver"),
        (("run", "rendering_driver"), "unrecognized_backend", "rendering_driver"),
        (("run", "engine_hash"), None, "engine_hash"),
        (("run", "engine_sha256"), None, "engine_sha256"),
        (("run", "renderer"), None, "renderer"),
        (("run", "quality"), "", "quality"),
        (("run", "hardware", "gpu_is_software"), True, "software"),
        (("run", "hardware", "gpu_is_software"), None, "gpu_is_software"),
        (("run", "hardware", "gpu"), "llvmpipe (LLVM 20)", "software"),
        (("run", "hardware", "gpu_driver"), ["nvidia", ""], "gpu_driver"),
        (("run", "hardware", "gpu_driver"), None, "gpu_driver"),
    ],
)
def test_native_receipt_cli_rejects_incomplete_evidence(
    receipt: dict[str, Any],
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
    path: tuple[str | int, ...],
    value: Any,
    message: str,
) -> None:
    element: Any = receipt
    for key in path[:-1]:
        element = element[key]
    if value is None:
        del element[path[-1]]
    else:
        element[path[-1]] = value
    file = tmp_path / "perf.json"
    file.write_text(json.dumps(receipt))
    assert cli.main(["perf-receipt", str(file)]) == 1
    report = json.loads(capsys.readouterr().out)
    assert report["ok"] is False
    assert report["error"]["code"] == "bad_perf_receipt"
    assert message in report["error"]["message"]


def test_native_receipt_refuses_duplicate_zero_only_and_too_many_rows(
    receipt: dict[str, Any], tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    path = tmp_path / "perf.json"
    rows = receipt["perf"]["passes_gpu_ms"]
    zero_rows = [{**row, "median": 0, "p95": 0} for row in rows]
    for table, message in (
        ([*rows, rows[0]], "duplicates"),
        (zero_rows, "positive measured GPU time"),
        ([rows[0]] * 8193, "8192"),
    ):
        receipt["perf"]["passes_gpu_ms"] = table
        path.write_text(json.dumps(receipt))
        assert cli.main(["perf-receipt", str(path)]) == 1
        assert message in json.loads(capsys.readouterr().out)["error"]["message"]


def test_native_receipt_cli_refuses_missing_malformed_and_oversized_files(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    file = tmp_path / "perf.json"
    for content, message in ((None, "Cannot read"), (b"{", "JSON"), (b"[]", "receipt")):
        if content is not None:
            file.write_bytes(content)
        assert cli.main(["perf-receipt", str(file)]) == 1
        assert message in json.loads(capsys.readouterr().out)["error"]["message"]

    with file.open("wb") as handle:
        handle.truncate(16 * 1024 * 1024 + 1)
    assert cli.main(["perf-receipt", str(file)]) == 1
    assert "16 MiB" in json.loads(capsys.readouterr().out)["error"]["message"]


@pytest.mark.parametrize(
    ("backend", "during", "requested"),
    [("  VULKAN ", "route", ""), (" D3D12 ", "route", "PoolWalk"), ("Metal", "idle", "")],
)
def test_native_receipt_accepts_coherent_samples_and_backends(
    receipt: dict[str, Any],
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
    backend: str,
    during: str,
    requested: str,
) -> None:
    receipt["run"]["rendering_driver"] = backend
    perf = receipt["perf"]
    perf["during"] = during
    settings = perf["conditions"]
    settings.update(during=during, route=requested)
    if during == "idle":
        del settings["route_actual"], settings["route_ok"]
    perf["samples"] = {
        "frame_ms": [10] * 100,
        "gpu_total_ms": [5] * 80,
        "render_gpu_ms": [5] * 100,
        "render_cpu_ms": [1] * 100,
        "physics_ms": [],
    }
    perf["physics_frames"] = 0
    perf["passes_gpu_ms"][0].update(frames=1, p95=1.0)
    path = tmp_path / "perf.json"
    path.write_text(json.dumps(receipt))
    assert cli.main(["perf-receipt", str(path)]) == 0
    result = json.loads(capsys.readouterr().out)
    assert result["conditions"]["during"] == during
    assert result["passes_gpu_ms"][0]["frames"] == 1


def test_native_receipt_rejects_a_nonzero_p95_from_one_zero_sample(
    receipt: dict[str, Any], tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    receipt["perf"]["passes_gpu_ms"][0].update(frames=1, median=0.0, p95=1.0)
    path = tmp_path / "perf.json"
    path.write_text(json.dumps(receipt))
    assert cli.main(["perf-receipt", str(path)]) == 1
    assert "one sample" in json.loads(capsys.readouterr().out)["error"]["message"]


def test_native_receipt_rejects_route_metadata_on_idle(
    receipt: dict[str, Any], tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    receipt["perf"]["during"] = "idle"
    receipt["perf"]["conditions"].update(during="idle", route_ok=False)
    path = tmp_path / "perf.json"
    path.write_text(json.dumps(receipt))
    assert cli.main(["perf-receipt", str(path)]) == 1
    assert "route" in json.loads(capsys.readouterr().out)["error"]["message"]


def runs(artifacts: Path, prefix: str, count: int = 5, scale: float = 1.0, **run: Any) -> list[str]:
    made = []
    for index in range(count):
        luck = scale * (1.0 + 0.002 * index)
        summary = perf([10.0 * luck] * 300, [9.0 * luck] * 300, [2.0] * 300)
        made.append(write(artifacts, f"{prefix}{index}", summary, **run))
    return made


@pytest.fixture
def game(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A project with a budget for its main scene."""
    folder = tmp_path / "game"
    (folder / "perf" / "budgets").mkdir(parents=True)
    (folder / "project.godot").write_text("config_version=5\n")
    (folder / "perf" / "budgets" / "main.toml").write_text(BUDGET)
    monkeypatch.setenv("AAA_PROJECT", str(folder))
    return folder


def lines(report: dict[str, Any], kind: str = "budget") -> dict[str, dict[str, Any]]:
    return {line["name"]: line for line in report["lines"] if line["kind"] == kind}


def test_the_whole_cycle_approve_pass_then_fail(game: Path, tmp_path: Path) -> None:
    platform = Platform()
    approved = platform.perf_approve(runs(tmp_path, "old", 10), "first")
    assert (game / "perf" / ".gdignore").is_file() and Path(approved["baseline"]).is_file()
    good = platform.perf_gate(runs(tmp_path, "good", 7))
    assert good["status"] == "pass", good["report"]
    # 10 % slower and still within the budget: only the baseline tells.
    bad = platform.perf_gate(runs(tmp_path, "bad", 7, scale=1.1))
    assert bad["status"] == "fail", bad["report"]
    assert {line["status"] for line in lines(bad).values()} == {"pass"}
    failed = {name for name, line in lines(bad, "baseline").items() if line["status"] == "fail"}
    assert failed == {"frame_median_ms", "frame_p95_ms", "gpu_median_ms", "pass:Shadows"}
    assert lines(bad, "baseline")["gpu_median_ms"]["change_percent"] == pytest.approx(10, abs=0.5)
    shadows = lines(bad)["pass:Shadows"]
    assert shadows["headroom"] == pytest.approx(2.0 - shadows["measured"])
    text = "\n".join(bad["report"])
    assert "PERF GATE: FAIL" in text and "slower than the baseline" in text
    assert all(Path(path).is_file() for path in bad["files"].values())


def test_a_limit_exceeded_fails_and_one_straddled_cannot_be_told(tmp_path: Path) -> None:
    budget = perf_gate.Budget(tmp_path / "b.toml", limits={"frame_median_ms": 10.0})
    for frames, expected in (((9.0, 9.9), "pass"), ((9.5, 10.5), "cannot_tell"), ((10.1, 10.5), "fail")):
        perfs = [perf([value] * 300, [5.0], [1.0]) for value in np.linspace(*frames, 5)]
        assert perf_gate.judge(records(perfs, "r"), budget, None)["status"] == expected


def test_too_few_runs_cannot_be_told_even_far_from_the_limit(game: Path, tmp_path: Path) -> None:
    report = Platform().perf_gate(runs(tmp_path, "r", 4), use_baseline=False)
    assert report["status"] == "cannot_tell"
    assert lines(report)["frame_median_ms"]["note"] == "4 runs, 5 needed"


def test_no_baseline_is_not_a_pass_unless_the_budget_alone_was_asked_for(game: Path, tmp_path: Path) -> None:
    made = runs(tmp_path, "r")
    assert Platform().perf_gate(made)["status"] == "cannot_tell"
    assert Platform().perf_gate(made, use_baseline=False)["status"] == "pass"


def test_a_run_that_failed_fails_the_gate_and_is_no_baseline(game: Path, tmp_path: Path) -> None:
    made = [*runs(tmp_path, "r", 4), write(tmp_path, "crashed", status="fail")]
    assert Platform().perf_gate(made, use_baseline=False)["status"] == "fail"
    with pytest.raises(AaaError, match="cannot become a baseline"):
        Platform().perf_approve(made)


def test_a_percentile_needs_the_frames_for_it(tmp_path: Path) -> None:
    budget = perf_gate.Budget(tmp_path / "b.toml", limits={"frame_p99_ms": 100.0})
    short = records([perf([10.0] * 50, [5.0], [1.0])] * 5, "r")
    verdict = perf_gate.judge(short, budget, None)
    assert verdict["status"] == "cannot_tell" and "200 frames" in verdict["lines"][0]["note"]


def test_a_gpu_percentile_counts_the_frames_whose_timestamps_were_read(tmp_path: Path) -> None:
    budget = perf_gate.Budget(tmp_path / "b.toml", limits={"gpu_p95_ms": 100.0})
    for read, expected in ((20, "cannot_tell"), (60, "pass")):
        some = {**perf([10.0] * 600, [5.0], [1.0]), "gpu_frames": read}
        assert perf_gate.judge(records([some] * 5, "r"), budget, None)["status"] == expected


def test_hitches_are_counted_in_every_run(tmp_path: Path) -> None:
    budget = perf_gate.Budget(tmp_path / "b.toml", hitches=((25.0, 1.0),))
    smooth, rough = [10.0] * 300, [10.0] * 297 + [40.0] * 3
    for frames, expected in ((smooth, "pass"), (rough, "fail")):
        verdict = perf_gate.judge(records([perf(frames, [5.0], [1.0])] * 5, "r"), budget, None)
        assert verdict["status"] == expected
    assert verdict["lines"][0]["measured"] == 3


SOFTWARE = {
    "renderer": "forward_plus on llvmpipe (LLVM 20.1.2, 256 bits)",
    "hardware": {**RUN["hardware"], "gpu": "llvmpipe (LLVM 20.1.2, 256 bits)", "gpu_is_software": True},
}


def test_a_software_renderer_never_stands_for_the_gpu(game: Path, tmp_path: Path) -> None:
    """Far over every GPU limit or far under it: not checked, and said so."""
    platform = Platform()
    for prefix, scale in (("over", 30.0), ("under", 0.1)):
        report = platform.perf_gate(runs(tmp_path, prefix, scale=scale, **SOFTWARE), use_baseline=False)
        found = lines(report)
        for name in ("frame_median_ms", "gpu_median_ms", "pass:Shadows"):
            assert found[name]["status"] == "not_checked" and found[name]["headroom"] is None, found[name]
        assert found["process_median_ms"]["status"] == "pass" and report["software_renderer"]
        assert "software renderer" in "\n".join(report["report"])
    against = platform.perf_gate(runs(tmp_path, "new", **SOFTWARE), against=runs(tmp_path, "old", **SOFTWARE))
    assert lines(against, "baseline")["gpu_median_ms"]["status"] == "not_checked"
    assert lines(against, "baseline")["frame_median_ms"]["status"] == "pass"


def test_gpu_limits_alone_on_a_software_renderer_are_no_pass(game: Path, tmp_path: Path) -> None:
    (game / "perf" / "budgets" / "main.toml").write_text("[limits]\ngpu_median_ms = 14.0\n")
    assert Platform().perf_gate(runs(tmp_path, "r", **SOFTWARE), use_baseline=False)["status"] == "cannot_tell"


# --- refusals --------------------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("change", "named"),
    [
        ({"hardware": {**RUN["hardware"], "gpu": "OTHER"}, "renderer": "forward_plus on OTHER"}, "gpu"),
        ({"hardware": {**RUN["hardware"], "cpu": "OTHER"}}, "cpu"),
        ({"render_size": [1920, 1080]}, "resolution"),
        ({"quality": "low"}, "quality"),
        ({"engine_hash": "def"}, "engine build"),
        ({"debug_build": False}, "engine build"),
        ({"scene": "res://other.tscn"}, "scene"),
    ],
)
def test_runs_of_another_setup_are_refused(game: Path, tmp_path: Path, change: dict[str, Any], named: str) -> None:
    old, new = runs(tmp_path, "old"), runs(tmp_path, "new", **change)
    platform = Platform()
    with pytest.raises(AaaError) as error:
        platform.perf_gate(new, budget=str(game / "perf/budgets/main.toml"), against=old)
    assert error.value.code == "perf_mismatch" and named in error.value.details["differs"]
    with pytest.raises(AaaError) as error:  # mixed among the repeats
        platform.perf_gate([*old, new[0]], use_baseline=False)
    assert error.value.code == "perf_mismatch"
    platform.perf_approve(old)
    if named != "scene":  # another scene has its own baseline, or none
        with pytest.raises(AaaError) as error:  # and against the approved ones
            platform.perf_gate(new)
        assert error.value.code == "perf_mismatch"


def test_runs_recorded_otherwise_or_twice_are_refused(game: Path, tmp_path: Path) -> None:
    old = runs(tmp_path, "old")
    walked = perf([10.0] * 300, [9.0] * 300, [2.0] * 300)
    walked["conditions"]["during"] = "route"
    refused = [
        ([write(tmp_path, "walk", walked)], old, "perf_mismatch"),
        ([*old, old[0]], None, "bad_request"),
        (old, old, "bad_request"),
        ([*old, write(tmp_path, "later", revision="r2")], None, "perf_mismatch"),
        (["never"], None, "no_run"),
    ]
    for new, against, code in refused:
        with pytest.raises(AaaError) as error:
            Platform().perf_gate(new, against=against, use_baseline=False)
        assert error.value.code == code, new


def test_a_budget_for_another_setup_is_refused(game: Path, tmp_path: Path) -> None:
    budget = game / "perf" / "budgets" / "main.toml"
    made = runs(tmp_path, "r")
    for line in ('quality = "low"', 'resolution = "1280x800"', 'gpu = "OTHER"'):
        budget.write_text(f"[for]\n{line}\n{BUDGET}")
        with pytest.raises(AaaError) as error:
            Platform().perf_gate(made, use_baseline=False)
        assert error.value.code == "perf_mismatch"
    budget.write_text(f'[for]\ngpu = "3080"\nquality = "high"\nresolution = "2560x1440"\n{BUDGET}')
    assert Platform().perf_gate(made, use_baseline=False)["status"] == "pass"


@pytest.mark.parametrize(
    ("text", "code", "says"),
    [
        ("[limits]\nframe_medain_ms = 16", "bad_budget", "'frame_median_ms'"),
        ("[limit]\nframe_median_ms = 16", "bad_budget", "'limits'"),
        ("[limits]\nframe_median_ms = '16'", "bad_budget", "must be a number"),
        ("[limits]\nframe_median_ms = -1", "bad_budget", "above zero"),
        ("[limits]\nframe_median_ms = true", "bad_budget", "must be a number"),
        ("[limits]\nframe_median_ms = nan", "bad_budget", "must be a number"),
        ("limits = 3", "bad_budget", "must be a table"),
        ("[limits", "bad_budget", "Cannot read"),
        ("", "bad_budget", "sets no limit"),
        ("[[hitches]]\nmax = 0", "bad_budget", "over_ms"),
        ("[passes.Post]\nlimit_ms = 1", "bad_budget", "list of pass names"),
        ("[for]\nresolution = '4K'\n[limits]\ndraw_calls = 1", "bad_budget", "WIDTHxHEIGHT"),
        ("[limits]\ndraw_calls = 9\n[baseline]\ndetect_percent = 2", "bad_budget", "above tolerance_percent"),
        ("[passes]\n'Render Opaqe Pass' = 1.0", "unknown_pass", "'Render Opaque Pass'"),
        ("[passes]\n'other/Tone map' = 1.0", "unknown_pass", "'Tonemap'"),
    ],
)
def test_a_budget_with_a_mistake_is_an_error(game: Path, tmp_path: Path, text: str, code: str, says: str) -> None:
    (game / "perf" / "budgets" / "main.toml").write_text(text)
    with pytest.raises(AaaError) as error:
        Platform().perf_gate(runs(tmp_path, "r"), use_baseline=False)
    assert error.value.code == code and says in error.value.message, error.value.message


def test_pass_names_with_a_place_and_a_star(game: Path, tmp_path: Path) -> None:
    (game / "perf" / "budgets" / "main.json").write_text(
        json.dumps({
            "passes": {
                "opaque everywhere": {"limit_ms": 9, "passes": ["all/Render Opaque Pass", "Render Opaque Pass"]},
                "mirrors": {"limit_ms": 9, "passes": ["other/*"]},
                "probes": {"limit_ms": 9, "passes": ["frame/*ReflectionProbe*"]},
                "Glow": 1.0,
            }
        })
    )  # fmt: skip
    (game / "perf" / "budgets" / "main.toml").unlink()  # JSON does as well
    made = [write(tmp_path, f"r{index}") for index in range(5)]
    found = lines(Platform().perf_gate(made, use_baseline=False))
    assert found["pass:opaque everywhere"]["measured"] == pytest.approx(4.9), "4.5 in the main view, 0.4 in the other"
    assert found["pass:mirrors"]["measured"] == pytest.approx(0.4)
    assert found["pass:probes"]["measured"] == pytest.approx(0.1)
    assert found["pass:Glow"]["measured"] == 0 and found["pass:Glow"]["note"] == "did not run"


def test_the_shipped_budgets_are_sound() -> None:
    files = list((ROOT / "game" / "perf" / "budgets").iterdir())
    assert files
    for path in files:
        perf_gate.check_pass_names(perf_gate.load_budget(path), set())


# --- interfaces ------------------------------------------------------------------------------------------------------


def test_cli_exit_codes(game: Path, tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    old, new = runs(tmp_path, "old"), runs(tmp_path, "new", scale=1.2)
    assert cli.main(["perf-gate", *old, "--no-baseline"]) == 0
    out = capsys.readouterr()
    assert json.loads(out.out)["status"] == "pass" and "PERF GATE: PASS" in out.err
    assert cli.main(["perf-gate", *new, "--against", *old]) == 1
    assert cli.main(["perf-gate", *old]) == 3, "no baseline approved: it cannot tell"
    assert cli.main(["perf-gate", *old[:3], "--no-baseline"]) == 3
    assert cli.main(["perf-gate", *old, "--approve", "--note", "ok"]) == 0
    assert cli.main(["perf-gate", *new]) == 1
    assert cli.main(["perf-gate", "never"]) == 2
    (game / "perf" / "budgets" / "main.toml").write_text("[limits]\nx = 1")
    capsys.readouterr()
    assert cli.main(["perf-gate", *old]) == 2
    assert json.loads(capsys.readouterr().out)["error"]["code"] == "bad_budget"
    with pytest.raises(SystemExit) as stopped:
        cli.main(["perf-gate", *old, "--approve", "--no-baseline"])
    assert stopped.value.code == 2


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


@pytest.mark.anyio
async def test_the_mcp_tools_are_the_same_gate(game: Path, tmp_path: Path) -> None:
    old, new = runs(tmp_path, "old"), runs(tmp_path, "new", scale=1.2)
    async with Client(mcp_server.server) as client:
        approved = await client.call_tool("perf_approve", {"runs": old, "note": "ok"})
        assert not approved.is_error
        result = await client.call_tool("perf_gate", {"runs": new})
        assert json.loads(result.content[0].text)["status"] == "fail"
        refused = await client.call_tool("perf_gate", {"runs": ["never"]})
    assert refused.is_error and '"no_run"' in refused.content[0].text


# --- real runs -------------------------------------------------------------------------------------------------------

PROJECT = """config_version=5
[application]
config/name="small"
run/main_scene="res://main.tscn"
[autoload]
Harness="*res://addons/aaa_harness/harness.gd"
"""
SCENE = """[gd_scene format=3]
[ext_resource type="Script" path="res://main.gd" id="1"]
[node name="Main" type="Node3D"]
script = ExtResource("1")
"""
SCRIPT = """extends Node3D
func _process(_delta: float) -> void:
	OS.delay_usec({process})
func _physics_process(_delta: float) -> void:
	OS.delay_usec({physics})
"""


DRAWN = """[gd_scene format=3]
[ext_resource type="Script" path="res://main.gd" id="1"]
[sub_resource type="SphereMesh" id="1"]
[node name="Main" type="Node3D"]
script = ExtResource("1")
[node name="Ball" type="MeshInstance3D" parent="."]
position = Vector3(0, 0, -3)
mesh = SubResource("1")
[node name="Eye" type="Camera3D" parent="."]
[node name="Mirror" type="SubViewport" parent="."]
size = Vector2i(32, 32)
render_target_update_mode = 4
[node name="Eye" type="Camera3D" parent="Mirror"]
"""


def small_game(folder: Path, monkeypatch: pytest.MonkeyPatch, scene: str, process: int, physics: int) -> Path:
    for addon in ("aaa_harness", "aaa_core", "aaa_render"):
        shutil.copytree(ROOT / "game" / "addons" / addon, folder / "addons" / addon)
    (folder / "project.godot").write_text(PROJECT)
    (folder / "main.tscn").write_text(scene)
    (folder / "main.gd").write_text(SCRIPT.format(process=process, physics=physics))
    monkeypatch.setenv("AAA_PROJECT", str(folder))
    return folder


@pytest.mark.godot
@pytest.mark.render
def test_a_drawn_run_tells_the_view_from_the_mirror_and_costs_little(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    small_game(tmp_path / "small", monkeypatch, DRAWN, 2000, 0)
    platform = Platform()
    report = platform.playtest(shots=False, route=None, perf_seconds=4, resolution=(64, 64), quality="low")
    folder = tmp_path / "runs" / report["run"]["run_id"]
    summary = json.loads((folder / "perf.json").read_text())["perf"]
    record, _ = platform.gate.record(folder.name)
    assert not summary["conditions"]["vsync"] and record.capped == ""
    tonemap = {place: record.passes[place]["Tonemap"] for place in ("main", "other")}
    assert min(tonemap.values()) > 0, record.passes
    main = summary["viewports_gpu_ms"][summary["main_viewport"]]["median"]
    assert main == pytest.approx(summary["render_gpu_ms"]["median"], rel=0.15)
    assert summary["gpu_total_ms"]["median"] > main
    assert 2.0 <= summary["process_ms"]["median"] < summary["frame_ms"]["median"]
    assert record.values["video_memory_mb"] > 0 and record.values["draw_calls"] >= 1
    print(
        f"{summary['frames']} frames, median {summary['frame_ms']['median']:.2f} ms;",
        f"recording {summary['record_ms']['mean']:.4f} ms a frame, timestamps {summary['timestamp_read_ms']['median']}",
    )
    if summary["frames"] > 200:
        assert summary["record_ms"]["mean"] <= 0.1


@pytest.mark.godot
def test_a_stall_seeded_on_the_main_thread_of_a_real_game_fails(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    game = small_game(tmp_path / "small", monkeypatch, SCENE, process=2000, physics=1000)
    (game / "perf" / "budgets").mkdir(parents=True)
    (game / "perf" / "budgets" / "main.toml").write_text(
        "[limits]\nprocess_median_ms = 10.0\nphysics_median_ms = 8.0\nload_ms = 60000\nmain_thread_cpu_ms = 50\n"
    )
    platform = Platform()
    platform.perf_approve(repeats=5, seconds=1.0, headless=True)
    # The game itself changes, not a run's setting: runs with other settings are refused.
    (game / "main.gd").write_text(SCRIPT.format(process=20000, physics=1000))
    report = platform.perf_gate(repeats=5, seconds=1.0, headless=True)
    print("\n".join(report["report"]))
    assert report["status"] == "fail"
    budget, baseline = lines(report), lines(report, "baseline")
    assert budget["process_median_ms"]["status"] == "fail" and budget["process_median_ms"]["measured"] >= 20
    assert baseline["process_median_ms"]["status"] == "fail"
    # The stall is booked where it is: the physics step holds its own 1 ms, and a wait is no time on the CPU.
    assert 1.0 <= budget["physics_median_ms"]["measured"] < 5.0 and budget["physics_median_ms"]["status"] == "pass"
    if budget["main_thread_cpu_ms"]["measured"] is not None:  # Linux
        assert budget["main_thread_cpu_ms"]["measured"] < 10.0
    summaries = [json.loads((tmp_path / "runs" / run / "perf.json").read_text())["perf"] for run in report["runs"]]
    cost = statistics.median(summary["record_ms"]["mean"] for summary in summaries)
    print(f"recording costs {cost:.4f} ms a frame")
    assert cost <= 0.1
    assert all(summary["first_frame_ms"] > 0 for summary in summaries)
