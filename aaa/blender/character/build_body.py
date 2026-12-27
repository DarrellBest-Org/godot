"""Builds a whole body from measurements: ``body.glb`` (skin on a skeleton with the bone names of Godot's humanoid
profile), ``suit.glb`` (a plain shirt and shorts for it, as a part for AaaWardrobe), ``body.json`` (what AaaBodySliders
needs and the skin that the suit covers) and ``neck.json`` (the ring where a head of build_head.py goes on).

    python build_body.py <out dir> --sex female [--measure stature=1.70 weight=62 ...] [--person people/long.json]
    python build_head.py <ICT-FaceKit/FaceXModel> <head dir> --person people/long.json --neck <out dir>/neck.json

The person decides the colour of the skin.

Measurements that are not given are what people with the given ones have on average (``tape.py`` lists them; metres and
kilograms). The sliders ``height`` and ``weight`` go from the 5th to the 95th percentile of that sex, weight at the same
height; the others change one measurement as far as it varies among people of the same height and weight. The mesh and
its shapes are MakeHuman's (``make_human.py``, CC0). Needs numpy and scipy, not Blender. Same inputs, same files.
"""

from __future__ import annotations

import argparse
import json
import struct
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

import make_human
import numpy as np
import person
import person_skin
import tape
from scipy.optimize import least_squares
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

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
)
REACH = 1.645  # standard deviations from the middle to the 5th and 95th percentile
CLOSE = {"stature": 4.0, "weight": 2.0}  # these two count this much more than the others
KEEP = 0.12  # pull towards the plain body: of two that measure the same, the less changed one
RING = 0.35  # where between the neck's joint and the head's the head is put on
STILL = 0.035  # metres around the ring over which it stops changing shape, so that any head goes on any body
CLOTH = 0.003  # metres that the suit stands off the skin
# The size of a head against the face kit's, which is the mean of women and men (head length and breadth of the survey).
HEAD = {"female": 0.975, "male": 1.025}
ROUGH = 0.6


@dataclass(frozen=True)
class Mesh:
    """A surface with a vertex for each pair of a point and its place on the texture."""

    points: np.ndarray  # which of MakeHuman's vertices
    uvs: np.ndarray
    triangles: np.ndarray


def mesh(group: str, keep: np.ndarray | None = None) -> Mesh:
    base = make_human.base()
    corners, places = [], []
    for polygon, uv in base.faces[group]:
        if keep is None or keep[polygon].all():
            for i in range(1, len(polygon) - 1):
                corners += [polygon[0], polygon[i], polygon[i + 1]]
                places += [uv[0], uv[i], uv[i + 1]]
    pairs, index = np.unique(np.stack([corners, places], 1), axis=0, return_inverse=True)
    uvs = base.uvs[pairs[:, 1]] * [1.0, -1.0] + [0.0, 1.0]  # glTF counts from the top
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
        parts = np.array(self.rig.names)[self.rig.weights.argmax(1)]
        joints = dict(zip(self.rig.names, self.rig.heads, strict=True))
        middle = self.skin[np.abs(base.vertices[self.skin, 0]) < 1e-5]
        self.tape = tape.Tape(self.triangles, parts, joints, middle)

    def body(self, settings: np.ndarray) -> np.ndarray:
        pairs = {file: float(x) for (files, _), x in zip(PAIRS.values(), settings[3:], strict=True) for file in files}
        out = make_human.person(self.sex, *settings[:3], pairs)
        return out - [0.0, out[self.skin, 1].min(), 0.0]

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
        result = least_squares(off, first, bounds=(low, 1.0), diff_step=0.02, x_scale=1.0, max_nfev=14)
        return result.x, self.tape(self.body(result.x), self.survey)


def sliders(maker: Maker, settings: np.ndarray, measured: dict[str, float]) -> dict[str, np.ndarray]:
    """For each shape of the body how far it moves every vertex."""
    survey, middle, out = maker.survey, maker.body(settings), {}
    known = ("stature", "weight")
    for way, sign in (("down", -1.0), ("up", 1.0)):
        reach = {
            "height": {"stature": survey.given()["stature"] + sign * REACH * survey.deviation("stature")},
            "weight": {"stature": measured["stature"]},
        }
        usual = survey.given(**reach["weight"])["weight"]
        reach["weight"]["weight"] = usual + sign * REACH * survey.left("weight", "stature")
        for name, given in reach.items():
            found, _ = maker.fit(survey.given(**given), settings)
            out[f"{name}_{way}"] = maker.body(found) - middle
        muscle = settings.copy()
        muscle[0] = np.clip(settings[0] + 0.5 * sign, 0.0, 1.0)
        out[f"muscle_{way}"] = maker.body(muscle) - middle
        single = {name: pair for name, pair in PAIRS.items() if not name.endswith("length")}
        for name, (files, measure) in single.items():
            moved = sum(make_human.shape(file + ("-incr" if sign > 0.0 else "-decr")) for file in files)
            change = maker.tape(middle + moved, survey)[measure] - measured[measure]
            wanted = sign * REACH * survey.left(measure, *known)
            out[f"{name}_{way}"] = moved * float(np.clip(wanted / change, 0.0, 1.5))
        for name, files in (
            ("legs", ("legs/measure-upperleg-height", "legs/measure-lowerleg-height")),
            *((name, (file,)) for name, file in LOOKS.items()),
        ):
            out[f"{name}_{way}"] = sum(make_human.shape(f + ("-incr" if sign > 0.0 else "-decr")) for f in files) * 0.5
    for name, moved in out.items():  # feet stay on the ground
        moved[:, 1] -= (middle + moved)[maker.skin, 1].min()
        if not np.isfinite(moved).all():
            raise ValueError(f"the shape {name} is broken")
    return out


def _turn(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    """The smallest turn that takes one direction to another."""
    a, b = a / np.linalg.norm(a), b / np.linalg.norm(b)
    axis, cos = np.cross(a, b), float(a @ b)
    if cos < -0.9999:
        raise ValueError("a bone points the opposite way from Godot's profile")
    cross = np.array([[0.0, -axis[2], axis[1]], [axis[2], 0.0, -axis[0]], [-axis[1], axis[0], 0.0]])
    return np.eye(3) + cross + cross @ cross / (1.0 + cos)


def bones(vertices: np.ndarray) -> np.ndarray:
    """The bones at rest in the skeleton's space (4 x 4): Y along the bone and the other axes as in Godot's
    SkeletonProfileHumanoid. Limbs turn with their bones: the profile holds its arms level, here they hang a little. The
    spine and feet keep the profile's axes, so that its straight back and flat feet are this body's natural ones."""
    rig, out = make_human.rig(), []
    heads, tails = rig.heads @ vertices, rig.tails @ vertices
    profile = json.loads(Path(__file__).with_name("humanoid.json").read_text(encoding="utf-8"))
    for i, name in enumerate(rig.names):
        axes = np.array(profile[name], float)
        place = np.eye(4)
        limb = name.startswith(("Left", "Right")) and not name.endswith(("Foot", "Toes", "Shoulder"))
        place[:3, :3] = _turn(axes[:, 1], tails[i] - heads[i]) @ axes if limb else axes
        place[:3, 3] = heads[i] if name != "Root" else 0.0
        out.append(place)
    return np.array(out)


def steady(shapes: dict[str, np.ndarray], vertices: np.ndarray, middle: np.ndarray, up: np.ndarray) -> None:
    """Near the ring and above it, a shape only moves the body, as a whole and with the head's bone."""
    rig = make_human.rig()
    above = (vertices - middle) @ up
    near = np.clip((above + 2.0 * STILL) / STILL, 0.0, 1.0)
    neck = rig.weights[:, [rig.names.index("Neck"), rig.names.index("Head")]].sum(1)
    share = (near * near * (3.0 - 2.0 * near) * np.clip(neck * 1.5, 0.0, 1.0))[:, None]
    head = rig.heads[rig.names.index("Head")]
    for moved in shapes.values():
        moved += share * (head @ moved - moved)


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
    from scipy.spatial.transform import Rotation

    return Rotation.from_matrix(turn).as_quat().round(7).tolist()


def save(
    path: Path, name: str, rests: np.ndarray, vertex: dict[str, np.ndarray], shapes: dict[str, tuple], surfaces: list
) -> None:
    """``shapes``: how far each moves the vertices and turns their normals. ``surfaces``: material, colour, triangles.
    Each surface has the vertices that it uses, in their order."""
    rig, file = make_human.rig(), Glb()
    order = np.argsort(-vertex["weights"], axis=1, kind="stable")[:, :4]
    weights = np.take_along_axis(vertex["weights"], order, 1)
    weights /= weights.sum(1, keepdims=True)
    order[weights == 0.0] = 0
    materials, primitives = [], []
    for material, colour, all_triangles in surfaces:
        used, triangles = np.unique(all_triangles, return_inverse=True)
        attributes = {
            "POSITION": file.add(vertex["points"][used].astype("<f4"), "VEC3", 34962, True),
            "NORMAL": file.add(vertex["normals"][used].astype("<f4"), "VEC3", 34962),
            "TEXCOORD_0": file.add(vertex["uvs"][used].astype("<f4"), "VEC2", 34962),
            "JOINTS_0": file.add(order[used].astype("u1"), "VEC4", 34962),
            "WEIGHTS_0": file.add(weights[used].astype("<f4"), "VEC4", 34962),
        }
        targets = [
            {
                "POSITION": file.add(moved[used].astype("<f4"), "VEC3", 34962, True),
                "NORMAL": file.add(turned[used].astype("<f4"), "VEC3", 34962),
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


def build(out: Path, sex: str, given: dict[str, float], tone: tuple[float, float, float]) -> dict:
    maker, base = Maker(sex), make_human.base()
    rig, survey = maker.rig, maker.survey
    settings, measured = maker.fit(survey.given(**given))
    vertices = maker.body(settings)
    shapes = sliders(maker, settings, measured)
    rests = bones(vertices)
    joint = {name: rests[i][:3, 3] for i, name in enumerate(rig.names)}
    up = joint["Head"] - joint["Neck"]
    middle, up = joint["Neck"] + RING * up, up / np.linalg.norm(up)
    steady(shapes, vertices, middle, up)
    weights = rig.weights.copy()
    # The ring goes with the neck's bone alone, as the end of a head's neck does.
    near = np.clip(1.0 - np.abs((vertices - middle) @ up) / STILL, 0.0, 1.0) * (
        weights[:, rig.names.index("Neck")] > 0.0
    )
    weights *= (1.0 - near)[:, None]
    weights[:, rig.names.index("Neck")] += near

    out.mkdir(parents=True, exist_ok=True)
    flat = {name: normals(vertices + moved, maker.triangles) for name, moved in shapes.items()}
    plain = normals(vertices, maker.triangles)
    skin = mesh("body")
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
        *(x[p] for name in shapes for x in (shapes[name], flat[name] - plain)),
    ]
    stack, below, above = cut(stack, skin.triangles, height)
    stack[3][len(p) :] = np.eye(len(rig.names))[rig.names.index("Neck")]  # or a turned head shows a slit
    vertex = dict(zip(("points", "normals", "uvs", "weights"), stack[:4], strict=True))
    moves = {name: (stack[4 + 2 * i], stack[5 + 2 * i]) for i, name in enumerate(shapes)}
    save(out / "body.glb", "Body", rests, vertex, moves, [("skin", tone, below), ("skin_head", tone, above)])

    worn, covered = suit(maker, vertices, weights, shapes, measured["crotch_height"], joint)
    save(out / "suit.glb", "Suit", rests, *worn)
    hidden = np.flatnonzero(covered(vertex["points"][np.unique(below)]))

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
        "colours": [list(tone)],
    }
    (out / "neck.json").write_text(json.dumps(neck) + "\n", encoding="utf-8")
    info = {
        "sex": sex,
        "measured": {name: round(value, 4) for name, value in measured.items()},
        "percentiles": {name: round(survey.percentile(name, value), 1) for name, value in measured.items()},
        "sliders": {name: [f"{name}_down", f"{name}_up"] for name in dict.fromkeys(s[: s.rindex("_")] for s in shapes)},
        "bone_moves": {
            name: {bone: (rig.heads[i] @ moved).round(6).tolist() for i, bone in enumerate(rig.names) if bone != "Root"}
            for name, moved in shapes.items()
        },
        "covered": {"suit": hidden.tolist()},
        "tone": list(tone),
        "roughness": ROUGH,
        "source": f"MakeHuman, CC0: {make_human.SOURCE}",
    }  # fmt: skip
    (out / "body.json").write_text(json.dumps(info) + "\n", encoding="utf-8")
    return info


def suit(
    maker: Maker,
    vertices: np.ndarray,
    weights: np.ndarray,
    shapes: dict[str, np.ndarray],
    crotch: float,
    joint: dict[str, np.ndarray],
) -> tuple[tuple, Callable[[np.ndarray], np.ndarray]]:
    """A shirt and shorts cut from the tights that MakeHuman's shapes move with the skin under them. Returns what
    ``save`` takes, and which points of the skin are well inside."""
    names, tights = maker.rig.names, mesh("helper-tights")
    welded = np.array(
        [[c[0], c[i], c[i + 1]] for c, _ in make_human.base().faces["helper-tights"] for i in range(1, len(c) - 1)]
    )
    plain, p = normals(vertices, welded), tights.points
    values = [(vertices + CLOTH * plain)[p], plain[p], tights.uvs, weights[p]]
    for moved in shapes.values():
        turned = normals(vertices + moved, welded) - plain
        values += [(moved + CLOTH * turned)[p], turned[p]]

    def sleeve(points: np.ndarray, held: np.ndarray, side: str) -> np.ndarray:
        shoulder, elbow = joint[side + "UpperArm"], joint[side + "LowerArm"]
        arm = held[
            :, [i for i, name in enumerate(names) if name.startswith(side) and ("Arm" in name or "Hand" in name)]
        ].sum(1)
        along = (points - shoulder) @ (elbow - shoulder) / ((elbow - shoulder) @ (elbow - shoulder)) - 0.45
        return np.where(arm > 0.5, along, -1.0)

    triangles = tights.triangles
    for line in (
        lambda points, held: 0.8 * crotch - points[:, 1],
        lambda points, held: 0.095 - np.linalg.norm(points - joint["Neck"] - [0.0, 0.0, 0.03], axis=1),
        lambda points, held: sleeve(points, held, "Left"),
        lambda points, held: sleeve(points, held, "Right"),
    ):
        off = line(values[0], values[3])
        off[np.abs(off) < 1e-6] = 1e-6
        values, triangles, _ = cut(values, triangles, off)
    vertex = dict(zip(("points", "normals", "uvs", "weights"), values[:4], strict=True))
    moves = {name: (values[4 + 2 * i], values[5 + 2 * i]) for i, name in enumerate(shapes)}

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
    parser.add_argument("--person", type=Path, help="who it is, as for build_head.py")
    options = parser.parse_args()
    wanted = {name: float(value) for name, value in (item.split("=") for item in options.measure)}
    if unknown := set(wanted) - set(FITTED):
        parser.error(f"unknown measurements {', '.join(sorted(unknown))}: choose from {', '.join(FITTED)}")
    who = person.load(options.person) if options.person else person.Person(seed=0)
    tone = np.exp(person_skin.tone(np.array([who.melanin])))[0]
    report = build(options.out, options.sex, wanted, tuple(tone.round(4).tolist()))
    for name, value in report["measured"].items():
        print(f"{name:14s} {value:7.3f}  percentile {report['percentiles'][name]:.0f}")
