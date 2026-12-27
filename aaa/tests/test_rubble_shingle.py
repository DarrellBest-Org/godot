"""The roof shingles of addons/aaa_rubble (blender/rubble_shingle.py): names, sizes, counts, faces outwards, atlas."""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from test_rubble_brick import Glb

PIECES = Path(__file__).resolve().parent.parent / "game/addons/aaa_rubble/pieces"
VERSIONS = ("", "_mid", "_far")
COUNTS = {"scrap": 3, "tab": 2, "strip": 2, "mat": 3, "deck": 3}
# Least and greatest length in meters, and the most triangles of the finest version.
LIMITS = {
    "scrap": (0.05, 0.2, 150),
    "tab": (0.28, 0.36, 150),
    "strip": (0.55, 0.95, 350),
    "mat": (0.75, 1.35, 1700),
    "deck": (1.2, 2.5, 3200),
}
NAMES = [f"shingle_{kind}_{k + 1:02}" for kind, count in COUNTS.items() for k in range(count)]


@pytest.fixture(scope="module")
def glb() -> Glb:
    return Glb(PIECES / "shingle.glb")


def test_every_piece_has_its_three_versions_on_one_slot(glb: Glb) -> None:
    assert set(glb.nodes) == {name + version for name in NAMES for version in VERSIONS}
    assert [material["name"] for material in glb.json["materials"]] == ["shingle"]
    assert not glb.json.get("images"), "the textures lie beside the file"
    for node in glb.nodes.values():
        assert not {"translation", "rotation", "scale", "matrix"} & set(node), "every piece sits at the origin"


@pytest.mark.parametrize("name", NAMES)
def test_size_and_triangles(glb: Glb, name: str) -> None:
    corners = glb.mesh(name)["POSITION"]
    low, high = corners.min(axis=0), corners.max(axis=0)
    assert np.abs(low + high).max() < 1e-4, "centred on its bounding box"
    shortest, longest, most = LIMITS[name.split("_")[1]]
    near, mid, far = (len(glb.mesh(name + version)["triangles"]) for version in VERSIONS)
    assert shortest < max(high - low) < longest
    assert most >= near > 2 * mid and mid > far


@pytest.mark.parametrize("name", [name + version for name in NAMES for version in VERSIONS])
def test_every_part_faces_outwards(glb: Glb, name: str) -> None:
    mesh = glb.mesh(name)
    points = mesh["POSITION"].astype(float)
    _, welded = np.unique(points.round(5), axis=0, return_inverse=True)
    welded = welded.reshape(-1)
    parent = list(range(welded.max() + 1))

    def root(k: int) -> int:
        while parent[k] != k:
            parent[k] = parent[parent[k]]
            k = parent[k]
        return k

    for a, b, c in welded[mesh["triangles"]]:
        parent[root(b)] = root(a)
        parent[root(c)] = root(a)
    a, b, c = (points[mesh["triangles"][:, k]] for k in range(3))
    volume = np.einsum("ij,ij->i", a, np.cross(b, c)) / 6
    part = np.array([root(k) for k in welded[mesh["triangles"][:, 0]]])
    # A board or rafter wound the wrong way shows its far inside: roof decks were see-through from behind.
    assert all(volume[part == k].sum() > 0 for k in np.unique(part))


def test_only_granules_take_the_roofs_colour(glb: Glb) -> None:
    for name in NAMES:
        for version in VERSIONS:
            finished = glb.mesh(name + version)["COLOR_0"][:, 0].astype(float) > 0
            assert finished.any() and not finished.all(), name + version


def test_atlas() -> None:
    images = {name: Image.open(PIECES / f"shingle_{name}.jpg") for name in ("albedo", "normal", "orm")}
    assert all(image.size == (2048, 2048) and image.mode == "RGB" for image in images.values())
    value = np.asarray(images["albedo"]).astype(float) / 255
    linear = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
    strip = linear[8:344, 8:1009].reshape(-1, 3).mean(axis=0)
    assert 0.45 < strip.mean() < 0.65 and np.ptp(strip) < 0.05, "neutral, the roof's own colour multiplies it"
    assert linear[1516:2036, 8:1009].mean() < 0.15, "felt is nearly black"
    orm = np.asarray(images["orm"])
    assert np.median(orm[..., 1]) > 200 and orm[..., 2].mean() < 3, "matt, and no metal"
