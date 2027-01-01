"""Cloth: closes a garment's seams around a body and lets it hang, by small steps in time.

Position-based dynamics (Macklin et al. 2016, "XPBD", and 2019, "Small Steps in Physics Simulation"): each step moves
every point freely, then puts right what is wrong: cloth that is stretched or folded sharply, points inside the body,
layers that touch. Same input, same result to the last bit.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np
from scipy.ndimage import distance_transform_edt, map_coordinates
from scipy.spatial import cKDTree

STEP = 1.0 / 1800.0  # seconds; twice as long, and cloth this fine and stiff starts to shake
CALM = 0.08  # seconds in which cloth that has just been joined comes to rest
DRAG = 60.0  # a second: how strongly cloth is slowed down while it is sewn
CELL = 0.007  # metres between the points at which the body's distance is known


class Solid:
    """The body as a field of distances: how far each point is from the skin, negative inside."""

    def __init__(
        self,
        points: np.ndarray,
        normals: np.ndarray,
        room: float = 0.06,
        within: np.ndarray | None = None,
        cut: np.ndarray | None = None,
    ) -> None:
        """``within``: points whose surroundings it covers, if not its own. ``cut``: which points are beside the open
        end of a part of a body. What is next to those is no inside: the surface ends there."""
        whole = points if within is None else within
        self.low = whole.min(0) - room
        shape = np.ceil((whole.max(0) + room - self.low) / CELL).astype(int) + 1
        self.field = self._measure(points, normals, tuple(shape), cut)

    def _measure(
        self,
        points: np.ndarray,
        normals: np.ndarray,
        shape: tuple[int, ...],
        cut: np.ndarray | None = None,
        ends: np.ndarray | None = None,
    ) -> np.ndarray:
        axes = [self.low[i] + CELL * np.arange(shape[i]) for i in range(3)]
        grid = np.stack(np.meshgrid(*axes, indexing="ij"), -1).reshape(-1, 3)
        tree = cKDTree(points)
        # Far from the skin only its rough distance matters.
        away = tree.query(grid, distance_upper_bound=0.05)[0]
        here = np.flatnonzero(np.isfinite(away))
        away, near = tree.query(grid[here], k=4)
        # Next to the skin its distance along the normals counts, so that the points of the mesh are not felt.
        flat = ((grid[here][:, None] - points[near]) * normals[near]).sum(2).mean(1)
        side = np.where(flat < 0.0, -1.0, 1.0)
        mix = np.clip(away[:, 0] / 0.02, 0.0, 1.0)
        field = np.full(len(grid), np.nan)
        field[here] = mix * side * away[:, 0] + (1.0 - mix) * flat
        if cut is not None:
            field[here[cut[near[:, 0]]]] = 0.05
        if ends is not None:
            past = ((grid[here] - points[near[:, 0]]) * ends[near[:, 0]]).sum(1) > 0.001
            field[here[past]] = away[past, 0]
        # What is left is well outside or well inside; it has the sign of the nearest cell that is known.
        known = np.isfinite(field).reshape(shape)
        field = field.reshape(shape)
        where = distance_transform_edt(~known, return_distances=False, return_indices=True)
        return np.where(known, field, np.sign(field[tuple(where)]) * 0.05)

    def over(
        self,
        points: np.ndarray,
        normals: np.ndarray,
        cut: np.ndarray | None = None,
        ends: np.ndarray | None = None,
    ) -> Solid:
        """This and what is worn on it, as one. ``ends``: at each point of an open edge, as at the end of a sleeve, the
        way that leads on past it, and nothing at the others. Past it there is no inside, though the normals there
        would say so."""
        other = Solid.__new__(Solid)
        own = self._measure(points, normals, self.field.shape, cut, ends)
        other.low, other.field = self.low, np.minimum(self.field, own)
        return other

    def distance(self, points: np.ndarray) -> np.ndarray:
        return map_coordinates(self.field, ((points - self.low) / CELL).T, order=1, mode="nearest")

    def push(self, points: np.ndarray, gap: float) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Which points are nearer than ``gap``, by how much, and which way is out."""
        far = self.distance(points)
        close = np.flatnonzero(far < gap)
        out = np.empty((len(close), 3))
        for i in range(3):
            step = np.zeros(3)
            step[i] = 0.5 * CELL
            out[:, i] = self.distance(points[close] + step) - self.distance(points[close] - step)
        return close, gap - far[close], out / np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-9)


@dataclass
class Fabric:
    weight: float = 0.18  # kg a square metre
    stretch: float = 1.0  # how much it gives: 1 is a cotton jersey
    bend: float = 1.0  # how stiffly it folds


def groups(pairs: np.ndarray, count: int) -> list[np.ndarray]:
    """Rows of pairs in which no point comes twice, so that a row can be put right at once."""
    left, out = np.arange(len(pairs)), []
    while len(left):
        first = np.full(count, len(pairs))
        np.minimum.at(first, pairs[left].ravel(), np.repeat(left, 2))
        free = (first[pairs[left]] == left[:, None]).all(1)
        out.append(left[free])
        left = left[~free]
    return out


def across(triangles: np.ndarray) -> np.ndarray:
    """For each edge between two triangles, their two points that are not on it."""
    edges = np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]])
    third = np.concatenate([triangles[:, 2], triangles[:, 0], triangles[:, 1]])
    order = np.lexsort(np.sort(edges, 1).T)
    edges, third = np.sort(edges, 1)[order], third[order]
    same = np.flatnonzero((edges[1:] == edges[:-1]).all(1))
    return np.stack([third[same], third[same + 1]], 1)


class Springs:
    """Distances between pairs of points that a step brings back towards their length at rest."""

    def __init__(self, pairs: np.ndarray, rest: np.ndarray, give: np.ndarray, count: int) -> None:
        rows = groups(pairs, count)
        self.rows = [(pairs[row, 0], pairs[row, 1], rest[row]) for row in rows]
        self.gives = [give[row] / STEP**2 for row in rows]

    def pull(self, points: np.ndarray, light: np.ndarray) -> None:
        for (a, b, rest), give in zip(self.rows, self.gives, strict=True):
            apart = points[a] - points[b]
            long = np.sqrt((apart * apart).sum(1)) + 1e-12
            move = ((long - rest) / long / (light[a] + light[b] + give))[:, None] * apart
            points[a] -= light[a][:, None] * move
            points[b] += light[b][:, None] * move


def hang(
    flat: np.ndarray,
    triangles: np.ndarray,
    sewn: np.ndarray,
    place: np.ndarray,
    start: np.ndarray,
    solid: Solid,
    fabric: Fabric,
    *,
    closing: float = 0.8,
    resting: float = 1.6,
    gap: float = 0.004,
    stiff: np.ndarray | None = None,
    held: np.ndarray | None = None,
) -> np.ndarray:
    """``flat`` is the cloth as it was cut, ``start`` where its pieces hang at first, ``sewn`` the pairs of points that
    the seams bring together in ``closing`` seconds, ``place`` the number of the point that each is part of from then
    on. It then hangs for ``resting`` seconds. ``stiff`` says how many times as stiffly as the fabric each point folds,
    as a doubled band does; those that are ``held`` stay where they are. Returns where each point ends."""
    a, b, c = flat[triangles].transpose(1, 0, 2)
    area = 0.5 * np.abs((b - a)[:, 0] * (c - a)[:, 1] - (b - a)[:, 1] * (c - a)[:, 0])
    mass = np.bincount(triangles.ravel(), np.repeat(area / 3.0, 3), len(flat)) * fabric.weight
    edges = np.unique(np.sort(triangles[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2), 1), axis=0)
    long = np.linalg.norm(flat[edges[:, 0]] - flat[edges[:, 1]], axis=1)
    folds = across(triangles)
    wide = np.linalg.norm(flat[folds[:, 0]] - flat[folds[:, 1]], axis=1)
    size = float(np.median(long))
    points = start.copy()
    gave, loose = np.full(len(edges), 1e-2 * fabric.stretch), 6.0 / fabric.bend
    stiff = np.ones(len(flat)) if stiff is None else stiff
    if closing > 0.0:
        points = _run(
            points,
            mass,
            (edges, long, gave),
            (folds, wide, loose / stiff[folds].mean(1)),
            solid,
            gap,
            closing,
            9.81,
            size,
            sewn,
        )
    joined = np.stack([np.bincount(place, points[:, i] * mass) for i in range(3)], 1)
    mass = np.bincount(place, mass)
    joined /= mass[:, None]
    seams = across(place[triangles])
    whole = np.sort(place[edges], 1)
    whole, first = np.unique(whole, axis=0, return_index=True)
    # Over a seam the cloth has no flat length of its own: the two triangles unfolded have.
    spread = _unfolded(flat, triangles, place)
    firm = np.bincount(place, stiff) / np.bincount(place)
    springs = (whole, long[first], gave[first]), (seams, spread, loose / firm[seams].mean(1))
    still = None if held is None else np.bincount(place, held) > 0
    return _run(joined, mass, *springs, solid, gap, resting, 9.81, size, None, still)[place]


def carry(
    flat: np.ndarray, triangles: np.ndarray, piece: np.ndarray, hung: np.ndarray, finer: np.ndarray, of: np.ndarray
) -> np.ndarray:
    """Where the points of a finer cut (``finer``, of the pieces ``of``) are on a coarse one that already hangs."""
    out = np.empty((len(finer), 3))
    for number in np.unique(of):
        own = triangles[piece[triangles[:, 0]] == number]
        here = np.flatnonzero(of == number)
        near = cKDTree(flat[own].mean(1)).query(finer[here], k=min(12, len(own)))[1]
        a, b, c = flat[own[near]].transpose(2, 0, 1, 3)
        u, v, w = b - a, c - a, finer[here][:, None] - a
        area = u[..., 0] * v[..., 1] - u[..., 1] * v[..., 0]
        second = (w[..., 0] * v[..., 1] - w[..., 1] * v[..., 0]) / area
        third = (u[..., 0] * w[..., 1] - u[..., 1] * w[..., 0]) / area
        share = np.stack([1.0 - second - third, second, third], -1)
        best = share.min(2).argmax(1)  # the triangle that holds the point, or nearly
        row = np.arange(len(here))
        out[here] = (hung[own[near[row, best]]] * share[row, best][..., None]).sum(1)
    return out


def _unfolded(flat: np.ndarray, triangles: np.ndarray, place: np.ndarray) -> np.ndarray:
    """As ``across``, over the seams too: how far apart its two points are when both triangles lie flat."""
    joined = place[triangles]
    edges = np.concatenate([joined[:, [0, 1]], joined[:, [1, 2]], joined[:, [2, 0]]])
    ends = np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]])
    third = np.concatenate([triangles[:, 2], triangles[:, 0], triangles[:, 1]])
    turned = edges[:, 0] > edges[:, 1]
    edges[turned], ends[turned] = edges[turned][:, ::-1], ends[turned][:, ::-1]
    along = flat[ends[:, 1]] - flat[ends[:, 0]]
    long = np.linalg.norm(along, axis=1)
    to = flat[third] - flat[ends[:, 0]]
    x = (to * along).sum(1) / long
    y = np.abs(along[:, 0] * to[:, 1] - along[:, 1] * to[:, 0]) / long
    order = np.lexsort(edges.T)
    same = np.flatnonzero((edges[order][1:] == edges[order][:-1]).all(1))
    one, other = order[same], order[same + 1]
    return np.hypot(x[one] - x[other], y[one] + y[other])


def _run(points, mass, stretch, fold, solid, gap, seconds, gravity, size, sewn, held=None):  # type: ignore[no-untyped-def]
    count, light = len(points), 1.0 / mass
    if held is not None:
        light, kept = np.where(held, 0.0, light), points[held].copy()
    cloth = [Springs(*stretch, count), Springs(*fold, count)]
    speed, steps = np.zeros_like(points), round(seconds / STEP)
    if sewn is not None:
        apart = np.linalg.norm(points[sewn[:, 0]] - points[sewn[:, 1]], axis=1)
        seams = Springs(sewn, apart, np.zeros(len(sewn)), count)
        whole = [rest for _, _, rest in seams.rows]
    touching = np.empty((0, 2), int)
    for step in range(steps):
        # While it is sewn its weight comes on with the seams that carry it, and slowly, or pieces that are pulled
        # together fly up.
        speed[:, 1] -= gravity * STEP * (1.0 if sewn is None else ((step + 1) / steps) ** 2)
        # What was not at rest springs back at first; without a firm hand that motion ends up as creases.
        speed *= np.exp(-STEP * (DRAG if sewn is not None else 3.0 + 300.0 * np.exp(-step * STEP / CALM)))
        fast = np.linalg.norm(speed, axis=1, keepdims=True)
        speed *= np.minimum(1.0, 2.0 / np.maximum(fast, 1e-9))
        before = points.copy()
        points += speed * STEP
        if sewn is not None:
            done = min(1.0, (step + 1) / (0.85 * steps))
            seams.rows = [(a, b, rest * (1.0 - done)) for (a, b, _), rest in zip(seams.rows, whole, strict=True)]
            seams.pull(points, light)
        for springs in cloth:
            springs.pull(points, light)
        if step % 30 == 0:
            touching = cKDTree(points).query_pairs(1.2 * size, output_type="ndarray")
            # Points that a seam pulls together must not be kept apart too: hems crumple where the two fight.
            tied = stretch[0] if sewn is None else np.concatenate([stretch[0], sewn])
            near = np.sort(tied, 1) @ [count, 1]
            touching = touching[~np.isin(np.sort(touching, 1) @ [count, 1], near)]
        if len(touching):
            a, b = touching.T
            between = points[a] - points[b]
            long = np.linalg.norm(between, axis=1)
            short = np.maximum(0.5 * size - long, 0.0)[:, None] * between / np.maximum(long, 1e-9)[:, None]
            np.add.at(points, a, 0.2 * short)
            np.add.at(points, b, -0.2 * short)
        close, deep, out = solid.push(points, gap)
        points[close] += deep[:, None] * out
        # Cloth slides over the body while it is sewn and falls into place, and grips when it has.
        if sewn is None and step > 0.6 * steps:
            slid = points[close] - before[close]
            slid -= (slid * out).sum(1, keepdims=True) * out
            far = np.linalg.norm(slid, axis=1)
            points[close] -= np.minimum(1.0, 0.35 * deep / np.maximum(far, 1e-9))[:, None] * slid
        if held is not None:
            points[held] = kept
        speed = (points - before) / STEP
        speed[close] -= (speed[close] * out).sum(1, keepdims=True) * out  # the body does not throw the cloth back
    return points
