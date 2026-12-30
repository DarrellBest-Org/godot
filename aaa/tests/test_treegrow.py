"""`aaa grow-tree`: trees of a species nobody has scanned, from a recipe and photographs of its leaves."""

from __future__ import annotations

import io
import json
import struct
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image, ImageDraw

from aaa_platform import foliage, treegrow
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.glb import Part
from aaa_platform.service import Platform

RECIPES = sorted((Path(__file__).parents[1] / "sources" / "trees").glob("*.json"))
LEAF = {
    "photo": "leaf.png",
    "outline": [[100, 20], [150, 110], [100, 190], [50, 110]],
    "tip": [100, 20],
    "stalk": [100, 190],
}
RECIPE: dict[str, Any] = {
    "trunk": {"radius": 0.2, "clear": 2.0, "lean": 10, "flare": 0.5, "leaders": 2, "leader_angle": [20, 40],
              "leader_length": 1.5},
    "crown": {"base": 2.0, "top": 6.0, "radius": 2.0, "profile": [0.5, 1.0, 0.3], "points": 900, "clumps": 12},
    "branching": {"step": 0.25, "influence": 1.6, "kill": 0.4},
    "sprigs": {"bearing_radius": 0.012, "spacing": 0.2, "length": 0.4, "angle": [30, 70], "most": 400, "grid": [2, 2]},
    "bark": {"polyhaven": "some_bark", "width": 1.0, "height": 1.0},
    "leaves": {"size": 256, "colour": [0.3, 0.34, 0.15], "length": [0.06, 0.09], "spacing": 0.05,
               "photos": [LEAF]},
}  # fmt: skip


@pytest.fixture
def recipe(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A small recipe and its leaf photograph (purple, to see the colour brought to the species'), no network."""
    photo = Image.new("RGB", (200, 210), (20, 60, 200))
    ImageDraw.Draw(photo).polygon([(100, 20), (150, 110), (100, 190), (50, 110)], fill=(140, 60, 120))
    photo.save(tmp_path / "leaf.png")
    Image.new("RGB", (64, 64), (120, 100, 80)).save(tmp_path / "bark.png")
    Image.new("RGB", (64, 64), (128, 128, 255)).save(tmp_path / "bark_normal.png")
    sheets = {"albedo": tmp_path / "bark.png", "normal": tmp_path / "bark_normal.png"}
    monkeypatch.setattr(foliage, "poly_haven", lambda source, kinds: [sheets[kind] for kind in kinds])
    path = tmp_path / "tree.json"
    path.write_text(json.dumps(RECIPE), encoding="utf-8")
    return path


def _glb(path: Path) -> tuple[dict[str, Any], bytes]:
    raw = path.read_bytes()
    length = struct.unpack_from("<I", raw, 12)[0]
    return json.loads(raw[20 : 20 + length]), raw[28 + length :]


def _numbers(document: dict[str, Any], blob: bytes, accessor: int) -> np.ndarray:
    entry = document["accessors"][accessor]
    width = {"SCALAR": 1, "VEC2": 2, "VEC3": 3}[entry["type"]]
    kind = np.float32 if entry["componentType"] == 5126 else np.uint32
    at = document["bufferViews"][entry["bufferView"]]["byteOffset"]
    return np.frombuffer(blob, kind, entry["count"] * width, at).reshape(-1, width)


def test_a_grown_tree_stands_on_the_ground_and_its_crown_fills_the_envelope(settings: Settings, recipe: Path) -> None:
    out = recipe.with_name("tree.glb")
    result = Platform(settings).grow_tree(str(recipe), str(out))
    document, blob = _glb(out)
    assert [m["name"] for m in document["materials"]] == ["tree_bark", "tree_leaves"]
    assert document["materials"][1]["alphaMode"] == "MASK"
    bark, leaves = (
        {key: _numbers(document, blob, at) for key, at in p["attributes"].items()}
        for p in document["meshes"][0]["primitives"]
    )
    assert -0.6 < bark["POSITION"][:, 1].min() < 0, "the trunk's cut end is under the ground"
    assert abs(result["height"] - 6.0) < 1.0
    assert 3.0 < result["spread"] < 5.6
    assert result["sprigs"] == len(leaves["POSITION"]) // 9 <= 400
    for part in (bark, leaves):
        assert np.allclose(np.linalg.norm(part["NORMAL"], axis=1), 1.0, atol=1e-3)
    assert leaves["TEXCOORD_0"].min() >= 0 and leaves["TEXCOORD_0"].max() <= 1
    hidden = leaves["TEXCOORD_1"][:, 0]
    assert hidden.min() >= 0 and hidden.max() < 1
    for primitive, part in zip(document["meshes"][0]["primitives"], (bark, leaves), strict=True):
        faces = _numbers(document, blob, primitive["indices"]).reshape(-1, 3)
        assert faces.max() < len(part["POSITION"])


def test_one_seed_is_one_tree_and_another_seed_another(settings: Settings, recipe: Path) -> None:
    files = {}
    for name, seed in (("a", 1), ("again", 1), ("b", 2)):
        files[name] = recipe.with_name(name) / "tree.glb"
        Platform(settings).grow_tree(str(recipe), str(files[name]), seed)
    assert files["a"].read_bytes() == files["again"].read_bytes()
    assert files["a"].read_bytes() != files["b"].read_bytes()


def test_the_leaves_take_the_species_colour_and_no_cell_touches_the_next(settings: Settings, recipe: Path) -> None:
    out = recipe.with_name("tree.glb")
    Platform(settings).grow_tree(str(recipe), str(out))
    document, blob = _glb(out)
    entry = next(image for image in document["images"] if image["name"] == "tree_leaves_albedo")
    view = document["bufferViews"][entry["bufferView"]]
    png = blob[view["byteOffset"] : view["byteOffset"] + view["byteLength"]]
    atlas = np.asarray(Image.open(io.BytesIO(png)), float) / 255
    assert atlas.shape == (256, 256, 4)
    red, green, blue = atlas[atlas[..., 3] > 0.9][:, :3].mean(axis=0)
    assert green > red > blue, "a purple photograph still gives olive leaves"
    # A twig enters at each cell's foot; nothing crosses the sides, where the next cell begins.
    assert atlas[:, [0, 127, 128, 255], 3].max() == 0


@pytest.mark.parametrize(
    ("change", "code"),
    [
        ({"crown": {**RECIPE["crown"], "top": 1.0}}, "bad_recipe"),
        ({"branching": {"step": 0.25, "influence": 0.1, "kill": 0.4}}, "bad_recipe"),
        ({"bark": {}}, "bad_recipe"),
        ({"leaves": {**RECIPE["leaves"], "photos": [{**LEAF, "photo": "../x.png"}]}}, "bad_recipe"),
    ],
)  # fmt: skip
def test_a_recipe_that_cannot_grow_is_refused(
    settings: Settings, recipe: Path, change: dict[str, Any], code: str
) -> None:
    recipe.write_text(json.dumps({**RECIPE, **change}), encoding="utf-8")
    out = recipe.with_name("tree.glb")
    with pytest.raises(AaaError) as error:
        Platform(settings).grow_tree(str(recipe), str(out))
    assert error.value.code == code
    assert not out.exists()


def test_growing_refuses_an_output_that_is_not_a_glb(settings: Settings, recipe: Path) -> None:
    with pytest.raises(AaaError, match=r"\.glb"):
        Platform(settings).grow_tree(str(recipe), str(recipe.with_name("tree.obj")))


@pytest.mark.parametrize("path", RECIPES, ids=lambda path: path.stem)
def test_the_shipped_recipes_grow_whole_trees(path: Path) -> None:
    """The skeleton and its surfaces only: no textures, so no downloads."""
    recipe = treegrow.read(path)
    tree = treegrow.grow(recipe, seed=3)
    height = tree.wood.points[:, 1].max()
    assert recipe["crown"]["top"] * 0.85 < height < recipe["crown"]["top"] * 1.15
    small = recipe["crown"]["top"] < 9.0  # a street-size tree needs fewer to fill its crown
    assert tree.stats["sprigs"] > (1000 if small else 3000)
    assert all((path.parent / leaf["photo"]).is_file() for leaf in recipe["leaves"]["photos"])
    credits = (path.parent / "SOURCES.md").read_text(encoding="utf-8")
    assert all(Path(leaf["photo"]).name in credits for leaf in recipe["leaves"]["photos"])


def test_shade_points_out_of_the_bunch_a_leaf_sits_in() -> None:
    rng = np.random.default_rng(5)
    middles = np.array([[0.0, 0.0, 0.0], [6.0, 0.0, 0.0]])
    points = np.concatenate([middle + rng.normal(0, 0.5, (3000, 3)) for middle in middles])
    out = points - np.repeat(middles, 3000, axis=0)
    far = np.linalg.norm(out, axis=1) > 0.6
    away = treegrow._open_air(points, 0.45)
    agree = np.einsum("ij,ij->i", away[far], out[far] / np.linalg.norm(out[far], axis=1, keepdims=True))
    assert agree.mean() > 0.6


def test_the_middle_of_a_crown_sees_little_sky_and_its_outside_nearly_all() -> None:
    """A ball of small leaves that face every way, 1 m in radius: 1 and 10 square metres of leaf to the cubic metre."""
    rng = np.random.default_rng(3)

    def ball(area: float) -> tuple[float, float]:
        seat = rng.normal(size=(4000, 3))
        seat *= rng.uniform(0, 1, (4000, 1)) ** (1 / 3) / np.linalg.norm(seat, axis=1, keepdims=True)
        size = np.sqrt(area * 4 / 3 * np.pi / 4000 * 2)
        side, other = (treegrow._unit(rng.normal(size=(4000, 3))) for _ in range(2))
        other = treegrow._unit(np.cross(side, other))
        points = np.stack([seat, seat + side * size, seat + other * size], axis=1).reshape(-1, 3)
        normals = np.repeat(treegrow._unit(seat), 3, axis=0)
        leaves = Part(points, normals, np.zeros((12000, 2)), np.arange(12000).reshape(-1, 3))
        spots = np.array([[0.0, 0.0, 0.0], [0.0, 1.1, 0.0]])
        probe = Part(spots, np.array([[0.0, 1.0, 0.0]] * 2), np.zeros((2, 2)), np.zeros((0, 3), int))
        shaded = treegrow._in_shade(probe, leaves, 1.0).second_uvs
        assert shaded is not None
        return float(shaded[0, 0]), float(shaded[1, 0])

    for area in (1.0, 10.0):
        middle, outside = ball(area)
        assert abs(middle - (1 - np.exp(-area / 2))) < 0.08, "Beer's law through a metre of leaves"
        assert outside < 0.05


def test_a_sprig_without_a_bend_is_half_the_triangles(recipe: Path) -> None:
    rules = treegrow.read(recipe)
    curved = treegrow.grow(rules, 1).leaves
    rules["sprigs"]["bends"] = 1
    flat = treegrow.grow(rules, 1).leaves
    assert len(flat.triangles) * 2 == len(curved.triangles)
    assert flat.triangles.max() == len(flat.points) - 1
