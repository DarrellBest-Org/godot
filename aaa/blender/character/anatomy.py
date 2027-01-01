"""Our own bodies on MakeHuman's mesh: a finer skin, and the bones, tendons and muscles that show through it.

MakeHuman's limbs are smooth tubes. ``relief`` raises kneecaps, elbows, ankles, collarbones, shoulder blades and the
like where the joints of each body are, sharper on lean people, softer on heavy ones, and muscles by how strong somebody
is. Metres.
"""

from __future__ import annotations

from dataclasses import dataclass
from itertools import pairwise

import numpy as np
from scipy.ndimage import gaussian_filter1d
from scipy.spatial import ConvexHull, cKDTree


class Finer:
    """A mesh of quads split in four. Its vertices are the old ones, then one for each edge, then one for each quad."""

    def __init__(self, faces: list[tuple[list[int], list[int]]], points: int, places: int) -> None:
        quads, uvs = np.array([f[0] for f in faces]), np.array([f[1] for f in faces])
        self.before, self.places = points, places
        self.edges, self.faces = self._split(quads, points)
        self.quads = quads
        self.count = points + len(self.edges) + len(quads)
        self._uv_edges, self._uv_faces = self._split(uvs, places)
        self._uv_quads = uvs

    @staticmethod
    def _split(quads: np.ndarray, count: int) -> tuple[np.ndarray, np.ndarray]:
        sides = np.sort(np.stack([quads, np.roll(quads, -1, 1)], -1).reshape(-1, 2), 1)
        edges, index = np.unique(sides, axis=0, return_inverse=True)
        middle = count + index.reshape(-1, 4)  # of the side from each corner to the next
        centre = np.repeat(count + len(edges) + np.arange(len(quads))[:, None], 4, 1)
        return edges, np.stack([quads, middle, centre, np.roll(middle, 1, 1)], -1).reshape(-1, 4)

    def spread(self, values: np.ndarray) -> np.ndarray:
        """Values of the old vertices for the new ones too."""
        return np.concatenate([values, values[self.edges].mean(1), values[self.quads].mean(1)])

    def uvs(self, values: np.ndarray) -> np.ndarray:
        return np.concatenate([values, values[self._uv_edges].mean(1), values[self._uv_quads].mean(1)])

    def polygons(self) -> list[tuple[list[int], list[int]]]:
        return list(zip(self.faces.tolist(), self._uv_faces.tolist(), strict=True))

    def rounded(self, vertices: np.ndarray, normals: np.ndarray) -> np.ndarray:
        """The new vertices on the curved surface that the old ones lie on, not on its flat facets."""
        new = []
        for corners in (self.edges, self.quads):
            points, facing = vertices[corners], normals[corners]
            flat = points.mean(1, keepdims=True)
            above = ((flat - points) * facing).sum(-1, keepdims=True)
            new.append((flat - 0.75 * above * facing).mean(1))
        return np.concatenate([vertices, *new])


@dataclass(frozen=True)
class Build:
    """What decides how much of somebody's anatomy shows."""

    female: bool
    fat: float  # weight for their height, in standard deviations from the usual
    muscle: float  # 0 to 1

    @property
    def bone(self) -> float:
        return float(np.clip(1.0 - 0.35 * self.fat, 0.35, 1.6)) * (0.85 if self.female else 1.0)

    @property
    def flesh(self) -> float:
        lean = float(np.clip(1.0 - 0.3 * self.fat, 0.4, 1.5))
        return lean * (0.4 + 1.2 * self.muscle) * (0.75 if self.female else 1.0)


def _unit(v: np.ndarray) -> np.ndarray:
    return v / np.linalg.norm(v)


def _smooth(low: float, high: float, x: np.ndarray) -> np.ndarray:
    x = np.clip((x - low) / (high - low), 0.0, 1.0)
    return x * x * (3.0 - 2.0 * x)


class Skin:
    """The vertices of a body, where its forms are looked for."""

    def __init__(self, points: np.ndarray, normals: np.ndarray) -> None:
        self.points, self.normals, self.tree = points, normals, cKDTree(points)


class _Side:
    """One half of a body. Collects how far each point is raised."""

    def __init__(
        self, points: np.ndarray, normals: np.ndarray, skin: Skin, joints: dict[str, np.ndarray], side: str
    ) -> None:
        self.points, self.normals, self.joints, self.side = points, normals, joints, side
        self.skin, self.tree, self.facing = skin.points, skin.tree, skin.normals
        self.out = np.array([1.0 if side == "Left" else -1.0, 0.0, 0.0])
        self.scale = (joints["Head"][1] - joints[side + "Foot"][1]) / 1.42
        self.raised = np.zeros(len(points))

    def joint(self, name: str) -> np.ndarray:
        return self.joints[self.side + name]

    def on(self, near: np.ndarray, way: np.ndarray, reach: float = 0.14) -> np.ndarray:
        """Where the skin is, seen from a point inside in some direction."""
        way = _unit(way)
        off = self.skin - near
        along = off @ way
        beside = np.linalg.norm(off - along[:, None] * way, axis=1)
        score = np.where(np.linalg.norm(off, axis=1) < reach * self.scale, along - 3.0 * beside, -np.inf)
        best = np.argsort(-score)[:4]
        return near + way * float((self.skin[best] - near).mean(0) @ way)

    def follow(self, line: tuple[np.ndarray, ...]) -> list[np.ndarray]:
        """The line laid down on the skin."""
        steps = [a + t * (b - a) for a, b in pairwise(line) for t in (0.0, 0.25, 0.5, 0.75)]
        out = []
        for point in (*steps, line[-1]):
            off = point - self.skin[(near := self.tree.query(point, k=3)[1])]
            out.append(point - ((off * self.facing[near]).sum(1)[:, None] * self.facing[near]).mean(0))
        return out

    def add(
        self,
        height: float,
        size: float,
        *line: np.ndarray,
        facing: np.ndarray | None = None,
        sharp: float = 2.0,
        fade: float = 0.0,
        fall: float = 0.0,
    ) -> None:
        """Raises (or sinks) the skin by some millimetres within some centimetres of a point or a line of points.
        ``fade`` is the share of a line over which it rises at its start: a tendon comes out of a muscle. ``fall`` is
        the share over which it sinks at its end."""
        line = self.follow(line)
        size *= 0.01 * self.scale
        low, high = np.min(line, 0) - 2.8 * size, np.max(line, 0) + 2.8 * size
        here = np.arange(len(self.points))
        for axis in (1, 0, 2):
            place = self.points[here, axis]
            here = here[(place > low[axis]) & (place < high[axis])]
        points, near, along = self.points[here], np.full(len(here), np.inf), np.zeros(len(here))
        steps = list(pairwise(line)) or [(line[0], line[0])]
        for i, (a, b) in enumerate(steps):
            run = b - a
            share = np.clip((points - a) @ run / max(run @ run, 1e-12), 0.0, 1.0)
            off = np.linalg.norm(points - a - share[:, None] * run, axis=1)
            along = np.where(off < near, (i + share) / len(steps), along)
            near = np.minimum(near, off)
        amount = np.exp(-((near / size) ** sharp))
        if fade:
            amount *= _smooth(0.0, fade, along)
        if fall:
            amount *= _smooth(0.0, fall, 1.0 - along)
        if facing is not None:
            amount *= _smooth(-0.1, 0.5, self.normals[here] @ _unit(facing))
        self.raised[here] += 0.001 * height * self.scale * amount


FRONT, UP = np.array([0.0, 0.0, 1.0]), np.array([0.0, 1.0, 0.0])


def _leg(s: _Side, who: Build) -> None:
    hip, knee, ankle = s.joint("UpperLeg"), s.joint("LowerLeg"), s.joint("Foot")
    cm = 0.01 * s.scale
    shin, thigh = _unit(ankle - knee), _unit(hip - knee)
    front = _unit(FRONT - (FRONT @ shin) * shin)
    out, bone, flesh = s.out, who.bone, who.flesh
    # The kneecap, the hollows beside it, and the tendon down to the bump on the shin.
    cap = s.on(knee + 1.0 * cm * UP, front)
    s.add(5.2 * bone, 2.9, cap + 0.5 * cm * UP, cap - 0.7 * cm * UP, facing=front, sharp=2.6)
    for way in (1.0, -1.0):
        s.add(-2.4 * bone, 2.0, cap + (3.7 * way * out + 0.5 * UP) * cm, facing=front + 0.6 * way * out)
        s.add(-1.4 * bone, 1.7, cap + (2.6 * way * out - 3.2 * UP) * cm, facing=front)
    s.add(-1.6 * bone, 2.2, cap + 4.6 * cm * UP, facing=front)
    bump = s.on(knee + 5.5 * cm * shin, front)
    s.add(1.8 * bone, 1.9, bump, facing=front)
    s.add(1.5 * bone, 1.5, cap - 2.0 * cm * UP, bump, facing=front)
    # The thigh's muscles end over the knee, the inner one lower.
    s.add(5.0 * flesh, 3.2, s.on(knee + 6.0 * cm * thigh, front - 1.1 * out), facing=front - out)
    s.add(3.0 * flesh, 3.4, s.on(knee + 9.5 * cm * thigh, front + 1.2 * out), facing=front + out)
    # Behind the knee two tendons and the hollow between.
    fold = s.on(knee + 1.0 * cm * UP, -front)
    s.add(-3.0 * bone, 2.4, fold, facing=-front)
    for way, height in ((1.0, 2.6), (-1.0, 2.2)):
        s.add(height * bone, 1.1, fold + (3.6 * way * out + 5.0 * UP) * cm, fold + (3.9 * way * out - 1.0 * UP) * cm,
              facing=-front, fade=0.6)  # fmt: skip
    # The shin's edge, flat on its inner side.
    low = s.on(ankle - 7.0 * cm * shin, front - 0.25 * out)
    s.add(1.8 * bone, 1.0, bump, s.on(knee + 0.5 * (ankle - knee), front - 0.1 * out), low, facing=front)
    s.add(-1.3 * bone, 1.6, *(p - 2.4 * cm * out for p in (bump, low)), facing=front - out)
    # Calf: two heads, the inner lower and fuller, and the tendon to the heel.
    for way, down, height in ((-1.0, 0.33, 4.5), (1.0, 0.27, 3.2)):
        s.add(height * flesh, 4.2, s.on(knee + down * (ankle - knee), -front + 0.55 * way * out), facing=-front)
    s.add(-1.8 * flesh, 1.3, *(s.on(knee + t * (ankle - knee), -front) for t in (0.16, 0.4)), facing=-front)
    s.add(-2.2 * flesh, 2.0, s.on(knee + 0.56 * (ankle - knee), -front), facing=-front)
    heel = s.on(ankle + 1.0 * cm * UP, -front)
    top = s.on(ankle - 11.0 * cm * shin, -front)
    s.add(2.0 * bone, 0.9, top, heel, facing=-front, fade=0.6)
    for way in (1.0, -1.0):
        s.add(-2.8 * bone, 1.3, *(p + (1.9 * way * out + 0.9 * front) * cm for p in (0.6 * top + 0.4 * heel, heel)),
              facing=way * out - 0.4 * front, fade=0.6)  # fmt: skip
    # Ankle bones: the inner one higher and farther forward.
    s.add(5.0 * bone, 1.5, s.on(ankle + (0.8 * UP + 0.5 * FRONT) * cm, -out), facing=-out)
    s.add(5.0 * bone, 1.3, s.on(ankle + (-0.6 * UP - 0.7 * FRONT) * cm, out), facing=out)
    # Tendons over the foot.
    toes = s.joint("Toes")
    for i, height in enumerate((1.3, 0.9, 0.8, 0.7)):
        end = s.on(toes + (1.5 * i - 2.4) * cm * out, UP)
        s.add(height * bone, 0.45, s.on(0.6 * ankle + 0.4 * toes + (0.7 * i - 1.0) * cm * out, UP + 0.3 * FRONT), end,
              facing=UP)  # fmt: skip


def _arm(s: _Side, who: Build) -> None:
    shoulder, elbow, wrist = s.joint("UpperArm"), s.joint("LowerArm"), s.joint("Hand")
    cm = 0.01 * s.scale
    upper, lower = _unit(elbow - shoulder), _unit(wrist - elbow)
    back = _unit(upper - lower)  # where the elbow points
    inner = _unit(np.cross(lower, back)) * -s.out[0]  # towards the body
    if inner @ s.out > 0.0:
        inner = -inner
    bone, flesh = who.bone, who.flesh
    point = s.on(elbow + 0.5 * cm * upper, back)
    s.add(4.5 * bone, 1.3, point - 0.8 * cm * lower, point + 0.8 * cm * lower, facing=back)
    s.add(3.0 * bone, 1.2, s.on(elbow - 0.8 * cm * upper, inner + 0.25 * back), facing=inner)
    s.add(-2.5 * bone, 1.2, point - 2.3 * cm * inner, facing=back - inner)
    s.add(-1.8 * bone, 1.0, point + 2.0 * cm * inner, facing=back)
    # The edge of the forearm's bone, and the muscle beside it.
    s.add(-1.2 * flesh, 0.9, *(s.on(elbow + t * (wrist - elbow), back + 0.3 * inner) for t in (0.12, 0.45, 0.75)),
          facing=back)  # fmt: skip
    s.add(3.0 * flesh, 3.0, s.on(elbow + 0.2 * (wrist - elbow), -inner), facing=-inner)
    # Upper arm: the end of the shoulder's muscle, front and back muscles.
    s.add(-2.2 * flesh, 1.8, s.on(shoulder + 0.5 * (elbow - shoulder), -inner), facing=-inner)
    s.add(3.2 * flesh, 3.6, s.on(shoulder + 0.62 * (elbow - shoulder), -back), facing=-back)
    s.add(3.0 * flesh, 3.8, s.on(shoulder + 0.45 * (elbow - shoulder), back), facing=back)
    # Hand. The fingers curl towards the palm.
    first, last, long = s.joint("IndexProximal"), s.joint("LittleProximal"), s.joint("MiddleProximal")
    top = _unit(np.cross(last - first, long - wrist))
    if top @ (s.joint("MiddleDistal") - long) > 0.0:
        top = -top
    s.add(3.4 * bone, 0.9, s.on(wrist - 1.6 * cm * lower + 0.25 * (last - first), top, 0.06), facing=top)
    for finger, height in (("Index", 1.0), ("Middle", 1.2), ("Ring", 1.0), ("Little", 0.9)):
        near = s.joint(finger + "Proximal")
        knuckle = s.on(near, top, 0.04)
        s.add(1.5 * height * bone, 0.75, knuckle, facing=top)
        s.add(0.9 * height * bone, 0.35, s.on(0.45 * near + 0.55 * wrist, top, 0.06), knuckle, facing=top)


def _trunk(s: _Side, who: Build) -> None:
    neck, chest, hips = s.joints["Neck"], s.joints["UpperChest"], s.joints["Hips"]
    inside, shoulder = s.joint("Shoulder"), s.joint("UpperArm")
    cm, out, bone, flesh = 0.01 * s.scale, s.out, who.bone, who.flesh
    tip = s.on(shoulder - 1.0 * cm * out, UP)  # the roof of the shoulder
    # Collarbone: a flat S, with a hollow over it and a shallow one below.
    start = s.on(inside * [0.0, 1.0, 1.0] + 2.0 * cm * out, FRONT + 0.2 * UP)
    way = tip - start
    line = [start, *(start + t * way + by * cm * FRONT for t, by in ((0.3, 1.0), (0.55, 0.0), (0.8, -0.8)))]
    # It gets flat outwards and goes over into the roof of the shoulder: a ridge up to there ends in a horn.
    s.add(6.0 * bone, 0.95, *line, tip, facing=FRONT + UP, fall=0.5)
    s.add(-5.0 * bone, 2.0, *(p + (2.4 * UP - 1.2 * FRONT) * cm for p in line[1:3]), facing=UP + 0.6 * FRONT)
    s.add(-2.0 * bone, 1.7, *(p - 2.6 * cm * UP for p in line[2:]), facing=FRONT)
    s.add(-2.6 * bone, 1.2, start - 2.0 * cm * out + 0.8 * cm * UP, facing=FRONT + UP)  # both halves meet here
    s.add(1.6 * bone, 2.0, tip, facing=UP + 0.5 * out)
    # Shoulder blade: its ridge, inner edge and lower tip.
    root = s.on(chest + 7.0 * cm * out + 0.55 * (neck - chest), -FRONT)
    low = s.on(chest + 8.5 * cm * out + 0.0 * (neck - chest), -FRONT)
    s.add(2.8 * bone, 1.2, root, s.on(shoulder - 3.0 * cm * out, 0.6 * UP - FRONT), facing=-FRONT + 0.4 * UP,
          fall=0.4)  # fmt: skip
    s.add(3.2 * bone, 1.8, root, low, facing=-FRONT)
    s.add(-2.4 * bone, 1.8, root - 2.8 * cm * out, low - 2.6 * cm * out, facing=-FRONT)
    s.add(2.6 * bone, 2.0, low, facing=-FRONT)
    # The furrow of the spine between two columns of muscle, and the bone at the root of the neck.
    levels = [hips + t * (neck - hips) for t in (0.12, 0.3, 0.5, 0.7)]
    s.add(-1.5 * flesh, 1.3, *(s.on(p, -FRONT, 0.2) for p in levels), facing=-FRONT)
    s.add(3.0 * flesh, 2.2, *(s.on(p + 3.6 * cm * out, -FRONT, 0.2) for p in levels[:3]), facing=-FRONT)
    s.add(1.3 * bone, 1.2, s.on(neck + 0.3 * cm * UP, -FRONT), facing=-FRONT)
    s.add(2.4 * bone, 2.0, s.on(hips + 9.0 * cm * UP + 9.0 * cm * out, out + 0.8 * FRONT, 0.2), facing=out + FRONT)


def fair(vertices: np.ndarray, links: np.ndarray, joints: dict[str, np.ndarray]) -> np.ndarray:
    """MakeHuman's knees have dents of their own that change with its shapes. This smooths them away for ours. ``links``
    are pairs of neighbours, each both ways."""
    near = np.minimum(*(np.linalg.norm(vertices - joints[side + "LowerLeg"], axis=1) for side in ("Left", "Right")))
    share = (1.0 - _smooth(0.08, 0.12, near))[:, None]
    count = np.bincount(links[:, 0], minlength=len(vertices))[:, None]
    share, count = share * (count > 0), np.maximum(count, 1)  # joints are placed by loose points, which stay
    out = vertices.copy()
    for strength in (0.5, -0.52) * 12:  # in and out again, or the knee gets thin
        total = np.stack([np.bincount(links[:, 0], out[links[:, 1], i], len(out)) for i in range(3)], 1)
        out += strength * share * (total / count - out)
    return out


def relief(
    points: np.ndarray, normals: np.ndarray, skin: Skin, joints: dict[str, np.ndarray], who: Build
) -> np.ndarray:
    """How far each point is raised along its normal. ``joints`` are named as Godot's humanoid bones."""
    raised = np.zeros(len(points))
    for side in ("Left", "Right"):
        half = _Side(points, normals, skin, joints, side)
        for part in (_leg, _arm, _trunk):
            part(half, who)
        raised += half.raised
    return raised


FLANK = 0.6  # how much of the dip between waist and thigh fills up


def laid(
    vertices: np.ndarray, triangles: np.ndarray, share: np.ndarray, hip: np.ndarray, knee: np.ndarray, muscle: float
) -> np.ndarray:
    """How far each vertex moves to give a thigh a person's outline. Seen from the side its front runs nearly straight
    from the knee to the groin, bowed forwards only by the bone and, on the strong, the muscle. The muscles and the fat
    lie behind: the back fills out from the knee up and goes over into the buttock, with a shallow fold. MakeHuman's
    thighs swell in front and are hollow under the buttock. ``triangles`` are the skin, ``share`` is how much of each
    vertex belongs to this thigh."""
    up = hip - knee
    long = np.linalg.norm(up)
    up /= long
    ahead = np.array([0.0, 0.0, 1.0]) - up * up[2]
    ahead /= np.linalg.norm(ahead)
    high, x = (vertices - knee) @ up / long, (vertices - knee) @ ahead
    steps = np.linspace(0.0, 1.0, 51)
    sides = triangles[(share[triangles] > 0.3).all(1)][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    places = np.linspace(0.0, 1.0, 9)[:, None]
    level, off = (((1.0 - places) * v[sides[:, 0]] + places * v[sides[:, 1]]).ravel() for v in (high, x))
    front, back = (np.array([way(off[np.abs(level - step) < 0.015]) for step in steps]) for way in (np.max, np.min))
    part = np.clip((steps - 0.15) / 0.75, 0.0, 1.0)  # from above the kneecap to the groin

    def line(edge: np.ndarray) -> np.ndarray:
        return np.interp(0.15, steps, edge) * (1.0 - part) + np.interp(0.9, steps, edge) * part

    bow = (0.004 + 0.03 * max(muscle - 0.6, 0.0)) * np.sin(np.pi * part)
    fold = 0.008 * np.exp(-(((steps - 0.72) / 0.1) ** 2))
    within = (part > 0.0) & (part < 1.0)
    less = gaussian_filter1d(np.maximum(front - line(front) - bow, 0.0) * within, 2.0)
    more = gaussian_filter1d((back - line(back) + 0.013 * np.sin(np.pi * part) - fold) * within, 2.0)
    first, last = np.interp(high, steps, back), np.interp(high, steps, front)
    ahead_of = np.clip((x - first) / (last - first), 0.0, 1.0)
    moves = np.interp(high, steps, less) * ahead_of + np.interp(high, steps, more) * (1.0 - ahead_of)
    moves *= np.clip(share, 0.0, 1.0) * ((high > 0.0) & (high < 1.0))
    return -moves[:, None] * ahead


def _girth(vertices: np.ndarray, sides: np.ndarray, at: np.ndarray, frame: np.ndarray) -> tuple[float, float]:
    """The breadth, along ``frame[1]``, and the girth of a limb that is cut at a point across ``frame[0]``."""
    a, b = ((vertices[sides[:, i]] - at) @ frame.T for i in range(2))
    cut = (a[:, 0] < 0.0) != (b[:, 0] < 0.0)
    a, b = a[cut], b[cut]
    points = (a + (a[:, :1] / (a[:, :1] - b[:, :1])) * (b - a))[:, 1:]
    # No points, or all of them on one line: a tape has nothing to go around.
    if len(points) < 3 or np.linalg.svd(points - points.mean(0), compute_uv=False)[-1] < 1e-6:
        raise ValueError(f"a limb has no cross-section where it is measured ({len(points)} points)")
    return float(np.ptp(points[:, 0])), float(ConvexHull(points).area)


def handed(
    vertices: np.ndarray,
    triangles: np.ndarray,
    shares: tuple[np.ndarray, np.ndarray, np.ndarray],
    joints: dict[str, np.ndarray],
    wanted: tuple[float, float, float],
) -> np.ndarray:
    """How far each vertex moves to give a hand and its wrist a person's width. MakeHuman's hands are as long as they
    should be, but broad, a woman's by a centimetre, on thin wrists. ``shares`` are how much of each vertex goes with
    the forearm, with the hand and its fingers, and with the thumb past its knuckle; ``joints`` are one side's, and
    ``wanted`` the breadth and the girth of the hand and the girth of the wrist."""
    fore, hand, thumb = shares
    wrist, elbow = joints["Hand"], joints["LowerArm"]
    knuckles = [joints[name + "Proximal"] for name in ("Index", "Middle", "Ring", "Little")]
    along = _unit(np.mean(knuckles, axis=0) - wrist)
    long = float((np.mean(knuckles, axis=0) - wrist) @ along)
    across = knuckles[0] - knuckles[3]
    across = _unit(across - along * (across @ along))
    frame = np.stack([along, across, np.cross(along, across)])
    out = vertices.copy()

    # The wrist gets rounder all around, fading out up the forearm and into the palm.
    sides = triangles[((fore + hand)[triangles] > 0.5).all(1)][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    way = _unit(wrist - elbow)
    first = np.cross(way, across)
    ring = np.stack([way, _unit(np.cross(first, way)), _unit(first)])
    more = wanted[2] / _girth(out, sides, wrist - 0.01 * way, ring)[1] - 1.0
    high = (out - wrist) @ way
    near = _smooth(-0.55 * float(np.linalg.norm(wrist - elbow)), -0.01, high) * (1.0 - _smooth(0.0, 0.7 * long, high))
    off = out - wrist - high[:, None] * way
    out += (np.clip(fore + hand - thumb, 0.0, 1.0) * near * more)[:, None] * off

    # The hand gets narrower towards the knuckles, and the fingers with it.
    sides = triangles[((hand - thumb)[triangles] > 0.5).all(1)][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    at = wrist + 0.97 * long * along
    breadth, girth = _girth(out, sides, at, frame)
    narrow = wanted[0] / breadth
    # A flat ring's girth is about twice its breadth and twice a share of its thickness: what is left is the thickness.
    thin = float(np.clip((wanted[1] - 1.64 * wanted[0]) / (girth - 1.64 * breadth), 0.8, 1.25))
    place = (out - wrist) @ frame.T
    part = _smooth(0.0, 0.85 * long, place[:, 0])
    moves = (part * (narrow - 1.0) * place[:, 1])[:, None] * frame[1] + (part * (thin - 1.0) * place[:, 2])[
        :, None
    ] * frame[2]
    # The thumb keeps its length: it goes along with its knuckle and gets as much thinner as the hand.
    root, tip = joints["ThumbProximal"], joints["ThumbDistal"]
    spot = frame @ (root - wrist)
    share = float(_smooth(0.0, 0.85 * long, spot[:1])[0])
    carried = share * ((narrow - 1.0) * spot[1] * frame[1] + (thin - 1.0) * spot[2] * frame[2])
    axis = _unit(tip - root)
    beside = out - root - ((out - root) @ axis)[:, None] * axis
    slim = 0.5 * (narrow + thin) - 1.0
    moves += thumb[:, None] * (carried + slim * beside - moves)
    return out + np.clip(hand, 0.0, 1.0)[:, None] * moves - vertices


RAISED = 0.008  # metres that the shoulders are higher with the arms as this body holds them than with hanging arms
ROOF = 0.010  # metres that `relief` puts on the skin there


def lowered(
    vertices: np.ndarray,
    triangles: np.ndarray,
    collar: np.ndarray,
    arm: np.ndarray,
    joints: tuple[np.ndarray, np.ndarray],
    height: float,
    far: float,
) -> np.ndarray:
    """How far each vertex moves to put the roof of a shoulder, ``far`` metres from the middle, at a height. MakeHuman's
    are drawn up by several centimetres, so that the outline runs level from the neck and then falls off a corner. The
    collarbone turns down around its inner end and takes the arm with it, which keeps its direction. ``collar`` and
    ``arm`` are how much of each vertex goes with them, and ``joints`` where they begin."""
    inside, shoulder = joints
    far *= np.sign(shoulder[0])
    sides = triangles[((collar + arm)[triangles] > 0.0).any(1)][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)

    def moved(angle: float) -> np.ndarray:
        cos, sin = np.cos(angle), np.sin(angle) * np.sign(shoulder[0])
        turn = np.array([[cos, sin, 0.0], [-sin, cos, 0.0], [0.0, 0.0, 1.0]]) - np.eye(3)
        return collar[:, None] * ((vertices - inside) @ turn.T) + arm[:, None] * (turn @ (shoulder - inside))

    def over(angle: float) -> float:
        a, b = ((vertices + moved(angle))[sides[:, i]] for i in range(2))
        cut = (a[:, 0] < far) != (b[:, 0] < far)
        a, b = a[cut], b[cut]
        if not len(a):
            raise ValueError(f"a shoulder has no skin {abs(far):.3f} m from the middle")
        return float((a[:, 1] + (far - a[:, 0]) / (b[:, 0] - a[:, 0]) * (b[:, 1] - a[:, 1])).max()) - height

    low, high = 0.0, np.radians(25.0)
    if over(low) <= 0.0:
        return np.zeros_like(vertices)
    for _ in range(4):  # nearly a straight line: a few steps of it are exact to a tenth of a millimetre
        angle = high - over(high) * (high - low) / (over(high) - over(low))
        low, high = high, float(np.clip(angle, 0.0, np.radians(25.0)))
        if abs(high - low) < 1e-5:
            break
    return moved(high)


def flanked(
    vertices: np.ndarray, triangles: np.ndarray, share: np.ndarray, hip: np.ndarray, knee: np.ndarray
) -> np.ndarray:
    """How far each vertex moves outwards to give both hips a person's outline. Seen from the front it runs nearly
    straight from the waist over the hip's bone to the middle of the thigh, with a shallow dip behind that bone.
    MakeHuman's men are caved in there, and more so with a raised thigh. ``share`` is how much of each vertex belongs to
    the trunk and the thighs, not to the arms; ``hip`` and ``knee`` are the left ones."""
    long = hip[1] - knee[1]
    steps = np.linspace(-0.6, 0.35, 77)  # from the middle of the thigh to the waist, in lengths of the thigh
    high, far = (vertices[:, 1] - hip[1]) / long, np.abs(vertices[:, 0])
    sides = triangles[(share[triangles] > 0.9).all(1)][:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2)
    level, off = (np.concatenate([v[sides[:, 0]], v[sides].mean(1)]) for v in (high, far))
    # The widest place at each height, and one step above and below it. This runs in every round of a fit: no loop.
    row = np.round((level - steps[0]) / (steps[1] - steps[0])).astype(int) + 1
    inside = (row >= 0) & (row < len(steps) + 2)
    widest = np.zeros(len(steps) + 2)
    np.maximum.at(widest, row[inside], off[inside])
    edge = np.maximum(np.maximum(widest[:-2], widest[1:-1]), widest[2:])
    corners: list[int] = []  # of a string around the outside
    for i in range(len(steps)):
        while len(corners) > 1:
            a, b = corners[-2:]
            if (edge[b] - edge[a]) * (steps[i] - steps[a]) > (edge[i] - edge[a]) * (steps[b] - steps[a]):
                break
            corners.pop()
        corners.append(i)
    dip = np.interp(steps, steps[corners], edge[corners]) - edge
    more = gaussian_filter1d(FLANK * dip, 3.0, mode="constant")
    within = np.clip(np.interp(high, steps, edge), 1e-6, None)
    bone = np.interp(high, [-1.0, 0.0], [knee[0], hip[0]])  # what lies further in than the bone stays
    part = np.clip((far - bone) / np.maximum(within - bone, 1e-6), 0.0, 1.0)
    moves = np.zeros_like(vertices)
    moves[:, 0] = np.sign(vertices[:, 0]) * np.interp(high, steps, more, 0.0, 0.0) * part * np.clip(share, 0.0, 1.0)
    return moves
