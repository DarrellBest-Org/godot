"""Hair of made-up people (aaa/blender/character/hairdo.py and groom.py): the settings do what they say. No Blender."""

from __future__ import annotations

import sys
import time
import tracemalloc
from dataclasses import replace
from functools import cache
from itertools import pairwise
from pathlib import Path

import numpy as np
import pytest
from scipy.spatial import cKDTree

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import groom  # noqa: E402
import haircut  # noqa: E402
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


@pytest.mark.parametrize("style", haircut.names())
def test_every_style_fits_a_game(style: str) -> None:
    hair = _grow(hair_style=style, beard=1.0, beard_length=2.0)
    if style == "bald":
        assert "scalp" not in hair
        return
    strands, points = hair["scalp"].points.shape[:2]
    assert 15_000 < strands <= 100_000
    assert sum(len(h.points) * (8 + 10 * h.points.shape[1]) for h in hair.values()) < 16e6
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
        middle, temple = root[ahead & (side < 1.5), 1], root[ahead & (side > 4.0) & (side < 5.0), 1]
        return np.quantile(middle, 0.01), np.quantile(temple, 0.01), len(root)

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


def test_scalp_does_not_shine_through_hair() -> None:
    atlas = SKINS[1].atlas
    surface = np.full((*atlas.covered.shape, 3), 200, np.uint8)

    def dull(style: str) -> np.ndarray:
        return groom.dull_scalp(surface, atlas, _Head.landmarks, 15.2, replace(WHO, hair_style=style))

    assert np.array_equal(dull("bald"), surface)
    crown = (np.linalg.norm(atlas.position - [0.0, 14.5, -3.5], axis=-1) < 2.0) & atlas.covered
    neck = (atlas.position[..., 1] < atlas.position[atlas.covered][:, 1].min() + 1.0) & atlas.covered
    out = dull("crop")
    assert out[crown][:, 1:].max() < 60 and (out[crown][:, 0] == 200).all(), "neither oil nor shine, as rough as before"
    assert neck.any() and (out[neck] == 200).all()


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
        {"hair_style": "no_such_cut"},
        {"hairline_shape": "zigzag"},
        {"beard_shape": "chops"},
        {"hair_length": -1.0},
        {"beard_length": 0.0},
        {"parting": 2.0},
        {"hairline": 1.5},
        {"receding": 1.5},
        {"hair_colour": (0.1, 0.1)},
        {"hair_colour": (0.1, 0.1, 7.0)},
    ],
)
def test_bad_settings_are_refused(bad: dict[str, object]) -> None:
    with pytest.raises(ValueError, match=next(iter(bad))):
        person.Person(**bad)


def _parting_metrics(strands: groom.Strands, who: person.Person) -> tuple[float, float, float, float]:
    """Nearest-neighbour root spacing (mm), median/p90, bare parting strip width (mm) and nearby top-down coverage."""
    skull = hairdo.Skull(_Head.landmarks, 15.2)
    points = strands.points
    roots = points[:, 0]
    side = hairdo.parting_line(roots, skull, who)
    z0, z1 = skull.whorl[2] + 3.5, 8.5
    in_strip = (np.abs(side) < 0.4) & (roots[:, 2] > z0) & (roots[:, 2] < z1) & (roots[:, 1] > skull.middle[1] + 4.0)
    assert in_strip.sum() > 80
    nn_cm = cKDTree(roots[in_strip]).query(roots[in_strip], k=2)[0][:, 1]
    median_nn_mm, p90_nn_mm = float(np.median(nn_cm) * 10.0), float(np.quantile(nn_cm, 0.90) * 10.0)

    # Top-down (+Y) coverage raster at 0.25 mm resolution across [-1.2, +1.2] cm around the parting line.
    cell = 0.025  # cm (0.25 mm)
    half_x = 1.2
    nx, nz = round(2.0 * half_x / cell), round((z1 - z0) / cell)
    covered = np.zeros((nz, nx), bool)
    width_cm = groom.widths(who)["scalp"] * 100.0
    pad = max(1, int(np.ceil(0.5 * width_cm / cell)))
    top_strands = points[(points[:, 0, 1] > skull.middle[1] + 2.0) & (points[:, 0, 2] > z0 - 4.0)]
    # Subdivide each segment along the crown so every 0.25 mm cell crossed by a strand is marked.
    starts, ends = top_strands[:, :-1], top_strands[:, 1:]
    seg_len = np.linalg.norm(ends - starts, axis=-1)
    steps = max(4, int(np.ceil(float(np.quantile(seg_len, 0.95)) / cell)))
    t = np.linspace(0.0, 1.0, steps)[None, None, :, None]
    samples = (starts[:, :, None, :] + (ends - starts)[:, :, None, :] * t).reshape(-1, 3)
    in_box = (samples[:, 2] >= z0) & (samples[:, 2] < z1) & (samples[:, 1] > skull.middle[1] + 3.5)
    samples = samples[in_box]
    rel_x = hairdo.parting_line(samples, skull, who)
    keep = np.abs(rel_x) < half_x
    ix = np.floor((rel_x[keep] + half_x) / cell).astype(int)
    iz = np.floor((samples[keep, 2] - z0) / cell).astype(int)
    for dx in range(-pad, pad + 1):
        covered[iz, np.clip(ix + dx, 0, nx - 1)] = True

    xs = (np.arange(nx) + 0.5) * cell - half_x
    center_band = np.abs(xs) < 0.4  # +/-4 mm window around the parting centre
    bare_width_mm = float((~covered[:, center_band]).sum(axis=1).mean() * cell * 10.0)
    beside_band = (np.abs(xs) >= 0.20) & (np.abs(xs) <= 1.0)
    beside_coverage = float(covered[:, beside_band].mean())
    return median_nn_mm, p90_nn_mm, bare_width_mm, beside_coverage


@pytest.mark.parametrize("style", ("short", "long"))
def test_parting_roots_and_scalp_coverage_from_above(style: str) -> None:
    who = replace(WHO, hair_style=style)
    strands = _grow(hair_style=style)["scalp"]
    median_nn_mm, p90_nn_mm, bare_width_mm, beside_coverage = _parting_metrics(strands, who)
    # Real scalp follicles (~200-300/cm^2) sit ~0.3-0.5 mm apart and show 1 to 2 mm of bare scalp at a parting.
    assert median_nn_mm < 0.55, f"{style}: parting root median NN {median_nn_mm:.2f} mm too sparse"
    assert p90_nn_mm < 0.95, f"{style}: parting root p90 NN {p90_nn_mm:.2f} mm too sparse"
    assert bare_width_mm <= 2.5, f"{style}: bare strip at parting is {bare_width_mm:.2f} mm (target <= 2.5 mm)"
    assert beside_coverage >= 0.70, f"{style}: scalp coverage beside parting is {beside_coverage:.2f}"


def test_sideburn_lower_edge_is_ragged_thinning_and_blends() -> None:
    skull, regions = hairdo.Skull(_Head.landmarks, 15.2), skin_maps.Regions(_Head.landmarks)
    p = np.concatenate([skin.atlas.position[skin.atlas.covered].astype(float) for skin in SKINS])
    round_, up = skull.angles(p)
    sideburn_box = (round_ > 77.0) & (round_ < 92.0) & (up > -32.0) & (up < 12.0)
    pts, r_sb, u_sb = p[sideburn_box], round_[sideburn_box], up[sideburn_box]

    # Clean-shaven: sideburn thins progressively down and its lower edge is ragged/sloped, not a straight bar.
    clean = replace(WHO, hair_style="short", beard=0.0)
    g_clean = hairdo.growth(pts, skull, clean)
    upper_mean = float(g_clean[(u_sb > 0.0) & (u_sb < 10.0)].mean())
    lower_mean = float(g_clean[(u_sb > -22.0) & (u_sb < -14.0)].mean())
    assert upper_mean > 0.65 and lower_mean < 0.65 * upper_mean, (upper_mean, lower_mean)

    # Measure vertical feather width and edge-height variation across profile angles.
    edge_ups = []
    for angle in (79.0, 82.0, 85.0, 88.0, 90.5):
        col = np.abs(r_sb - angle) < 1.3
        levels = np.round(u_sb[col] / 1.5) * 1.5
        uniq = np.unique(levels)
        means = np.array([g_clean[col][levels == lv].mean() for lv in uniq])
        above = uniq[means >= 0.30]
        if len(above):
            edge_ups.append(float(above.min()))
    assert len(edge_ups) >= 4
    assert np.ptp(edge_ups) >= 4.0, f"sideburn lower edge is too straight in profile: {edge_ups}"

    # Gradual thinning across the lower edge (at least 1.0 cm transition span).
    mid_col = (r_sb > 82.0) & (r_sb < 89.0)
    ys = np.round(pts[mid_col, 1] / 0.25) * 0.25
    y_levels = np.unique(ys)
    y_means = np.array([g_clean[mid_col][ys == lv].mean() for lv in y_levels])
    fading = y_levels[(y_means > 0.08) & (y_means < 0.70)]
    assert np.ptp(fading) >= 1.0, f"sideburn lower edge cuts too sharply: {np.ptp(fading):.2f} cm"

    # Bearded: scalp sideburn above cross-fades smoothly into beard below without a gap or double-density dark bar.
    bearded = person.load(ROOT / "blender" / "character" / "people" / "short_beard_38.json")
    ear_y = float(_Head.landmarks[[0, 16], 1].mean())
    zone = (
        (round_ > 79.0)
        & (round_ < 85.0)
        & (p[:, 2] > skull.middle[2] + 1.0)
        & (p[:, 1] > ear_y - 3.5)
        & (p[:, 1] < ear_y + 3.0)
    )
    zp = p[zone]
    scalp_d = hairdo.growth(zp, skull, bearded)
    beard_d = hairdo.beard_growth(zp, skull, regions, bearded)
    assert scalp_d[zp[:, 1] > ear_y + 1.5].mean() > 0.55
    assert beard_d[zp[:, 1] < ear_y - 2.0].mean() > 0.50
    slices = np.linspace(ear_y - 1.8, ear_y + 1.6, 8)
    combined = [float((scalp_d + beard_d)[(zp[:, 1] >= a) & (zp[:, 1] < b)].mean()) for a, b in pairwise(slices)]
    assert min(combined) >= 0.35, f"gap between scalp sideburn and beard: {combined}"
    assert max(combined) < 1.35, f"scalp and beard stack into a dark double strip: {combined}"


def test_hairline_height_matches_anthropometry_and_shapes() -> None:
    skull = hairdo.Skull(_Head.landmarks, 15.2)
    nasion_y = float(_Head.landmarks[27, 1])
    p = SKINS[0].atlas.position[SKINS[0].atlas.covered].astype(float)
    round_, _ = skull.angles(p)

    def edge_y(who: person.Person, r_low: float, r_high: float) -> float:
        band = (round_ >= r_low) & (round_ <= r_high) & (p[:, 1] > nasion_y + 3.0) & (p[:, 2] > 4.0)
        q = p[band]
        g = hairdo.growth(q, skull, who)
        ys = np.round(q[:, 1] / 0.2) * 0.2
        levels = np.unique(ys)
        means = np.array([g[ys == lv].mean() for lv in levels])
        return float(levels[means >= 0.5].min())

    # Farkas (1994) adult trichion-to-nasion (tr-n): mean 6.3 cm (F) to 7.0 cm (M), typical range 5.0 to 8.5 cm.
    low_h = edge_y(replace(WHO, hair_style="crop", hairline=0.0), 0.0, 6.0) - nasion_y
    mid_h = edge_y(replace(WHO, hair_style="crop", hairline=0.5), 0.0, 6.0) - nasion_y
    high_h = edge_y(replace(WHO, hair_style="crop", hairline=1.0), 0.0, 6.0) - nasion_y
    assert 5.0 <= low_h <= 6.2, f"low hairline tr-n {low_h:.2f} cm outside anthropometric range"
    assert 6.0 <= mid_h <= 7.4, f"average hairline tr-n {mid_h:.2f} cm outside anthropometric range"
    assert 7.2 <= high_h <= 8.6, f"high hairline tr-n {high_h:.2f} cm outside anthropometric range"
    assert low_h + 0.8 < mid_h and mid_h + 0.8 < high_h

    # Front hairline shapes: rounded (default), straight, peak (widow's peak) and m_shaped.
    rounded_c = edge_y(replace(WHO, hair_style="crop", hairline_shape="rounded"), 0.0, 6.0)
    rounded_t = edge_y(replace(WHO, hair_style="crop", hairline_shape="rounded"), 34.0, 42.0)
    peak_c = edge_y(replace(WHO, hair_style="crop", hairline_shape="peak"), 0.0, 6.0)
    peak_side = edge_y(replace(WHO, hair_style="crop", hairline_shape="peak"), 18.0, 26.0)
    m_c = edge_y(replace(WHO, hair_style="crop", hairline_shape="m_shaped"), 0.0, 6.0)
    m_t = edge_y(replace(WHO, hair_style="crop", hairline_shape="m_shaped"), 34.0, 42.0)
    straight_t = edge_y(replace(WHO, hair_style="crop", hairline_shape="straight"), 34.0, 42.0)
    assert peak_side - peak_c >= 0.5 and peak_c < rounded_c - 0.4, "widow's peak dips at the centre"
    assert m_t - rounded_t >= 0.5 and m_c <= rounded_c + 0.2, "m_shaped lifts the temple corners"
    assert straight_t < rounded_t - 0.2, "straight lowers the temple corners into a level line"


def test_all_example_people_grow_within_budget_and_deterministically() -> None:
    people_dir = ROOT / "blender" / "character" / "people"
    paths = sorted(people_dir.glob("*.json"))
    assert len(paths) >= 7
    for path in paths:
        who = person.load(path)
        hair = groom.grow(*SKINS, _Head(), who)
        if who.hair_style != "bald":
            strands = len(hair["scalp"].points)
            assert 15_000 < strands <= 100_000, (path.stem, strands)
        payload = sum(len(h.points) * (8 + 10 * h.points.shape[1]) for h in hair.values())
        assert payload < 16e6, (path.stem, payload)
        for part in hair.values():
            assert np.isfinite(part.points).all()
        if who.hair_style in ("short", "long"):
            nn_mm, _, bare_mm, cover = _parting_metrics(hair["scalp"], who)
            assert nn_mm < 0.55 and bare_mm <= 2.5 and cover >= 0.70, (path.stem, nn_mm, bare_mm, cover)

    # Efficiency budget on a realistic full-groom load (short_beard_38: scalp + beard + brows + fuzz).
    sample = person.load(people_dir / "short_beard_38.json")
    tracemalloc.start()
    t0 = time.perf_counter()
    first = groom.grow(*SKINS, _Head(), sample)
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    _, peak_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    second = groom.grow(*SKINS, _Head(), sample)
    for name in first:
        assert np.array_equal(first[name].points, second[name].points), name
        assert np.array_equal(first[name].colours, second[name].colours), name
    payload_mb = sum(len(h.points) * (8 + 10 * h.points.shape[1]) for h in first.values()) / (1024.0 * 1024.0)
    peak_mb = peak_bytes / (1024.0 * 1024.0)
    print(f"GROOM_BUDGET short_beard_38: {elapsed_ms:.0f} ms, peak={peak_mb:.1f} MB, hair={payload_mb:.2f} MB")
    assert elapsed_ms < 25_000.0, f"groom build took {elapsed_ms:.0f} ms (budget 25000 ms)"
    assert peak_mb < 350.0, f"groom peak Python memory {peak_mb:.1f} MB (budget 350 MB)"
    assert payload_mb < 13.0, f"runtime .hair payload {payload_mb:.2f} MB (budget 13 MB)"
