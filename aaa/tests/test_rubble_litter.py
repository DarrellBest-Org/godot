"""The litter of addons/aaa_rubble (blender/rubble_litter.py): names, sizes, counts, closed meshes, atlas."""

from __future__ import annotations

from collections import Counter
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from test_rubble_brick import Glb

PIECES = Path(__file__).resolve().parent.parent / "game/addons/aaa_rubble/pieces"
VERSIONS = ("", "_mid", "_far")
HANDFULS = [
    *(f"litter_grit_{k:02}" for k in (1, 2, 3)),
    *(f"litter_splinters_{k:02}" for k in (1, 2)),
    "litter_lath_01",
    "litter_scraps_01",
]
SHEETS = ["litter_large_sheet_01", "litter_large_sheet_02"]
RAGS = [f"litter_large_rag_{k:02}" for k in (1, 2, 3)]
NAMES = [*HANDFULS, *SHEETS, *RAGS]


@pytest.fixture(scope="module")
def glb() -> Glb:
    return Glb(PIECES / "litter.glb")


def test_every_piece_has_its_three_versions_on_one_slot(glb: Glb) -> None:
    assert set(glb.nodes) == {name + version for name in NAMES for version in VERSIONS}
    assert [material["name"] for material in glb.json["materials"]] == ["litter"]
    assert not glb.json.get("images"), "the textures lie beside the file"
    for node in glb.nodes.values():
        assert not {"translation", "rotation", "scale", "matrix"} & set(node), "every piece sits at the origin"


@pytest.mark.parametrize("name", NAMES)
def test_size_and_triangles(glb: Glb, name: str) -> None:
    corners = glb.mesh(name)["POSITION"]
    low, high = corners.min(axis=0), corners.max(axis=0)
    assert np.abs(low + high).max() < 1e-4, "centred on its bounding box"
    length = max(high - low)
    near, mid, far = (len(glb.mesh(name + version)["triangles"]) for version in VERSIONS)
    # A batch draws the triangles of its largest shape for every instance, so what lies about in thousands stays light and
    # under 0.3 m, the smallest size group.
    if name in RAGS:
        assert 0.4 < length < 0.8 and near < 1700 and far < 200
    else:
        assert 0.15 < length < 0.3 and near < 260 and far < 30
    assert near > 1.5 * mid and mid > 2 * far
    assert high[1] - low[1] < 0.45 * length, "it lies"


@pytest.mark.parametrize("name", [name + version for name in NAMES for version in VERSIONS])
def test_closed_or_two_sided(glb: Glb, name: str) -> None:
    mesh = glb.mesh(name)
    points, welded = np.unique(mesh["POSITION"].round(6), axis=0, return_inverse=True)
    triangles = welded.reshape(-1)[mesh["triangles"]]
    edges = Counter((int(a), int(b)) for t in triangles for a, b in zip(t, np.roll(t, -1), strict=True) if a != b)
    if not any(kind in name for kind in ("sheet", "rag", "scraps")):
        assert all(count == edges[(b, a)] for (a, b), count in edges.items()), "closed"
        return
    a, b, c = (mesh["POSITION"][mesh["triangles"][:, k]].astype(float) for k in range(3))
    area = np.cross(b - a, c - a) / 2
    assert np.abs(area.sum(axis=0)).max() < 0.1 * np.linalg.norm(area, axis=1).sum(), "seen from both sides"


def test_only_rags_take_a_colour(glb: Glb) -> None:
    for name in NAMES:
        for version in VERSIONS:
            colour = glb.mesh(name + version)["COLOR_0"][:, :3].astype(float)
            assert (colour > 0).all() if name in RAGS else not (colour > 0).any(), name + version


def test_atlas() -> None:
    images = {name: Image.open(PIECES / f"litter_{name}.jpg") for name in ("albedo", "normal", "orm")}
    assert all(image.size == (1024, 1024) and image.mode == "RGB" for image in images.values())
    assert sum(path.stat().st_size for path in PIECES.glob("litter*")) < 3_000_000
    value = np.asarray(images["albedo"]).astype(float) / 255
    linear = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
    cloth = linear[6:634, 6:634].reshape(-1, 3).mean(axis=0)
    assert 0.25 < cloth.mean() < 0.5 and np.ptp(cloth) < 0.05, "neutral, the piece's own colour multiplies it"
    luminance = linear @ (0.2126, 0.7152, 0.0722)
    assert 0.35 < luminance[6:314, 646:1018].mean() < 0.65, "newsprint"
    assert 0.45 < luminance[326:634, 646:1018].mean() < 0.75, "paper"
    orm = np.asarray(images["orm"])
    assert np.median(orm[..., 1]) > 170 and orm[..., 2].mean() < 3, "matt, and no metal"
