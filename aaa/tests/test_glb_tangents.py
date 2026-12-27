"""Two builds of a head must be the same file, whatever Blender's threads did to the last digit of the tangents."""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import glb_tangents  # noqa: E402
from build_body import Glb  # noqa: E402

POINTS = np.array([[0.0, 0.0, 0.0], [2.0, 0.0, 0.0], [2.0, 1.0, 0.0], [0.0, 1.0, 0.0]])
UP = np.tile([0.0, 0.0, 1.0], (4, 1))
TRIANGLES = np.array([[0, 1, 2], [0, 2, 3]])


def _file(path: Path, tangents: np.ndarray, uvs: np.ndarray) -> Path:
    file = Glb()
    has = {
        "POSITION": file.add(POINTS.astype("<f4"), "VEC3", bounds=True),
        "NORMAL": file.add(UP.astype("<f4"), "VEC3"),
        "TEXCOORD_0": file.add(uvs.astype("<f4"), "VEC2"),
        "TANGENT": file.add(tangents.astype("<f4"), "VEC4"),
    }
    indices = file.add(TRIANGLES.astype("<u2").reshape(-1), "SCALAR")
    file.save(path, {"meshes": [{"primitives": [{"attributes": has, "indices": indices}]}]})
    return path


def test_a_wobble_in_the_last_digit_is_gone(tmp_path: Path) -> None:
    uvs, exact = POINTS[:, :2] * [0.5, 1.0], np.tile([1.0, 0.0, 0.0, 1.0], (4, 1))
    wobbly = exact + np.array([[0.0, 1e-4, 0.0, 0.0]] * 2 + [[0.0] * 4] * 2)
    a, b = _file(tmp_path / "a.glb", exact, uvs), _file(tmp_path / "b.glb", wobbly, uvs)
    assert a.read_bytes() != b.read_bytes()
    glb_tangents.settle(a)
    glb_tangents.settle(b)
    assert a.read_bytes() == b.read_bytes()


def test_vertices_without_a_texture_keep_what_they_had(tmp_path: Path) -> None:
    file = _file(tmp_path / "a.glb", np.tile([0.0, 1.0, 0.0, 1.0], (4, 1)), np.zeros((4, 2)))
    before = file.read_bytes()
    glb_tangents.settle(file)
    assert file.read_bytes() == before


def test_tangents_follow_the_texture_on_turned_and_mirrored_maps() -> None:
    u = POINTS[:, :2] * [0.5, 1.0]
    for uvs, way in ((u, [1, 0, 0]), (u * [-1, 1], [-1, 0, 0]), (u[:, ::-1], [0, 1, 0])):
        assert np.allclose(glb_tangents.by_angle(POINTS, UP, uvs, TRIANGLES), way)
