"""Cuts a garment for a body that build_body.py made, sews it on that body and lets it hang.

python sew.py <body dir> t_shirt --over suit
"""

from __future__ import annotations

import argparse
import json
import struct
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path

import bending
import body_maps
import build_body
import drape
import godot_import
import laid
import net
import numpy as np
import patterns
import stitches
from PIL import Image
from scipy.sparse import coo_matrix, csr_matrix, vstack
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree
from scipy.spatial.distance import cdist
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
EDGE = 0.035  # metres from the edge of a garment within which what is under it stays, since it may show there
RIDES = 0.1  # the same at the hips, where a leg that steps forward lifts the hem
SKIRT = 0.09  # metres over which cloth well below the hips mixes the movement of both legs
LAID_HEM = 0.004  # metres that the edge of a small piece is turned in: further, and it shows through where that bends
LOOSE = 0.75  # how much of the neck's movement clothes do not follow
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


def _bent(
    first: np.ndarray, corner: np.ndarray, last: np.ndarray, down: np.ndarray, soft: float = 0.08
) -> tuple[np.ndarray, np.ndarray]:
    """Points ``down`` metres along an arm, and the way on from there. The corner is rounded over ``soft`` metres to
    each side of it, so that a sleeve does not start with a kink."""
    bend = np.linalg.norm(corner - first)
    ways = [(corner - first) / bend, (last - corner) / np.linalg.norm(last - corner)]
    share = np.clip((down - bend) / (2.0 * soft) + 0.5, 0.0, 1.0)[:, None]
    way = (1.0 - share) * ways[0] + share * ways[1]
    past = np.maximum(down - bend - soft, 0.0)[:, None]
    before = np.minimum(down, bend - soft)[:, None]
    turned = 2.0 * soft * ((share - 0.5 * share**2) * ways[0] + 0.5 * share**2 * ways[1])
    return first + before * ways[0] + turned + past * ways[1], way / np.linalg.norm(way, axis=1, keepdims=True)


def _wrapped(at: np.ndarray, deep: float) -> tuple[np.ndarray, np.ndarray]:
    """Half a ring, ``deep`` from front to middle, whose quarters are a little over 1 long: how far across and how far
    out it is ``at`` -1 to 1 along it."""
    turn = np.linspace(0.0, 0.5 * np.pi, 400)
    low, high = 0.0, 2.0
    for _ in range(40):
        wide = 0.5 * (low + high)
        long = patterns.length(np.stack([wide * np.sin(turn), deep * np.cos(turn)], 1))
        low, high = (wide, high) if long < 1.03 else (low, wide)
    line = patterns.evenly(np.stack([wide * np.sin(turn), deep * np.cos(turn)], 1), 400)
    steps = np.linspace(0.0, 1.0, 401)
    return np.sign(at) * np.interp(np.abs(at), steps, line[:, 0]), np.interp(np.abs(at), steps, line[:, 1])


def around(pattern: patterns.Pattern, cloth: patterns.Cloth, body: Body) -> np.ndarray:
    """Where the pieces hang before they are sewn: around the part of the body that they are for, touching nothing."""
    out, sizes = np.zeros((len(cloth.points), 3)), pattern.sizes
    neck, arms = body.joint("Neck"), body.weights[:, [_of_arm(n) for n in body.names]].sum(1)
    trunk = body.points[(arms < 0.1) & (body.points[:, 1] > neck[1] - 0.6) & (body.points[:, 1] < neck[1] - 0.05)]
    top = neck[1] + 0.02
    for number, name in enumerate(cloth.names):
        here = cloth.piece == number
        x, y = cloth.points[here].T
        match pattern.about[name]["on"]:
            case "chest" | "back" as side:
                ends = trunk[:, 2].max() + 0.03, trunk[:, 2].min() - 0.03
                edge = np.concatenate([cloth.edges[key] for key in cloth.edges if key[0] == name and "side" in key[1]])
                edge = cloth.points[edge]
                edge = np.abs(edge[np.argsort(edge[:, 1])])
                wide = np.interp(y, edge[:, 1], edge[:, 0])
                deep = 0.5 * (ends[0] - ends[1])
                across, along = _wrapped(x / wide, deep / edge[:, 0].min())
                # Round all the way up, so that nothing is stretched at the start: what is throws the cloth about.
                z = (1.0 if side == "chest" else -1.0) * wide * along + 0.5 * (ends[0] + ends[1])
                out[here] = np.stack([wide * across, y - sizes["long"] + top, z], 1)
            case "arm":
                left = name.endswith("+")
                side = "Left" if left else "Right"
                shoulder, elbow = body.joint(side + "UpperArm"), body.joint(side + "LowerArm")
                # Below the cap it narrows towards the cuff, and is closed all the way down.
                widest = int(np.abs(x).argmax())
                cuff = np.abs(x[y < y.min() + 1e-6]).max()
                part = np.clip((y[widest] - y) / (y[widest] - y.min()), 0.0, 1.0)
                wide = np.abs(x[widest]) * (1.0 - part) + cuff * part
                turn, far = np.pi * x / wide * (1.0 if left else -1.0), (1.04 * wide / np.pi)[:, None]
                middle, along = _bent(shoulder, elbow, body.joint(side + "Hand"), 0.01 - y)
                up = np.array([0.0, 1.0, 0.0]) - along * along[:, 1:2]
                up /= np.linalg.norm(up, axis=1, keepdims=True)
                front = np.array([0.0, 0.0, 1.0]) - along * along[:, 2:]
                front /= np.linalg.norm(front, axis=1, keepdims=True)
                out[here] = middle + far * (np.cos(turn)[:, None] * up + np.sin(turn)[:, None] * front)
            case "neck_front" | "neck_back" as side:
                turn, way = np.arcsin(x / np.abs(x).max()), 1.0 if side == "neck_front" else -1.0
                far = sizes["neck"] / (2.0 * np.pi) + 0.035
                ring = np.stack([far * np.sin(turn), y - sizes["long"], way * far * np.cos(turn)], 1)
                out[here] = ring + np.array([0.0, top + 0.01, neck[2] + 0.01])
            case "neck":  # all around, from the middle of the back to both sides of the front
                far = sizes["neck"] / (2.0 * np.pi) + 0.04
                turn = x / max(np.abs(x).max() / (0.97 * np.pi), far)
                ring = np.stack([far * np.sin(turn), y + top + 0.01, neck[2] + 0.01 - far * np.cos(turn)], 1)
                out[here] = ring
    return out


def padded(body: Body, points: np.ndarray, thick: float) -> np.ndarray:
    """Points of a body with pads on its shoulders: fullest over the end of the shoulder, nothing by the neck."""
    out = points.copy()
    neck = body.joint("Neck")
    for side in ("Left", "Right"):
        end = body.joint(side + "UpperArm")
        along = (points[:, 0] - neck[0]) / (end[0] - neck[0])
        over = _ease((along - 0.35) / 0.5) * _ease((1.35 - along) / 0.25)
        over *= _ease((points[:, 1] - end[1] + 0.02) / 0.05) * _ease((0.11 - np.abs(points[:, 2] - end[2])) / 0.08)
        out[:, 1] += thick * over
    return out


def solid(body: Body, under: list[Body], pads: float = 0.0) -> drape.Solid:
    """The body from the knees up and what it wears already, as something that cloth cannot enter."""

    def skin(of: Body) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        spots, weld = np.unique(of.points.round(6), axis=0, return_inverse=True)
        normals = build_body.normals(spots, weld.reshape(-1)[of.triangles])
        above = spots[:, 1] > body.joint("LeftLowerLeg")[1]
        spots = padded(body, spots, pads) if pads else spots
        ends = -from_edge(spots, normals, rim(weld.reshape(-1)[of.triangles]))
        return spots[above], normals[above], ends[above]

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
    shape, fabric = solid(body, under, pattern.pads), drape.Fabric(**pattern.fabric)
    wide = patterns.cut(pattern, max(spacing, COARSE))

    first = around(pattern, wide, body)
    hung = drape.hang(
        wide.points, wide.triangles, wide.sewn, closed(wide, True), first, shape, fabric, stiff=stiffness(pattern, wide)
    )
    if spacing >= COARSE:
        return wide, hung
    cloth = patterns.cut(pattern, spacing)
    start = drape.carry(wide.points, wide.triangles, wide.piece, hung, cloth.points, cloth.piece)
    sheet = cloth.points, cloth.triangles, cloth.sewn, closed(cloth, True)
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


def closed(cloth: patterns.Cloth, tacked: bool = False) -> np.ndarray:
    """For every point the number of its place, which it shares with those that are sewn (or also ``tacked``) to it."""
    pairs = cloth.sewn if tacked else cloth.sewn[~cloth.tacked]
    links = coo_matrix((np.ones(len(pairs)), tuple(pairs.T)), [len(cloth.points)] * 2)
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
    long = np.linalg.norm(turned, axis=1, keepdims=True)
    turned = np.where(long > 1e-6, turned, normal)  # in a corner no way may lead inwards
    return spots + far * inwards - under * normal, turned / np.linalg.norm(turned, axis=1, keepdims=True)


def finish(
    pattern: patterns.Pattern,
    cloth: patterns.Cloth,
    hung: np.ndarray,
    body: Body,
    flat: np.ndarray,
    raw: Sequence[str] = (),
) -> Garment:
    """Closes the seams for good and turns the hems in, so that an edge has the thickness of cloth. ``raw`` edges stay
    as they were cut: something is folded over them."""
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
    bare = np.zeros(len(spots), bool)
    for (piece, edge), row in cloth.edges.items():
        bare[place[row]] |= f"{piece.rstrip('+-')}.{edge.rstrip('+-')}" in raw
    return hemmed(spots, normal, place, triangles, flat, bare, LAID_HEM if pattern.hangs else HEM[1])


def hemmed(
    spots: np.ndarray,
    normal: np.ndarray,
    place: np.ndarray,
    triangles: np.ndarray,
    flat: np.ndarray,
    raw: np.ndarray | None = None,
    turned: float = HEM[1],
) -> Garment:
    """A sheet of cloth with its open edges turned in by ``turned``, but for edges between places that are ``raw``."""
    edges = rim(place[triangles])
    if raw is not None:
        edges = edges[~raw[edges].all(1)]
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
        row = (min(row[0], turned), *row[1:])
        at, faces_to = hem_row(spots[open_], normal[open_], inwards[open_], row)
        points.append(at)
        normals.append(faces_to)
        uvs.append(flat[first[open_]] + [0.0, 0.002 * step])
        places.append(np.where(step == 0, open_, last + (step - 1) * len(open_) + np.arange(len(open_))))
        if step:
            above, below = start + (step - 1) * len(open_), start + step * len(open_)
            faces += [np.stack([b + above, a + above, a + below], 1), np.stack([b + above, a + below, b + below], 1)]
    return Garment(*(np.concatenate(x) for x in (points, normals, uvs, faces, places)), len(triangles))


def dress(
    whole: patterns.Pattern, cloth: patterns.Cloth, garment: Garment, sheet: stitches.Sheet, spacing: float
) -> tuple[Garment, csr_matrix, np.ndarray]:
    """The garment with everything that is laid on it. For each vertex that this adds, the shares of the garment's own
    that it goes with; and where on the map of the stitches the edges of what was laid on throw their shade."""
    count, total = len(cloth.points), len(garment.points)
    spots, normal = np.zeros((2, garment.place.max() + 1, 3))
    spots[garment.place], normal[garment.place] = garment.points, garment.normals
    faces = garment.triangles[: garment.sheet]
    inwards = from_edge(spots, normal, rim(garment.place[faces]))[garment.place[:count]]
    host = laid.Host(garment.points[:count], garment.normals[:count], cloth.points, faces, cloth.piece, cloth.names)
    on, own = whole.part(True), sheet.uvs(cloth)
    added: list[Garment] = []
    goes, shade = [], []
    cut, pieces = laid.lay(on, host, cloth, inwards, spacing) if on.outlines else (cloth, {})
    uvs = sheet.uvs(cut)
    for name, one in pieces.items():
        own_uvs, down = uvs[cut.piece == cut.names.index(name)], one.sewn_down
        sheets = hemmed(one.points, one.normals, np.arange(len(one.points)), one.triangles, own_uvs, down, LAID_HEM)
        edges = rim(one.triangles)
        edges = edges[~down[edges].all(1)]
        edge = np.unique(edges)
        of = np.concatenate([np.arange(len(one.points)), np.tile(edge, len(ROWS))])
        added.append(sheets)
        goes.append(one.goes[of])
        ends = np.stack([one.over[edges[:, 0]] @ own, one.over[edges[:, 1]] @ own], 1)
        shade.append(ends[np.linalg.norm(ends[:, 0] - ends[:, 1], axis=1) < 3.0 * spacing])  # not from piece to piece
    for one in laid.buttons(whole, host):
        same = np.tile([stitches.HARD, sheet.size - stitches.HARD], (len(one.points), 1))
        added.append(Garment(one.points, one.normals, same, one.triangles, np.arange(len(one.points)), 0))
        goes.append(one.goes)
    if not added:
        return garment, csr_matrix((0, total)), np.empty((0, 2, 2))
    starts = total + np.cumsum([0, *(len(part.points) for part in added)])
    places = garment.place.max() + 1 + np.cumsum([0, *(part.place.max() + 1 for part in added)])
    joined = Garment(
        np.concatenate([garment.points, *(part.points for part in added)]),
        np.concatenate([garment.normals, *(part.normals for part in added)]),
        np.concatenate([garment.uvs, *(part.uvs for part in added)]),
        np.concatenate([garment.triangles, *(p.triangles + s for p, s in zip(added, starts, strict=False))]),
        np.concatenate([garment.place, *(p.place + s for p, s in zip(added, places, strict=False))]),
        garment.sheet,
    )
    shares = vstack(goes).tocsr()
    shares.resize((shares.shape[0], total))
    return joined, shares, np.concatenate([np.empty((0, 2, 2)), *shade])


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
    weights = bending.saved(between_legs(weights, spots, body))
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


def between_legs(weights: np.ndarray, spots: np.ndarray, body: Body) -> np.ndarray:
    """What hangs below the hips goes with both legs, the more so the nearer it is to the middle: if each half went with
    its own leg, a step would tear a skirt or a slit apart."""
    down = _ease((body.joint("LeftUpperLeg")[1] - 0.04 - spots[:, 1]) / 0.25)
    low = np.flatnonzero(down > 0.0)
    if not len(low):
        return weights
    some = low[np.random.default_rng(1).permutation(len(low))[:3000]]
    apart = cdist(spots[low] / [1.0, 0.4, 1.0], spots[some] / [1.0, 0.4, 1.0], "sqeuclidean")
    near = np.exp(-apart / (2.0 * np.maximum(SKIRT * down[low], 0.004)[:, None] ** 2)) + 1e-30
    mixed = near @ weights[some] / near.sum(1, keepdims=True)
    share = np.minimum(1.0, 4.0 * down[low])[:, None]
    out = weights.copy()
    out[low] = (1.0 - share) * weights[low] + share * mixed
    return out


def hang(
    weights: np.ndarray, shapes: dict[str, tuple[np.ndarray, np.ndarray]], names: list[str], much: float
) -> np.ndarray:
    """Hands ``much`` of what legs hold of a garment over to the hips, with the shapes of its joints. Returns for each
    point how much that was."""
    legs = [i for i, name in enumerate(names) if any(part in name for part in ("Leg", "Foot", "Toe"))]
    was = much * weights[:, legs].sum(1)
    weights[:, names.index("Hips")] += was
    weights[:, legs] *= 1.0 - much
    for name, both in shapes.items():
        if name.startswith(("left_", "right_")):
            shapes[name] = tuple((1.0 - was)[:, None] * x for x in both)
    return was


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


def raised(part: Body, turn: float) -> drape.Solid:
    """The trunk and thighs of a body, or of what is worn on it, with both legs raised by ``turn`` degrees."""
    joint = part.joint("LeftUpperLeg")
    share = thighs(part.weights, part.names)
    arms = sum(part.weights[:, i] for i, name in enumerate(part.names) if _of_arm(name))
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
    rim_ = hung_edge(garment)  # they go along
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


def covered(garment: Garment, body: Body, moves: net.Net, chest: float) -> np.ndarray:
    """Which points of the skin lie well under swinging cloth. Edges lower than ``chest`` are hems that ride up."""
    edges = np.unique(rim(garment.place[garment.triangles][: garment.sheet]))
    spots = np.zeros((garment.place.max() + 1, 3))
    spots[garment.place] = garment.points
    away, near = cKDTree(garment.points).query(body.points)
    under = ((garment.points[near] - body.points) * garment.normals[near]).sum(1) > 0.0
    # What is closest to an edge or its hem lies past the cloth, not under it.
    at = garment.place[near]
    under &= ~np.isin(at, edges) & (at <= garment.place[garment.triangles][: garment.sheet].max())
    # Every open edge has points of the net, so the nearest says how far it swings.
    swings = moves.loose[cKDTree(garment.points[moves.vertex]).query(spots[edges])[1]]
    stays = np.maximum(np.where(spots[edges][:, 1] < chest, RIDES, EDGE), 0.005 + np.ceil(swings / 0.01) * 0.01)
    for most in np.unique(stays):
        under &= cKDTree(spots[edges[stays == most]]).query(body.points)[0] > most
    return under & (away < 0.15)


def faced(part: Body) -> tuple[np.ndarray, np.ndarray]:
    """Its points, each once, and their normals."""
    spots, weld = np.unique(part.points.round(6), axis=0, return_inverse=True)
    return spots, build_body.normals(spots, weld.reshape(-1)[part.triangles])


def hung_edge(garment: Garment) -> np.ndarray:
    """The places on the edge of the sheet that its hems hang from: not all open edges have one."""
    faces = garment.triangles[: garment.sheet]
    count, sheets = faces.max() + 1, garment.place[faces].max() + 1
    return garment.place[count : count + (garment.place.max() + 1 - sheets) // (len(ROWS) - 1)]


def slits(cloth: patterns.Cloth, garment: Garment) -> list[tuple[np.ndarray, np.ndarray]]:
    """The places on both sides of every seam that was only tacked, the left side first: in a pattern that lies over."""
    out = []
    for seam in np.unique(cloth.seam[cloth.tacked]):
        pairs = cloth.sewn[cloth.seam == seam]
        if cloth.names[cloth.piece[pairs[0, 0]]].endswith("-"):
            pairs = pairs[:, ::-1]
        one, other = garment.place[pairs].T
        out.append((one[one != other], other[one != other]))
    return out


def woven(
    garment: Garment,
    weights: np.ndarray,
    body: Body,
    under: Sequence[Body],
    open_: Sequence[tuple[np.ndarray, np.ndarray]] = (),
    hangs: np.ndarray | None = None,
) -> net.Net:
    """The net that moves the garment in the game. ``open_`` as from ``slits``, ``hangs`` as from ``hang``."""
    free = np.zeros(garment.place.max() + 1)
    if hangs is not None:
        free[garment.place] = hangs
    spots, normals = np.zeros((2, garment.place.max() + 1, 3))
    spots[garment.place], normals[garment.place] = garment.points, garment.normals
    arms = np.zeros((len(spots), 2))
    for side, begins in enumerate(("Left", "Right")):
        some = [i for i, bone in enumerate(body.names) if bone.startswith(begins) and _of_arm(bone)]
        arms[garment.place, side] = weights[:, some].sum(1)
    faces = garment.place[garment.triangles][: garment.sheet]
    lies_on = [np.concatenate(x) for x in zip(*(faced(part) for part in under), strict=True)]
    return net.make(
        spots,
        normals,
        faces,
        rim(faces),
        arms,
        (lies_on[0], lies_on[1]),
        garment.place,
        body.joint("LeftUpperArm")[1] - 0.03,
        hung_edge(garment),
        open_,
        free,
    )


def make(folder: Path, name: str, part: str, spacing: float = 0.01, over: Sequence[str] = ()) -> dict[str, float]:
    """Writes <part>.glb into the body's folder and what it covers, of the skin and of the parts
    worn under it, into body.json, for ``AaaBody.wear``."""
    body = read(folder)
    whole = patterns.load(name, measured(body))
    pattern = whole.part(False)
    cloth, hung = sew(pattern, body, [read(folder, worn) for worn in over], spacing)
    sheet = stitches.lay(whole)
    folded = [edge for about in whole.about.values() for edge in about.get("laid", {}).get("along", [])]
    garment = finish(pattern, cloth, hung, body, sheet.uvs(cloth), folded)
    body.info.setdefault("sewn", {})[part] = round(sheet.size, 6)  # metres that the map of its stitches is wide
    body.info.setdefault("looks", {})[part] = whole.look
    body.info.setdefault("moves", {})[part] = whole.moves
    weights, shapes = follow(garment, body)
    outer = read(folder, over[-1]) if over else body
    clear(garment, shapes, outer)
    free = hang(weights, shapes, body.names, whole.hangs) if whole.hangs else None
    if free is None:
        lap(pattern, cloth, garment, weights, shapes, outer)
    under = [body, *(read(folder, worn) for worn in over)]
    moves = woven(garment, weights, body, under, slits(cloth, garment), free)
    chest = float(body.joint("Chest")[1])
    hidden = np.flatnonzero(covered(garment, body, moves, chest)[: body.first])
    body.info["covered"][part] = hidden.tolist()
    body.info.setdefault("covered_parts", {})[part] = {
        worn: np.flatnonzero(covered(garment, read(folder, worn), moves, chest)).tolist() for worn in over
    }
    garment, goes, shade = dress(whole, cloth, garment, sheet, spacing)
    weights = np.concatenate([weights, goes @ weights])
    shapes = {name: tuple(np.concatenate([x, goes @ x]) for x in both) for name, both in shapes.items()}
    moves.shares = np.concatenate([moves.shares, net.shared(goes, moves)])
    Image.fromarray(stitches.draw(whole, sheet, shade=shade)).save(folder / f"{part}_stitches.png")
    vertex = {"points": garment.points, "normals": garment.normals, "uvs": garment.uvs, "weights": weights}
    vertex["tangents"] = body_maps.tangents(garment.points, garment.normals, garment.uvs, garment.triangles)
    build_body.save(folder / f"{part}.glb", part, body.rests, vertex, shapes, [("cloth", COLOUR, garment.triangles)])
    net.write(folder / f"{part}.net", moves)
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
