"""Wrinkles that come and go with the expression: where skin folds on a face, how the folds look, and how far each
expression pushes the skin together across them.

One map (``face_folds.png``) holds all folds fully formed. The rig carries, for every corner and expression, how much of
them shows (`gather`), measured from the expression's own movement: a raised brow squeezes the forehead from below, so
its lines appear, by themselves and only there. Centimetres, kit space.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass

import numpy as np
from scipy.spatial import cKDTree
from skin_maps import Atlas, Noise, Regions, _normals, _texel_size, polyline, smooth

REACH = 1.2  # how far around a point its strain is measured


@dataclass
class Folds:
    """One family of folds. ``away``: distance (cm) of points to the nearest line. ``where``: soft mask. ``across``:
    unit direction in which skin must be squeezed for them, and ``full``: by what share before
    they show whole (thin skin folds early). Depth in millimetres, width in centimetres."""

    away: Callable[[np.ndarray], np.ndarray]
    where: Callable[[np.ndarray], np.ndarray]
    across: Callable[[np.ndarray], np.ndarray]
    depth: float
    width: float
    full: float = 0.15


def families(regions: Regions, seed: int) -> list[Folds]:
    m = regions.marks
    noise = Noise(seed + 11)
    bridge, brow = m[27], m[[19, 24]].mean(0)

    def constant(*way: float) -> Callable[[np.ndarray], np.ndarray]:
        return lambda p: np.broadcast_to(np.array(way) / np.linalg.norm(way), p.shape)

    def wobble(p: np.ndarray, size: float) -> np.ndarray:
        return size * (noise(p, 0.55) + 0.45 * noise(p, 1.7, 5.0))

    def lines(at: np.ndarray, spacing: float) -> np.ndarray:
        return np.abs((at / spacing) % 1.0 - 0.5) * spacing

    def side(p: np.ndarray) -> np.ndarray:
        return np.abs(p[..., 0] - bridge[0])

    def forehead(p: np.ndarray) -> np.ndarray:
        up = p[..., 1] - brow[1]
        return smooth(0.9, 1.9, up) * (1.0 - smooth(4.4, 5.6, up)) * (1.0 - smooth(3.2, 5.4, side(p)))

    def frown(p: np.ndarray) -> np.ndarray:
        up = p[..., 1] - bridge[1]
        middle = brow[1] - bridge[1]
        return (
            smooth(-0.1, 0.7, up) * (1.0 - smooth(middle + 0.4, middle + 1.6, up)) * (1.0 - smooth(0.9, 1.4, side(p)))
        )

    def nose(p: np.ndarray) -> np.ndarray:
        down = bridge[1] - p[..., 1]
        return smooth(-0.1, 0.4, down) * (1.0 - smooth(1.3, 2.1, down)) * (1.0 - smooth(0.9, 1.5, side(p)))

    out = [
        Folds(
            lambda p: lines(p[..., 1] - brow[1] + 0.035 * side(p) ** 2 + wobble(p, 0.3), 0.8),
            forehead, constant(0.0, 1.0, 0.0), 0.6, 0.085,
        ),
        Folds(
            lambda p: np.abs(side(p) - 0.55 - 0.12 * (p[..., 1] - bridge[1]) + wobble(p, 0.1)),
            frown, constant(1.0, 0.0, 0.0), 1.0, 0.085,
        ),
        Folds(
            lambda p: lines(p[..., 1] + 0.45 * np.hypot(side(p), 0.35) + wobble(p, 0.08), 0.42),
            nose, constant(0.0, 1.0, 0.0), 0.45, 0.06,
        ),
    ]  # fmt: skip
    for corner, lower in ((m[36], m[[36, 41, 40, 39]]), (m[45], m[[45, 46, 47, 42]])):
        out += [_crows_feet(corner, bridge, wobble), _under_eye(lower, wobble)]
    return out


def _crows_feet(corner: np.ndarray, bridge: np.ndarray, wobble: Callable) -> Folds:
    outwards = np.sign(corner[0] - bridge[0])

    def polar(p: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """Distance out from the eye's corner around the temple, and height over it."""
        off = p - corner
        return outwards * off[..., 0] + np.maximum(-off[..., 2], 0.0) * (outwards * off[..., 0] > 0.0), off[..., 1]

    def away(p: np.ndarray) -> np.ndarray:
        out, up = polar(p)
        radius = np.hypot(out, up)
        angle = np.arctan2(up, out) + wobble(p, 0.12)
        return np.min([np.abs(radius * np.sin(angle - at)) for at in (-0.62, -0.32, -0.03, 0.27, 0.55)], axis=0)

    def where(p: np.ndarray) -> np.ndarray:
        out, up = polar(p)
        radius, angle = np.hypot(out, up), np.arctan2(up, out)
        reach = 2.4 + wobble(p, 0.6)
        mask = smooth(0.35, 0.8, radius) * (1.0 - smooth(reach - 1.0, reach, radius))
        return mask * (1.0 - smooth(0.75, 1.0, np.abs(angle + 0.08)))

    def across(p: np.ndarray) -> np.ndarray:
        return np.broadcast_to(np.array([0.0, 1.0, 0.0]), p.shape)

    return Folds(away, where, across, 0.85, 0.065, full=0.06)


def _under_eye(lower: np.ndarray, wobble: Callable) -> Folds:
    line = polyline(lower, 50)

    def below(p: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        shape = p.shape[:-1]
        distance, nearest = cKDTree(line).query(p.reshape(-1, 3), workers=-1)
        return distance.reshape(shape), line[nearest, 1].reshape(shape) - p[..., 1]

    def away(p: np.ndarray) -> np.ndarray:
        distance = below(p)[0] + wobble(p, 0.07)
        return np.minimum(np.abs(distance - 0.42), np.abs(distance - 0.8))

    def where(p: np.ndarray) -> np.ndarray:
        distance, down = below(p)
        across = np.abs(p[..., 0] - line[:, 0].mean()) / np.ptp(line[:, 0])
        return smooth(0.1, 0.3, down) * (1.0 - smooth(0.9, 1.2, distance)) * (1.0 - smooth(0.35, 0.6, across))

    return Folds(away, where, lambda p: np.broadcast_to(np.array([0.0, 1.0, 0.0]), p.shape), 0.5, 0.06, full=0.09)


def paint(atlas: Atlas, regions: Regions, seed: int) -> np.ndarray:
    """All folds fully formed: tangent normal in red and green, light left in the valleys in blue (uint8)."""
    p = atlas.position
    noise = Noise(seed + 12)
    height, open_ = np.zeros(p.shape[:2], np.float32), np.ones(p.shape[:2], np.float32)
    uneven = np.clip(0.7 + 0.8 * noise(p, 0.7), 0.15, 1.2)  # no fold is as deep all along
    for fold in families(regions, seed):
        mask = fold.where(p) * uneven
        away = fold.away(p) / fold.width
        valley = np.exp(-(np.abs(away) ** 1.5))
        # Skin pushed out of the valley stands up beside it.
        height += fold.depth * mask * (0.45 * np.exp(-((away / 3.0) ** 2)) - valley)
        open_ -= 0.45 * mask * valley
    normal = _normals(height * 0.1, _texel_size(p), atlas)
    normal[..., 2] = (np.clip(open_, 0.0, 1.0) * 255 + 0.5).astype(np.uint8)
    return normal


def gather(points: np.ndarray, moves: np.ndarray, regions: Regions, seed: int) -> np.ndarray:
    """How much of its folds each point shows under each movement: (expressions, points), 1 whole, below 0 where the
    skin is pulled smooth. ``moves`` is (expressions, points, 3)."""
    out = np.zeros(moves.shape[:2])
    kinds = families(regions, seed)
    weights = np.stack([fold.where(points) for fold in kinds])
    tree = cKDTree(points)
    for i in np.flatnonzero(weights.max(0) > 0.0):
        around = np.array(tree.query_ball_point(points[i], REACH))
        near = np.exp(-(((points[around] - points[i]) ** 2).sum(1)) / (0.5 * REACH) ** 2)[:, None]
        flat = points[around] - (near * points[around]).sum(0) / near.sum()
        solve = np.linalg.pinv(flat * near, rcond=0.05)
        bend = np.einsum("an,enx->eax", solve, (moves[:, around] - moves[:, around].mean(1, keepdims=True)) * near)
        fold = kinds[int(weights[:, i].argmax())]
        way = fold.across(points[i][None])[0]
        out[:, i] = -np.einsum("a,eax,x->e", way, bend, way) / fold.full
    out[np.abs(out) < 0.03] = 0.0
    return np.clip(out, -1.5, 1.5)
