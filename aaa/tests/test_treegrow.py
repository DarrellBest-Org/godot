"""`aaa grow-tree`: trees of a species nobody has scanned, from a recipe and photographs of its leaves."""

from __future__ import annotations

import io
import itertools
import json
import struct
import time
import tracemalloc
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image, ImageDraw

from aaa_platform import foliage, sprigs, treegrow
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
    height = tree.stats["height"]
    if recipe.get("dead"):
        assert recipe["crown"]["top"] * 0.65 < height < recipe["crown"]["top"] * 1.15
        assert tree.stats["sprigs"] == 0 and tree.bare_wood is not None
        return
    assert recipe["crown"]["top"] * 0.85 < height < recipe["crown"]["top"] * 1.15
    small = recipe["crown"]["top"] < 9.0  # a street-size tree needs fewer to fill its crown
    assert tree.stats["sprigs"] > (1000 if small else 3000)
    photos = recipe["leaves"].get("photos", [])
    assert all((path.parent / leaf["photo"]).is_file() for leaf in photos)
    credits = (path.parent / "SOURCES.md").read_text(encoding="utf-8")
    assert all(Path(leaf["photo"]).name in credits for leaf in photos)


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


def test_valley_oak_is_the_largest_oak_with_drooping_outer_twigs_and_deeply_lobed_leaves() -> None:
    trees_dir = Path(__file__).parents[1] / "sources" / "trees"
    valley_recipe = treegrow.read(trees_dir / "valley_oak.json")
    coast_recipe = treegrow.read(trees_dir / "coast_live_oak.json")
    # Deeply lobed leaf check directly on the generated leaf blade (Quercus lobata: 7-11 lobes, deep sinuses).
    leaf = sprigs._shape_leaf(valley_recipe["leaves"]["shapes"][0], valley_recipe["leaves"], 0)
    mask = leaf.mask > 0.5
    widths = mask.sum(axis=1)
    active = np.flatnonzero(widths > 0)
    blade_len = int(active[-1] - active[0] + 1)
    aspect = float(widths.max()) / blade_len
    assert 0.45 < aspect < 0.78, f"obovate Quercus lobata blade aspect, got {aspect:.3f}"
    # Scan right half-widths along the mid-blade to verify deep pinnate sinuses (< 45% of peak lobe reach).
    mid_col = mask.shape[1] // 2
    right_reach = np.array(
        [
            int(np.flatnonzero(mask[y, mid_col:])[-1]) if mask[y, mid_col:].any() else 0
            for y in range(active[0] + blade_len // 7, active[-1] - blade_len // 7)
        ]
    )
    peaks = [
        i
        for i in range(6, len(right_reach) - 6)
        if right_reach[i] == right_reach[i - 6 : i + 7].max() and right_reach[i] > blade_len * 0.16
    ]
    assert len(peaks) >= 3, f"expected >= 3 distinct lateral lobes per side, got {len(peaks)}"
    deepest_sinus = min(int(right_reach[a:b].min()) for a, b in itertools.pairwise(peaks) if b - a > 8)
    assert deepest_sinus < right_reach.max() * 0.48, "sinuses must cut over halfway toward the midrib"
    # Sprig atlas cells stay clear of borders and have natural leaf coverage.
    small_recipe = {**valley_recipe, "leaves": {**valley_recipe["leaves"], "size": 512}}
    albedo, _normal = sprigs.compose(small_recipe, trees_dir)
    alpha = np.asarray(albedo.getchannel("A"), float) / 255.0
    leafy = float((alpha > 0.5).mean())
    assert 0.25 < leafy < 0.75
    assert alpha[:, [0, 255, 256, 511]].max() == 0

    # Grown tree: largest oak, tall visible trunk (2-4 m), uneven limb masses with gaps, drooping outer twigs, 2-8% sky.
    valley = treegrow.grow(valley_recipe, seed=1, leafy=leafy)
    coast = treegrow.grow(coast_recipe, seed=1)
    assert valley.stats["height"] > coast.stats["height"] + 6.0
    assert valley.stats["spread"] > coast.stats["spread"]
    assert 17.5 < valley.stats["height"] < 24.5
    assert 16.0 < valley.stats["spread"] < 25.0
    assert valley.stats["triangles"] <= 100_000
    assert valley.stats["dead_inner_twigs"] >= 15
    assert valley_recipe["sprigs"]["length"] <= 0.74, "oak leaves belong in small tufts, not large ferns or pancakes"
    assert valley_recipe["leaves"]["tuft_leaves"] <= 5, "avoid piling 15+ leaves into 40 cm maple-like blobs"

    # Verify outer fine twigs genuinely droop downward while inner limbs ascend.
    skeleton = treegrow._skeleton(valley_recipe, np.random.default_rng(1))
    valid = skeleton.parent >= 0
    edges = treegrow._unit(skeleton.points[valid] - skeleton.points[skeleton.parent[valid]])
    radial = np.hypot(skeleton.points[valid, 0], skeleton.points[valid, 2])
    outer_twigs = (radial > valley_recipe["crown"]["radius"] * 0.68) & (skeleton.radius[valid] <= 0.013)
    inner_limbs = (radial < valley_recipe["crown"]["radius"] * 0.45) & (skeleton.radius[valid] >= 0.05)
    assert outer_twigs.sum() > 50 and inner_limbs.sum() > 20
    assert float(edges[outer_twigs, 1].mean()) < -0.15, "outer twigs must droop downward"
    assert float(edges[inner_limbs, 1].mean()) > 0.25, "inner scaffold limbs must ascend"

    metrics = treegrow.crown_metrics(valley, valley_recipe, leafy=leafy)
    print("VALLEY_OAK", valley.stats, metrics)
    assert 0.02 <= metrics["open_sky"] <= 0.08, f"expected 2-8% open sky in crown, got {metrics}"
    assert metrics["irregularity"] > 1.25, f"expected uneven multi-mass outline, got {metrics}"
    assert metrics["solidity"] <= 0.92, f"expected visible sky gaps between limb masses (not a dome), got {metrics}"
    assert 2.5 <= metrics["trunk_clear"] <= 6.5, f"valley oak must show 2-4+ m of clear trunk, got {metrics}"


def test_toyon_red_berry_clusters_and_blue_elderberry_flat_fruit_heads(settings: Settings, recipe: Path) -> None:
    trees_dir = Path(__file__).parents[1] / "sources" / "trees"
    # Toyon (Heteromeles arbutifolia): bright winter scarlet hanging berry panicles covering the outer crown.
    toyon_recipe = treegrow.read(trees_dir / "toyon.json")
    toyon_albedo, _ = sprigs.compose_fruit(toyon_recipe, seed=0)
    t_arr = np.asarray(toyon_albedo, float) / 255.0
    assert t_arr[:, [0, 255, 256, 511], 3].max() == 0, "fruit atlas cells must not bleed across borders"
    t_opaque = t_arr[t_arr[..., 3] > 0.85][:, :3]
    red_pixels = (
        (t_opaque[:, 0] > 0.55) & (t_opaque[:, 0] > t_opaque[:, 1] * 2.5) & (t_opaque[:, 0] > t_opaque[:, 2] * 2.5)
    )
    assert red_pixels.mean() > 0.65, "toyon clusters must be predominantly bright scarlet berries"
    toyon = treegrow.grow(toyon_recipe, seed=2)
    assert toyon.fruit is not None and 600 <= toyon.stats["fruit_clusters"] <= 920
    assert toyon.stats["triangles"] <= 30_000
    assert toyon_recipe["sprigs"].get("bare_inner", 0.0) <= 0.30, "avoid stripping mid-crown arching stems bare"
    # Hanging panicles sit proud on the outer crown and hang vertically.
    t_clusters = toyon.fruit.points.reshape(int(toyon.stats["fruit_clusters"]), 8, 3)
    t_vspan = np.ptp(t_clusters[:, :, 1], axis=1).mean()
    t_hspan = np.hypot(np.ptp(t_clusters[:, :, 0], axis=1), np.ptp(t_clusters[:, :, 2], axis=1)).mean()
    assert 0.09 < t_vspan < 0.22 and t_vspan > t_hspan * 0.75
    fruit_r = float(np.hypot(toyon.fruit.points[:, 0], toyon.fruit.points[:, 2]).mean())
    leaf_r = float(np.hypot(toyon.leaves.points[:, 0], toyon.leaves.points[:, 2]).mean())
    assert fruit_r > leaf_r, "winter berry clusters must sit proud on the outside of the foliage"
    t_metrics = treegrow.crown_metrics(toyon, toyon_recipe)
    print("TOYON", toyon.stats, t_metrics)
    assert 0.02 <= t_metrics["open_sky"] <= 0.08, f"toyon crown open sky out of range: {t_metrics}"
    assert t_metrics["irregularity"] > 1.15, f"toyon outline too round: {t_metrics}"

    # Blue elderberry (Sambucus cerulea): flat-topped glaucous-blue umbel fruit heads, 8-20 cm across.
    elder_recipe = treegrow.read(trees_dir / "blue_elderberry.json")
    elder_albedo, _ = sprigs.compose_fruit(elder_recipe, seed=0)
    e_arr = np.asarray(elder_albedo, float) / 255.0
    e_opaque = e_arr[e_arr[..., 3] > 0.85][:, :3]
    blue_pixels = (e_opaque[:, 2] > e_opaque[:, 0] * 1.25) & (e_opaque[:, 2] > 0.25)
    assert blue_pixels.mean() > 0.65, "blue elderberry heads must be predominantly glaucous blue berries"
    elder = treegrow.grow(elder_recipe, seed=2)
    assert elder.fruit is not None and 250 <= elder.stats["fruit_clusters"] <= 500
    assert elder.stats["triangles"] <= 30_000
    assert elder.stats["dead_inner_twigs"] >= 10
    # Flat-topped heads: horizontal diameter 0.10-0.28 m, much wider than tall, normals pointing skyward.
    e_clusters = elder.fruit.points.reshape(int(elder.stats["fruit_clusters"]), 8, 3)
    e_vspan = float(np.ptp(e_clusters[:, :, 1], axis=1).mean())
    e_hspan = float(np.maximum(np.ptp(e_clusters[:, :, 0], axis=1), np.ptp(e_clusters[:, :, 2], axis=1)).mean())
    assert 0.10 < e_hspan < 0.28 and e_hspan > e_vspan * 2.5, (
        f"flat umbel geometry expected: h={e_hspan:.3f}, v={e_vspan:.3f}"
    )
    assert float(elder.fruit.normals[:, 1].mean()) > 0.65, "flat fruit heads must face upward toward the sky"
    e_metrics = treegrow.crown_metrics(elder, elder_recipe)
    assert 0.02 <= e_metrics["open_sky"] <= 0.08, f"elderberry crown open sky out of range: {e_metrics}"
    assert e_metrics["irregularity"] > 1.15, f"elderberry outline too round: {e_metrics}"

    # Verify GLB export writes a third cut-out fruit surface when configured, and none when absent.
    fruited = recipe.with_name("fruited.json")
    fruited.write_text(json.dumps({**RECIPE, "fruit": toyon_recipe["fruit"]}), encoding="utf-8")
    out = recipe.with_name("fruited.glb")
    Platform(settings).grow_tree(str(fruited), str(out))
    doc, _ = _glb(out)
    assert [m["name"] for m in doc["materials"]] == ["fruited_bark", "fruited_leaves", "fruited_fruit"]
    assert doc["materials"][2]["alphaMode"] == "MASK"


def test_standing_dead_oak_and_pine_have_peeling_bark_broken_limbs_and_no_fine_twigs(
    settings: Settings, recipe: Path
) -> None:
    trees_dir = Path(__file__).parents[1] / "sources" / "trees"
    dead_oak_recipe = treegrow.read(trees_dir / "dead_oak.json")
    dead_pine_recipe = treegrow.read(trees_dir / "dead_pine.json")
    oak = treegrow.grow(dead_oak_recipe, seed=0)
    pine = treegrow.grow(dead_pine_recipe, seed=0)
    oak_mid = treegrow.grow(treegrow.mid_recipe(dead_oak_recipe), seed=0)
    pine_mid = treegrow.grow(treegrow.mid_recipe(dead_pine_recipe), seed=0)
    print("DEAD_OAK", oak.stats, "mid_tris=", oak_mid.stats["triangles"])
    print("DEAD_PINE", pine.stats, "mid_tris=", pine_mid.stats["triangles"])
    for name, tree, mid_tree, _spec in (
        ("dead_oak", oak, oak_mid, dead_oak_recipe),
        ("dead_pine", pine, pine_mid, dead_pine_recipe),
    ):
        assert tree.stats["sprigs"] == 0 and len(tree.leaves.triangles) == 0, f"{name} must have no leaves"
        assert tree.bare_wood is not None and len(tree.bare_wood.triangles) > 200
        assert 0.25 < tree.stats["bare_wood_share"] < 0.92, f"{name} must show bark coming off: {tree.stats}"
        assert tree.stats["peel_flaps"] >= 20, f"{name} must have 3D peeling bark flaps"
        assert 15 <= tree.stats["broken_limbs"] < tree.stats["kept_chains"], (
            f"{name} must break some limbs but not unconditionally count unbroken ones: {tree.stats}"
        )
        assert tree.stats["max_joint_gap"] < 1e-4, f"{name} has a floating branch: {tree.stats}"
        assert tree.stats["triangles"] <= 25_000, f"{name} near exceeds 25k budget: {tree.stats}"
        assert mid_tree.stats["triangles"] <= 5_500, f"{name} mid exceeds 5k budget: {mid_tree.stats}"
        assert np.allclose(np.linalg.norm(tree.wood.normals, axis=1), 1.0, atol=1e-3)
        assert np.allclose(np.linalg.norm(tree.bare_wood.normals, axis=1), 1.0, atol=1e-3)
        # Zero orphan vertices in compacted bark and bare-wood parts.
        assert len(np.unique(tree.wood.triangles)) == len(tree.wood.points)
        assert len(np.unique(tree.bare_wood.triangles)) == len(tree.bare_wood.points)
        # Near and mid dead trees break the exact same limbs at the exact same cut lengths for the same seed.
        from scipy.spatial import cKDTree

        assert mid_tree.bare_wood is not None
        assert tree.dead_limb_ends is not None and mid_tree.dead_limb_ends is not None
        assert len(mid_tree.dead_limb_ends) >= 15
        tip_dist = cKDTree(tree.dead_limb_ends).query(mid_tree.dead_limb_ends)[0]
        assert float(tip_dist.max()) < 1e-4, (
            f"{name} mid broke different limbs or lengths than near (max tip drift={tip_dist.max():.4f} m)"
        )
        near_all = np.concatenate([tree.wood.points, tree.bare_wood.points])
        # Verify nothing floats above the trunk/connected mesh: every high vertex has a neighbour within 0.6 m.
        top_band = near_all[:, 1] > tree.stats["height"] - 1.5
        if top_band.any():
            below = near_all[~top_band]
            assert len(below) > 0 and cKDTree(below).query(near_all[top_band])[0].min() < 0.6, (
                f"{name} has disconnected geometry floating at the top"
            )
    # Verify broken_limbs drops to 0 when breaking is disabled (proves the metric actually measures breaks).
    unbroken_spec = {
        **dead_oak_recipe,
        "dead": {**dead_oak_recipe["dead"], "break_chance": 0.0, "big_break_chance": 0.0, "broken_top": False},
    }
    assert treegrow.grow(unbroken_spec, seed=0).stats["broken_limbs"] == 0
    # Dead oak: dense multi-forked scaffold down to finger-thick twigs + ridged root flare (not a uniform cone).
    assert oak.stats["kept_chains"] >= 180 and oak.stats["ends_per_100m3"] >= 22.0, (
        f"dead oak must keep rich forked twig scaffold, not antlers: {oak.stats}"
    )
    assert oak.stats["min_tip_radius"] <= 0.010
    assert oak.stats["spread"] / oak.stats["height"] > 0.72, f"dead oak should be broad: {oak.stats}"
    oak_all = np.concatenate([oak.wood.points, oak.bare_wood.points])
    base_ring = oak_all[(oak_all[:, 1] > 0.02) & (oak_all[:, 1] < 0.14)]
    base_r = np.hypot(base_ring[:, 0], base_ring[:, 2])
    assert float(np.percentile(base_r, 95) / np.percentile(base_r, 10)) > 1.28, (
        "dead oak root flare must be buttress ridges, not a uniform cone skirt"
    )
    # Dead pine: dozens of whorled broken stubs and limbs down the trunk, tall narrow straight spire.
    assert pine.stats["kept_chains"] >= 70 and pine.stats["ends_per_100m3"] >= 18.0, (
        f"dead pine must keep dozens of whorled stubs/limbs: {pine.stats}"
    )
    assert pine.stats["height"] > 14.0 and pine.stats["spread"] / pine.stats["height"] < 0.58, (
        f"dead pine should be tall and narrow: {pine.stats}"
    )
    # GLB export of a dead tree writes cut-out peeled bark + opaque bare_wood surfaces and no leaves surface.
    dead_path = recipe.with_name("dead_oak.json")
    dead_path.write_text(json.dumps({**dead_oak_recipe, "bark": RECIPE["bark"]}), encoding="utf-8")
    out = recipe.with_name("dead_oak.glb")
    Platform(settings).grow_tree(str(dead_path), str(out))
    doc, _ = _glb(out)
    assert [m["name"] for m in doc["materials"]] == ["dead_oak_bark", "dead_oak_bare_wood"]
    assert doc["materials"][0]["alphaMode"] == "MASK"


def test_dead_textures_are_periodic_and_boundary_inputs_do_not_crash(settings: Settings, recipe: Path) -> None:
    """Periodic U/V seamlessness of bare_wood and peeled_bark textures, plus valid edge-case inputs."""
    albedo, normal = sprigs.bare_wood_textures({"wood_colour": [0.55, 0.54, 0.52]}, size=256, seed=1)
    for img in (albedo, normal):
        arr = np.asarray(img, float)
        u_seam = float(np.abs(arr[:, 0] - arr[:, -1]).mean())
        u_inner = float(np.abs(arr[:, 1] - arr[:, 0]).mean())
        v_seam = float(np.abs(arr[0, :] - arr[-1, :]).mean())
        v_inner = float(np.abs(arr[1, :] - arr[0, :]).mean())
        assert u_seam <= max(u_inner * 1.6, 2.0), f"U wrap seam detected: seam={u_seam:.2f}, inner={u_inner:.2f}"
        assert v_seam <= max(v_inner * 1.6, 2.0), f"V wrap seam detected: seam={v_seam:.2f}, inner={v_inner:.2f}"
    peeled, bare_share = sprigs.peeled_bark_texture(albedo, {"bark_loss": 0.48, "bark_mask_size": 256}, seed=1)
    p_alpha = np.asarray(peeled.getchannel("A"), float)
    assert 0.38 < bare_share < 0.58
    u_inner_all = float(np.abs(np.diff(p_alpha, axis=1)).mean())
    v_inner_all = float(np.abs(np.diff(p_alpha, axis=0)).mean())
    assert float(np.abs(p_alpha[:, 0] - p_alpha[:, -1]).mean()) <= max(u_inner_all * 2.0, 4.0)
    assert float(np.abs(p_alpha[0, :] - p_alpha[-1, :]).mean()) <= max(v_inner_all * 2.0, 4.0)

    # Boundary inputs that previously crashed:
    leaf = sprigs._shape_leaf({"kind": "lobed", "width": 0.0}, {"colour": [0.3, 0.35, 0.15]}, 0)
    assert np.isfinite(leaf.colour).all() and np.isfinite(leaf.mask).all()
    tiny_alb, tiny_nrm = sprigs.bare_wood_textures({}, size=1, seed=0)
    assert tiny_alb.size == (2, 2) and tiny_nrm.size == (2, 2)
    f_alb, f_nrm = sprigs.compose_fruit(
        {
            "fruit": {
                "kind": "panicle",
                "size": 100,
                "grid": [3, 3],
                "span": 0.1,
                "berry_radius": 0.004,
                "berries": 12,
                "colour": [0.8, 0.1, 0.1],
            }
        }
    )
    assert f_alb.size == f_nrm.size == (99, 99)
    n_vec = np.asarray(f_nrm, float) / 127.5 - 1.0
    assert np.linalg.norm(n_vec, axis=2).min() > 0.85, "no uninitialized (0,0,0) normal margin"

    # Dead recipe with bark_loss=1.0 and peel_flaps=0 emits only bare_wood and does not crash.
    trees_dir = Path(__file__).parents[1] / "sources" / "trees"
    dead_oak = treegrow.read(trees_dir / "dead_oak.json")
    all_bare = {**dead_oak, "bark": RECIPE["bark"], "dead": {**dead_oak["dead"], "bark_loss": 1.0, "peel_flaps": 0}}
    bare_path = recipe.with_name("all_bare.json")
    bare_path.write_text(json.dumps(all_bare), encoding="utf-8")
    out = recipe.with_name("all_bare.glb")
    Platform(settings).grow_tree(str(bare_path), str(out))
    doc, _ = _glb(out)
    assert [m["name"] for m in doc["materials"]] == ["all_bare_bare_wood"]
    # crown_metrics handles a crown base above all points without crashing on histogram bin edges.
    grown = treegrow.grow(RECIPE, seed=0)
    high_base = {**RECIPE, "crown": {**RECIPE["crown"], "base": 50.0, "top": 60.0}}
    assert treegrow.crown_metrics(grown, high_base)["open_sky"] == 1.0


@pytest.mark.parametrize(
    "name",
    [
        "coast_live_oak",
        "white_alder",
        "western_sycamore",
        "fremont_cottonwood",
        "western_redbud",
        "hollyleaf_cherry",
        "california_black_walnut",
        "toyon",
        "blue_elderberry",
        "valley_oak",
        "dead_oak",
        "dead_pine",
    ],
)
def test_lighter_middle_distance_versions_preserve_silhouette_and_cut_triangles(name: str) -> None:
    trees_dir = Path(__file__).parents[1] / "sources" / "trees"
    full_recipe = treegrow.read(trees_dir / f"{name}.json")
    mid_spec = treegrow.mid_recipe(full_recipe)
    full = treegrow.grow(full_recipe, seed=2)
    mid = treegrow.grow(mid_spec, seed=2)
    ratio = mid.stats["triangles"] / full.stats["triangles"]
    assert 0.12 <= ratio <= 0.48, (
        f"{name} mid LOD ratio out of budget: {ratio:.3f} ({mid.stats['triangles']} / {full.stats['triangles']})"
    )
    assert abs(mid.stats["height"] - full.stats["height"]) <= full.stats["height"] * 0.10
    assert abs(mid.stats["spread"] - full.stats["spread"]) <= full.stats["spread"] * 0.12
    if full_recipe.get("dead"):
        assert mid.stats["sprigs"] == 0 and mid.bare_wood is not None
    else:
        assert mid_spec["leaves"]["size"] <= 1024, "mid LOD texture atlas must use <= 25% of full VRAM"
        full_m = treegrow.crown_metrics(full, full_recipe)
        mid_m = treegrow.crown_metrics(mid, mid_spec)
        assert abs(mid_m["open_sky"] - full_m["open_sky"]) <= 0.05, (
            f"{name} mid LOD open sky drifted too far: full={full_m}, mid={mid_m}"
        )


def test_mid_cli_flag_writes_lighter_glb(settings: Settings, recipe: Path) -> None:
    full_out = recipe.with_name("full.glb")
    mid_out = recipe.with_name("mid.glb")
    platform = Platform(settings)
    full_res = platform.grow_tree(str(recipe), str(full_out), seed=1)
    mid_res = platform.grow_tree(str(recipe), str(mid_out), seed=1, mid=True)
    assert mid_res["triangles"] < full_res["triangles"] * 0.65
    assert abs(mid_res["height"] - full_res["height"]) < 0.8


def test_efficiency_cpu_time_memory_and_zero_per_frame_cost() -> None:
    """Measures realistic multi-species generation CPU & peak RAM, and verifies runtime zero-cost invariants."""
    root = Path(__file__).parents[1]
    project = (root / "game" / "project.godot").read_text(encoding="utf-8")
    autoloads = project.split("[autoload]", 1)[1].split("[", 1)[0]
    assert "aaa_foliage" not in autoloads, "foliage must have no autoload (free when unused)"
    stand_gd = (root / "game" / "addons" / "aaa_foliage" / "tree_stand.gd").read_text(encoding="utf-8")
    assert "func _process(" not in stand_gd and "func _physics_process(" not in stand_gd, (
        "AaaTreeStand must do zero per-frame GDScript work and zero per-frame allocation"
    )
    trees_dir = root / "sources" / "trees"
    load_names = ("toyon", "blue_elderberry", "dead_oak", "dead_pine")
    tracemalloc.start()
    t0 = time.perf_counter()
    total_tris = 0
    for name in load_names:
        spec = treegrow.read(trees_dir / f"{name}.json")
        total_tris += int(treegrow.grow(spec, seed=0).stats["triangles"])
        total_tris += int(treegrow.grow(treegrow.mid_recipe(spec), seed=0).stats["triangles"])
    elapsed_s = time.perf_counter() - t0
    _cur, peak_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    peak_mb = peak_bytes / (1024 * 1024)
    print(f"EFFICIENCY load=8_meshes tris={total_tris} cpu_s={elapsed_s:.2f} peak_mb={peak_mb:.1f}")
    assert elapsed_s < 30.0, f"8-mesh realistic grove grow took {elapsed_s:.2f}s (budget < 30s)"
    assert peak_mb < 256.0, f"peak Python memory {peak_mb:.1f} MB (budget < 256 MB)"
