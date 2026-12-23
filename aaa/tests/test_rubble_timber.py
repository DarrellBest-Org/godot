"""The timber pieces of addons/aaa_rubble (blender/rubble_timber.py): names, sizes, counts, closed meshes, atlas."""

from __future__ import annotations

from collections import Counter
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from test_rubble_brick import Glb

PIECES = Path(__file__).resolve().parent.parent / "game/addons/aaa_rubble/pieces"
VERSIONS = ("", "_mid", "_far")
DENSITY = 1500  # pixels per meter
# Length, thickness and width in millimeters, each with what a break, a lean tear, a bow or a nail may add or take.
SIZES = {
    "timber_splinter_01": ((200, 250), (8, 25), (18, 42)),
    "timber_splinter_02": ((80, 140), (5, 16), (12, 28)),
    "timber_stud_01": ((590, 630), (60, 95), (85, 108)),  # with its nails
    "timber_stud_02": ((1150, 1200), (36, 62), (85, 115)),
    "timber_stud_03": ((1600, 1670), (36, 58), (80, 105)),
    "timber_stud_04": ((2130, 2200), (75, 110), (100, 170)),  # 48 x 98 mm, bowed, with its nails
    "timber_joist_01": ((1290, 1340), (36, 66), (230, 275)),
    "timber_joist_02": ((2300, 2380), (38, 68), (230, 265)),
    "timber_board_01": ((1210, 1260), (17, 40), (135, 160)),
    "timber_board_02": ((570, 630), (17, 38), (135, 168)),
    "timber_frame_01": ((840, 900), (85, 115), (900, 1000)),
    "timber_ply_01": ((660, 730), (12, 30), (420, 500)),
}


@pytest.fixture(scope="module")
def glb() -> Glb:
    return Glb(PIECES / "timber.glb")


def test_every_piece_has_its_three_versions_on_one_slot(glb: Glb) -> None:
    assert set(glb.nodes) == {name + version for name in SIZES for version in VERSIONS}
    assert [material["name"] for material in glb.json["materials"]] == ["timber"]
    assert not glb.json.get("images"), "the textures lie beside the file"
    for node in glb.nodes.values():
        assert not {"translation", "rotation", "scale", "matrix"} & set(node), "every piece sits at the origin"


@pytest.mark.parametrize("name", SIZES)
def test_triangles_fall_from_version_to_version(glb: Glb, name: str) -> None:
    near, mid, far = (len(glb.mesh(name + version)["triangles"]) for version in VERSIONS)
    long = SIZES[name][0][1] > 1000 or "frame" in name  # the frame is three sticks, 2.3 m of them together
    assert 290 <= near <= (3000 if long else 1500)
    assert 0.18 <= mid / near <= 0.3
    assert 12 <= far <= 60


@pytest.mark.parametrize("name", SIZES)
def test_real_size_and_at_rest(glb: Glb, name: str) -> None:
    corners = glb.mesh(name)["POSITION"]
    low, high = corners.min(axis=0), corners.max(axis=0)
    assert np.abs(low + high).max() < 1e-4, "centred on its bounding box"
    size = (high - low) * 1000
    for value, (least, most) in zip(size, SIZES[name], strict=True):
        assert least <= value <= most
    for version in VERSIONS[1:]:
        other = np.ptp(glb.mesh(name + version)["POSITION"], axis=0) * 1000
        assert np.abs(other - size).max() < max(0.05 * max(size), 45), "the outline is kept"


@pytest.mark.parametrize("name", [name + version for name in SIZES for version in VERSIONS])
def test_closed_and_facing_out(glb: Glb, name: str) -> None:
    mesh = glb.mesh(name)
    points, welded = np.unique(mesh["POSITION"].round(6), axis=0, return_inverse=True)
    triangles = welded.reshape(-1)[mesh["triangles"]]
    edges = Counter((int(a), int(b)) for t in triangles for a, b in zip(t, np.roll(t, -1), strict=True))
    assert all(count == edges[(b, a)] for (a, b), count in list(edges.items()))
    a, b, c = (points[triangles[:, k]] for k in range(3))
    assert np.einsum("ij,ij->i", a, np.cross(b, c)).sum() > 0, "a positive volume"
    flat = np.cross(b - a, c - a)
    shading = mesh["NORMAL"][mesh["triangles"]].sum(axis=1)
    assert (np.einsum("ij,ij->i", flat, shading) > 0).mean() > 0.995


@pytest.mark.parametrize("name", SIZES)
def test_texture_scale_is_true_and_never_mirrored(glb: Glb, name: str) -> None:
    mesh = glb.mesh(name)
    assert mesh["TANGENT"].shape[1] == 4
    assert mesh["TEXCOORD_0"].min() >= 0 and mesh["TEXCOORD_0"].max() <= 1
    p, uv = (mesh[key].astype(float)[mesh["triangles"]] for key in ("POSITION", "TEXCOORD_0"))
    solid = np.linalg.norm(np.cross(p[:, 1] - p[:, 0], p[:, 2] - p[:, 0]), axis=1)
    e, f = (uv[:, 1] - uv[:, 0]) * 2048, (uv[:, 2] - uv[:, 0]) * 2048
    painted = -(e[:, 0] * f[:, 1] - e[:, 1] * f[:, 0])
    assert solid[painted < -0.5].sum() < 0.01 * solid.sum(), "text would read the right way round"
    density = np.sqrt(np.maximum(painted, 0) / np.maximum(solid, 1e-12))
    order = np.argsort(density)
    share = np.cumsum(solid[order]) / solid.sum()
    median, low = density[order][np.searchsorted(share, 0.5)], density[order][np.searchsorted(share, 0.05)]
    assert 0.93 * DENSITY < median < 1.05 * DENSITY and low > 0.55 * DENSITY


def test_only_the_painted_side_takes_a_colour(glb: Glb) -> None:
    for name in SIZES:
        for version in VERSIONS:
            mesh = glb.mesh(name + version)
            finish = mesh["COLOR_0"][:, :3].astype(float) > 0
            if name != "timber_board_01":
                assert not finish.any()
                continue
            assert (finish.all(axis=1) == finish.any(axis=1)).all(), "white or black"
            white = finish[mesh["triangles"]].all(axis=(1, 2))
            corners = mesh["POSITION"][mesh["triangles"][white]].astype(float)
            up = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])[:, 1] / 2
            assert 0.10 < up.sum() < 0.18, "the broad face that is up, 1.24 x 0.14 m less the break"


def test_atlas_size_and_measured_colours() -> None:
    images = {name: Image.open(PIECES / f"timber_{name}.jpg") for name in ("albedo", "normal", "orm")}
    assert all(image.size == (2048, 2048) and image.mode == "RGB" for image in images.values())
    assert sum(path.stat().st_size for path in PIECES.glob("timber*")) < 8_000_000
    value = np.asarray(images["albedo"]).astype(float) / 255
    linear = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
    luminance = linear @ (0.2126, 0.7152, 0.0722)
    assert np.quantile(luminance, 0.001) > 0.04 and np.quantile(luminance, 0.999) < 0.85
    # Rows of the strips (see REGIONS in the generator): aged fir, paint, torn wood.
    for top, bottom, low, high in ((16, 370, 0.17, 0.30), (644, 854, 0.17, 0.30), (886, 1036, 0.22, 0.35)):
        assert low < luminance[top:bottom].mean() < high
    assert 0.35 < luminance[1432:1572].mean() < 0.5
    paint = linear[402:612].reshape(-1, 3)
    clean = paint[paint.min(axis=1) > 0.4]
    assert len(clean) > 0.7 * len(paint) and np.ptp(clean.mean(axis=0)) < 0.02, "neutral"
    normal = np.asarray(images["normal"]).astype(float) / 127.5 - 1
    assert np.abs(normal[..., :2].mean(axis=(0, 1))).max() < 0.06
    assert np.quantile(normal[..., 2], 1e-4) > 0.3
    orm = np.asarray(images["orm"])
    assert np.median(orm[..., 1]) > 170 and orm[..., 2].mean() < 3, "matt, and no metal"
