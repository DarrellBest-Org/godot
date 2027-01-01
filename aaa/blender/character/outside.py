"""Keeps guides out of the skin exactly, also in the folds of an ear, where the nearest points of it face every way."""

from __future__ import annotations

import copy
import json
import struct
from pathlib import Path

import numpy as np
from scipy.sparse import csr_matrix
from scipy.spatial import cKDTree

KINDS = {5123: "<u2", 5125: "<u4", 5126: "<f4"}  # of numbers in a glTF file
NEAR = 16  # triangles looked at for the nearest place on the skin
ROUNDS = 12  # out of one fold may be into the next
GENTLY = 4  # of them in which what is beside a point that is moved goes along
DEEPEST = 50.0  # how deep hair may be, in gaps to the skin, and still be looked for: none is combed through a skull
FOLLOWS = (0.6, 0.25)  # how far the points beside one that is moved go along


class Skin:
    """Triangles, wound so that (b - a) x (c - a) looks out, and which side of them a point is on."""

    def __init__(self, places: np.ndarray, triangles: np.ndarray) -> None:
        kept, self._from, back = np.unique(
            np.asarray(places, float).round(7), axis=0, return_index=True, return_inverse=True
        )  # seams of the texture are no edges
        triangles = back.reshape(-1)[np.asarray(triangles)]
        size = np.linalg.norm(self._cross(kept[triangles]), axis=1)
        self._triangles = triangles[size > 1e-12]
        edges = np.sort(np.stack([self._triangles[:, [k, (k + 1) % 3]] for k in range(3)], 1), 2).reshape(-1, 2)
        _, which = np.unique(edges @ [len(kept), 1], return_inverse=True)
        self._edges = which.reshape(-1, 3)
        self._lay(kept)

    def moved(self, places: np.ndarray) -> Skin:
        """The same skin in another pose: what hangs together stays so."""
        other = copy.copy(self)
        other._lay(np.asarray(places, float)[self._from])
        return other

    def _lay(self, kept: np.ndarray) -> None:
        triangles, which = self._triangles, self._edges
        self.corners = kept[triangles]
        cross = self._cross(self.corners)
        self._face = cross / np.maximum(np.linalg.norm(cross, axis=1, keepdims=True), 1e-20)
        # Which way is out at a corner and at an edge (Baerentzen and Aanaes 2005): right wherever the nearest place is.
        corner = np.zeros((len(triangles), 3))
        for k in range(3):
            a, b = (self.corners[:, (k + i) % 3] - self.corners[:, k] for i in (1, 2))
            long = np.maximum(np.linalg.norm(a, axis=1) * np.linalg.norm(b, axis=1), 1e-20)
            corner[:, k] = np.arccos(np.clip((a * b).sum(1) / long, -1.0, 1.0))
        rows, columns = triangles.T.ravel(), np.tile(np.arange(len(triangles)), 3)
        around = csr_matrix((corner.T.ravel(), (rows, columns)), (len(kept), len(triangles)))
        self._corner = (around @ self._face)[triangles]
        beside = csr_matrix((np.ones(which.size), (which.ravel(), np.repeat(np.arange(len(which)), 3))))
        self._edge = (beside @ self._face)[which]
        self._tree = cKDTree(self.corners.mean(1))
        self._wide = np.linalg.norm(self.corners - self.corners.mean(1)[:, None], axis=2).max()

    @staticmethod
    def _cross(corners: np.ndarray) -> np.ndarray:
        return np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])

    def above(self, points: np.ndarray, reach: float = np.inf) -> tuple[np.ndarray, np.ndarray]:
        """How far each point (n, 3) is off the skin, negative inside, and the nearest place on it. Farther off than
        ``reach`` it only says so: inf."""
        off, place = np.full(len(points), np.inf), np.array(points, float)
        if not len(points):
            return off, place
        away, near = self._tree.query(points, k=min(NEAR, len(self.corners)), distance_upper_bound=reach + self._wide)
        away, near = away.reshape(len(points), -1), near.reshape(len(points), -1)
        for some in np.array_split(np.flatnonzero(np.isfinite(away[:, 0])), len(points) // 50000 + 1):
            if not len(some):
                continue
            which = np.where(np.isfinite(away[some]), near[some], near[some, :1])
            share = _nearest(points[some, None], self.corners[which])
            spots = (share[..., None] * self.corners[which]).sum(2)
            far = np.linalg.norm(points[some, None] - spots, axis=2)
            best = far.argmin(1)
            rows = np.arange(len(some))
            share, which = share[rows, best], which[rows, best]
            out = self._face[which].copy()
            zero = share < 1e-9
            for k in range(3):
                on = zero.sum(1) == 1
                on &= zero[:, (k + 2) % 3]
                out[on] = self._edge[which[on], k]
                at = zero.sum(1) == 2
                at &= ~zero[:, k]
                out[at] = self._corner[which[at], k]
            place[some] = spots[rows, best]
            off[some] = far[rows, best] * np.where(((points[some] - place[some]) * out).sum(1) < 0.0, -1.0, 1.0)
        return off, place


LIFTS = 0.012  # metres off the skin up to which hair counts as close to it, and that its way out is free
STEP = 0.0005  # metres between the places looked at on that way
WAYS = 200  # directions tried for a point that the shortest way does not free


def of_head(path: Path) -> Skin:
    """The skin of a head that build_head.py wrote: the mesh ``Skin`` of its head.glb, in metres."""
    data = path.read_bytes()
    size = struct.unpack_from("<I", data, 12)[0]
    head, blob = json.loads(data[20 : 20 + size]), data[28 + size :]

    def values(number: int, wide: int) -> np.ndarray:
        at = head["accessors"][number]
        start = head["bufferViews"][at["bufferView"]].get("byteOffset", 0) + at.get("byteOffset", 0)
        return np.frombuffer(blob, KINDS[at["componentType"]], at["count"] * wide, start).reshape(-1, wide)

    surfaces = next(mesh for mesh in head["meshes"] if mesh["name"].startswith("Skin"))["primitives"]
    places = [values(surface["attributes"]["POSITION"], 3) for surface in surfaces]
    first = np.cumsum([0] + [len(part) for part in places[:-1]])
    corners = [values(surface["indices"], 1).reshape(-1, 3) + k for surface, k in zip(surfaces, first, strict=True)]
    return Skin(np.concatenate(places), np.concatenate(corners))


def _nearest(p: np.ndarray, corners: np.ndarray) -> np.ndarray:
    """Shares of the three corners (..., 3) in the place of each triangle that is nearest to ``p`` (Ericson 2005)."""
    a, b, c = (corners[..., k, :] for k in range(3))
    ab, ac = b - a, c - a
    d1, d2 = ((ab * (p - a)).sum(-1), (ac * (p - a)).sum(-1))
    d3, d4 = ((ab * (p - b)).sum(-1), (ac * (p - b)).sum(-1))
    d5, d6 = ((ab * (p - c)).sum(-1), (ac * (p - c)).sum(-1))
    va, vb, vc = d3 * d6 - d5 * d4, d5 * d2 - d1 * d6, d1 * d4 - d3 * d2
    whole = np.maximum(va + vb + vc, 1e-300)
    v, w = vb / whole, vc / whole

    def part(up: np.ndarray, down: np.ndarray) -> np.ndarray:
        return np.clip(up / np.where(np.abs(down) < 1e-300, 1.0, down), 0.0, 1.0)

    def put(on: np.ndarray, v_: np.ndarray | float, w_: np.ndarray | float) -> None:
        nonlocal v, w
        v, w = np.where(on, v_, v), np.where(on, w_, w)

    along = part(d1, d1 - d3)
    put((vc <= 0.0) & (d1 >= 0.0) & (d3 <= 0.0), along, 0.0)
    along = part(d2, d2 - d6)
    put((vb <= 0.0) & (d2 >= 0.0) & (d6 <= 0.0), 0.0, along)
    along = part(d4 - d3, (d4 - d3) + (d5 - d6))
    put((va <= 0.0) & (d4 >= d3) & (d5 >= d6), 1.0 - along, along)
    put((d1 <= 0.0) & (d2 <= 0.0), 0.0, 0.0)
    put((d3 >= 0.0) & (d4 <= d3), 1.0, 0.0)
    put((d6 >= 0.0) & (d5 <= d6), 0.0, 1.0)
    return np.stack([1.0 - v - w, v, w], -1)


def bring(lines: np.ndarray, skin: Skin, least: float) -> np.ndarray:
    """Hairs (n, k, 3) with every point but the root at least ``least`` outside the skin if it was in it: out by the
    shortest way, and what is beside it on the hair goes along."""
    out = np.array(lines, float)
    some = np.arange(len(out))
    for turn in range(ROUNDS):
        here = out[some]
        off, place = skin.above(here[:, 1:].reshape(-1, 3), DEEPEST * least)
        off, place = off.reshape(len(some), -1), place.reshape(len(some), -1, 3)
        inside = off < 0.0
        hit = inside.any(1)
        if not hit.any():
            break
        some, here, off, place, inside = some[hit], here[hit], off[hit], place[hit], inside[hit]
        way = place - here[:, 1:]
        way *= (1.0 + least / np.maximum(-off, 1e-9))[..., None] * inside[..., None]
        moves = way.copy()
        for beside, share in enumerate(FOLLOWS if turn < GENTLY else (), 1):
            for to, of in ((slice(beside, None), slice(None, -beside)), (slice(None, -beside), slice(beside, None))):
                more = share * way[:, of]
                more[inside[:, to]] = 0.0
                longer = np.linalg.norm(more, axis=2) > np.linalg.norm(moves[:, to], axis=2)
                moves[:, to][longer] = more[longer]
        here[:, 1:] += moves
        out[some] = here
    # Between the folds of an ear the shortest way out of one may lead into the next, and back.
    loose = out[:, 1:].reshape(-1, 3)
    stuck = np.flatnonzero(skin.above(loose, DEEPEST * least)[0] < 0.0)
    for k in stuck:
        loose[k] = _free(loose[k], skin, least)
    out[:, 1:] = loose.reshape(out[:, 1:].shape)
    return out


def open_up(points: np.ndarray, skin: Skin, least: float) -> np.ndarray:
    """Points (n, 3) close to the skin from where the way out is free, seen from the origin in the head: what
    lies under a fold of an ear goes to just outside it. Hair that lifts off goes that way first."""
    out = np.array(points, float)
    close = np.flatnonzero(np.abs(skin.above(out, 2.0 * LIFTS)[0]) < LIFTS)
    if not len(close):
        return out
    far = np.arange(0.0, 3.0 * LIFTS, STEP)
    ways = out[close] / np.maximum(np.linalg.norm(out[close], axis=1, keepdims=True), 1e-9)
    along = out[close, None] + far[None, :, None] * ways[:, None]
    shut = skin.above(along.reshape(-1, 3))[0].reshape(len(close), -1) < 0.0
    span = round(LIFTS / STEP)
    for k in np.flatnonzero(shut[:, : span + 1].any(1)):
        free = [i for i in range(len(far) - span) if not shut[k, i : i + span + 1].any()]
        if free:
            out[close[k]] += ways[k] * (far[free[0]] + least)
    return out


def _free(point: np.ndarray, skin: Skin, least: float) -> np.ndarray:
    """A place near a point that is outside the skin, the closest of those tried around it."""
    turn = np.arange(WAYS) * np.pi * (3.0 - 5.0**0.5)
    up = 1.0 - (2.0 * np.arange(WAYS) + 1.0) / WAYS
    ways = np.stack([np.sqrt(1.0 - up**2) * np.cos(turn), np.sqrt(1.0 - up**2) * np.sin(turn), up], 1)
    for far in np.arange(1, 41) * 0.0005:
        places = point + far * ways
        good = skin.above(places)[0]
        if good.max() >= least:
            return places[good.argmax()]
    return point
