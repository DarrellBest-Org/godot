"""The litter kit (game/addons/aaa_litter): litter_check.gd lays fields headless and reports what came out."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.mark.godot
def test_litter_is_seeded_rests_on_the_ground_and_stays_in_its_area(settings: Settings) -> None:
    def litter(seed: int) -> dict[str, Any]:
        lines = Platform(settings).build("res://addons/aaa_litter/litter_check.gd", [str(seed)])["lines"]
        line = next(line for line in lines if line.startswith("BUILD LITTER "))
        stats: dict[str, Any] = json.loads(line.removeprefix("BUILD LITTER "))
        return stats

    first, again, other = litter(7), litter(7), litter(8)
    assert first == again and first["repeats"], "a seed lays the same litter, in one run and the next"
    assert first["fingerprint"] != other["fingerprint"], "another seed lays other litter"
    for stats in (first, other):
        asked = {"sheets": 26, "scraps": 60, "newspapers": 5, "cards": 7, "boxes": 1, "bags": 3}
        laid = sum(stats[kind] for kind in asked)
        assert all(0 < stats[kind] <= count for kind, count in asked.items())
        assert laid + stats["skipped"] == sum(asked.values()) and stats["skipped"] <= 5
        # Cost: one MultiMesh a variant (32) and the contact blots, whatever the counts.
        assert stats["multimeshes"] <= 33 and stats["triangles"] < 120_000
        assert stats["outside"] <= 0 and stats["corners_in_clear_box"] == 0
        # On the floor: nothing under it, nothing hanging over what it lies on.
        assert stats["deepest"] <= 0.0005 and stats["lowest"] < 0.003
        assert stats["widest_gap"] < 0.021
        assert stats["alone_hover"] < 0.003 and stats["alone_sunk"] < 0.0005
        assert stats["slope_pieces"] > 20 and stats["slope_deepest"] < 0.006, "tilted with the ground, not sunk in it"
        assert stats["near_wall"] > 1.3 * stats["near_wall_even"], "litter drifts against the wall"
        assert stats["shapes"] == stats["bags"] and stats["bodies"] == 1 and stats["bodies_when_off"] == 0
        assert stats["nodes_when_empty"] == 0
    # A fold is a reflection: crumpled paper keeps the area of the flat sheet. A rolled one gives a little.
    areas = first["sheet_areas"]
    assert areas[4:8] == pytest.approx([1.0] * 4, abs=1e-3)
    assert all(0.9 < area < 1.1 for area in areas), areas
