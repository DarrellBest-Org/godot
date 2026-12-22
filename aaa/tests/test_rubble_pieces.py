"""Heaps made of the scanned brick and stucco pieces (addons/aaa_rubble/pieces) in the engine."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.mark.godot
def test_heaps_of_scanned_pieces(settings: Settings, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("AAA_RUBBLE_SCALE", raising=False)  # the pieces' scales need the whole heap
    lines = Platform(settings).build("res://addons/aaa_rubble/piece_check.gd", [])["lines"]
    line = next(line for line in lines if line.startswith("BUILD PIECES "))
    report: dict[str, Any] = json.loads(line.removeprefix("BUILD PIECES "))

    assert len(report["levels"]) == 28
    assert all(levels == [3, 3, 2] for levels in report["levels"].values()), "a piece lacks a distant version"
    assert report["off_middle"] < 0.001

    heap = report["heap"]
    assert heap["pieces"] == 28 and heap["kinds"]["brick"] > 50 and heap["kinds"]["plaster"] > 50
    assert heap["kinds"]["concrete"] > 0, "kinds without a set keep the kit's shapes"
    for name, (low, high) in report["scales"].items():
        assert high < (2.07 if name.startswith(("stucco", "plaster")) else 1.14), f"{name} was blown up"
        if "chip" not in name and "shard" not in name:
            assert low > (0.87 if name.startswith("brick") else 0.67), f"{name} was shrunk"
    assert len(report["scales"]) > 20, "most pieces are used"

    assert report["repeats"], "a seed gives one heap"
    assert report["threaded_matches"], "prepare_offline_data() gives the heap generate() does"
    assert report["bank_into_wall"] < 0.002
