"""The pool deck has no holes: every point of the hall floor outside the basin is solid to a ray cast down.

The basin's long edges sit at z = +-3, off the deck's 2 m grid, so the grid left a 0.65 m slit behind the coping
along both sides: open to the outside (light leaked into the bake, +1.6 stops on view_2's basin wall) and to a
player, who fell through it (2026-12-21: 504 of 2640 points on the old scene, 0 now).
"""

from __future__ import annotations

from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.reference import tagged


@pytest.mark.godot
def test_the_pool_deck_is_solid_everywhere_outside_the_basin(settings: Settings) -> None:
    from aaa_platform import process

    probe = Path(__file__).parent / "gdscripts" / "deck_holes.gd"
    run = process.run(
        [
            str(settings.require_godot()),
            "--headless",
            "--path",
            str(settings.require_project()),
            "--audio-driver",
            "Dummy",
            "--script",
            str(probe),
            "--",
            "res://slices/pool/pool.tscn",
            # The hall inside its walls (24 x 12 m, 0.25 m in from them), every 0.25 m; the basin is meant to be open.
            "-10.75",
            "10.75",
            "-5.75",
            "5.75",
            "0.25",
            "-8,8,-3,3",
        ],
        timeout=300,
    )
    lines = run.lines_with("HOLES ")
    assert lines, run.output[-2000:]
    result = tagged(lines, "HOLES")
    print("deck holes:", result)
    assert result["checked"] > 2000, "the probe must cover the deck"
    assert result["holes"] == 0, f"points with no deck under them: {result['first']}"
