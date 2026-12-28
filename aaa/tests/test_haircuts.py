"""Haircuts as data (aaa/blender/character/haircut.py, cuts/): files say it all, no cut needs code. No Blender."""

from __future__ import annotations

import json
import re
from dataclasses import replace
from pathlib import Path

import numpy as np
import pytest

from test_hair import SKINS, WHO, _grow, _Head, _no_lashes  # noqa: F401

import groom  # isort: skip
import haircut  # isort: skip
import hairdo  # isort: skip
import person  # isort: skip

CODE = Path(haircut.__file__).parent
SKULL = hairdo.Skull(_Head.landmarks, 15.2)
OLD = ("bald", "buzz", "crop", "short", "swept", "long", "tied", "curly", "coily")
PLAITED = ("box_braids", "cornrows", "locs", "twists")


def _scalp(style: str, **settings: object) -> np.ndarray:
    return _grow(hair_style=style, beard=1.0, beard_length=2.0, **settings)["scalp"].points  # grown for test_hair too


def _length(points: np.ndarray) -> np.ndarray:
    return np.linalg.norm(np.diff(points, axis=1), axis=2).sum(1)


def test_there_are_the_old_cuts_and_many_new_ones() -> None:
    names = set(haircut.names())
    assert set(OLD) <= names and len(names - set(OLD)) >= 10
    for name in names:
        assert haircut.load(name).about, f"{name} says what it is"


def test_no_cut_is_named_in_the_code() -> None:
    for path in CODE.glob("*.py"):
        text = path.read_text(encoding="utf-8")
        for name in set(haircut.names()) - {"long", "short", "crop"}:  # words of their own
            assert not re.search(rf'hair_style (==|in|!=).*"{name}"', text), f"{path.name} has code for {name}"
        assert "who.hair_style ==" not in text


@pytest.mark.parametrize("style", [name for name in haircut.names() if name != "bald"])
def test_hair_keeps_clear_of_the_eyes_and_the_skin(style: str) -> None:
    points = _scalp(style)
    m = _Head.landmarks
    for eye in (m[36:42], m[42:48]):
        off = points - eye.mean(0)
        over = (np.abs(off[..., 0]) < 1.4) & (np.abs(off[..., 1]) < 0.5) & (off[..., 2] > 0.0)
        assert over.any(1).sum() == 0
    tall, _ = groom._surface(SKINS).above(points[:, 1:])
    assert tall.min() > -0.1, "in the head"


def test_hair_is_cut_at_a_landmark() -> None:
    heights = hairdo.landmarks(SKULL)
    bob = _scalp("bob")
    long = bob[_length(bob) > 10.0]
    assert len(long) > 10_000
    assert abs(np.median(long[:, -1, 1]) - heights["chin"]) < 1.0, "a bob ends at the chin"
    assert np.quantile(long[:, -1, 1], 0.9) - np.quantile(long[:, -1, 1], 0.1) < 3.0, "in one line"
    fringe = _scalp("long_fringe")
    round_, up = SKULL.angles(fringe[:, 0])
    front = (round_ < 25.0) & (up < 50.0)
    ends = np.median(fringe[front, -1, 1])
    assert abs(ends - heights["brow"]) < 1.2, "and a fringe at the brows"


def test_a_fade_goes_from_skin_to_hair() -> None:
    points = _scalp("skin_fade")
    round_, up = SKULL.angles(points[:, 0])
    length = _length(points)
    back = round_ > 115.0
    low, middle, high = (np.median(length[back & (up > a) & (up < a + 8.0)]) for a in (-25.0, -4.0, 14.0))
    assert low < 0.12 < middle < 0.8 < high


def test_long_hair_does_not_follow_the_guides_of_a_shaved_side() -> None:
    points = _scalp("undercut")
    length = _length(points)
    round_, up = SKULL.angles(points[:, 0])
    shaved = (points[:, 0, 0] < -3.0) & (up < 10.0) & (round_ > 50.0) & (round_ < 112.0)
    assert shaved.sum() > 1000 and length[shaved].max() < 1.0, "stubble stays stubble"
    assert np.median(length[up > 60.0]) > 8.0


def test_rows_lie_on_the_scalp() -> None:
    points = _scalp("cornrows")
    tall, _ = groom._surface(SKINS).above(points)
    _, up = SKULL.angles(points[:, 0])
    assert np.quantile(tall[up > -10.0], 0.99) < 1.3


@pytest.mark.parametrize("style", PLAITED)
def test_fibres_of_a_plait_belong_to_its_root(style: str) -> None:
    hair = _grow(hair_style=style, beard=1.0, beard_length=2.0)["scalp"]
    assert hair.stands is not None and hair.skin is not None
    tall, up = groom._surface(SKINS).above(hair.held)
    assert np.einsum("nx,nx->n", up, hair.skin).min() > 0.9, "and knows which way the skin faces there"
    assert np.abs(tall).max() < 1.0, "on the scalp, wherever along the plait a fibre starts"


def test_guides_are_spread_evenly() -> None:
    rng = np.random.default_rng(1)
    points = np.concatenate([rng.uniform(0.0, 20.0, (20_000, 2)), np.zeros((20_000, 1))], 1)

    def gaps(chosen: np.ndarray) -> float:
        from scipy.spatial import cKDTree

        return float(np.quantile(cKDTree(points[chosen]).query(points)[0], 0.99))

    even = gaps(hairdo.evenly(points, 400, hairdo.draws(1, "x")))
    assert even < 0.7 * gaps(rng.choice(len(points), 400, replace=False))


def test_a_hair_through_the_head_is_left_out() -> None:
    across = np.linspace([-9.0, 4.0, 0.0], [9.0, 4.0, 0.0], 12)
    over = np.linspace([-9.0, 16.0, 0.0], [9.0, 16.0, 0.0], 12)
    assert hairdo.outside(np.stack([across, over]), groom._surface(SKINS)).tolist() == [False, True]


def test_every_purpose_draws_for_itself() -> None:
    first = hairdo.draws(5, "scalp/ends").random(4)
    hairdo.draws(5, "scalp/something new").random(1000)
    assert np.array_equal(first, hairdo.draws(5, "scalp/ends").random(4))
    assert not np.array_equal(first, hairdo.draws(6, "scalp/ends").random(4))


def test_a_cut_of_ones_own_needs_no_code(tmp_path: Path) -> None:
    cut = {"about": "Mine.", "areas": [
        {"where": {"side": "left"}, "length": 6.0, "comb": {"left": 1, "down": 1}, "taper": False},
        {"length": 1.0},
    ]}  # fmt: skip
    (tmp_path / "mine.json").write_text(json.dumps(cut), encoding="utf-8")
    (tmp_path / "who.json").write_text(json.dumps({"seed": 5, "hair_style": "mine.json"}), encoding="utf-8")
    who = person.load(tmp_path / "who.json")
    points = groom.grow(*SKINS, _Head(), who)["scalp"].points
    length, left = _length(points), points[:, 0, 0] > 1.5
    assert np.median(length[left]) > 3.0 * np.median(length[points[:, 0, 0] < -1.5])


@pytest.mark.parametrize(
    ("cut", "message"),
    [
        ({"colour": 1}, "unknown colour"),
        ({"areas": [{"legnth": 3}]}, "area 1: unknown legnth"),
        ({"areas": [{"where": "elbow"}]}, "unknown elbow"),
        ({"areas": [{"where": "top"}]}, "all that is left"),
        ({"areas": [{"comb": {"sideways": 1}}]}, "unknown sideways"),
        ({"areas": [{"comb": {"tie": 1}}]}, "tie the cut does not have"),
        ({"areas": [{"length": 500}]}, "length must be"),
        ({"areas": [{"length": {"to": "knee"}}]}, "unknown knee"),
        ({"areas": [{"texture": "furry"}]}, "unknown furry"),
        ({"areas": [{"plait": {"kind": "rope"}}]}, "plait kind"),
    ],
)
def test_mistakes_in_a_cut_are_named(cut: dict, message: str) -> None:
    with pytest.raises(ValueError, match=message):
        haircut.parse("mine", cut)


def test_a_cut_without_a_length_on_top_refuses_another() -> None:
    with pytest.raises(ValueError, match="hair_length"):
        groom.grow(*SKINS, _Head(), WHO.__class__(hair_style="bob", hair_length=9.0))


def test_hair_beside_a_clipped_area_is_clipped_or_long(monkeypatch: pytest.MonkeyPatch) -> None:
    """Halfway between stubble and long hair, a hair is one or the other: the mean of both is a tangle."""
    wanted: list[np.ndarray] = []
    spread = hairdo.spread

    def watch(root: np.ndarray, length: np.ndarray, *rest: object) -> np.ndarray:
        wanted.append(length)
        return spread(root, length, *rest)

    monkeypatch.setattr(hairdo, "spread", watch)
    groom.grow(*SKINS, _Head(), WHO.__class__(hair_style="half_shaved"))
    length = wanted[0]
    assert (length < 0.6).sum() > 1000 and (length > 13.0).sum() > 1000
    # Down at the front hairline is up to 1.3 cm long.
    assert ((length > 1.35) & (length < 9.0)).sum() == 0


def test_hair_tied_low_reaches_its_band() -> None:
    """From the forehead the way to the nape goes round the head: hair as long as the straight line ends short of it."""
    cut = haircut.load("bun")
    assert cut.tie is not None
    knot = hairdo._knot(cut.tie, SKULL, groom._surface(SKINS))
    points = _scalp("bun")
    at = hairdo.places(points[:, 0], SKULL, WHO)
    front = (at["round"] < 60.0) & (at["edge"] > 2.0)  # behind the short hairs of the hairline
    away = np.linalg.norm(points[front, -1] - knot, axis=1)
    last = np.linalg.norm(np.diff(points[front], axis=1), axis=2)
    assert front.sum() > 1000 and np.quantile(away, 0.98) < 2.0
    assert np.quantile(last.max(1) / np.median(last, axis=1), 0.98) < 2.0, "nor is its end dragged there"


def test_a_ringlet_is_a_hollow_band_with_a_groove_between_its_turns() -> None:
    rng = np.random.default_rng(3)
    lock = np.repeat([0, 1], 300)
    root = np.stack([4.0 * lock, np.zeros(600), np.zeros(600)], 1) + rng.normal(0.0, 0.05, (600, 3)) * [1, 0, 1]
    straight = root[:, None] - np.linspace(0.0, 25.0, 200)[None, :, None] * [0.0, 1.0, 0.0]
    under = np.arange(600) % 10 == 0
    wound = hairdo.ringlet(straight, under, lock, np.array([0.9, 0.9]), np.array([2.5, 2.5]), 4.0, 0.6, rng)
    assert np.array_equal(wound[under], straight[under]), "hair beneath hangs as it did"
    assert np.abs(wound[:, 0] - straight[:, 0]).max() < 1e-9, "and it starts at the root"
    end = wound[(lock == 0) & ~under][:, -1][:, [0, 2]] - straight[lock == 0][:, -1][:, [0, 2]].mean(0)
    away = np.linalg.norm(end, axis=1)
    assert np.quantile(away, 0.1) > 0.4 and away.max() < 1.0, "a tube, open in the middle"
    angle = np.sort(np.arctan2(end[:, 1], end[:, 0]))
    gap = np.diff(np.append(angle, angle[0] + 2.0 * np.pi)).max() / (2.0 * np.pi)
    assert 0.25 < gap < 0.5, "0.6 of the turn has hair, the rest is the groove"


def test_even_steps_give_turns_the_points_they_need() -> None:
    t = np.linspace(0.0, 1.0, 400)
    straight = np.stack([np.zeros(400), -30.0 * t, np.zeros(400)], 1)
    turns = 2.0 * np.pi * 8.0 * np.maximum(t - 0.5, 0.0) * 2.0
    wide = np.where(t > 0.5, 1.0, 0.0)[:, None]
    curled = straight + wide * np.stack([np.cos(turns) - 1.0, np.zeros(400), np.sin(turns)], 1)
    out = hairdo.even_steps(np.stack([curled, straight]), 64)
    step = np.linalg.norm(np.diff(out, axis=1), axis=2)
    assert step[1] == pytest.approx(30.0 / 63.0) and step[0].max() < 1.1 * np.median(step[0])
    assert np.allclose(out[:, [0, -1]], np.stack([curled, straight])[:, [0, -1]])
    assert (out[0, :, 1] < -15.0).mean() > 0.7, "most of them lie where it turns"


def test_ringlets_turn_many_times() -> None:
    points = _scalp("ringlets")
    long = points[_length(points) > 25.0]
    down = np.abs(long[:, -1, 1] - long[:, len(long[0]) // 3, 1])
    way = np.linalg.norm(np.diff(long[:, len(long[0]) // 3 :], axis=1), axis=2).sum(1)
    assert np.median(way / down) > 1.6, "waves would hardly be longer than they hang"


@pytest.mark.parametrize("style", ["twists", "locs", "box_braids"])
def test_no_bare_crown_shows_between_plaits(style: str) -> None:
    points = _scalp(style)
    cell = 0.06  # looked at from straight above, on squares of 0.6 mm
    fine = np.concatenate([points[:, :-1] + (points[:, 1:] - points[:, :-1]) * k / 8.0 for k in range(8)], 1)
    top = SKULL.middle[[0, 2]]
    at = np.floor((fine.reshape(-1, 3)[:, [0, 2]] - top + 4.0) / cell).astype(int)
    size = int(8.0 / cell)
    at = at[((at >= 0) & (at < size)).all(1)]
    seen = np.zeros((size, size), bool)
    seen[at[:, 0], at[:, 1]] = True
    assert seen.mean() > 0.975, "the scalp shows through"


class _Shoulders:
    """What ``neck.Neck`` knows of a body: here a wide dome under the head, instead of the head's own neck."""

    middle, radii = np.array([0.0, -20.0, 0.0]), np.array([19.0, 9.0, 11.0])
    _turn, _rise = np.meshgrid(np.linspace(-np.pi, np.pi, 160), np.linspace(1.5, -0.6, 70))
    _ball = np.stack([np.sin(_turn) * np.cos(_rise), np.sin(_rise), np.cos(_turn) * np.cos(_rise)], -1).reshape(-1, 3)
    shoulders = middle + _ball * radii, hairdo.unit(_ball / radii)

    def place(self, points: np.ndarray) -> tuple[np.ndarray, ...]:
        return points[:, 1] + 8.0, np.zeros(len(points)), np.zeros(len(points))

    def under(self, points: np.ndarray) -> float:
        """Share of the points at their height that are more than 2 mm inside."""
        off = (points.reshape(-1, 3) - self.middle) / (self.radii - 0.2)
        low = points.reshape(-1, 3)[:, 1] < -11.0
        assert low.sum() > 1000, "hair that reaches them"
        return float((np.linalg.norm(off[low], axis=1) < 1.0).mean())


@pytest.mark.parametrize("style", ["long", "locs", "ringlets"])
def test_long_hair_lies_on_the_shoulders(style: str) -> None:
    who = replace(WHO, hair_style=style)
    body = _Shoulders()
    assert body.under(groom.grow(*SKINS, _Head(), who, body)["scalp"].points) < 0.003
    assert body.under(_scalp(style)) > 0.05, "without them it goes through"


def test_shoulders_change_nothing_of_short_hair() -> None:
    who = replace(WHO, hair_style="crop")
    with_, without = (groom.grow(*SKINS, _Head(), who, body)["scalp"].points for body in (_Shoulders(), None))
    assert np.array_equal(with_, without)
