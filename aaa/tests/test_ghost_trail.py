"""GHOST in pixels (P1, `aaa ghost-trail`): the anti-aliasing test scene's moving bar leaves no trail under TAA (opaque)
and none without history; a transparent bar still does."""

from __future__ import annotations

from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot
from aaa_platform.service import Platform

pytestmark = [pytest.mark.godot, pytest.mark.render]


def test_taa_leaves_no_trail_behind_a_moving_bar(settings: Settings, tmp_path: Path) -> None:
    report = Platform(settings).ghost_trail(out=str(tmp_path / "ghost"))  # all four modes
    trails = {mode: run["trail_px"] for mode, run in report["modes"].items()}
    print("GHOST", trails, {mode: run["trail_mean_difference"] for mode, run in report["modes"].items()})
    assert trails["off"] == trails["fxaa"] == trails["smaa"] == 0, "no history, no trail"
    assert all(run["noise_floor"] < 0.005 for run in report["modes"].values()), "settled frames agree on one phase"
    if ".official." in Godot(settings).version():
        assert trails["taa"] >= 8, "stock Godot 4.7 has no history rejection: if this fails, it got one; drop the skip"
        pytest.skip("stock Godot keeps the history of uncovered pixels (build the fork's aaa/4.7)")
    # With the history rejection (engine PR "TAA: reject the history of uncovered pixels"): 0 px at 2 to 16 px a frame
    # on llvmpipe (before: 37, 53, 74, 158; the RTX 3080 measured 125, 245, 445 at 4, 8, 16). The target is 2 px.
    assert trails["taa"] <= 2, "the bar leaves no trail of old history behind it"


def test_a_transparent_bar_still_trails_until_reactive_masks(settings: Settings, tmp_path: Path) -> None:
    """Transparent objects write no motion vectors, so the history rejection cannot see them (P1 step 2, reactive
    masks, is what fixes this); the test records that and fails the day it is fixed, so the number moves with it."""
    report = Platform(settings).ghost_trail(modes=["taa"], alpha=True, out=str(tmp_path / "ghost"))
    assert report["modes"]["taa"]["trail_px"] >= 8 * 5, report["modes"]["taa"]["trail_px"]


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
