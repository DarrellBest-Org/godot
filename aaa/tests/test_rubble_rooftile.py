"""The clay roof tile rubble pieces (blender/rubble_rooftile.py): names, budgets, sizes, closed meshes, clay mask."""

from __future__ import annotations

import json
import struct
from functools import cache
from pathlib import Path

import numpy as np
import pytest
from PIL import Image, JpegImagePlugin

from aaa_platform.config import Settings
from aaa_platform.service import Platform
from glb_compare import glb_differences

ROOT = Path(__file__).resolve().parents[1]
PIECES = ROOT / "game" / "addons" / "aaa_rubble" / "pieces"
#: Shortest and longest value of a piece's longest side, in meters.
SIZES = {
    **{f"rooftile_chip_{i:02}": (0.04, 0.13) for i in range(1, 4)},
    **{f"rooftile_half_{i:02}": (0.2, 0.46) for i in range(1, 4)},
    **{f"rooftile_whole_{i:02}": (0.43, 0.46) for i in range(1, 3)},
    "rooftile_s_01": (0.42, 0.45),
    "rooftile_s_half_01": (0.2, 0.33),
    "rooftile_stack_01": (0.45, 0.56),
}
WITH_MORTAR = {"rooftile_whole_02", "rooftile_stack_01"}
BUDGETS = {"": (150, 1500), "_mid": (24, 580), "_far": (12, 60)}
TYPES = {5121: np.uint8, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}


@cache
def _pieces() -> dict[str, dict[str, np.ndarray]]:
    """Every mesh of the set by node name, as its accessors' arrays."""
    data = (PIECES / "rooftile.glb").read_bytes()
    length = struct.unpack_from("<I", data, 12)[0]
    gltf = json.loads(data[20 : 20 + length])
    assert not gltf.get("images"), "textures belong beside the GLB"
    assert [m["name"] for m in gltf["materials"]] == ["rooftile"]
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


def _area(corners: np.ndarray) -> np.ndarray:
    u, v = corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]
    if corners.shape[2] == 2:
        return np.abs(u[:, 0] * v[:, 1] - u[:, 1] * v[:, 0]) / 2
    return np.linalg.norm(np.cross(u, v), axis=1) / 2


def test_the_set_has_every_piece_in_three_versions() -> None:
    assert set(_pieces()) == {name + version for name in SIZES for version in BUDGETS}


@pytest.mark.parametrize("name", SIZES)
def test_a_piece_is_real_size_in_budget_and_lies_down(name: str) -> None:
    for version, (least, most) in BUDGETS.items():
        piece = _pieces()[name + version]
        assert least <= len(piece["faces"]) <= most, name + version
        extent = np.ptp(piece["POSITION"], axis=0)
        assert SIZES[name][0] * 0.9 <= max(extent[0], extent[2]) <= SIZES[name][1]
        assert 0.008 <= extent[1] <= 0.15 and extent[1] == min(extent)
    near = _pieces()[name]["POSITION"]
    assert np.allclose(near.min(0) + near.max(0), 0, atol=1e-4)
    far = _pieces()[name + "_far"]["POSITION"]
    assert np.abs(far.min(0) - near.min(0)).max() < 0.02 and np.abs(far.max(0) - near.max(0)).max() < 0.02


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
def test_only_mortar_is_masked(name: str, version: str) -> None:
    piece = _pieces()[name + version]
    assert {"NORMAL", "TANGENT", "TEXCOORD_0", "COLOR_0"} <= piece.keys()
    mask = piece["COLOR_0"][:, 0]
    assert (piece["COLOR_0"][:, :3] == mask[:, None]).all()
    assert np.ptp(mask[piece["faces"]], axis=1).max() == 0, "a face is half tinted"
    expected = {0.0, 1.0} if name in WITH_MORTAR and version != "_far" else {1.0}
    assert set(np.unique(mask)) == expected
    uv = piece["TEXCOORD_0"]
    assert uv.min() >= 0 and uv.max() <= 1


@pytest.mark.parametrize("name", ["rooftile_whole_01", "rooftile_s_01", "rooftile_half_01"])
def test_the_faces_are_at_one_true_scale(name: str) -> None:
    piece = _pieces()[name]
    faces = piece["faces"]
    solid, flat = _area(piece["POSITION"][faces]), _area(piece["TEXCOORD_0"][faces]) * 2048**2
    broad = solid > np.percentile(solid, 60)  # the outer face and the underside, not the breaks
    assert np.sqrt(flat[broad].sum() / solid[broad].sum()) == pytest.approx(1500, rel=0.06)
    stretch = np.sqrt(flat[broad] / solid[broad]) / 1500
    assert stretch.min() > 0.75 and stretch.max() < 1.3


def test_the_atlas_is_2048_clay_coloured_and_in_measured_range() -> None:
    maps = {kind: PIECES / f"rooftile_{kind}.jpg" for kind in ("albedo", "normal", "orm")}
    for path in maps.values():
        image = Image.open(path)
        assert image.size == (2048, 2048) and JpegImagePlugin.get_sampling(image) == 0, "chroma must not be halved"
    assert sum(path.stat().st_size for path in PIECES.glob("rooftile*")) < 8_000_000
    albedo = np.asarray(Image.open(maps["albedo"]).convert("RGB")).astype(float) / 255
    linear = np.where(albedo <= 0.04045, albedo / 12.92, ((albedo + 0.055) / 1.055) ** 2.4)
    assert np.percentile(linear, 0.1) > 0.035 and np.percentile(linear, 99.9) < 0.85
    red, green, blue = linear[16:676, 16:2030].mean((0, 1))
    assert 0.2 < red < 0.4 and red > 1.6 * green > 1.6 * blue


@pytest.mark.blender
def test_the_meshes_are_repeatable(settings: Settings, tmp_path: Path) -> None:
    script = ROOT / "blender" / "rubble_rooftile.py"
    Platform(settings).blender_script(str(script), ["--out", str(tmp_path), "--skip-textures"])
    assert glb_differences(PIECES / "rooftile.glb", tmp_path / "rooftile.glb") == []
