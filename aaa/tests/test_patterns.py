"""Clothes as flat patterns: drawing them from measurements and cutting them into triangles."""

from __future__ import annotations

import copy
import json
import sys
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).parents[1] / "blender" / "character"))
import patterns

WOMAN = {"chest": 0.88, "neck": 0.32, "stature": 1.70, "waist": 0.72, "hips": 0.96, "shoulders": 0.316}
MAN = {"chest": 1.00, "neck": 0.38, "stature": 1.80, "waist": 0.85, "hips": 0.97, "shoulders": 0.36}


def test_a_length_is_arithmetic_and_nothing_else() -> None:
    known = {"chest": 0.88, "front.neck": 0.14}
    assert patterns.value("chest / 4 + 0.02", known) == pytest.approx(0.24)
    assert patterns.value("-max(front.neck, 0.1) * 2", known) == pytest.approx(-0.28)
    for text in ("__import__('os')", "chest.real", "waist", "chest ** 9", "[1][0]", "'a'"):
        with pytest.raises(ValueError, match="cannot work out"):
            patterns.value(text, known)


@pytest.mark.parametrize("name", ["t_shirt", "t_shirt_fitted"])
@pytest.mark.parametrize("who", [WOMAN, MAN])
def test_sewn_edges_are_as_long_as_each_other(who: dict[str, float], name: str) -> None:
    shirt = patterns.load(name, who)
    edges = {(piece, edge): line for piece, outline in shirt.outlines.items() for edge, line in outline}
    for one, other, _ in shirt.seams:
        long = patterns.length(edges[one]) / patterns.length(edges[other])
        # The band is cut shorter than the neckline, so that it lies close.
        assert (
            long == pytest.approx(0.95 if "band" in one[0] and one[1] != "end+" else 1.0, abs=0.06) or "end" in one[1]
        )
    caps = sum(patterns.length(edges["sleeve+", edge]) for edge in ("cap_front", "cap_back"))
    holes = sum(patterns.length(edges[piece, "armhole+"]) for piece in ("front", "back"))
    assert caps == pytest.approx(1.02 * holes, rel=1e-3), "the sleeve's cap is eased into the armhole"


def test_a_bigger_chest_makes_a_wider_shirt_and_not_a_longer_one() -> None:
    plain, wide = (patterns.load("t_shirt", WOMAN | {"chest": chest}) for chest in (1.00, 1.20))
    size = [np.ptp(np.concatenate([line for _, line in shirt.outlines["front"]]), axis=0) for shirt in (plain, wide)]
    assert size[1][0] - size[0][0] == pytest.approx(0.10, abs=1e-6)
    assert size[1][1] == pytest.approx(size[0][1])


def test_cloth_is_cut_into_even_triangles_that_seams_can_join() -> None:
    shirt = patterns.load("t_shirt", WOMAN)
    cloth = patterns.cut(shirt, 0.015)
    a, b, c = cloth.points[cloth.triangles].transpose(1, 0, 2)
    area = 0.5 * ((b[:, 0] - a[:, 0]) * (c[:, 1] - a[:, 1]) - (b[:, 1] - a[:, 1]) * (c[:, 0] - a[:, 0]))
    assert area.min() > 0.0, "all face the same way"
    for number, name in enumerate(cloth.names):
        line = np.concatenate([line[:-1] for _, line in shirt.outlines[name]])
        x, y = line.T
        whole = 0.5 * abs(x @ np.roll(y, -1) - y @ np.roll(x, -1))
        assert area[cloth.piece[cloth.triangles[:, 0]] == number].sum() == pytest.approx(whole, rel=0.02), name
    assert (cloth.sewn[:, 0] != cloth.sewn[:, 1]).all()
    assert len(np.unique(cloth.triangles)) == len(cloth.points), "no loose points"
    left = cloth.edges["front", "side+"]
    assert np.allclose(cloth.points[left[0]], [shirt.sizes["half"], shirt.sizes["under"]])
    # An armhole starts at the shoulder; a sleeve's back edge ends there.
    seam = next(i for i, (one, _, _) in enumerate(shirt.seams) if one == ("back", "armhole+"))
    first = cloth.sewn[cloth.seam == seam][0]
    assert np.allclose(cloth.points[first[1]], [0.0, 0.0]), "the top of the sleeve meets the shoulder"


def test_two_cuts_are_the_same() -> None:
    one, other = (patterns.cut(patterns.load("t_shirt", MAN), 0.02) for _ in range(2))
    assert one.points.tobytes() == other.points.tobytes() and np.array_equal(one.triangles, other.triangles)


def test_mistakes_in_a_garment_are_named() -> None:
    garment = json.loads((patterns.GARMENTS / "t_shirt.json").read_text())
    wrong = copy.deepcopy(garment)
    wrong["seams"][0][1] = "back.collar"
    with pytest.raises(ValueError, match="back has no edge collar"):
        patterns.draw(wrong, WOMAN)
    wrong = copy.deepcopy(garment)
    wrong["fits"]["bicep"]["between"] = [0.4, 0.5]
    with pytest.raises(ValueError, match=r"no bicep between 0\.4 and 0\.5"):
        patterns.draw(wrong, WOMAN)


def test_the_neckline_runs_on_over_the_shoulder_seam_without_a_corner() -> None:
    shirt = patterns.load("t_shirt", WOMAN)
    whole = 0.0
    for piece in ("front", "back"):
        edges = dict(shirt.outlines[piece])
        neck, shoulder = edges["neck+"][-2] - edges["neck+"][-1], edges["shoulder+"][1] - edges["shoulder+"][0]
        whole += np.degrees(np.arccos(neck @ shoulder / np.linalg.norm(neck) / np.linalg.norm(shoulder)))
    assert whole == pytest.approx(180.0, abs=6.0)
