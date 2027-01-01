"""What a raised arm does to the breast. The chest muscle under it fans out from the breastbone to the upper arm, and is
drawn long and up as the arm rises. The breast rides on it and keeps its form, and the skin around it slides over the
ribs and settles where it is stretched least. Blended bones alone leave the breast where it is and pull only its edge.

The muscle ends on the arm from 5.4 cm below the top of the bone, over 8 cm (doi:10.1177/23259671221121333 and
doi:10.1055/s-0039-3401818): its middle is about 7 cm below the joint.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np
from scipy.sparse import coo_matrix, diags
from scipy.sparse.linalg import splu
from scipy.spatial.transform import Rotation

ENDS = 0.07  # metres down the arm to the middle of the muscle's end
RIDES = 0.5  # how much of the muscle's way the breast goes: a loose layer lies between them
BONE = 0.012  # metres from the body's middle to where the muscle begins
HOLD = 0.003  # how hard loose skin is held to what is under it, against how hard it holds together
FORM = 0.04  # how hard the breast keeps its form, on the same scale
LOW = 0.16  # metres below the breast's tip to where the skin of the belly stays
ROUNDS = 80
TOP, LIFT, BACK, ASIDE = 150.0, 10.0, 15.0, 7.5  # how the collarbone goes with the arm, as in `collarbones.gd`


@dataclass(frozen=True)
class Girdle:
    """The joints and shares of one side. ``side`` is 1 for left and -1 for right."""

    side: float
    collar: np.ndarray  # where the collarbone begins
    arm: np.ndarray  # where the upper arm begins
    along: np.ndarray  # the upper arm's direction at rest
    collar_share: np.ndarray  # of the skin
    arm_share: np.ndarray


def _step(low: float, high: float, x: np.ndarray) -> np.ndarray:
    t = np.clip((x - low) / (high - low), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def tip(points: np.ndarray, girdle: Girdle) -> np.ndarray:
    """The foremost point of the breast."""
    aside, down = girdle.side * points[:, 0], girdle.arm[1] - points[:, 1]
    here = (aside > 0.05) & (aside < 0.15) & (down > 0.05) & (down < 0.20) & (girdle.arm_share < 0.3)
    found = np.flatnonzero(here)
    return points[found[points[found, 2].argmax()]]


def collar_turn(turn: np.ndarray, girdle: Girdle) -> Rotation:
    """How far the collarbone goes along with an arm turned by ``turn``."""
    points = Rotation.from_rotvec(turn).apply(girdle.along)

    def high(way: np.ndarray) -> float:
        return float(np.degrees(np.arccos(np.clip(-way[1], -1.0, 1.0))))

    way = np.clip((high(points) - high(girdle.along)) / (TOP - high(girdle.along)), 0.0, 1.0)
    flat = np.hypot(points[0], points[2])
    forward = np.clip(points[2] / max(flat, 1e-3), 0.0, 1.0) * _step(0.0, 0.3, flat)
    back = BACK * way + ASIDE * (1.0 - 2.0 * forward) * np.sin(np.pi * way)
    up = Rotation.from_rotvec([0.0, 0.0, girdle.side * np.radians(LIFT * way)])
    return Rotation.from_rotvec([0.0, girdle.side * np.radians(back), 0.0]) * up


def drawn(turn: np.ndarray, girdle: Girdle, breast: np.ndarray) -> np.ndarray:
    """How far the muscle's end on the arm goes, as far as that draws it long: a slack muscle pulls nothing."""
    end = girdle.arm + ENDS * girdle.along
    moved = girdle.arm + ENDS * Rotation.from_rotvec(turn).apply(girdle.along)
    moved = collar_turn(turn, girdle).apply(moved - girdle.collar) + girdle.collar
    begins = np.array([girdle.side * BONE, breast[1], breast[2]])
    longer = np.linalg.norm((moved - begins)[:2]) - np.linalg.norm((end - begins)[:2])
    # Across the ribs only: how far back the arm goes, the ribs keep from the breast.
    return _step(0.0, 0.02, longer) * (moved - end) * [1.0, 1.0, 0.0]


def one(points: np.ndarray, breast: np.ndarray) -> np.ndarray:
    """What goes as one: the breast, but not the skin around it."""
    return 1.0 - _step(0.06, 0.11, np.linalg.norm((points - breast) * [1.0, 1.0, 0.7], axis=1))


def carried(points: np.ndarray, girdle: Girdle, breast: np.ndarray, end: np.ndarray) -> np.ndarray:
    """How much of the way of the muscle's end what lies on it goes: a part of a stretched fibre, as much of the way as
    it lies along it. The breast goes as one."""

    def along(at: np.ndarray) -> np.ndarray:
        return np.clip((girdle.side * at[..., 0] - BONE) / (girdle.side * end[0] - BONE), 0.0, 1.0)

    off = points - breast
    whole = one(points, breast)
    below = 1.0 - _step(0.06, LOW, -off[:, 1])  # the muscle ends about where the breast does
    return RIDES * (whole * along(breast) + (1.0 - whole) * along(points)) * below


def loose(points: np.ndarray, girdle: Girdle, breast: np.ndarray) -> np.ndarray:
    """Where skin slides: over the breast and up to the collarbone and the armpit. The breastbone holds it."""
    aside = girdle.side * points[:, 0]
    off = (points - breast) * [1.0, 1.0, 0.6]
    off[:, 1] *= np.where(off[:, 1] > 0.0, 0.62, 1.0)
    off[:, 1] *= np.where(off[:, 1] < 0.0, 0.15 / (LOW + 0.04), 1.0)
    off[:, 0] *= np.where(girdle.side * off[:, 0] > 0.0, 0.8, 1.0)
    out = 1.0 - _step(0.085, 0.15, np.linalg.norm(off, axis=1))
    return (
        out * _step(-0.01, 0.02, points[:, 2]) * _step(0.005, 0.035, aside) * (1.0 - _step(0.3, 0.7, girdle.arm_share))
    )


def settle(points: np.ndarray, faces: np.ndarray, held: np.ndarray, free: np.ndarray, core: np.ndarray) -> np.ndarray:
    """``held`` with the skin that is ``free`` moved until its edges are as long as they were in ``points``, as far as
    they can be. What belongs to the ``core`` keeps its form and only goes and turns as one."""
    edges = np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]])
    edges = np.unique(np.sort(edges[(free[edges] > 0.0).any(1)], axis=1), axis=0)
    length = np.linalg.norm(points[edges[:, 0]] - points[edges[:, 1]], axis=1)
    edges, length = edges[length > 1e-6], length[length > 1e-6]
    used, index = np.unique(edges, return_inverse=True)
    index, rows = index.reshape(-1, 2), np.arange(len(edges))
    across = coo_matrix(
        (np.repeat([1.0, -1.0], len(edges)), (np.tile(rows, 2), index.T.ravel())), (len(edges), len(used))
    ).tocsr()
    firm = HOLD * free[used] + 50.0 * (1.0 - free[used])
    form = FORM * core[used]
    middle = form @ points[used] / form.sum()
    solve = splu((across.T @ across + diags(firm + form)).tocsc())
    now, stay = held[used], firm[:, None] * held[used]
    for _ in range(ROUNDS):
        way = across @ now
        way *= (length / np.maximum(np.linalg.norm(way, axis=1), 1e-9))[:, None]
        there = form @ now / form.sum()
        turn, _ = Rotation.align_vectors(now - there, points[used] - middle, form)
        now = solve.solve(across.T @ way + stay + form[:, None] * (turn.apply(points[used] - middle) + there))
    out = held.copy()
    out[used] = now
    return out


def lifted(points: np.ndarray, faces: np.ndarray, posed: np.ndarray, turn: np.ndarray, girdle: Girdle) -> np.ndarray:
    """What a raised arm adds to skin ``posed`` by the arm alone."""
    breast = tip(points, girdle)
    whole = np.clip(girdle.collar_share + girdle.arm_share, 0.0, 1.0)[:, None]
    collar = collar_turn(turn, girdle)
    before = posed + whole * (collar.apply(posed - girdle.collar) + girdle.collar - posed)
    free = loose(points, girdle, breast)
    much = free * carried(points, girdle, breast, girdle.arm + ENDS * girdle.along) * (1.0 - whole[:, 0])
    way = drawn(turn, girdle, breast)
    core = free * one(points, breast)
    return settle(points, faces, before + much[:, None] * way, free, core) - before
