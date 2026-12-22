"""PASS-MS: `--perf` runs report every render pass's GPU time per viewport, from Godot's own timestamps."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.reference import tagged
from aaa_platform.service import Platform


def _perf(report: dict[str, Any]) -> dict[str, Any]:
    """The perf step's summary in a playtest report."""
    step = next(step for step in report["steps"] if step.get("step") == "perf")
    found = [value for value in step.values() if isinstance(value, dict) and "passes_gpu_ms" in value]
    return found[0] if found else step


@pytest.mark.godot
@pytest.mark.render
def test_perf_reports_each_render_pass_and_they_add_up_to_the_frame(settings: Settings) -> None:
    report = Platform(settings).godot.playtest(
        shots=False, route=None, perf_seconds=3, resolution=(1280, 720), scene="res://slices/pool/pool.tscn"
    )
    # The pool draws more than Godot's default 256 timestamps a frame (two viewports): the project raises the limit.
    assert report["status"] == "pass" and report["log"]["error_count"] == 0, report["log"]["errors"][:2]
    perf = _perf(report)
    passes = {row["pass"]: row for row in perf["passes_gpu_ms"]}
    main = perf["main_viewport"]
    assert main, perf  # no timestamps: the run was not started with --gpu-profile
    measured = perf["render_gpu_ms"]["median"]
    summed = perf["viewports_gpu_ms"][main]["median"]
    print(
        f"timestamp read {perf['timestamp_read_ms']['median']:.3f} ms a frame;",
        f"main {main}: passes sum {summed:.3f} ms vs measured GPU {measured:.3f} ms;",
        {key: round(row["median"], 3) for key, row in list(passes.items())[:6]},
    )
    for name in ("Render Opaque Pass", "Render Depth Pre-Pass", "Render Directional/SpotLight Shadows", "Tonemap"):
        assert f"{main}/{name}" in passes, sorted(passes)
    # The passes cover the frame (by Godot's own print rule, scope markers aside): their sum matches Godot's own
    # GPU time for the viewport within 5 %.
    assert summed == pytest.approx(measured, rel=0.05)
    # Slowest first.
    medians = [row["median"] for row in perf["passes_gpu_ms"]]
    assert medians == sorted(medians, reverse=True)


@pytest.mark.godot
def test_frames_slower_than_the_window_are_still_recorded(settings: Settings) -> None:
    """A 3 s recording on a software renderer came back empty: one slow frame used up its whole timer."""
    probe = Path(__file__).parent / "gdscripts" / "perf_stall.gd"
    game = str(settings.require_project())
    run = process.run(
        [str(settings.require_godot()), "--headless", "--path", game, "--script", str(probe)], timeout=120
    )
    lines = run.lines_with("PERF_STALL ")
    assert lines, run.output[-2000:]
    result = tagged(lines, "PERF_STALL")
    assert result["frames"] >= 5 and result["median_ms"] > 250, result
