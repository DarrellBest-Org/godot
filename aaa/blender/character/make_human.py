"""The MakeHuman body (makehumancommunity.org, CC0) as numpy arrays: one mesh for every woman and man, and the shapes
that make it somebody.

The files are fetched from a fixed commit of MPFB2 into ``~/.cache/aaa/makehuman`` when they are first needed; only its
assets are used, which are CC0, not its code. Metres, Y up, facing +Z, feet somewhere near zero.
"""

from __future__ import annotations

import gzip
import json
import os
import urllib.request
from dataclasses import dataclass
from functools import cache, lru_cache
from pathlib import Path

import numpy as np
from PIL import Image, ImageFilter

COMMIT = "30c159e4632ce72a6c0c6ec9650987cf432608cc"
SOURCE = f"https://raw.githubusercontent.com/makehumancommunity/mpfb2/{COMMIT}/src/mpfb/data/"
SCALE = 0.1  # its files are in decimetres
MOST = 5_000_000  # bytes; the largest file, the mesh, has about 1.5 million
PEOPLES = ("african", "asian", "caucasian")

# The bones of its rig for games by the names of Godot's SkeletonProfileHumanoid.
_SIDED = {
    "clavicle": "Shoulder", "upperarm": "UpperArm", "lowerarm": "LowerArm", "hand": "Hand", "thigh": "UpperLeg",
    "calf": "LowerLeg", "foot": "Foot", "ball": "Toes", "thumb_01": "ThumbMetacarpal", "thumb_02": "ThumbProximal",
    "thumb_03": "ThumbDistal",
} | {
    f"{finger}_0{i}": name + part
    for finger, name in (("index", "Index"), ("middle", "Middle"), ("ring", "Ring"), ("pinky", "Little"))
    for i, part in enumerate(("Proximal", "Intermediate", "Distal"), 1)
}  # fmt: skip
BONES = {
    "Root": "Root", "pelvis": "Hips", "spine_01": "Spine", "spine_02": "Chest", "spine_03": "UpperChest",
    "neck_01": "Neck", "head": "Head",
} | {f"{old}_{side[0].lower()}": side + new for old, new in _SIDED.items() for side in ("Left", "Right")}  # fmt: skip


def store() -> Path:
    base = os.environ.get("AAA_MAKEHUMAN_CACHE")
    return (Path(base) if base else Path.home() / ".cache" / "aaa" / "makehuman") / COMMIT[:10]


def fetch(name: str) -> Path:
    """One of its data files, from the cache or the web."""
    path = store() / name
    if not path.is_file():
        path.parent.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen(SOURCE + name, timeout=60) as reply:
            data = reply.read(MOST + 1)
        if len(data) > MOST:
            raise ValueError(f"{name} is larger than expected")
        part = path.with_suffix(f".{os.getpid()}.part")
        part.write_bytes(data)
        part.replace(path)
    return path


@dataclass(frozen=True)
class Base:
    vertices: np.ndarray
    uvs: np.ndarray
    faces: dict[str, list[tuple[list[int], list[int]]]]  # by group: corners of each polygon, and their UVs

    def group(self, name: str) -> np.ndarray:
        """The vertices of a group."""
        return np.unique([v for corners, _ in self.faces[name] for v in corners])


@lru_cache
def base() -> Base:
    vertices, uvs, faces, group = [], [], {}, ""
    with fetch("3dobjs/base.obj").open(encoding="utf-8") as lines:
        for line in lines:
            word, *rest = line.split() or [""]
            if word == "v":
                vertices.append([float(x) for x in rest[:3]])
            elif word == "vt":
                uvs.append([float(x) for x in rest[:2]])
            elif word == "g":
                group = rest[0]
            elif word == "f":
                corners = [corner.split("/") for corner in rest]
                polygon = (
                    [int(c[0]) - 1 for c in corners],
                    [int(c[1]) - 1 if len(c) > 1 and c[1] else 0 for c in corners],
                )
                faces.setdefault(group, []).append(polygon)
    return Base(np.array(vertices) * SCALE, np.array(uvs), faces)


@cache
def shape(name: str) -> np.ndarray:
    """How far a shape moves each vertex, by its file's name under ``targets``."""
    out = np.zeros_like(base().vertices)
    with gzip.open(fetch(f"targets/{name}.target.gz"), "rt", encoding="utf-8") as lines:
        for line in lines:
            words = line.split()
            if len(words) == 4 and not line.startswith("#"):
                out[int(words[0])] = [float(x) for x in words[1:]]
    return out * SCALE


def nails(size: int) -> np.ndarray:
    """Where fingers and toes have nails, 0 to 1 on a map of the body ``size`` texels wide."""
    out = np.zeros((size, size), np.float32)
    for name in ("finger", "toe"):
        with Image.open(fetch(f"textures/mpfb_{name}nails.jpg")) as image:
            drawn = (
                image.convert("L").filter(ImageFilter.GaussianBlur(1.0)).resize((size, size), Image.Resampling.BICUBIC)
            )
        share = np.clip((np.asarray(drawn, np.float32) / 255.0 - 0.3) / 0.4, 0.0, 1.0)
        out = np.maximum(out, share * share * (3.0 - 2.0 * share))
    return out


def _between(value: float, name: str) -> list[tuple[str, float]]:
    """A setting from 0 to 1 as shares of its least, average and greatest shape."""
    value = float(np.clip(value, 0.0, 1.0))
    shares = max(1.0 - 2.0 * value, 0.0), 1.0 - abs(2.0 * value - 1.0), max(2.0 * value - 1.0, 0.0)
    return [(kind + name, share) for kind, share in zip(("min", "average", "max"), shares, strict=True) if share]


def person(sex: str, muscle: float, weight: float, height: float, pairs: dict[str, float] | None = None) -> np.ndarray:
    """All vertices of a young adult, of equal parts of the three peoples it knows. ``pairs`` are shapes that come as
    "-incr" and "-decr", with a strength from -1 to 1."""
    out = base().vertices.copy()
    for people in PEOPLES:
        out += shape(f"macrodetails/{people}-{sex}-young") / len(PEOPLES)
    for lean, a in _between(muscle, "muscle"):
        for heavy, b in _between(weight, "weight"):
            out += a * b * shape(f"macrodetails/universal-{sex}-young-{lean}-{heavy}")
            for tall, c in _between(height, "height"):
                if tall != "averageheight":
                    out += a * b * c * shape(f"macrodetails/height/{sex}-young-{lean}-{heavy}-{tall}")
    for name, strength in (pairs or {}).items():
        if strength:
            out += abs(strength) * shape(name + ("-incr" if strength > 0.0 else "-decr"))
    return out


TWISTS = 3  # bones along each forearm


@dataclass(frozen=True)
class Rig:
    names: list[str]
    parents: list[int]
    heads: np.ndarray  # bones x vertices: joints lie at the mean of some vertices, so shapes move them exactly
    tails: np.ndarray
    weights: np.ndarray  # vertices x bones


@lru_cache
def rig() -> Rig:
    bones = json.loads(fetch("rigs/standard/rig.game_engine.json").read_text(encoding="utf-8"))
    table = json.loads(fetch("rigs/standard/weights.game_engine.json").read_text(encoding="utf-8"))["weights"]
    order: list[str] = []
    while len(order) < len(bones):  # parents first
        found = [name for name in bones if name not in order and bones[name]["parent"] in ("", *order)]
        if not found:
            raise ValueError("the rig's bones go round in a circle")
        order += found
    count = len(base().vertices)
    heads, tails = np.zeros((len(order), count)), np.zeros((len(order), count))
    weights = np.zeros((count, len(order)))
    for i, name in enumerate(order):
        for rows, end in ((heads, bones[name]["head"]), (tails, bones[name]["tail"])):
            at = {
                "CUBE": lambda end=end: base().group(end["cube_name"]),
                "MEAN": lambda end=end: end["vertex_indices"],
                "VERTEX": lambda end=end: [end["vertex_index"]],
            }[end["strategy"]]()
            rows[i, at] = 1.0 / len(at)
        for vertex, weight in table[name]:
            weights[vertex, i] = weight
    parents = [order.index(bones[name]["parent"]) if bones[name]["parent"] else -1 for name in order]
    weights /= np.maximum(weights.sum(1, keepdims=True), 1e-9)
    names = [BONES[name] for name in order]
    for side in ("Left", "Right"):  # ours, for a forearm that turns along its length; `twisting` gives them skin
        elbow, wrist = names.index(side + "LowerArm"), names.index(side + "Hand")
        along = heads[wrist] - heads[elbow]
        for i in range(1, TWISTS + 1):
            names.append(f"{side}LowerArmTwist{i}")
            parents.append(elbow)
            heads = np.vstack([heads, heads[elbow] + along * i / TWISTS])
            tails = np.vstack([tails, heads[-1] + along])
    return Rig(names, parents, heads, tails, np.pad(weights, ((0, 0), (0, len(names) - len(order)))))


def twisting(names: list[str], weights: np.ndarray, points: np.ndarray, joint: dict[str, np.ndarray]) -> np.ndarray:
    """The weights with the forearms' skin shared out over their twist bones: more of the turn the nearer it is to the
    hand, all of it at the wrist and none at the elbow."""
    out = weights.copy()
    for side in ("Left", "Right"):
        elbow, along = joint[side + "LowerArm"], joint[side + "Hand"] - joint[side + "LowerArm"]
        turn = np.clip((points - elbow) @ along / (along @ along) * 1.1 - 0.1, 0.0, 1.0) * TWISTS
        own = weights[:, names.index(side + "LowerArm")]
        for i in range(TWISTS + 1):
            bone = side + "LowerArm" + (f"Twist{i}" if i else "")
            out[:, names.index(bone)] = own * np.clip(1.0 - np.abs(turn - i), 0.0, 1.0)
    return out
