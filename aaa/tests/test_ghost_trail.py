"""GHOST in pixels (P1, `aaa ghost-trail`): the anti-aliasing test scene's moving bar leaves a trail under TAA and
none without history."""

from __future__ import annotations

from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

pytestmark = [pytest.mark.godot, pytest.mark.render]


def test_taa_leaves_a_trail_behind_a_moving_bar_and_no_aa_or_fxaa_does_not(settings: Settings, tmp_path: Path) -> None:
    report = Platform(settings).ghost_trail(out=str(tmp_path / "ghost"))  # all four modes
    trails = {mode: run["trail_px"] for mode, run in report["modes"].items()}
    print("GHOST", trails, {mode: run["trail_mean_difference"] for mode, run in report["modes"].items()})
    assert trails["off"] == trails["fxaa"] == trails["smaa"] == 0, "no history, no trail"
    assert all(run["noise_floor"] < 0.005 for run in report["modes"].values()), "settled frames agree on one phase"
    # Measured (RTX 3080, 2026-12-21): TAA 245 px at 8 px a frame (about 30 frames of motion; 4 px a frame: 125,
    # 16: 445; a transparent bar: 215), no AA, FXAA and SMAA 0. The software renderer (llvmpipe) measures about 53 px,
    # so the floor is 5 frames of motion, which both clear.
    assert trails["taa"] >= 8 * 5, "Godot's TAA leaves the bar's history over the striped board for many frames"
    assert 5 <= report["modes"]["taa"]["trail_frames"] <= 39, "within the 40 frames of motion"


def test_ghost_trail_refuses_bad_modes_and_speeds(settings: Settings) -> None:
    for kwargs in (
        {"modes": ["dlss"]},
        {"modes": ["taa", "taa"]},
        {"speed": 0.0},
        {"speed": 40.0},
        {"speed": float("nan")},
    ):
        with pytest.raises(AaaError):
            Platform(settings).ghost_trail(**kwargs)  # type: ignore[arg-type]
