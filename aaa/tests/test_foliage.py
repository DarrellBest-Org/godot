"""The foliage add-on's tools: the plant reducer (Blender) and the tree stand (Godot)."""

from __future__ import annotations

import hashlib
import itertools
import json
import struct
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform, pair_ssim

LEAVES = 400
BARK_UV = [(i % 4 / 4, i // 4) for i in range(8)]


def _plant(folder: Path) -> Path:
    """A glTF plant standing 1 m off the origin: a square trunk and LEAVES leaves of 8 triangles each."""
    rng = np.random.default_rng(3)
    trunk = np.array([[x, y, z] for y in (0.5, 2.5) for x, z in ((0.9, -0.1), (1.1, -0.1), (1.1, 0.1), (0.9, 0.1))])
    sides = [(i, (i + 1) % 4, (i + 1) % 4 + 4, i + 4) for i in range(4)]
    trunk_faces = [t for a, b, c, d in sides for t in ((a, c, b), (a, d, c))]
    leaf_points, leaf_uv, leaf_faces = [], [], []
    for leaf in range(LEAVES):
        middle = np.array([1.0, 2.5, 0.0]) + rng.uniform(-1.0, 1.0, 3)
        for row in range(5):
            for column in range(2):
                leaf_points.append(middle + np.array([column * 0.05, row * 0.025, 0.002 * row * row]))
                leaf_uv.append((column, 1.0 - row / 4))
        for row in range(4):
            at = leaf * 10 + row * 2
            leaf_faces += [(at, at + 1, at + 3), (at, at + 3, at + 2)]
    blob, views, accessors = b"", [], []

    def add(data: np.ndarray, kind: str, component: int) -> int:
        nonlocal blob
        raw = data.tobytes()
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(raw)})
        entry: dict[str, Any] = {"bufferView": len(views) - 1, "componentType": component, "type": kind}
        entry["count"] = data.size if kind == "SCALAR" else len(data)
        if kind == "VEC3":
            entry |= {"min": data.min(axis=0).tolist(), "max": data.max(axis=0).tolist()}
        accessors.append(entry)
        blob += raw + b"\0" * (-len(raw) % 4)
        return len(accessors) - 1

    def part(points: Any, uv: Any, faces: Any, material: int) -> dict[str, Any]:
        return {
            "attributes": {
                "POSITION": add(np.asarray(points, np.float32), "VEC3", 5126),
                "TEXCOORD_0": add(np.asarray(uv, np.float32), "VEC2", 5126),
            },
            "indices": add(np.asarray(faces, np.uint32).reshape(-1), "SCALAR", 5125),
            "material": material,
        }

    primitives = [part(trunk, np.zeros((8, 2)), trunk_faces, 0), part(leaf_points, leaf_uv, leaf_faces, 1)]
    # The bark reads its picture through the second UV set, as some scans do.
    primitives[0]["attributes"]["TEXCOORD_1"] = add(np.asarray(BARK_UV, np.float32), "VEC2", 5126)
    Image.new("RGB", (32, 32), (60, 120, 40)).save(folder / "leaf.png")
    Image.new("L", (32, 32), 255).save(folder / "alpha.png")
    (folder / "plant.bin").write_bytes(blob)
    document = {
        "asset": {"version": "2.0"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": "plant"}],
        "meshes": [{"primitives": primitives}],
        "materials": [
            {"name": "bark", "pbrMetallicRoughness": {"baseColorTexture": {"index": 0, "texCoord": 1}}},
            {"name": "plant_leaves", "pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}},
        ],
        "textures": [{"source": 0}],
        "images": [{"uri": "leaf.png"}],
        "buffers": [{"uri": "plant.bin", "byteLength": len(blob)}],
        "bufferViews": views,
        "accessors": accessors,
    }
    path = folder / "plant.gltf"
    path.write_text(json.dumps(document))
    return path


def _document(glb: Path) -> dict[str, Any]:
    data = glb.read_bytes()
    length = struct.unpack_from("<I", data, 12)[0]
    parsed: dict[str, Any] = json.loads(data[20 : 20 + length])
    return parsed


def _floats(glb: Path, accessor: int, width: int) -> np.ndarray:
    data, document = glb.read_bytes(), _document(glb)
    start = 28 + struct.unpack_from("<I", data, 12)[0]
    entry = document["accessors"][accessor]
    view = document["bufferViews"][entry["bufferView"]]
    offset = start + view.get("byteOffset", 0) + entry.get("byteOffset", 0)
    return np.frombuffer(data, np.float32, entry["count"] * width, offset).reshape(-1, width)


@pytest.mark.blender
def test_a_reduced_plant_is_light_grounded_and_the_same_for_one_seed(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    source, alpha = str(_plant(tmp_path)), str(tmp_path / "alpha.png")
    made = {
        name: platform.foliage_reduce(source, str(tmp_path / name / "plant.glb"), alpha, leaf_triangles=400, seed=seed)
        for name, seed in (("a", 1), ("b", 1), ("c", 2))
    }
    assert made["a"]["of"] == LEAVES and made["a"]["leaves"] == 100, "400 triangles are 100 cards of 4"
    assert made["a"]["from"] == LEAVES * 8 + 8 and made["a"]["triangles"] == 408
    assert made["a"]["leaf_scale"] > 1.3, "kept leaves grow to make up for the lost ones"
    digest = {name: hashlib.sha256(Path(made[name]["model"]).read_bytes()).hexdigest() for name in made}
    assert digest["a"] == digest["b"] != digest["c"], "a seed picks the leaves"

    document = _document(Path(made["a"]["model"]))
    by_name = {
        document["materials"][p["material"]]["name"]: document["accessors"][p["attributes"]["POSITION"]]
        for p in document["meshes"][0]["primitives"]
    }
    bark = by_name["bark"]
    assert np.allclose(bark["min"], [-0.1, 0.0, -0.1], atol=1e-3), "origin on the ground, mid trunk"
    assert np.allclose(bark["max"], [0.1, 2.0, 0.1], atol=1e-3)
    for primitive in document["meshes"][0]["primitives"]:
        assert "TEXCOORD_1" not in primitive["attributes"], "Godot reads the first UV set, whatever the material says"
    assert '"texCoord": 1' not in json.dumps(document["materials"])
    primitives = document["meshes"][0]["primitives"]
    trunk = next(p for p in primitives if document["materials"][p["material"]]["name"] == "bark")
    assert np.ptp(_floats(Path(made["a"]["model"]), trunk["attributes"]["TEXCOORD_0"], 2), axis=0).min() > 0.5, (
        "the bark's own coordinates moved into the first set"
    )
    assert "plant_leaves" in by_name, "the leaf material keeps its name, which AaaTreeStand looks for"


def test_the_reducer_refuses_an_output_that_is_not_a_glb(settings: Settings, tmp_path: Path) -> None:
    with pytest.raises(AaaError, match="glb"):
        Platform(settings).foliage_reduce(str(tmp_path / "x.gltf"), str(tmp_path / "x.obj"))


@pytest.mark.godot
def test_a_tree_stand_is_seeded_spaced_and_keeps_out_of_its_boxes(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_foliage/tree_stand_check.gd")["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD STAND "))[len("BUILD STAND ") :])
    assert stats["a"] == stats["b"] and stats["a"]["trees"] != stats["other"]["trees"], "one seed, one stand"
    assert len(stats["a"]["trees"]) == stats["a"]["built"] == 12
    crowded = stats["crowded"]["trees"]
    assert 12 < len(crowded) < 500, "spacing limits a crowded stand"
    for i, (x, z, _model) in enumerate(crowded):
        assert abs(x) <= 10.0 and abs(z) <= 5.0 and not -2.0 < x < 2.0, "in the region, out of the box"
        for other_x, other_z, _other in crowded[:i]:
            assert (x - other_x) ** 2 + (z - other_z) ** 2 >= 1.5**2 - 1e-3
    leafy = sum(1 for *_at, model in stats["a"]["trees"] if model == 0)
    assert stats["a"]["leafy"] == leafy > 0, "only the leaf material gets the leaf shader"
    assert stats["a"]["shadows"] == 0
    # An impostor is built only where some camera position is past the swap distance, whatever preset is applied.
    assert stats["impostors"] == {"anywhere": 1, "near": 0, "across": 1, "near_low": 1, "near_high_again": 0}
    assert stats["gloss"]["near"] == stats["gloss"]["far"], "leaves keep their shine past the swap"
    assert stats["gloss"]["near"][1] == 0.5, "a waxed leaf"
    assert stats["white"] == [True, False], "all-white vertex colours are dropped, others kept"

    thinning = stats["thinning"]
    assert thinning["whole"], "full density draws the stored plants untouched"
    some, few = thinning["0.75"]["kept"], thinning["0.45"]["kept"]
    assert abs(len(some) - 750) <= 5 and abs(len(few) - 450) <= 5
    assert set(few) < set(some), "a lower density only takes away"
    assert max(b - a for a, b in itertools.pairwise(few)) <= 5, "thinned evenly, no bare patches"
    assert thinning["0.45"]["size"] == 1.5

    # The presets reach nodes already in the scene, and HIGH after LOW is HIGH again.
    presets = stats["presets"]
    assert presets["low"]["distance"] < presets["medium"]["distance"] < presets["high"]["distance"]
    assert presets["high"]["drawn"] == 1000 and presets["low"]["drawn"] < presets["medium"]["drawn"] < 1000

    # Three-tier LOD (near -> mid -> far): complementary dissolve, fruit shader, viewer culling, quality & cost.
    mid = stats["mid_lod"]
    assert mid["mid_distance"] < mid["far_distance"]
    assert mid["low_mid_distance"] < mid["mid_distance"]
    assert mid["bare_swap_point_ok"] and mid["fruit_shader_ok"]
    assert mid["near_dissolve_w"] == pytest.approx(mid["mid_distance"], rel=1e-4)
    assert mid["near_dissolve_in"] == 0.0
    assert mid["mid_dissolve_in"] == pytest.approx(mid["mid_distance"], rel=1e-4)
    assert mid["mid_dissolve_w"] == pytest.approx(mid["far_distance"], rel=1e-4)
    assert mid["anywhere"] == 1 and mid["near_only"] == 0 and mid["mid_band"] == 1
    assert not mid["processing"]
    load = mid["load_100"]
    assert load["trees"] == 100 and not load["processing"]
    assert load["build_ms"] < 5000.0 and load["mem_kb"] < 128 * 1024
    assert load["idle_ms_per_frame"] < 5.0 and load["idle_mem_delta_kb"] <= 16


@pytest.mark.render
def test_a_scanned_bush_hands_over_to_its_impostor_without_a_pop(settings: Settings, tmp_path: Path) -> None:
    """The camera backs away through LOW's swap distance twice: once with the handover, once with the mesh all the way.
    No pair of frames may differ more than the 0.02 budget beyond what the camera's own move does to that pair."""
    tree = "res://foliage/trees/searsia_lucida_a"
    arguments = ["swap", f"{tree}.glb", f"{tree}_far.tscn", str(tmp_path / "film"), "6.1", "180"]
    lines = Platform(settings).build("res://addons/aaa_foliage/tree_stand_check.gd", arguments, rendered=True)["lines"]
    marker = "BUILD STANDSWAP "
    run = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])
    assert run["triangles"][0] > 10_000 and run["triangles"][-1] == 2, "the film crosses the handover"
    swap, mesh = (np.array(pair_ssim([Path(frame) for frame in run["frames"][film]])[0]) for film in ("swap", "mesh"))
    print("DROP", float((mesh - swap).max()))
    assert (mesh - swap).max() <= 0.02


@pytest.mark.render
def test_a_far_sprig_draws_as_many_pixels_as_its_leaves_cover(settings: Settings) -> None:
    """A card a quarter covered by leaves stays a quarter covered 40 pixels wide. With one cut it fills in solid, and a
    crown's sprigs read as big leaves."""
    lines = Platform(settings).build("res://addons/aaa_foliage/tree_stand_check.gd", ["cover"], rendered=True)["lines"]
    marker = "BUILD LEAFCOVER "
    drawn = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])
    assert drawn["1_900"] == pytest.approx(drawn["leaves"], abs=0.03), "near, leaf by leaf"
    assert drawn["1_40"] == pytest.approx(drawn["leaves"], abs=0.05), "far, the same share"
    assert drawn["0_40"] > 2 * drawn["leaves"], "the card is far enough for one cut to fill it"


@pytest.mark.render
def test_a_tree_halfway_to_its_impostor_casts_one_shadow_not_two(settings: Settings) -> None:
    """Both versions are in the shadow map through the handover, and each must cast only its share of the pixels."""
    tree = "res://foliage/trees/searsia_lucida_a"
    arguments = ["shadow", f"{tree}.glb", f"{tree}_far.tscn"]
    lines = Platform(settings).build("res://addons/aaa_foliage/tree_stand_check.gd", arguments, rendered=True)["lines"]
    marker = "BUILD STANDSHADOW "
    lost = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])
    assert min(lost["mesh"], lost["impostor"]) > 0.01
    assert lost["handover"] <= max(lost["mesh"], lost["impostor"]) * 1.03
    assert lost["handover"] >= min(lost["mesh"], lost["impostor"]) * 0.97


def test_the_pool_trees_stand_outside_the_hall_and_cast_no_shadow() -> None:
    """The hall's sun patches and lightmap were made without trees: every stand keeps clear of the walls (z = -6 and 6)
    and casts nothing."""
    import re

    scene = (Path(__file__).resolve().parents[1] / "game/slices/pool/pool.tscn").read_text(encoding="utf-8")
    stands = re.findall(r'\[node name="\w+" type="Node3D" parent="Trees"[^\n]*\]\n(.*?)(?=\n\[)', scene, re.S)
    assert len(stands) == 6
    for stand in stands:
        z = float(re.search(r"transform = Transform3D\(([^)]*)\)", stand)[1].split(",")[11])  # type: ignore[index]
        depth = float(re.search(r"region = Vector2\(([^)]*)\)", stand)[1].split(",")[1])  # type: ignore[index]
        assert abs(z) - depth / 2 >= 6.0 + 1.5, "outside the walls"
        assert "cast_shadows = false" in stand
