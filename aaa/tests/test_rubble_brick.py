"""The brick pieces of addons/aaa_rubble (blender/rubble_brick.py): names, sizes, counts, closed meshes, atlas."""

from __future__ import annotations

import json
import struct
from collections import Counter
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

PIECES = Path(__file__).resolve().parent.parent / "game/addons/aaa_rubble/pieces"
COUNTS = {"whole": 3, "half": 4, "chip": 4, "lump": 5}
NAMES = [f"brick_{kind}_{k + 1:02}" for kind, count in COUNTS.items() for k in range(count)]
TYPES = {5123: np.uint16, 5125: np.uint32, 5126: np.float32}
WIDTH = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}


class Glb:
    def __init__(self, path: Path) -> None:
        data = path.read_bytes()
        size = struct.unpack_from("<I", data, 12)[0]
        self.json: dict[str, Any] = json.loads(data[20 : 20 + size])
        self.binary = data[28 + size :]
        self.nodes = {node["name"]: node for node in self.json["nodes"]}

    def array(self, index: int) -> np.ndarray:
        accessor = self.json["accessors"][index]
        view = self.json["bufferViews"][accessor["bufferView"]]
        start = view.get("byteOffset", 0) + accessor.get("byteOffset", 0)
        width = WIDTH[accessor["type"]]
        values = np.frombuffer(self.binary, TYPES[accessor["componentType"]], accessor["count"] * width, start)
        return values.reshape(-1, width)

    def mesh(self, name: str) -> dict[str, np.ndarray]:
        (primitive,) = self.json["meshes"][self.nodes[name]["mesh"]]["primitives"]
        arrays = {key: self.array(index) for key, index in primitive["attributes"].items()}
        return {**arrays, "triangles": self.array(primitive["indices"]).reshape(-1, 3)}


@pytest.fixture(scope="module")
def glb() -> Glb:
    return Glb(PIECES / "brick.glb")


def test_every_piece_has_its_three_versions_on_one_slot(glb: Glb) -> None:
    assert set(glb.nodes) == {name + version for name in NAMES for version in ("", "_mid", "_far")}
    assert [material["name"] for material in glb.json["materials"]] == ["brick"]
    assert not glb.json.get("images"), "the textures lie beside the file"
    for node in glb.nodes.values():
        assert not {"translation", "rotation", "scale", "matrix"} & set(node), "every piece sits at the origin"


@pytest.mark.parametrize("name", NAMES)
def test_triangles_fall_from_version_to_version(glb: Glb, name: str) -> None:
    near, mid, far = (len(glb.mesh(name + version)["triangles"]) for version in ("", "_mid", "_far"))
    assert 300 <= near <= 1500
    assert 0.2 <= mid / near <= 0.3
    assert 12 <= far <= 60


@pytest.mark.parametrize("name", NAMES)
def test_real_size_and_at_rest(glb: Glb, name: str) -> None:
    corners = glb.mesh(name)["POSITION"]
    low, high = corners.min(axis=0), corners.max(axis=0)
    assert np.abs(low + high).max() < 1e-4, "centred on its bounding box"
    x, y, z = (high - low) * 1000
    kind = name.split("_")[1]
    if kind in ("whole", "half"):
        assert 85 < z < 100 and 52 < y < 80, "on its bed, with some mortar"
        assert (195 < x < 215) if kind == "whole" else (80 < x < 160)
    elif kind == "chip":
        assert 30 <= max(x, z) <= 95 and y <= min(x, z)
    else:
        assert 250 < x < 600 and y <= min(x, z) + 15
    for version in ("_mid", "_far"):
        other = np.ptp(glb.mesh(name + version)["POSITION"], axis=0) * 1000
        assert np.abs(other - (x, y, z)).max() < 0.15 * max(x, y, z), "the outline is kept"


@pytest.mark.parametrize("name", [name + version for name in NAMES for version in ("", "_mid", "_far")])
def test_closed_and_facing_out(glb: Glb, name: str) -> None:
    mesh = glb.mesh(name)
    points, welded = np.unique(mesh["POSITION"].round(6), axis=0, return_inverse=True)
    triangles = welded.reshape(-1)[mesh["triangles"]]
    edges = Counter((int(a), int(b)) for t in triangles for a, b in zip(t, np.roll(t, -1), strict=True))
    assert all(count == 1 and edges[(b, a)] == 1 for (a, b), count in list(edges.items()))
    a, b, c = (points[triangles[:, k]] for k in range(3))
    assert np.einsum("ij,ij->i", a, np.cross(b, c)).sum() > 0, "a positive volume"
    flat = np.cross(b - a, c - a)
    shading = mesh["NORMAL"][mesh["triangles"]].sum(axis=1)
    assert (np.einsum("ij,ij->i", flat, shading) > 0).all()


@pytest.mark.parametrize("name", NAMES)
def test_texture_scale_is_true_and_never_mirrored(glb: Glb, name: str) -> None:
    mesh = glb.mesh(name)
    assert mesh["TANGENT"].shape[1] == 4
    assert mesh["TEXCOORD_0"].min() >= 0 and mesh["TEXCOORD_0"].max() <= 1
    p, uv = (mesh[key].astype(float)[mesh["triangles"]] for key in ("POSITION", "TEXCOORD_0"))
    solid = np.linalg.norm(np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0]), axis=1)
    e, f = (uv[:, 1] - uv[:, 0]) * 2048, (uv[:, 2] - uv[:, 0]) * 2048
    painted = -(e[:, 0] * f[:, 1] - e[:, 1] * f[:, 0])
    assert (painted > -0.5).all(), "text would read the right way round"
    density = np.sqrt(np.maximum(painted, 0) / np.maximum(solid, 1e-12))
    # Projected onto the nearest plane, so a slanting triangle gets a little less.
    order = np.argsort(density)
    share = np.cumsum(solid[order]) / solid.sum()
    median, low = density[order][np.searchsorted(share, 0.5)], density[order][np.searchsorted(share, 0.03)]
    assert 1900 < median < 2150 and low > 1200


def test_atlas_size_and_measured_colours() -> None:
    images = {name: Image.open(PIECES / f"brick_{name}.jpg") for name in ("albedo", "normal", "orm")}
    assert all(image.size == (2048, 2048) and image.mode == "RGB" for image in images.values())
    assert sum(path.stat().st_size for path in PIECES.glob("brick*")) < 8_000_000
    value = np.asarray(images["albedo"]).astype(float) / 255
    linear = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
    luminance = linear @ (0.2126, 0.7152, 0.0722)
    assert np.quantile(luminance, 0.001) > 0.04 and np.quantile(luminance, 0.999) < 0.85
    normal = np.asarray(images["normal"]).astype(float) / 127.5 - 1
    assert np.abs(normal[..., :2].mean(axis=(0, 1))).max() < 0.06
    assert np.quantile(normal[..., 2], 1e-4) > 0.3, "no slope steeper than the atlas allows, but for JPEG's few errors"
    orm = np.asarray(images["orm"])
    assert np.median(orm[..., 1]) > 180 and orm[..., 2].mean() < 3, "matt, and no metal"
