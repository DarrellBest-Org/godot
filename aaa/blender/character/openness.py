"""How much of what is around it each spot of the skin sees: the inside of a nostril sees little, a cheek all of it.

A game has no light that finds its way into a nostril or an ear, so what is lost there is painted into the skin.
"""

from __future__ import annotations

import ict_face
import numpy as np
from mathutils import Vector
from mathutils.bvhtree import BVHTree
from scipy.spatial import cKDTree
from skin_maps import Atlas, bounced, smooth

RAYS = 48
REACH = 2.5  # cm; anything farther away is the head's own large shape, which the game's lights do see
PAINTED = 0.2  # share (as a power) of the lost sky light that the skin's colour carries
WIDE_REACH = 7.0  # but its sky does not: brow, nose and jaw stand in the way of the light from there


def of_vertices(vertices: np.ndarray, triangles: np.ndarray, reach: float = REACH) -> tuple[np.ndarray, np.ndarray]:
    """Share of the light from all sides (0 to 1) that reaches each vertex, and the vertices' normals."""
    tree = BVHTree.FromPolygons(vertices.tolist(), triangles.tolist())
    normals = ict_face.vertex_normals(vertices, triangles)
    # Even over the hemisphere as light counts: a disc of points lifted onto it.
    step = np.arange(RAYS)
    radius, turn = np.sqrt((step + 0.5) / RAYS), step * 2.39996323
    aside = np.where(np.abs(normals[:, :1]) < 0.9, [[1.0, 0.0, 0.0]], [[0.0, 1.0, 0.0]])
    right = np.cross(aside, normals)
    right /= np.maximum(np.linalg.norm(right, axis=1, keepdims=True), 1e-9)
    up = np.cross(normals, right)
    seen = np.zeros(len(vertices))
    for r, t in zip(radius, turn, strict=True):
        ways = right * (r * np.cos(t)) + up * (r * np.sin(t)) + normals * np.sqrt(1.0 - r * r)
        for i, (start, way) in enumerate(zip(vertices + 0.02 * normals, ways, strict=True)):
            seen[i] += tree.ray_cast(Vector(start), Vector(way), reach)[0] is None
    return seen / RAYS, normals


def shade(atlas: Atlas, vertices: np.ndarray, seen: np.ndarray, normals: np.ndarray) -> np.ndarray:
    """What to multiply the skin's colour and shine by, on ``atlas``: 1 but in deep hollows."""
    return 0.18 + 0.82 * smooth(0.05, 0.5, _on(atlas, vertices, seen, normals))


def sky(atlas: Atlas, vertices: np.ndarray, seen: np.ndarray, normals: np.ndarray) -> np.ndarray:
    """Share of the sky's light on ``atlas``, from what is seen within ``WIDE_REACH``: the sockets are in shade, and the
    sides of the nose, and the skin under the lip and the jaw."""
    return bounced(0.25 + 0.75 * smooth(0.25, 0.95, _on(atlas, vertices, seen, normals)))


def _on(atlas: Atlas, vertices: np.ndarray, seen: np.ndarray, normals: np.ndarray) -> np.ndarray:
    away, near = cKDTree(vertices).query(atlas.position, k=8, workers=-1)
    # Thin parts have a vertex of their other side close by: only count those that face the same way.
    alike = np.clip((normals[near] * atlas.normal[..., None, :]).sum(-1), 0.0, 1.0) ** 2
    share = alike / (away + 0.02) + 1e-6
    return (seen[near] * share).sum(-1) / share.sum(-1)
