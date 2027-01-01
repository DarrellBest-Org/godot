"""The skin of a body, painted from where its bones are: colour, relief and shine, in the same units as the faces of
``person_skin``.

Palms and soles are pale and red, joints redder and creased, veins show where skin is thin, nails are plates of their
own. What is finer than the map (pores, and the net of furrows between them) is a small tile that repeats. Centimetres.
"""

from __future__ import annotations

from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from itertools import pairwise

import numpy as np
from ageing import years
from person import Person
from person_skin import BLOOD, SHADOW, YELLOW, Scatter, tone
from scipy import ndimage
from scipy.spatial import cKDTree
from skin_maps import QuickNoise, smooth

FINGERS = ("Thumb", "Index", "Middle", "Ring", "Little")
CHUNK = 400_000  # points painted at a time
WORKERS = 4
TILE = 512  # texels of the tile
TILE_SIZE = 2.4  # and its size where the map has its usual scale
CARRIED = 3.5  # over the ring of a neck a head has the body's own skin up to here, less and less of it
WHO = ("seed", "melanin", "redness", "freckles", "oil", "age", "hair_colour")  # what the painter asks of a person
# Log of colour against skin of the same tone.
NAIL, MOON, EDGE = np.array([0.02, 0.0, 0.03]), np.array([0.08, 0.20, 0.26]), np.array([0.20, 0.42, 0.46])


def _unit(v: np.ndarray) -> np.ndarray:
    return v / np.linalg.norm(v)


def _line(at: np.ndarray, points: np.ndarray, width: float) -> np.ndarray:
    """1 on a line through ``points``, falling to 0 beside it."""
    near = np.full(len(at), np.inf)
    for a, b in pairwise(points):
        run = b - a
        share = np.clip((at - a) @ run / (run @ run), 0.0, 1.0)
        near = np.minimum(near, ((at - a - share[:, None] * run) ** 2).sum(1))
    return np.exp(-near / width**2)


@dataclass
class Skin:
    """What ``Painter`` finds for some points. ``colour`` is the log of linear albedo, ``height`` in millimetres."""

    colour: np.ndarray
    height: np.ndarray
    rough: np.ndarray
    oil: np.ndarray
    cavity: np.ndarray

    def among(self, where: np.ndarray) -> Skin:
        """The same with nothing at the points between, where ``where`` is false."""
        out = []
        for values in (self.colour, self.height, self.rough, self.oil, self.cavity):
            whole = np.zeros((len(where), *values.shape[1:]), values.dtype)
            whole[where] = values
            out.append(whole)
        return Skin(*out)


@dataclass
class _Marks:
    """Sums over the parts of the body: creases (depth in mm), red and dark spots, veins, and where skin is thick."""

    crease: np.ndarray
    red: np.ndarray
    dark: np.ndarray
    vein: np.ndarray
    thick: np.ndarray  # palms and soles


class Painter:
    """``joints`` are in metres, named as Godot's humanoid bones, with "LeftToe1" to "RightToe5" for the middle joint of
    each toe. ``lean`` is 0 for heavy people to 1."""

    def __init__(self, joints: dict[str, np.ndarray], who: Person, female: bool, lean: float) -> None:
        self.joints = {name: 100.0 * at for name, at in joints.items()}
        self.who, self.female, self.lean, self.old = who, female, lean, years(who)
        self.noise = QuickNoise(who.seed)

    def __call__(self, points: np.ndarray, facing: np.ndarray, nail: np.ndarray, along: np.ndarray) -> Skin:
        """``nail`` is 1 on nails, and ``along`` how far a point of one is from its root (0) to its edge (1)."""
        parts = [slice(i, i + CHUNK) for i in range(0, len(points), CHUNK)]
        with ThreadPoolExecutor(WORKERS) as pool:
            done = list(pool.map(lambda k: self._paint(points[k], facing[k], nail[k], along[k]), parts))
        return Skin(*(np.concatenate([getattr(d, name) for d in done]) for name in Skin.__annotations__))

    # Places

    def _hand(self, p: np.ndarray, n: np.ndarray, side: str, out: _Marks) -> None:
        at = {name[len(side) :]: joint for name, joint in self.joints.items() if name.startswith(side)}
        wrist, long = at["Hand"], at["MiddleProximal"]
        here = np.flatnonzero(np.linalg.norm(p - (0.4 * wrist + 0.6 * long), axis=1) < 17.0)
        if not len(here):
            return
        p, n = p[here], n[here]
        ahead, across = long - wrist, at["LittleProximal"] - at["IndexProximal"]
        size, ahead = np.linalg.norm(ahead) / 9.0, _unit(ahead)
        top = _unit(np.cross(across, ahead))
        if top @ (at["MiddleDistal"] - long) > 0.0:
            top = -top  # fingers curl towards the palm
        across = _unit(np.cross(ahead, top))
        across *= np.sign(across @ (at["LittleProximal"] - at["IndexProximal"]))
        off = p - wrist
        inside = smooth(-1.5, 0.8, off @ ahead)
        crease, red, dark = np.zeros(len(p)), np.zeros(len(p)), np.zeros(len(p))
        wobble = 0.07 * self.noise(p, 1.7, 5.0) + 0.03 * self.noise(p, 5.0, 9.0)
        # Each point belongs to the finger it is nearest to.
        bones = {}
        for finger in FINGERS:
            names = (
                ("Metacarpal", "Proximal", "Distal") if finger == "Thumb" else ("Proximal", "Intermediate", "Distal")
            )
            chain = [at[finger + name] for name in names]
            bones[finger] = [*chain, at[finger + "Tip"]]
        away = np.stack([self._away(p, chain[1 if f == "Thumb" else 0 :]) for f, chain in bones.items()], 1)
        nearest, reach = away.argmin(1), away.min(1)
        palm = -(n @ top)
        for i, (finger, chain) in enumerate(bones.items()):
            mine = (nearest == i) * smooth(1.9, 1.3, reach / size)
            back = top
            if finger == "Thumb":  # its nail faces sideways
                back = _unit(top - 1.1 * across)
            for k, joint in enumerate(chain[:-1]):
                if finger == "Thumb" and k == 0:
                    continue
                way = _unit(chain[k + 1] - joint)
                step = (p - joint) @ way / size + wobble
                upper = _unit(back - (back @ way) * way)
                facing = n @ upper
                around = mine * np.exp(-((step / 0.9) ** 2))
                knuckle = k == 0 or (finger == "Thumb" and k == 1)
                red += (0.55 if knuckle else 0.42) * around * smooth(0.0, 0.7, facing)
                dark += 0.6 * around * smooth(0.1, 0.8, facing)
                if not knuckle:
                    folds = sum(
                        share * np.exp(-(((step - o) / 0.055) ** 2))
                        for o, share in ((-0.42, 0.45), (-0.2, 0.9), (0.02, 1.0), (0.22, 0.8), (0.42, 0.4))
                    )
                    crease += 0.16 * mine * folds * smooth(0.25, 0.8, facing)
                    under = np.exp(-(((step + 0.08) / 0.05) ** 2)) + 0.7 * np.exp(-(((step - 0.12) / 0.045) ** 2))
                    crease += 0.30 * mine * under * smooth(0.5, -0.2, facing)
                else:
                    # The crease where a finger leaves the palm lies well past its knuckle.
                    crease += 0.30 * mine * np.exp(-(((step - 1.9) / 0.06) ** 2)) * smooth(0.2, -0.4, facing)
                    crease += 0.06 * mine * np.abs(np.sin(step * 9.0 + 2.0 * wobble)) ** 6 * around
            tip = smooth(2.2, 0.4, np.linalg.norm(p - chain[-1], axis=1) / size)
            red += 0.45 * mine * tip
            if finger == "Thumb":
                share = (nearest == i) * smooth(3.4, 1.0, reach / size)
                palm = palm + share * (-(n @ back) - palm)
        flat = inside * smooth(-0.35, 0.55, palm + 0.12 * self.noise(p, 1.5, 12.0))
        # Lines of the palm, on a chart of it: 0 to 1 from the index to the little finger, and from wrist to knuckles.
        wide = np.linalg.norm(at["LittleProximal"] - at["IndexProximal"])
        first = (at["IndexProximal"] - wrist) @ across
        chart = np.stack([(off @ across - first) / wide, off @ ahead / (9.0 * size)], 1)
        chart += np.stack([0.03 * self.noise(p, 0.9, 3.0), 0.02 * self.noise(p, 1.1, 8.0)], 1)
        hollow = np.zeros(len(p))
        for line, width, deep in (
            (((1.12, 0.80), (0.75, 0.82), (0.40, 0.92), (0.16, 1.08)), 0.014, 1.0),
            (((-0.22, 0.74), (0.20, 0.72), (0.60, 0.62), (0.95, 0.50)), 0.014, 0.9),
            (((-0.22, 0.76), (0.08, 0.66), (0.24, 0.45), (0.26, 0.22), (0.18, 0.05)), 0.015, 1.0),
            (((0.52, 0.12), (0.48, 0.40), (0.44, 0.72)), 0.010, 0.35),
        ):
            hollow = np.maximum(hollow, deep * _line(chart, np.array(line), width))
        crease += 0.40 * hollow * flat * smooth(1.2, 1.7, reach / size)
        for where in (-0.25, 0.45):
            crease += (
                0.22 * np.exp(-(((off @ ahead + where + 2.0 * wobble) / 0.055) ** 2)) * smooth(0.2, 0.7, -(n @ top))
            )
        flush = 0.42 + 0.30 * smooth(0.45, 0.15, chart[:, 1]) + 0.25 * smooth(0.65, 0.95, chart[:, 1])
        red += flat * flush
        vessels = self._vessels(p, ahead, 0.95, 40.0)
        out.vein[here] += (
            1.1
            * vessels
            * inside
            * smooth(0.2, 0.7, n @ top)
            * smooth(1.0, 1.8, reach / size)
            * (0.3 + 0.7 * self.lean)
        )
        out.crease[here] += crease
        out.red[here] += red
        out.dark[here] += dark * (1.0 - flat)
        out.thick[here] = np.maximum(out.thick[here], flat)

    def _foot(self, p: np.ndarray, n: np.ndarray, side: str, out: _Marks) -> None:
        ankle, ball = self.joints[side + "Foot"], self.joints[side + "Toes"]
        here = np.flatnonzero((np.linalg.norm(p - ball, axis=1) < 24.0) & (p[:, 1] < ankle[1] + 6.0))
        if not len(here):
            return
        p, n = p[here], n[here]
        ahead = _unit((ball - ankle) * [1.0, 0.0, 1.0])
        low = smooth(ankle[1] + 1.0, ankle[1] - 3.0, p[:, 1])
        sole = low * smooth(0.2, 0.75, -n[:, 1])
        step = (p - ball) @ ahead
        wobble = 0.10 * self.noise(p, 1.3, 4.0)
        crease, red = np.zeros(len(p)), 0.50 * sole
        toes = np.stack([self.joints[f"{side}Toe{i}"] for i in range(1, 6)])
        away = np.linalg.norm(p[:, None] - toes, axis=2)
        nearest, reach = away.argmin(1), away.min(1)
        bend = (p - toes[nearest]) @ ahead + wobble
        upper = smooth(0.2, 0.7, n[:, 1]) * smooth(2.0, 1.2, reach)
        for o in (-0.22, 0.0, 0.2):
            crease += 0.16 * upper * np.exp(-(((bend - o) / 0.055) ** 2))
        red += 0.50 * upper + 0.50 * low * smooth(0.5, 3.0, step)
        heel = smooth(5.0, 1.5, np.linalg.norm(p - (ankle * [1, 0, 1] - 4.0 * ahead + [0.0, 2.0, 0.0]), axis=1))
        red += 0.55 * heel
        for o, share in ((-1.0, 0.6), (-3.6, 0.5), (-6.5, 0.35)):
            crease += 0.20 * share * sole * np.exp(-(((step - o + 4.0 * wobble) / 0.07) ** 2))
        # Where the foot bends up.
        for o in (0.0, 0.8):
            front = smooth(0.3, 0.8, n @ ahead)
            crease += 0.09 * front * np.exp(-(((p[:, 1] - ankle[1] - o + 2.0 * wobble) / 0.08) ** 2))
        vessels = self._vessels(p, ahead, 0.8, 60.0)
        out.vein[here] += (
            0.9 * vessels * low * smooth(0.3, 0.8, n[:, 1]) * smooth(1.6, 2.6, reach) * (0.3 + 0.7 * self.lean)
        )
        out.crease[here] += crease
        out.red[here] += red
        out.dark[here] += 0.5 * upper
        out.thick[here] = np.maximum(out.thick[here], sole)

    def _limbs(self, p: np.ndarray, n: np.ndarray, side: str, out: _Marks) -> None:
        shoulder, elbow, wrist = (self.joints[side + name] for name in ("UpperArm", "LowerArm", "Hand"))
        lower = _unit(wrist - elbow)
        back = _unit(np.cross(np.cross(lower, _unit(shoulder - elbow)), lower))
        if back[2] > 0.0:
            back = -back
        here = np.flatnonzero(self._away(p, [elbow, wrist]) < 9.0)
        q, m = p[here], n[here]
        step, behind = (q - elbow) @ lower, m @ back
        around = np.exp(-((step / 3.2) ** 2))
        wobble = self.noise(q, 0.8, 2.0)
        out.red[here] += 0.50 * around * smooth(0.2, 0.8, behind)
        out.dark[here] += 0.8 * around * smooth(0.3, 0.9, behind)
        wrinkles = np.abs(np.sin(step * 5.5 + 2.2 * wobble)) ** 8
        out.crease[here] += 0.14 * around * wrinkles * smooth(0.45, 0.9, behind)
        for o, share in ((-0.4, 1.0), (0.7, 0.6)):
            inner = np.exp(-(((step - o + 0.35 * wobble) / 0.07) ** 2)) * smooth(0.45, 0.85, -behind)
            out.crease[here] += 0.12 * share * inner
        length = np.linalg.norm(wrist - elbow)
        inside = smooth(-3.0, 0.0, step) * smooth(length + 0.5, length - 1.5, step) * smooth(0.1, 0.7, -behind)
        out.vein[here] += self._vessels(q, lower, 0.62, 20.0) * inside * (0.35 + 0.65 * self.lean)

        hip, knee, ankle = (self.joints[side + name] for name in ("UpperLeg", "LowerLeg", "Foot"))
        here = np.flatnonzero(self._away(p, [0.75 * knee + 0.25 * hip, ankle]) < 11.0)
        q, m = p[here], n[here]
        way = _unit(hip - ankle)
        front = _unit(np.array([0.0, 0.0, 1.0]) - way[2] * way)
        step, ahead = (q - knee) @ way, m @ front
        wobble = self.noise(q, 0.6, 7.0)
        around = np.exp(-(((step - 0.5) / 4.0) ** 2))
        out.red[here] += 0.32 * around * smooth(0.3, 0.9, ahead)
        out.dark[here] += 0.5 * around * smooth(0.4, 0.9, ahead)
        wrinkles = np.abs(np.sin(step * 3.6 + 2.4 * wobble)) ** 8
        out.crease[here] += 0.10 * around * wrinkles * smooth(0.5, 0.9, ahead)
        for o in (-0.8, 0.6):
            out.crease[here] += 0.10 * np.exp(-(((step - o + 0.6 * wobble) / 0.09) ** 2)) * smooth(0.5, 0.9, -ahead)
        out.vein[here] += 0.35 * self._vessels(q, way, 0.4, 70.0) * smooth(-0.2, 0.6, -ahead)

    @staticmethod
    def _away(p: np.ndarray, chain: list[np.ndarray]) -> np.ndarray:
        """How far points are from a chain of bones."""
        near = np.full(len(p), np.inf)
        for a, b in pairwise(chain):
            run = b - a
            share = np.clip((p - a) @ run / (run @ run), 0.0, 1.0)
            near = np.minimum(near, np.linalg.norm(p - a - share[:, None] * run, axis=1))
        return near

    def _vessels(self, p: np.ndarray, way: np.ndarray, often: float, offset: float) -> np.ndarray:
        """Wandering lines that mostly run along ``way``."""
        q = p - 0.72 * (p @ way)[:, None] * way
        bent = self.noise(q, often, offset) + 0.25 * self.noise(p, 2.2 * often, offset + 3.0)
        shown = smooth(-0.25, 0.35, self.noise(p, 0.35 * often, offset + 9.0))
        return np.exp(-((bent / (0.13 * often)) ** 2)) * shown

    def _paint(self, p: np.ndarray, n: np.ndarray, nail: np.ndarray, along: np.ndarray) -> Skin:
        who, noise, old = self.who, self.noise, self.old
        pale = 1.0 - who.melanin
        at = _Marks(*(np.zeros(len(p)) for _ in range(5)))
        for side in ("Left", "Right"):
            self._limbs(p, n, side, at)
            self._hand(p, n, side, at)
            self._foot(p, n, side, at)
        skin = 1.0 - nail

        wide, mid, small = noise.octaves(p, 0.16, 2), noise.octaves(p, 0.7, 2), noise.octaves(p, 2.6, 2)
        grain, patches = noise.octaves(p, 7.0, 2), noise.octaves(p, 1.5, 3)

        # Pigment, in the units of who.melanin. Thick skin has little of it, whoever it belongs to.
        thick = 0.9 * at.thick
        melanin = who.melanin + (1.0 + 0.7 * old) * (0.045 * wide + 0.035 * mid + 0.025 * small + 0.03 * grain)
        melanin += (0.02 + 0.5 * who.melanin * (1.1 - who.melanin)) * at.dark
        neck, hand = self.joints["Neck"], np.abs(p[:, 0]) - 1.6 * abs(self.joints["LeftUpperArm"][0])
        melanin += 0.05 * pale * smooth(0.0, 14.0, hand) * smooth(-0.6, 0.6, n[:, 1] + 0.3)  # sun, on the forearms
        melanin = melanin + thick * (0.04 + 0.42 * who.melanin - melanin)
        spots, raised = self._spots(p, neck)
        melanin += spots * skin * (1.0 - at.thick)

        mottled = 0.24 * noise.octaves(p, 1.1, 2) + 0.22 * noise.octaves(p, 2.4, 2) + 0.18 * noise.octaves(p, 5.0, 2)
        blood = 0.08 + 0.16 * who.redness + (0.55 + 0.6 * who.redness) * at.red
        blood += (
            (0.7 + 0.6 * who.redness) * mottled * (1.0 + 0.8 * at.thick) + 0.12 * patches + 0.12 * mid + 0.09 * grain
        )
        yellow = 0.05 + 0.12 * wide + 0.09 * mid + 0.07 * small + 0.10 * grain + 0.35 * at.thick + 0.12 * old

        # Relief.
        deep = at.crease * (0.75 + 0.6 * old) * np.clip(0.9 + 0.6 * noise(p, 1.4, 6.0), 0.3, 1.4) * skin
        net = np.abs(noise.octaves(p, 5.2, 2)) ** 0.5
        height = 0.06 * grain + 0.09 * small - deep + raised * skin
        height += (0.45 * at.vein * self.lean + 0.08 * net * (1.0 + old)) * skin
        cavity = np.clip(1.0 - 1.5 * deep, 0.35, 1.0)

        colour = tone(np.clip(melanin, -0.05, 1.5))
        colour += (np.clip(blood, -0.3, 2.2) * (1.0 - 0.72 * who.melanin * (1.0 - 0.4 * at.thick)))[:, None] * BLOOD
        colour += (yellow * (1.0 - 0.6 * who.melanin))[:, None] * YELLOW
        colour += (np.clip(at.vein, 0.0, 1.0) * 1.1 * pale * skin)[:, None] * SHADOW
        colour -= deep[:, None] * np.array([0.9, 1.35, 1.35]) + (0.05 * grain)[:, None]
        colour += self._hairs(p, n, at)[:, None] * SHADOW

        rough = 0.60 + 0.05 * mid + 0.07 * patches + 0.12 * grain - 0.04 * at.thick + 0.05 * at.dark
        oil = np.clip(0.12 + 0.3 * who.oil + 0.15 * wide - 0.15 * old, 0.0, 1.0)

        if nail.any():
            plate = tone(np.array([0.10 + 0.50 * who.melanin]))[0] + 0.45 * BLOOD + NAIL
            ridge = noise(p, 6.0, 3.0)
            moon, edge = smooth(0.24, 0.12, along), smooth(0.86, 0.92, along)
            shown = plate + moon[:, None] * (MOON - NAIL) + edge[:, None] * (EDGE - NAIL) + 0.05 * ridge[:, None]
            rim = np.clip(4.0 * nail * (1.0 - nail), 0.0, 1.0)  # skin folds over its border
            colour = colour + nail[:, None] * (shown - colour) - (0.22 * rim)[:, None] * np.array([0.7, 1.2, 1.2])
            height = height * skin - 0.22 * rim + 0.012 * ridge * nail
            cavity = np.minimum(cavity, 1.0 - 0.35 * rim)
            rough += nail * (0.34 - rough)
            oil = oil * skin
        return Skin(*(x.astype(np.float32) for x in (colour, height, rough, oil, cavity)))

    def _spots(self, p: np.ndarray, neck: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """Freckles on arms and shoulders, moles anywhere: melanin, and how far they stand out (mm)."""
        frayed = self.noise.octaves(p, 6.0, 2)
        sun = smooth(neck[1] - 32.0, neck[1] - 6.0, p[:, 1]) + smooth(20.0, 45.0, np.abs(p[:, 0]))
        sun = np.clip(sun, 0.0, 1.0) * smooth(-0.6, 0.5, self.noise.octaves(p, 0.4, 2))
        out = np.zeros(len(p), np.float32)
        for i, (spacing, size) in enumerate(((0.55, 0.09), (0.9, 0.14))):
            away, dice = Scatter(self.who.seed + 81 + i)(p, spacing)
            spot = 1.0 - smooth(0.35, 1.15, away / (size * (0.55 + 0.75 * dice[:, 1])) + 0.5 * frayed)
            there = smooth(0.0, 0.15, 2.4 * self.who.freckles * (0.1 + sun) - 0.8 * dice[:, 0])
            out = np.maximum(out, spot * there * (0.35 + 0.65 * dice[:, 2]))
        out *= 0.04 + 0.28 * self.who.freckles
        away, dice = Scatter(self.who.seed + 91)(p, 6.0)
        mole = (dice[:, 0] < 0.8) * (1.0 - smooth(0.4, 1.15, away / (0.10 + 0.14 * dice[:, 1] ** 2) + 0.25 * frayed))
        return out + mole * (0.16 + 0.28 * dice[:, 2]), 0.3 * (dice[:, 2] > 0.5) * mole

    def _hairs(self, p: np.ndarray, n: np.ndarray, at: _Marks) -> np.ndarray:
        """Roots of the short hair on forearms and shins, as dots."""
        knee, elbow = self.joints["LeftLowerLeg"][1], abs(self.joints["LeftLowerArm"][0])
        where = smooth(knee + 6.0, knee - 6.0, p[:, 1]) + smooth(elbow - 4.0, elbow + 5.0, np.abs(p[:, 0]))
        where = np.clip(where, 0.0, 1.0) * (1.0 - at.thick) * np.clip(1.0 - 2.0 * at.red, 0.0, 1.0)
        away, dice = Scatter(self.who.seed + 101)(p, 0.32)
        dots = np.exp(-((away / 0.035) ** 2)) * (dice[:, 0] < 0.8)
        dark = 1.0 - float(smooth(0.0, 0.35, np.mean(self.who.hair_colour)))
        return dots * where * dark * (0.15 if self.female else 0.9)


def nails(points: np.ndarray, drawn: np.ndarray, tips: np.ndarray, before: np.ndarray) -> np.ndarray:
    """How far each point is along its nail, 0 at the root to 1 at the free edge. ``drawn`` says where nails are,
    ``tips`` are the ends of fingers and toes and ``before`` the joint before each."""
    out = np.zeros(len(points), np.float32)
    on = np.flatnonzero(drawn > 0.02)
    near = cKDTree(100.0 * tips).query(points[on])[1]
    for i in range(len(tips)):
        mine = on[near == i]
        sure = mine[drawn[mine] > 0.5]
        if len(sure) > 8:
            way = _unit(tips[i] - before[i])
            low, high = np.percentile(points[sure] @ way, (1, 99))
            out[mine] = np.clip((points[mine] @ way - low) / (high - low), 0.0, 1.0)
    return out


def tile(seed: int) -> np.ndarray:
    """A normal map (8 bits) of pores and the furrows between them that repeats in both directions."""
    rng = np.random.default_rng(seed)
    cells = int((TILE_SIZE / 0.085) ** 2)
    seeds = rng.random((cells, 2)) * TILE
    grid = np.stack(np.meshgrid(np.arange(TILE) + 0.5, np.arange(TILE) + 0.5), -1).reshape(-1, 2)
    near = cKDTree(seeds, boxsize=TILE).query(grid, k=2)[0]
    one = 0.085 / TILE_SIZE * TILE
    height = -np.exp(-(((near[:, 1] - near[:, 0]) / (0.28 * one)) ** 2)) * 0.05
    height -= (
        np.exp(-((near[:, 0] / (0.18 * one)) ** 2))
        * 0.05
        * rng.random(cells)[cKDTree(seeds, boxsize=TILE).query(grid)[1]]
    )
    height = ndimage.gaussian_filter(height.reshape(TILE, TILE), 1.2, mode="wrap") * 0.1  # cm
    step = TILE_SIZE / TILE
    right = (np.roll(height, -1, 1) - np.roll(height, 1, 1)) / (2.0 * step)
    down = (np.roll(height, -1, 0) - np.roll(height, 1, 0)) / (2.0 * step)
    normal = np.stack([-right, down, np.ones_like(height)], -1)
    normal /= np.linalg.norm(normal, axis=-1, keepdims=True)
    return np.round(normal * 127.5 + 127.5).astype(np.uint8)


def at_ring(
    skin: Skin, height: np.ndarray, aside: np.ndarray, angle: np.ndarray, rough: float, turns: int = 128
) -> Callable[[np.ndarray], np.ndarray]:
    """The mean colour (linear) of the skin by angle around the ring where a head goes on. Skin is not changed up to
    there: a head's neck carries the same pattern on (``carried_on``), and a band without any would show as a line.
    Over ``CARRIED`` above the ring it runs into that one colour, for the plain head that goes with the body. The
    points' ``height`` over the ring, distance from the neck's axis and ``angle`` around it."""
    band = (height > -2.5) & (height < 0.1) & (aside < 9.0)
    part = ((angle[band] / (2.0 * np.pi) + 0.5) * turns).astype(int) % turns
    count = np.bincount(part, minlength=turns).astype(float)
    sums = np.stack([np.bincount(part, skin.colour[band, i], turns) for i in range(3)], 1)
    blur = [ndimage.gaussian_filter1d(x, turns / 16.0, axis=0, mode="wrap") for x in (sums, count)]
    ring = blur[0] / np.maximum(blur[1], 1e-6)[:, None]
    even = np.linspace(-np.pi, np.pi, turns, endpoint=False)

    def colour(angle: np.ndarray) -> np.ndarray:
        return np.stack([np.interp(angle, even, ring[:, i], period=2.0 * np.pi) for i in range(3)], 1)

    share = smooth(0.5, CARRIED, height).astype(np.float32)
    skin.colour += share[:, None] * (colour(angle) - skin.colour)
    skin.height *= 1.0 - share
    skin.rough += share * (rough - skin.rough)
    skin.oil *= 1.0 - share
    skin.cavity += share * (1.0 - skin.cavity)
    return lambda angle: np.exp(colour(angle))


def recipe(painter: Painter, place: np.ndarray) -> dict:
    """What ``carried_on`` needs, for a JSON file. ``place`` (3 x 4) takes the file's points to the painter's."""
    return {
        "who": {name: getattr(painter.who, name) for name in WHO},
        "female": painter.female,
        "lean": round(painter.lean, 4),
        "joints": {name: (0.01 * at).round(5).tolist() for name, at in painter.joints.items()},
        "place": place.round(7).tolist(),
    }


def carried_on(recipe: dict, points: np.ndarray) -> Skin:
    """The skin of a body at points beyond its edge, in the space of the file that the recipe is in."""
    place = np.array(recipe["place"], float)
    joints = {name: np.array(at, float) for name, at in recipe["joints"].items()}
    painter = Painter(joints, Person(**recipe["who"]), recipe["female"], recipe["lean"])
    at = points @ place[:, :3].T + place[:, 3]
    none = np.zeros(len(at), np.float32)
    return painter(at, np.tile([0.0, 0.0, 1.0], (len(at), 1)), none, none)
