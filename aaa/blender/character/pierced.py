"""Whether one mesh goes through another, measured apart from the code that fits clothes.

`sew.py` moves cloth by the normals of the nearest triangles. That is quick and good to push with, but it says nothing
of points far inside or beside a sharp fold, so it cannot vouch for itself. Here nothing is assumed: what is inside is
told by the winding number of the whole surface (Jacobson et al. 2013, which also holds for one with holes), how deep
by the exact distance to its triangles, and a crossing is an edge of one that passes a triangle of the other.

    godot --headless --path <project> --script res://addons/aaa_character/through_check.gd -- <body> <worn> <dir>
    python pierced.py <dir>

writes for every pose of that check how much of what is worn is in the skin, and ``seen_skin`` and ``seen_suit``: its
crossings with what is still drawn of the skin and the undershirt. What a shirt covers is not drawn, and it may be
pressed into that, as in an armpit."""

from __future__ import annotations

import argparse
import json
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from functools import partial
from pathlib import Path

import numpy as np
from scipy.spatial import cKDTree

CELL = 0.03  # metres: triangles this close together count as one for what is far from them
FAR = 4.0  # times the size of such a group


def winding(points: np.ndarray, places: np.ndarray, faces: np.ndarray) -> np.ndarray:
    """How often the surface goes around each point: about 1 inside, 0 outside, in between near the edge of a hole.
    Groups of triangles far away count as one little plate (Barill et al. 2018), which is right to a hundredth."""
    if not len(points):
        return np.empty(0)
    corners = places[faces]
    plates, middles = 0.5 * np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]), corners.mean(1)
    _, group = np.unique(np.floor(middles / CELL).astype(int), axis=0, return_inverse=True)
    group = group.reshape(-1)
    count = np.bincount(group)
    centre = np.stack([np.bincount(group, middles[:, k]) / count for k in range(3)], 1)
    plate = np.stack([np.bincount(group, plates[:, k]) for k in range(3)], 1)
    size = np.zeros(len(count))
    np.maximum.at(size, group, np.linalg.norm(corners - centre[group][:, None], axis=2).max(1))
    _, chunk = np.unique(np.floor(points / CELL).astype(int), axis=0, return_inverse=True)
    out = np.empty(len(points))
    order = np.argsort(chunk.reshape(-1), kind="stable")
    for some in np.split(order, np.flatnonzero(np.diff(chunk.reshape(-1)[order])) + 1):
        here = points[some]
        middle = here.mean(0)
        room = np.linalg.norm(here - middle, axis=1).max()
        near = np.linalg.norm(centre - middle, axis=1) < FAR * size + room
        way = centre[~near] - here[:, None]
        far = (way * plate[~near]).sum(2) / np.maximum(np.linalg.norm(way, axis=2) ** 3, 1e-18)
        out[some] = far.sum(1) / (4.0 * np.pi) + _angles(here, corners[near[group]]).sum(1)
    return out


def _angles(points: np.ndarray, corners: np.ndarray) -> np.ndarray:
    """How much of all around each point each triangle takes up, as a share, negative from behind."""
    a, b, c = (corners[None, :, k] - points[:, None] for k in range(3))
    la, lb, lc = (np.sqrt((v * v).sum(2)) for v in (a, b, c))
    top = (a * np.cross(b, c)).sum(2)
    under = la * lb * lc + (a * b).sum(2) * lc + (b * c).sum(2) * la + (c * a).sum(2) * lb
    return np.arctan2(top, under) / (2.0 * np.pi)


def distance(points: np.ndarray, places: np.ndarray, faces: np.ndarray) -> np.ndarray:
    """How far (m) each point is from the surface: from its closest triangle, not from the closest middle of one."""
    corners = places[faces]
    middle = corners.mean(1)
    size = np.linalg.norm(corners - middle[:, None], axis=2).max(1)
    tree, out = cKDTree(middle), np.empty(len(points))
    near = tree.query(points)
    least = _to_triangles(points, corners[near[1]])
    # Nothing closer than `least` has its middle farther away than that and the size of the largest triangle.
    for i, close in enumerate(tree.query_ball_point(points, least + size.max())):
        here = np.asarray(close)
        out[i] = min(least[i], _to_triangles(np.broadcast_to(points[i], (len(here), 3)), corners[here]).min())
    return out


def _to_triangles(points: np.ndarray, corners: np.ndarray) -> np.ndarray:
    """From each point to its own triangle."""
    best = np.full(len(points), np.inf)
    for k in range(3):
        a, b = corners[:, k], corners[:, (k + 1) % 3]
        along = b - a
        at = np.clip(((points - a) * along).sum(1) / np.maximum((along**2).sum(1), 1e-18), 0.0, 1.0)
        best = np.minimum(best, np.linalg.norm(points - a - at[:, None] * along, axis=1))
    a, u, v = corners[:, 0], corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]
    normal = np.cross(u, v)
    square = np.maximum((normal**2).sum(1), 1e-24)
    off = points - a
    s, t = (np.cross(off, v) * normal).sum(1) / square, (np.cross(u, off) * normal).sum(1) / square
    over = (s >= 0.0) & (t >= 0.0) & (s + t <= 1.0)
    return np.where(over, np.minimum(best, np.abs((off * normal).sum(1)) / np.sqrt(square)), best)


def crossings(
    places: np.ndarray, faces: np.ndarray, others: np.ndarray, across: np.ndarray, apart: bool = True
) -> np.ndarray:
    """Where edges of the first mesh pass triangles of the second. With ``apart`` off both are the same mesh, and what
    shares a corner is left out."""
    corners = others[across]
    size = np.linalg.norm(corners - corners.mean(1)[:, None], axis=2).max(1)
    long = np.linalg.norm(places[faces] - np.roll(places[faces], 1, axis=1), axis=2).max()
    across = across[cKDTree(places).query(corners.mean(1))[0] < size + long]  # the others are too far from any edge
    if not len(across):
        return np.empty((0, 3))
    edges = np.unique(np.sort(np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]]), axis=1), axis=0)
    corners = others[across]
    middle, half = corners.mean(1), places[edges].mean(1)
    size = np.linalg.norm(corners - middle[:, None], axis=2).max(1)
    long = 0.5 * np.linalg.norm(places[edges[:, 0]] - places[edges[:, 1]], axis=1)
    found = cKDTree(middle).query_ball_point(half, long + size.max())
    one = np.repeat(np.arange(len(edges)), [len(x) for x in found])
    two = np.concatenate([np.asarray(x, int) for x in found]) if len(one) else np.empty(0, int)
    if not apart:
        other = (across[two][:, :, None] != edges[one][:, None, :]).all((1, 2))
        one, two = one[other], two[other]
    start, way = places[edges[one, 0]], places[edges[one, 1]] - places[edges[one, 0]]
    a, u, v = corners[two, 0], corners[two, 1] - corners[two, 0], corners[two, 2] - corners[two, 0]
    p = np.cross(way, v)
    flat = (u * p).sum(1)
    good = np.abs(flat) > 1e-16
    flat = np.where(good, flat, 1.0)
    off = start - a
    s = (off * p).sum(1) / flat
    q = np.cross(off, u)
    t, at = (way * q).sum(1) / flat, (v * q).sum(1) / flat
    hit = good & (s >= 0.0) & (t >= 0.0) & (s + t <= 1.0) & (at > 0.0) & (at < 1.0)
    return (start + at[:, None] * way)[hit]


def welded(places: np.ndarray, faces: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Without the doubled points along seams of the texture, and without triangles that are then nothing."""
    _, first, same = np.unique(places.round(6), axis=0, return_index=True, return_inverse=True)
    faces = same.reshape(-1)[faces]
    real = (faces[:, 0] != faces[:, 1]) & (faces[:, 1] != faces[:, 2]) & (faces[:, 2] != faces[:, 0])
    return places[first], faces[real]


def pierced(cloth: np.ndarray, threads: np.ndarray, skin: np.ndarray, faces: np.ndarray) -> dict[str, float]:
    """How much of a cloth is inside a body, and how deep (mm). Near the edge of a hole in the body, or of a sheet that
    encloses nothing, inside means nothing: those points are counted as `unsure`, with how far they are from it, and
    never taken for outside."""
    (cloth, threads), (skin, faces) = welded(cloth, threads), welded(skin, faces)
    around = winding(cloth, skin, faces)
    # A file may have its triangles the other way around: what it encloses is then less than nothing.
    volume = np.einsum("ij,ij->i", skin[faces[:, 0]], np.cross(skin[faces[:, 1]], skin[faces[:, 2]])).sum()
    around = around if volume >= 0.0 else -around
    within, unsure = around > 0.5, (around > 0.25) & (around <= 0.5)

    def deepest(some: np.ndarray) -> float:
        return 1000.0 * float(distance(cloth[some], skin, faces).max()) if some.any() else 0.0

    return {
        "points": len(cloth),
        "inside": int(within.sum()),
        "deep": deepest(within),
        "unsure": int(unsure.sum()),
        "unsure_deep": deepest(unsure),
        "crossings": len(crossings(cloth, threads, skin, faces)) + len(crossings(skin, faces, cloth, threads)),
        "itself": len(crossings(cloth, threads, cloth, threads, apart=False)),
    }


@dataclass
class Dumped:
    """A mesh that ``through_check.gd`` wrote."""

    points: np.ndarray
    faces: np.ndarray
    bones: np.ndarray
    weights: np.ndarray
    moves: np.ndarray
    normalized: bool  # blend shapes are mixed with the mesh, not added to it

    @classmethod
    def read(cls, folder: Path, name: str) -> Dumped:
        def values(kind: str, of: str) -> np.ndarray:
            return np.fromfile(folder / f"{name}.{kind}", of)

        points = values("points", "<f4").reshape(-1, 3).astype(float)
        count = len(points)
        bones, weights = values("bones", "<i4").reshape(count, -1), values("weights", "<f4").reshape(count, -1)
        moves = values("moves", "<f4").reshape(-1, count, 3).astype(float)
        mode = int((folder / f"{name}.mode").read_text())
        return cls(points, values("faces", "<i4").reshape(-1, 3), bones, weights, moves, mode == 0)

    def posed(self, pose: dict[str, list[float]]) -> np.ndarray:
        """Where the engine draws it."""
        shown, points = np.array(pose["shapes"], float), self.points
        if len(shown):
            points = points * (1.0 - shown.sum() if self.normalized else 1.0) + np.tensordot(shown, self.moves, 1)
        mixed = np.einsum("nk,nkij->nij", self.weights, np.array(pose["bones"]).reshape(-1, 3, 4)[self.bones])
        out: np.ndarray = np.einsum("nij,nj->ni", mixed[:, :, :3], points) + mixed[:, :, 3]
        return out


def checked(folder: Path, pose: str) -> dict[str, float]:
    """One pose of ``through_check.gd``."""
    now = json.loads((folder / "poses.json").read_text())[pose]
    worn = Dumped.read(folder, "worn")
    cloth, under = worn.posed(now["worn"]), {}
    for name in ("skin", "suit"):
        one = Dumped.read(folder, name)
        under[name] = one.posed(now[name]), one.faces
    out = pierced(cloth, worn.faces, *under["skin"])
    for name, (points, _) in under.items():
        drawn = np.fromfile(folder / f"{name}.drawn", "<i4").reshape(-1, 3)
        both = crossings(cloth, worn.faces, points, drawn), crossings(points, drawn, cloth, worn.faces)
        out[f"seen_{name}"] = sum(map(len, both))
    return out


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folder", type=Path, help="what through_check.gd wrote")
    folder = parser.parse_args().folder
    poses = list(json.loads((folder / "poses.json").read_text()))
    with ProcessPoolExecutor(4) as pool:
        print(json.dumps(dict(zip(poses, pool.map(partial(checked, folder), poses), strict=True))))
