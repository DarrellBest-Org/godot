"""What skin does at a joint that bends, which blended bones do not: a limb keeps its thickness, folds meet and do not
pass through each other, and the bones under the skin come forward.

Godot's skinning puts a vertex between the places that two bones want it at. Far from both, the straight way between
them cuts the corner, and the joint gets thin. Here a vertex goes along the arc instead. The difference is a blend
shape; the engine's `PoseDriver3D` shows it as the bone turns.
"""

from __future__ import annotations

from dataclasses import dataclass, replace

import chest
import numpy as np
from scipy.interpolate import LinearNDInterpolator, RegularGridInterpolator
from scipy.ndimage import gaussian_filter1d
from scipy.sparse import coo_matrix, csr_matrix
from scipy.spatial import cKDTree
from scipy.spatial.transform import Rotation


@dataclass(frozen=True)
class Bend:
    """One pose of a left bone: turned by ``angle`` degrees around an axis of the skeleton's space."""

    name: str
    bone: str
    axis: tuple[float, float, float]
    angle: float
    hinge: bool = False  # turn around a line across the bone, the nearest one to ``axis``
    wide: float = 0.0  # over how many centimetres the skin shares the turn, more than the bones' weights say
    tight: float = 1.0  # how many times shorter the stretch of skin is that shares the turn
    broad: float = 5.0  # cm to each side
    # How far out a flat front lies, in limb thicknesses; less than 1, as the kneecap sinks in. 0 for none.
    face: float = 0.0
    shin: bool = False  # the front of the lower part runs on straight to the end of the bend, where it makes a corner
    taut: bool = False  # the skin on the outside is stretched straight between both parts, as under a raised arm
    roof: float = 0.0  # the top turns on the shoulder blade's roof, and the muscle there rises by so many centimetres
    eased: float = 0.0  # over how many centimetres loose skin inside the bend rounds the notch there
    crease: bool = False  # leave the inside as skinning puts it: both parts run into each other along one clean line
    level: bool = False  # both parts run on straight to the corner on the outside, without the step a straight limb has
    thin: float = 1.0  # how thick the limb is against a knee, for how far around it the crease reaches
    draws: float = 0.0  # up to so many cm above the hinge its bend pulls the muscles long at the front; 0 for not
    flat: float = 0.0  # how much of their roundness they lose at a right angle, 1 for all
    band: float = 0.0  # how far the outside is drawn to a straight line at a right angle, 1 for wholly
    rows: float = 0.0  # how many cm lie between the two rows of small bones that a wrist bends over; 0 for a hinge
    settles: float = 0.0  # so many cm below the joint the outside of the lower part has its own shape again
    # The parts run on straight to one crease inside the bend, and from there the palm rises no steeper than this: the
    # heel of the hand gives way, or it would lie on the forearm. 0 for no such thing.
    heel: float = 0.0
    reach: float = 0.0  # up to how many centimetres from the joint both parts can touch; 0 if they do not
    gives: float = 1.0  # how many centimetres flesh is pressed in at most; what is deeper lies inside the other part


@dataclass
class Joint:
    """A bend on this body."""

    centre: np.ndarray
    turn: np.ndarray  # axis times angle
    share: np.ndarray  # of the turn, as the bones give it to each vertex
    even: np.ndarray  # the same, spread over more skin
    down: np.ndarray  # along the bone at rest


def links(points: np.ndarray, triangles: np.ndarray) -> csr_matrix:
    """Each vertex's mean over its neighbours and itself."""
    a, b, c = triangles.T
    i, j = np.concatenate([a, b, c, b, c, a]), np.concatenate([b, c, a, a, b, c])
    near = coo_matrix((np.ones(len(i)), (i, j)), [len(points)] * 2).tocsr()
    near.data[:] = 1.0 / np.maximum(
        np.linalg.norm(points[np.repeat(np.arange(len(points)), np.diff(near.indptr))] - points[near.indices], axis=1),
        1e-5,
    )
    rows = np.maximum(np.asarray(near.sum(1)).ravel(), 1e-12)
    return coo_matrix((1.0 / rows, (range(len(rows)),) * 2)).tocsr() @ near


def spread(values: np.ndarray, near: csr_matrix, points: np.ndarray, wide: float) -> np.ndarray:
    """``values`` blurred over about ``wide`` metres of skin."""
    if wide <= 0.0:
        return values
    rows = np.repeat(np.arange(len(points)), np.diff(near.indptr))
    edge = np.sqrt(np.mean(np.sum((points[rows] - points[near.indices]) ** 2, 1)))
    for _ in range(int(np.ceil(2.0 * (wide / edge) ** 2))):
        values = 0.5 * (values + near @ values)
    return values


def arc(points: np.ndarray, at: Joint, share: np.ndarray) -> np.ndarray:
    return Rotation.from_rotvec(share[:, None] * at.turn).apply(points - at.centre) + at.centre


def straight(points: np.ndarray, at: Joint) -> np.ndarray:
    """Where the engine's skinning puts the points."""
    return points + at.share[:, None] * (Rotation.from_rotvec(at.turn).apply(points - at.centre) + at.centre - points)


def joint(bend: Bend, points: np.ndarray, share: np.ndarray, rest: np.ndarray, near: csr_matrix) -> Joint:
    """``share`` is the weight of the bone and of all below it, ``rest`` the bone's place (4 x 4)."""
    axis = np.array(bend.axis, float)
    if bend.hinge:
        axis -= rest[:3, 1] * (rest[:3, 1] @ axis)
    turn = np.radians(bend.angle) * axis / np.linalg.norm(axis)
    even = np.clip(spread(share, near, points, 0.01 * bend.wide), 0.0, 1.0)
    if bend.tight > 1.0:
        even = _step(0.5 - 0.5 / bend.tight, 0.5 + 0.5 / bend.tight, even)
    return Joint(rest[:3, 3], turn, share, even, rest[:3, 1])


def _step(low: float, high: float, x: np.ndarray) -> np.ndarray:
    t = np.clip((x - low) / (high - low), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def _directions(at: Joint) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """The joint's axis; the way out of the bend, halfway between its parts; and across that, towards the upper part."""
    axis = at.turn / np.linalg.norm(at.turn)
    down = at.down - axis * (at.down @ axis)
    down /= np.linalg.norm(down)
    after = Rotation.from_rotvec(at.turn).apply(down)
    out, across = down - after, -down - after
    return axis, out / np.linalg.norm(out), across / np.linalg.norm(across)


def front(points: np.ndarray, at: Joint, bend: Bend) -> np.ndarray:
    """A flat face across the outside of the bend with a soft corner to each part, where an arc is round like a ball."""
    axis, out, across = _directions(at)
    off = points - at.centre
    flat = off - (off @ axis)[:, None] * axis
    angle = np.arctan2(flat @ across, flat @ out)
    half = 0.5 * np.linalg.norm(at.turn)
    # Along each direction, the nearest of three planes: the two parts' own fronts, drawn on, and the face.
    planes = np.stack([np.cos(angle - half), np.cos(angle + half), np.cos(angle) / bend.face])
    far = np.sum(np.clip(planes, 0.01, None) ** 12, 0) ** (-1.0 / 12.0)
    level = np.sum(np.clip([1.0, np.cos(2.0 * half), np.cos(half) / bend.face], 0.01, None) ** 12) ** (-1.0 / 12.0)
    more = np.where(np.abs(angle) < half, far / level - 1.0, 0.0)
    beside = np.exp(-(((off @ axis) / (0.01 * bend.broad)) ** 4))
    return points + (more * beside)[:, None] * flat


def drawn(points: np.ndarray, posed: np.ndarray, at: Joint, bend: Bend) -> np.ndarray:
    """The part above a bent hinge as its muscles leave it. Bending a knee pulls those at the front long, and the band
    down the outside tight: they lie flatter. Those at the back shorten and grow thicker, by half of what the front
    gives up: where a knee bends the hip mostly does too, and that pulls the same muscles long again. The limb stays
    about as big around; scans of bending knees find hardly any change of girth 15 cm above the kneecap."""
    up = -at.down / np.linalg.norm(at.down)
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(_directions(at)[1])
    ahead -= up * (ahead @ up)
    ahead /= np.linalg.norm(ahead)
    aside = np.cross(up, ahead)
    off, long = posed - at.centre, 0.01 * bend.draws
    high, x, y = off @ up, off @ ahead, off @ aside
    far, way = np.hypot(x, y), np.arctan2(y, x)
    # The other leg is on the far side of the body's middle.
    here = (at.even < 0.5) & (high > -0.02) & (high < long + 0.03) & (far < 0.16) & (points[:, 0] * at.centre[0] >= 0.0)
    steps, ways = np.arange(0.0, long + 1e-6, 0.01), np.radians(np.arange(-180.0, 181.0, 10.0))
    around = np.concatenate([way[here] + k * 2.0 * np.pi for k in (-1, 0, 1)])
    out = LinearNDInterpolator(np.c_[np.tile(high[here], 3) * 10.0, around], np.tile(far[here], 3))(
        *np.meshgrid(steps * 10.0, ways, indexing="ij")
    )
    got = ~np.isnan(out).any(axis=1)
    out = np.stack([np.interp(steps, steps[got], column[got]) for column in out.T], axis=1)

    def beyond(low: float) -> np.ndarray:
        """How far the skin lies outside a straight line that starts ``low`` metres above the hinge."""
        first = int(np.argmin(np.abs(steps - low)))
        part = np.clip((steps - steps[first]) / (steps[-1] - steps[first]), 0.0, 1.0)[:, None]
        line = out[first] + part * (out[-1] - out[first])
        ends = _step(low, low + 0.06, steps) * _step(long, long - 0.07, steps)
        return (out - line) * ends[:, None]

    ahead_of = _step(np.radians(130.0), np.radians(70.0), np.abs(ways))
    # The band runs from the hip to the shin, and behind it the tendon of the outer hamstring, which stands out like a
    # cord when the knee is bent: straight over the hollow above the knee as well as over the muscle.
    outer = np.radians(110.0) * (np.sign(aside[0] * at.centre[0]) or 1.0)
    band = bend.band * np.exp(-(((ways - outer) / np.radians(45.0)) ** 2))
    less = bend.flat * np.maximum(beyond(0.05), 0.0) * ahead_of * (1.0 - band)  # 5 cm: above the kneecap
    less += band * np.clip(beyond(0.0), -0.015, 0.015)
    less *= _step(0.0, np.radians(90.0), np.linalg.norm(at.turn))
    behind = (1.0 - ahead_of) * (1.0 - band)
    more = (out * less)[:, :-1].sum(1) / np.maximum((out * behind)[:, :-1].sum(1), 1e-9)
    more = 0.5 * more[:, None] * behind - less
    more = gaussian_filter1d(gaussian_filter1d(more, 1.0, axis=0, mode="nearest"), 1.0, axis=1, mode="wrap")
    adds = np.zeros(len(points))
    adds[here] = RegularGridInterpolator((steps, ways), more, bounds_error=False, fill_value=0.0)(
        np.c_[high[here], way[here]]
    )
    away = (x[:, None] * ahead + y[:, None] * aside) / np.maximum(far, 1e-6)[:, None]
    return posed + (adds * (1.0 - at.even))[:, None] * away


def shin(points: np.ndarray, at: Joint) -> np.ndarray:
    """Carries the front of the lower part on in a straight line, as a hinge does, where the skin would swing out."""
    axis, out, across = _directions(at)
    half = 0.5 * np.linalg.norm(at.turn)
    down = -(np.cos(half) * across + np.sin(half) * out)
    ahead = np.cos(half) * out - np.sin(half) * across
    off = points - at.centre
    along, high, beside = off @ down, off @ ahead, np.abs(off @ axis)
    steps = np.arange(-0.10, 0.23, 0.01)
    middle = (beside < 0.025) & (high > 0.0) & (np.linalg.norm(off, axis=1) < 0.3)
    front = np.array([high[middle & (np.abs(along - d) < 0.008)].max(initial=0.0) for d in steps])
    lower = (steps > 0.095) & (front > 0.0)
    line = np.polyval(np.polyfit(steps[lower], front[lower], 1), steps)
    less = np.where(front > line, 1.0 - line / np.maximum(front, 1e-6), 0.0) * (1.0 - _step(0.09, 0.13, steps))
    less = np.interp(along, steps, less) * _step(np.radians(20.0), np.radians(90.0), 2.0 * half)
    return points - (less * np.clip(high, 0.0, None) * (np.linalg.norm(off, axis=1) < 0.3))[:, None] * ahead


def levelled(points: np.ndarray, at: Joint) -> np.ndarray:
    """The straight limb with the outside of both parts drawn on straight to the joint. A wrist has a step there, which
    fills as it bends."""
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(_directions(at)[1])
    axis = at.turn / np.linalg.norm(at.turn)
    down = np.cross(ahead, axis)
    down *= np.sign(down @ at.down)
    off = points - at.centre
    along, high, beside = off @ down, off @ ahead, off @ axis
    back = np.flatnonzero((high > 0.0) & (np.abs(along) < 0.10) & (np.abs(beside) < 0.045))
    steps, rows = np.arange(-0.08, 0.0705, 0.0025), np.arange(-0.03, 0.0305, 0.003)
    now = LinearNDInterpolator(np.c_[along, beside][back], high[back])(*np.meshgrid(steps, rows, indexing="ij"))
    more = np.zeros_like(now)
    for k in np.flatnonzero(~np.isnan(now).any(axis=0)):
        upper, lower = (
            np.polyval(np.polyfit(steps[part], now[part, k], 1), steps) for part in (steps < -0.034, steps > 0.029)
        )
        more[:, k] = upper + _step(-0.01, 0.01, steps) * (lower - upper) - now[:, k]
    more *= (1.0 - _step(0.03, 0.06, np.abs(steps)))[:, None] * (1.0 - _step(0.018, 0.03, np.abs(rows)))
    more = gaussian_filter1d(more, 1.5, axis=1, mode="nearest") * _step(0.0, np.radians(45.0), np.linalg.norm(at.turn))
    adds = np.zeros(len(points))
    adds[back] = RegularGridInterpolator((steps, rows), more, bounds_error=False, fill_value=0.0)(
        np.c_[along, beside][back]
    )
    return points + adds[:, None] * ahead


def folded(points: np.ndarray, at: Joint, steep: float) -> np.ndarray:
    """The inside of a bent wrist: both parts straight up to the crease where they meet, without the pocket that
    skinning leaves, and the heel of the hand pressed down to a slope of ``steep`` that opens from there."""
    axis = at.turn / np.linalg.norm(at.turn)
    inward = -Rotation.from_rotvec(-0.5 * at.turn).apply(_directions(at)[1])  # to the palm, while the limb is straight
    down = np.cross(inward, axis)
    down *= np.sign(down @ at.down)
    off = points - at.centre
    along, high = off @ down, off @ inward
    middle = (np.abs(along) < 0.008) & (np.abs(off @ axis) < 0.015) & (high < 0.05)
    thick = high[middle].max()  # of the wrist, to the palm's side
    half = 0.5 * np.linalg.norm(at.turn)
    # The skin at the joint slides away from it, onto the plane halfway between the parts, as in a mitred corner.
    here = 1.0 - _step(0.08, 0.12, np.linalg.norm(off, axis=1))  # the rest of the body is on one side or the other too
    slid = here * np.minimum(high, thick) * np.tan(half) * np.clip(1.0 - np.abs(along) / 0.055, 0.0, None)
    lower = along > 0.0
    now = along + np.where(lower, slid, -slid)
    most = thick + steep * np.clip(now - thick * np.tan(half), 0.0, None)
    much = here * _step(0.0, 0.015, along) * _step(np.radians(20.0), np.radians(70.0), 2.0 * half)
    pressed = high - much * 0.003 * np.logaddexp(0.0, (high - most) / 0.003)
    moved = points + (now - along)[:, None] * down + (pressed - high)[:, None] * inward
    turned = Rotation.from_rotvec(at.turn).apply(moved - at.centre) + at.centre
    cut = (np.abs(along) < 0.055) & (here > 0.0)
    return np.where(cut[:, None], np.where(lower[:, None], turned, moved), straight(moved, at))


def crease(points: np.ndarray, posed: np.ndarray, at: Joint, thin: float = 1.0, steep: float = 0.0) -> np.ndarray:
    """The inside of the bend where skinning puts it. An arc digs a round pit there, and flesh pressed flat opens a slit
    beside the line along which the parts touch."""
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(_directions(at)[1])  # the outside, while the limb is straight
    inside = _step(-0.08 * thin, 0.02 * thin, -(points - at.centre) @ ahead)
    return posed + inside[:, None] * ((folded(points, at, steep) if steep else straight(points, at)) - posed)


def stretched(points: np.ndarray, posed: np.ndarray, at: Joint) -> np.ndarray:
    """The outside of the bend as skin pulled tight from one part to the other. An arc bulges there."""
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(_directions(at)[1])  # the outside, while the limb is straight
    outside = _step(0.0, 0.05, (points - at.centre) @ ahead)
    return posed + outside[:, None] * (straight(points, at) - posed)


def settled(points: np.ndarray, posed: np.ndarray, at: Joint, reach: float, near: csr_matrix) -> np.ndarray:
    """The outside of a bent hip. Raising the leg pulls the buttock and the muscles down the back of the thigh long: the
    buttock lies flatter than an arc would have it, ``reach`` metres down the thigh has its own shape, and the fold
    between the two is drawn smooth."""
    axis = at.turn / np.linalg.norm(at.turn)
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(_directions(at)[1])  # the outside, while the limb is straight
    down = np.cross(ahead, axis)
    down *= np.sign(down @ at.down)
    off = points - at.centre
    outside = _step(-0.02, 0.05, off @ ahead) * (at.share > 0.0)
    much = 0.4 + 0.6 * _step(0.2 * reach, reach, off @ down)
    out = posed + (much * outside)[:, None] * (straight(points, at) - posed)
    # Seen from the thigh, a string pulled along it from the knee over the buttock leaves no dent: first over its back,
    # then over its outer side, where the hollow behind the hip's bone lies.
    much = _step(0.0, np.radians(50.0), np.linalg.norm(at.turn))
    aside = axis * (np.sign(axis[0] * at.centre[0]) or 1.0)
    for way, across, low in ((ahead, axis, -0.03), (aside, ahead, 0.0)):
        seen = Rotation.from_rotvec(-at.turn).apply(out - at.centre)
        along, high, beside = seen @ down, seen @ way, seen @ across
        here = np.flatnonzero(
            (off @ way > low - 0.02)
            & (off @ ahead > -0.05)
            & (along > -0.06)
            & (along < 0.36)
            & (high > low)
            & (np.abs(beside) < 0.17)
            & (at.share > 0)
        )
        steps, rows = np.arange(-0.04, 0.3405, 0.005), np.arange(-0.15, 0.1505, 0.005)
        skin = LinearNDInterpolator(np.c_[along, beside][here], high[here])(*np.meshgrid(steps, rows, indexing="ij"))
        more = np.zeros_like(skin)
        for k in range(len(rows)):
            got = np.flatnonzero(~np.isnan(skin[:, k]))
            if len(got) > 2:
                # Flesh is rounder than a string: no corners either, but for the ends, which stay.
                string = _taut(steps[got], skin[got, k])
                ends = _step(0.0, 0.04, steps[got] - steps[got[0]]) * _step(0.0, 0.06, steps[got[-1]] - steps[got])
                round_ = gaussian_filter1d(string, 6.0, mode="nearest")
                more[got, k] = string + ends * (round_ - string) - skin[got, k]
        # The groin in front stays a fold.
        more *= much * (_step(0.15, 0.10, np.abs(rows)) if way is ahead else _step(-0.05, 0.0, rows))
        more = gaussian_filter1d(gaussian_filter1d(more, 2.0, axis=0), 2.0, axis=1)
        adds = np.zeros(len(points))
        adds[here] = RegularGridInterpolator((steps, rows), more, bounds_error=False, fill_value=0.0)(
            np.c_[along, beside][here]
        )
        adds = spread(adds * _step(low, low + 0.05, high) * (at.share > 0.0), near, points, 0.004)
        out = out + adds[:, None] * Rotation.from_rotvec(at.turn).apply(way)
    return out


def two_rows(posed: np.ndarray, at: Joint, apart: float) -> np.ndarray:
    """A wrist bends between the forearm and a first row of small bones, and again between that and a second row,
    ``apart`` metres further: over its back runs a short flat stretch, not one corner."""
    axis, out, across = _directions(at)
    off = posed - at.centre
    high, beside, along = off @ out, off @ axis, off @ across
    cut = 0.5 * apart * np.sin(0.5 * np.linalg.norm(at.turn))
    over = np.flatnonzero((np.abs(along) < 0.04) & (np.abs(beside) < 0.06) & (high > 0.0))
    if len(over) == 0:
        return posed
    rows = np.arange(-0.06, 0.0605, 0.004)
    top = np.array([high[over][np.abs(beside[over] - row) < 0.006].max(initial=0.0) for row in rows])
    top = np.interp(beside, rows, gaussian_filter1d(top, 1.5, mode="nearest"))
    # The uppermost part, twice as deep as what is cut, is pressed to half its height.
    past = np.maximum(high - (top - 2.0 * cut), 0.0)
    less = np.where(past < cut, 0.25 * past**2 / cut, 0.25 * cut + 0.5 * (past - cut)) * (np.abs(along) < 0.05)
    return posed - (less * _step(0.0, 0.01, top))[:, None] * out


def eased(points: np.ndarray, posed: np.ndarray, at: Joint, near: csr_matrix, wide: float) -> np.ndarray:
    """Loose skin, as above the heel, gathers in the notch inside the bend and fills it. Nothing is taken away."""
    axis, out, across = _directions(at)
    inside = _step(0.0, 0.03, -(points - at.centre) @ Rotation.from_rotvec(-0.5 * at.turn).apply(out))
    off = posed - at.centre
    here = (
        inside
        * (1.0 - _step(0.04, 0.09, np.abs(off @ across)))
        * (1.0 - _step(0.08, 0.12, np.linalg.norm(off, axis=1)))
    )
    away = off - (off @ axis)[:, None] * axis
    away /= np.maximum(np.linalg.norm(away, axis=1, keepdims=True), 1e-9)
    adds = np.maximum(((spread(posed, near, points, wide) - posed) * away).sum(1), 0.0)
    return posed + spread(here * adds, near, points, 0.004)[:, None] * away


def _taut(x: np.ndarray, y: np.ndarray) -> np.ndarray:
    """The lowest curve over ``y`` without a dent, as a string pulled over it."""
    kept: list[int] = []
    for i in range(len(x)):
        while len(kept) > 1:
            a, b = kept[-2:]
            if (y[b] - y[a]) * (x[i] - x[a]) > (y[i] - y[a]) * (x[b] - x[a]):
                break
            kept.pop()
        kept.append(i)
    return np.interp(x, x[kept], y[kept])


def corner(rest: np.ndarray, points: np.ndarray, at: Joint, lift: bool = True) -> np.ndarray:
    """The inside of a bend that is still open: the backs of both parts run on straight until they meet in one corner,
    where skinning leaves a round pocket. Between the corner and the curve of either part there is no dent, over the
    whole width of the limb. ``rest`` tells the back from the front; without ``lift`` it only takes dents away."""
    axis, out, across = _directions(at)
    off = points - at.centre
    up, deep, beside = off @ across, -(off @ out), off @ axis
    ahead = (rest - at.centre) @ Rotation.from_rotvec(-0.5 * at.turn).apply(out)
    back = np.flatnonzero((np.abs(up) < 0.17) & (ahead < 0.0) & (deep > 0.0) & (deep < 0.2) & (np.abs(beside) < 0.09))
    steps, rows = np.arange(-0.12, 0.1205, 0.002), np.arange(-0.07, 0.0705, 0.0035)
    high = LinearNDInterpolator(np.c_[up, beside][back], deep[back])(*np.meshgrid(steps, rows, indexing="ij"))
    whole = np.flatnonzero(~np.isnan(high).any(axis=0))
    middle = high[:, whole[np.abs(rows[whole]) < 0.02]].mean(1)
    thigh, calf = (
        np.polyfit(steps[p], middle[p], 1) for p in ((steps > 0.03) & (steps < 0.08), (steps < -0.03) & (steps > -0.08))
    )
    meets = int(
        np.argmin(np.abs(steps - (calf[1] - thigh[1]) / (thigh[0] - calf[0])))
    )  # one crease over the whole width
    rise = max(0.0, np.polyval(thigh, steps[meets]) - middle[meets]) if lift else 0.0
    if not lift:
        meets = int(np.argmin(np.where(np.abs(steps) < 0.04, middle, np.inf)))
    more = np.zeros_like(high)
    for k in whole:
        taut = high[:, k].copy()
        taut[meets] += rise
        for side in (slice(None, meets + 1), slice(meets, None)):
            taut[side] = _taut(steps[side], taut[side])
        more[:, k] = taut - high[:, k]
    more = gaussian_filter1d(more, 1.5, axis=1, mode="nearest") * (1.0 - _step(0.05, 0.07, np.abs(rows)))
    adds = np.zeros(len(points))
    adds[back] = RegularGridInterpolator((steps, rows), more, bounds_error=False, fill_value=0.0)(
        np.c_[up, beside][back]
    )
    return points - adds[:, None] * out


def soft(points: np.ndarray, posed: np.ndarray, at: Joint, thin: float = 1.0) -> np.ndarray:
    """Where a crease keeps the lighting that skinning gives it, 1 for all of it: inside the bend, and where the crease
    ends. All the skin beside the joint comes together there in one spot, and its true normals would show a kink."""
    axis, out, _ = _directions(at)
    ahead = (points - at.centre) @ Rotation.from_rotvec(-0.5 * at.turn).apply(out)
    off = posed - at.centre
    away = np.linalg.norm(off - (off @ axis)[:, None] * axis, axis=1)
    closed = _step(np.radians(65.0), np.radians(90.0), np.linalg.norm(at.turn))  # an open bend has no pinch to hide
    return closed * np.maximum(_step(-0.02 * thin, 0.01 * thin, -ahead), 1.0 - _step(0.02 * thin, 0.06 * thin, away))


def meet(points: np.ndarray, at: Joint, bend: Bend) -> np.ndarray:
    """Presses the two sides of a fold flat where they meet, on the plane halfway between them."""
    _, out, across = _directions(at)
    off = points - at.centre
    side = np.where(at.even < 0.5, 1.0, -1.0)
    # Straight limbs lie on both sides of the plane through the joint; the upper part is where ``across`` points.
    room = side * (off @ across)
    soft = 1e-4 + 0.002 * np.abs(2.0 * at.even - 1.0)  # none on the line where the parts meet
    free = soft * np.logaddexp(0.0, room / soft)
    push = 0.01 * bend.gives * np.tanh((free - room) / (0.01 * bend.gives))
    inside = _step(0.0, 0.02, -(off @ out)) * (1.0 - _step(0.7, 1.0, np.linalg.norm(off, axis=1) / (0.01 * bend.reach)))
    inside *= _step(np.radians(20.0), np.radians(80.0), np.linalg.norm(at.turn))  # a straight limb has no fold
    return points + (side * push * inside)[:, None] * across


def filled(bend: Bend, at: Joint, points: np.ndarray, near: csr_matrix) -> np.ndarray:
    """What the corner behind the joint adds. Past ``OPEN`` the skin begins to fold over itself and has no outline to
    measure, so what it adds there is carried on, until the fold closes at a right angle."""
    angle = np.linalg.norm(at.turn)
    much = _step(0.0, np.radians(40.0), angle) * (1.0 - _step(np.radians(70.0), np.radians(90.0), angle))
    if much == 0.0:
        return np.zeros_like(points)
    open_ = replace(at, turn=at.turn * min(1.0, np.radians(OPEN) / angle))
    posed = crease(points, bent(replace(bend, shin=False), open_, points, near), open_)
    adds = spread(corner(points, posed, open_) - posed, near, points, 0.004)
    return much * _forth(at, _back(open_, adds))


def _blend(at: Joint) -> np.ndarray:
    return np.eye(3) + at.share[:, None, None] * (Rotation.from_rotvec(at.turn).as_matrix() - np.eye(3))


def _forth(at: Joint, vectors: np.ndarray) -> np.ndarray:
    """What skinning does to directions at rest."""
    return (_blend(at) @ vectors[..., None])[..., 0]


def _back(at: Joint, vectors: np.ndarray) -> np.ndarray:
    return np.linalg.solve(_blend(at), vectors[..., None])[..., 0]


def roofed(points: np.ndarray, posed: np.ndarray, at: Joint, near: csr_matrix, rises: float) -> np.ndarray:
    """The top of a shoulder under a raised arm. It lies on the roof of the shoulder blade, right under the skin, and
    not on the arm's joint, which is deeper: turned in that one, the skin beside the neck goes down and inwards, and
    leaves a hole between neck and arm. The muscle from the neck to that roof rises by ``rises`` metres."""
    up, out = np.array([0.0, 1.0, 0.0]), np.array([np.sign(at.centre[0]), 0.0, 0.0])
    off = points - at.centre
    over = (np.abs(off[:, 0]) < 0.015) & (np.abs(off[:, 2]) < 0.03)
    roof = at.centre + (off[over] @ up).max(initial=0.05) * up - 0.015 * up - 0.01 * out
    # Skin of the upper arm turns in the arm's own joint, what lies between goes over from one to the other.
    arms = _step(0.35, 1.0, at.even)[:, None]
    centre = roof + arms * (at.centre - roof)
    along = off @ out
    # What lies towards the neck from the roof belongs to the collarbone: turned with the arm, it would swing down.
    with_arm = at.even * _step(-0.045, 0.02, along)
    turned = Rotation.from_rotvec(with_arm[:, None] * at.turn).apply(points - centre) + centre
    bulge = rises * _step(-0.18, -0.08, along) * _step(0.02, -0.05, along)
    turned += bulge[:, None] * up
    top = _step(0.0, 0.05, off @ up)[:, None]
    out_ = posed + top * (turned - posed)
    # Skin pushed together between the two lies in a shallow dent, not in a fold with an edge.
    here = _step(0.09, 0.04, np.abs(along)) * top[:, 0]
    return out_ + here[:, None] * (spread(out_, near, points, 0.018) - out_)


def bent(bend: Bend, at: Joint, points: np.ndarray, near: csr_matrix) -> np.ndarray:
    """Where the skin is when the joint is bent."""
    out = arc(levelled(points, at) if bend.level else points, at, at.even)
    if bend.face:
        out += spread(front(out, at, bend) - out, near, points, 0.004)
    if bend.shin:
        out += spread(shin(out, at) - out, near, points, 0.004)
    if bend.taut:
        out = stretched(points, out, at)
    if bend.roof:
        out += spread(roofed(points, out, at, near, 0.01 * bend.roof) - out, near, points, 0.008)
    if bend.settles:
        out = settled(points, out, at, 0.01 * bend.settles, near)
    if bend.crease:
        out = crease(points, out, at, bend.thin, bend.heel)
    if bend.eased:
        out = eased(points, out, at, near, 0.01 * bend.eased)
    if bend.shin:
        out += filled(bend, at, points, near)
        if np.radians(OPEN + 5.0) < np.linalg.norm(at.turn) < np.radians(70.0):  # the calf has turned on, and dents
            out += spread(corner(points, out, at, False) - out, near, points, 0.004)
    if bend.draws:
        out += spread(drawn(points, out, at, bend) - out, near, points, 0.004)
    if bend.rows:
        out += spread(two_rows(out, at, 0.01 * bend.rows) - out, near, points, 0.003)
    if bend.reach:
        out += spread(meet(out, at, bend) - out, near, points, 0.003)
    return out


RAISED = ("arm_level", "arm_up", "arm_front")  # what the breast goes along with
OPEN = 45.0  # degrees up to which the skin behind a knee has an open outline
ELBOW = {"hinge": True, "wide": 1.5, "face": 0.75, "broad": 5.0, "crease": True}
KNEE = {"hinge": True, "wide": 2.5, "face": 0.82, "shin": True, "broad": 8.0, "crease": True}
KNEE |= {"draws": 34.0, "flat": 0.6, "band": 1.0}
HIP = {"wide": 4.0, "settles": 18.0, "reach": 16.0, "gives": 1.2}
WRIST = {
    "hinge": True,
    "wide": 1.0,
    "tight": 2.0,
    "face": 0.75,
    "level": True,
    "crease": True,
    "thin": 0.2,
    "heel": 0.6,
    "rows": 2.0,
}
BENDS = [
    # One at 45 degrees: between poses the engine mixes their shapes, and half the shape of 90 is not that of 45.
    Bend("elbow_45", "LowerArm", (0, 1, 0), -45.0, **ELBOW),
    Bend("elbow_90", "LowerArm", (0, 1, 0), -90.0, **ELBOW),
    Bend("elbow_140", "LowerArm", (0, 1, 0), -140.0, **ELBOW),
    Bend("knee_45", "LowerLeg", (1, 0, 0), 45.0, **KNEE),
    Bend("knee_65", "LowerLeg", (1, 0, 0), 65.0, **KNEE),
    Bend("knee_90", "LowerLeg", (1, 0, 0), 90.0, **KNEE),
    # Closed, calf and thigh press each other flat; left alone, the calf bulges over the thigh.
    Bend("knee_140", "LowerLeg", (1, 0, 0), 140.0, **KNEE, reach=30.0, gives=4.0),
    Bend("arm_level", "UpperArm", (0, 0, 1), 45.0, wide=4.0, taut=True, roof=1.2),
    Bend("arm_up", "UpperArm", (0, 0, 1), 90.0, wide=4.0, taut=True, roof=2.6),
    # Straight ahead, from arms that are built halfway down: the engine shows this shape for all that reach forwards.
    Bend("arm_front", "UpperArm", (0.5**0.5, 0.5**0.5, 0), -90.0, wide=4.0),
    Bend("arm_down", "UpperArm", (0, 0, 1), -45.0, wide=3.0),
    Bend("hip_half", "UpperLeg", (1, 0, 0), -45.0, **HIP),
    Bend("hip_front", "UpperLeg", (1, 0, 0), -100.0, **HIP),
    Bend("hip_side", "UpperLeg", (0, 0, 1), 50.0, wide=4.0, taut=True),
    Bend("foot_down", "Foot", (1, 0, 0), 45.0, hinge=True, wide=2.5, eased=4.0),
    Bend("wrist_45", "Hand", (0, 0, 1), -45.0, **WRIST),
    Bend("wrist_70", "Hand", (0, 0, 1), -70.0, **WRIST),
    Bend("wrist_90", "Hand", (0, 0, 1), -90.0, **WRIST),
]


@dataclass
class Shape:
    """What a bend adds to the skin at rest, so that the engine's skinning puts it where it should be."""

    bone: str
    turn: np.ndarray  # axis times angle, in the skeleton's space
    moves: np.ndarray
    share: np.ndarray
    soft: np.ndarray  # how much of the lighting stays as skinning makes it

    def first(self, count: int) -> Shape:
        """The same for the first vertices alone."""
        return replace(self, moves=self.moves[:count], share=self.share[:count], soft=self.soft[:count])

    def back(self, vectors: np.ndarray, share: np.ndarray) -> np.ndarray:
        """Undoes on directions what skinning will do to them."""
        turned = Rotation.from_rotvec(self.turn).as_matrix()
        blend = np.eye(3) + share[:, None, None] * (turned - np.eye(3))
        return np.linalg.solve(blend, vectors[..., None])[..., 0]

    def turned_normals(self, plain: np.ndarray, posed: np.ndarray, share: np.ndarray) -> np.ndarray:
        """How far normals at rest must turn to be ``posed`` after skinning, which does not work out new ones."""
        out = self.back(posed, share)
        out = out / np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-12) - plain
        out = out * (1.0 - self.soft)[:, None]
        return np.where(np.abs(out).max(1, keepdims=True) < 1e-2, 0.0, out)

    def posed(self, points: np.ndarray, share: np.ndarray, centre: np.ndarray) -> np.ndarray:
        moved = Rotation.from_rotvec(self.turn).apply(points - centre) + centre
        return points + share[:, None] * (moved - points)


def saved(weights: np.ndarray) -> np.ndarray:
    """The weights as a file has them: the four largest."""
    out = np.where(weights >= np.partition(weights, -4, axis=1)[:, -4:-3], weights, 0.0)
    return out / out.sum(1, keepdims=True)


def below(names: list[str], parents: list[int], bone: str) -> list[int]:
    out = [names.index(bone)]
    for i in range(len(names)):  # parents come first
        if parents[i] in out:
            out.append(i)
    return out


def shapes(
    points: np.ndarray,
    triangles: np.ndarray,
    weights: np.ndarray,
    rests: np.ndarray,
    rig: tuple[list[str], list[int]],
    still: np.ndarray,
) -> dict[str, Shape]:
    """The shapes of every bend on both sides. Vertices without triangles, like those of clothes, follow the skin next
    to them. ``still`` is how much of its shape each vertex keeps, 1 for all."""
    skin = np.unique(triangles)
    number = np.full(len(points), -1)
    number[skin] = np.arange(len(skin))
    rest_of = np.setdiff1d(np.arange(len(points)), skin)
    own, faces = points[skin], number[triangles]
    near = links(own, faces)
    away, which = cKDTree(own).query(points[rest_of], k=6)
    close = 1.0 / (away + 0.003)
    close /= close.sum(1, keepdims=True)
    out = {}
    for side, mirror in (("Left", 1.0), ("Right", -1.0)):
        for bend in BENDS:
            bone = side + bend.bone
            here = replace(bend, axis=tuple(np.array(bend.axis) * [1.0, mirror, mirror]))
            share = weights[:, below(*rig, bone)].sum(1)
            at = joint(here, own, share[skin], rests[rig[0].index(bone)], near)
            shape = Shape(bone, at.turn, np.zeros_like(points), share, np.zeros(len(points)))
            goal = bent(here, at, own, near)
            if bend.name in RAISED and side + "Shoulder" in rig[0]:
                collar = rig[0].index(side + "Shoulder")
                whole = weights[skin, collar], share[skin]
                girdle = chest.Girdle(mirror, rests[collar][:3, 3], at.centre, at.down, *whole)
                goal = goal + chest.lifted(own, faces, goal, at.turn, girdle)
            off = goal - straight(own, at)
            pull = np.zeros_like(points)
            pull[skin] = off
            pull[rest_of] = (off[which] * close[..., None]).sum(1)
            if bend.crease:
                shape.soft[skin] = soft(own, goal, at, bend.thin)
                shape.soft[rest_of] = (shape.soft[skin][which] * close).sum(1)
            moves = shape.back(pull, share) * (1.0 - still)[:, None]
            moves[np.abs(moves).max(1) < 5e-5] = 0.0
            shape.moves = moves
            out[f"{side.lower()}_{bend.name}"] = shape
    return out
