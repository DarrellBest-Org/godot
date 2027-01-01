"""Builds a whole body from measurements: ``body.glb`` (skin on a skeleton with the bone names of Godot's humanoid
profile), ``suit.glb`` (a plain shirt and shorts for it, as a part for AaaWardrobe), ``body.json`` (what AaaBodySliders
needs and the skin that the suit covers) and ``neck.json`` (the ring where a head of build_head.py goes on).

    python build_body.py <out dir> --sex female [--measure stature=1.70 weight=62 ...] [--person people/long.json]
    python build_head.py <ICT-FaceKit/FaceXModel> <head dir> --person people/long.json --neck <out dir>/neck.json

The skin is painted for the person (``body_skin.py``): ``body_albedo.jpg``, ``body_normal.png``, ``body_surface.jpg``
and ``pore_normal.png``, the tile for what is too fine for them. Their tone, redness, freckles, oil and age count.

Measurements that are not given are what people with the given ones have on average (``tape.py`` lists them; metres and
kilograms). The sliders ``height`` and ``weight`` go from the 5th to the 95th percentile of that sex, weight at the same
height; the others change one measurement as far as it varies among people of the same height and weight. The mesh and
its shapes are MakeHuman's (``make_human.py``, CC0). Needs numpy and scipy, not Blender. Same inputs, same files.
"""

from __future__ import annotations

import argparse
import json
import os
import struct
from collections.abc import Callable
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from pathlib import Path

# Bodies are fitted side by side; numpy's own threads would only fight over the same cores. Before numpy is loaded.
os.environ.setdefault("OPENBLAS_NUM_THREADS", "1")

import anatomy
import bending
import body_maps
import body_skin
import godot_import
import make_human
import numpy as np
import person
import person_skin
import solids
import tape
import thinner
from PIL import Image
from scipy.optimize import least_squares
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree
from scipy.spatial.transform import Rotation

# Shapes the fit may use, with the slider and the measurement that each stands for.
PAIRS = {
    "chest": (("torso/measure-bust-circ",), "chest"),
    "waist": (("torso/measure-waist-circ",), "waist"),
    "hips": (("torso/measure-hips-circ",), "hips"),
    "thighs": (("legs/measure-thigh-circ",), "thigh"),
    "calves": (("legs/measure-calf-circ",), "calf"),
    "neck": (("neck/measure-neck-circ",), "neck"),
    "thigh_length": (("legs/measure-upperleg-height",), "crotch_height"),
    "shin_length": (("legs/measure-lowerleg-height",), "knee_height"),
    "upper_arm_length": (("arms/measure-upperarm-length",), "span"),
    "lower_arm_length": (("arms/measure-lowerarm-length",), "span"),
    "torso_length": (("torso/measure-napetowaist-dist",), "stature"),
    "hands": (("hands/l-hand-scale", "hands/r-hand-scale"), "hand"),
    "depth": (("torso/torso-scale-depth",), "chest_depth"),
    "feet": (("feet/l-foot-scale", "feet/r-foot-scale"), "foot"),
}
LOOKS = {"shoulders": "torso/measure-shoulder-dist", "arms": "arms/measure-upperarm-circ"}  # not measured
FITTED = (
    "stature",
    "weight",
    "chest",
    "waist",
    "hips",
    "thigh",
    "calf",
    "neck",
    "crotch_height",
    "knee_height",
    "span",
    "hand",
    "foot",
    "chest_depth",
)
REACH = 1.645  # standard deviations from the middle to the 5th and 95th percentile
CLOSE = {"stature": 4.0, "weight": 2.0}  # these two count this much more than the others
KEEP = 0.12  # pull towards the plain body: of two that measure the same, the less changed one
RING = 0.35  # where between the neck's joint and the head's the head is put on
STILL = 0.035  # metres around the ring over which it stops changing shape, so that any head goes on any body
# How far down the arm the sleeve goes (0 shoulder, 1 elbow), and how wide the collar is (metres).
SUITS = {"shirt": (0.45, 0.095), "vest": (0.02, 0.125)}
CLOTH = 0.003  # metres that the suit stands off the skin
APART = 0.001  # metres that the cloth of each leg stays away from the middle
ARM = ("Shoulder", "Arm", "Hand", "Thumb", "Index", "Middle", "Ring", "Little")  # in the names of its bones
# The size of a head against the face kit's, which is the mean of women and men (head length and breadth of the survey).
HEAD = {"female": 0.975, "male": 1.025}
HANGS = 65.0  # degrees that the arms hang down from the T pose when hair is laid on the shoulders
ARM = ("UpperArm", "LowerArm", "Hand", "Thumb", "Index", "Middle", "Ring", "Little")
ROUGH = 0.6
MAP = 4096  # texels
# Lighter versions of the body: triangles of the skin and of the plain head above it, for a close-up, the usual view of
# a game, somebody a few metres away and somebody far away. The full one stays what they are made from.
LEVELS = ((50000, 20000), (25000, 10000), (11000, 4500), (3500, 1500))
SUIT_LEVELS = ((20000,), (20000,), (4500,), (1500,))
# They are judged with these joints bent, both sides at once and each row in one go.
BENT = (("elbow_140", "knee_140"), ("elbow_90", "knee_90"), ("arm_up", "hip_front"), ("arm_front", "hip_side"),
        ("wrist_90", "foot_down"))  # fmt: skip
GROWN = ("weight_up", "muscle_up")  # and with these shapes on


@dataclass(frozen=True)
class Mesh:
    """A surface with a vertex for each pair of a point and its place on the texture."""

    points: np.ndarray  # which vertices of ``Maker.whole``
    uvs: np.ndarray
    triangles: np.ndarray


def mesh(faces: list[tuple[list[int], list[int]]], uvs: np.ndarray) -> Mesh:
    corners, places = [], []
    for polygon, uv in faces:
        for i in range(1, len(polygon) - 1):
            corners += [polygon[0], polygon[i], polygon[i + 1]]
            places += [uv[0], uv[i], uv[i + 1]]
    pairs, index = np.unique(np.stack([corners, places], 1), axis=0, return_inverse=True)
    uvs = uvs[pairs[:, 1]] * [1.0, -1.0] + [0.0, 1.0]  # glTF counts from the top
    return Mesh(pairs[:, 0], uvs, index.reshape(-1, 3))


def normals(vertices: np.ndarray, triangles: np.ndarray) -> np.ndarray:
    a, b, c = (vertices[triangles[:, i]] for i in range(3))
    face = np.cross(b - a, c - a)
    out = np.zeros_like(vertices)
    for i in range(3):
        np.add.at(out, triangles[:, i], face)
    return out / np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-12)


class Maker:
    """Finds the body with given measurements."""

    def __init__(self, sex: str) -> None:
        self.sex, self.survey, self.rig = sex, tape.Survey.load(sex), make_human.rig()
        base = make_human.base()
        polygons = [corners for corners, _ in base.faces["body"]]
        self.triangles = np.array([[p[0], p[i], p[i + 1]] for p in polygons for i in range(1, len(p) - 1)])
        self.skin = np.unique(self.triangles)
        tights = np.array([corners for corners, _ in base.faces["helper-tights"]])
        self.tights = np.concatenate([tights[:, [0, 1, 2]], tights[:, [0, 2, 3]]])
        parts = np.array(self.rig.names)[self.rig.weights.argmax(1)]
        joints = dict(zip(self.rig.names, self.rig.heads, strict=True))
        middle = self.skin[np.abs(base.vertices[self.skin, 0]) < 1e-5]
        self.tape = tape.Tape(self.triangles, parts, joints, middle)
        # The skin that is saved is finer than the one that is measured, which is its first vertices.
        self.finer = anatomy.Finer(base.faces["body"], len(base.vertices), len(base.uvs))
        self.fine = mesh(self.finer.polygons(), self.finer.uvs(base.uvs))
        self.fine_triangles = self.fine.points[self.fine.triangles]
        self.weights = self.finer.spread(self.rig.weights)
        self.cloth = base.group("helper-tights")
        self.finer_cloth = anatomy.Finer(base.faces["helper-tights"], len(base.vertices), len(base.uvs))
        sides = self.finer.edges
        self.links = np.concatenate([sides, sides[:, ::-1]])
        arms = [any(part in name for part in ARM) for name in self.rig.names]
        self.trunk = 1.0 - self.rig.weights[:, arms].sum(1)
        self.hands = []  # the shares of the forearm, the hand and the thumb, for each side
        self.girdles = []  # for each side how much of a vertex goes with the collarbone, and how much with the arm
        for side in ("Left", "Right"):
            collar = self.rig.names.index(side + "Shoulder")
            arm = [i for i in bending.below(self.rig.names, self.rig.parents, side + "Shoulder") if i != collar]
            share = self.rig.weights[:, arm].sum(1)
            marks = ((self.rig.heads[arm] > 0.0).any(0) | (self.rig.tails[arm] > 0.0).any(0)) & ~np.isin(
                np.arange(len(share)), self.skin
            )  # the points that say where the joints are
            self.girdles.append((np.where(marks, 0.0, self.rig.weights[:, collar]), np.where(marks, 1.0, share)))
            shares = []
            for root in ("LowerArm", "Hand", "ThumbProximal"):
                held = bending.below(self.rig.names, self.rig.parents, side + root)
                held = held if root != "LowerArm" else [self.rig.names.index(side + root)]
                own = (self.rig.heads[held] > 0.0).any(0) | (self.rig.tails[held] > 0.0).any(0)
                own &= ~np.isin(np.arange(len(share)), self.skin)
                shares.append(np.where(own & (root != "LowerArm"), 1.0, self.rig.weights[:, held].sum(1)))
            self.hands.append(tuple(shares))

    def smooth(self, plain: np.ndarray, fat: float, muscle: float) -> tuple[np.ndarray, np.ndarray, Callable]:
        """The body's vertices and normals before our anatomy is put on them, and what puts it on."""
        joints = dict(zip(self.rig.names, self.rig.heads @ plain, strict=True))
        plain = anatomy.fair(plain, self.links, joints)
        facing = normals(plain, self.triangles)
        out = self.finer.rounded(plain, facing)
        who = anatomy.Build(self.sex == "female", fat, muscle)
        skin = anatomy.Skin(plain[self.skin], facing[self.skin])
        return out, normals(out, self.fine_triangles), lambda at, facing: anatomy.relief(at, facing, skin, joints, who)

    def whole(self, plain: np.ndarray, fat: float, muscle: float) -> np.ndarray:
        """A body from ``body`` with all its vertices and our anatomy. What it wears goes over the bones and across the
        hollows."""
        out, facing, relief = self.smooth(plain, fat, muscle)
        skin = np.concatenate([self.skin, np.arange(len(plain), len(out))])
        raised = relief(out[skin], facing[skin])
        near, which = cKDTree(out[skin]).query(plain[self.cloth], k=6)
        share = 1.0 / (near + 0.005)
        lifted = (np.maximum(raised, 0.0)[which] * share).sum(1) / share.sum(1)
        out[self.cloth] += lifted[:, None] * normals(plain, self.tights)[self.cloth]
        out[skin] += raised[:, None] * facing[skin]
        return out

    def dressed(self, whole: np.ndarray) -> np.ndarray:
        """``whole`` and behind it the tights' new vertices, which make them as fine as the skin."""
        plain = whole[: self.finer.before]
        return np.concatenate([whole, self.finer_cloth.rounded(plain, normals(plain, self.tights))[len(plain) :]])

    def measure(self, whole: np.ndarray) -> dict[str, float]:
        return self.tape(whole[: self.finer.before], self.survey)

    def fatness(self, found: dict[str, float]) -> float:
        usual = self.survey.given(stature=found["stature"])["weight"]
        return (found["weight"] - usual) / self.survey.left("weight", "stature")

    def body(self, settings: np.ndarray) -> np.ndarray:
        pairs = {file: float(x) for (files, _), x in zip(PAIRS.values(), settings[3:], strict=True) for file in files}
        out = make_human.person(self.sex, *settings[:3], pairs)
        joints = dict(zip(self.rig.names, self.rig.heads @ out, strict=True))
        shown = np.zeros(len(out), bool)  # the points that say where the joints are stay
        shown[self.skin] = shown[self.cloth] = True
        moves = np.zeros_like(out)
        for side in ("Left", "Right"):
            share = np.where(shown, self.rig.weights[:, self.rig.names.index(side + "UpperLeg")], 0.0)
            hip, knee = joints[side + "UpperLeg"], joints[side + "LowerLeg"]
            moves += anatomy.laid(out, self.triangles, share, hip, knee, float(settings[0]))
        hip, knee = joints["LeftUpperLeg"], joints["LeftLowerLeg"]
        moves += anatomy.flanked(out, self.triangles, self.trunk * shown, hip, knee)
        out = out + moves
        out -= [0.0, out[self.skin, 1].min(), 0.0]
        joints = dict(zip(self.rig.names, self.rig.heads @ out, strict=True))
        usual = self.survey.given(stature=float(out[self.skin, 1].max()))
        lower = np.zeros_like(out)
        for side, (collar, arm) in zip(("Left", "Right"), self.girdles, strict=True):
            ends = joints[side + "Shoulder"], joints[side + "UpperArm"]
            high, far = usual["shoulder_height"] + anatomy.RAISED - anatomy.ROOF, 0.5 * usual["shoulder_breadth"]
            lower += anatomy.lowered(out, self.triangles, collar, arm, ends, high, far)
        out = out + lower
        a, b, c = (out[self.triangles[:, i]] for i in range(3))
        heavy = float(abs((a * np.cross(b, c)).sum() / 6.0)) * tape.DENSITY
        joints = dict(zip(self.rig.names, self.rig.heads @ out, strict=True))
        reach = float(np.linalg.norm(out[self.tape.hand] - joints["LeftHand"], axis=1).max())
        usual = self.survey.given(stature=float(out[self.skin, 1].max()), weight=heavy, hand=reach)
        wanted = usual["hand_breadth"], usual["hand_girth"], usual["wrist"]
        for side, shares in zip(("Left", "Right"), self.hands, strict=True):
            own = {name[len(side) :]: at for name, at in joints.items() if name.startswith(side)}
            out = out + anatomy.handed(out, self.triangles, shares, own, wanted)
        return out

    def fit(self, wanted: dict[str, float], start: np.ndarray | None = None) -> tuple[np.ndarray, dict[str, float]]:
        """The settings of the body that comes closest, and what it measures."""
        plain = np.array([0.5, 0.5, 0.5] + [0.0] * len(PAIRS))
        step = np.array([self.survey.deviation(name) / CLOSE.get(name, 1.0) for name in FITTED]) * 0.1
        goal = np.array([wanted[name] for name in FITTED])

        def off(settings: np.ndarray) -> np.ndarray:
            found = self.tape(self.body(settings), self.survey)
            return np.concatenate(
                [(np.array([found[name] for name in FITTED]) - goal) / step, KEEP * (settings - plain)]
            )

        low = np.array([0.0] * 3 + [-1.0] * len(PAIRS))
        first = np.clip(plain if start is None else start, low + 1e-3, 1.0 - 1e-3)
        for _ in range(2):  # the second time knowing what our anatomy adds
            result = least_squares(off, first, bounds=(low, 1.0), diff_step=0.02, x_scale=1.0, max_nfev=14)
            first = np.clip(result.x, low + 1e-3, 1.0 - 1e-3)
            plain_body = self.body(result.x)
            before = self.tape(plain_body, self.survey)
            found = self.measure(self.whole(plain_body, self.fatness(before), result.x[0]))
            goal = np.array([wanted[name] - found[name] + before[name] for name in FITTED])
        return result.x, found


def _fit(sex: str, given: dict[str, float], start: np.ndarray) -> tuple[np.ndarray, dict[str, float]]:
    maker = Maker(sex)
    return maker.fit(maker.survey.given(**given), start)


def sliders(maker: Maker, settings: np.ndarray, measured: dict[str, float]) -> tuple[np.ndarray, dict[str, np.ndarray]]:
    """The body, and for each of its shapes how far it moves every vertex."""
    survey, plain, out = maker.survey, maker.body(settings), {}
    fat, muscle = maker.fatness(measured), settings[0]
    middle = maker.whole(plain, fat, muscle)

    def change(moved: np.ndarray, fat: float = fat, muscle: float = muscle) -> np.ndarray:
        return maker.whole(plain + moved, fat, muscle) - middle

    known, goals = ("stature", "weight"), {}
    for way, sign in (("down", -1.0), ("up", 1.0)):
        goals[f"height_{way}"] = {"stature": survey.mean[0] + sign * REACH * survey.deviation("stature")}
        usual = survey.given(stature=measured["stature"])["weight"]
        heavy = usual + sign * REACH * survey.left("weight", "stature")
        goals[f"weight_{way}"] = {"stature": measured["stature"], "weight": heavy}
    with ProcessPoolExecutor(max_workers=len(goals)) as pool:
        fits = pool.map(_fit, [maker.sex] * len(goals), goals.values(), [settings] * len(goals))
        for name, (found, sizes) in zip(goals, fits, strict=True):
            out[name] = change(maker.body(found) - plain, maker.fatness(sizes), found[0])
    for way, sign in (("down", -1.0), ("up", 1.0)):
        strong = settings.copy()
        strong[0] = np.clip(settings[0] + 0.5 * sign, 0.0, 1.0)
        out[f"muscle_{way}"] = change(maker.body(strong) - plain, fat, strong[0])
        single = {name: pair for name, pair in PAIRS.items() if not name.endswith("length")}
        end = "-incr" if sign > 0.0 else "-decr"
        for name, (files, measure) in single.items():
            moved = sum(make_human.shape(file + end) for file in files)
            by = maker.tape(plain + moved, survey)[measure] - maker.tape(plain, survey)[measure]
            wanted = sign * REACH * survey.left(measure, *known)
            out[f"{name}_{way}"] = change(moved * float(np.clip(wanted / by, 0.0, 1.5)))
        for name, files in (
            ("legs", ("legs/measure-upperleg-height", "legs/measure-lowerleg-height")),
            *((name, (file,)) for name, file in LOOKS.items()),
        ):
            out[f"{name}_{way}"] = change(sum(make_human.shape(f + end) for f in files) * 0.5)
    for name, moved in out.items():  # feet stay on the ground
        moved[:, 1] -= (middle + moved)[maker.fine_triangles, 1].min() - middle[maker.fine_triangles, 1].min()
        moved[np.abs(moved).max(1) < 2e-5] = 0.0  # less than anyone sees, and the files stay small
        if not np.isfinite(moved).all():
            raise ValueError(f"the shape {name} is broken")
    return middle, out


def _turn(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    """The smallest turn that takes one direction to another."""
    a, b = a / np.linalg.norm(a), b / np.linalg.norm(b)
    axis, cos = np.cross(a, b), float(a @ b)
    if cos < -0.9999:
        raise ValueError("a bone points the opposite way from Godot's profile")
    cross = np.array([[0.0, -axis[2], axis[1]], [axis[2], 0.0, -axis[0]], [-axis[1], axis[0], 0.0]])
    return np.eye(3) + cross + cross @ cross / (1.0 + cos)


def bones(plain: np.ndarray) -> np.ndarray:
    """The bones at rest in the skeleton's space (4 x 4): Y along the bone and the other axes as in Godot's
    SkeletonProfileHumanoid. Limbs turn with their bones: the profile holds its arms level, here they hang a little. The
    spine and feet keep the profile's axes, so that its straight back and flat feet are this body's natural ones."""
    rig, out = make_human.rig(), []
    heads, tails = rig.heads @ plain, rig.tails @ plain
    profile = json.loads(Path(__file__).with_name("humanoid.json").read_text(encoding="utf-8"))
    for i, name in enumerate(rig.names):
        axes = np.array(profile[name.split("Twist")[0]], float)
        place = np.eye(4)
        limb = name.startswith(("Left", "Right")) and not name.endswith(("Foot", "Toes", "Shoulder"))
        place[:3, :3] = _turn(axes[:, 1], tails[i] - heads[i]) @ axes if limb else axes
        place[:3, 3] = heads[i] if name != "Root" else 0.0
        out.append(place)
    return np.array(out)


def steady(
    shapes: dict[str, np.ndarray], vertices: np.ndarray, weights: np.ndarray, middle: np.ndarray, up: np.ndarray
) -> None:
    """Near the ring and above it, a shape only moves the body, as a whole and with the head's bone."""
    rig = make_human.rig()
    above = (vertices - middle) @ up
    near = np.clip((above + 2.0 * STILL) / STILL, 0.0, 1.0)
    neck = weights[:, [rig.names.index("Neck"), rig.names.index("Head")]].sum(1)
    share = (near * near * (3.0 - 2.0 * near) * np.clip(neck * 1.5, 0.0, 1.0))[:, None]
    head = rig.heads[rig.names.index("Head")]
    for moved in shapes.values():
        moved += share * (head @ moved[: len(head)] - moved)


def cut(
    points: list[np.ndarray], triangles: np.ndarray, height: np.ndarray
) -> tuple[list[np.ndarray], np.ndarray, np.ndarray]:
    """Cuts triangles where ``height`` is 0. Returns the vertices' values with new ones on the line, and the triangles
    below and above it."""
    count, new, made = len(height), {}, []
    below, above = [], []

    def on(a: int, b: int) -> int:
        key = min(a, b), max(a, b)
        if key not in new:
            new[key] = count + len(made)
            made.append((*key, height[key[0]] / (height[key[0]] - height[key[1]])))
        return new[key]

    for triangle in triangles:
        up = height[triangle] > 0.0
        if up.all() or not up.any():
            (above if up[0] else below).append(triangle)
            continue
        lone = int(np.flatnonzero(up == (up.sum() == 1))[0])
        a, b, c = (int(triangle[(lone + i) % 3]) for i in range(3))
        ab, ac = on(a, b), on(a, c)
        one, two = (above, below) if up[lone] else (below, above)
        one.append([a, ab, ac])
        two += [[ab, b, c], [ab, c, ac]]
    if made:
        a, b = np.array([m[0] for m in made]), np.array([m[1] for m in made])
        share = np.array([m[2] for m in made])
        points = [np.concatenate([x, x[a] + (x[b] - x[a]) * share.reshape(-1, *[1] * (x.ndim - 1))]) for x in points]
    return points, np.array(below), np.array(above)


class Glb:
    """A glTF file with one skinned mesh."""

    def __init__(self) -> None:
        self.data, self.views, self.accessors = bytearray(), [], []

    def add(self, values: np.ndarray, kind: str, target: int | None = None, bounds: bool = False) -> int:
        view = {"buffer": 0, "byteOffset": len(self.data), "byteLength": values.nbytes}
        self.views.append(view | ({"target": target} if target else {}))
        component = {"f": 5126, "u4": 5125, "u2": 5123, "u1": 5121}[
            "f" if values.dtype.kind == "f" else values.dtype.str[1:]
        ]
        entry = {"bufferView": len(self.views) - 1, "componentType": component, "count": len(values), "type": kind}
        if bounds:
            entry |= {"min": values.min(0).tolist(), "max": values.max(0).tolist()}
        self.accessors.append(entry)
        self.data += values.tobytes()
        self.data += b"\0" * (-len(self.data) % 4)
        return len(self.accessors) - 1

    def add_moves(self, values: np.ndarray, bounds: bool = False) -> int:
        """Movements of vertices. Most of a small shape's are none, and are left out."""
        moves = np.flatnonzero(values.any(1))
        if len(moves) == 0 or len(moves) > 0.7 * len(values):
            return self.add(values, "VEC3", None, bounds)
        entry = {"componentType": 5126, "count": len(values), "type": "VEC3"}
        where, what = self.add(moves.astype("<u4"), "SCALAR"), self.add(values[moves], "VEC3")
        entry["sparse"] = {
            "count": len(moves),
            "indices": {"bufferView": self.accessors[where]["bufferView"], "componentType": 5125},
            "values": {"bufferView": self.accessors[what]["bufferView"]},
        }
        del self.accessors[-2:]
        if bounds:
            entry |= {"min": values.min(0).tolist(), "max": values.max(0).tolist()}
        self.accessors.append(entry)
        return len(self.accessors) - 1

    def save(self, path: Path, rest: dict) -> None:
        about = {"asset": {"version": "2.0", "generator": "aaa build_body.py", "copyright": "MakeHuman, CC0"}}
        head = (
            about
            | rest
            | {"buffers": [{"byteLength": len(self.data)}], "bufferViews": self.views, "accessors": self.accessors}
        )
        text = json.dumps(head, separators=(",", ":")).encode()
        text += b" " * (-len(text) % 4)
        size = 12 + 8 + len(text) + 8 + len(self.data)
        chunks = (
            struct.pack("<II", len(text), 0x4E4F534A),
            text,
            struct.pack("<II", len(self.data), 0x004E4942),
            self.data,
        )
        path.write_bytes(struct.pack("<III", 0x46546C67, 2, size) + b"".join(chunks))


def _quaternion(turn: np.ndarray) -> list[float]:
    return Rotation.from_matrix(turn).as_quat().round(7).tolist()


def bent_poses(rests: np.ndarray, bends: dict[str, bending.Shape]) -> dict[str, list]:
    """For each bone the poses that have a shape, as the engine has them: turned from the bone above it."""
    rig, out = make_human.rig(), {}
    for name, bend in bends.items():
        i = rig.names.index(bend.bone)
        turned = Rotation.from_rotvec(bend.turn).as_matrix() @ rests[i][:3, :3]
        pose = _quaternion(rests[rig.parents[i]][:3, :3].T @ turned)
        out.setdefault(bend.bone, []).append({"shape": name, "rotation": pose})
    return out


def save(
    path: Path,
    name: str,
    rests: np.ndarray,
    vertex: dict[str, np.ndarray],
    shapes: dict[str, tuple],
    surfaces: list,
    whole: list | None = None,
) -> None:
    """``shapes``: how far each moves the vertices and turns their normals. ``surfaces``: material, colour, triangles.
    Each surface has the vertices that it uses. Their numbers are in the second UVs, in two parts from 0 to 1 that even
    compressed ones hold: Godot puts vertices in another order when it imports a model. A lighter version keeps the
    numbers of the full one, whose surfaces are ``whole``."""
    rig, file = make_human.rig(), Glb()
    order = np.argsort(-vertex["weights"], axis=1, kind="stable")[:, :4]
    weights = np.take_along_axis(vertex["weights"], order, 1)
    weights /= weights.sum(1, keepdims=True)
    order[weights == 0.0] = 0
    materials, primitives = [], []
    for (material, colour, all_triangles), (*_, full) in zip(surfaces, whole or surfaces, strict=True):
        used, triangles = np.unique(all_triangles, return_inverse=True)
        number = np.stack(np.divmod(np.searchsorted(np.unique(full), used), 256)[::-1], 1) / 256.0
        attributes = {
            "POSITION": file.add(vertex["points"][used].astype("<f4"), "VEC3", 34962, True),
            "NORMAL": file.add(vertex["normals"][used].astype("<f4"), "VEC3", 34962),
            "TANGENT": file.add(vertex["tangents"][used].astype("<f4"), "VEC4", 34962),
            "TEXCOORD_0": file.add(vertex["uvs"][used].astype("<f4"), "VEC2", 34962),
            "TEXCOORD_1": file.add(number.astype("<f4"), "VEC2", 34962),
            "JOINTS_0": file.add(order[used].astype("u1"), "VEC4", 34962),
            "WEIGHTS_0": file.add(weights[used].astype("<f4"), "VEC4", 34962),
        }
        targets = [
            {
                "POSITION": file.add_moves(moved[used].astype("<f4"), True),
                "NORMAL": file.add_moves(turned[used].astype("<f4")),
            }
            for moved, turned in shapes.values()
        ]
        materials.append(
            {
                "name": material,
                "pbrMetallicRoughness": {
                    "baseColorFactor": [*colour, 1.0],
                    "metallicFactor": 0.0,
                    "roughnessFactor": ROUGH,
                },
            }
        )
        index = file.add(triangles.astype("<u4").reshape(-1), "SCALAR", 34963)
        primitives.append(
            {"attributes": attributes, "indices": index, "material": len(materials) - 1, "targets": targets}
        )
    nodes = []
    for i, bone in enumerate(rig.names):
        at = rests[i] if rig.parents[i] < 0 else np.linalg.inv(rests[rig.parents[i]]) @ rests[i]
        node = {"name": bone, "translation": at[:3, 3].round(7).tolist(), "rotation": _quaternion(at[:3, :3])}
        children = [j for j, parent in enumerate(rig.parents) if parent == i]
        nodes.append(node | ({"children": children} if children else {}))
    binds = file.add(np.linalg.inv(rests).transpose(0, 2, 1).astype("<f4").reshape(-1, 16), "MAT4")
    nodes.append({"name": name, "mesh": 0, "skin": 0})
    file.save(path, {
        "scene": 0, "scenes": [{"nodes": [0, len(nodes) - 1]}], "nodes": nodes, "materials": materials,
        "meshes": [{"name": name, "primitives": primitives, "extras": {"targetNames": list(shapes)},
                    "weights": [0.0] * len(shapes)}],
        "skins": [{"joints": list(range(len(rig.names))), "inverseBindMatrices": binds, "skeleton": 0}],
    })  # fmt: skip


def _count(triangles: np.ndarray, part: np.ndarray) -> int:
    """The vertices of all surfaces: where two meet, each has its own."""
    return sum(len(np.unique(triangles[part == i])) for i in np.unique(part))


def lighter(
    out: Path,
    part: str,
    rests: np.ndarray,
    vertex: dict[str, np.ndarray],
    shapes: dict[str, tuple],
    surfaces: list,
    bends: dict[str, bending.Shape],
    wanted: tuple[tuple[int, ...], ...],
) -> list[dict]:
    """Writes <part>_1.glb and so on, each with at most its number of triangles in each surface, and says what they are:
    their file, triangles, vertices and shapes, and how far they stray from the full one at rest or bent (metres). A
    joint's shape that moves nothing by half as much is left out. Where the full one is light enough, it is used."""
    rig, points = make_human.rig(), vertex["points"]

    def posed(names: tuple[str, ...]) -> np.ndarray:
        at = points
        for name in (f"{side}_{name}" for name in names for side in ("left", "right")):
            bend, moved = bends[name], shapes[name][0]
            share = vertex["weights"][:, bending.below(rig.names, rig.parents, bend.bone)].sum(1)
            at = bend.posed(at + moved, share, rests[rig.names.index(bend.bone)][:3, 3])
        return at

    triangles = np.concatenate([faces for *_, faces in surfaces])
    number = np.repeat(np.arange(len(surfaces)), [len(faces) for *_, faces in surfaces])
    used = np.unique(triangles)
    _, first, place = np.unique(points[used].round(7), axis=0, return_index=True, return_inverse=True)
    places = np.zeros(len(points), int)
    places[used] = place.reshape(-1)
    poses = [points, *map(posed, BENT), *(points + shapes[name][0] for name in GROWN)]
    spots = np.stack([pose[used[first]] for pose in poses])
    thin = thinner.Thinner(triangles, places, spots, vertex["normals"][used[first]], number)
    counts, found = np.bincount(number), []
    for level, most in enumerate(wanted, 1):
        about = {
            "file": part,
            "triangles": counts.tolist(),
            "vertices": _count(triangles, number),
            "shapes": len(shapes),
            "off": 0.0,
        }
        if (counts > most).any():
            faces = thin.to(most)
            welded = places[faces]
            stray = max(float(np.percentile(thinner.off(at, welded, at), 99.9)) for at in spots)
            left = np.unique(faces)
            kept = {
                name: moves
                for name, moves in shapes.items()
                if name not in bends or np.abs(moves[0][left]).max() > 0.5 * stray
            }
            lit = [(*about_, faces[thin.part == i]) for i, (*about_, _) in enumerate(surfaces)]
            save(out / f"{part}_{level}.glb", part.capitalize(), rests, vertex, kept, lit, surfaces)
            about = {
                "file": f"{part}_{level}",
                "triangles": np.bincount(thin.part).tolist(),
                "vertices": _count(faces, thin.part),
                "shapes": len(kept),
                "off": round(stray, 5),
            }
        found.append(about)
    return found


def paint(
    maker: Maker,
    vertices: np.ndarray,
    at: body_maps.Texels,
    ground: float,
    joints: dict[str, np.ndarray],
    who: person.Person,
    fat: float,
    ring: tuple[np.ndarray, np.ndarray],
) -> tuple[body_skin.Skin, Callable[[np.ndarray], np.ndarray], body_skin.Painter]:
    """The skin on every covered texel, the colour it has at points around the ``ring`` (its middle and the neck's
    direction), and what painted it."""
    base, joints = make_human.base(), dict(joints)
    tips, before = [], []
    for side in ("Left", "Right"):
        letter = side[0].lower()

        def cube(name: str, letter: str = letter) -> np.ndarray:
            return vertices[base.group(f"joint-{letter}-{name}")].mean(0)

        for i, finger in enumerate(body_skin.FINGERS, 1):
            joints[f"{side}{finger}Tip"] = cube(f"finger-{i}-4")
            joints[f"{side}Toe{i}"] = cube(f"toe-{i}-2")
            last = 3 if i == 1 else 4  # a big toe has a joint less
            tips += [cube(f"finger-{i}-4"), cube(f"toe-{i}-{last}")]
            before += [cube(f"finger-{i}-3"), cube(f"toe-{i}-{last - 1}")]
    points = 100.0 * (at["position"] - [0.0, ground, 0.0])
    drawn = make_human.nails(at.size)[at.covered]
    along = body_skin.nails(points, drawn, np.array(tips), np.array(before))
    lean = float(np.clip(0.5 - 0.3 * fat, 0.0, 1.0)) * (0.75 if maker.sex == "female" else 1.0)
    below = 100.0 * at["height"] < body_skin.CARRIED  # above that there is one plain colour
    given = (value[below] for value in (points, at.facing("normal"), drawn, along))
    painter = body_skin.Painter(joints, who, maker.sex == "female", lean)
    skin = painter(*given).among(below)
    middle, up = ring

    def angle(off: np.ndarray) -> np.ndarray:
        front = np.array([0.0, 0.0, 1.0]) - up * up[2]
        return np.arctan2(off @ np.cross(up, front), off @ front)

    off = 0.01 * points - middle
    aside = 100.0 * np.linalg.norm(off - (off @ up)[:, None] * up, axis=1)
    colour = body_skin.at_ring(skin, 100.0 * at["height"], aside, angle(off), ROUGH)
    return skin, lambda points: colour(angle(points)), painter


def save_skin(out: Path, at: body_maps.Texels, skin: body_skin.Skin, who: person.Person) -> None:
    surface = np.clip(np.stack([skin.rough, skin.oil, skin.cavity], 1), 0.0, 1.0)
    for name, values, quality in (
        ("albedo", np.exp(np.minimum(skin.colour, 0.0)) ** (1.0 / 2.2), 93),
        ("surface", surface, 88),
    ):
        image = at.image(np.round(values * 255.0).astype(np.uint8))
        Image.fromarray(image).save(out / f"body_{name}.jpg", quality=quality, subsampling=0)
    Image.fromarray(body_skin.tile(who.seed)).save(out / "pore_normal.png")


def build(
    out: Path, sex: str, given: dict[str, float], who: person.Person, kind: str = "shirt", size: int = MAP
) -> dict:
    maker, base = Maker(sex), make_human.base()
    rig, survey = maker.rig, maker.survey
    settings, measured = maker.fit(survey.given(**given))
    vertices, shapes = sliders(maker, settings, measured)
    ground = vertices[maker.fine_triangles, 1].min()  # soles are rounder than they were
    vertices[:, 1] -= ground
    rests = bones(vertices[: maker.finer.before])
    joint = {name: rests[i][:3, 3] for i, name in enumerate(rig.names)}
    up = joint["Head"] - joint["Neck"]
    middle, up = joint["Neck"] + RING * up, up / np.linalg.norm(up)
    steady(shapes, vertices, maker.weights, middle, up)
    weights = maker.weights.copy()
    # The ring goes with the neck's bone alone, as the end of a head's neck does.
    near = np.clip(1.0 - np.abs((vertices - middle) @ up) / STILL, 0.0, 1.0) * (
        weights[:, rig.names.index("Neck")] > 0.0
    )
    weights *= (1.0 - near)[:, None]
    weights[:, rig.names.index("Neck")] += near

    weights = bending.saved(make_human.twisting(rig.names, weights, vertices, joint))
    # What is worn has vertices of its own, behind the others.
    worn_points = maker.dressed(vertices)
    worn_weights = np.concatenate(
        [weights, maker.finer_cloth.spread(weights[: maker.finer.before])[maker.finer.before :]]
    )
    web = between_legs(maker, worn_points, measured["crotch_height"])
    worn_weights = web(worn_weights)
    worn_weights = bending.saved(worn_weights)

    out.mkdir(parents=True, exist_ok=True)
    plain = normals(vertices, maker.fine_triangles)
    flat = {}
    for name, moved in shapes.items():
        flat[name] = normals(vertices + moved, maker.fine_triangles)
        flat[name][np.abs(flat[name] - plain).max(1) < 2e-3] = 0.0
        flat[name] = np.where(flat[name].any(1, keepdims=True), flat[name], plain)
    around_neck = np.clip(((vertices - middle) @ up + 3.0 * STILL) / STILL, 0.0, 1.0)
    around_neck *= np.clip(3.0 * weights[:, [rig.names.index("Neck"), rig.names.index("Head")]].sum(1), 0.0, 1.0)
    still = np.concatenate(
        [around_neck, maker.finer_cloth.spread(around_neck[: maker.finer.before])[maker.finer.before :]]
    )
    worn_bends = bending.shapes(worn_points, maker.fine_triangles, worn_weights, rests, (rig.names, rig.parents), still)
    bends = {name: bend.first(len(vertices)) for name, bend in worn_bends.items()}
    for bend in worn_bends.values():
        if "UpperLeg" in bend.bone:
            bend.moves = web(bend.moves)
    moved_by, turned_by = dict(shapes), {name: flat[name] - plain for name in shapes}
    for name, bend in bends.items():
        centre = rests[rig.names.index(bend.bone)][:3, 3]
        posed = normals(bend.posed(vertices + bend.moves, bend.share, centre), maker.fine_triangles)
        moved_by[name], turned_by[name] = bend.moves, bend.turned_normals(plain, posed, bend.share)
        turned_by[name] *= (1.0 - around_neck)[:, None]
        far = bend.share * (1.0 - bend.share) < 1e-9
        turned_by[name][far & ~bend.moves.any(1)] = 0.0
    skin = maker.fine
    p = skin.points
    height = (vertices[p] - middle) @ up
    height[np.abs(height) < 1e-6] = 1e-6
    height[
        weights[p][:, [rig.names.index(n) for n in ("Neck", "Head")]].sum(1) < 0.2
    ] = -1.0  # shoulders may reach as high
    stack = [
        vertices[p],
        plain[p],
        skin.uvs,
        weights[p],
        *(x[p] for name in moved_by for x in (moved_by[name], turned_by[name])),
    ]
    stack, below, above = cut(stack, skin.triangles, height)
    stack[3][len(p) :] = np.eye(len(rig.names))[rig.names.index("Neck")]  # or a turned head shows a slit
    vertex = dict(zip(("points", "normals", "uvs", "weights"), stack[:4], strict=True))
    moves = {name: (stack[4 + 2 * i], stack[5 + 2 * i]) for i, name in enumerate(moved_by)}
    faces = np.concatenate([below, above])
    vertex["tangents"] = body_maps.tangents(vertex["points"], vertex["normals"], vertex["uvs"], faces)
    fat, muscle = maker.fatness(measured), settings[0]
    before, facing, relief = maker.smooth(maker.body(settings), fat, muscle)
    drawn = body_maps.tangents(vertices[p], plain[p], skin.uvs, skin.triangles)
    at = body_maps.Texels(
        {"position": before[p], "normal": facing[p], "drawn": plain[p], "tangent": drawn, "height": height},
        skin.uvs,
        skin.triangles,
        size,
    )
    painted, colours, painter = paint(maker, vertices, at, ground, joint, who, fat, (middle, up))
    forms = body_maps.forms(at, relief(at["position"], at.facing("normal")) + 0.001 * painted.height)
    Image.fromarray(forms).save(out / "body_normal.png")
    save_skin(out, at, painted, who)
    tone = tuple(np.exp(person_skin.tone(np.array([who.melanin])))[0].round(4).tolist())
    surfaces = [("skin", tone, below), ("skin_head", tone, above)]
    save(out / "body.glb", "Body", rests, vertex, moves, surfaces)
    levels = {"body": lighter(out, "body", rests, vertex, moves, surfaces, bends, LEVELS)}

    worn, covered = suit(
        maker,
        vertices,
        before - [0.0, ground, 0.0],
        worn_weights,
        shapes,
        worn_bends,
        measured["crotch_height"],
        joint,
        kind,
    )
    save(out / "suit.glb", "Suit", rests, *worn)
    levels["suit"] = lighter(out, "suit", rests, *worn, worn_bends, SUIT_LEVELS)
    hidden = np.flatnonzero(covered(vertex["points"][np.unique(below)]))

    skin_points = np.unique(maker.fine_triangles)
    bone = rests[rig.names.index("Head")]
    eyes = (vertices[base.group("helper-l-eye")].mean(0) + vertices[base.group("helper-r-eye")].mean(0)) / 2.0
    (ring, facing), (under, _) = (
        around(vertex["points"], vertex["normals"], below, middle, up, height) for height in (-1e-5, -0.015)
    )
    turn = bone[:3, :3].T
    neck = {
        "head": {
            "eyes": (turn @ (eyes - bone[:3, 3])).round(6).tolist(),
            **{name: turn[:, i].round(7).tolist() for i, name in enumerate(("right", "up", "front"))},
            "size": HEAD[sex],
        },
        "neck_up": (turn @ up).round(7).tolist(),
        "ring": ((ring - bone[:3, 3]) @ turn.T).round(6).tolist(),
        "below": ((under - bone[:3, 3]) @ turn.T).round(6).tolist(),
        "normals": (facing @ turn.T).round(5).tolist(),
        "roughness": ROUGH,
        "detail": 1.0,
        "colours": colours(ring - middle).round(4).tolist(),
        "paint": body_skin.recipe(painter, 100.0 * np.column_stack([turn.T, bone[:3, 3]])),
        "shoulders": shoulders(
            [
                (worn[0], np.unique(worn[2][0][2])),
                (vertex, np.setdiff1d(np.unique(below), hidden)),
            ],
            rig.names,
            joint,
            ring.mean(0),
            bone[:3, 3],
            turn,
        ),
    }
    (out / "neck.json").write_text(json.dumps(neck) + "\n", encoding="utf-8")
    info = {
        "sex": sex,
        "measured": {name: round(value, 4) for name, value in measured.items()},
        "percentiles": {name: round(survey.percentile(name, value), 1) for name, value in measured.items()},
        "sliders": {name: [f"{name}_down", f"{name}_up"] for name in dict.fromkeys(s[: s.rindex("_")] for s in shapes)},
        "bone_moves": {
            name: {
                bone: (rig.heads[i] @ moved[: maker.finer.before]).round(6).tolist()
                for i, bone in enumerate(rig.names)
                if bone != "Root"
            }
            for name, moved in shapes.items()
        },
        "bends": bent_poses(rests, bends),
        "tubes": solids.tubes(
            vertices[skin_points],
            weights[skin_points],
            rests,
            rig.names,
            {name: (moved[skin_points], rig.heads @ moved[: maker.finer.before]) for name, moved in shapes.items()},
            {"suit": (worn[0]["points"][np.unique(worn[2][0][2])], worn[0]["weights"][np.unique(worn[2][0][2])])},
            {
                f"{side}UpperLeg": {
                    degrees: bend.posed(
                        vertices + bend.moves, bend.share, rests[rig.names.index(bend.bone)][:3, 3]
                    )[skin_points]
                    for degrees in (90, 140)
                    for bend in [bends[f"{side.lower()}_knee_{degrees}"]]
                }
                for side in ("Left", "Right")
            },
        ),
        "forearm": solids.forearm(vertices[skin_points], weights[skin_points], rests, rig.names),
        "hands": [
            solids.hand(vertices[skin_points], weights[skin_points], rests, rig.names, side)
            for side in ("Left", "Right")
        ],
        "covered": {"suit": hidden.tolist()},
        "levels": levels,
        "tone": list(tone),
        "roughness": ROUGH,
        "source": f"MakeHuman, CC0: {make_human.SOURCE}",
    }  # fmt: skip
    (out / "body.json").write_text(json.dumps(info) + "\n", encoding="utf-8")
    godot_import.write(out)
    return info


def between_legs(maker: Maker, points: np.ndarray, crotch: float) -> Callable[[np.ndarray], np.ndarray]:
    """What smooths values of the cloth between the legs. It goes over from one leg to the other in a web, not from one
    vertex to the next, where it would tear into points when both legs are up."""
    faces = np.array(maker.finer_cloth.faces)
    faces = np.where(faces < maker.finer.before, faces, faces + len(points) - maker.finer_cloth.count)
    used, index = np.unique(faces, return_inverse=True)
    index = index.reshape(-1, 4)
    own = points[used]
    near = bending.links(own, np.concatenate([index[:, [0, 1, 2]], index[:, [0, 2, 3]]]))
    here = np.clip(2.0 - np.abs(own[:, 0]) / 0.035, 0.0, 1.0) * np.clip(
        2.0 - np.abs(own[:, 1] - crotch) / 0.08, 0.0, 1.0
    )

    def smooth(values: np.ndarray) -> np.ndarray:
        out = values.copy()
        out[used] += here[:, None] * (bending.spread(values[used], near, own, 0.045) - values[used])
        return out

    return smooth


def suit(
    maker: Maker,
    vertices: np.ndarray,
    before: np.ndarray,
    weights: np.ndarray,
    shapes: dict[str, np.ndarray],
    bends: dict[str, bending.Shape],
    crotch: float,
    joint: dict[str, np.ndarray],
    kind: str,
) -> tuple[tuple, Callable[[np.ndarray], np.ndarray]]:
    """A shirt and shorts cut from the tights that MakeHuman's shapes move with the skin under them. The collar follows
    ``before``, the body without its bones, or it would dip between the collarbones. Returns what ``save`` takes, and
    which points of the skin are well inside."""
    base = make_human.base()
    names, finer = maker.rig.names, maker.finer_cloth
    tights = mesh(finer.polygons(), finer.uvs(base.uvs))
    behind = np.where(tights.points < finer.before, 0, len(vertices) - finer.before)  # as `dressed` puts them
    tights = Mesh(tights.points + behind, tights.uvs, tights.triangles)
    welded = tights.points[tights.triangles]
    bare, vertices, before = vertices, maker.dressed(vertices), maker.dressed(before)
    plain, p = normals(vertices, welded), tights.points
    legs = weights[p][:, names.index("LeftUpperLeg")] - weights[p][:, names.index("RightUpperLeg")]
    side, room = np.sign(legs), np.clip(np.abs(legs) * 2.0, 0.0, 1.0) * APART

    def apart(points: np.ndarray) -> np.ndarray:
        """Each leg's cloth on its own side of the middle, or the two cut through each other when the legs move."""
        out = points.copy()
        out[:, 0] = np.where((side * points[:, 0] < room) & (room > 0.0), side * room, points[:, 0])
        return out

    rest = apart((vertices + CLOTH * plain)[p])
    values = [rest, plain[p], tights.uvs, weights[p]]
    for change in shapes.values():
        moved = maker.dressed(bare + change) - vertices
        turned = normals(vertices + moved, welded) - plain
        values += [apart((vertices + moved + CLOTH * (plain + turned))[p]) - rest, turned[p]]
    for bend in bends.values():
        centre = joint[bend.bone]
        posed = normals(bend.posed(vertices + bend.moves, bend.share, centre), welded)
        turned = bend.turned_normals(plain, posed, bend.share)
        moves = (bend.moves + CLOTH * turned)[p]
        if "UpperLeg" in bend.bone and abs(bend.turn[0]) > 0.99 * np.linalg.norm(bend.turn):  # stays on its side
            moves = apart(rest + moves) - rest
        values += [moves, turned[p]]
    values.append(before[p])

    def sleeve(points: np.ndarray, held: np.ndarray, side: str) -> np.ndarray:
        shoulder, elbow = joint[side + "UpperArm"], joint[side + "LowerArm"]
        arm = held[
            :, [i for i, name in enumerate(names) if name.startswith(side) and ("Arm" in name or "Hand" in name)]
        ].sum(1)
        along = (points - shoulder) @ (elbow - shoulder) / ((elbow - shoulder) @ (elbow - shoulder)) - SUITS[kind][0]
        return np.where(arm > 0.5, along, -1.0)

    triangles = tights.triangles
    for line in (
        lambda points, held, smooth: 0.8 * crotch - points[:, 1],
        lambda _, held, smooth: SUITS[kind][1] - np.linalg.norm(smooth - joint["Neck"] - [0.0, 0.0, 0.03], axis=1),
        lambda points, held, smooth: sleeve(points, held, "Left"),
        lambda points, held, smooth: sleeve(points, held, "Right"),
    ):
        off = line(values[0], values[3], values[-1])
        off[np.abs(off) < 1e-6] = 1e-6
        values, triangles, _ = cut(values, triangles, off)
    vertex = dict(zip(("points", "normals", "uvs", "weights"), values[:4], strict=True))
    vertex["tangents"] = body_maps.tangents(vertex["points"], vertex["normals"], vertex["uvs"], triangles)
    moves = {name: (values[4 + 2 * i], values[5 + 2 * i]) for i, name in enumerate([*shapes, *bends])}

    # The largest piece alone: the tights go on up the neck, and the collar's cut leaves scraps of them there.
    cloth = values[0]
    spots, weld = np.unique(cloth.round(6), axis=0, return_inverse=True)
    weld = weld.reshape(-1)
    a, b, c = weld[triangles].T
    links = coo_matrix((np.ones(2 * len(a)), (np.concatenate([a, b]), np.concatenate([b, c]))), [len(spots)] * 2)
    piece = connected_components(links, directed=False)[1][a]
    triangles = triangles[piece == np.bincount(piece).argmax()]
    edges = np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]])
    pairs, count = np.unique(np.sort(weld[edges], 1), axis=0, return_counts=True)
    rim = cKDTree(spots[np.unique(pairs[count == 1])])
    near = cKDTree(np.concatenate([cloth[np.unique(triangles)], cloth[triangles].mean(1)]))

    def inside(points: np.ndarray) -> np.ndarray:
        return (near.query(points)[0] < 0.03) & (rim.query(points)[0] > 0.03)

    return (vertex, moves, [("cloth", (0.05, 0.06, 0.09), triangles)]), inside


def shoulders(
    layers: list[tuple[dict[str, np.ndarray], np.ndarray]],
    names: list[str],
    joint: dict[str, np.ndarray],
    ring: np.ndarray,
    origin: np.ndarray,
    turn: np.ndarray,
) -> dict[str, list]:
    """What long hair lies on: cloth and bare skin below the ring, a few points a square centimetre, with the arms
    hanging as they mostly do. In the axes of the neck's file."""
    points, facing = [], []
    for vertex, used in layers:
        p, n = vertex["points"][used], vertex["normals"][used]
        held = vertex["weights"][used]
        for side in ("Left", "Right"):
            arm = [i for i, name in enumerate(names) if name.startswith(tuple(side + part for part in ARM))]
            share = held[:, arm].sum(1)
            centre = joint[side + "UpperArm"]
            down = -np.sign(joint[side + "LowerArm"][0] - centre[0]) * np.radians(HANGS)
            by = Rotation.from_rotvec(share[:, None] * [0.0, 0.0, down])
            p, n = by.apply(p - centre) + centre, by.apply(n)
        near = (np.abs(p[:, 1] - ring[1] + 0.18) < 0.22) & (np.abs(p[:, 0] - ring[0]) < 0.26)
        points.append(p[near])
        facing.append(n[near])
    p, n = np.concatenate(points), np.concatenate(facing)
    n /= np.linalg.norm(n, axis=1, keepdims=True)  # shorter where the collar was cut
    _, one = np.unique(np.floor(p / 0.008), axis=0, return_index=True)
    one.sort()
    return {
        "points": ((p[one] - origin) @ turn.T).round(5).tolist(),
        "normals": (n[one] @ turn.T).round(3).tolist(),
    }


def around(
    points: np.ndarray, normal: np.ndarray, triangles: np.ndarray, middle: np.ndarray, up: np.ndarray, height: float
) -> tuple[np.ndarray, np.ndarray]:
    """128 points on the neck's outline at a height over ``middle``, evenly by angle, and the skin's normals there."""
    level = (points - middle) @ up - height
    triangles = triangles[np.linalg.norm(points[triangles[:, 0]] - middle, axis=1) < 0.15]
    side = np.cross(up, [0.0, 0.0, 1.0])
    side /= np.linalg.norm(side)
    front, found = np.cross(side, up), []
    values = np.concatenate([points - middle, normal], 1)
    for corners in triangles[(level[triangles] < 0.0).any(1) & (level[triangles] >= 0.0).any(1)]:
        ends = []
        for a, b in zip(corners, np.roll(corners, 1), strict=True):
            if (level[a] < 0.0) != (level[b] < 0.0):
                ends.append(values[a] + (values[b] - values[a]) * level[a] / (level[a] - level[b]))
        found += [ends[0] + (ends[1] - ends[0]) * share for share in np.linspace(0.0, 1.0, 9)]
    line = np.array(found)
    angle, radius = (
        np.arctan2(line[:, :3] @ side, line[:, :3] @ front),
        np.hypot(line[:, :3] @ side, line[:, :3] @ front),
    )
    order, even = np.argsort(angle), np.linspace(-np.pi, np.pi, 128, endpoint=False)
    at = [np.interp(even, angle[order], value[order], period=2.0 * np.pi) for value in (radius, *line[:, 3:].T)]
    out = np.sin(even)[:, None] * side + np.cos(even)[:, None] * front
    facing = np.stack(at[1:], 1)
    return middle + up * height + at[0][:, None] * out, facing / np.linalg.norm(facing, axis=1, keepdims=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("out", type=Path)
    parser.add_argument("--sex", choices=("female", "male"), required=True)
    parser.add_argument("--measure", nargs="*", default=[], metavar="NAME=VALUE")
    parser.add_argument("--suit", choices=tuple(SUITS), default="shirt")
    parser.add_argument("--person", type=Path, help="who it is, as for build_head.py")
    parser.add_argument("--size", type=int, default=MAP, help="width of its maps in texels (%(default)s)")
    options = parser.parse_args()
    wanted = {name: float(value) for name, value in (item.split("=") for item in options.measure)}
    if unknown := set(wanted) - set(FITTED):
        parser.error(f"unknown measurements {', '.join(sorted(unknown))}: choose from {', '.join(FITTED)}")
    who = person.load(options.person) if options.person else person.Person(seed=0)
    report = build(options.out, options.sex, wanted, who, options.suit, options.size)
    for name, value in report["measured"].items():
        print(f"{name:14s} {value:7.3f}  percentile {report['percentiles'][name]:.0f}")
