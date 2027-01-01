"""The count of guide points inside head, neck and trunk (hair_count.py), on a recording made up here."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import hair_count  # noqa: E402

from test_hair_motion import _ball  # noqa: E402


def _record(path: Path) -> None:
    """A trunk of radius 0.1 with the hair's origin 0.2 over it, and a head of 0.08 there. One guide of four points, the
    first held: in the first frame outside, in the second in the trunk, which has grown, in the third in the head."""
    parts, data = [], [np.array([[0, 0.09, 0, 1], [0.1, 0, 0, 0], [0.12, -0.1, 0, 0], [0.14, -0.2, 0, 0]], "<f4")]
    for mesh, radius in enumerate((0.1, 0.08)):
        corners = _ball(radius).corners[:, ::-1].reshape(-1, 3)  # wound as Godot has them
        many, shapes = len(corners), [0.5 * corners] if mesh == 0 else []
        parts.append({"mesh": mesh, "vertices": many, "triangles": many // 3, "each": 1, "shapes": len(shapes)})
        data += [corners.astype("<f4"), np.arange(many, dtype="<i4"), np.zeros(many, "<i4"), np.ones(many, "<f4")]
        data += [shape.astype("<f4") for shape in shapes]
    about = {"guides": 1, "points": 4, "frames": 3, "binds": 1, "shapes": 1, "relative": True, "parts": parts}
    for grown, points in (
        (0.0, [[0.1, 0, 0], [0.12, -0.1, 0], [0.14, -0.2, 0]]),
        (1.0, [[0.1, 0, 0], [0.12, -0.1, 0], [0.14, -0.2, 0]]),
        (0.0, [[0.05, 0.03, 0], [0.12, -0.1, 0], [0.14, -0.2, 0]]),
    ):
        at = np.array([5.0, 1.0, 0.0])
        for to in (at, at - [0.0, 0.2, 0.0], at, at):
            data.append(np.concatenate([np.eye(3), to[None]]).astype("<f4"))
        data.append(np.array([grown], "<f4"))
        data.append(np.column_stack([[[0, 0, 0], *points], np.zeros(4)]).astype("<f4"))
    header = json.dumps(about).encode()
    path.write_bytes(np.uint32(len(header)).tobytes() + header + b"".join(some.tobytes() for some in data))


def test_points_inside_are_counted_and_nothing_else(tmp_path: Path) -> None:
    _record(tmp_path / "three.hairs")
    found = hair_count.count(tmp_path / "three.hairs", np.arange(3))
    assert [one[:3] for one in found] == [(1, 3, 0), (2, 1, 1)], "in the trunk as it has grown, and in the head"
    assert np.allclose([one[3] for one in found], [0.01, 0.08 - np.hypot(0.05, 0.03)], atol=0.001)
