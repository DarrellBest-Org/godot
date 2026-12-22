"""AaaVine: what it holds, where it lets go, and that a seed repeats."""

import json

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.mark.godot
def test_a_vine_grips_wraps_hangs_and_repeats(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_foliage/vine_check.gd")["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD VINE "))[len("BUILD VINE ") :])
    a, b, other, hang, dead = (stats[k] for k in ("a", "b", "other", "hang", "dead"))
    assert a == b and a["digest"] != other["digest"], "one seed gives the same plant"
    for vine in (a, other):
        assert vine["leaves"] > 200 and vine["stems"] > 0 and vine["nodes"] > 0
        assert "0,0,1" in vine["faces"], "it climbs the pier's front"
        assert {"1,0,0", "-1,0,0", "0,1,0"} & set(vine["faces"]), "and turns round an edge of it"
        assert vine["sunk"] < 0.02 * vine["leaves"], "no leaf grows into the wall"
        assert vine["lowest"] > -0.05
    assert hang["highest"] > 3.0 and hang["below_shelf"] > 50, "past the shelf's edge the shoots hang"
    assert dead["mean_row"] > a["mean_row"] + 1.0, "a dying plant shows its yellow and brown leaves"
    assert dead["leaves"] < a["leaves"], "and has lost some"
