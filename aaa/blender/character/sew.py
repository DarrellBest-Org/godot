"""Cuts a garment for a body that build_body.py made, sews it on that body and lets it hang.

python sew.py <body dir> t_shirt --over suit
"""

from __future__ import annotations

import argparse
import json
import struct
from collections.abc import Sequence
from dataclasses import dataclass, replace
from pathlib import Path

import bending
import body_maps
import build_body
import drape
import godot_import
import numpy as np
import patterns
import pierced
import stitches
from PIL import Image
from scipy.sparse import coo_matrix, csr_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree
from scipy.spatial.transform import Rotation

KINDS = {5121: "u1", 5123: "<u2", 5125: "<u4", 5126: "<f4"}
COARSE = 0.022  # metres: the triangles that it is first sewn from
EVEN = 0.014  # metres over which a ribbed band is evened out
HEM = (0.0016, 0.012)  # metres: how thick an edge is, and how far the cloth is turned in behind it
# The rows of points of a hem: how far in from the edge, how far under the cloth, which way it faces.
ROWS = ((0.0, 0.0, 0.6), (0.0, HEM[0], 0.0), (HEM[1], HEM[0], -1.0))
LAP = {"hip_half": 45.0, "hip_front": 100.0}  # shapes of raised thighs, and how far they are raised
HOLD = 0.16  # metres above the hip joint from which cloth stays as it is when a leg rises
CRUMPLE = 0.012  # metres: narrower folds in the lap are evened out
ROOM = 0.008  # metres: cloth that lies this near what is under it keeps its distance when a slider is moved
SNUG = 0.02  # metres: what is this near the cloth is covered, on whichever side of it
OVER = 0.003  # metres that cloth stays over what is under it in the armpit of a raised arm
# Metres from the arm's joint to what opens as it is raised, and how far around: below it, and for one raised to the
# front also before it.
PITS = {
    "arm_level": ((0.0, -0.11, 0.0), 0.13),
    "arm_up": ((0.0, -0.11, 0.0), 0.13),
    "arm_front": ((0.0, -0.05, 0.05), 0.17),
}
WIDE = 0.02  # metres over which cloth gives way there
CLEAR = 0.001  # metres that it is taken off a body that it was in: where more is lifted, its edge shows
UNFOLD = 0.02  # metres over which creases are evened out there
EDGE = 0.035  # metres from the edge of a garment within which what is under it stays, since it may show there
GAPES = 0.08  # the same in a sleeve: with the arm to the front one looks into it
UNDER = 0.01  # the same for what is worn under it: further in, all that could show of it is a patch that comes through
RIDES = 0.1  # the same at the hips, where a leg that steps forward lifts the hem
LOOSE = 0.75  # how much of the neck's movement clothes do not follow
BACK, FORTH = -25.0, 30.0  # degrees that a hanging arm swings as somebody walks
WALKS = (10.0, 20.0)  # degrees that it is off the chest then
LEAST = 0.0015  # metres that a sleeve stays off the arm in it where the chest presses it
DENT = 0.03  # metres over which it does so evenly
REACH = 0.03  # metres around a point of the sleeve that the side of the chest gives way
STRAIN = 0.5  # how much longer or shorter cloth may get when it is pressed flat
ROUNDS = 16  # in which sleeve and chest are moved apart
COLOUR = (0.32, 0.36, 0.42)
WIDTHS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


@dataclass
class Body:
    """What body.glb holds, both of its surfaces together."""

    points: np.ndarray
    triangles: np.ndarray
    weights: np.ndarray  # for every bone
    names: list[str]
    rests: np.ndarray
    shapes: dict[str, tuple[np.ndarray, np.ndarray]]
    info: dict
    first: int  # how many points the first surface has: the skin without the head's

    def joint(self, name: str) -> np.ndarray:
        return self.rests[self.names.index(name)][:3, 3]


def read(folder: Path, part: str = "body") -> Body:
    data = (folder / f"{part}.glb").read_bytes()
    size = struct.unpack_from("<I", data, 12)[0]
    head, blob = json.loads(data[20 : 20 + size]), data[28 + size :]

    def view(at: dict, kind: int, count: int, wide: int) -> np.ndarray:
        start = head["bufferViews"][at["bufferView"]]["byteOffset"] + at.get("byteOffset", 0)
        return np.frombuffer(blob, KINDS[kind], count * wide, start).reshape(count, wide)

    def values(number: int) -> np.ndarray:
        at = head["accessors"][number]
        wide = WIDTHS[at["type"]]
        out = view(at, at["componentType"], at["count"], wide) if "bufferView" in at else np.zeros((at["count"], wide))
        if "sparse" in at:
            few, out = at["sparse"], np.array(out)
            where = view(few["indices"], few["indices"]["componentType"], few["count"], 1)[:, 0]
            out[where] = view(few["values"], at["componentType"], few["count"], wide)
        return out

    model, skin = head["meshes"][0], head["skins"][0]
    names = [head["nodes"][i]["name"] for i in skin["joints"]]
    points, triangles, weights, moved, start = [], [], [], [], 0
    for surface in model["primitives"]:
        given = {name: values(number) for name, number in surface["attributes"].items()}
        held = np.zeros((len(given["POSITION"]), len(names)))
        np.add.at(held, (np.arange(len(held))[:, None], given["JOINTS_0"].astype(int)), given["WEIGHTS_0"])
        points.append(given["POSITION"].astype(float))
        weights.append(held / held.sum(1, keepdims=True))
        triangles.append(values(surface["indices"]).reshape(-1, 3).astype(int) + start)
        moved.append([(values(t["POSITION"]), values(t["NORMAL"])) for t in surface["targets"]])
        start += len(held)
    shapes = {
        name: tuple(np.concatenate([part[i][k] for part in moved]).astype(float) for k in (0, 1))
        for i, name in enumerate(model["extras"]["targetNames"])
    }
    rests = np.linalg.inv(values(skin["inverseBindMatrices"]).reshape(-1, 4, 4).transpose(0, 2, 1).astype(float))
    info = json.loads((folder / "body.json").read_text(encoding="utf-8"))
    return Body(
        np.concatenate(points),
        np.concatenate(triangles),
        np.concatenate(weights),
        names,
        rests,
        shapes,
        info,
        len(points[0]),
    )


def _of_arm(bone: str) -> bool:
    """Fingers are named after themselves, not after the hand."""
    return any(part in bone for part in ("Arm", "Hand", "Thumb", "Index", "Middle", "Ring", "Little"))


def measured(body: Body) -> dict[str, float]:
    """The body's measurements, and from its skeleton the width of its shoulders (over the bones' ends)."""
    apart = body.joint("LeftUpperArm")[0] - body.joint("RightUpperArm")[0]
    return body.info["measured"] | {"shoulders": float(apart)}


def around(pattern: patterns.Pattern, cloth: patterns.Cloth, body: Body) -> np.ndarray:
    """Where the pieces hang before they are sewn: around the part of the body that they are for, touching nothing."""
    out, sizes = np.zeros((len(cloth.points), 3)), pattern.sizes
    neck, arms = body.joint("Neck"), body.weights[:, [("Arm" in n or "Hand" in n) for n in body.names]].sum(1)
    trunk = body.points[(arms < 0.1) & (body.points[:, 1] > neck[1] - 0.6) & (body.points[:, 1] < neck[1] - 0.05)]
    top = neck[1] + 0.02
    for number, name in enumerate(cloth.names):
        here = cloth.piece == number
        x, y = cloth.points[here].T
        match pattern.about[name]["on"]:
            case "chest" | "back" as side:
                z = trunk[:, 2].max() + 0.03 if side == "chest" else trunk[:, 2].min() - 0.03
                out[here] = np.stack([x, y - sizes["long"] + top, np.full(len(x), z)], 1)
            case "arm":
                left = name.endswith("+")
                side = "Left" if left else "Right"
                shoulder, elbow = body.joint(side + "UpperArm"), body.joint(side + "LowerArm")
                along = (elbow - shoulder) / np.linalg.norm(elbow - shoulder)
                up = np.array([0.0, 1.0, 0.0]) - along * along[1]
                up /= np.linalg.norm(up)
                front = np.array([0.0, 0.0, 1.0]) - along * along[2]
                front /= np.linalg.norm(front)
                wide = np.abs(x).max()
                turn, far = np.pi * x / wide * (1.0 if left else -1.0), 1.04 * wide / np.pi
                out[here] = (
                    shoulder
                    + np.outer(-y + 0.01, along)
                    + far * (np.outer(np.cos(turn), up) + np.outer(np.sin(turn), front))
                )
            case "neck_front" | "neck_back" as side:
                turn, way = np.arcsin(x / np.abs(x).max()), 1.0 if side == "neck_front" else -1.0
                far = sizes["neck"] / (2.0 * np.pi) + 0.035
                ring = np.stack([far * np.sin(turn), y - sizes["long"], way * far * np.cos(turn)], 1)
                out[here] = ring + np.array([0.0, top + 0.01, neck[2] + 0.01])
    return out


def solid(body: Body, under: list[Body]) -> drape.Solid:
    """The body from the knees up and what it wears already, as something that cloth cannot enter."""

    def skin(of: Body) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        spots, weld = np.unique(of.points.round(6), axis=0, return_inverse=True)
        faces = weld.reshape(-1)[of.triangles]
        normals = build_body.normals(spots, faces)
        above = spots[:, 1] > body.joint("LeftLowerLeg")[1]
        return spots[above], normals[above], -from_edge(spots, normals, rim(faces))[above]

    out = drape.Solid(*skin(body)[:2])
    for part in under:
        points, normals, ends = skin(part)
        out = out.over(points, normals, ends=ends)
    return out


def stiffness(pattern: patterns.Pattern, cloth: patterns.Cloth) -> np.ndarray:
    own = np.array([pattern.about[name].get("stiff", 1.0) for name in cloth.names])[cloth.piece]
    return own * np.where(stitches.folded(pattern, cloth) > 1.0, 12.0, 1.0)


def sew(pattern: patterns.Pattern, body: Body, under: list[Body], spacing: float) -> tuple[patterns.Cloth, np.ndarray]:
    """The garment's cloth and where it hangs. It is sewn from wide triangles, which find their place quickly; the fine
    ones start from there and only have their small folds left to find."""
    shape, fabric = solid(body, under), drape.Fabric(**pattern.fabric)
    wide = patterns.cut(pattern, max(spacing, COARSE))

    first = around(pattern, wide, body)
    hung = drape.hang(
        wide.points, wide.triangles, wide.sewn, closed(wide), first, shape, fabric, stiff=stiffness(pattern, wide)
    )
    if spacing >= COARSE:
        return wide, hung
    cloth = patterns.cut(pattern, spacing)
    start = drape.carry(wide.points, wide.triangles, wide.piece, hung, cloth.points, cloth.piece)
    sheet = cloth.points, cloth.triangles, cloth.sewn, closed(cloth)
    return cloth, drape.hang(*sheet, start, shape, fabric, closing=0.0, resting=0.5, stiff=stiffness(pattern, cloth))


def outwards(cloth: patterns.Cloth, hung: np.ndarray, body: Body) -> np.ndarray:
    """The cloth's triangles, those of every piece turned so that its outside is away from the skin."""
    out = cloth.triangles.copy()
    a, b, c = hung[out].transpose(1, 0, 2)
    faces = np.cross(b - a, c - a)
    p, q, r = body.points[body.triangles].transpose(1, 0, 2)
    skin = np.cross(q - p, r - p)[cKDTree((p + q + r) / 3.0).query((a + b + c) / 3.0)[1]]
    inside_out = np.bincount(cloth.piece[out[:, 0]], (faces * skin).sum(1)) < 0.0
    turned = inside_out[cloth.piece[out[:, 0]]]
    out[turned] = out[turned][:, ::-1]
    return out


def closed(cloth: patterns.Cloth) -> np.ndarray:
    """For every point the number of its place, which it shares with those that are sewn to it."""
    links = coo_matrix((np.ones(len(cloth.sewn)), tuple(cloth.sewn.T)), [len(cloth.points)] * 2)
    return connected_components(links, directed=False)[1]


def rim(triangles: np.ndarray) -> np.ndarray:
    """Edges with a triangle on one side only, in the direction that the triangle has them."""
    edges = np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]])
    _, first, count = np.unique(np.sort(edges, 1), axis=0, return_index=True, return_counts=True)
    return edges[first[count == 1]]


@dataclass
class Garment:
    points: np.ndarray
    normals: np.ndarray
    uvs: np.ndarray
    triangles: np.ndarray
    place: np.ndarray  # number of each point's place in space; seams have several points in one
    sheet: int  # how many triangles are the cloth itself, before its hems


def sprung(
    pattern: patterns.Pattern, cloth: patterns.Cloth, place: np.ndarray, spots: np.ndarray, triangles: np.ndarray
) -> np.ndarray:
    """How far ribbed bands and hems move to run in even curves. Evened along them only, so that they stay as wide."""
    far = np.full(len(spots), np.inf)  # from the seam that the ribs start at
    for number, name in enumerate(cloth.names):
        if seam := pattern.about[name].get("rib"):
            line = [patterns.evenly(x, 200) for edge, x in pattern.outlines[name] if edge.rstrip("+-") == seam]
            here = cloth.piece == number
            np.minimum.at(far, place[here], cKDTree(np.concatenate(line)).query(cloth.points[here])[0])
        for edge, line in pattern.outlines[name]:  # a hem is folded double, and as springy
            if hem := pattern.about[name].get("finish", {}).get(edge.rstrip("+-"), {}).get("hem"):
                here = np.flatnonzero(cloth.piece == number)
                away = cKDTree(patterns.evenly(line, 200)).query(cloth.points[here])[0]
                np.minimum.at(far, place[here[away < 1.05 * hem]], away[away < 1.05 * hem])
    band = np.flatnonzero(np.isfinite(far))
    moves = np.zeros_like(spots)
    if not len(band):
        return moves
    apart = ((spots[band, None] - spots[None, band]) ** 2).sum(-1)
    near = np.exp(-apart / (2.0 * EVEN**2) - ((far[band, None] - far[None, band]) / 0.003) ** 2)
    near /= near.sum(1, keepdims=True)
    middle = near @ spots[band]
    # Along the band nothing moves, or its ribs would lie crooked.
    spread = np.einsum("ij,jk,jl->ikl", near, spots[band], spots[band]) - middle[:, :, None] * middle[:, None]
    along = np.linalg.eigh(spread)[1][:, :, -1]
    moved = middle - spots[band]
    moves[band] = moved - (moved * along).sum(1, keepdims=True) * along
    # The cloth beside the seam goes along.
    links = bending.links(spots, place[triangles])
    beside = bending.spread(np.concatenate([moves, np.isfinite(far)[:, None]], 1), links, spots, 0.01)
    others = ~np.isfinite(far)
    moves[others] = beside[others, :3]
    return moves


def from_edge(spots: np.ndarray, normal: np.ndarray, edges: np.ndarray) -> np.ndarray:
    """From every place on an open edge: along the cloth, away from the edge."""
    inwards = np.zeros_like(spots)
    along = spots[edges[:, 1]] - spots[edges[:, 0]]
    for end in (0, 1):
        np.add.at(inwards, edges[:, end], np.cross(normal[edges[:, end]], along))
    return inwards / np.maximum(np.linalg.norm(inwards, axis=1, keepdims=True), 1e-9)


def hem_row(
    spots: np.ndarray, normal: np.ndarray, inwards: np.ndarray, row: tuple[float, float, float]
) -> tuple[np.ndarray, np.ndarray]:
    far, under, facing = row
    turned = facing * normal - (1.0 - abs(facing)) * inwards
    return spots + far * inwards - under * normal, turned / np.linalg.norm(turned, axis=1, keepdims=True)


def finish(pattern: patterns.Pattern, cloth: patterns.Cloth, hung: np.ndarray, body: Body, flat: np.ndarray) -> Garment:
    """Closes the seams for good and turns the hems in, so that an edge has the thickness of cloth."""
    place = closed(cloth)
    count = np.bincount(place)
    spots = np.stack([np.bincount(place, hung[:, i]) for i in range(3)], 1) / count[:, None]
    triangles = outwards(cloth, hung, body)
    # A ribbed band is springy: it lies in one curve, without the corners of the cloth it was reckoned with.
    spots = spots + sprung(pattern, cloth, place, spots, triangles)
    normal = build_body.normals(spots, place[triangles])
    # A doubled piece stands out from the others, and rises from its seams.
    thick = np.array([pattern.about[name].get("thick", 0.0) for name in cloth.names])[cloth.piece]
    least = np.full(len(spots), np.inf)
    np.minimum.at(least, place, thick)
    spots = spots + least[:, None] * normal
    edges = rim(place[triangles])
    inwards = from_edge(spots, normal, edges)
    open_ = np.unique(edges)
    number = np.full(len(spots), -1)
    number[open_] = np.arange(len(open_))
    points, normals, uvs = [spots[place]], [normal[place]], [flat]
    places, faces, start, last = [place], [triangles], len(place), len(spots)
    first = np.full(len(spots), -1)
    first[place[::-1]] = np.arange(len(place))[::-1]
    a, b = number[edges].T
    for step, row in enumerate(ROWS):
        at, faces_to = hem_row(spots[open_], normal[open_], inwards[open_], row)
        points.append(at)
        normals.append(faces_to)
        uvs.append(flat[first[open_]] + [0.0, 0.002 * step])
        places.append(np.where(step == 0, open_, last + (step - 1) * len(open_) + np.arange(len(open_))))
        if step:
            above, below = start + (step - 1) * len(open_), start + step * len(open_)
            faces += [np.stack([b + above, a + above, a + below], 1), np.stack([b + above, a + below, b + below], 1)]
    return Garment(*(np.concatenate(x) for x in (points, normals, uvs, faces, places)), len(triangles))


def follow(garment: Garment, body: Body) -> tuple[np.ndarray, dict[str, tuple[np.ndarray, np.ndarray]]]:
    """The garment's weights and shapes: those of the skin under it, evened out, as loose cloth has no fine detail."""
    spots = np.zeros((garment.place.max() + 1, 3))
    spots[garment.place] = garment.points
    away, near = cKDTree(body.points).query(spots, k=12)
    close = 1.0 / (away + 0.01) ** 2
    close /= close.sum(1, keepdims=True)
    links = bending.links(spots, garment.place[garment.triangles])

    def taken(values: np.ndarray, wide: float) -> np.ndarray:
        return bending.spread((values[near] * close[..., None]).sum(1), links, spots, wide)

    weights = np.maximum(taken(body.weights, 0.03), 0.0)
    # Clothes lie on the shoulders: a collar goes with the chest, and only a little with the neck.
    chest = body.names.index("UpperChest")
    for name in ("Neck", "Head"):
        moved = LOOSE * weights[:, body.names.index(name)]
        weights[:, body.names.index(name)] -= moved
        weights[:, chest] += moved
    weights = bending.saved(weights)
    faces = garment.place[garment.triangles]
    plain, shapes = build_body.normals(spots, faces), {}
    for name, (moves, _) in body.shapes.items():
        moved = taken(moves, 0.02)
        moved[np.abs(moved).max(1) < 5e-5] = 0.0
        # Normals turn as the cloth does; the hem's own keep their difference.
        turned = build_body.normals(spots + moved, faces) - plain
        turned[np.abs(turned).max(1) < 1e-2] = 0.0
        shapes[name] = moved[garment.place], turned[garment.place]
    return weights[garment.place], shapes


def clear(garment: Garment, shapes: dict[str, tuple[np.ndarray, np.ndarray]], outer: Body) -> None:
    """Changes the shapes of the sliders so that the cloth moves out as far as what is under it, which may grow more
    than the skin that the cloth follows."""
    total = garment.place.max() + 1
    spots = np.zeros((total, 3))
    spots[garment.place] = garment.points
    faces = garment.place[garment.triangles]
    plain = build_body.normals(spots, faces)
    links = bending.links(spots, faces)
    under, weld = np.unique(outer.points.round(6), axis=0, return_inverse=True)
    first = np.unique(weld.reshape(-1), return_index=True)[1]
    skin = weld.reshape(-1)[outer.triangles]

    def room(cloth: np.ndarray, body: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        normals = build_body.normals(body, skin)
        near = cKDTree(body).query(cloth, k=4)[1]
        way = normals[near].mean(1)
        way /= np.maximum(np.linalg.norm(way, axis=1, keepdims=True), 1e-9)
        return ((cloth[:, None] - body[near]) * normals[near]).sum(2).mean(1), way

    rest = np.clip(room(spots, under)[0], 0.002, ROOM)
    for name in shapes:
        if name.startswith(("left_", "right_")):
            continue
        moves = np.zeros_like(spots)
        moves[garment.place] = shapes[name][0]
        body, was = under + outer.shapes[name][0][first], moves.copy()
        for _ in range(4):
            far, way = room(spots + moves, body)
            short = np.where(far > -0.03, np.maximum(rest - far, 0.0), 0.0)
            moves += np.maximum(short, bending.spread(short[:, None], links, spots, 0.01)[:, 0])[:, None] * way
        if np.abs(moves - was).max() < 5e-5:
            continue
        turned = build_body.normals(spots + moves, faces) - plain
        turned[np.abs(turned).max(1) < 1e-2] = 0.0
        shapes[name] = moves[garment.place], turned[garment.place]


def over_raised(
    garment: Garment, weights: np.ndarray, shapes: dict[str, tuple[np.ndarray, np.ndarray]], body: Body, outer: Body
) -> None:
    """Changes the shapes of raised arms so that the cloth stays outside what is under it. In an armpit that opens, skin
    and undershirt are drawn out of a fold by more than the cloth that follows them, evened out, and come through."""
    total = garment.place.max() + 1
    spots, share = np.zeros((total, 3)), np.zeros((total, len(body.names)))
    spots[garment.place], share[garment.place] = garment.points, weights
    faces = garment.place[garment.triangles]
    links, plain = bending.links(spots, faces), build_body.normals(spots, faces)
    seams = along_seams(garment, faces)
    hem = cKDTree(spots[np.unique(rim(faces))]).query(spots)[0]
    for side, way in (("left", 1.0), ("right", -1.0)):
        for bend in (one for one in bending.BENDS if one.name in PITS):
            name = f"{side}_{bend.name}"
            if name not in shapes:
                continue
            centre = body.joint(side.capitalize() + bend.bone)
            arm = [i for i, bone in enumerate(body.names) if bone.startswith(side.capitalize()) and _of_arm(bone)]
            turn = Rotation.from_rotvec(np.radians(bend.angle) * np.array(bend.axis, float) * [1.0, way, way])

            def up(points: np.ndarray, held: np.ndarray, turn: Rotation = turn, at: np.ndarray = centre) -> np.ndarray:
                return points + held[:, None] * (turn.apply(points - at) + at - points)

            held = share[:, arm].sum(1)
            moves = np.zeros_like(spots)
            moves[garment.place] = shapes[name][0]
            cloth = was = up(spots + moves, held)
            # Only in the armpit: in front and on top the cloth has its own folds, and an edge would show.
            to, wide = PITS[bend.name]
            here = _ease((wide - np.linalg.norm(spots - centre - np.array(to), axis=1)) / 0.05)
            if bend.name != "arm_front":
                # It was draped with the arm half down. Small creases from there would stay, and the seam zigzag.
                # Evened out up to a hem, that would draw the hem in.
                inner = here * _ease((hem - 1.5 * UNFOLD) / UNFOLD)
                cloth = cloth + inner[:, None] * (bending.spread(cloth, links, spots, UNFOLD) - cloth)
                cloth = cloth + inner[:, None] * straightened(cloth, seams, links)
            for _ in range(20):
                for under in (body, outer):
                    skin = up(under.points + under.shapes[name][0], under.weights[:, arm].sum(1))
                    places, weld = np.unique(skin.round(6), axis=0, return_inverse=True)
                    facing = build_body.normals(places, weld.reshape(-1)[under.triangles])
                    away, near = cKDTree(places).query(cloth, k=4)
                    out = facing[near].mean(1)
                    straight = np.linalg.norm(out, axis=1, keepdims=True)
                    out /= np.maximum(straight, 1e-9)
                    far = ((cloth[:, None] - places[near]) * facing[near]).sum(2).mean(1)
                    # Where the nearest skin faces both ways is the bottom of a fold that stays shut.
                    short = np.where((away[:, 0] < 0.03) & (straight[:, 0] > 0.5), np.maximum(OVER - far, 0.0), 0.0)
                    short = short * here
                    # One broad push that the rounds make far enough: a narrow one would show as a ridge.
                    cloth = cloth + bending.spread(short[:, None] * out, links, spots, WIDE)
            worn = [
                (up(one.points + one.shapes[name][0], one.weights[:, arm].sum(1)), one.triangles)
                for one in (body, outer)
            ]
            # To the front, an arm lies against the chest, and what is nearest says little.
            # And there cloth that only touches stays: lifted off the chest, it would show as a patch.
            front = bend.name == "arm_front"
            cloth = _come_out(was if front else cloth, worn, links, spots, centre, 0.0 if front else CLEAR)
            if np.abs(cloth - was).max() < 5e-5:
                continue
            mixed = np.eye(3) + held[:, None, None] * (turn.as_matrix() - np.eye(3))  # how the engine turns a point
            moves += np.linalg.solve(mixed, (cloth - was)[..., None])[..., 0]
            # Light that follows the skin is wrong in the fold of an armpit: all new there, only changed elsewhere.
            now = build_body.normals(cloth, faces)
            fresh, more = (
                np.linalg.solve(mixed, x[..., None])[..., 0] for x in (now, now - build_body.normals(was, faces))
            )
            fresh /= np.maximum(np.linalg.norm(fresh, axis=1, keepdims=True), 1e-9)
            more[np.abs(more).max(1) < 1e-2] = 0.0
            part, before = here[garment.place, None], shapes[name][1]
            lit = part * (fresh - plain)[garment.place] + (1.0 - part) * (before + more[garment.place])
            shapes[name] = moves[garment.place], lit


def along_seams(garment: Garment, faces: np.ndarray) -> np.ndarray:
    """Each place inside a seam with the two before and after it. Not where seams meet or end."""
    several = np.bincount(garment.place) > 1
    edges = np.unique(np.sort(np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]]), 1), axis=0)
    edges = edges[several[edges].all(1)]
    ways = np.concatenate([edges, edges[:, ::-1]])
    ways = ways[np.lexsort((ways[:, 1], ways[:, 0]))]
    first, count = np.unique(ways[:, 0], return_index=True, return_counts=True)[1:]
    first = first[count == 2]
    return np.stack([ways[first, 0], ways[first, 1], ways[first + 1, 1]], 1)


def straightened(cloth: np.ndarray, seams: np.ndarray, links: csr_matrix) -> np.ndarray:
    """What moves seams out of a zigzag, and the cloth around them along. Evening out all of the cloth does not do it:
    where seams meet, its triangles are too irregular."""
    line, moves = cloth.copy(), np.zeros_like(cloth)
    at, before, after = seams.T
    for _ in range(8):
        line[at] = 0.5 * line[at] + 0.25 * (line[before] + line[after])
    for _ in range(6):
        moves = links @ moves
        moves[seams] = (line - cloth)[seams]  # where seams meet or end, nothing
    return moves


def _come_out(
    cloth: np.ndarray, under: list[tuple[np.ndarray, np.ndarray]], links: np.ndarray, spots: np.ndarray,
    centre: np.ndarray, touch: float,
) -> np.ndarray:  # fmt: skip
    """Moves cloth out of a body in a pose, each point to the closest skin that shows there, and off what is worn on
    it: ``under`` has both, the skin first. Skin in the fold between an arm and the chest is no way out.
    ``touch``: how close to the surface (m) cloth that is still outside may lie."""
    some = np.flatnonzero(np.linalg.norm(cloth - centre, axis=1) < 0.3)
    by, ways = [], []
    for points, triangles in under:
        corners = points[triangles]
        out = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
        out /= np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-12)
        near = cKDTree(cloth[some]).query(corners.mean(1))[0] < 0.05
        by.append(corners.mean(1)[near])
        ways.append(out[near])
    middles, out = np.concatenate(by), np.concatenate(ways)
    places, faces = pierced.welded(*under[0])
    shows = pierced.winding(middles + 0.001 * out, places, faces) < 0.5
    middles, out = middles[shows], out[shows]
    tree = cKDTree(middles)
    inside, asked = np.zeros(len(cloth), bool), some
    for _ in range(12):
        inside[asked] = pierced.winding(cloth[asked], places, faces) > 0.5
        within = np.flatnonzero(inside)
        away, close = tree.query(cloth[some])
        over = ((cloth[some] - middles[close]) * out[close]).sum(1)
        push = np.zeros_like(cloth)
        tight = (away < 0.015) & (over < touch)
        push[some[tight]] = ((CLEAR - over)[:, None] * out[close])[tight]
        if len(within):
            at = tree.query(cloth[within])[1]
            push[within] = middles[at] + CLEAR * out[at] - cloth[within]
        if np.abs(push).max() < 3e-4:
            break
        step = bending.spread(push, links, spots, 0.015)
        cloth = cloth + step
        asked = some[np.abs(step[some]).max(1) > 1e-4]
    return cloth


def eased(garment: Garment, weights: np.ndarray, shapes: dict[str, tuple[np.ndarray, np.ndarray]], body: Body) -> None:
    """Changes the shapes of the hanging arms so that the cloth lies evenly over the shoulders. It is draped with
    the arms away from the body, and its small folds bunch up on the outside of the shoulder when they come down."""
    total = garment.place.max() + 1
    spots, share = np.zeros((total, 3)), np.zeros((total, len(body.names)))
    spots[garment.place], share[garment.place] = garment.points, weights
    faces = garment.place[garment.triangles]
    links = bending.links(spots, faces)
    plain = build_body.normals(spots, faces)
    bend = next(one for one in bending.BENDS if one.name == "arm_down")
    for side, way in (("left", 1.0), ("right", -1.0)):
        name = f"{side}_{bend.name}"
        if name not in shapes:
            continue
        centre = body.joint(side.capitalize() + bend.bone)
        arm = [i for i, bone in enumerate(body.names) if bone.startswith(side.capitalize()) and _of_arm(bone)]
        turn = Rotation.from_rotvec(np.radians(way * bend.angle) * np.array(bend.axis, float))

        def hung(points: np.ndarray, held: np.ndarray, turn: Rotation = turn, at: np.ndarray = centre) -> np.ndarray:
            return points + held[:, None] * (turn.apply(points - at) + at - points)

        held = share[:, arm].sum(1)
        moves = np.zeros_like(spots)
        moves[garment.place] = shapes[name][0]
        skin = hung(body.points + body.shapes[name][0], body.weights[:, arm].sum(1))
        cloth = hung(spots + moves, held)
        facing = build_body.normals(skin, body.triangles)
        near = cKDTree(skin).query(cloth, k=6)[1]
        off = ((cloth[:, None] - skin[near]) * facing[near]).sum(2).mean(1)
        out = facing[near].mean(1)
        out /= np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-9)
        level = bending.spread(off[:, None], links, spots, 0.03)[:, 0]
        # On the outside only, and not down at the hem: there the sleeve hangs free.
        part = _ease(way * out[:, 0] / 0.5) * _ease((0.12 - np.linalg.norm(cloth - centre, axis=1)) / 0.04)
        lift = (part * (level - off))[:, None] * out
        mixed = np.eye(3) + held[:, None, None] * (turn.as_matrix() - np.eye(3))  # how the engine turns a point
        moves += np.linalg.solve(mixed, lift[..., None])[..., 0]
        turned = build_body.normals(spots + moves, faces) - plain
        turned[np.abs(turned).max(1) < 1e-2] = 0.0
        shapes[name] = moves[garment.place], turned[garment.place]


def hangs(body: Body, side: str) -> float:
    """How far off straight down (degrees) an arm hangs, because the chest is in its way. ``AaaSolidBody`` lets no arm
    further in. Close to the armpit they always overlap: what counts is the lower half of the upper arm."""
    way = 1.0 if side == "Left" else -1.0
    bend = next(one for one in bending.BENDS if one.name == "arm_down")
    centre = body.joint(side + bend.bone)
    far = np.linalg.norm(body.points - centre, axis=1) / np.linalg.norm(body.joint(side + "LowerArm") - centre)
    limb = body.weights[:, [i for i, n in enumerate(body.names) if n.startswith(side) and _of_arm(n)]].sum(1)
    upper = (limb > 0.9) & (far > 0.6) & (far < 1.1)
    chest = body.triangles[((limb < 0.3) & (way * body.points[:, 0] > 0.0))[body.triangles].all(1)]
    moves = body.shapes[f"{side.lower()}_{bend.name}"][0]
    if not upper.any() or not len(chest):
        return 0.0
    for off in np.arange(0.0, 45.0, 1.0):
        turn = Rotation.from_rotvec([0.0, 0.0, np.radians(way * (bend.angle + off))])
        flesh = body.points + _shown(off) * moves
        flesh = flesh + limb[:, None] * (turn.apply(flesh - centre) + centre - flesh)
        if _depth(flesh[upper], flesh, chest)[0].max() < 0.005:
            return float(off)
    return 45.0


def _shown(off: float) -> float:
    """How much of the shape for an arm that hangs is there, so many degrees off straight down."""
    return max(1.0 - off / 36.0, 0.3)


def parted(
    garment: Garment, weights: np.ndarray, shapes: dict[str, tuple[np.ndarray, np.ndarray]], body: Body, outer: Body
) -> Garment:
    """Presses sleeves and the sides of the chest flat against each other, so that they do not run through each other
    where a hanging arm swings between ``BACK`` and ``FORTH``. The sleeve gives way as far as the arm in it leaves
    room, and the side does the rest. An arm that walks is some way off the chest, and the shape for one that hangs
    straight down is hardly there: so what a walk takes is in the garment itself. The shapes of raised arms take it out
    again, and that of a hanging arm adds what is missing there. ``outer`` is what is worn under it, or the body."""
    total = garment.place.max() + 1
    spots, share = np.zeros((total, 3)), np.zeros((total, len(body.names)))
    spots[garment.place], share[garment.place] = garment.points, weights
    faces = garment.place[garment.triangles]
    links = bending.links(spots, faces)
    plain, pressed = build_body.normals(spots, faces), np.zeros_like(spots)
    bend = next(one for one in bending.BENDS if one.name == "arm_down")
    for side, way in (("left", 1.0), ("right", -1.0)):
        name = f"{side}_{bend.name}"
        if name not in shapes:
            continue
        centre = body.joint(side.capitalize() + bend.bone)
        arm = [i for i, bone in enumerate(body.names) if bone.startswith(side.capitalize()) and _of_arm(bone)]
        held = share[:, arm].sum(1)
        near = np.linalg.norm(spots - centre, axis=1) < 0.5
        sleeve, chest = near & (held > 0.6), near & (held < 0.4) & (way * spots[:, 0] > 0.0)
        of_sleeve, of_chest = faces[sleeve[faces].all(1)], faces[chest[faces].all(1)]
        if not len(of_sleeve) or not len(of_chest):
            continue
        layers = []
        for under in (body, outer):
            limb = under.weights[:, arm].sum(1)
            layers.append((under, limb, under.triangles[(limb[under.triangles] > 0.6).all(1)]))
        layers = [one for one in layers if len(one[2])]
        touched = [_depth(spots[sleeve], under.points, own)[0] > 0.0 for under, _, own in layers]
        touched[0][:] = False  # out of an arm it has to come anyway
        least = hangs(body, side.capitalize())
        down = np.zeros_like(spots)
        down[garment.place] = shapes[name][0]
        always = np.zeros_like(spots)
        walks = [max(one, least + one - WALKS[0]) for one in WALKS]
        for off, there, last in ((walks, 0.3, False), ([least], _shown(least), True)):
            more = np.zeros_like(spots)
            for _ in range(ROUNDS):
                cloth = spots + always + there * down + more
                flesh = [(under.points + there * under.shapes[name][0], limb, own) for under, limb, own in layers]
                step = _press(
                    cloth,
                    flesh,
                    centre,
                    [way * (bend.angle + one) for one in off],
                    held,
                    sleeve,
                    chest,
                    of_chest,
                    touched,
                )
                if step is None:
                    break
                # The sleeve point by point, the side in one broad dent that the next rounds make deep enough.
                narrow = bending.spread(step, links, spots, 0.008)
                wide = bending.spread(np.where(chest[:, None], step, 0.0), links, spots, DENT)
                more += np.where(sleeve[:, None], narrow, wide)
            if last:
                down = calmed(always + down + more / there, spots, faces, links) - always
            else:
                always = calmed(more, spots, faces, links)
        pressed += always
        found = {name: down}
        for raised_ in ("arm_level", "arm_up", "arm_front"):
            if f"{side}_{raised_}" in shapes:
                found[f"{side}_{raised_}"] = -always
                found[f"{side}_{raised_}"][garment.place] += shapes[f"{side}_{raised_}"][0]
        for one, moves in found.items():
            turned = build_body.normals(spots + always + moves, faces) - build_body.normals(spots + always, faces)
            turned[np.abs(turned).max(1) < 1e-2] = 0.0
            shapes[one] = moves[garment.place], turned[garment.place]
    turned = (build_body.normals(spots + pressed, faces) - plain)[garment.place]
    normals = garment.normals + turned
    normals /= np.maximum(np.linalg.norm(normals, axis=1, keepdims=True), 1e-9)
    return replace(garment, points=garment.points + pressed[garment.place], normals=normals)


def calmed(moves: np.ndarray, spots: np.ndarray, faces: np.ndarray, links: csr_matrix) -> np.ndarray:
    """``moves`` evened out where they would crumple the cloth. Where a chest is broad, a sleeve between it and the arm
    is pushed both ways, and a little of it in the crease, where nobody sees it, is better than a crumpled hem."""
    edges = np.unique(np.sort(np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]]), 1), axis=0)
    a, b = edges[np.linalg.norm(spots[edges[:, 0]] - spots[edges[:, 1]], axis=1) > 1e-3].T
    built = np.linalg.norm(spots[a] - spots[b], axis=1)
    for _ in range(200):
        long = np.linalg.norm(spots[a] + moves[a] - spots[b] - moves[b], axis=1) / built
        bad = (long > 1.0 + STRAIN) | (long < 1.0 - STRAIN)
        if not bad.any():
            break
        here = np.zeros(len(spots))
        here[a[bad]] = here[b[bad]] = 1.0
        here = np.maximum(here, links @ here)
        moves = moves + 0.5 * here[:, None] * (links @ moves - moves)
    return moves


def _press(
    built: np.ndarray, flesh: list[tuple[np.ndarray, np.ndarray, np.ndarray]], centre: np.ndarray, angles: list[float],
    held: np.ndarray, sleeve: np.ndarray, chest: np.ndarray, of_chest: np.ndarray, near: list[np.ndarray],
) -> np.ndarray | None:  # fmt: skip
    """How each point has to move, before the arm is turned, for the sleeve to come out of the chest. None if it is.
    ``flesh``: what is in the sleeve, each with how much it turns with the arm and its triangles,
    and ``near`` which points of the sleeve it does not push."""
    most, by = np.zeros(len(built)), np.zeros_like(built)
    for angle in angles:
        for swing in np.linspace(BACK, FORTH, 6):
            turn = Rotation.from_rotvec([np.radians(-swing), 0.0, 0.0]) * Rotation.from_rotvec(
                [0, 0, np.radians(angle)]
            )
            mixed = np.eye(3) + held[:, None, None] * (turn.as_matrix() - np.eye(3))
            cloth = np.einsum("nij,nj->ni", mixed, built - centre) + centre
            inner = np.flatnonzero(sleeve)
            deep, out = _depth(cloth[inner], cloth, of_chest)
            room = np.full(len(inner), np.inf)
            for layer, (points, limb, own) in enumerate(flesh):
                skin = points + limb[:, None] * (turn.apply(points - centre) + centre - points)
                through, off = _depth(cloth[inner], skin, own)
                left = np.where(through > 0.0, -through, _above(cloth[inner], skin, own)) - LEAST
                # A sleeve that lies in the arm comes out of it, even if the chest has to give way for that.
                # Not where it seemed to lie in an undershirt from the start, as at the end of its sleeve: a bump.
                comes = (through > 0.0) & ~near[layer]
                _more(most, by, inner, np.where(comes, -left, 0.0), off, mixed)
                room = np.minimum(room, left)
            sunk = deep > 5e-4
            if not sunk.any():
                continue
            gives = np.minimum(0.5 * deep, np.clip(room, 0.0, None))
            _more(most, by, inner, gives, out, mixed)
            # What the sleeve does not give, the side does, around each point that is still in it.
            beside = np.flatnonzero(chest)
            tree = cKDTree(cloth[inner[sunk]] + deep[sunk, None] * out[sunk])
            away, close = tree.query(cloth[beside], k=min(4, sunk.sum()))
            away, close = away.reshape(len(beside), -1), close.reshape(len(beside), -1)
            press = ((deep - gives)[sunk][close] * _ease((REACH - away) / (0.5 * REACH))).max(1)
            # All of it one way: one that follows each fold of the cloth would crumple it.
            into = -(out[sunk] * deep[sunk, None]).sum(0)
            into = np.broadcast_to(into / max(np.linalg.norm(into), 1e-9), (len(beside), 3))
            _more(most, by, beside, press, into, mixed)
    return by if most.max() >= 5e-4 else None


def _more(
    most: np.ndarray, by: np.ndarray, at: np.ndarray, far: np.ndarray, way: np.ndarray, mixed: np.ndarray
) -> None:
    """Notes how each point has to move, in the shape it was built in, where that is further than noted so far."""
    more = far > most[at]
    most[at[more]] = far[more]
    by[at[more]] = np.linalg.solve(mixed[at[more]], (far[:, None] * way)[more][..., None])[..., 0]


def _above(points: np.ndarray, places: np.ndarray, faces: np.ndarray) -> np.ndarray:
    """How far the closest triangles are."""
    return cKDTree(places[faces].mean(1)).query(points)[0]


def _depth(points: np.ndarray, places: np.ndarray, faces: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """How far behind a surface each point lies, 0 for what is in front or far from it, and the way out."""
    corner = places[faces]
    normal = np.cross(corner[:, 1] - corner[:, 0], corner[:, 2] - corner[:, 0])
    normal /= np.maximum(np.linalg.norm(normal, axis=1, keepdims=True), 1e-12)
    away, near = cKDTree(corner.mean(1)).query(points, k=6)
    close = 1.0 / (away**2 + 1e-6)
    close /= close.sum(1, keepdims=True)
    off = (((points[:, None] - corner.mean(1)[near]) * normal[near]).sum(2) * close).sum(1)
    way = (normal[near] * close[..., None]).sum(1)
    firm = np.linalg.norm(way, axis=1)
    way /= np.maximum(firm, 1e-9)[:, None]
    behind = (off < 0.0) & (away[:, 0] < 0.03) & (firm > 0.6)
    return np.where(behind, -off, 0.0), way


def raised(part: Body, turn: float) -> drape.Solid:
    """The trunk and thighs of a body, or of what is worn on it, with both legs raised by ``turn`` degrees."""
    joint = part.joint("LeftUpperLeg")
    share = thighs(part.weights, part.names)
    arms = sum(part.weights[:, i] for i, name in enumerate(part.names) if "Arm" in name or "Hand" in name)
    moves = mixed_shapes({name: shape[0] for name, shape in part.shapes.items()}, turn)
    points = leaned(part.points + moves, share, joint, turn)
    spots, weld = np.unique(part.points.round(6), axis=0, return_inverse=True)
    first = np.unique(weld.reshape(-1), return_index=True)[1]
    normals = build_body.normals(points[first], weld.reshape(-1)[part.triangles])
    points, share, arms, high = points[first], share[first], np.asarray(arms)[first], spots[:, 1] - joint[1]
    near = (high > -0.38) & (high < 0.3) & (arms < 0.5)
    # In the fold, skin of the trunk lies inside the thigh. Each is measured by itself. Where they were cut apart, a
    # wide strip is marked as open: past a narrow one, there would be solid lumps in the air that catch the cloth.
    trunk, legs = near & (share < 0.95), near & (share > 0.05)
    out = drape.Solid(points[trunk], normals[trunk], within=points[near], cut=share[trunk] > 0.5)
    for side in (1.0, -1.0):
        own = legs & (side * spots[:, 0] > 0.0)
        out = out.over(points[own], normals[own], cut=share[own] < 0.5)
    return out


def _ease(x: np.ndarray) -> np.ndarray:
    x = np.clip(x, 0.0, 1.0)
    return x * x * (3.0 - 2.0 * x)


def mixed_shapes(moves: dict[str, np.ndarray], turn: float) -> np.ndarray:
    """What the shapes of both thighs add with the legs raised by ``turn`` degrees: the engine mixes the nearest."""
    turns = [0.0, *LAP.values()]
    each = [sum(moves[f"{side}_{name}"] for side in ("left", "right")) for name in LAP]
    each = [np.zeros_like(each[0]), *each]
    k = min(int(np.searchsorted(turns, turn)), len(turns) - 1) or 1
    part = (turn - turns[k - 1]) / (turns[k] - turns[k - 1])
    return (1.0 - part) * each[k - 1] + part * each[k]


def thighs(weights: np.ndarray, names: list[str]) -> np.ndarray:
    return np.asarray(
        sum(weights[:, i] for i, name in enumerate(names) if name.endswith(("UpperLeg", "LowerLeg", "Foot", "Toes")))
    )


def leaned(points: np.ndarray, share: np.ndarray, joint: np.ndarray, turn: float) -> np.ndarray:
    """Where the engine's skinning puts points with both legs raised. Their axis is the same: across the body."""
    moved = Rotation.from_euler("x", -turn, degrees=True).apply(points - joint) + joint
    return points + share[:, None] * (moved - points)


def lap(
    pattern: patterns.Pattern,
    cloth: patterns.Cloth,
    garment: Garment,
    weights: np.ndarray,
    shapes: dict[str, tuple[np.ndarray, np.ndarray]],
    outer: Body,
) -> None:
    """Changes the shapes for raised thighs so that the cloth lies on them. Skin sinks into the fold of the hip there,
    and cloth that went with it would run through the leg. The legs rise under the cloth, step by step, and it hangs."""
    joint = outer.joint("LeftUpperLeg")
    count = len(cloth.points)
    spots, place = garment.points[:count], garment.place[:count]
    if spots[:, 1].min() > joint[1] + HOLD:
        return
    low = spots[:, 1] < joint[1] + HOLD + 0.1
    kept = low[cloth.triangles].all(1)
    used, triangles = np.unique(cloth.triangles[kept], return_inverse=True)
    number, own = np.unique(place[used], return_inverse=True)
    # Behind, cloth goes with the seat as skin does; in front it has to find its own way.
    behind = _ease((joint[2] + 0.02 - spots[used, 2]) / 0.05)
    held = (spots[used, 1] > joint[1] + HOLD) | (behind == 1.0)
    sheet = cloth.points[used], triangles.reshape(-1, 3), np.empty((0, 2), int), own.reshape(-1)
    stiff, fabric = stiffness(pattern, cloth)[used], drape.Fabric(**pattern.fabric)
    share, links = thighs(weights, outer.names)[:count][used], bending.links(spots, cloth.triangles)[used][:, used]

    def skinned(turn: float) -> np.ndarray:
        moved = mixed_shapes({name: shape[0] for name, shape in shapes.items()}, turn)[:count][used]
        return leaned(spots[used] + moved, share, joint, turn)

    at, turn, results = spots[used], 0.0, {}
    for name, angle in LAP.items():
        steps = np.linspace(turn, angle, max(2, round((angle - turn) / 9.0)) + 1)[1:]
        for turn in steps:
            legs, goes = raised(outer, turn), skinned(turn)
            at = np.where(held[:, None], goes, at)
            rest = 0.3 if turn == angle else 0.04
            at = drape.hang(*sheet, at, legs, fabric, closing=0.0, resting=rest, stiff=stiff, held=held)
        # Small crumples would stay as they are however the legs move on: only the wide folds are kept.
        lies, off = at, at - goes
        for _ in range(4):
            off = np.where(held[:, None], 0.0, bending.spread(off, links, spots[used], CRUMPLE))
            lies = goes + off
            close, deep, out = legs.push(lies, 0.005)
            lies[close] += deep[:, None] * out
            off = lies - goes
        results[name] = lies
    total = garment.place.max() + 1
    rests, share, plain = np.zeros((total, 3)), np.zeros(total), np.zeros((total, 3))
    rests[garment.place], plain[garment.place] = garment.points, garment.normals
    share[garment.place] = thighs(weights, outer.names)
    faces = garment.place[garment.triangles][: garment.sheet]
    sheets = place.max() + 1
    rim_ = garment.place[count : count + (total - sheets) // 2]  # the open edges, whose hems go along
    ease = _ease((joint[1] + HOLD - rests[:, 1]) / 0.06) * (1.0 - _ease((joint[2] + 0.02 - rests[:, 2]) / 0.05))
    ease = ease[:, None]
    left = _ease(0.5 + rests[:, 0] * np.sign(joint[0]) / 0.1)[:, None]
    smooth = build_body.normals(rests, faces)
    for name, posed in results.items():
        blend = np.eye(3) + share[:, None, None] * (
            Rotation.from_euler("x", -LAP[name], degrees=True).as_matrix() - np.eye(3)
        )
        goal = leaned(rests, share, joint, LAP[name])
        off = np.zeros_like(rests)
        off[number[own.reshape(-1)]] = posed - goal[number[own.reshape(-1)]]
        moves = np.linalg.solve(blend, off[..., None])[..., 0]
        was = [shapes[f"{side}_{name}"] for side in ("left", "right")]
        for side, half, (old, old_turned) in zip(("left", "right"), (left, 1.0 - left), was, strict=True):
            before = np.zeros_like(rests)
            before[garment.place] = old
            shapes[f"{side}_{name}"] = (ease * half * moves + (1.0 - ease) * before)[garment.place], old_turned
        # The light: normals of the cloth as it lies, turned back by what skinning will do to them.
        both = sum(shapes[f"{side}_{name}"][0] for side in ("left", "right"))
        whole = np.zeros_like(rests)
        whole[garment.place] = both
        lies = leaned(rests + whole, share, joint, LAP[name])
        normal = build_body.normals(lies, faces)
        # The part of a hem that is folded under lies along the cloth in this pose too.
        inwards = from_edge(lies, normal, rim(faces))
        for step, row in enumerate(ROWS[1:]):
            here = slice(sheets + step * len(rim_), sheets + (step + 1) * len(rim_))
            lies[here], normal[here] = hem_row(lies[rim_], normal[rim_], inwards[rim_], row)
        hems = np.linalg.solve(blend[sheets:], (lies - goal)[sheets:][..., None])[..., 0]
        both_of = np.concatenate([rim_, rim_])
        for side, half in (("left", left), ("right", 1.0 - left)):
            moved = np.zeros_like(rests)
            moved[garment.place] = shapes[f"{side}_{name}"][0]
            moved[sheets:] = ease[both_of] * half[both_of] * hems + (1.0 - ease[both_of]) * moved[sheets:]
            shapes[f"{side}_{name}"] = moved[garment.place], shapes[f"{side}_{name}"][1]
        back = np.linalg.solve(blend, normal[..., None])[..., 0]
        back /= np.maximum(np.linalg.norm(back, axis=1, keepdims=True), 1e-9)
        turned = back - np.where((np.arange(total) < sheets)[:, None], smooth, plain)
        for side, half in (("left", left), ("right", 1.0 - left)):
            moved, old_turned = shapes[f"{side}_{name}"]
            mixed = (ease * half * turned)[garment.place] + (1.0 - ease)[garment.place] * old_turned
            mixed[np.abs(mixed).max(1) < 1e-2] = 0.0
            shapes[f"{side}_{name}"] = moved, mixed


def covered(garment: Garment, weights: np.ndarray, body: Body, chest: float, gapes: float = UNDER) -> np.ndarray:
    """Which points of the skin lie well under the cloth. Edges lower than ``chest`` are hems that ride up. The end of a
    short sleeve is near the armpit, but only the arm shows in it: the side of the chest would come through the shirt
    when the arm is raised. ``gapes``: how far into a sleeve an arm shows."""
    edges = np.unique(rim(garment.place[garment.triangles][: garment.sheet]))
    spots = np.zeros((garment.place.max() + 1, 3))
    spots[garment.place] = garment.points
    arms = [i for i, name in enumerate(body.names) if _of_arm(name)]
    limb, sleeve = body.weights[:, arms].sum(1) > 0.5, weights[:, arms].sum(1) > 0.5
    # The side of the chest may lie nearer to the underside of a sleeve, which faces it, than to the cloth over it.
    away, near = cKDTree(garment.points).query(body.points)
    for whom, some in ((limb, np.flatnonzero(sleeve)), (~limb, np.flatnonzero(~sleeve))):
        if len(some) and whom.any():
            away[whom], own = cKDTree(garment.points[some]).query(body.points[whom])
            near[whom] = some[own]
    under = ((garment.points[near] - body.points) * garment.normals[near]).sum(1) > 0.0
    # In the fold of an armpit cloth lies on what is under it, or a little in it. An island left there would show.
    under = (under & (away < 0.15)) | (away < SNUG)
    held = np.zeros(len(spots))
    held[garment.place] = weights[:, arms].sum(1)
    sleeves = held[edges] > 0.5
    for some, whom, wide in ((edges[~sleeves], slice(None), EDGE), (edges[sleeves], limb, gapes)):
        if len(some):
            under[whom] &= cKDTree(spots[some]).query(body.points[whom])[0] > wide
    low = spots[edges][spots[edges][:, 1] < chest]
    return under & (cKDTree(low).query(body.points)[0] > RIDES) if len(low) else under


def make(folder: Path, name: str, part: str, spacing: float = 0.01, over: Sequence[str] = ()) -> dict[str, float]:
    """Writes <part>.glb into the body's folder and what it covers, of the skin and of the parts
    worn under it, into body.json, for ``AaaBody.wear``."""
    body = read(folder)
    pattern = patterns.load(name, measured(body))
    cloth, hung = sew(pattern, body, [read(folder, worn) for worn in over], spacing)
    sheet = stitches.lay(pattern)
    garment = finish(pattern, cloth, hung, body, sheet.uvs(cloth))
    Image.fromarray(stitches.draw(pattern, sheet)).save(folder / f"{part}_stitches.png")
    body.info.setdefault("sewn", {})[part] = round(sheet.size, 6)  # metres that the map of its stitches is wide
    weights, shapes = follow(garment, body)
    outer = read(folder, over[-1]) if over else body
    clear(garment, shapes, outer)
    eased(garment, weights, shapes, body)
    loose = garment  # says what it covers: pressed in, it may lie under what is worn below it
    garment = parted(garment, weights, shapes, body, outer)
    over_raised(garment, weights, shapes, body, outer)
    lap(pattern, cloth, garment, weights, shapes, outer)
    vertex = {"points": garment.points, "normals": garment.normals, "uvs": garment.uvs, "weights": weights}
    vertex["tangents"] = body_maps.tangents(garment.points, garment.normals, garment.uvs, garment.triangles)
    build_body.save(folder / f"{part}.glb", part, body.rests, vertex, shapes, [("cloth", COLOUR, garment.triangles)])
    chest = float(body.joint("Chest")[1])
    hidden = np.flatnonzero(covered(loose, weights, body, chest, GAPES)[: body.first])
    body.info["covered"][part] = hidden.tolist()
    body.info.setdefault("covered_parts", {})[part] = {
        worn: np.flatnonzero(covered(loose, weights, read(folder, worn), chest)).tolist() for worn in over
    }
    (folder / "body.json").write_text(json.dumps(body.info) + "\n", encoding="utf-8")
    godot_import.write(folder)
    a, b, c = cloth.points[cloth.triangles].transpose(1, 0, 2)
    x, y, z = hung[cloth.triangles].transpose(1, 0, 2)
    long = np.linalg.norm(np.stack([y - x, z - y, x - z]), axis=2)
    long /= np.linalg.norm(np.stack([b - a, c - b, a - c]), axis=2)
    return {
        "triangles": len(garment.triangles),
        "hidden": len(hidden),
        "stretch": [round(float(q), 3) for q in np.percentile(long, [1, 50, 99])],
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("body", type=Path, help="folder that build_body.py wrote")
    parser.add_argument("garment", help="a file, or the name of one in garments/")
    parser.add_argument("--part", help="name of the .glb it writes into that folder (default: the garment's)")
    parser.add_argument("--spacing", type=float, default=0.01, help="width of the cloth's triangles (%(default)s m)")
    parser.add_argument("--over", action="append", default=[], help="a part that is worn under it, such as suit")
    options = parser.parse_args()
    report = make(
        options.body, options.garment, options.part or Path(options.garment).stem, options.spacing, options.over
    )
    print(json.dumps(report))
