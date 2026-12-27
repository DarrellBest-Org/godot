"""Hair of made-up people (aaa/blender/character/hairdo.py and groom.py): the settings do what they say. No Blender."""

from __future__ import annotations

import sys
from dataclasses import replace
from functools import cache
from pathlib import Path

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import groom  # noqa: E402
import hairdo  # noqa: E402
import person  # noqa: E402
import skin_maps  # noqa: E402

# A head's 68 landmarks (Multi-PIE order), its wearer's right half first: centimetres, facing +Z, mirrored below.
JAW = [(-7.5, 3.8, 3.5), (-7.4, 1.4, 3.7), (-7.1, -1.0, 4.1), (-6.7, -3.2, 4.8), (-5.9, -5.0, 6.2), (-4.6, -6.3, 8.0)]
JAW += [(-3.1, -7.2, 9.6), (-1.5, -7.7, 10.7), (0.0, -7.8, 11.0)]
BROW = [(-6.0, 5.3, 8.0), (-5.2, 6.0, 9.1), (-4.0, 6.2, 10.1), (-2.6, 6.1, 10.9), (-1.3, 5.9, 11.2)]
NOSE = [(0.0, 3.8, 11.2), (0.0, 2.6, 12.0), (0.0, 1.3, 12.8), (0.0, 0.2, 13.3)]
NOSTRILS = [(-1.4, -1.1, 11.1), (-0.7, -1.3, 11.6), (0.0, -1.4, 11.8)]
EYE = [(-4.6, 3.6, 8.8), (-3.8, 4.1, 9.6), (-2.7, 4.1, 9.7), (-1.8, 3.4, 9.4), (-2.7, 3.1, 9.7), (-3.8, 3.1, 9.5)]
LIP = [(-2.5, -3.9, 10.4), (-1.6, -3.4, 11.3), (-0.6, -3.1, 11.9), (0.0, -3.2, 12.0)]
LOW_LIP = [(1.6, -4.6, 11.1), (0.7, -4.9, 11.5), (0.0, -5.0, 11.6), (-0.7, -4.9, 11.5), (-1.6, -4.6, 11.1)]


def _mirror(points: list[tuple[float, float, float]]) -> list[tuple[float, float, float]]:
    return [(-x, y, z) for x, y, z in reversed(points)]


def _landmarks() -> np.ndarray:
    other_eye = [(-EYE[i][0], *EYE[i][1:]) for i in (3, 2, 1, 0, 5, 4)]
    inner = [(-2.1, -3.9, 10.6), (-0.7, -3.8, 11.4), (0.0, -3.8, 11.5), (0.7, -3.8, 11.4), (2.1, -3.9, 10.6)]
    inner += [(0.7, -4.0, 11.3), (0.0, -4.0, 11.4), (-0.7, -4.0, 11.3)]
    parts = [JAW, _mirror(JAW[:-1]), BROW, _mirror(BROW), NOSE, NOSTRILS, _mirror(NOSTRILS[:-1]), EYE, other_eye]
    return np.array([p for part in [*parts, LIP, _mirror(LIP[:-1]), LOW_LIP, inner] for p in part], float)


class _Head:
    """An egg with the landmarks on it: all that growing hair asks of a head, but for the lashes."""

    landmarks = _landmarks()
    vertices = np.array([[0.0, 15.2, 0.0]])


def _skins(size: int = 384) -> tuple[groom.Skin, groom.Skin]:
    turn, rise = np.meshgrid(np.linspace(-np.pi, np.pi, size), np.linspace(1.5, -1.45, size))
    normal = np.stack([np.sin(turn) * np.cos(rise), np.sin(rise), np.cos(turn) * np.cos(rise)], -1)
    position = np.array([0.0, 3.6, 0.5]) + normal * [7.6, 11.6, 11.2]
    parts = []
    for covered in (np.abs(turn) < np.pi / 2, np.abs(turn) >= np.pi / 2):
        atlas = skin_maps.Atlas(position.astype(np.float32), normal.astype(np.float32), covered)
        parts.append(groom.Skin(atlas, np.full((size, size, 3), 0.4)))
    return parts[0], parts[1]


SKINS = _skins()
WHO = person.Person(hair_style="short", grey=0.0, brows=0.6)


@pytest.fixture(autouse=True)
def _no_lashes(monkeypatch: pytest.MonkeyPatch) -> None:
    """Lashes grow from the kit's own sheets, which are not here."""
    none = groom.Strands(np.zeros((0, 6, 3)), np.zeros((0, 3)), np.zeros((0, 3)))
    monkeypatch.setattr(groom, "_lashes", lambda *_: none)


@cache
def _grow(**settings: object) -> dict[str, groom.Strands]:
    return groom.grow(*SKINS, _Head(), replace(WHO, **settings))


def _length(strands: groom.Strands) -> float:
    return float(np.median(np.linalg.norm(np.diff(strands.points, axis=1), axis=-1).sum(1)))


def test_the_same_person_gives_the_same_files(tmp_path: Path) -> None:
    files = []
    for turn in range(2):
        for name, hair in _grow.__wrapped__(hair_style="curly", beard=0.7, grey=0.3).items():
            if len(hair.points):
                groom.write(tmp_path / f"{name}{turn}", hair, np.zeros(len(hair.points), int))
                files.append(name)
    names = set(files)
    assert names == {"scalp", "beard", "brows", "fuzz"}
    for name in names:
        assert (tmp_path / f"{name}0").read_bytes() == (tmp_path / f"{name}1").read_bytes()
    assert not np.array_equal(_grow()["brows"].points[:50], _grow(seed=6)["brows"].points[:50])


@pytest.mark.parametrize("style", person.HAIR_STYLES)
def test_every_style_fits_a_game(style: str) -> None:
    hair = _grow(hair_style=style, beard=1.0, beard_length=2.0)
    if style == "bald":
        assert "scalp" not in hair
        return
    strands, points = hair["scalp"].points.shape[:2]
    assert 15_000 < strands <= 65_000
    assert sum(len(h.points) * (8 + 6 * h.points.shape[1]) for h in hair.values()) < 6.5e6
    for part in hair.values():
        assert np.isfinite(part.points).all()
    # Hair starts at the skin and stays out of the head.
    out = (hair["scalp"].points - [0.0, 3.6, 0.5]) / [7.6, 11.6, 11.2]
    assert np.linalg.norm(out[:, points // 2], axis=-1).min() > 0.98


def test_length_follows_the_setting() -> None:
    lengths = [_length(_grow(hair_style=style)["scalp"]) for style in ("buzz", "crop", "short", "long")]
    assert lengths == sorted(lengths) and lengths[-1] > 12.0 and lengths[0] < 0.7
    assert _length(_grow(hair_length=9.0)["scalp"]) > 1.3 * _length(_grow()["scalp"])


def test_a_receding_hairline_bares_the_temples_first() -> None:
    def bare(loss: float) -> tuple[float, float, int]:
        root = _grow(hair_style="crop", receding=loss)["scalp"].points[:, 0]
        side = np.abs(root[:, 0])
        ahead = root[:, 2] > 3.0
        return root[ahead & (side < 1.5), 1].min(), root[ahead & (side > 4.0) & (side < 5.0), 1].min(), len(root)

    full, half = bare(0.0), bare(0.4)
    assert half[1] - full[1] > 0.5 and half[2] < full[2]
    gone = _grow(hair_style="crop", receding=1.0)["scalp"].points[:, 0]
    assert len(gone) < 0.7 * full[2] and (gone[:, 1] > 14.0).mean() < 0.02


def test_colour_and_grey() -> None:
    def brightness(**settings: object) -> np.ndarray:
        return _grow(**settings)["scalp"].colours.mean(axis=1)

    black, blond = brightness(hair_colour=(0.006, 0.005, 0.0045)), brightness(hair_colour=(0.36, 0.19, 0.08))
    assert black.max() < 0.03 and np.median(blond) > 10.0 * np.median(black)
    shares = [(brightness(hair_colour=(0.006, 0.005, 0.0045), grey=grey) > 0.1).mean() for grey in (0.0, 0.3, 1.0)]
    assert shares[0] == 0.0 and 0.25 < shares[1] < 0.5 and shares[2] > 0.99


def test_swept_hair_leaves_the_forehead_backwards() -> None:
    def front(style: str) -> np.ndarray:
        points = _grow(hair_style=style)["scalp"].points
        root = points[:, 0]
        at = (root[:, 2] > np.quantile(root[:, 2], 0.97)) & (np.abs(root[:, 0]) < 3.0)
        return np.median(points[at, -1] - points[at, 0], axis=0)

    assert front("swept")[2] < -1.0, "back over the head"
    assert front("crop")[2] > front("swept")[2] + 1.0, "where a crop falls forward"


def test_swept_hair_leaves_no_crater_at_the_crown() -> None:
    hair = _grow(hair_style="swept")["scalp"].points
    whorl = hairdo.Skull(_Head.landmarks, 15.2).whorl
    way = hair[:, -1] - hair[:, 0]
    way /= np.linalg.norm(way, axis=1, keepdims=True)
    near = np.linalg.norm(hair[:, 0] - whorl, axis=1) < 2.5
    assert near.sum() > 50
    # Hair that fans out has no direction in common; brushed over the crown it has.
    assert np.linalg.norm(way[near].mean(0)) > 0.6


def test_turning_hairs_keeps_their_length() -> None:
    offsets = np.array([[[0.0, 0.0, 0.0], [1.0, 0.0, 0.5]]])
    turned = hairdo.turn_about(offsets, np.array([[0.0, 0.0, 1.0]]), np.array([np.pi / 2]))
    assert turned[0, 1] == pytest.approx([0.0, 1.0, 0.5])


def test_the_first_hairs_over_the_forehead_are_short_and_lie_as_they_like() -> None:
    who = replace(WHO, hair_style="swept")
    hair = _grow(hair_style="swept")["scalp"].points
    skull = hairdo.Skull(_Head.landmarks, 15.2)
    round_, _ = skull.angles(hair[:, 0])
    inside = hairdo.hairline(hair[:, 0], skull, who)
    way = hair[:, -1] - hair[:, 0]
    length = np.linalg.norm(way, axis=1)
    first, behind = ((round_ < 40.0) & (inside > low) & (inside < high) for low, high in ((-1.0, 0.5), (2.5, 4.0)))
    assert first.sum() > 30
    assert np.median(length[first]) < 0.6 * np.median(length[behind])
    aside = np.abs(way[:, 0]) / length
    assert aside[first].std() > 1.2 * aside[behind].std(), "no brush: they point different ways"


def test_beards() -> None:
    assert "beard" not in _grow(beard=0.0)
    thin, full = _grow(beard=0.3)["beard"], _grow(beard=1.0)["beard"]
    assert len(full.points) > 1.5 * len(thin.points)
    assert _length(_grow(beard=1.0, beard_length=3.0)["beard"]) > 3.0 * _length(full)
    assert _length(_grow(beard=1.0, beard_length=3.0, beard_shape="stubble")["beard"]) < 0.15
    lip = _grow(beard=1.0, beard_shape="moustache")["beard"].points[:, 0]
    chin = _grow(beard=1.0, beard_shape="goatee")["beard"].points[:, 0]
    assert len(lip) < len(chin) < len(full.points)
    assert lip[:, 1].min() > -4.6 and np.abs(chin[:, 0]).max() < 4.2
    # Nothing on the lips.
    regions = skin_maps.Regions(_Head.landmarks)
    assert regions.lips(full.points[:, :1]).max() < 0.13


def test_a_beard_fades_out_up_the_cheek() -> None:
    skull, regions = hairdo.Skull(_Head.landmarks, 15.2), skin_maps.Regions(_Head.landmarks)
    who = replace(WHO, beard=1.0, beard_shape="full")
    atlas = SKINS[0].atlas
    p = atlas.position[atlas.covered].astype(float)
    round_, _ = skull.angles(p)
    cheek = p[(round_ > 40.0) & (round_ < 56.0)]
    grows = hairdo.beard_growth(cheek, skull, regions, who)
    height = np.round(cheek[:, 1] / 0.2) * 0.2
    levels = np.unique(height)
    share = np.array([grows[height == level].mean() for level in levels])
    fading = levels[(share > 0.1) & (share < 0.9) & (levels > -5.0)]
    assert share.max() > 0.9 and share[-1] == 0.0
    assert np.ptp(fading) > 1.4, "centimetres from full to bare; a line reads as a mask"


def test_short_hair_is_clipped_down_to_the_nape() -> None:
    skull, who = hairdo.Skull(_Head.landmarks, 15.2), replace(WHO, hair_style="short")
    hair = _grow(hair_style="short")["scalp"].points
    round_, _ = skull.angles(hair[:, 0])
    inside = hairdo.hairline(hair[:, 0], skull, who)
    length = np.linalg.norm(np.diff(hair, axis=1), axis=2).sum(1)
    nape = round_ > 130.0
    assert (nape & (inside < 0.8)).sum() > 30
    assert np.quantile(length[nape & (inside < 0.8)], 0.9) < 0.6
    assert np.median(length[nape & (inside > 4.0)]) > 2.0 * np.median(length[nape & (inside < 0.8)])


def test_brows_grow_outwards_and_fill() -> None:
    assert "brows" not in _grow(brows=0.0)
    thin, full = _grow(brows=0.2)["brows"], _grow(brows=1.0)["brows"]
    assert len(full.points) > 2.0 * len(thin.points)
    way = full.points[:, -1] - full.points[:, 0]
    outer = np.abs(full.points[:, 0, 0]) > 3.0
    assert (np.sign(way[outer, 0]) == np.sign(full.points[outer, 0, 0])).mean() > 0.95


def test_down_darkens_with_the_skin() -> None:
    assert _grow(melanin=0.9)["fuzz"].colours.mean() < 0.5 * _grow(melanin=0.1)["fuzz"].colours.mean()


def test_scalp_shade_only_darkens_under_hair() -> None:
    skin = np.full((384, 384, 3), 180, np.uint8)
    atlas = SKINS[1].atlas

    def shade(**settings: object) -> np.ndarray:
        return groom.shade_scalp(skin, atlas, _Head.landmarks, 15.2, replace(WHO, **settings)).astype(int)

    assert np.abs(shade(hair_style="bald", brows=0.0) - 180).max() <= 2
    black, blond = shade(hair_colour=(0.006, 0.005, 0.0045)), shade(hair_colour=(0.36, 0.19, 0.08))
    crown = np.linalg.norm(atlas.position - [0.0, 14.5, -3.5], axis=-1) < 2.0
    crown &= atlas.covered
    assert black[crown].mean() < blond[crown].mean() < 170


def test_skin_is_shaded_under_the_beard_a_person_wears() -> None:
    atlas = SKINS[0].atlas
    skin = np.full((*atlas.covered.shape, 3), 180, np.uint8)
    who = replace(WHO, hair_style="bald", hair_colour=(0.006, 0.005, 0.0045), beard=1.0, brows=0.0)
    full, moustache, none = (
        (groom.shade_scalp(skin, atlas, _Head.landmarks, 15.2, replace(who, **beard)) < 150).sum()
        for beard in ({"beard_shape": "full"}, {"beard_shape": "moustache"}, {"beard": 0.0})
    )
    assert full > 3 * moustache > 0 == none


@pytest.mark.parametrize(
    "bad",
    [
        {"hair_style": "mullet"},
        {"beard_shape": "chops"},
        {"hair_length": -1.0},
        {"beard_length": 0.0},
        {"parting": 2.0},
        {"receding": 1.5},
        {"hair_colour": (0.1, 0.1)},
        {"hair_colour": (0.1, 0.1, 7.0)},
    ],
)
def test_bad_settings_are_refused(bad: dict[str, object]) -> None:
    with pytest.raises(ValueError, match=next(iter(bad))):
        person.Person(**bad)
