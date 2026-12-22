"""Loose cable, tie wire and conduit (addons/aaa_rubble/loose_wire.gd), measured by wire_check.gd on a heap, on a bare
floor and hanging."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.mark.godot
@pytest.mark.parametrize("seed", [7, 13])
def test_loose_wire_lies_on_what_is_under_it(settings: Settings, monkeypatch: pytest.MonkeyPatch, seed: int) -> None:
    monkeypatch.delenv("AAA_RUBBLE_SCALE")
    lines = Platform(settings).build("res://addons/aaa_rubble/wire_check.gd", [str(seed)])["lines"]
    line = next(line for line in lines if line.startswith("BUILD WIRE "))
    wire: dict[str, Any] = json.loads(line.removeprefix("BUILD WIRE "))

    for place in ("heap", "floor"):
        laid = wire[place]
        assert (laid["cables"], laid["tangles"], laid["conduits"]) == (6, 3, 1)
        assert laid["draws"] == 2, "one mesh, and one for the dark under it"
        assert 5_000 < laid["triangles"] < 60_000
        assert laid["flipped"] == 0 and laid["outside"] <= 0
        assert laid["crossing_contacts"] > 0, "strands lie on each other"
        assert laid["deepest_overlap"] < 0.3, "and not in each other (share of the two radii; thinning costs a little)"
    # On a floor: nothing under it, and a cable leaves it only to climb over another one.
    assert -1e-5 < wire["floor"]["lowest"] < 0.001
    assert wire["floor"]["longest_free"] < 0.25 and wire["floor"]["highest_above_ground"] < 0.08
    # On soil that slopes, under a node that is moved and turned: never buried in it, and mostly lying on it.
    lowest, middle = wire["bank_gaps"]
    assert lowest > -0.002 and middle < 0.01
    # On a heap it bridges the hollows between pieces up to 25 cm big, and no more.
    assert wire["heap"]["longest_free"] < 0.6 and wire["heap"]["highest_above_ground"] < 0.26
    assert wire["heap"]["lowest"] > -0.1, "roots are dug in, not under the floor by more than that"
    # Two long cables from 2.5 m up reach the floor and lie on along it; the third is held at both ends.
    ends = wire["hanging_ends"]
    assert wire["hanging"]["hanging"] == 3 and wire["hanging"]["lowest"] > -1e-5
    assert all(top == pytest.approx(2.5) and foot < 0.03 for top, foot, _ in ends[:2])
    assert ends[2][:2] == pytest.approx([2.4, 2.2])
    assert wire["dangling_lowest"] > 0.6, "at most 1.8 m of cable from 2.5 m ends in the air"
    assert wire["repeats"] and wire["seed_matters"] and wire["nodes_when_empty"] == 0
