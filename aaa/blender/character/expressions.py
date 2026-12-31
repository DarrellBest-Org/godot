"""How a face moves: the kit's expression shapes (ARKit's names) fitted to a head, and the rig its hair follows.

The game keeps the shapes on the kit's own coarse mesh (``head.rig``), and every finer vertex and every hair follows one
of its triangles in the vertex shader (rig.gdshaderinc). As blend shapes of the finished mesh they would be 60 MB.

The kit's shapes move its average head. On a head whose eyes open less wide a full blink would push the upper lid
through the lower one, so the lids' travel is scaled to this head's own opening and kept outside the eyeball.
Kit space (cm) in, metres out.
"""

from __future__ import annotations

import struct
import zlib
from pathlib import Path
from typing import NamedTuple

import ageing
import folds
import ict_face
import numpy as np
from person import Person
from scipy.spatial import cKDTree
from skin_maps import Regions, smooth

STILL = 0.001  # movement below this (cm) is noise: leaving it out keeps the shapes sparse
LID_SHAPES = ("eyeBlink", "eyeSquint", "eyeLookDown", "eyeWide")
# Landmarks of each eye by the kit's side names: outer and inner column as (upper lid, lower lid).
LID_COLUMNS = {"L": ((44, 46), (43, 47)), "R": ((37, 41), (38, 40))}
CORNEA_CLEARANCE = 0.012
ALERT = 0.41  # cm above eye centre for a young alert upper lid (normal adult MRD1 is 4.0 to 4.5 mm)
AGE_DROOP = 0.06  # cm the upper lid settles between 28 and 80 years
LID_ASYMMETRY = 0.022  # cm max left-right difference in resting upper lid height
REST_FORBIDDEN = frozenset({"mouthSmile_L", "mouthSmile_R", "jawOpen", "mouthFunnel"})


def load(kit: Path, head: ict_face.Head) -> dict[str, np.ndarray]:
    """Movement of every kit vertex for each expression at full strength, for this head."""
    neutral = ict_face._vertices(kit / "generic_neutral_mesh.obj")
    files = [p for p in sorted(kit.glob("*.obj")) if not p.stem.startswith(("identity", "generic", "PupilDilate"))]
    shapes = {p.stem: ict_face._vertices(p) - neutral for p in files}
    for side, columns in LID_COLUMNS.items():
        travel = _lid_travel(head.vertices, neutral, shapes[f"eyeBlink_{side}"], columns)
        for name in LID_SHAPES:
            shapes[f"{name}_{side}"] = shapes[f"{name}_{side}"] * travel[:, None]
        eye = ict_face.eyeballs(head)["LR".index(side)]
        blink = shapes[f"eyeBlink_{side}"]
        shapes[f"eyeBlink_{side}"] = _clear_of_eye(head.vertices, blink, *eye)
    for shape in shapes.values():
        shape[np.linalg.norm(shape, axis=1) < STILL] = 0.0
    return shapes


def rest_lid_heights(who: Person) -> dict[str, float]:
    """Target upper-lid height (cm) above each eye's centre for an alert face at rest, slightly different left and
    right and settling gently with age."""
    rng = np.random.default_rng(who.seed + 92)
    base = ALERT - AGE_DROOP * ageing.years(who)
    shift = float(rng.uniform(-0.015, 0.015))
    asym = float(rng.choice([-1.0, 1.0]) * rng.uniform(0.008, LID_ASYMMETRY) * (1.0 - who.symmetry))
    return {"L": base + shift + 0.5 * asym, "R": base + shift - 0.5 * asym}


def rest_pose(who: Person) -> dict[str, float]:
    """Slight resting expression for a living, alert face: subtle brow, lower-lid and mouth tone, a little different
    left and right, shaped by seed and age. Never a smile and never parts the lips."""
    rng = np.random.default_rng(who.seed + 91)
    old = ageing.years(who)

    def pair(low: float, high: float, diff: float) -> tuple[float, float]:
        mean = float(rng.uniform(low, high))
        skew = float(rng.choice([-1.0, 1.0]) * rng.uniform(0.35 * diff, diff))
        return float(np.clip(mean + 0.5 * skew, 0.0, 0.22)), float(np.clip(mean - 0.5 * skew, 0.0, 0.22))

    # Alert lower-lid tone (orbicularis oculi) keeps the eyes focused rather than vacant.
    squint_l, squint_r = pair(0.05 + 0.03 * old, 0.11 + 0.04 * old, 0.03)
    cheek_l, cheek_r = pair(0.015, 0.045, 0.018)
    # Habitual brow set: older faces carry slightly more brow weight; one brow rests a touch higher than the other.
    brow_down_l, brow_down_r = pair(0.02 + 0.06 * old, 0.08 + 0.08 * old, 0.03)
    brow_out_l, brow_out_r = pair(0.01, 0.065 * (1.0 - 0.35 * old), 0.035)
    brow_in_l, brow_in_r = pair(0.0, 0.045, 0.022)
    # Composed mouth: gentle lip press and age-modulated corner weight, never a smile.
    press_l, press_r = pair(0.035, 0.095, 0.025)
    frown_l, frown_r = pair(0.05 * old, 0.02 + 0.08 * old, 0.015)
    dimple_l, dimple_r = pair(0.01, 0.04, 0.018)
    return {
        "eyeSquint_L": squint_l,
        "eyeSquint_R": squint_r,
        "cheekSquint_L": cheek_l,
        "cheekSquint_R": cheek_r,
        "browDown_L": brow_down_l,
        "browDown_R": brow_down_r,
        "browOuterUp_L": brow_out_l,
        "browOuterUp_R": brow_out_r,
        "browInnerUp_L": brow_in_l,
        "browInnerUp_R": brow_in_r,
        "mouthPress_L": press_l,
        "mouthPress_R": press_r,
        "mouthFrown_L": frown_l,
        "mouthFrown_R": frown_r,
        "mouthDimple_L": dimple_l,
        "mouthDimple_R": dimple_r,
        "mouthShrugLower": float(rng.uniform(0.015, 0.055)),
    }


def rest_lids(kit: Path, head: ict_face.Head, who: Person | None = None) -> None:
    """Sets the lids to an alert resting height and bakes a slight, asymmetric resting expression into ``head``."""
    who = who or Person()
    neutral = ict_face._vertices(kit / "generic_neutral_mesh.obj")
    targets = rest_lid_heights(who)
    pose = rest_pose(who)
    eyes = dict(zip(("L", "R"), ict_face.eyeballs(head), strict=True))
    travel: dict[str, np.ndarray] = {}
    moved = np.zeros_like(head.vertices)
    for side, columns in LID_COLUMNS.items():
        blink = ict_face._vertices(kit / f"eyeBlink_{side}.obj") - neutral
        travel[side] = _lid_travel(head.vertices, neutral, blink, columns)
        opening = float(np.mean([head.landmarks[up, 1] - head.landmarks[low, 1] for up, low in columns]))
        over = float(np.mean([head.landmarks[up, 1] for up, _ in columns]) - eyes[side][0][1])
        target = targets[side] * ict_face.iris(head) / ict_face.IRIS
        if over > target:
            share = float(np.clip((over - target) / max(opening, 0.1), 0.0, 0.22))
            delta = blink * (share * travel[side])[:, None]
            moved += _clear_of_eye(head.vertices, delta, *eyes[side])
        elif over < target and (kit / f"eyeWide_{side}.obj").exists():
            wide = ict_face._vertices(kit / f"eyeWide_{side}.obj") - neutral
            marks = np.array(ict_face.LANDMARKS)
            lift = float(np.mean([wide[marks[up], 1] for up, _ in columns]))
            share = float(np.clip((target - over) / max(lift, 0.1), 0.0, 0.5))
            delta = wide * (share * travel[side])[:, None]
            moved += _clear_of_eye(head.vertices, delta, *eyes[side])
    for name, weight in pose.items():
        if weight <= 0.0:
            continue
        path = kit / f"{name}.obj"
        if not path.exists():
            continue
        delta = (ict_face._vertices(path) - neutral) * weight
        if name.startswith(LID_SHAPES):
            side = name[-1]
            delta = _clear_of_eye(head.vertices, delta * travel[side][:, None], *eyes[side])
        moved += delta
    for start, end in ict_face.EYE_VERTICES:
        moved[start:end] = 0.0
    head.vertices = head.vertices + moved


def _lid_travel(
    vertices: np.ndarray, neutral: np.ndarray, blink: np.ndarray, columns: tuple[tuple[int, int], ...]
) -> np.ndarray:
    """Share of the kit's lid movement that just closes this head's eye, per vertex, from its place across the eye."""
    marks = np.array(ict_face.LANDMARKS)
    at, share = [], []
    for upper, lower in columns:
        up, low = marks[upper], marks[lower]
        opening = vertices[up, 1] - vertices[low, 1]
        kit_closes = blink[low, 1] - blink[up, 1]
        at.append(vertices[[up, low], 0].mean())
        share.append(opening / kit_closes)
    order = np.argsort(at)
    return np.interp(vertices[:, 0], np.array(at)[order], np.array(share)[order])


def _clear_of_eye(vertices: np.ndarray, shape: np.ndarray, centre: np.ndarray, tip: float) -> np.ndarray:
    """Pushes a closing lid out in front of the cornea where it would end inside it."""
    moving = np.linalg.norm(shape, axis=1) > STILL
    out = vertices + shape - centre
    away = np.linalg.norm(out, axis=1)
    ahead = out[:, 2] / np.maximum(away, 1e-6)
    # The cornea stands out of the globe over about 25 degrees around the axis.
    front = tip - 0.1 * tip * smooth(0.98, 0.84, ahead)
    push = np.where(moving & (ahead > 0.5), np.maximum(front + CORNEA_CLEARANCE - away, 0.0), 0.0)
    push *= smooth(0.0, 0.1, np.linalg.norm(shape, axis=1))
    return shape + out / np.maximum(away, 1e-6)[:, None] * push[:, None]


PARTS = tuple(
    getattr(ict_face, part)
    for part in ("FACE", "HEAD_AND_NECK", "MOUTH", "SOCKETS", "GUMS", "TEETH", "TEARS", "LASHES")
)
WIDE = 4096  # texels across the rig's textures


class Rig:
    """The kit's moving parts as triangles, and how each expression moves and turns their corners."""

    def __init__(self, head: ict_face.Head, shapes: dict[str, np.ndarray], seed: int) -> None:
        polygons = [i for part in PARTS for i in range(*part)]
        quads = np.array([(f[0], f[1], f[2], f[-1]) for f in (head.faces[i] for i in polygons)])
        used, index = np.unique(quads, return_inverse=True)
        quads = index.reshape(-1, 4)
        self.triangles = np.stack([quads[:, [0, 1, 2]], quads[:, [0, 2, 3]]], 1).reshape(-1, 3)
        self.first = {polygon: 2 * n for n, polygon in enumerate(polygons)}
        self.vertices = head.vertices[used]
        self.follows = np.zeros(len(used))  # share of a neck's movement each vertex goes along with
        self.names = list(shapes)
        self.moves = np.stack([shapes[name][used] for name in self.names])
        skin = np.isin(used, [i for face in head.faces[slice(*ict_face.FACE)] for i in face])
        self.gathers = np.zeros(self.moves.shape[:2])
        self.gathers[:, skin] = folds.gather(self.vertices[skin], self.moves[:, skin], Regions(head.landmarks), seed)
        rest = ict_face.vertex_normals(self.vertices, self.triangles)
        self.turns = np.stack(
            [ict_face.vertex_normals(self.vertices + move, self.triangles) - rest for move in self.moves]
        )
        self.turns[np.linalg.norm(self.turns, axis=2) < 0.002] = 0.0

    def nearest(self, points: np.ndarray, parts: tuple[tuple[int, int], ...]) -> np.ndarray:
        """The triangle of these parts that each point is tied to."""
        mine = np.concatenate([np.arange(self.first[a], self.first[b - 1] + 2) for a, b in parts])
        corners = self.vertices[self.triangles[mine]]
        wide = np.linalg.norm(np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]), axis=1) > 1e-5
        return mine[wide][cKDTree(corners[wide].mean(axis=1)).query(points)[1]]

    def place(self, points: np.ndarray, polygons: np.ndarray) -> np.ndarray:
        """Where points (n, 3) lie on the given kit polygons: triangle, then the weights of its second and third
        corner."""
        first = np.array([self.first[int(p)] for p in polygons])
        best = np.full(len(points), np.inf)
        out = np.zeros((len(points), 3))
        for half in (0, 1):
            corners = self.vertices[self.triangles[first + half]]
            a, b, p = corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0], points - corners[:, 0]
            aa, ab, bb = (a * a).sum(1), (a * b).sum(1), (b * b).sum(1)
            pa, pb = (p * a).sum(1), (p * b).sum(1)
            under = np.maximum(aa * bb - ab * ab, 1e-12)
            u, v = (bb * pa - ab * pb) / under, (aa * pb - ab * pa) / under
            u, v = np.clip(u, 0.0, 1.0), np.clip(v, 0.0, 1.0)
            total = np.maximum(u + v, 1.0)
            u, v = u / total, v / total
            off = np.linalg.norm(p - a * u[:, None] - b * v[:, None], axis=1)
            better = off < best
            best[better] = off[better]
            out[better] = np.stack([first + half, u, v], 1)[better]
        return out

    def write(self, path: Path) -> None:
        """ "ARG1", uint32 triangles, vertices, expressions and byte length, then that many bytes behind zlib: three
        textures WIDE across, RGBA. Corners (float32, a triangle a texel), rest positions (float32, metres) with the
        share of the neck's movement they follow in alpha, and for each expression a block of movements, how much the
        skin folds in alpha, and a block of turns (float16; a block starts a new row)."""

        def texture(values: np.ndarray, kind: str) -> bytes:
            texels = np.zeros((-(-len(values) // WIDE) * WIDE, 4), kind)
            texels[: len(values), : values.shape[1]] = values
            return texels.tobytes()

        body = texture(self.triangles, "<f4") + texture(np.column_stack([self.vertices * 0.01, self.follows]), "<f4")
        for move, gather, turn in zip(self.moves, self.gathers, self.turns, strict=True):
            body += texture(np.column_stack([move * 0.01, gather]), "<f2") + texture(turn, "<f2")
        counts = struct.pack("<4I", len(self.triangles), len(self.vertices), len(self.names), len(body))
        path.write_bytes(b"ARG1" + counts + zlib.compress(body, 9))


class Face(NamedTuple):
    """A head.rig under some expression, in metres."""

    corners: np.ndarray  # of each triangle
    rest: np.ndarray
    moved: np.ndarray
    folded: np.ndarray  # how much of its folds each vertex shows


def read(path: Path, weights: dict[str, float], names: list[str]) -> Face:
    data = path.read_bytes()
    triangles, vertices, _, length = struct.unpack_from("<4I", data, 4)
    body = memoryview(zlib.decompress(data[20:]))
    assert len(body) == length
    corner_texels, vertex_texels = (-(-n // WIDE) * WIDE for n in (triangles, vertices))
    corners = np.frombuffer(body, "<f4", triangles * 4).reshape(-1, 4)[:, :3].astype(int)
    rest = np.frombuffer(body, "<f4", vertices * 4, corner_texels * 16).reshape(-1, 4)[:, :3]
    posed = np.column_stack([rest, np.zeros(vertices)]).astype(float)
    start = (corner_texels + vertex_texels) * 16
    for name, weight in weights.items():
        at = start + names.index(name) * 2 * vertex_texels * 8
        posed += weight * np.frombuffer(body, "<f2", vertices * 4, at).reshape(-1, 4)
    return Face(corners, rest, posed[:, :3], posed[:, 3])


def follow(points: np.ndarray, rest: np.ndarray, moved: np.ndarray) -> np.ndarray:
    """Strand points (n, p, 3) carried by their triangles (n, 3 corners, 3) from rest to moved, as rig.gdshaderinc
    does: the root stretches with the skin, the strand only turns."""

    def frames(corner: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        b, c = corner[:, 1] - corner[:, 0], corner[:, 2] - corner[:, 0]
        up = np.cross(b, c)
        up /= np.linalg.norm(up, axis=1, keepdims=True)
        along = b / np.linalg.norm(b, axis=1, keepdims=True)
        return np.stack([b, c, up], -1), np.stack([along, up, np.cross(along, up)], -1)

    (flat, straight), (flat_moved, straight_moved) = frames(rest), frames(moved)
    stretch = flat_moved @ np.linalg.inv(flat)
    turn = straight_moved @ straight.transpose(0, 2, 1)
    root = points[:, :1]
    base = moved[:, None, 0] + np.einsum("nij,npj->npi", stretch, root - rest[:, None, 0])
    return base + np.einsum("nij,npj->npi", turn, points - root)
