"""Combs strands: where hair ends on a head, and how a haircut lies on it.

A few thousand guide hairs are walked over the head one step at a time, following the way the hair is combed, held off
the skin by the hair under them and pulled down by their weight. Every strand is then a mix of the guides around it,
drawn together into locks, curled and cut. Kit space, centimetres.
"""

from __future__ import annotations

import zlib
from collections.abc import Callable
from dataclasses import dataclass
from itertools import pairwise

import haircut
import numpy as np
from person import Person
from scipy.spatial import cKDTree
from skin_maps import Noise, Regions, smooth

BUN_STRANDS = 1700  # for a bun of one centimetre

# The edge of the hair seen from inside the skull: degrees round from the nose, degrees up. Forehead, temple, the point
# before the ear, sideburn (down along the front of the ear, which is at 92 round and from 17 to 40 under the middle),
# over and behind the ear, nape. A mirror image serves the other side.
EDGE = np.array([
    (0, 28.0), (7, 28.0), (14, 28.0), (27, 28.5), (37, 30.0), (45, 28.5), (51, 24.0), (56, 18.0), (61, 12.0),
    (67, 6.0), (72, 0.0), (74, -8.0), (75, -18.0), (77, -27.0), (84, -31.0), (91, -29.0), (92, -16.0), (96, -11.0),
    (103, -11.0), (108, -16.0), (111, -26.0), (115, -38.0), (121, -46.0), (134, -50.0), (150, -51.0), (166, -49.0),
    (180, -50.0),
], float)  # fmt: skip
# The same points on a head that has lost all it can: a wreath above the ears.
WREATH = np.array([
    (0, 92.0), (10, 92.0), (20, 92.0), (40, 92.0), (60, 90.0), (68, 72.0), (72, 45.0), (74, 30.0), (75, 20.0),
    (75.5, 10.0), (75.6, 0.0), (75.7, -8.0), (76, -18.0), (77, -27.0), (84, -31.0), (91, -29.0), (92, -16.0),
    (96, -11.0), (103, -11.0), (108, -16.0), (111, -26.0), (115, -38.0), (121, -46.0), (134, -50.0), (150, -51.0),
    (166, -49.0), (180, -50.0),
], float)  # fmt: skip


def unit(v: np.ndarray) -> np.ndarray:
    return v / np.maximum(np.linalg.norm(v, axis=-1, keepdims=True), 1e-9)


@dataclass
class Skull:
    """The measures of a head that hair goes by."""

    marks: np.ndarray
    top: float  # height of the crown

    def __post_init__(self) -> None:
        m = self.marks
        ears = m[[0, 16]].mean(0)
        self.middle = np.array([m[27, 0], ears[1] + 2.0, ears[2] - 2.0])
        self.whorl = np.array([m[27, 0], self.top - 1.2, ears[2] - 9.0])

    def angles(self, p: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """Degrees round from the nose (0 to 180 on both sides) and degrees up."""
        d = p - self.middle
        round_ = np.degrees(np.arctan2(np.abs(d[..., 0]), d[..., 2]))
        return round_, np.degrees(np.arctan2(d[..., 1], np.hypot(d[..., 0], d[..., 2])))


class Surface:
    """The skin to comb over: the nearest point of it, and how far above it something is."""

    def __init__(self, points: np.ndarray, normals: np.ndarray) -> None:
        self._points, self._normals, self._tree = points, unit(normals), cKDTree(points)

    def above(self, p: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """Height over the skin and the skin's normal there, for points (..., 3)."""
        away, index = self._tree.query(p.reshape(-1, 3), k=3, workers=-1)
        share = 1.0 / (away + 0.02)
        share /= share.sum(1, keepdims=True)
        normal = unit((self._normals[index] * share[..., None]).sum(1))
        height = ((p.reshape(-1, 3) - (self._points[index] * share[..., None]).sum(1)) * normal).sum(1)
        return height.reshape(p.shape[:-1]), normal.reshape(p.shape)


def _inside(points: np.ndarray, line: np.ndarray) -> np.ndarray:
    """Degrees inside the hair's edge (negative outside) for (round, up); ``line`` runs from the nose to the nape."""
    best = np.full(len(points), np.inf)
    crossings = np.zeros(len(points), bool)
    scale = np.stack([np.cos(np.radians(points[:, 1])), np.ones(len(points))], 1)
    for a, b in pairwise(line):
        along = (b - a) * scale
        off = (points - a) * scale
        t = np.clip((off * along).sum(1) / np.maximum((along * along).sum(1), 1e-9), 0.0, 1.0)
        best = np.minimum(best, np.linalg.norm(off - along * t[:, None], axis=1))
        between = (points[:, 0] >= a[0]) & (points[:, 0] < b[0])
        crossings |= between & (points[:, 1] > a[1] + (b[1] - a[1]) * (points[:, 0] - a[0]) / max(b[0] - a[0], 1e-6))
    return np.where(crossings, best, -best)


def hairline(p: np.ndarray, skull: Skull, who: Person) -> np.ndarray:
    """Centimetres inside the edge of the hair, negative on bare skin, for points (n, 3). Irregular as real ones are."""
    loss = who.receding
    line = EDGE.copy()
    angle = line[:, 0]
    # Height and contour of the front hairline fade out before the ear so sideburns and nape stay put.
    front = smooth(68.0, 35.0, angle)
    line[:, 1] += 15.0 * (who.hairline - 0.5) * front
    if who.hairline_shape == "straight":
        line[:, 1] += (1.2 * np.exp(-((angle / 18.0) ** 2)) - 2.8 * np.exp(-(((angle - 38.0) / 12.0) ** 2))) * front
    elif who.hairline_shape == "peak":
        line[:, 1] += (-8.5 * np.exp(-((angle / 11.5) ** 2)) + 2.5 * np.exp(-(((angle - 22.0) / 10.0) ** 2))) * front
    elif who.hairline_shape == "m_shaped":
        line[:, 1] += (-1.5 * np.exp(-((angle / 14.0) ** 2)) + 6.5 * np.exp(-(((angle - 38.0) / 11.0) ** 2))) * front
    # First the temples go back, then the forehead rises, last the wreath is left.
    line[:, 1] += 24.0 * smooth(0.0, 0.6, loss) * np.exp(-(((angle - 38.0) / 13.0) ** 2))
    line[:4, 1] += 9.0 * smooth(0.1, 0.6, loss)
    line += (WREATH - line) * smooth(0.55, 1.0, loss)
    noise = Noise(who.seed + 11)
    round_, up = skull.angles(p)
    # No two foreheads: the edge wanders, and one side is not quite the other's mirror image.
    wander = 2.6 * noise(p, 0.30) + 2.0 * noise(p, 0.9, 5.0)
    inside = _inside(np.stack([np.minimum(round_, 179.99), up], 1), line) + wander
    return inside * 0.16


def parting_line(p: np.ndarray, skull: Skull, who: Person) -> np.ndarray:
    """Signed centimetres across a parting (negative on wearer's right, positive on left), with its natural wander."""
    part = skull.middle[0] + 5.0 * who.parting
    return p[:, 0] - part + 0.22 * Noise(who.seed + 14)(p, 0.7, 63.0)


def places(p: np.ndarray, skull: Skull, who: Person) -> dict[str, np.ndarray]:
    """What haircut.py asks about places on the scalp."""
    round_, up = skull.angles(p)
    x = p[:, 0] - skull.middle[0]
    return {"round": round_, "up": up, "x": x, "high": p[:, 1] - skull.middle[1], "edge": hairline(p, skull, who)}


def parting_at(p: np.ndarray, skull: Skull) -> np.ndarray:
    """0 to 1: how far a parting has opened on its way from the crown to the forehead."""
    return smooth(skull.whorl[2] - 1.5, skull.whorl[2] + 2.5, p[..., 2])


def scalp_density(p: np.ndarray, skull: Skull, who: Person) -> np.ndarray:
    """Strands per square centimetre for scalp hair: denser along a parting, so that roots sit under a millimetre
    apart, and round the whorl, where hair turns away from its middle."""
    cut = haircut.load(who.hair_style)
    if not len(p):
        return np.zeros(0, np.float32)
    out = np.full(len(p), float(cut.strands))
    if any(area.plait for area in cut.areas):
        return out.astype(np.float32)
    out *= 1.0 + 0.9 * smooth(4.0, 1.0, np.linalg.norm(p - skull.whorl, axis=1))
    if cut.parted:
        band = np.abs(p[:, 0] - skull.middle[0] - 5.0 * who.parting) < 2.2
        across = np.abs(parting_line(p[band], skull, who))
        # Near real follicle spacing (~260/cm^2) right along the parting, fading back within 1.35 cm.
        near_part = smooth(1.35, 0.20, across) * parting_at(p[band], skull)
        out[band] = np.maximum(out[band], cut.strands + (260.0 - cut.strands) * near_part)
    return out.astype(np.float32)


def burn(round_: np.ndarray, up: np.ndarray) -> np.ndarray:
    """1 on the sideburns, 0 elsewhere."""
    return smooth(68.0, 78.0, round_) * smooth(96.0, 91.5, round_) * smooth(4.0, -8.0, up)


def growth(p: np.ndarray, skull: Skull, who: Person, inside: np.ndarray | None = None) -> np.ndarray:
    """0 bare to 1 as dense as hair gets, for points (n, 3). ``inside``: their ``hairline`` if it is known."""
    if inside is None:
        inside = hairline(p, skull, who)
    round_, up = skull.angles(p)
    noise = Noise(who.seed + 12)
    rough = 0.4 if haircut.load(who.hair_style).over_edge else 1.0  # combed over its own edge, it hides it
    soft = 0.55 + (0.35 + 0.40 * rough) * smooth(100.0, 60.0, round_)
    nape = smooth(100.0, 122.0, round_)  # clippers leave no line there
    front = smooth(85.0, 60.0, round_) * rough
    sideburn = burn(round_, up)
    soft = soft + 2.2 * nape + 0.55 * front + 1.8 * sideburn
    edge_noise = 0.50 * noise(p, 1.3) + 0.35 * noise(p, 2.6) + 0.25 * noise(p, 6.0)
    sideburn_noise = 0.55 * noise(p, 1.7, 9.0) + 0.40 * noise(p, 4.2, 17.0)
    ragged = inside + (rough - 0.4 * nape) * edge_noise + 0.65 * sideburn * sideburn_noise
    # Centre the forehead and sideburn feathering near the edge so softness does not push the forehead higher.
    center = np.maximum(front, sideburn)
    low = -(0.15 + 0.25 * center) * soft
    high = (1.0 - 0.30 * center) * soft
    dense = smooth(low, high, ragged) ** 1.3
    # Sideburns thin down into fine wispy hair, and fade smoothly into a full or stubble beard.
    fade = smooth(-8.0, -30.0, up)
    into_beard = who.beard if who.beard_shape in ("full", "stubble") else 0.0
    dense *= 1.0 - sideburn * (0.45 * fade + 0.30 * into_beard * smooth(-14.0, -28.0, up))
    # The crown thins with the temples.
    away = np.linalg.norm(p - skull.whorl, axis=-1)
    bald = 0.97 * smooth(0.45, 0.95, who.receding) * smooth(7.5, 2.0, away + 1.2 * noise(p, 0.5))
    bald = np.maximum(bald, smooth(0.6, 1.0, who.receding) * smooth(38.0, 58.0, up + 5.0 * noise(p, 0.5)))
    thin = 1.0 - 0.35 * smooth(0.3, 0.9, who.receding) * smooth(25.0, 55.0, up)
    return dense * (1.0 - bald) * thin


def cover(p: np.ndarray, skull: Skull, who: Person) -> np.ndarray:
    """0 to 1: how much of the skin a haircut hides or shades, for points (n, 3)."""
    cut = haircut.load(who.hair_style)
    round_, up = skull.angles(p)
    near_hair = (up > -75.0) & ((round_ > 60.0) | (up > -8.0))
    out = np.zeros(len(p))
    p = p[near_hair]
    at = places(p, skull, who)
    hides = []
    for area in cut.areas:
        if area.bare:
            hides.append(np.zeros(len(p)))
        elif area.plait:
            hides.append(np.full(len(p), 0.8 if area.plait.rows else 0.95))  # the scalp between rows is meant to show
        elif isinstance(area.length, dict) and "to" in area.length:
            hides.append(np.full(len(p), 0.97))
        else:
            hides.append(np.interp(haircut.lengths(area, at), [0.03, 0.2, 0.6, 1.6], [0.35, 0.62, 0.8, 0.97]))
    here = (haircut.shares(cut, at) * np.stack(hides, 1)).sum(1) * growth(p, skull, who, at["edge"])
    out[near_hair] = np.sqrt(0.97 * here) if cut.over_edge else here  # it hangs over its own thin edge
    return out


def walk(
    root: np.ndarray,
    normal: np.ndarray,
    length: np.ndarray,
    height: np.ndarray,
    surface: Surface,
    comb: Callable[[np.ndarray, np.ndarray, float], np.ndarray],
    steps: int,
    *,
    lift: np.ndarray | float,
    stiff: np.ndarray | float,
    weight: np.ndarray | float,
    stand: np.ndarray | float = 0.0,
) -> np.ndarray:
    """Guide hairs, (n, steps + 1, 3). ``height``: how far off the skin the hair under each holds it; ``comb`` gives the
    way at a point; ``lift`` 0 leaves the skin flat, 1 upright; ``stiff`` keeps its direction; ``weight`` pulls down;
    ``stand`` 0 lies along the head, 1 goes where it is combed even if that is away from it.
    """
    lift_, stiff_, weight_, stand_ = (
        np.broadcast_to(np.asarray(v, float), (len(root),))[:, None] for v in (lift, stiff, weight, stand)
    )
    raw = unit(comb(root, normal, 0.0))
    way = unit(raw - normal * (raw * normal).sum(-1, keepdims=True))
    way = unit(way * (1.0 - lift_) + normal * lift_)
    p = root.copy()
    out = [p]
    step = (length / steps)[:, None]
    for i in range(1, steps + 1):
        t = i / steps
        tall, up = surface.above(p)
        raw = unit(comb(p, up, t))
        want = unit(raw - up * (raw * up).sum(-1, keepdims=True))
        hold = height * smooth(0.0, 1.2, step[:, 0] * i)
        # Held up by what lies under it, and let down onto it; clear of the head it only falls.
        off = np.clip((hold - tall) / np.maximum(3.0 * step[:, 0], 0.25), -0.7, 1.0)
        # Heavy hair does not follow the back of the head in to the neck.
        under = smooth(0.05, -0.35, up[:, 1]) * smooth(0.2, 0.7, weight_[:, 0]) * smooth(0.0, 0.3, tall - 0.4 * hold)
        free = np.maximum(smooth(1.0, 2.5, tall - hold), under)
        want = want * (1.0 - free)[:, None] + up * (off * (1.0 - free))[:, None]
        want = want + (np.array([0.0, -1.0, 0.0]) + raw * [0.12, 0.0, 0.35]) * free[:, None]
        want = unit(want) * (1.0 - stand_) + raw * stand_
        want = want + np.array([0.0, -1.0, 0.0]) * weight_ * t
        way = unit(way * stiff_ + unit(want) * (1.0 - stiff_))
        p = p + way * step
        out.append(p)
    return np.stack(out, 1)


def lay_out(points: np.ndarray, surface: Surface, least: np.ndarray | float) -> np.ndarray:
    """Pushes strands that ended up in the skin back over it."""
    tall, up = surface.above(points[:, 1:])
    rise = np.linspace(0.0, 1.0, points.shape[1])[1:]
    need = np.asarray(least).reshape(-1, 1) * smooth(0.0, 0.4, rise)
    out = points.copy()
    out[:, 1:] += up * np.maximum(need - tall, 0.0)[..., None]
    return out


def spread(
    root: np.ndarray,
    length: np.ndarray,
    guides: np.ndarray,
    reach: np.ndarray,
    kin: tuple[np.ndarray, np.ndarray] | None = None,
) -> np.ndarray:
    """Strands between guides: each mixes the nearest that go its way, so a parting stays open. ``reach``: the guides'
    own lengths. ``kin``: which areas of the cut the strands and the guides belong to; hair does not follow guides of
    another area, or a shaved side would pull long hair out into the air."""
    away, index = cKDTree(guides[:, 0]).query(root, k=6 if kin is not None else 4, workers=-1)
    offset = guides - guides[:, :1]
    way = unit(offset[:, guides.shape[1] // 3])
    share = 1.0 / (away + 0.05) ** 2
    share *= np.clip((way[index] * way[index[:, :1]]).sum(-1), 0.0, 1.0) ** 3
    if kin is not None:
        share *= 1e-6 + (kin[0][:, None] * kin[1][index]).sum(-1) ** 4
    share /= share.sum(1, keepdims=True)
    share = share * np.minimum(length[:, None] / reach[index], 2.5)
    return root[:, None] + np.einsum("nk,nkpx->npx", share, offset[index])


def gather(
    points: np.ndarray, size: float, pull: np.ndarray | float, late: float, rng: np.random.Generator, full: float = 1.0
) -> tuple[np.ndarray, np.ndarray]:
    """Draws strands into locks about ``size`` across: by ``pull`` from ``full`` of the way along,
    starting at ``late``. Also returns each strand's lock."""
    root = points[:, 0]
    area = len(root) / 70.0  # hair stands at about this many a square centimetre here
    count = int(np.clip(area / size**2, 8, len(root) // 3))
    centres = rng.choice(len(root), count, replace=False)
    lock = cKDTree(root[centres]).query(root + rng.normal(0.0, 0.18 * size, root.shape), workers=-1)[1]
    middle = points[centres][lock]
    t = np.linspace(0.0, 1.0, points.shape[1])
    # Only sideways, so a lock does not end in one point.
    share = np.asarray(pull).reshape(-1, 1) * smooth(late, full, t)
    return points + (middle - points) * share[..., None], lock


def curl(
    points: np.ndarray,
    radius: np.ndarray,
    pitch: np.ndarray,
    phase: np.ndarray,
    turn: np.ndarray,
) -> np.ndarray:
    """Winds each strand round its own path: ``radius`` and ``pitch`` in centimetres, ``turn`` 1 or -1."""
    step = np.linalg.norm(np.diff(points, axis=1), axis=-1)
    along = np.concatenate([np.zeros((len(points), 1)), np.cumsum(step, 1)], 1)
    way = unit(np.gradient(points, axis=1))
    side = unit(np.cross(way, np.array([0.31, 0.23, 0.92])))
    other = np.cross(way, side)
    angle = phase[:, None] + turn[:, None] * 2.0 * np.pi * along / pitch[:, None]
    wide = radius[:, None] * smooth(0.0, 1.0, along / np.maximum(1.6 * radius[:, None] + 0.15, 0.1))
    start = np.cos(phase)[:, None, None] * side[:, :1] + np.sin(phase)[:, None, None] * other[:, :1]
    swing = np.cos(angle)[..., None] * side + np.sin(angle)[..., None] * other
    return points + wide[..., None] * (swing - 0.25 * start)


def ringlet(
    points: np.ndarray,
    under: np.ndarray,
    lock: np.ndarray,
    radius: np.ndarray,
    pitch: np.ndarray,
    start: float,
    ribbon: float,
    rng: np.random.Generator,
) -> np.ndarray:
    """Winds every lock into a tube: a flat band of its hairs that covers ``ribbon`` of each turn, so that a groove runs
    between the turns. ``under``: the hairs left out of it, which hang beneath.
    ``radius`` and ``pitch`` in centimetres for each lock, ``start`` how far from the root it begins."""
    step = np.linalg.norm(np.diff(points, axis=1), axis=-1)
    along = np.concatenate([np.zeros((len(points), 1)), np.cumsum(step, 1)], 1)
    # The hairs of a lock turn together, however far each has come from its root.
    held = 1.0 - 0.999 * under
    many = np.maximum(np.bincount(lock, held, len(radius)), 1e-6)
    of = np.stack([np.bincount(lock, at * held, len(radius)) / many for at in along.T], 1)
    middle = np.stack(
        [np.stack([np.bincount(lock, at * held, len(radius)) / many for at in points[..., k].T], 1) for k in range(3)],
        -1,
    )
    way = unit(np.gradient(middle, axis=1))
    side = unit(np.cross(way, np.array([0.31, 0.23, 0.92])))
    other = np.cross(way, side)
    start = start * rng.uniform(0.5, 1.7, len(radius))[:, None]
    grown = smooth(start, start + 2.0 * pitch[:, None], of)
    across = rng.uniform(-1.0, 1.0, len(points))
    turn = rng.choice([-1.0, 1.0], len(radius))[:, None] * 2.0 * np.pi * np.maximum(of - start, 0.0) / pitch[:, None]
    angle = (rng.uniform(0.0, 2.0 * np.pi, len(radius))[:, None] + turn)[lock] + np.pi * ribbon * across[:, None]
    # The band bulges: its edges lie deeper, and it is a few hairs thick.
    deep = 1.0 - 0.15 * across**2 - 0.2 * rng.random(len(points)) ** 2
    swing = np.cos(angle)[..., None] * side[lock] + np.sin(angle)[..., None] * other[lock]
    wound = middle[lock] + (radius[:, None] * grown)[lock][..., None] * deep[:, None, None] * swing
    keeps = np.where(under, 0.0, 1.0 - 0.3 * rng.random(len(points)) ** 3)  # not all hairs keep to it
    share = keeps[:, None, None] * grown[lock][..., None]
    return points + (wound - points) * share


def turn_about(offsets: np.ndarray, axis: np.ndarray, angle: np.ndarray) -> np.ndarray:
    """Turns each strand's ``offsets`` (n, points, 3) by its angle (radians) about its own unit axis."""
    axis, sin, cos = axis[:, None], np.sin(angle)[:, None, None], np.cos(angle)[:, None, None]
    along = (offsets * axis).sum(-1, keepdims=True)
    return offsets * cos + np.cross(axis, offsets) * sin + axis * along * (1.0 - cos)


def fray(points: np.ndarray, amount: np.ndarray | float, waves: float, rng: np.random.Generator) -> np.ndarray:
    """Small bends of its own for every strand, growing to ``amount`` centimetres at the tip."""
    count, per = points.shape[:2]
    t = np.linspace(0.0, 1.0, per)
    out = points
    for k in (1.0, 2.3):
        way = unit(rng.normal(size=(count, 1, 3)))
        phase = rng.uniform(0.0, 2.0 * np.pi, (count, 1))
        bend = np.sin(phase + 2.0 * np.pi * waves * k * t) - np.sin(phase)
        out = out + way * (np.asarray(amount).reshape(-1, 1) / k * t * bend)[..., None]
    return out


def resample(points: np.ndarray, count: int, root_bias: float = 0.0) -> np.ndarray:
    """The same strands with ``count`` points. Positive ``root_bias`` packs points slightly closer near the root."""
    u = np.linspace(0.0, 1.0, count)
    at = (points.shape[1] - 1.0) * (root_bias * u * u + (1.0 - root_bias) * u)
    low = np.minimum(at.astype(int), points.shape[1] - 2)
    share = (at - low)[None, :, None]
    return points[:, low] * (1.0 - share) + points[:, low + 1] * share


def even_steps(points: np.ndarray, count: int) -> np.ndarray:
    """The same strands with ``count`` points equally far apart along them: turns get more than straight hair."""
    step = np.linalg.norm(np.diff(points, axis=1), axis=2)
    along = np.concatenate([np.zeros((len(points), 1)), np.cumsum(step, 1)], 1)
    along /= np.maximum(along[:, -1:], 1e-9)
    # One rising line through all strands, a strand to each whole number, finds the place in every one at once.
    each = np.arange(len(points))[:, None] * 2.0
    to = np.linspace(0.0, 1.0, count)[None] + each
    at = np.searchsorted((along + each).ravel(), to.ravel(), "right").reshape(to.shape) - 1
    low = np.clip(at - np.arange(len(points))[:, None] * points.shape[1], 0, points.shape[1] - 2)
    start, end = np.take_along_axis(along, low, 1), np.take_along_axis(along, low + 1, 1)
    share = np.clip((to - each - start) / np.maximum(end - start, 1e-9), 0.0, 1.0)[..., None]
    pick = np.arange(len(points))[:, None]
    return points[pick, low] * (1.0 - share) + points[pick, low + 1] * share


PLAIT_LINE = 48  # points along the middle of a plait


@dataclass
class Locks:
    """The strands of a haircut."""

    points: np.ndarray  # (n, points, 3)
    normals: np.ndarray  # of the skin under them; plaited hair's own outside
    roots: np.ndarray  # where on the scalp each belongs: strands of a plait start along it, not on the skin
    lock: np.ndarray  # which lock each is in
    # Of plaits: the line of each, (locks, k, 3), and which stretch of it each strand runs along, (n, 2), 0 to 1.
    lines: np.ndarray | None = None
    along: np.ndarray | None = None
    tie: tuple[np.ndarray, float] | None = None  # where hair is tied, and the size of the bun there, 0 for none


def draws(seed: int, what: str) -> np.random.Generator:
    """Random numbers for one purpose. Each has its own, so that a new one leaves the others as they were."""
    return np.random.default_rng([seed, zlib.crc32(what.encode())])


def evenly(points: np.ndarray, count: int, rng: np.random.Generator) -> np.ndarray:
    """Indices of about ``count`` of the points, spread evenly: chance alone leaves gaps, which show as bare spots."""
    if count >= len(points):
        return np.arange(len(points))
    centres = points[rng.choice(len(points), count, replace=False)]
    for _ in range(4):
        cell = cKDTree(centres).query(points, workers=-1)[1]
        size = np.bincount(cell, minlength=count)
        moved = np.stack([np.bincount(cell, points[:, k], count) for k in range(3)], 1)
        centres = np.where(size[:, None] > 0, moved / np.maximum(size, 1)[:, None], centres)
    return np.unique(cKDTree(points).query(centres, workers=-1)[1])


def landmarks(skull: Skull) -> dict[str, float]:
    """Heights hair is cut at."""
    m = skull.marks
    chin = float(m[8, 1])
    return {
        "brow": float(m[17:27, 1].mean()), "eye": float(m[36:48, 1].mean()), "nose": float(m[33, 1]),
        "mouth": float(m[[48, 54], 1].mean()), "chin": chin, "neck": chin - 3.5, "shoulder": chin - 7.5,
        "chest": chin - 15.0,
    }  # fmt: skip


def cut_at(points: np.ndarray, height: np.ndarray) -> np.ndarray:
    """The share of each strand's length above a height; 1 where it does not come down to it."""
    under = points[..., 1] < height[:, None]
    under[:, 0] = False
    first = np.where(under.any(1), under.argmax(1), points.shape[1])
    row = np.arange(len(points))
    before, after = points[row, np.maximum(first - 1, 0), 1], points[row, np.minimum(first, points.shape[1] - 1), 1]
    part = np.clip((before - height) / np.maximum(before - after, 1e-6), 0.0, 1.0)
    return np.where(first < points.shape[1], (first - 1 + part) / (points.shape[1] - 1), 1.0).clip(0.02, 1.0)


def shorten(points: np.ndarray, share: np.ndarray) -> np.ndarray:
    """The first ``share`` of each strand, with as many points."""
    at = np.linspace(0.0, 1.0, points.shape[1])[None] * share[:, None] * (points.shape[1] - 1)
    low = np.minimum(at.astype(int), points.shape[1] - 2)
    row = np.arange(len(points))[:, None]
    return points[row, low] + (points[row, low + 1] - points[row, low]) * (at - low)[..., None]


def clear_of_face(points: np.ndarray, skull: Skull) -> np.ndarray:
    """The share of each strand before it hangs in front of the face: the eyes and all from the brows to the chin."""
    m = skull.marks
    brow, chin = float(m[17:27, 1].mean()), float(m[8, 1])
    wide = np.abs(m[[36, 45], 0] - m[27, 0]).mean() + 4.0  # past the outer corners of the eyes, over the cheeks
    before = (
        (np.abs(points[..., 0] - m[27, 0]) < wide * smooth(chin - 1.5, m[33, 1], points[..., 1]) + 0.3)
        & (points[..., 1] < brow - 0.9)
        & (points[..., 1] > chin - 6.0)
        & (points[..., 2] > m[[36, 45], 2].mean() - 3.2)
    )
    first = np.where(before.any(1), before.argmax(1), points.shape[1])
    return np.where(first < points.shape[1], (first - 1) / (points.shape[1] - 1), 1.0).clip(0.0, 1.0)


def _comb(
    cut: haircut.Haircut, mix: np.ndarray, side: np.ndarray, skull: Skull, knot: np.ndarray | None, who: Person
) -> Callable[[np.ndarray, np.ndarray, float], np.ndarray]:
    """The way hair is combed: each area's ``comb`` turning into its ``then``, mixed as ``mix`` (hairs, areas) says.
    ``side``: which side of the parting each hair grew on, in centimetres."""
    whorl_side = np.random.default_rng(who.seed + 13).choice([-1.0, 1.0])  # the way the whorl turns
    whorl = skull.whorl + np.array([1.2 * whorl_side, 0.0, 0.0])
    wander = Noise(who.seed + 14)
    used = {way for area in cut.areas for given in (area.comb, area.then or {}) for way in given}
    steady = {"down": (0, -1, 0), "up": (0, 1, 0), "forward": (0, 0, 1), "back": (0, 0, -1), "left": (1, 0, 0)}
    steady |= {"right": (-1, 0, 0)}
    loose = 0.25 if cut.over_edge else 0.4
    short = [isinstance(a.length, dict) and a.length.get("to") in ("brow", "eye") for a in cut.areas]
    fringe = mix @ np.array(short, float)

    def ways(p: np.ndarray, n: np.ndarray, t: float) -> dict[str, np.ndarray]:
        out = {way: np.broadcast_to(np.array(steady[way], float), p.shape) for way in used & set(steady)}
        if "crown" in used:
            away = p - whorl
            far = np.linalg.norm(away, axis=-1)[:, None]
            spin = np.cross(np.array([0.0, 1.0, 0.0]), away) * whorl_side
            # Round the whorl hair turns more than it parts, and leans over the middle rather than leave it bare.
            lean = np.array([0.9 * whorl_side, 0.0, -1.0]) * smooth(4.5, 0.5, far)
            out["crown"] = unit(away * smooth(-0.5, 5.0, far) + 1.1 * spin * smooth(6.5, 1.0, far) + 2.6 * lean)
        if "parting" in used:
            # A hair stays on the side it grew on, but beside the parting it arches up and flows partly along the seam
            # before sweeping sideways, so only a real 1 to 2 mm strip of scalp shows from above.
            near_part = smooth(1.6, 0.0, np.abs(side))
            splay = float(smooth(0.0, 0.18 if cut.over_edge else 0.28, np.array(t)))
            push = (0.18 + 0.82 * splay) * near_part + (1.0 - near_part)
            across = (np.sign(side + 1e-9) if cut.over_edge else np.tanh(0.8 * side)) * push
            back = -0.45 * near_part * (1.0 - splay)
            opened = parting_at(p, skull)
            out["parting"] = np.stack([across * opened, -0.2 * opened, back * opened], -1)
        if "middle" in used:
            x = p[:, 0] - skull.middle[0]
            out["middle"] = np.stack([-np.tanh(0.6 * x), np.zeros(len(p)), np.zeros(len(p))], -1)
        if "out" in used:
            out["out"] = unit(p - skull.middle - np.array([0.0, -1.5, 0.0]))
        if "tie" in used:
            assert knot is not None
            out["tie"] = unit(knot - p)
        return out

    def comb(p: np.ndarray, n: np.ndarray, t: float) -> np.ndarray:
        have = ways(p, n, t)
        turned = float(smooth(0.12, 0.7, np.array(t)))
        way = np.zeros_like(p)
        for index, area in enumerate(cut.areas):
            for given, share in ((area.comb, 1.0 - turned if area.then else 1.0), (area.then or {}, turned)):
                if share > 0.0 and given:
                    mixed = sum(have[name] * strength for name, strength in given.items())
                    way += unit(mixed) * (mix[:, index] * share)[:, None]
        sway = np.stack([wander(p, 0.45, 3.0), wander(p, 0.45, 23.0), wander(p, 0.45, 43.0)], -1)
        if cut.over_edge:
            # Over the shoulders it goes to the front or the back of them, not out along them.
            chin = skull.marks[8, 1]
            low = smooth(chin + 1.0, chin - 3.0, p[:, 1])[:, None]
            past = np.where(p[:, 2] > skull.middle[2] - 1.0, 1.0, -1.0)
            hang = np.stack([-0.06 * (p[:, 0] - skull.middle[0]), np.full(len(p), -1.0), 0.5 * past], -1)
            way = unit(way) * (1.0 - low) + hang * low
            # Beside the face it is tucked back, but for a fringe.
            brow, front = float(skull.marks[17:27, 1].mean()), float(skull.marks[[36, 45], 2].mean())
            beside = smooth(brow + 1.5, brow - 1.0, p[:, 1]) * smooth(front - 6.0, front - 2.0, p[:, 2])
            way = way + np.array([0.0, 0.0, -1.3]) * (beside * (1.0 - fringe))[:, None]
        return unit(way) + loose * sway

    return comb


def most_strands(cut: haircut.Haircut) -> int:
    """As many strands as a game has room for: 13 MB of them, and no more than 100,000."""
    wound = int(BUN_STRANDS * cut.tie.bun**2) if cut.tie else 0
    return min(100_000, int(13e6 / (8 + 10 * cut.points))) - wound


def comb_scalp(root: np.ndarray, normal: np.ndarray, skull: Skull, surface: Surface, who: Person) -> Locks:
    """The strands of a person's haircut on these roots."""
    cut = haircut.load(who.hair_style)
    # Big heads have room for more hair than a game has.
    most = most_strands(cut)
    if len(root) > most and not any(area.plait for area in cut.areas):
        stays = np.sort(draws(who.seed, "scalp/budget").choice(len(root), most, replace=False))
        root, normal = root[stays], normal[stays]
    if who.hair_length and not cut.top:
        raise ValueError(f"hair_length: the cut {cut.name} has one length only")
    at = places(root, skull, who)
    share = haircut.shares(cut, at)
    main = share.argmax(1)
    grows = ~np.array([area.bare for area in cut.areas])[main]
    plaited = np.array([area.plait is not None for area in cut.areas])[main]
    made = []
    loose = grows & ~plaited
    if loose.any():
        part = {key: value[loose] for key, value in at.items()}
        made.append(_loose(cut, root[loose], normal[loose], part, share[loose], skull, surface, who))
    for index, area in enumerate(cut.areas):
        mine = grows & plaited & (main == index)
        if area.plait is not None and mine.sum() > 50:
            made.append(_plaited(cut, area, root[mine], normal[mine], at, mine, skull, surface, who, f"plaits{index}"))
    # Loose hair has no lines: -1 says so.
    lines, along = [], []
    first = 0
    for locks in made:
        none = np.full((len(locks.points), 2), -1.0)
        along.append(none if locks.along is None else locks.along)
        if locks.lines is None:
            lines.append(np.zeros((int(locks.lock.max()) + 1, PLAIT_LINE, 3)))
        else:
            lines.append(resample(locks.lines, PLAIT_LINE))
        locks.lock = locks.lock + first
        first = int(locks.lock.max()) + 1
    parts = ("points", "normals", "roots", "lock")
    whole = [np.concatenate([getattr(locks, name) for locks in made]) for name in parts]
    stays = outside(whole[0], surface)
    out = Locks(*(part[stays] for part in whole))
    if any(locks.along is not None for locks in made):
        out.lines, out.along = np.concatenate(lines)[: int(out.lock.max()) + 1], np.concatenate(along)[stays]
    out.tie = next((locks.tie for locks in made if locks.tie is not None), None)
    return out


def outside(points: np.ndarray, surface: Surface) -> np.ndarray:
    """Which strands stay out of the head. Between guides that fall to both sides of it, a few would go through."""
    stays = surface.above(points[:, 1:])[0].min(1) > -0.08
    # Nor from one side of it to the other between two of their points.
    step = np.diff(points, axis=1)
    strand, at = np.nonzero(np.linalg.norm(step, axis=2) > 1.0)
    for share in (0.25, 0.5, 0.75):
        stays[strand[surface.above(points[strand, at] + share * step[strand, at])[0] < -0.5]] = False
    return stays


def _loose(
    cut: haircut.Haircut,
    root: np.ndarray,
    normal: np.ndarray,
    at: dict[str, np.ndarray],
    share: np.ndarray,
    skull: Skull,
    surface: Surface,
    who: Person,
) -> Locks:
    """Hair that is not plaited."""

    def rng(what: str) -> np.random.Generator:
        return draws(who.seed, f"scalp/{what}")

    areas = cut.areas
    # Nothing of a bare area's settings reaches the hair beside it.
    share = share * ~np.array([area.bare or area.plait is not None for area in areas])
    share = share / np.maximum(share.sum(1, keepdims=True), 1e-9)

    # Between clipped hair and hair that hangs to somewhere, each hair is one or the other: a mean of both is a tangle.
    hangs = np.array([isinstance(area.length, dict) and "to" in area.length for area in areas])
    share = share * np.where((share @ hangs > 0.5)[:, None], hangs, ~hangs)
    share = share / np.maximum(share.sum(1, keepdims=True), 1e-9)

    def mixed(values: list[float]) -> np.ndarray:
        return share @ np.array(values, float)

    round_, up, edge = at["round"], at["up"], at["edge"]
    scale = who.hair_length / cut.top if who.hair_length else 1.0
    knot = _knot(cut.tie, skull, surface) if cut.tie else None
    heights = landmarks(skull)
    to = [area.length["to"] if isinstance(area.length, dict) and "to" in area.length else None for area in areas]
    falls = mixed([float(name is not None) for name in to])
    height_to = sum(
        share[:, i] * (heights[name] - float(areas[i].length.get("plus", 0.0))) for i, name in enumerate(to) if name
    ) / np.maximum(falls, 1e-9)
    length = np.zeros(len(root))
    for i, area in enumerate(areas):
        if to[i]:  # long enough to come down there on any way
            long = np.clip(1.25 * (root[:, 1] - height_to) + 7.0, 3.0, 60.0)
            length += share[:, i] * long
        else:
            length += share[:, i] * haircut.lengths(area, at) * scale
    falls_ = falls > 0.5
    length *= 1.0 + np.where(falls_, 0.0, 0.08 if cut.over_edge else 0.2) * Noise(who.seed + 18)(root, 1.4)
    tied = mixed([area.comb.get("tie", 0.0) > 0.0 for area in areas]) > 0.5
    if knot is not None:
        # The way to the band goes round the head, over the hair beneath.
        bend = 0.5 * np.arccos(np.clip((unit(root - skull.middle) * unit(knot - skull.middle)).sum(1), -1.0, 1.0))
        bulk = 1.0 + 0.07 * mixed([area.volume for area in areas])
        far = np.linalg.norm(root - knot, axis=1) * bend / np.maximum(np.sin(bend), 1e-6) * bulk
        length = np.where(tied, cut.tie.tail + 1.05 * far + 0.8, length)

    taper = mixed([float(area.taper) for area in areas]) * ~falls_ * ~tied
    # Clippered shorter towards the ears and the nape, the last centimetres to nothing.
    length *= 1.0 - taper * 0.6 * smooth(8.0, -40.0, up)
    length *= 1.0 - taper * 0.85 * smooth(100.0, 122.0, round_) * smooth(4.5, 0.3, edge)
    length = np.maximum(length, 0.08)
    if not cut.over_edge:
        length *= 0.45 + 0.55 * smooth(-0.1, 0.9, edge)
    elif (~falls_).any():
        length *= np.where(falls_, 1.0, 0.45 + 0.55 * smooth(-0.1, 1.1, edge))

    side = parting_line(root, skull, who)
    parts = float(cut.parted)
    chosen = evenly(root, 4000, rng("guides"))
    count = len(chosen)
    layer = rng("layers").random(count) ** 0.8
    volume = mixed([area.volume for area in areas]) * min(scale, 1.6) ** 0.7
    flat = haircut.flat_top(at)
    height = volume[chosen] * (0.12 + 0.88 * layer) * (0.5 + 0.5 * flat[chosen])
    height = np.minimum(height, 0.75 * length[chosen])
    # Nobody parts their hair with a ruler: hairs right beside the line cross a millimetre either way.
    root_side = side[chosen] + rng("parting").normal(0.0, 0.14 if cut.parted else 0.28, count)
    lift = mixed([area.lift for area in areas])[chosen]
    lift = np.minimum(
        lift + parts * 0.22 * smooth(1.4, 0.0, np.abs(side[chosen])) * parting_at(root[chosen], skull), 0.95
    )
    guides = walk(
        root[chosen], normal[chosen], length[chosen], height, surface,
        _comb(cut, share[chosen], root_side, skull, knot, who), max(2 * cut.points, 12), lift=lift,
        stiff=mixed([area.stiff for area in areas])[chosen], weight=mixed([area.weight for area in areas])[chosen],
        stand=mixed([area.stand for area in areas])[chosen],
    )  # fmt: skip
    if knot is not None and tied.any():
        held = tied[chosen]
        guides[held] = _tail(guides[held], knot, cut.tie, rng("tail"))
    reach = length[chosen].copy()
    if falls_.any():
        cut_ = np.where(falls_[chosen], cut_at(guides, height_to[chosen]), 1.0)
        guides, reach = shorten(guides, cut_), reach * cut_
        # A strand is as long as the guides beside it once they were cut.
        away, near_ = cKDTree(root[chosen]).query(root, k=4, workers=-1)
        near_share = 1.0 / (away + 0.05) ** 2 * (falls_[chosen][near_] + 1e-6)
        cut_length = (reach[near_] * near_share).sum(1) / near_share.sum(1)
        length = np.where(falls_, cut_length, length)

    # The first hairs over the forehead and the temples are short, each its own length, and lie as they like.
    first = rng("first")
    young = smooth(1.9, 0.1, edge) * smooth(100.0, 80.0, round_)
    if cut.over_edge:  # only some of them: the rest is combed over its own edge
        young = smooth(1.2, 0.1, edge) * smooth(118.0, 100.0, round_) * (rng("first/some").random(len(root)) < 0.2)
    sideburn = burn(round_, up)
    young = young * (1.0 if cut.over_edge else 1.0 - falls) * (1.0 - sideburn)
    length *= 1.0 - young * first.uniform(0.15, 0.75, len(root))
    length *= 1.0 - taper * 0.45 * sideburn * smooth(-2.0, -20.0, up)
    length = np.minimum(length, 0.5 + 0.9 * first.random(len(root)) + 60.0 * (1.0 - young) ** 2)
    if cut.over_edge:  # down at the edge of long hair, which would else hang over the forehead
        length = np.where(young > 0.1, np.minimum(length, first.uniform(0.4, 1.3, len(root))), length)
    points = spread(root, length, guides, reach, (share, share[chosen]))
    points = root[:, None] + turn_about(points - root[:, None], normal, young * first.normal(0.0, 0.75, len(root)))
    clipped = np.maximum(taper * smooth(3.0, 0.5, edge) * smooth(100.0, 122.0, round_), 0.75 * taper * sideburn)
    near_part = parts * smooth(1.4, 0.1, np.abs(side)) * parting_at(root, skull)
    # Nor do these clump into teeth, and stubble does not clump at all.
    alone = (1.0 - 0.85 * np.maximum(young, clipped)) * smooth(0.35, 1.2, length)

    # Every area's hair in locks of its own size.
    locks = np.zeros(len(root), int)
    main = share.argmax(1)
    # A hair near a border follows one side or the other: a mix of two lock sizes would be neither.
    sizes = sorted({area.texture for i, area in enumerate(areas) if (main == i).any()}, key=repr)
    kind = np.array([sizes.index(area.texture) if area.texture in sizes else -1 for area in areas])[main]
    tight = mixed([area.texture.pull for area in areas])
    for index, texture in enumerate(sizes):
        mine = kind == index
        if mine.sum() < 40:
            continue
        draw = rng(f"locks{index}")
        some, pull = points[mine], tight[mine] * alone[mine]
        # Wide locks must not yank strands right beside a parting away from the seam.
        some, big = gather(
            some,
            texture.lock * 1.8,
            pull * (0.2 if texture.ribbon else 0.6) * (1.0 - 0.65 * near_part[mine]),
            0.1,
            draw,
        )
        each = draw.uniform(0.7, 1.3, len(some))
        loose = some
        size = texture.lock * (0.8 if texture.whole else 0.45)
        some, small = gather(
            some,
            size,
            (pull * each).clip(0, 1) * (1.0 - 0.35 * near_part[mine]),
            0.05 if texture.whole else 0.12,
            draw,
            0.4 if texture.whole else 1.0,
        )
        if cut.over_edge and texture.curl is None:  # locks part again into wisps of a few hairs
            some, _ = gather(some, 0.22, 0.2 * draw.random(len(some)), 0.1, draw)
        if texture.curl and texture.ribbon:
            many = small.max() + 1
            radius = texture.curl[0] * draw.lognormal(0.0, 0.2, many)
            pitch = texture.curl[1] * draw.lognormal(0.0, 0.16, many)
            # The quarter of each lock nearest the head hangs loose beneath and fills the gaps between the tubes.
            tall = surface.above(loose[:, loose.shape[1] // 4 :: 8])[0].mean(1)
            order = np.lexsort((tall, small))
            first_of = np.searchsorted(small[order], small[order])
            under = np.empty(len(some), bool)
            under[order] = np.arange(len(some)) - first_of < 0.25 * np.bincount(small)[small[order]]
            some = np.where(under[:, None, None], loose, some)
            points[mine] = ringlet(some, under, small, radius, pitch, texture.start, texture.ribbon, draw)
        elif texture.curl:
            some = resample(some, cut.points)
            of = small if texture.whole else big
            # Curls turn as one where a whole lock curls; else every few hairs have a turn of their own.
            own = 0.12 if texture.whole else 0.35
            many = of.max() + 1
            radius = texture.curl[0] * draw.lognormal(0.0, 0.18, many)[of] * draw.lognormal(0.0, 0.10, len(some))
            pitch = texture.curl[1] * draw.lognormal(0.0, 0.14, many)[of]
            phase = draw.uniform(0.0, 2.0 * np.pi, many)[of] + draw.normal(0.0, own, len(some))
            radius *= smooth(0.0, 1.2, length[mine] / texture.curl[1]) * (1.0 - 0.7 * young[mine])
            some = curl(some, radius, pitch, phase, draw.choice([-1.0, 1.0], many)[of])
            points[mine] = resample(some, points.shape[1])
        else:
            points[mine] = some
        locks[mine] = big + locks.max() + 1

    wound = any(texture.ribbon for texture in sizes)
    if wound:
        points = even_steps(points, cut.points)
    else:
        points = resample(points, cut.points, root_bias=0.30 if cut.over_edge and cut.points > 12 else 0.0)
    # Every head has hairs that will not lie.
    stray = rng("stray")
    astray = stray.random(len(root)) < (0.04 if cut.over_edge else 0.05)
    amount = mixed([area.texture.fray for area in areas]) * min(scale, 1.5) * np.where(astray, 2.5, 1.0)
    points = fray(points, amount * smooth(0.1, 1.5, length), 0.8, stray)
    halo = astray & ~tied & (length > 8.0)
    if halo.any():
        # Some stand off the rest: against the light they are the halo round a head.
        out = unit((points[halo] - skull.middle) * [1.0, 0.15, 1.0])
        t = np.linspace(0.0, 1.0, points.shape[1])[None, :, None]
        points[halo] += out * t * stray.exponential(0.2, (len(out), 1, 1)).clip(0.0, 0.7)
    trim = rng("ends")
    points = shorten(points, 1.0 - mixed([area.texture.ends for area in areas]) * trim.random(len(root)) * ~tied)
    points = lay_out(points, surface, np.minimum(0.03 + 0.1 * trim.random(len(root)), 0.3 * length + 0.01))
    # A fringe ends where it would hang before the eyes. Other hair that would is hair somebody wipes off their face.
    clear = clear_of_face(points, skull)
    fringe = (clear < 1.0) & (np.linalg.norm(np.diff(points, axis=1), axis=2).sum(1) < 14.0)
    points[fringe] = shorten(points[fringe], np.maximum(clear[fringe], 0.05))
    out = Locks(points, normal, root, locks)
    stays = (clear >= 1.0) | fringe
    out = Locks(*(getattr(out, name)[stays] for name in ("points", "normals", "roots", "lock")))
    if knot is not None and cut.tie.bun:
        out = _with_bun(out, knot, cut, skull, rng("bun"))
    if knot is not None:
        out.tie = knot, cut.tie.bun or 0.0
    return out


def _knot(tie: haircut.Tie, skull: Skull, surface: Surface) -> np.ndarray:
    """Where tied hair is held, just off the skin."""
    turn, rise = np.radians(tie.round), np.radians(tie.up)
    way = np.array([[np.sin(turn) * np.cos(rise), np.sin(rise), np.cos(turn) * np.cos(rise)]])
    at = skull.middle + 14.0 * way
    for _ in range(4):  # down onto the skin
        tall, up = surface.above(at)
        at = at - up * tall[:, None]
    return at[0] + up[0] * 0.7


def _tail(guides: np.ndarray, knot: np.ndarray, tie: haircut.Tie, rng: np.random.Generator) -> np.ndarray:
    """Passes guides through the band at ``knot`` and lets what is left of them hang from it."""
    count, per = guides.shape[:2]
    step = np.linalg.norm(guides[:, 1] - guides[:, 0], axis=1)
    away = np.linalg.norm(guides - knot, axis=-1)
    held = np.where((away < 1.4).any(1), (away < 1.4).argmax(1), away.argmin(1))
    turn, wide = rng.uniform(0.0, 2.0 * np.pi, count), np.sqrt(rng.random(count))
    across = np.stack([np.cos(turn) * wide, np.sin(turn) * wide], -1)
    past = (np.arange(per)[None] - held[:, None]) * step[:, None]
    share = smooth(-2.5, 0.4, past)[..., None]
    if tie.bun:  # what is wound up is drawn as the bun
        end = knot + np.concatenate([across * 0.5, np.zeros((count, 1))], 1)[:, None]
        return guides + (end - guides) * share
    after = np.maximum(past, 0.0)
    # Out of the band, over, and down; widest a hand's breadth below it.
    high = max(np.sin(np.radians(tie.up)), 0.0)
    out = (2.6 + 1.6 * high) * (1.0 - np.exp(-after / 1.8))
    rise = (0.5 + 2.2 * high) * np.exp(-(((after - 1.2) / (1.0 + high)) ** 2)) * (after > 0.0)
    fall = np.maximum(after - 1.2 - 1.5 * high, 0.0) - rise
    girth = 0.45 + 1.3 * smooth(0.3, 5.0, after) * (1.0 - 0.5 * smooth(0.45, 1.0, after / tie.tail))
    sway = 0.35 * np.sin(after / 2.9 + rng.uniform(0.0, 0.8, (count, 1))) * smooth(0.5, 4.0, after)
    middle = knot + np.stack([sway, -fall, -out - 0.8 * sway], -1)
    tail = middle + np.stack([across[:, :1] * girth, 0.3 * across[:, 1:] * girth, across[:, 1:] * girth * 0.8], -1)
    return guides + (tail - guides) * share


def _with_bun(hair: Locks, knot: np.ndarray, cut: haircut.Haircut, skull: Skull, rng: np.random.Generator) -> Locks:
    """Adds a bun: a few thick sections wound over each other round a ball, each its own way across it."""
    assert cut.tie is not None
    size, sections, count = cut.tie.bun, 6, int(BUN_STRANDS * cut.tie.bun**2)
    out = unit(knot - skull.middle)
    middle = knot + out * 0.72 * size
    side = unit(np.cross(out, [0.0, 1.0, 0.13]))
    other = np.cross(out, side)
    of = rng.integers(0, sections, count)
    turn = np.pi * (of + 0.5) / sections
    # Each section's plane holds the ball's way out, tilted a little, so they cross near its top as wound hair does.
    along = np.cos(turn)[:, None] * side + np.sin(turn)[:, None] * other
    pole = unit(np.cross(along, out) + 0.35 * np.sin(2.4 * of)[:, None] * out)
    across = rng.uniform(-1.0, 1.0, count)
    lean = 0.42 * across  # radians from the middle of its section
    start = rng.uniform(-np.pi, np.pi, count)
    angle = start[:, None] + np.linspace(0.0, 1.9, cut.points)[None]
    first = unit(np.cross(pole, along))
    ring = np.cos(angle)[..., None] * along[:, None] + np.sin(angle)[..., None] * first[:, None]
    # A section is round: highest along its middle, with a valley to the next one.
    high = size * (0.80 + 0.05 * np.sin(1.7 * of) + 0.17 * np.sqrt(1.0 - across**2)) * rng.uniform(0.97, 1.01, count)
    way = ring * np.cos(lean)[:, None, None] + pole[:, None] * np.sin(lean + 0.10 * np.sin(2.0 * angle.T)).T[..., None]
    points = middle + unit(way) * high[:, None, None]
    points = fray(points, 0.05, 0.8, rng)
    normals = unit(points[:, cut.points // 2] - middle)
    lock = of + hair.lock.max() + 1
    return Locks(
        *(
            np.concatenate(pair)
            for pair in (
                (hair.points, points), (hair.normals, normals),
                (hair.roots, np.broadcast_to(knot, (count, 3))), (hair.lock, lock),
            )
        )
    )  # fmt: skip


def _rows(
    root: np.ndarray, plait: haircut.Plait, skull: Skull, surface: Surface
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Lines over the scalp from the forehead to the nape, (rows, 48, 3), the row of every root, and how far along."""
    off = root - skull.middle
    lean = np.arctan2(off[:, 0], off[:, 1] + 3.0)  # round the axis from the forehead to the back
    wide = plait.across / 9.5
    row = np.round(lean / wide).astype(int)
    lines, numbers = [], []
    at = np.zeros(len(root))
    along = np.arctan2(-off[:, 2], np.hypot(off[:, 0], off[:, 1] + 3.0))
    for number in np.unique(row):
        mine = row == number
        if mine.sum() < 60:
            continue
        # Hair before the ear is not worked into a row that starts behind it.
        there = np.sort(along[mine])
        breaks = np.flatnonzero(np.diff(there) > 0.14)
        runs = [(there[a], there[b - 1]) for a, b in pairwise([0, *(breaks + 1), len(there)])]
        low, high = max(runs, key=lambda run: run[1] - run[0])
        if high - low < 0.3:
            continue
        row[mine & ((along < low) | (along > high))] = 10_000
        mine = row == number
        t = np.linspace(low, high, 48)
        flat = np.array([np.sin(number * wide), np.cos(number * wide)])
        way = np.stack([flat[0] * np.cos(t), flat[1] * np.cos(t), -np.sin(t)], -1)
        line = skull.middle - np.array([0.0, 3.0, 0.0]) + 11.0 * way
        for _ in range(5):
            tall, _ = surface.above(line)
            line = line - way * tall[:, None]
        # Smooth out the ears and other bumps it would catch on.
        for _ in range(6):
            line[1:-1] = 0.5 * line[1:-1] + 0.25 * (line[:-2] + line[2:])
        numbers.append(number)
        lines.append(line)
        at[mine] = (along[mine] - low) / (high - low)
    where = np.full(len(root), -1)
    for index, number in enumerate(numbers):
        where[row == number] = index
    return np.stack(lines), where, at


def _plaited(
    cut: haircut.Haircut,
    area: haircut.Area,
    root: np.ndarray,
    normal: np.ndarray,
    everywhere: dict[str, np.ndarray],
    mine: np.ndarray,
    skull: Skull,
    surface: Surface,
    who: Person,
    what: str,
) -> Locks:
    """Plaits, twists or locs. Their fibres are drawn as short pieces along them, since one strand cannot have points
    for every crossing of a plait down to the shoulder."""
    rng = draws(who.seed, f"scalp/{what}")
    plait = area.plait
    assert plait is not None
    at = {key: value[mine] for key, value in everywhere.items()}
    heights = landmarks(skull)
    given = area.length if isinstance(area.length, dict) else {}
    if plait.rows:
        lines, patch, along = _rows(root, plait, skull, surface)
        steps = np.linalg.norm(np.diff(lines, axis=1), axis=-1).mean(1)
        extra = np.full(len(lines), 0.0 if given else float(area.length))
        ends, tips = lines[:, -1], unit(lines[:, -1] - lines[:, -4])
        if extra.max() > 0.3:
            _, up = surface.above(ends)

            def hang(p: np.ndarray, n: np.ndarray, t: float) -> np.ndarray:
                return tips * (1.0 - t) + np.array([0.0, -1.0, 0.0]) * (0.3 + t)

            tails = walk(
                ends,
                up,
                extra,
                np.full(len(ends), 0.6 * plait.thick),
                surface,
                hang,
                24,
                lift=0.05,
                stiff=0.6,
                weight=0.8,
            )
            lines = np.concatenate([lines, tails[:, 1:]], 1)
        # Lifted by half its thickness: it lies on the scalp.
        tall, up = surface.above(lines)
        lines = lines + up * np.maximum(0.38 * plait.thick - tall, 0.0)[..., None]
        length = np.linalg.norm(np.diff(lines, axis=1), axis=-1).sum(1)
        feed = np.clip(along * (steps * 47.0 / length)[patch], 0.0, 1.0)  # where on its row a root's hair joins
    else:
        chosen = evenly(root, max(int(len(root) / cut.strands / plait.across**2), 8), rng)
        patch = cKDTree(root[chosen]).query(root, workers=-1)[1]
        share = np.zeros((len(chosen), len(cut.areas)))
        share[:, cut.areas.index(area)] = 1.0
        if "to" in given:
            height_to = np.full(len(chosen), heights[given["to"]] - float(given.get("plus", 0.0)))
            length = np.clip(1.25 * (root[chosen, 1] - height_to) + 7.0, 3.0, 70.0)
        else:
            length = haircut.lengths(area, at)[chosen]
        length = length * rng.uniform(0.94, 1.0, len(chosen))
        hold = area.volume * (0.25 + 0.75 * rng.random(len(chosen))) + 0.5 * plait.thick
        combed = _comb(cut, share, parting_line(root[chosen], skull, who), skull, None, who)
        # Combed away from the crown they would leave it bare: about it, each falls its own way, less if it lies flat.
        sway = unit(np.cross(normal[chosen], rng.normal(size=(len(chosen), 3))))
        sway *= (0.3 + 1.3 * area.lift) * smooth(60.0, 78.0, at["up"][chosen])[:, None]

        def comb(p: np.ndarray, n: np.ndarray, t: float) -> np.ndarray:
            return combed(p, n, t) + sway * (1.0 - t)

        lines = walk(
            root[chosen], normal[chosen], length, hold, surface, comb, 48, lift=area.lift, stiff=area.stiff,
            weight=area.weight, stand=area.stand,
        )  # fmt: skip
        if "to" in given:
            lines = shorten(lines, cut_at(lines, height_to))
        lines = shorten(lines, np.maximum(clear_of_face(lines, skull), 0.05))
        lines[:, 1:] = lay_out(lines, surface, 0.5 * plait.thick)[:, 1:]
        length = np.linalg.norm(np.diff(lines, axis=1), axis=-1).sum(1)
        feed = np.zeros(len(root))

    # Pieces along the plaits.
    per = cut.points
    piece = min(plait.turn * per / 7.0, 5.0)
    most = most_strands(cut)
    flat = min(len(root), int(0.4 * most))  # the hair between a plait and the scalp
    room = most - flat
    each = min(26.0 * plait.thick * 3.5 / piece * (2.2 if plait.kind == "loc" else 1.6), room / length.sum())
    of = np.repeat(np.arange(len(lines)), np.maximum((length * each).astype(int), 30))
    long = np.minimum(piece, 0.95 * length[of])
    start = rng.uniform(-0.15 * long, length[of] - 0.8 * long).clip(0.0)
    s = np.minimum(start[:, None] + np.linspace(0.0, 1.0, per)[None] * long[:, None], length[of][:, None])
    middle, side, up = _frame(lines, length, of, s, surface)
    share_ = s / length[of][:, None]
    thick = plait.thick * (1.0 - 0.4 * share_**2) * smooth(-0.8, 1.2, s)
    turn = 2.0 * np.pi * s / plait.turn + rng.uniform(0.0, 2.0 * np.pi, len(lines))[of][:, None]
    spot, far = rng.uniform(0.0, 2.0 * np.pi, len(of)), np.sqrt(rng.uniform(0.35, 1.0, len(of)))
    if plait.kind == "loc":
        bump = 1.0 + 0.10 * np.sin(1.9 * s + 3.0 * of[:, None]) + 0.06 * np.sin(5.3 * s + of[:, None])
        angle = spot[:, None] + 0.5 * turn + 0.5 * np.sin(1.3 * turn + 5.0 * spot[:, None])
        a, b = (0.5 * thick * bump * far[:, None] * f(angle) for f in (np.cos, np.sin))
    else:
        many = 3 if plait.kind == "plait" else 2
        turn = turn + 2.0 * np.pi * rng.integers(0, many, len(of))[:, None] / many
        if many == 3:  # over one, under the next: a flat figure of eight
            a, b, radius = 0.30 * thick * np.sin(turn), 0.17 * thick * np.sin(2.0 * turn), 0.24 * thick
        else:
            a, b, radius = 0.25 * thick * np.cos(turn), 0.25 * thick * np.sin(turn), 0.27 * thick
        angle = spot[:, None] + 0.35 * turn
        a = a + radius * far[:, None] * np.cos(angle)
        b = b + radius * far[:, None] * np.sin(angle)
    points = middle + side * a[..., None] + up * b[..., None]
    points = fray(points, (0.10 if plait.kind == "loc" else 0.03) * rng.exponential(1.0, len(of)), 0.8, rng)
    half = per // 2
    outside = unit(side[:, half] * a[:, half, None] + up[:, half] * (b[:, half, None] + 0.1 * plait.thick))
    base = root[chosen][of] if not plait.rows else lines[of, np.minimum((start / length[of] * 47).astype(int), 47)]
    pieces = Locks(points, outside, base, of)
    runs = [s[:, [0, -1]] / length[of][:, None]]

    # The hair of each patch drawn into its plait.
    some = np.flatnonzero(patch >= 0)
    some = np.sort(rng.permutation(some)[: min(len(some), flat)])
    line = patch[some]
    # Each ends somewhere else inside the plait, or together they would end like a brush.
    reach = 1.4 * plait.across
    reach = np.minimum(reach * rng.uniform(0.7, 2.4, len(some)), 4.5) if not plait.rows else np.full(1, min(2.4, reach))
    s = (feed[some] * length[line])[:, None] + np.linspace(0.0, 1.0, per)[None] * reach[:, None]
    s = np.minimum(s, length[line][:, None])
    runs.append(s[:, [0, -1]] / length[line][:, None])
    middle, side, up = _frame(lines, length, line, s, surface)
    t = np.linspace(0.0, 1.0, per)[None, :, None]
    spin = rng.uniform(0.0, 2.0 * np.pi, len(some))[:, None, None]
    if plait.rows:
        round_it, wide = spin, 0.33 * plait.thick
    else:  # winding into it as it turns, deeper towards the end
        round_it = spin + (0.7 * 2.0 * np.pi * s / plait.turn)[..., None]
        wide = plait.thick * (0.42 - 0.22 * t)
    target = middle + wide * (side * np.cos(round_it) + up * np.sin(round_it))
    points = root[some][:, None] * (1.0 - smooth(0.0, 0.75, t)) + target * smooth(0.0, 0.75, t)
    points = fray(points, 0.04, 0.8, rng)
    if not plait.rows:  # hair that has grown since they were made is short, lies every way and covers the partings
        new = np.flatnonzero(rng.random(len(some)) < 0.4)
        out = normal[some[new]]
        way = unit(np.cross(out, rng.normal(size=(len(new), 3))))
        long = rng.uniform(0.6, 1.6, (len(new), 1, 1)) * t
        points[new] = root[some[new]][:, None] + way[:, None] * long + out[:, None] * 0.12 * np.sin(np.pi * t)
        points[new] = fray(points[new], 0.18, 1.5, rng)
    points = lay_out(points, surface, 0.05)
    drawn = Locks(points, normal[some], root[some], line)
    parts = ("points", "normals", "roots", "lock")
    whole = [np.concatenate([getattr(pieces, name), getattr(drawn, name)]) for name in parts]
    return Locks(*whole, lines, np.concatenate(runs))


def _frame(
    lines: np.ndarray, length: np.ndarray, of: np.ndarray, s: np.ndarray, surface: Surface
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Points ``s`` centimetres along lines ``of``, and there the ways across them: along the skin, and off it."""
    last = lines.shape[1] - 1
    step = np.linalg.norm(np.diff(lines, axis=1), axis=-1)
    along = np.concatenate([np.zeros((len(lines), 1)), np.cumsum(step, 1)], 1) / length[:, None]
    even = np.linspace(0.0, 1.0, last + 1)
    at = np.stack([np.interp(even, row, np.arange(last + 1)) for row in along])  # points evenly spaced along each
    low = np.minimum(at.astype(int), last - 1)
    row = np.arange(len(lines))[:, None]
    lines = lines[row, low] + (lines[row, low + 1] - lines[row, low]) * (at - low)[..., None]
    way = unit(np.gradient(lines, axis=1))
    _, off = surface.above(lines)
    for _ in range(8):  # it turns slowly along a plait
        off[:, 1:-1] = unit(off[:, 1:-1] * 0.5 + 0.25 * (off[:, :-2] + off[:, 2:]))
    side = unit(np.cross(way, off))
    up = np.cross(side, way)
    at = s / length[of][:, None] * last
    low = np.clip(at.astype(int), 0, last - 1)
    share = (at - low)[..., None]
    of = of[:, None]
    middle, side, up = (part[of, low] * (1.0 - share) + part[of, low + 1] * share for part in (lines, side, up))
    return middle, unit(side), unit(up)


def beard_growth(
    p: np.ndarray, skull: Skull, regions: Regions, who: Person, lips: tuple[float, float] = (0.12, 0.02)
) -> np.ndarray:
    """Where a beard of this shape grows, 0 to 1, for points (n, 3). ``lips``: how red the skin may be at its edge."""
    m = skull.marks
    noise = Noise(who.seed + 15)
    ragged = 0.22 * noise(p, 1.1) + 0.16 * noise(p, 4.0)
    round_, _ = skull.angles(p)
    side = np.abs(p[:, 0] - m[51, 0])
    corner = np.abs(m[[48, 54], 0] - m[51, 0]).mean()
    mouth, nose, ear, chin = m[[48, 54], 1].mean(), m[33, 1], m[[0, 16], 1].mean(), m[8, 1]
    jaw = m[[3, 13], 1].mean()
    # The cheek's edge sags from the sideburn to the corner of the mouth.
    cheek = np.interp(round_, [14, 24, 40, 56, 68, 76, 82], [
        mouth + 0.7, mouth + 0.6, mouth + 0.7, mouth + 1.3, nose + 0.6, ear - 0.6, ear + 1.6,
    ])  # fmt: skip
    neck = np.interp(round_, [0, 25, 50, 75, 92], [chin - 1.3, chin - 1.1, chin - 0.5, jaw - 1.4, jaw + 0.8])
    # It thins out up the cheek over two to three centimetres, and keeps a ragged feathered edge up the sideburn too.
    soft = np.maximum(smooth(80.0, 64.0, round_), 0.45 * smooth(66.0, 78.0, round_)) * smooth(8.0, 26.0, round_)
    below = smooth(-0.30 - 0.9 * soft, 0.45 + 1.35 * soft, cheek - p[:, 1] + (1.0 + 1.6 * soft) * ragged)
    above = smooth(-0.5, 0.9, p[:, 1] - neck + 1.5 * ragged)
    before = smooth(93.0, 89.0, round_ + 6.0 * ragged)
    front = p[:, 2] > skull.middle[2] - 1.0  # up to the ear
    # Sideburns cross-fade raggedly into the scalp hair above, or thin out softly by the ear under a shaven head.
    if not haircut.load(who.hair_style).areas:
        top_fade = smooth(ear + 0.3, ear - 2.1, p[:, 1] + 2.2 * ragged)
    else:
        top_fade = smooth(ear + 0.6, ear - 1.6, p[:, 1] + 2.0 * ragged)
    jaws = below * above * before * front * top_fade
    lip = smooth(-0.15, 0.5, nose - 0.40 - 0.22 * side - p[:, 1] + 0.8 * ragged) * smooth(
        corner + 1.1, corner - 0.1, side + 1.2 * ragged
    )
    lip *= p[:, 1] > mouth - 0.3
    lip *= 1.0 - 0.75 * smooth(0.28, 0.08, side) * smooth(nose - 0.9, nose - 0.5, p[:, 1])  # the groove under the nose
    # A goatee narrows to the chin, and its edge is a trimmed one, not a cut.
    wide = corner + 0.35 - 0.55 * smooth(mouth - 1.0, chin, p[:, 1])
    chins = smooth(wide + 0.75, wide - 0.45, side + 2.4 * ragged) * (p[:, 1] < mouth + 0.8) * above * front
    chins *= (0.45 + 0.55 * smooth(wide + 0.2, wide - 1.1, side)) * np.clip(0.95 + 0.5 * noise(p, 1.5, 5.0), 0.3, 1.0)
    grows = {"moustache": lip, "goatee": np.maximum(lip, chins)}.get(who.beard_shape, np.maximum(jaws, lip))
    # Bare beside the tuft under the lip.
    low_lip = m[57]
    bare = np.exp(-(((side - 0.95) / 0.42) ** 2) - ((p[:, 1] - low_lip[1] + 0.45) / 0.38) ** 2)
    grows = grows * (1.0 - 0.85 * bare)
    red = regions.lips(p[:, None])[:, 0]
    grows = grows * smooth(*lips, red) * (p[:, 2] > m[48:60, 2].min() - 14.0)
    # A thin beard is thin on the cheeks first, and in patches.
    cheeks = smooth(corner + 0.8, corner + 2.6, side) * smooth(chin, mouth, p[:, 1])
    patchy = 0.5 + 0.5 * noise(p, 1.3, 9.0)
    return grows * (1.0 - (1.0 - who.beard) * cheeks * (0.35 + 0.65 * patchy)) * (0.15 + 0.85 * who.beard)


def comb_beard(
    root: np.ndarray, normal: np.ndarray, skull: Skull, surface: Surface, who: Person, rng: np.random.Generator
) -> np.ndarray:
    m = skull.marks
    side = root[:, 0] - m[51, 0]
    corner = np.abs(m[[48, 54], 0] - m[51, 0]).mean()
    mouth, chin = m[[48, 54], 1].mean(), m[8, 1]
    round_, _ = skull.angles(root)
    full = min(who.beard_length, 0.12) if who.beard_shape == "stubble" else who.beard_length
    lip = smooth(corner + 0.9, corner + 0.3, np.abs(side)) * smooth(mouth - 0.1, mouth + 0.3, root[:, 1])
    chins = np.exp(-(((np.abs(side)) / 2.6) ** 2)) * smooth(mouth - 0.6, chin, root[:, 1])
    # Trimmed: short up the cheeks and over the lip, longest on the chin.
    length = full * (0.75 + 0.45 * chins) * (1.0 - 0.45 * smooth(50.0, 82.0, round_) * smooth(0.4, 1.5, full))
    length = np.where(lip > 0.5, np.minimum(length, 0.55 + 0.35 * full), length)
    length *= rng.uniform(0.65, 1.05, len(root)) * (1.0 - 0.6 * smooth(chin - 0.1, chin - 1.1, root[:, 1]))
    wander = Noise(who.seed + 16)

    def comb(p: np.ndarray, n: np.ndarray, t: float) -> np.ndarray:
        across = p[:, 0] - m[51, 0]
        over = smooth(corner + 0.9, corner + 0.3, np.abs(across)) * smooth(mouth - 0.3, mouth + 0.2, p[:, 1])
        way = np.stack([0.10 * across, np.full(len(p), -1.0), np.full(len(p), 0.10)], -1)
        # Over the lip it parts under the nose.
        out = np.stack([1.1 * np.tanh(2.2 * across), np.full(len(p), -0.85), np.full(len(p), 0.1)], -1)
        # Under the jaw it grows forwards and down.
        under = smooth(-0.2, -0.8, n[:, 1])[:, None]
        way = way * (1.0 - under) + np.array([0.0, -0.35, 1.0]) * under
        way = way * (1.0 - over)[:, None] + out * over[:, None]
        sway = np.stack([wander(p, 0.9, 3.0), wander(p, 0.9, 23.0), wander(p, 0.9, 43.0)], -1)
        return unit(way) + 0.6 * sway

    count = min(2500, len(root))
    chosen = np.sort(rng.choice(len(root), count, replace=False))
    height = 0.45 * length[chosen] * (0.15 + 0.85 * rng.random(count)) + 0.02
    steps = beard_points(who)
    guides = walk(
        root[chosen], normal[chosen], length[chosen], height, surface, comb, steps,
        lift=0.42, stiff=0.6, weight=0.35 * float(smooth(0.8, 3.0, full)),
    )  # fmt: skip
    points = spread(root, length, guides, length[chosen])
    # Beard hair is coarse and bent; no two lie quite alike.
    tilt = rng.normal(0.0, 0.16, (len(root), 1, 3)) * length[:, None, None]
    points = points + tilt * np.linspace(0.0, 1.0, points.shape[1])[None, :, None]
    if full > 0.6:
        points, _ = gather(points, 0.45, 0.45 * rng.uniform(0.3, 1.4, len(root)), 0.2, rng)
    points = fray(points, 0.13 * length, 0.9, rng)
    kink = haircut.load(who.hair_style).kink if full > 0.3 else 0.0
    if kink:
        tight = kink * np.minimum(0.16, 0.22 * length) * rng.lognormal(0.0, 0.2, len(root))
        phase, turn = rng.uniform(0.0, 2.0 * np.pi, len(root)), rng.choice([-1.0, 1.0], len(root))
        points = curl(points, tight, rng.uniform(0.6, 0.9, len(root)), phase, turn)
    return resample(lay_out(points, surface, 0.01), steps)


def beard_points(who: Person) -> int:
    """Points a strand of a beard this long needs."""
    if who.beard_shape == "stubble" or who.beard_length <= 0.2:
        return 3
    return 6 if who.beard_length <= 0.8 else 9
