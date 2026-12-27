"""What still stands after a break (addons/aaa_destruction): AaaSupportGraph alone, and AaaStructure in physics."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

# Milliseconds on one core of a 2020 desktop. The tests allow twice that, for a slow or busy test machine.
BUILD_200_MS = 5.0
HIT_200_MS = 0.5
HIT_5000_MS = 5.0
FIRST_HIT_MS = 5.0  # the most expensive physics tick after the first hit on a building of 96 or 294 walls


@pytest.mark.godot
def test_pieces_without_support_come_down(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_destruction/support_check.gd")["lines"]
    prefix = "BUILD SUPPORT "
    report: dict[str, Any] = json.loads(next(x for x in lines if x.startswith(prefix)).removeprefix(prefix))

    # The graph alone. A whole wall stands, a hole leaves the rest standing, and without a base nothing hangs.
    for row in report["graph"]:
        assert row["pieces"] == 200 and row["links"] > 400
        assert row["whole_down"] == 0, row
        assert row["hole_hit"] > 10 and row["hole_down"] == 0, row
        assert row["base_fallen"] == row["base_before"] > 100 and row["base_left"] == 0, row
    assert report["own_weight"]["walls"] > 200 and report["own_weight"]["came_down"] == 0
    beams = {row["length_m"]: row["down_share"] for row in report["beams"]}
    assert all(share == 0.0 for length in (1.0, 2.0, 3.0) for share in beams[length]), beams
    assert all(share > 0.5 for share in beams[6.0]), "a 6 m beam fixed at one end must come down"

    # Solving only what changed gives the same pieces, levels and loads as solving everything, to the bit.
    incremental = report["incremental"]
    assert incremental["rounds"] > 100 and incremental["came_down"] > 50 and incremental["different"] == 0

    # A wall nobody touched has no graph, no pieces and runs nothing, and a broken one goes quiet again.
    untouched = report["untouched"]
    assert untouched["running"] == 0 and untouched["pieces"] == 0
    assert not untouched["graph"] and not untouched["building_graph_after_other_hit"]
    assert untouched["held"] > 0 and untouched["quiet_again"]

    for row in report["base_shot_out"]:
        assert row["hanging"] == 0 and row["highest_m"] < 2.0, row
        assert row["collapsed"]["signals"] >= 1 and row["collapsed"]["pieces"] > 50 and row["collapsed"]["finite"]
    hole = report["hole"]
    assert 90 < hole["held"] < hole["pieces"] and hole["held_after"] == hole["held"]
    assert hole["collapsed"]["signals"] == 0

    beam = report["body_beam"]
    assert beam["short"]["held_after"] == beam["short"]["held"] > 0
    assert 0 < beam["long"]["held_after"] < 30, beam
    assert beam["long"]["left"] == beam["long_again"]["left"], "same seed and hit must leave the same pieces"

    stacked = report["stacked"]
    assert stacked["high_whole_after_hole"], "a small hole must not cut the wall above"
    assert stacked["high_broken"] and stacked["high_held"] == 0 and stacked["high_highest_m"] < 3.0, stacked
    assert stacked["low_hanging"] == 0 and stacked["aside_whole"] and stacked["quiet_again"]
    assert stacked["collapsed"]["signals"] >= 2 and stacked["collapsed"]["pieces"] > 60

    # A slab on two walls loses one: 2 m past the other wall holds, 5 m comes down but for the end on the wall.
    slab = report["slab"]
    assert all(row["left_whole"] and row["slab_cut"] for row in slab.values())
    assert slab["2"]["slab_held"] == slab["2"]["slab_pieces"]
    assert 0 < slab["5"]["slab_held"] < slab["5"]["slab_pieces"] / 2, slab

    assert report["freed"] == {"passed": 4, "orphans": 0}
    moved = report["reparent"]
    assert moved["held"] == moved["in_building"] == moved["back"] > 0 and moved["in_air"] == 0
    alone = report["left_alone"]
    assert alone["no_support_hanging"] > 10 and alone["low_hanging"] == 0 and alone["sign_whole"]
    assert report["second_hit"] == {"in_time": True, "broken": 2}

    cost = report["cost"]
    for name, spread in cost.items():
        if name.endswith("_ms"):
            print(name, {key: round(value, 3) for key, value in spread.items()})
    print(f"{cost['memory_bytes_per_piece']:.0f} bytes a piece, {cost['memory_measured_bytes_per_piece']:.0f} measured")
    print(f"{cost['wall_block_bytes_per_piece']:.0f} bytes a piece kept by a cut wall")
    assert cost["build_on_main"] == 0 and cost["big_pieces"] == 5000
    assert cost["build_200_ms"]["median"] < 2 * BUILD_200_MS
    assert cost["hit_200_ms"]["p90"] < 2 * HIT_200_MS
    assert cost["hit_5000_ms"]["p90"] < 2 * HIT_5000_MS
    assert cost["memory_bytes_per_piece"] < 400

    # A large building goes into the graph over several ticks, with the joints that comparing all its walls gives.
    for walls, joints in (("96", 148), ("294", 469)):
        large = report["large"][walls]
        print(
            walls, "walls", large["ticks"], "ticks", {key: round(value, 3) for key, value in large["tick_ms"].items()}
        )
        assert large["different"] == 0 and large["joints"] == joints, large
        assert large["tick_ms"]["median"] < 2 * FIRST_HIT_MS, large
    mixed = report["mixed"]
    assert mixed["different"] == 0 and mixed["joints"] > 100 and mixed["wide"] == 3, mixed
    # Hits and freed walls count in the same way while it is still being added.
    assert report["while_adding"] == {
        "in_time": True,
        "high_down": [0, 20, 39],
        "high_held": 0,
        "low_broken": [10, 20],
        "quiet_again": True,
    }
