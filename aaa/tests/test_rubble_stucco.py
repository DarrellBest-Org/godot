"""The stucco and plaster rubble pieces (blender/rubble_stucco.py): names, budgets, sizes, closed meshes, paint mask."""

from __future__ import annotations

import json
import struct
from functools import cache
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform
from glb_compare import glb_differences

ROOT = Path(__file__).resolve().parents[1]
PIECES = ROOT / "game" / "addons" / "aaa_rubble" / "pieces"
#: Shortest and longest side a piece may have, in meters.
SIZES = {
    **{f"stucco_shard_{i:02}": (0.06, 0.21) for i in range(1, 5)},
    **{f"stucco_slab_{i:02}": (0.3, 1.0) for i in range(1, 6)},
    **{f"plaster_lath_{i:02}": (0.3, 0.8) for i in range(1, 4)},
}
BUDGETS = {"": (300, 1500), "_mid": (60, 380), "_far": (12, 60)}
TYPES = {5121: np.uint8, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}


@cache
def _pieces() -> dict[str, dict[str, np.ndarray]]:
    """Every mesh of the set by node name, as its accessors' arrays."""
    data = (PIECES / "stucco.glb").read_bytes()
    length = struct.unpack_from("<I", data, 12)[0]
    gltf = json.loads(data[20 : 20 + length])
    assert not gltf.get("images"), "textures belong beside the GLB"
    assert [m["name"] for m in gltf["materials"]] == ["stucco"]
    body = data[28 + length :]

    def read(index: int) -> np.ndarray:
        accessor = gltf["accessors"][index]
        view = gltf["bufferViews"][accessor["bufferView"]]
        kind, width = TYPES[accessor["componentType"]], WIDTHS[accessor["type"]]
        offset = view.get("byteOffset", 0) + accessor.get("byteOffset", 0)
        values = np.frombuffer(body, kind, accessor["count"] * width, offset).reshape(-1, width)
        return values / np.iinfo(kind).max if accessor.get("normalized") else values

    pieces = {}
    for node in gltf["nodes"]:
        assert not {"translation", "rotation", "scale"} & node.keys(), f"{node['name']} is not at its origin"
        (primitive,) = gltf["meshes"][node["mesh"]]["primitives"]
        arrays = {name: read(index) for name, index in primitive["attributes"].items()}
        arrays["faces"] = read(primitive["indices"]).reshape(-1, 3).astype(int)
        pieces[node["name"]] = arrays
    return pieces


def test_the_set_has_every_piece_in_three_versions() -> None:
    assert set(_pieces()) == {name + version for name in SIZES for version in BUDGETS}


@pytest.mark.parametrize("name", SIZES)
def test_a_piece_is_real_size_in_budget_and_flat_on_its_back(name: str) -> None:
    for version, (least, most) in BUDGETS.items():
        piece = _pieces()[name + version]
        assert least <= len(piece["faces"]) <= most, name + version
        extent = np.ptp(piece["POSITION"], axis=0)
        assert SIZES[name][0] <= max(extent[0], extent[2]) <= SIZES[name][1]
        assert 0.015 <= extent[1] <= 0.08 and extent[1] == min(extent)
    near = _pieces()[name]["POSITION"]
    assert np.allclose(near.min(0) + near.max(0), 0, atol=1e-4)
    far = _pieces()[name + "_far"]["POSITION"]
    reach = 0.09 if name.startswith("stucco_slab") else 0.04  # the far version has no wire
    assert np.abs(far.min(0) - near.min(0)).max() < reach and np.abs(far.max(0) - near.max(0)).max() < reach


@pytest.mark.parametrize("version", BUDGETS)
@pytest.mark.parametrize("name", SIZES)
def test_a_piece_is_closed_and_faces_outwards(name: str, version: str) -> None:
    piece = _pieces()[name + version]
    points, faces = piece["POSITION"], piece["faces"]
    _, welded = np.unique(np.round(points * 1e6).astype(int), axis=0, return_inverse=True)
    corners = welded.reshape(-1)[faces]
    edges = np.concatenate([corners[:, [0, 1]], corners[:, [1, 2]], corners[:, [2, 0]]])
    balance: dict[tuple[int, int], int] = {}
    for a, b in edges.tolist():
        balance[min(a, b), max(a, b)] = balance.get((min(a, b), max(a, b)), 0) + (1 if a < b else -1)
    assert not any(balance.values()), "an edge lacks its neighbour"
    a, b, c = (points[faces[:, k]].astype(float) for k in range(3))
    assert (np.cross(a, b) * c).sum() / 6 > 0, "inside out"


@pytest.mark.parametrize("version", BUDGETS)
@pytest.mark.parametrize("name", SIZES)
def test_the_paint_mask_covers_the_finish_only(name: str, version: str) -> None:
    piece = _pieces()[name + version]
    assert {"NORMAL", "TANGENT", "TEXCOORD_0", "COLOR_0"} <= piece.keys()
    mask = piece["COLOR_0"][:, 0]
    assert set(np.unique(mask)) == {0.0, 1.0} and (piece["COLOR_0"][:, :3] == mask[:, None]).all()
    painted = mask[piece["faces"]]
    assert np.ptp(painted, axis=1).max() == 0, "a face is half painted"
    assert piece["NORMAL"][mask == 1, 1].min() > 0.8, "paint must face up"
    uv = piece["TEXCOORD_0"]
    assert uv.min() >= 0 and uv.max() <= 1


def test_the_painted_front_is_at_one_true_scale() -> None:
    for name, scale in (("stucco_slab_05", 1600), ("plaster_lath_03", 1400)):
        piece = _pieces()[name]
        faces = piece["faces"][piece["COLOR_0"][piece["faces"][:, 0], 0] == 1]

        def area(corners: np.ndarray) -> np.ndarray:
            u, v = corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]
            return np.abs(u[:, 0] * v[:, 1] - u[:, 1] * v[:, 0])

        ratio = np.sqrt(area(piece["TEXCOORD_0"][faces]).sum() / area(piece["POSITION"][faces][..., [0, 2]]).sum())
        assert ratio * 2048 == pytest.approx(scale, rel=0.02)


def test_the_atlas_is_2048_neutral_where_painted_and_in_measured_range() -> None:
    maps = {kind: PIECES / f"stucco_{kind}.jpg" for kind in ("albedo", "normal", "orm")}
    assert all(Image.open(path).size == (2048, 2048) for path in maps.values())
    assert sum(path.stat().st_size for path in PIECES.glob("stucco*")) < 8_000_000
    albedo = np.asarray(Image.open(maps["albedo"]).convert("RGB")).astype(float) / 255
    linear = np.where(albedo <= 0.04045, albedo / 12.92, ((albedo + 0.055) / 1.055) ** 2.4)
    assert np.percentile(linear, 0.1) > 0.035 and np.percentile(linear, 99.9) < 0.85
    paint = linear[16:816, 16:1648]
    assert np.ptp(paint.mean((0, 1))) < 0.01 and 0.5 < paint.mean() < 0.75


@pytest.mark.blender
def test_the_meshes_are_repeatable(settings: Settings, tmp_path: Path) -> None:
    script = ROOT / "blender" / "rubble_stucco.py"
    Platform(settings).blender_script(str(script), ["--out", str(tmp_path), "--skip-textures"])
    assert glb_differences(PIECES / "stucco.glb", tmp_path / "stucco.glb") == []
