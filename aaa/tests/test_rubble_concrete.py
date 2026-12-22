"""The concrete pieces of addons/aaa_rubble (blender/rubble_concrete.py): names, sizes, counts, closed meshes, atlas."""

from __future__ import annotations

from collections import Counter
from pathlib import Path

import numpy as np
import pytest
from PIL import Image, JpegImagePlugin

from glb_compare import Glb

PIECES = Path(__file__).resolve().parent.parent / "game/addons/aaa_rubble/pieces"
VERSIONS = ("", "_mid", "_far")
#: Each piece's longest side in meters (least, most) and the most triangles its near version may have.
SIZES = {
    "concrete_chip_01": (0.15, 0.19, 700),
    "concrete_chip_02": (0.10, 0.15, 500),
    "concrete_chip_03": (0.06, 0.10, 400),
    "concrete_chunk_01": (0.60, 0.72, 1500),
    "concrete_chunk_02": (0.42, 0.55, 1500),
    "concrete_chunk_03": (0.32, 0.47, 1500),
    "concrete_slab_01": (1.60, 2.00, 3000),
    "concrete_slab_02": (1.20, 1.45, 3000),
    "concrete_slab_03": (1.00, 1.60, 3000),
    "concrete_slab_04": (0.80, 0.95, 1550),
    "block_whole_01": (0.38, 0.40, 1550),
    "block_broken_01": (0.28, 0.36, 1550),
    "block_broken_02": (0.22, 0.32, 1550),
    "block_lump_01": (0.80, 0.95, 2500),
}
WITH_BARS = {"concrete_slab_01", "concrete_slab_03"}


class Concrete(Glb):
    def __init__(self, path: Path) -> None:
        super().__init__(path)
        self.nodes = {node["name"]: node for node in self.json["nodes"]}

    def mesh(self, name: str) -> dict[str, np.ndarray]:
        (primitive,) = self.json["meshes"][self.nodes[name]["mesh"]]["primitives"]
        arrays = {key: self.accessor(index) for key, index in primitive["attributes"].items()}
        return {**arrays, "triangles": self.accessor(primitive["indices"]).reshape(-1, 3)}


@pytest.fixture(scope="module")
def glb() -> Concrete:
    return Concrete(PIECES / "concrete.glb")


def test_every_piece_has_its_three_versions_on_one_slot(glb: Concrete) -> None:
    assert set(glb.nodes) == {name + version for name in SIZES for version in VERSIONS}
    assert [material["name"] for material in glb.json["materials"]] == ["concrete"]
    assert not glb.json.get("images"), "the textures lie beside the file"
    for node in glb.nodes.values():
        assert not {"translation", "rotation", "scale", "matrix"} & set(node), "every piece sits at the origin"


@pytest.mark.parametrize("name", SIZES)
def test_real_size_and_falling_triangle_counts(glb: Concrete, name: str) -> None:
    low, high = (getattr(glb.mesh(name)["POSITION"], end)(axis=0) for end in ("min", "max"))
    assert np.abs(low + high).max() < 1e-4, "centred on its bounding box"
    size = high - low
    least, most, limit = SIZES[name]
    assert least <= size.max() <= most
    near, mid, far = (len(glb.mesh(name + version)["triangles"]) for version in VERSIONS)
    assert 300 <= near <= limit
    assert 0.2 <= mid / near <= 0.3
    assert 12 <= far <= 60
    if "slab" in name:
        assert size.argmin() == 1, "it lies flat"
    if name not in WITH_BARS:  # the far version has no bars
        assert np.abs(np.ptp(glb.mesh(name + "_far")["POSITION"], axis=0) - size).max() < 0.15 * size.max()


@pytest.mark.parametrize("name", [name + version for name in SIZES for version in VERSIONS])
def test_closed_and_facing_out(glb: Concrete, name: str) -> None:
    mesh = glb.mesh(name)
    points, welded = np.unique(mesh["POSITION"].round(6), axis=0, return_inverse=True)
    triangles = welded.reshape(-1)[mesh["triangles"]]
    edges = Counter((int(a), int(b)) for t in triangles for a, b in zip(t, np.roll(t, -1), strict=True))
    assert all(edges[(b, a)] == count for (a, b), count in list(edges.items()))
    a, b, c = (points[triangles[:, k]] for k in range(3))
    assert np.einsum("ij,ij->i", a, np.cross(b, c)).sum() > 0, "a positive volume"
    flat = np.cross(b - a, c - a)
    shading = mesh["NORMAL"][mesh["triangles"]].sum(axis=1)
    wrong = np.einsum("ij,ij->i", flat, shading) <= 0
    assert np.linalg.norm(flat[wrong], axis=1).sum() < 1e-3 * np.linalg.norm(flat, axis=1).sum()


@pytest.mark.parametrize("name", SIZES)
def test_only_cast_faces_are_white(glb: Concrete, name: str) -> None:
    mesh = glb.mesh(name)
    raw = mesh["COLOR_0"].astype(float)
    colour = raw[:, :3] / (1.0 if mesh["COLOR_0"].dtype.kind == "f" else np.iinfo(mesh["COLOR_0"].dtype).max)
    assert set(np.unique(colour.round(3))) <= {0.0, 1.0}
    white = colour[mesh["triangles"]].min(axis=(1, 2)) > 0.5
    a, b, c = (mesh["POSITION"][mesh["triangles"][:, k]].astype(float) for k in range(3))
    flat = np.cross(b - a, c - a) / 2
    if name.startswith("block") or name in ("concrete_chip_02", "concrete_chip_03"):
        assert not white.any()
        return
    assert flat[white, 1].max() > 0, "a cast face looks up"
    if "slab" in name:
        assert flat[white & (flat[:, 1] > 0), 1].sum() > 0.55 * np.maximum(flat[:, 1], 0).sum()


@pytest.mark.parametrize("name", SIZES)
def test_texture_scale_is_true_and_never_mirrored(glb: Concrete, name: str) -> None:
    mesh = glb.mesh(name)
    assert mesh["TANGENT"].shape[1] == 4
    assert mesh["TEXCOORD_0"].min() >= 0 and mesh["TEXCOORD_0"].max() <= 1
    p, uv = (mesh[key].astype(float)[mesh["triangles"]] for key in ("POSITION", "TEXCOORD_0"))
    solid = np.linalg.norm(np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0]), axis=1)
    e, f = (uv[:, 1] - uv[:, 0]) * 2048, (uv[:, 2] - uv[:, 0]) * 2048
    painted = -(e[:, 0] * f[:, 1] - e[:, 1] * f[:, 0])
    assert (painted < -0.5).sum() < 0.02 * len(painted), "text would read the right way round"
    density = np.sqrt(np.maximum(painted, 0) / np.maximum(solid, 1e-12))
    order = np.argsort(density)
    share = np.cumsum(solid[order]) / solid.sum()
    # Boards under a slab lie at 1185 pixels per meter, cast faces at 1450, breaks and block at 1600.
    assert 1150 < density[order][np.searchsorted(share, 0.5)] < 1750
    assert density[order][np.searchsorted(share, 0.05)] > 700


def test_atlas_size_and_measured_colours() -> None:
    images = {name: Image.open(PIECES / f"concrete_{name}.jpg") for name in ("albedo", "normal", "orm")}
    assert all(image.size == (2048, 2048) and image.mode == "RGB" for image in images.values())
    assert JpegImagePlugin.get_sampling(images["normal"]) == 0, "directions, so no halved channels"
    assert sum(path.stat().st_size for path in PIECES.glob("concrete*")) < 8_000_000
    value = np.asarray(images["albedo"]).astype(float) / 255
    linear = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
    luminance = linear @ (0.2126, 0.7152, 0.0722)
    assert np.quantile(luminance, 0.001) > 0.04 and np.quantile(luminance, 0.999) < 0.85
    block = luminance[40:600, 1300:2000]
    assert 0.25 < block.mean() < 0.35, "grey block"
    cast = np.asarray(images["albedo"])[40:700, 40:1200].astype(int)
    assert np.ptp(cast, axis=2).max() <= 6, "cast faces are neutral, for the paint"
    normal = np.asarray(images["normal"]).astype(float) / 127.5 - 1
    assert np.abs(normal[..., :2].mean(axis=(0, 1))).max() < 0.06
    assert np.median(np.asarray(images["orm"])[..., 1]) > 180, "matt"
