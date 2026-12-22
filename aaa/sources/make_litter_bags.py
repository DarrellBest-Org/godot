"""Tied rubbish bags for the litter kit (game/addons/aaa_litter/bags/litter_bags.glb): cloth simulated, not modelled.

    python sources/make_litter_bags.py game/addons/aaa_litter/bags/litter_bags.glb

A bin bag is a tube of film sealed at the bottom. Here it is a grid of points that keep their distances, pulled down
round a random pile of rubbish and gathered at the neck, so its folds come from where the film has length to spare, as
on a real bag. The film is simulated on the full grid; the mesh takes every second point and keeps the full grid's
normals in `litter_bag_normals.png` (object space, one tile a bag, alpha: how loose the film hangs off what is inside).

Seeded: the same script writes the same files (same NumPy). Needs only NumPy and Pillow; four minutes on four cores.
"""

from __future__ import annotations

import json
import struct
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
from PIL import Image

AROUND = 192  # points round the tube (even, and a multiple of 4 for the bending pairs)
ALONG = 145  # points from the bottom seam to the open end
TIE_ROW = 122
STEPS = 520
ITERATIONS = 5
DT = 1.0 / 240.0
FILM = 0.004  # how far the film keeps off the contents and the floor (m)
# seed, circumference, length, how full (height of the pile against its width), lean of the neck (m)
BAGS = [
    (11, 1.45, 1.00, 0.64, 0.05),
    (23, 1.62, 1.06, 0.54, 0.10),
    (37, 1.15, 0.90, 0.66, 0.07),
    (52, 1.50, 0.98, 0.42, 0.14),
]


class Contents:
    """The rubbish: rounded boxes, as signed distances. `pile` heaps them inside a slumped ellipsoid."""

    def __init__(self, middles: np.ndarray, halves: np.ndarray, turns: np.ndarray, rounding: np.ndarray) -> None:
        self.middles, self.halves, self.turns, self.rounding = middles, halves, turns, rounding

    @classmethod
    def pile(cls, rng: np.random.Generator, radius: float, height: float) -> Contents:
        middles, halves, turns, rounding = [], [], [], []
        count = 15
        for i in range(count):
            level = (i + 0.5) / count
            angle = i * 2.4 + rng.uniform(-0.5, 0.5)
            wide = radius * np.sqrt(max(0.0, 1.0 - (level * 0.95) ** 2.2))
            size = rng.uniform(0.032, 0.062, 3) * (radius / 0.15)
            rim = max(0.0, wide - size.max() * 1.15)
            out = rim * np.sqrt(rng.uniform(0.35, 1.0))
            axis = rng.normal(size=3)
            axis /= np.linalg.norm(axis)
            spin = rng.uniform(0.0, 0.7 if level < 0.3 else 3.0)
            k = np.array([[0, -axis[2], axis[1]], [axis[2], 0, -axis[0]], [-axis[1], axis[0], 0]])
            turn = np.eye(3) + np.sin(spin) * k + (1.0 - np.cos(spin)) * k @ k
            reach = np.abs(turn) @ size
            y = max(reach[1] + FILM * 1.5, level * height)
            middles.append([out * np.cos(angle), y, out * np.sin(angle)])
            halves.append(size)
            turns.append(turn)
            rounding.append(size.min() * rng.uniform(0.35, 0.95))
        # A core, so the film never falls into the middle of the pile.
        core = np.array([radius * 0.62, height * 0.42, radius * 0.62])
        middles.append([0.0, core[1] + FILM * 1.5, 0.0])
        halves.append(core)
        turns.append(np.eye(3))
        rounding.append(core.min() * 0.85)
        return cls(np.array(middles), np.array(halves), np.array(turns), np.array(rounding))

    def top(self) -> float:
        """How high the pile reaches over its middle."""
        column = np.stack([np.zeros(200), np.linspace(0.0, 1.0, 200), np.zeros(200)], axis=1)
        return float(column[self.distance(column)[0] <= 0.0, 1].max())

    def distance(self, points: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """How far each point is from the contents, and the way out."""
        best = np.full(len(points), 1e9)
        way = np.zeros_like(points)
        for middle, half, turn, rounding in zip(self.middles, self.halves, self.turns, self.rounding, strict=True):
            local = (points - middle) @ turn
            inner = np.abs(local) - (half - rounding)
            outside = np.maximum(inner, 0.0)
            length = np.linalg.norm(outside, axis=1)
            deepest = inner.max(axis=1)
            d = np.where(length > 0.0, length, deepest) - rounding
            take = d < best
            if not take.any():
                continue
            normal = outside / np.maximum(length, 1e-9)[:, None]
            within = length <= 0.0
            normal[within] = np.eye(3)[inner[within].argmax(axis=1)]
            normal *= np.where(local < 0.0, -1.0, 1.0)
            best[take] = d[take]
            way[take] = (normal @ turn.T)[take]
        return best, way


def _pairs() -> list[tuple[np.ndarray, np.ndarray, str]]:
    """Point pairs in batches that share no point, so a batch can be solved at once."""
    index = np.arange(ALONG * AROUND).reshape(ALONG, AROUND)
    batches = []
    for start in range(2):
        a = index[:, start::2]
        batches.append((a, np.roll(index, -1, axis=1)[:, start::2], "around"))
        batches.append((index[start:-1:2], index[start + 1 :: 2], "along"))
        for shift in (-1, 1):
            batches.append((index[start:-1:2], np.roll(index, shift, axis=1)[start + 1 :: 2], "shear"))
        column = (np.arange(AROUND) // 2) % 2 == start
        batches.append((index[:, column], np.roll(index, -2, axis=1)[:, column], "bend_around"))
        rows = np.flatnonzero((np.arange(ALONG - 2) // 2) % 2 == start)
        batches.append((index[rows], index[rows + 2], "bend_along"))
    return [(a.ravel(), b.ravel(), kind) for a, b, kind in batches]


def simulate(seed: int, girth: float, length: float, fullness: float, lean: float) -> tuple[np.ndarray, np.ndarray]:
    """The film at rest: points (ALONG, AROUND, 3) and each one's distance from the contents."""
    rng = np.random.default_rng(seed)
    around, along = girth / AROUND, length / (ALONG - 1)
    radius = girth / (2.0 * np.pi)
    contents = Contents.pile(rng, radius * 0.97, radius * 2.0 * fullness)
    angles = np.arange(AROUND) / AROUND * 2.0 * np.pi
    v = np.arange(ALONG) / (ALONG - 1) * length
    # The open tube, standing; its foot flattens into the seam.
    circle = np.stack([np.cos(angles), np.zeros(AROUND), np.sin(angles)], axis=1) * radius * 1.03
    flat = np.stack(
        [
            (np.abs(np.arange(AROUND) / AROUND * 2.0 - 1.0) * 2.0 - 1.0) * girth / 4.0,
            np.zeros(AROUND),
            np.where(np.arange(AROUND) < AROUND / 2, 1.0, -1.0) * 0.002,
        ],
        axis=1,
    )
    foot = np.clip(v / (girth * 0.22), 0.0, 1.0)[:, None, None]
    points = flat[None] * (1.0 - foot) + circle[None] * foot
    points[..., 1] = np.maximum(v - girth * 0.13, 0.004)[:, None]
    ripple = sum(rng.uniform(0.3, 1.0) * np.sin(k * angles + rng.uniform(0, 6.3)) for k in (9, 13, 17, 22, 29))
    height = np.clip((v / length - 0.45) * 2.0, 0.0, 1.0)[:, None]
    points[..., 0::2] *= 1.0 + 0.012 * (ripple[None] * height)[..., None]
    points += rng.normal(scale=0.0006, size=points.shape)
    rest = {
        "around": around,
        "along": along,
        "shear": np.hypot(around, along),
        "bend_around": 2 * around,
        "bend_along": 2 * along,
    }
    # Film gives way along its folds but hardly stretches.
    give = {
        "around": (1.0, 0.35),
        "along": (1.0, 0.35),
        "shear": (0.45, 0.06),
        "bend_around": (0.0, 0.05),
        "bend_along": (0.0, 0.05),
    }
    batches = _pairs()
    p = points.reshape(-1, 3).astype(np.float32)
    speed = np.zeros_like(p)
    tie = np.arange((TIE_ROW - 1) * AROUND, (TIE_ROW + 2) * AROUND)
    seam = np.arange(AROUND)
    mate = (AROUND - seam) % AROUND
    side = np.array([np.cos(seed), 0.0, np.sin(seed)])
    top = float(contents.top())
    # Film does not collide with itself: where two layers lie on each other, what is higher up the bag is the outer one.
    film = FILM * (0.6 + 1.4 * np.repeat(np.arange(ALONG), AROUND).astype(np.float32) / ALONG)
    # Film is stiff enough to hold up the short end above the tie.
    weight = np.where(np.arange(len(p)) > tie[-1], 1.0, 9.8)
    for step in range(STEPS):
        t = step / STEPS
        speed[:, 1] -= weight * DT * min(1.0, 0.15 + 1.5 * t)
        # Air pressed out of the bag while it is tied: the film is drawn in.
        if t < 0.6:
            centre = np.array([0.0, radius * fullness, 0.0])
            inwards = centre - p
            speed += inwards / np.maximum(np.linalg.norm(inwards, axis=1), 0.02)[:, None] * 5.0 * DT
        speed *= 0.985 if t < 0.6 else 0.96
        before = p.copy()
        d, way = contents.distance(p)
        p += np.clip(speed * DT, -0.004, 0.004)
        ring = max(0.011, radius * (1.0 - t / 0.4))
        for _ in range(ITERATIONS):
            for a, b, kind in batches:
                apart = p[b] - p[a]
                now = np.sqrt(np.einsum("ij,ij->i", apart, apart) + 1e-14)
                stretch, squeeze = give[kind]
                off = now - rest[kind]
                move = apart * (0.5 * off / now * np.where(off > 0.0, stretch, squeeze))[:, None]
                p[a] += move
                p[b] -= move
            joined = 0.5 * (p[seam] + p[mate])
            # The seam stays under the rubbish that stands on it.
            joined[:, 0] -= joined[:, 0].mean()
            joined[:, 1:] = (0.0015, 0.0)
            p[seam] = joined
            neck = p[tie].mean(axis=0)
            arm = p[tie] - neck
            arm[:, 1] *= 0.9
            reach = np.maximum(np.linalg.norm(arm[:, 0::2], axis=1), 1e-6)
            arm[:, 0::2] *= np.minimum(1.0, ring / reach)[:, None]
            # Held up by the hand that ties it, then let down onto the rubbish, leaning.
            hold = np.array([0.0, top + 0.10, 0.0]) if t < 0.45 else np.array([0.0, top + 0.022, 0.0]) + side * lean
            p[tie] = neck + (hold - neck) * (0.02 if t < 0.8 else 0.005) + arm
            # Contact as planes found once a step.
            deep = np.maximum(film - d - np.einsum("ij,ij->i", p - before, way), 0.0)
            p += way * deep[:, None]
            low = p[:, 1] < 0.0015
            p[low, 1] = 0.0015
            p[low, 0::2] = before[low, 0::2] + 0.5 * (p[low, 0::2] - before[low, 0::2])
        # It drags on what it lies on.
        slide = p - before
        touching = d < FILM * 1.5
        slide[touching] *= 0.6 if t > 0.5 else 0.9
        speed = slide / DT
    d, _ = contents.distance(p)
    return p.reshape(ALONG, AROUND, 3), d.reshape(ALONG, AROUND)


def _normals(points: np.ndarray) -> np.ndarray:
    across = np.roll(points, -1, axis=1) - np.roll(points, 1, axis=1)
    along = np.gradient(points, axis=0)
    normal = np.cross(along, across)
    return normal / np.maximum(np.linalg.norm(normal, axis=2, keepdims=True), 1e-9)


def _mesh(points: np.ndarray, normals: np.ndarray) -> dict[str, np.ndarray]:
    """Every second point as a grid with a seam in its texture coordinates."""
    columns = np.append(np.arange(0, AROUND, 2), 0)
    rows = np.arange(0, ALONG, 2)
    grid = np.ix_(rows, columns)
    u = np.arange(len(columns)) * 2.0 / AROUND
    v = (rows + 0.5) / ALONG
    uv = np.stack(np.broadcast_arrays(u[None, :], v[:, None]), axis=2)
    index = np.arange(len(rows) * len(columns)).reshape(len(rows), len(columns))
    a, b, c, d = index[:-1, :-1], index[:-1, 1:], index[1:, 1:], index[1:, :-1]
    faces = np.stack([a, c, b, a, d, c], axis=2).reshape(-1)
    return {
        "POSITION": points[grid].reshape(-1, 3),
        "NORMAL": normals[grid].reshape(-1, 3),
        "TEXCOORD_0": uv.reshape(-1, 2),
        "indices": faces,
    }


def write_glb(path: Path, meshes: list[tuple[str, dict[str, np.ndarray]]]) -> None:
    blob = b""
    views: list[dict[str, int]] = []
    accessors: list[dict[str, object]] = []

    def add(values: np.ndarray, indices: bool) -> int:
        nonlocal blob
        data = values.astype("<u4" if indices else "<f4")
        views.append(
            {"buffer": 0, "byteOffset": len(blob), "byteLength": data.nbytes, "target": 34963 if indices else 34962}
        )
        accessor: dict[str, object] = {
            "bufferView": len(views) - 1,
            "componentType": 5125 if indices else 5126,
            "count": len(data),
            "type": "SCALAR" if indices else f"VEC{data.shape[1]}",
        }
        if not indices and data.shape[1] == 3:
            accessor |= {"min": data.min(axis=0).tolist(), "max": data.max(axis=0).tolist()}
        accessors.append(accessor)
        blob += data.tobytes()
        return len(accessors) - 1

    entries = []
    for name, parts in meshes:
        attributes = {key: add(values, False) for key, values in parts.items() if key != "indices"}
        entries.append(
            {"name": name, "primitives": [{"attributes": attributes, "indices": add(parts["indices"], True)}]}
        )
    document = {
        "asset": {"version": "2.0", "generator": "make_litter_bags.py"},
        "scene": 0,
        "scenes": [{"nodes": list(range(len(entries)))}],
        "nodes": [{"name": entry["name"], "mesh": i} for i, entry in enumerate(entries)],
        "meshes": entries,
        "accessors": accessors,
        "bufferViews": views,
        "buffers": [{"byteLength": len(blob)}],
    }
    text = json.dumps(document, separators=(",", ":")).encode()
    text += b" " * (-len(text) % 4)
    total = 12 + 8 + len(text) + 8 + len(blob)
    path.write_bytes(
        struct.pack("<4sII", b"glTF", 2, total)
        + struct.pack("<I4s", len(text), b"JSON")
        + text
        + struct.pack("<I4s", len(blob), b"BIN\0")
        + blob
    )


def main() -> None:
    out = Path(sys.argv[1])
    with ProcessPoolExecutor(3) as pool:
        films = list(pool.map(simulate, *zip(*BAGS, strict=True)))
    out.parent.mkdir(parents=True, exist_ok=True)
    meshes, tiles = [], []
    for number, (points, loose) in enumerate(films):
        # The middle of what it stands on is the origin, its lowest point the floor.
        points[..., 0::2] -= (
            points[..., 0::2].reshape(-1, 2).max(axis=0) + points[..., 0::2].reshape(-1, 2).min(axis=0)
        ) / 2
        points[..., 1] -= points[..., 1].min()
        normals = _normals(points)
        meshes.append((f"bag_{number}", _mesh(points, normals)))
        slack = np.clip(loose / 0.05, 0.0, 1.0)[..., None]
        tiles.append(np.concatenate([normals * 0.5 + 0.5, slack], axis=2))
        size = np.ptp(points.reshape(-1, 3), axis=0)
        print(f"bag_{number}: {size.round(3)} m, {len(meshes[-1][1]['indices']) // 3} triangles", flush=True)
    write_glb(out, meshes)
    sheet = (np.concatenate(tiles, axis=0) * 255.0).round().astype(np.uint8)
    Image.fromarray(sheet, "RGBA").save(out.with_name("litter_bag_normals.png"))


if __name__ == "__main__":
    main()
