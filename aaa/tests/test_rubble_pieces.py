"""Heaps made of the scanned pieces (addons/aaa_rubble/pieces) in the engine."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

# How far a piece of each set may be scaled from its real size (its `stretch`, give or take 3%).
SCALES = {
    "brick": (0.87, 1.14),
    "block": (0.96, 1.04),
    "stucco": (0.67, 2.07),
    "plaster": (0.67, 2.07),
    "concrete": (0.72, 1.45),
    "timber": (0.67, 1.3),
    "rooftile": (0.9, 1.11),
    "litter": (0.74, 1.26),
    "shingle": (0.82, 1.24),
}


@pytest.mark.godot
def test_heaps_of_scanned_pieces(settings: Settings, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("AAA_RUBBLE_SCALE", raising=False)  # the pieces' scales need the whole heap
    lines = Platform(settings).build("res://addons/aaa_rubble/piece_check.gd", [])["lines"]
    line = next(line for line in lines if line.startswith("BUILD PIECES "))
    report: dict[str, Any] = json.loads(line.removeprefix("BUILD PIECES "))

    assert len(report["triangles"]) == 90
    for name, (near, mid, far) in report["triangles"].items():
        assert near > (1.5 if name.startswith("litter") else 2) * mid and mid > far, name
    assert report["levels"] == [[3, 2, 1]] * 7, "a batch lacks a distant version"
    assert report["off_middle"] < 0.001

    heap = report["heap"]
    assert heap["pieces"] == 90 and heap["kinds"]["brick"] > 50 and heap["kinds"]["plaster"] > 50
    assert heap["kinds"]["concrete"] > 0, "concrete comes from its set"
    assert heap["kinds"]["timber"] > 50, "timber comes only from a set"
    assert heap["kinds"]["roof_tile"] > 50, "so does roof tile"
    assert heap["kinds"]["shingle"] > 50, "and shingles"
    assert heap["kinds"]["tile"] > 0, "kinds without a set keep the kit's shapes"
    assert heap["multimeshes"] < 45, "the shapes of a set are drawn together"
    for name, (low, high) in report["scales"].items():
        lowest, highest = SCALES[name.split("_")[0]]
        assert high < highest, f"{name} was blown up"
        if not any(crumb in name for crumb in ("chip", "shard", "splinter", "scrap")):
            assert low > lowest, f"{name} was shrunk"
    assert len(report["scales"]) > 20, "most pieces are used"

    assert report["repeats"], "a seed gives one heap"
    assert report["threaded_matches"], "prepare_offline_data() gives the heap generate() does"
    assert report["bank_into_wall"] < 0.002

    litter = report["litter"]
    assert litter["counted"] == litter["handfuls"] > 100, "the stats count what lies there"
    assert 0 < litter["large"] < 0.15 * litter["handfuls"], "a few rags and sheets"
    assert litter["draws"] <= 12 and litter["draws_with_shadow"] <= 8, "litter is cheap: a few draws a cell"
    assert litter["over"] < 0.25 and litter["steepest"] < 55, "it lies on the heap"
    assert litter["rest_unchanged"], "the heap under it is the one without it"

    on_floor, on_slab, let_down = report["slabs"]
    assert on_floor == pytest.approx(0.05), "a piece that lies stays"
    assert on_slab == pytest.approx(0.15, abs=0.02), "a piece in the air comes down on the one below"
    assert let_down == pytest.approx(0.05, abs=0.02), "or on the floor"
    assert report["fines_slope"] < 1.5, "the fines stand up in cones between the pieces"
