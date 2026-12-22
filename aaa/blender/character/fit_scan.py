"""Fits the ICT-FaceKit head to a photogrammetry head, so a raw scan gets clean topology, UVs, eyes and teeth.

    python fit_scan.py <scan .gltf/.glb> <landmarks .json> <ICT-FaceKit/FaceXModel> <out .npz>

Landmarks are the 68 Multi-PIE points of the scan's face in its own space after Blender's glTF import (Z up), or null
for a point that cannot be seen. Three steps: pose and scale from the landmarks; the kit's identity and expression
shapes, solved against the landmarks and the nearest scan surface; then a smooth free-form pull of every skin vertex onto
the surface, so the scan's photo lands on the right spot of the mesh. Saves ``vertices`` (kit space, centimetres) and the
similarity that takes kit space to the scan (``scale``, ``rotation``, ``translation``).
"""

from __future__ import annotations

import json
import sys
from dataclasses import dataclass
from pathlib import Path

import bpy
import numpy as np
from mathutils import Vector
from mathutils.bvhtree import BVHTree
from scipy import sparse
from scipy.interpolate import CubicSpline
from scipy.sparse.linalg import splu
from scipy.spatial import cKDTree

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ict_face

SKIN_VERTICES = 11248  # face, head and neck come first in the kit
EXPRESSIONS = (
    "browDown_L", "browDown_R", "browInnerUp_L", "browInnerUp_R", "browOuterUp_L", "browOuterUp_R", "cheekSquint_L",
    "cheekSquint_R", "cheekRaiser_L", "cheekRaiser_R", "eyeSquint_L", "eyeSquint_R", "eyeBlink_L", "eyeBlink_R",
    "mouthSmile_L", "mouthSmile_R", "mouthPress_L", "mouthPress_R", "mouthRollUpper", "mouthRollLower", "mouthDimple_L",
    "mouthDimple_R", "mouthStretch_L", "mouthStretch_R", "noseSneer_L", "noseSneer_R", "mouthShrugUpper", "mouthShrugLower",
)  # fmt: skip


@dataclass
class Scan:
    points: np.ndarray
    normals: np.ndarray
    triangles: np.ndarray  # corner indices into points
    uvs: np.ndarray  # per triangle corner


def load_scan(path: Path) -> Scan:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.import_scene.gltf(filepath=str(path))
    points, normals, triangles, uvs, base = [], [], [], [], 0
    for thing in [o for o in bpy.context.scene.objects if o.type == "MESH"]:
        mesh = thing.data
        mesh.calc_loop_triangles()
        matrix = np.array(thing.matrix_world)
        co, no = np.empty(len(mesh.vertices) * 3), np.empty(len(mesh.vertices) * 3)
        mesh.vertices.foreach_get("co", co)
        mesh.vertices.foreach_get("normal", no)
        tri, loops = np.empty(len(mesh.loop_triangles) * 3, np.int32), np.empty(len(mesh.loop_triangles) * 3, np.int32)
        mesh.loop_triangles.foreach_get("vertices", tri)
        mesh.loop_triangles.foreach_get("loops", loops)
        uv = np.empty(len(mesh.loops) * 2)
        mesh.uv_layers[0].data.foreach_get("uv", uv)
        points.append(co.reshape(-1, 3) @ matrix[:3, :3].T + matrix[:3, 3])
        normal = no.reshape(-1, 3) @ np.linalg.inv(matrix[:3, :3])
        normals.append(normal / np.maximum(np.linalg.norm(normal, axis=1, keepdims=True), 1e-9))
        triangles.append(tri.reshape(-1, 3) + base)
        uvs.append(uv.reshape(-1, 2)[loops].reshape(-1, 3, 2))
        base += len(mesh.vertices)
    return Scan(np.concatenate(points), np.concatenate(normals), np.concatenate(triangles), np.concatenate(uvs))


def similarity(source: np.ndarray, target: np.ndarray) -> tuple[float, np.ndarray, np.ndarray]:
    """Scale, rotation and translation taking source points onto target points (Umeyama, 1991)."""
    a, b = source.mean(0), target.mean(0)
    u, s, vt = np.linalg.svd((target - b).T @ (source - a) / len(source))
    flip = np.diag([1.0, 1.0, np.sign(np.linalg.det(u @ vt))])
    rotation = u @ flip @ vt
    scale = float(np.trace(np.diag(s) @ flip) / ((source - a) ** 2).sum() * len(source))
    return scale, rotation, b - scale * rotation @ a


def vertex_normals(vertices: np.ndarray, triangles: np.ndarray) -> np.ndarray:
    a, b, c = (vertices[triangles[:, i]] for i in range(3))
    face = np.cross(b - a, c - a)
    out = np.zeros_like(vertices)
    for i in range(3):
        np.add.at(out, triangles[:, i], face)
    return out / np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-12)


class Matcher:
    """Nearest scan point of each kit vertex, with the pairs that cannot be right thrown out."""

    def __init__(self, scan: Scan, scale: float, rotation: np.ndarray, translation: np.ndarray) -> None:
        self.points = (scan.points - translation) @ rotation / scale  # scan in kit space
        self.normals = scan.normals @ rotation
        self.tree = cKDTree(self.points)

    def __call__(self, vertices: np.ndarray, normals: np.ndarray, reach: float) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        distance, index = self.tree.query(vertices, workers=-1)
        agree = (normals * self.normals[index]).sum(1) > 0.6
        return self.points[index], self.normals[index], agree & (distance < reach)


def cavities(vertices: np.ndarray, triangles: np.ndarray, reach: float = 1.6) -> np.ndarray:
    """Vertices that face another part of the skin close by: inside the nostrils, the ear canal, between the lips."""
    tree = BVHTree.FromPolygons(vertices.tolist(), triangles.tolist())
    normals = vertex_normals(vertices, triangles)
    return np.array([
        tree.ray_cast(Vector(v + 0.02 * n), Vector(n), reach)[0] is not None for v, n in zip(vertices, normals, strict=True)
    ])  # fmt: skip


def close_lips(vertices: np.ndarray) -> np.ndarray:
    """The skin with its lips meeting: the gap between the inner lip landmarks is shared out, fading over the lips."""
    marks = vertices[ict_face.LANDMARKS]
    corners = marks[[60, 64]]
    upper, lower = marks[[61, 62, 63]], marks[[67, 66, 65]]
    x = np.concatenate([corners[:1, 0], (upper[:, 0] + lower[:, 0]) / 2.0, corners[1:, 0]])
    along = np.argsort(x)
    gap = np.concatenate([[np.zeros(3)], upper - lower, [np.zeros(3)]])
    seam = np.concatenate([corners[:1], (upper + lower) / 2.0, corners[1:]])
    grid = np.linspace(x.min(), x.max(), 200)
    line = np.stack([CubicSpline(x[along], seam[along, i])(grid) for i in range(3)], -1)
    share = np.stack([CubicSpline(x[along], gap[along, i])(grid) for i in range(3)], -1)
    distance, index = cKDTree(line).query(vertices)
    fade = np.clip(1.0 - (distance - 0.25) / 0.9, 0.0, 1.0)
    fade = fade * fade * (3.0 - 2.0 * fade)
    side = np.sign(((vertices - line[index]) * share[index]).sum(1))
    # A hair past touching, so no light gets through the seam.
    return vertices - (0.62 * side * fade)[:, None] * share[index]


def main(argv: list[str]) -> None:
    args = [Path(a) for a in argv]
    scan = load_scan(args[0])
    marks = json.loads(args[1].read_text(encoding="utf-8"))["landmarks"]
    seen = [i for i, mark in enumerate(marks) if mark is not None]
    target = np.array([marks[i] for i in seen], np.float64)
    head = ict_face.load(args[2], 0, 0.0)
    mean = head.vertices
    names = [f"identity{i:03d}" for i in range(60)] + list(EXPRESSIONS)
    shapes = np.stack([ict_face._vertices(args[2] / f"{name}.obj") - mean for name in names])
    mark_index = np.array(ict_face.LANDMARKS)[seen]
    triangles = np.array([t for f in head.faces[: ict_face.MOUTH[0]] for t in ([f[0], f[1], f[2]], [f[0], f[2], f[3]])  if len(f) == 4])  # fmt: skip
    top = mean[ict_face.LANDMARKS][:, 1].max() + 4.0

    vertices = mean.copy()
    weights = np.zeros(len(names))
    for step in range(12):
        scale, rotation, translation = similarity(vertices[mark_index], target)
        match = Matcher(scan, scale, rotation, translation)
        normals = vertex_normals(vertices[:SKIN_VERTICES], triangles)
        found, found_normals, good = match(vertices[:SKIN_VERTICES], normals, 2.5 if step < 6 else 1.2)
        good &= (mean[:SKIN_VERTICES, 1] > -13.0) & (mean[:SKIN_VERTICES, 1] < top)  # not the shirt, not the hair
        rows = np.nonzero(good)[0]
        # Point to plane on the surface, point to point on the landmarks.
        surface = np.einsum("kij,ij->ik", shapes[:, rows], found_normals[rows])
        surface_goal = ((found[rows] - mean[rows]) * found_normals[rows]).sum(1)
        mark_goal = (target - translation) @ rotation / scale - mean[mark_index]
        w_mark = 30.0 if step < 6 else 20.0
        rigid = np.sqrt(np.concatenate([np.full(60, 40.0), np.full(len(EXPRESSIONS), 40.0)]))
        system = np.vstack([surface, w_mark * shapes[:, mark_index].reshape(len(names), -1).T, np.diag(rigid)])
        goal = np.concatenate([surface_goal, w_mark * mark_goal.ravel(), np.zeros(len(names))])
        weights = np.linalg.lstsq(system, goal, rcond=None)[0]
        weights[60:] = np.clip(weights[60:], 0.0, 1.0)
        vertices = mean + np.tensordot(weights, shapes, 1)
        print(f"FIT step {step}: landmarks {np.linalg.norm(vertices[mark_index] - mean[mark_index] - mark_goal, axis=1).mean():.3f} cm,"
              f" surface {np.abs(((vertices[rows] - found[rows]) * found_normals[rows]).sum(1)).mean():.3f} cm")  # fmt: skip

    worst = np.argsort(-np.linalg.norm(vertices[mark_index] - mean[mark_index] - mark_goal, axis=1))[:8]
    print('FIT worst', [(seen[i], (vertices[mark_index] - mean[mark_index] - mark_goal)[i].round(2).tolist()) for i in worst])
    # Free-form: every skin vertex may move, but neighbours must move alike; the stiffness is let go step by step.
    edges = np.unique(np.sort(np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]]), axis=1), axis=0)
    ones = np.ones(len(edges))
    spread = sparse.coo_matrix(
        (np.concatenate([ones, -ones]), (np.tile(np.arange(len(edges)), 2), edges.T.ravel())), (len(edges), SKIN_VERTICES)
    ).tocsr()
    laplacian = spread.T @ spread
    open_air = ~cavities(mean[:SKIN_VERTICES], triangles)  # a scan only sees the outside
    eyes = [centre for centre, _ in ict_face.eyeballs(ict_face.Head(vertices, head.uvs, head.faces, head.face_uvs))]
    start = vertices.copy()
    skin = vertices[:SKIN_VERTICES].copy()
    scale, rotation, translation = similarity(vertices[mark_index], target)
    match = Matcher(scan, scale, rotation, translation)
    mark_goal = (target - translation) @ rotation / scale
    for step, stiffness in enumerate((60.0, 30.0, 15.0, 8.0, 4.0, 2.0, 1.0, 1.0)):
        found, _, good = match(skin, vertex_normals(skin, triangles), 1.5 if step < 3 else 0.8)
        trust = (good & open_air).astype(float) * (mean[:SKIN_VERTICES, 1] > -13.5)
        near_eye = np.min([np.linalg.norm(skin - e, axis=1) for e in eyes], axis=0)
        trust *= np.clip((near_eye - 1.95) / 0.6, 0.0, 1.0)  # lids stay with the landmarks: the scan's eyes are a dented surface
        pull = sparse.diags(trust)
        system = pull + stiffness * laplacian + 1e-4 * sparse.identity(SKIN_VERTICES)
        goal = trust[:, None] * (found - start[:SKIN_VERTICES])
        anchor = np.zeros(SKIN_VERTICES)
        on_skin = mark_index < SKIN_VERTICES
        strength = 4.0 if step < 5 else 1.0
        anchor[mark_index[on_skin]] = strength
        goal[mark_index[on_skin]] += strength * (mark_goal[on_skin] - start[mark_index[on_skin]])
        moved = splu((system + sparse.diags(anchor)).tocsc()).solve(goal)
        skin = start[:SKIN_VERTICES] + moved
    print(f"FIT free-form: surface {np.linalg.norm(match(skin, vertex_normals(skin, triangles), 1.5)[0] - skin, axis=1)[trust > 0.5].mean():.4f} cm")
    # The parts inside the head follow the skin next to them.
    inner = np.arange(SKIN_VERTICES, len(vertices))
    distance, index = cKDTree(start[:SKIN_VERTICES]).query(start[inner], k=24)
    blend = 1.0 / np.maximum(distance, 0.05)
    blend /= blend.sum(1, keepdims=True)
    vertices[inner] = start[inner] + (moved[index] * blend[..., None]).sum(1)
    vertices[:SKIN_VERTICES] = close_lips(np.vstack([skin, vertices[SKIN_VERTICES:]]))[:SKIN_VERTICES]
    np.savez_compressed(args[3], vertices=vertices, scale=scale, rotation=rotation, translation=translation)


if __name__ == "__main__":
    main(sys.argv[1:])
