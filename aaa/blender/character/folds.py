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
from person import Person
from scipy.spatial import cKDTree
from skin_maps import Atlas, Noise, QuickNoise, Regions, _normals, _texel_size, polyline, smooth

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


def constant(*way: float) -> Callable[[np.ndarray], np.ndarray]:
    return lambda p: np.broadcast_to(np.array(way) / np.linalg.norm(way), p.shape)


def families(regions: Regions, seed: int) -> list[Folds]:
    m = regions.marks
    noise = Noise(seed + 11)
    bridge, brow = m[27], m[[19, 24]].mean(0)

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


def share_at_rest(who: Person) -> float:
    """How much of its folds a face keeps without any expression. Dark skin wrinkles some years later."""
    return float(
        np.interp(who.age - 7.0 * who.melanin, (20, 30, 40, 50, 60, 70, 85), (0, 0.05, 0.15, 0.27, 0.4, 0.54, 0.7))
    )


def rest(atlas: Atlas, regions: Regions, who: Person) -> tuple[np.ndarray, np.ndarray]:
    """The folds years have left in the resting face: relief in millimetres and how deep in a valley each spot is (0 to
    1)."""
    p = atlas.position
    share = share_at_rest(who)
    height, valleys = np.zeros(p.shape[:2], np.float32), np.zeros(p.shape[:2], np.float32)
    if share <= 0.0:
        return height, valleys
    noise = QuickNoise(who.seed + 13)
    rng = np.random.default_rng(who.seed + 13)
    # Old lines are broken: long gaps along them, and no two alike.
    broken = smooth(-0.45, 0.35, noise(p * [0.45, 1.3, 0.45], 1.0) + 0.5 * noise(p, 2.1, 7.0))
    forehead, frown, _, *eyes = families(regions, who.seed)  # only a scowl folds the nose
    *sagging, neck = _sagging(regions, who.seed)
    worn = [(fold, broken) for fold in (forehead, frown, *eyes, neck)]
    worn += [(fold, 0.55 + 0.45 * broken) for fold in sagging]
    for fold, whole in worn:
        mask = fold.where(p) * whole * share * rng.uniform(0.75, 1.25)
        here = mask > 0.0
        mask, away = mask[here], fold.away(p[here]) / fold.width
        valley = np.exp(-(np.abs(away) ** 1.4))
        height[here] += fold.depth * mask * (0.5 * np.exp(-((away / 3.2) ** 2)) - valley)
        valleys[here] = np.maximum(valleys[here], np.clip(mask * valley, 0.0, 1.0))
    return height, valleys


def smile_lines(marks: np.ndarray) -> list[np.ndarray]:
    """Where the cheek folds over the upper lip, from beside each nostril to beside the corner of the mouth."""
    off = np.array([[0.45, 0.35, -0.3], [1.05, -0.5, -0.5], [1.25, -0.1, -0.5], [0.95, 0.1, -0.35], [0.85, -0.6, -0.4]])
    return [
        polyline(np.stack([wing, wing, 0.5 * (wing + corner), corner, corner]) + off * [side, 1.0, 1.0], 60)
        for side, wing, corner in ((-1.0, marks[31], marks[48]), (1.0, marks[35], marks[54]))
    ]


def _sagging(regions: Regions, seed: int) -> list[Folds]:
    """Folds only years make: from the nose to the mouth, from the mouth to the jaw, and rings around the neck."""
    m = regions.marks
    noise = QuickNoise(seed + 14)
    chin = m[8]
    still = constant(0.0, 1.0, 0.0)

    def along(line: np.ndarray, fade: float, depth: float, width: float) -> Folds:
        # Seen from the front: the line need not lie on the skin.
        tree, middle = cKDTree(line[:, :2]), line.mean(0)
        reach = np.linalg.norm(line[0] - line[-1]) / 2.0

        def away(p: np.ndarray) -> np.ndarray:
            return tree.query(p.reshape(-1, p.shape[-1])[:, :2], workers=-1)[0].reshape(p.shape[:-1]) + 0.05 * noise(
                p, 1.3
            )

        def where(p: np.ndarray) -> np.ndarray:
            ends = 1.0 - smooth(reach - fade, reach + 0.1, np.linalg.norm((p - middle)[..., :2], axis=-1))
            return ends * smooth(-3.0, -2.0, p[..., 2] - middle[2])

        return Folds(away, where, still, depth, width)

    out = []
    for smile, corner, jaw in zip(smile_lines(m), m[[48, 54]], m[[6, 10]], strict=True):
        side = np.sign(corner[0] - chin[0])
        out.append(along(smile, 1.2, 2.4, 0.19))
        down = np.stack([corner, 0.65 * corner + 0.35 * jaw]) + np.array([side * 0.15, -0.2, 0.0])
        out.append(along(polyline(down, 30), 0.8, 1.3, 0.13))

    def ring(p: np.ndarray) -> np.ndarray:
        height = p[..., 1] - chin[1] + 0.03 * (p[..., 0] - chin[0]) ** 2 + 0.35 * noise(p, 0.4)
        return np.min([np.abs(height - at) for at in (-3.3, -4.9)], axis=0)

    def neck(p: np.ndarray) -> np.ndarray:
        low = p[..., 1] - chin[1]
        return smooth(-7.0, -5.8, low) * (1.0 - smooth(-3.2, -2.4, low)) * smooth(-9.0, -5.0, p[..., 2] - chin[2])

    out.append(Folds(ring, neck, still, 0.7, 0.16))
    return out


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


def spare_temples(gathers: np.ndarray, names: list[str], points: np.ndarray, regions: Regions, seed: int) -> None:
    """Raising the brows pulls the skin beside the eyes smooth. The kit's shapes squeeze a small patch there instead,
    which drew two crow's feet out of nowhere."""
    feet = np.max([kind.where(points) for kind in (families(regions, seed)[i] for i in (3, 5))], axis=0) > 0.0
    for i, name in enumerate(names):
        if name.startswith(("browInnerUp", "browOuterUp")):
            gathers[i, feet] = np.minimum(gathers[i, feet], 0.0)
