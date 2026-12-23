"""Combs strands: where hair ends on a head, and how a haircut lies on it.

A few thousand guide hairs are walked over the head one step at a time, following the way the hair is combed, held off
the skin by the hair under them and pulled down by their weight. Every strand is then a mix of the guides around it,
drawn together into locks, curled and cut. Kit space, centimetres.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from itertools import pairwise

import numpy as np
from person import Person
from scipy.spatial import cKDTree
from skin_maps import Noise, Regions, smooth

# The edge of the hair seen from inside the skull: degrees round from the nose, degrees up. Forehead, temple, the point
# before the ear, sideburn (sloping organically down toward the ear, never a straight horizontal bar), round the ear,
# nape. A mirror image serves the other side.
EDGE = np.array([
    (0, 28.0), (7, 28.0), (14, 28.0), (27, 28.5), (37, 30.0), (45, 28.5), (51, 24.0), (56, 18.0), (61, 12.0),
    (69, 6.0), (76, 0.0), (79, -6.0), (82, -14.0), (86, -19.0), (90, -22.0), (93, -13.0), (101, -10.0), (111, -13.0),
    (116, -25.0), (119, -38.0), (132, -45.0), (150, -45.0), (168, -42.0), (180, -43.0),
], float)  # fmt: skip
# The same points on a head that has lost all it can: a wreath above the ears.
WREATH = np.array([
    (0, 92.0), (10, 92.0), (20, 92.0), (40, 92.0), (60, 90.0), (68, 72.0), (72, 45.0), (74, 30.0), (76, 20.0),
    (78, 10.0), (79, 2.0), (81, -6.0), (83, -14.0), (86, -19.0), (90, -22.0), (93, -13.0), (101, -10.0), (111, -13.0),
    (116, -25.0), (119, -38.0), (132, -45.0), (150, -45.0), (168, -42.0), (180, -43.0),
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


def scalp_density(p: np.ndarray, skull: Skull, who: Person) -> np.ndarray:
    """Strands per square centimetre for scalp hair: denser along a parting so roots sit under a millimetre apart."""
    base = CUTS[who.hair_style].per_cm2
    out = np.full(len(p), base, np.float32)
    if who.hair_style not in ("short", "long") or not len(p):
        return out
    part = skull.middle[0] + 5.0 * who.parting
    band = (np.abs(p[:, 0] - part) < 2.2) & (p[:, 2] > skull.whorl[2] - 2.0)
    if not band.any():
        return out
    q = p[band]
    ahead = smooth(skull.whorl[2] - 1.5, skull.whorl[2] + 2.5, q[:, 2])
    across = np.abs(parting_line(q, skull, who))
    # Near real follicle spacing (~260/cm^2) right along the parting, fading back to the style's base within 1.35 cm.
    boost = (260.0 / base - 1.0) * smooth(1.35, 0.20, across) * ahead
    out[band] = (base * (1.0 + boost)).astype(np.float32)
    return out


def growth(p: np.ndarray, skull: Skull, who: Person) -> np.ndarray:
    """0 bare to 1 as dense as hair gets, for points (n, 3)."""
    inside = hairline(p, skull, who)
    round_, up = skull.angles(p)
    noise = Noise(who.seed + 12)
    rough = 0.4 if who.hair_style in ("long", "tied") else 1.0  # combed over its own edge, it hides it
    soft = 0.55 + (0.35 + 0.40 * rough) * smooth(100.0, 60.0, round_)
    nape = smooth(100.0, 122.0, round_)  # clippers leave no line there
    front = smooth(85.0, 60.0, round_) * rough
    sideburn = smooth(70.0, 80.0, round_) * smooth(98.0, 91.0, round_) * smooth(6.0, -6.0, up)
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
    fade = smooth(-6.0, -24.0, up)
    into_beard = who.beard if who.beard_shape in ("full", "stubble") else 0.0
    dense *= 1.0 - sideburn * (0.45 * fade + 0.30 * into_beard * smooth(-8.0, -20.0, up))
    # The crown thins with the temples.
    away = np.linalg.norm(p - skull.whorl, axis=-1)
    bald = 0.97 * smooth(0.45, 0.95, who.receding) * smooth(7.5, 2.0, away + 1.2 * noise(p, 0.5))
    bald = np.maximum(bald, smooth(0.6, 1.0, who.receding) * smooth(38.0, 58.0, up + 5.0 * noise(p, 0.5)))
    thin = 1.0 - 0.35 * smooth(0.3, 0.9, who.receding) * smooth(25.0, 55.0, up)
    return dense * (1.0 - bald) * thin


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
    stiff: float,
    weight: float,
) -> np.ndarray:
    """Guide hairs, (n, steps + 1, 3). ``height``: how far off the skin the hair under each holds it; ``comb`` gives the
    way at a point; ``lift`` 0 leaves the skin flat, 1 upright; ``stiff`` keeps its direction; ``weight`` pulls down.
    """
    lift_ = np.asarray(lift)
    if lift_.ndim == 1:
        lift_ = lift_[:, None]
    way = comb(root, normal, 0.0)
    way = unit(unit(way - normal * (way * normal).sum(-1, keepdims=True)) * (1.0 - lift_) + normal * lift_)
    p = root.copy()
    out = [p]
    step = (length / steps)[:, None]
    for i in range(1, steps + 1):
        t = i / steps
        tall, up = surface.above(p)
        want = comb(p, up, t)
        want = unit(want - up * (want * up).sum(-1, keepdims=True))
        hold = height * smooth(0.0, 1.2, step[:, 0] * i)
        # Held up by what lies under it, and let down onto it; clear of the head it only falls.
        off = np.clip((hold - tall) / np.maximum(3.0 * step[:, 0], 0.25), -0.7, 1.0)
        free = smooth(1.0, 2.5, tall - hold)
        want = want * (1.0 - free)[:, None] + up * (off * (1.0 - free))[:, None]
        want = want + np.array([0.0, -1.0, 0.0]) * (weight * t + free)[:, None]
        way = unit(way * stiff + unit(want) * (1.0 - stiff))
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


def spread(root: np.ndarray, length: np.ndarray, guides: np.ndarray, reach: np.ndarray) -> np.ndarray:
    """Strands between guides: each mixes the three nearest that go its way, so a parting stays open. ``reach``: the
    guides' own lengths."""
    away, index = cKDTree(guides[:, 0]).query(root, k=4, workers=-1)
    offset = guides - guides[:, :1]
    way = unit(offset[:, guides.shape[1] // 3])
    share = 1.0 / (away + 0.05) ** 2
    share *= np.clip((way[index] * way[index[:, :1]]).sum(-1), 0.0, 1.0) ** 3
    share /= share.sum(1, keepdims=True)
    share = share * (length[:, None] / reach[index])
    return root[:, None] + np.einsum("nk,nkpx->npx", share, offset[index])


def gather(
    points: np.ndarray, size: float, pull: np.ndarray | float, late: float, rng: np.random.Generator
) -> tuple[np.ndarray, np.ndarray]:
    """Draws strands into locks about ``size`` across: by ``pull`` at the tips, from ``late`` along on. Also returns
    each strand's lock."""
    root = points[:, 0]
    area = len(root) / 70.0  # hair stands at about this many a square centimetre here
    count = int(np.clip(area / size**2, 8, len(root) // 3))
    centres = rng.choice(len(root), count, replace=False)
    lock = cKDTree(root[centres]).query(root + rng.normal(0.0, 0.18 * size, root.shape), workers=-1)[1]
    middle = points[centres][lock]
    t = np.linspace(0.0, 1.0, points.shape[1])
    # Only sideways, so a lock does not end in one point.
    share = np.asarray(pull).reshape(-1, 1) * smooth(late, 1.0, t)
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


@dataclass(frozen=True)
class Cut:
    """A haircut. Lengths in centimetres."""

    top: float
    sides: float
    per_cm2: float  # strands
    points: int
    lift: float  # how upright hair leaves the skin
    volume: float  # how far off the skin the outer hair lies
    stiff: float = 0.6
    weight: float = 0.0
    lock: float = 0.9
    pull: float = 0.5
    fray: float = 0.12
    curl: tuple[float, float] | None = None  # radius and pitch of the curls


CUTS = {
    "buzz": Cut(0.6, 0.45, 95.0, 4, 0.55, 0.3, lock=0.5, pull=0.1, fray=0.03),
    "crop": Cut(2.8, 1.6, 92.0, 6, 0.45, 0.9, lock=0.7, pull=0.55, fray=0.12),
    "short": Cut(5.8, 2.8, 90.0, 8, 0.65, 2.1, 0.6, 0.1, lock=1.0, pull=0.55, fray=0.18),
    "swept": Cut(4.6, 1.5, 102.0, 8, 0.65, 2.0, 0.45, 0.0, lock=0.5, pull=0.6, fray=0.30),  # brushed up and back
    "long": Cut(24.0, 21.0, 58.0, 18, 0.45, 1.5, 0.55, 0.9, 1.6, 0.6, 0.18, (0.40, 8.0)),
    "tied": Cut(16.0, 16.0, 56.0, 18, 0.05, 0.5, 0.35, lock=0.9, pull=0.25, fray=0.18),  # the tail's length
    "curly": Cut(7.0, 4.5, 54.0, 20, 0.65, 2.2, 0.65, 0.25, 0.9, 0.85, 0.10, (0.45, 2.7)),
    "coily": Cut(3.2, 2.1, 66.0, 16, 0.9, 2.2, 0.8, 0.0, 0.4, 0.15, 0.10, (0.16, 0.8)),
}


def comb_scalp(
    root: np.ndarray, normal: np.ndarray, skull: Skull, surface: Surface, who: Person, rng: np.random.Generator
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """The strands of a haircut on these roots: points, which lock each is in, and how deep it lies (1 on top)."""
    cut = CUTS[who.hair_style]
    round_, up = skull.angles(root)
    scale = who.hair_length / cut.top if who.hair_length else 1.0
    # The top reaches from the forehead to the crown and as far down the sides as the skull is flat.
    lean = np.degrees(np.arctan2(np.abs(root[:, 0] - skull.middle[0]), root[:, 1] - skull.middle[1]))
    top = smooth(68.0, 24.0, lean) * smooth(12.0, 55.0, up + 40.0 * smooth(90.0, 50.0, round_))
    long = who.hair_style in ("long", "tied")
    length = scale * (cut.sides + (cut.top - cut.sides) * top)
    length *= 1.0 + (0.08 if long else 0.24) * Noise(who.seed + 18)(root, 1.4)
    if who.hair_style == "tied":
        knot = _knot(skull, surface)
        length += 1.12 * np.linalg.norm(root - knot, axis=1) + 0.8
    edge = hairline(root, skull, who)
    if not long:
        # Clippered shorter towards the ears and the nape; young, short hair at the edge.
        low = smooth(8.0, -40.0, up)
        length *= 1.0 - (0.25 if cut.curl else 0.7) * low
        # The neck's last centimetres are clipped to nothing, so no fringe hangs over the edge.
        length *= 1.0 - 0.85 * smooth(100.0, 122.0, round_) * smooth(4.5, 0.3, edge)
        length = np.maximum(length, 0.25)
    length *= 0.45 + 0.55 * smooth(-0.1, 1.1 if long else 0.9, edge)

    ears = skull.middle[2] + 2.0
    side_of = np.random.default_rng(who.seed + 13).choice([-1.0, 1.0])  # the way the whorl turns
    whorl = skull.whorl + np.array([1.2 * side_of, 0.0, 0.0])
    wander = Noise(who.seed + 14)
    parted = who.hair_style in ("short", "long")

    def comb(p: np.ndarray, n: np.ndarray, t: float) -> np.ndarray:
        """Which way the hair is combed at a point."""
        away = p - whorl
        spin = np.cross(np.array([0.0, 1.0, 0.0]), away) * side_of
        far = np.linalg.norm(away, axis=-1)[:, None]
        # Round the whorl hair turns, and falls over its middle rather than leaving it bare.
        round_whorl = (away + 0.8 * spin * smooth(6.0, 1.0, far) + np.array([1.6 * side_of, 0.0, -1.6])) / (far + 1.5)
        down = np.array([0.0, -1.0, 0.0])
        if who.hair_style == "tied":
            return unit(knot - p)
        way = round_whorl + down * 0.8 * smooth(0.95, 0.3, n[:, 1])[:, None]
        if who.hair_style == "swept":
            # Over the whorl too: hair that fans out from it leaves a crater there.
            front = smooth(whorl[2] - 3.5, whorl[2] + 1.0, p[:, 2]) * smooth(0.0, 0.5, n[:, 1] + 0.35 * n[:, 2])
            brushed = np.stack([0.10 * np.tanh(0.25 * root_side), np.full(len(p), 0.45), np.full(len(p), -1.0)], -1)
            way = way * (1.0 - front)[:, None] + unit(brushed) * front[:, None]
        if parted:
            # A hair stays on the side it grew on, but beside the parting it arches up and flows partly along the seam
            # before sweeping sideways so only a real 1 to 2 mm strip of scalp shows from above.
            near_part = smooth(1.6, 0.0, np.abs(root_side))
            splay = float(smooth(0.0, 0.18 if long else 0.28, np.array(t)))
            side_push = (0.18 + 0.82 * splay) * near_part + (1.0 - near_part)
            across = (np.where(root_side > 0.0, 1.0, -1.0) if long else np.tanh(0.8 * root_side)) * side_push
            ahead = smooth(whorl[2] + 0.5, whorl[2] + 4.0, p[:, 2])
            front = smooth(ears + 2.0, ears + 6.0, p[:, 2])
            back = -0.5 - 0.6 * front if long else 0.25 - 1.1 * front
            back = back - 0.45 * near_part * (1.0 - splay)
            aside = np.stack([across, np.full(len(p), -0.2), back], -1)
            # Over the forehead it is brushed up and back, not down.
            brushed = front * smooth(6.0, 3.0, np.abs(p[:, 0] - skull.middle[0]))
            aside += down * (1.6 * smooth(0.9, 0.3, n[:, 1]) * (1.0 - brushed))[:, None]
            way = way * (1.0 - ahead)[:, None] + unit(aside) * ahead[:, None]
        sway = np.stack([wander(p, 0.45, 3.0), wander(p, 0.45, 23.0), wander(p, 0.45, 43.0)], -1)
        if who.hair_style == "long":
            # Over the shoulders it goes to the front or the back of them, not out along them.
            low = smooth(skull.marks[8, 1] + 1.0, skull.marks[8, 1] - 3.0, p[:, 1])[:, None]
            past = np.where(round_[chosen] < 85.0, 1.0, -1.0)
            hang = np.stack([-0.10 * (p[:, 0] - skull.middle[0]), np.full(len(p), -1.0), 0.3 * past], -1)
            way = unit(way) * (1.0 - low) + hang * low
        return unit(way) + (0.25 if long else 0.40) * sway

    # Guides.
    count = min(4000 if parted else 3500, len(root))
    chosen = np.sort(rng.choice(len(root), count, replace=False))
    layer = rng.random(count) ** 0.8
    volume = cut.volume * min(scale, 1.6) ** 0.7
    height = volume * (0.12 + 0.88 * layer) * (0.35 + 0.65 * np.maximum(top[chosen], 0.5 if long or cut.curl else 0.0))
    height = np.minimum(height, 0.75 * length[chosen])
    # Nobody parts their hair with a ruler: the line wanders, and hairs right beside it cross a millimetre either way.
    all_side = parting_line(root, skull, who)
    root_side = all_side[chosen] + rng.normal(0.0, 0.14 if parted else 0.28, count)
    lift: np.ndarray | float = cut.lift
    if parted:
        ahead_root = smooth(whorl[2] - 0.5, whorl[2] + 3.0, root[chosen, 2])
        lift = np.minimum(cut.lift + 0.22 * smooth(1.4, 0.0, np.abs(all_side[chosen])) * ahead_root, 0.85)
    guides = walk(
        root[chosen], normal[chosen], length[chosen], height, surface, comb, 2 * cut.points,
        lift=lift, stiff=cut.stiff, weight=cut.weight,
    )  # fmt: skip
    if who.hair_style == "tied":
        guides = _tail(guides, knot, rng)
    # The first hairs over the forehead and the temples are short, each its own length, and lie as they like.
    young = np.zeros(len(root)) if long else smooth(1.9, 0.1, edge) * smooth(100.0, 80.0, round_)
    sideburn = smooth(70.0, 80.0, round_) * smooth(98.0, 91.0, round_) * smooth(4.0, -8.0, up)
    length *= 1.0 - young * rng.uniform(0.15, 0.75, len(root))
    if not long:
        length *= 1.0 - 0.45 * sideburn * smooth(-2.0, -20.0, up)
    length = np.minimum(length, 0.5 + 0.9 * rng.random(len(root)) + 60.0 * (1.0 - young) ** 2)
    points = spread(root, length, guides, length[chosen])
    points = root[:, None] + turn_about(points - root[:, None], normal, young * rng.normal(0.0, 0.75, len(root)))
    clipped = np.zeros(len(root)) if long else smooth(3.0, 0.5, edge) * smooth(100.0, 122.0, round_)
    clipped = np.maximum(clipped, 0.75 * sideburn)
    near_part_all = (
        smooth(1.4, 0.1, np.abs(all_side)) * smooth(whorl[2] - 0.5, whorl[2] + 3.0, root[:, 2])
        if parted
        else np.zeros(len(root))
    )
    alone = 1.0 - 0.85 * np.maximum(young, clipped)  # nor do they clump into teeth
    # Wide locks must not yank strands right beside a parting away from the seam.
    points, big = gather(points, cut.lock * 1.8, cut.pull * 0.6 * alone * (1.0 - 0.65 * near_part_all), 0.1, rng)
    pull = cut.pull * rng.uniform(0.5, 1.4, len(root)).clip(0, 1) * alone * (1.0 - 0.35 * near_part_all)
    points, lock = gather(points, cut.lock * 0.45, pull, 0.15, rng)
    if long:  # locks part again into wisps of a few hairs
        points, _ = gather(points, 0.22, 0.45 * rng.uniform(0.0, 1.0, len(root)), 0.1, rng)
    points = resample(points, cut.points, root_bias=0.30 if who.hair_style == "long" else 0.0)
    if cut.curl:
        if long:  # waves run through whole locks
            lock = big
        locks = lock.max() + 1
        radius = cut.curl[0] * rng.lognormal(0.0, 0.18, locks)[lock] * rng.lognormal(0.0, 0.12, len(root))
        pitch = cut.curl[1] * rng.lognormal(0.0, 0.14, locks)[lock]
        phase = rng.uniform(0.0, 2.0 * np.pi, locks)[lock] + rng.normal(
            0.0, 0.35 if who.hair_style == "coily" else 0.2, len(root)
        )
        points = curl(points, radius, pitch, phase, rng.choice([-1.0, 1.0], locks)[lock])
    # Every head has hairs that will not lie.
    astray = rng.random(len(root)) < (0.07 if long else 0.05)
    points = fray(points, cut.fray * min(scale, 1.5) * np.where(astray, 2.5, 1.0), 0.8, rng)
    if long:
        # Some stand off the rest: against the light they are the halo round a head.
        out = unit((points[astray] - skull.middle) * [1.0, 0.15, 1.0])
        t = np.linspace(0.0, 1.0, points.shape[1])[None, :, None]
        points[astray] += out * t * rng.exponential(0.55, (len(out), 1, 1)).clip(0.0, 2.2)
    points = lay_out(points, surface, 0.03 + 0.1 * rng.random(len(root)))
    cutoff = rng.uniform(0.72, 1.0, len(root))[:, None, None]
    points = points[:, :1] + (points - points[:, :1]) * (cutoff if not long else 1.0)
    tall = surface.above(points[:, cut.points // 2])[0]
    return points, big, smooth(0.0, 0.8 * volume, tall)


def _knot(skull: Skull, surface: Surface) -> np.ndarray:
    """Where tied hair is held: on the back of the head, a little above the ears."""
    at = np.array([[skull.middle[0], skull.middle[1] + 2.5, skull.middle[2] - 16.0]])
    for _ in range(3):  # down onto the skin
        tall, up = surface.above(at)
        at = at - up * tall[:, None]
    return at[0] + up[0] * 0.7


def _tail(guides: np.ndarray, knot: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    """Passes guides through the band at ``knot`` and lets what is left of them hang from it."""
    count, per = guides.shape[:2]
    step = np.linalg.norm(guides[:, 1] - guides[:, 0], axis=1)
    away = np.linalg.norm(guides - knot, axis=-1)
    held = np.where((away < 1.4).any(1), (away < 1.4).argmax(1), away.argmin(1))
    turn, wide = rng.uniform(0.0, 2.0 * np.pi, count), np.sqrt(rng.random(count))
    across = np.stack([np.cos(turn) * wide, np.sin(turn) * wide], -1)
    past = (np.arange(per)[None] - held[:, None]) * step[:, None]
    after = np.maximum(past, 0.0)
    # Out of the band, over, and down; widest a hand's breadth below it.
    out = 2.6 * (1.0 - np.exp(-after / 1.8))
    fall = np.maximum(after - 1.2, 0.0) - 0.5 * np.exp(-(((after - 1.2) / 1.0) ** 2)) * (after > 0.0)
    girth = 0.45 + 1.3 * smooth(0.3, 5.0, after) * (1.0 - 0.5 * smooth(7.0, 16.0, after))
    sway = 0.35 * np.sin(after / 2.9 + rng.uniform(0.0, 0.8, (count, 1))) * smooth(0.5, 4.0, after)
    middle = knot + np.stack([sway, -fall, -out - 0.8 * sway], -1)
    tail = middle + np.stack([across[:, :1] * girth, 0.3 * across[:, 1:] * girth, across[:, 1:] * girth * 0.8], -1)
    share = smooth(-2.5, 0.4, past)[..., None]
    return guides + (tail - guides) * share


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
        mouth + 0.7, mouth + 0.6, mouth + 0.7, mouth + 1.4, nose + 0.9, ear - 0.1, ear + 2.0,
    ])  # fmt: skip
    neck = np.interp(round_, [0, 25, 50, 75, 92], [chin - 1.3, chin - 1.1, chin - 0.5, jaw - 1.4, jaw + 0.8])
    # It thins out up the cheek over two to three centimetres, and keeps a ragged feathered edge up the sideburn too.
    soft = np.maximum(smooth(80.0, 64.0, round_), 0.45 * smooth(66.0, 78.0, round_)) * smooth(8.0, 26.0, round_)
    below = smooth(-0.30 - 0.9 * soft, 0.45 + 1.35 * soft, cheek - p[:, 1] + (1.0 + 1.6 * soft) * ragged)
    above = smooth(-0.5, 0.9, p[:, 1] - neck + 1.5 * ragged)
    before = smooth(93.0, 86.0, round_ + 6.0 * ragged)
    front = p[:, 2] > skull.middle[2] + 1.0
    # Sideburns cross-fade raggedly into the scalp hair above, or thin out softly by the ear under a shaven head.
    if who.hair_style == "bald":
        top_fade = smooth(ear + 0.3, ear - 2.1, p[:, 1] + 2.2 * ragged)
    else:
        top_fade = smooth(ear + 2.1, ear - 0.7, p[:, 1] + 2.0 * ragged)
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
    kink = {"coily": 1.0, "curly": 0.6}.get(who.hair_style, 0.0) if full > 0.3 else 0.0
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
