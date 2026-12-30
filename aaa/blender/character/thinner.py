"""Lighter versions of a finished mesh, for people who are farther away.

Points are only taken out, the ones that are missed least first, and none is moved. So all that a point has stays
true: its place on the maps, the bones it follows and how each shape moves it. Which are missed least is judged by the
planes of the triangles around them (Garland and Heckbert 1997, "Surface Simplification Using Quadric Error Metrics"),
in several poses at once: what is flat in a straight knee is not in a bent one. Same input, same result.
"""

from __future__ import annotations

from collections.abc import Sequence

import numpy as np
from scipy.sparse import coo_matrix
from scipy.spatial import cKDTree

TURN = 0.004  # metres that a normal turned by one radian counts as much as
EDGE = 10.0  # how much more an open edge or a seam of the maps counts than a plane
SHARE = 0.5  # of the points that could go, those tried in one round: the cheapest
FLAT = 0.2  # least cosine between a triangle before and after
THIN = 0.03  # least roundness of a triangle (1 has equal sides), unless it was thinner before


def _planes(points: np.ndarray, faces: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """(poses, faces, 3) normals, as long as twice the area."""
    a, b, c = (points[:, faces[:, i]] for i in range(3))
    across = np.cross(b - a, c - a)
    return across, a


def _quadric(normal: np.ndarray, at: np.ndarray, weight: np.ndarray) -> np.ndarray:
    """The ten numbers that give the squared distance to a plane, times ``weight``."""
    x, y, z = np.moveaxis(normal, -1, 0)
    d = -(normal * at).sum(-1)
    parts = (x * x, x * y, x * z, x * d, y * y, y * z, y * d, z * z, z * d, d * d)
    return np.stack(parts, -1) * weight[..., None]


def _far(quadric: np.ndarray, at: np.ndarray) -> np.ndarray:
    x, y, z = np.moveaxis(at, -1, 0)
    q = np.moveaxis(quadric, -1, 0)
    return np.asarray(
        q[0] * x * x + q[4] * y * y + q[7] * z * z + q[9]
        + 2.0 * (q[1] * x * y + q[2] * x * z + q[3] * x + q[5] * y * z + q[6] * y + q[8] * z)
    )  # fmt: skip


def _round(across: np.ndarray, a: np.ndarray, b: np.ndarray, c: np.ndarray) -> np.ndarray:
    sides = sum(((p - q) ** 2).sum(-1) for p, q in ((a, b), (b, c), (c, a)))
    return np.asarray(2.0 * np.sqrt(3.0) * np.linalg.norm(across, axis=-1) / np.maximum(sides, 1e-18))


class Thinner:
    """``place`` is the number of each vertex's point: the seams of the maps have several vertices in one. ``points``
    are those of the points in each pose, the first at rest, ``normals`` at rest. ``part`` numbers the parts that the
    triangles belong to: no point goes that two of them share."""

    def __init__(
        self,
        triangles: np.ndarray,
        place: np.ndarray,
        points: np.ndarray,
        normals: np.ndarray,
        part: np.ndarray,
        bent: float = 0.25,
    ) -> None:
        self.triangles, self.place, self.points, self.normals = triangles.copy(), place, points, normals
        self.part = part.copy()
        self.count = points.shape[1]
        self.weigh = np.array([1.0] + [bent] * (len(points) - 1))
        faces = place[triangles]
        across, at = _planes(points, faces)
        area = np.linalg.norm(across, axis=-1)
        normal = across / np.maximum(area, 1e-18)[..., None]
        each = _quadric(normal, at, area / 6.0 * self.weigh[:, None])
        self.quadric = np.zeros((len(points), self.count, 10))
        for i in range(3):
            for pose in range(len(points)):
                np.add.at(self.quadric[pose], faces[:, i], each[pose])
        self.area = np.zeros(self.count)
        np.add.at(self.area, faces.ravel(), np.repeat(area[0] / 6.0, 3))
        self._hold_edges(normal[0])
        first, last = np.full(self.count, part.max() + 1), np.full(self.count, -1)
        np.minimum.at(first, faces.ravel(), np.repeat(part, 3))
        np.maximum.at(last, faces.ravel(), np.repeat(part, 3))
        self.fixed = first != last
        self.of = first
        self.barred = np.zeros(0, int)

    def _hold_edges(self, normal: np.ndarray) -> None:
        """Planes that stand on open edges and seams, so that these stay where they are."""
        corners, faces = self.triangles, self.place[self.triangles]
        ends = np.concatenate([corners[:, [0, 1]], corners[:, [1, 2]], corners[:, [2, 0]]])
        welded = np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]])
        facing = np.tile(normal, (3, 1))
        _, number, count = np.unique(np.sort(ends, 1), axis=0, return_inverse=True, return_counts=True)
        alone = count[number.reshape(-1)] == 1
        for pose in range(len(self.points)):
            a, b = (self.points[pose][welded[alone, i]] for i in range(2))
            if pose:
                across, _ = _planes(self.points[pose : pose + 1], faces)
                facing = np.tile(across[0] / np.maximum(np.linalg.norm(across[0], axis=1), 1e-18)[:, None], (3, 1))
            up = np.cross(b - a, facing[alone])
            long = np.linalg.norm(b - a, axis=1)
            up /= np.maximum(np.linalg.norm(up, axis=1), 1e-18)[:, None]
            held = _quadric(up, a, EDGE * long**2 / 6.0 * self.weigh[pose])
            for i in range(2):
                np.add.at(self.quadric[pose], welded[alone, i], held)

    def _moves(self) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Pairs of points of which the first can go onto the second, and for each vertex of the first the one that
        takes its place: rows of (pair, vertex, vertex)."""
        corners = self.triangles
        rows = np.concatenate([corners[:, [i, j]] for i in range(3) for j in range(3) if i != j])
        pairs = self.place[rows]
        key = pairs[:, 0] * self.count + pairs[:, 1]
        keys, which = np.unique(key, return_inverse=True)
        wide = len(self.place)
        turns = np.unique((which.reshape(-1) * wide + rows[:, 0]) * wide + rows[:, 1])
        turns = np.column_stack([turns // wide // wide, turns // wide % wide, turns % wide])
        # Each vertex of the point needs one, and only one, to turn into.
        twice = (turns[1:, 0] == turns[:-1, 0]) & (turns[1:, 1] == turns[:-1, 1])
        good = np.ones(len(keys), bool)
        good[turns[1:][twice, 0]] = False
        vertices = np.bincount(self.place[np.unique(corners)], minlength=self.count)
        a, b = np.divmod(keys, self.count)
        good &= np.bincount(turns[:, 0], minlength=len(keys)) == vertices[a]
        # The two share as many neighbours as triangles, or the surface would fold onto itself.
        links = coo_matrix((np.ones(len(a), np.int32), (a, b)), [self.count] * 2).tocsr()
        shared = np.asarray((links @ links)[a, b]).ravel()
        beside = np.bincount(which.reshape(-1), minlength=len(keys))
        good &= shared == beside
        open_ = np.zeros(self.count, bool)
        open_[a[beside == 1]] = True
        good &= ~(open_[a] & (beside == 2)) & ~self.fixed[a]
        good &= ~np.isin(keys, self.barred)
        return keys, good, turns

    def to(self, wanted: Sequence[int]) -> np.ndarray:
        """Goes on until each part has no more than its number of triangles. Returns the triangles."""
        wanted = np.array(wanted)
        while True:
            left = np.bincount(self.part, minlength=len(wanted)) - wanted
            if (left <= 0).all():
                return self.triangles
            keys, good, turns = self._moves()
            a, b = np.divmod(keys, self.count)
            good &= left[np.minimum(self.of[a], len(wanted) - 1)] > 0
            some = np.flatnonzero(good)
            if not len(some):
                return self.triangles
            cost = np.zeros(len(some))
            for quadric, points in zip(self.quadric, self.points, strict=True):
                cost += np.maximum(_far(quadric[a[some]] + quadric[b[some]], points[b[some]]), 0.0)
            off = ((self.normals[a[some]] - self.normals[b[some]]) ** 2).sum(1)
            cost += TURN**2 * off * self.area[a[some]]
            order = np.lexsort((keys[some], cost))
            some = some[order]
            some = some[np.sort(np.unique(a[some], return_index=True)[1])]  # the best for each point
            some = some[: max(1, int(SHARE * len(some)))]
            some = self._apart(some, a, b)
            some = self._sound(some, a, b, keys)
            for part, more in enumerate(left):  # the last round stops at the number
                own = np.flatnonzero(self.of[a[some]] == part)
                some = np.delete(some, own[max(0, -(-more // 2)) :])
            if len(some):
                self._join(some, a, b, turns)

    def _apart(self, some: np.ndarray, a: np.ndarray, b: np.ndarray) -> np.ndarray:
        """Of the pairs, cheapest first, those whose surroundings do not touch."""
        rank = np.full(self.count, len(some))
        rank[a[some]] = np.arange(len(some))
        faces = self.place[self.triangles]
        for _ in range(2):  # two rings meet if their middles are two steps apart
            near = rank.copy()
            np.minimum.at(near, faces.ravel(), np.repeat(rank[faces].min(1), 3))
            rank = near
        return some[rank[a[some]] == np.arange(len(some))]

    def _sound(self, some: np.ndarray, a: np.ndarray, b: np.ndarray, keys: np.ndarray) -> np.ndarray:
        """Those that turn no triangle over in any pose and leave none like a needle."""
        faces = self.place[self.triangles]
        to = np.full(self.count, -1)
        to[a[some]] = b[some]
        which = np.full(self.count, -1)
        which[a[some]] = np.arange(len(some))
        moved = which[faces].max(1)
        here = np.flatnonzero(moved >= 0)
        before = faces[here]
        after = np.where(to[before] >= 0, to[before], before)
        stay = (after[:, 0] != after[:, 1]) & (after[:, 1] != after[:, 2]) & (after[:, 2] != after[:, 0])
        before, after, moved = before[stay], after[stay], moved[here[stay]]
        old, _ = _planes(self.points, before)
        new, _ = _planes(self.points, after)
        size = np.linalg.norm(old, axis=-1) * np.linalg.norm(new, axis=-1)
        over = ((old * new).sum(-1) < FLAT * size).any(0)
        was = _round(old[0], *(self.points[0][before[:, i]] for i in range(3)))
        now = _round(new[0], *(self.points[0][after[:, i]] for i in range(3)))
        over |= now < np.minimum(THIN, was)
        bad = np.zeros(len(some), bool)
        bad[moved[over]] = True
        self.barred = np.concatenate([self.barred, keys[some[bad]]])
        return some[~bad]

    def _join(self, some: np.ndarray, a: np.ndarray, b: np.ndarray, turns: np.ndarray) -> None:
        turn = np.arange(len(self.place))
        rows = turns[np.isin(turns[:, 0], some)]
        turn[rows[:, 1]] = rows[:, 2]
        self.triangles = turn[self.triangles]
        faces = self.place[self.triangles]
        kept = (faces[:, 0] != faces[:, 1]) & (faces[:, 1] != faces[:, 2]) & (faces[:, 2] != faces[:, 0])
        self.triangles, self.part = self.triangles[kept], self.part[kept]
        self.quadric[:, b[some]] += self.quadric[:, a[some]]
        self.area[b[some]] += self.area[a[some]]
        # Around what has changed, what could not go before may go now.
        near = np.zeros(self.count, bool)
        near[b[some]] = True
        ring = self.place[self.triangles]
        near[ring[near[ring].any(1)]] = True
        self.barred = self.barred[~near[self.barred // self.count]]


def off(points: np.ndarray, faces: np.ndarray, spots: np.ndarray, fine: int = 6) -> np.ndarray:
    """How far each of ``points`` is from the surface of the triangles ``faces`` between ``spots``."""
    a, b, c = spots[faces].transpose(1, 0, 2)
    i, j = np.meshgrid(np.arange(fine + 1), np.arange(fine + 1))
    inside = (i + j) <= fine
    u, v = i[inside] / fine, j[inside] / fine
    dense = a[:, None] + u[None, :, None] * (b - a)[:, None] + v[None, :, None] * (c - a)[:, None]
    near = cKDTree(dense.reshape(-1, 3)).query(points, k=6)[1] // len(u)
    best = np.full(len(points), np.inf)
    for k in range(near.shape[1]):
        best = np.minimum(best, _to_triangle(points, a[near[:, k]], b[near[:, k]], c[near[:, k]]))
    return best


def _to_triangle(p: np.ndarray, a: np.ndarray, b: np.ndarray, c: np.ndarray) -> np.ndarray:
    def to_line(q: np.ndarray, r: np.ndarray) -> np.ndarray:
        along = r - q
        t = np.clip(((p - q) * along).sum(1) / np.maximum((along**2).sum(1), 1e-18), 0.0, 1.0)
        return np.asarray(np.linalg.norm(p - q - t[:, None] * along, axis=1))

    normal = np.cross(b - a, c - a)
    normal /= np.maximum(np.linalg.norm(normal, axis=1), 1e-18)[:, None]
    over = np.ones(len(p), bool)
    for q, r in ((a, b), (b, c), (c, a)):
        over &= (np.cross(r - q, p - q) * normal).sum(1) >= 0.0
    edge = np.minimum(np.minimum(to_line(a, b), to_line(b, c)), to_line(c, a))
    return np.where(over, np.abs(((p - a) * normal).sum(1)), edge)
