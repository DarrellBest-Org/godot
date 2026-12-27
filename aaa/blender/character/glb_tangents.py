"""Works out the tangents of a .glb again, so that two builds of a model are the same file.

Blender adds them up on several threads. The order, and with it the last digit, changes from run to run.
"""

from __future__ import annotations

import json
import struct
from pathlib import Path

import numpy as np

KINDS = {5123: "<u2", 5125: "<u4", 5126: "<f4"}
WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}


def _unit(v: np.ndarray) -> np.ndarray:
    return v / np.maximum(np.linalg.norm(v, axis=-1, keepdims=True), 1e-20)


def _flat(v: np.ndarray, normals: np.ndarray) -> np.ndarray:
    return _unit(v - normals * (v * normals).sum(-1, keepdims=True))


def by_angle(points: np.ndarray, normals: np.ndarray, uvs: np.ndarray, triangles: np.ndarray) -> np.ndarray:
    """The way of the texture's u on every vertex: that of its triangles, weighted by their angle there, which is how
    MikkTSpace, and so Blender's normal maps, have it."""
    p, n, t = points[triangles], normals[triangles], uvs[triangles]
    (du1, dv1), (du2, dv2) = (t[:, 1] - t[:, 0]).T, (t[:, 2] - t[:, 0]).T
    size = du1 * dv2 - du2 * dv1
    along = ((p[:, 1] - p[:, 0]) * dv2[:, None] - (p[:, 2] - p[:, 0]) * dv1[:, None]) * np.sign(size)[:, None]
    out = np.zeros_like(points)
    for i in range(3):
        ahead, behind = (_flat(p[:, (i + k) % 3] - p[:, i], n[:, i]) for k in (1, 2))
        angle = np.arccos(np.clip((ahead * behind).sum(1), -1.0, 1.0))
        np.add.at(out, triangles[:, i], _flat(along, n[:, i]) * angle[:, None])
    return _unit(out)


def settle(path: Path) -> None:
    """Replaces the tangents in the file. Those of vertices whose texture has no size stay as they are."""
    data = bytearray(path.read_bytes())
    length = struct.unpack_from("<I", data, 12)[0]
    about, start = json.loads(data[20 : 20 + length]), 28 + length

    def values(index: int) -> np.ndarray:
        accessor = about["accessors"][index]
        view, wide = about["bufferViews"][accessor["bufferView"]], WIDTHS[accessor["type"]]
        at = start + view.get("byteOffset", 0) + accessor.get("byteOffset", 0)
        kind = KINDS[accessor["componentType"]]
        return np.frombuffer(data, kind, accessor["count"] * wide, at).reshape(-1, wide)

    for mesh in about["meshes"]:
        for part in mesh["primitives"]:
            has = part["attributes"]
            if "TANGENT" not in has:
                continue
            points, normals, uvs = (values(has[k]).astype(np.float64) for k in ("POSITION", "NORMAL", "TEXCOORD_0"))
            triangles = values(part["indices"]).reshape(-1, 3).astype(np.int64)
            ways = by_angle(points, normals, uvs, triangles)
            known = ways.any(1)
            values(has["TANGENT"])[known, :3] = ways[known]
    path.write_bytes(data)
