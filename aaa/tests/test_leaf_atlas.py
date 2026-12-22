"""Leaf atlases: a synthetic sheet with one leaf at an angle, a neighbour and a faint streak."""

import json
import math
from pathlib import Path

import numpy as np
import pytest
from PIL import Image, ImageDraw

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ANGLE = math.radians(35)
CENTRE = np.array([210.0, 200.0])
UP = np.array([math.sin(ANGLE), -math.cos(ANGLE)])  # tip direction in the sheet (y down)


def _sheet(folder: Path) -> dict[str, object]:
    side = np.array([-UP[1], UP[0]])
    blade = [tuple(CENTRE + UP * 90 * math.cos(t) + side * 45 * math.sin(t)) for t in np.linspace(0, 2 * math.pi, 60)]
    stalk = CENTRE - UP * 130
    colour = Image.new("RGB", (400, 400))
    alpha = Image.new("L", (400, 400))
    for image, ink in ((colour, (60, 140, 30)), (alpha, 255)):
        draw = ImageDraw.Draw(image)
        draw.polygon(blade, fill=ink)
        draw.line([tuple(CENTRE), tuple(stalk)], fill=ink, width=5)
        draw.ellipse((330, 330, 390, 390), fill=(200, 20, 20) if image is colour else 255)  # a neighbour
    ImageDraw.Draw(alpha).line([tuple(CENTRE), (20, 390)], fill=90, width=3)
    # Every normal leans toward the tip.
    lean = np.array([UP[0] * 0.6, -UP[1] * 0.6, 0.8])
    normal = Image.new("RGB", (400, 400), tuple(int((v * 0.5 + 0.5) * 255 + 0.5) for v in lean))
    for name, image in (("c", colour), ("a", alpha), ("n", normal)):
        image.save(folder / f"{name}.png")
    tip = CENTRE + UP * 90
    return {
        "size": 256,
        "grid": [2, 2],
        "sources": {"s": {"albedo": "c.png", "alpha": "a.png", "normal": "n.png"}},
        "leaves": [
            {"source": "s", "cell": [x, y], "tip": list(tip * 2.5), "stalk": list(stalk * 2.5), "mirror": m, "dry": d}
            for x, y, m, d in ((0, 0, False, 0.0), (1, 0, True, 0.0), (0, 1, False, 0.9))
        ],
    }


def _build(settings: Settings, folder: Path, recipe: dict[str, object]) -> tuple[np.ndarray, np.ndarray]:
    (folder / "r.json").write_text(json.dumps(recipe), encoding="utf-8")
    result = Platform(settings).leaf_atlas(str(folder / "r.json"), str(folder / "out"))
    return np.asarray(Image.open(result["albedo"])), np.asarray(Image.open(result["normal"]))


def test_a_leaf_is_cut_upright_alone_and_bled_with_its_normals_turned(settings: Settings, tmp_path: Path) -> None:
    albedo, normal = _build(settings, tmp_path, _sheet(tmp_path))
    cell = albedo[:128, :128]
    solid = cell[..., 3] > 128
    ys, xs = np.nonzero(solid)
    assert abs(xs.mean() - 63.5) < 2 and ys.min() < 12 and ys.max() > 120, "upright, centred, stalk at the bottom"
    assert 8 > solid[110].sum() > 0 and solid[45].sum() > 35, "the stalk is thin, the blade is wide"
    assert (cell[..., 0] < 100).all(), "neither the red neighbour nor black: the leaf's green fills the whole cell"
    assert (cell[..., 1] > 90).all(), "colour is bled past the edge"
    for x in (0, 128):  # the mirrored copy too
        n = normal[45, x + 64].astype(float) / 127.5 - 1
        assert n[1] > 0.5 and abs(n[0]) < 0.05, "a lean toward the tip is +Y once the leaf stands up"
    dry = albedo[128:, :128][solid][:, :3].mean(0)
    assert dry[0] > dry[1] > dry[2], "a dried leaf is brown"
    assert not albedo[128:, 128:].any(), "an unused cell stays empty"


def test_a_bad_recipe_says_what_is_wrong(settings: Settings, tmp_path: Path) -> None:
    good = _sheet(tmp_path)
    wide = json.loads(json.dumps(good))
    wide["leaves"] = [{**wide["leaves"][0], "tip": [525, 480], "stalk": [525, 520], "fill": 0.94}]
    for change in ({"size": 255}, {"leaves": []}, {"grid": [0, 4]}, {"leaves": [{"source": "x"}]}, wide):
        with pytest.raises(AaaError) as error:
            _build(settings, tmp_path, {**good, **change})
        assert error.value.code == "bad_recipe"
    escape = {**good, "sources": {"s": {"albedo": "../c.png", "alpha": "a.png", "normal": "n.png"}}}
    with pytest.raises(AaaError):
        _build(settings, tmp_path, escape)
    with pytest.raises(AaaError) as missing:
        Platform(settings).leaf_atlas(str(tmp_path / "none.json"), str(tmp_path / "out"))
    assert missing.value.code == "not_found"


@pytest.mark.godot
def test_ground_cover_lands_where_light_and_water_put_it(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_foliage/ground_cover_check.gd")["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD COVER "))[len("BUILD COVER ") :])
    assert stats["triangles"] == 36, "three boxes; the glass pane is not solid"
    assert stats["sun_open"] == 1.0 and stats["sun_roofed"] == 0.0
    assert stats["rain_open"] and not stats["rain_glass"] and not stats["rain_roofed"], "glass keeps rain out"
    assert abs(stats["wall_near"] - 0.2) < 1e-3 and stats["wall_far"]
    a, b, other = (stats[k] for k in ("a", "b", "other"))
    assert a == b and a["digest"] != other["digest"], "one seed gives the same cover"
    for cover in (a, other):
        assert cover["leaves"] == 400 and cover["in_excluded"] == 0
        # The strip along the wall is 4% of the floor.
        assert cover["leaves_at_wall"] > 0.2 * cover["leaves"], "leaves drift to the wall's foot"
        assert cover["lowest_leaf"] > 0.0 and cover["highest_leaf"] < 0.15, "on the floor or on each other"
        assert cover["plants"] >= 6 and cover["weeds_lit"] > 0.85 * cover["plants"], "weeds keep to the light"
        assert cover["film_triangles"] > 50 and cover["chunks"] > 1
        assert cover["nodes"] > 0, "what was baked is drawn"
    wet = stats["wet"]
    assert wet["film_triangles"] > a["film_triangles"], "a leak in the shade grows more moss"
    assert wet["moss"] > 0 == a["moss"], "and only there is it thick enough for sprigs"
