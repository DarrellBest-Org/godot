"""Builds the fine litter of a collapsed house (rags, paper, splinters, lath, handfuls of grit) with one atlas.

    /root/tools/bpyenv/bin/python blender/rubble_litter.py [--out game/addons/aaa_rubble/pieces] [--cache DIR]
        [--seed 7] [--pillow PYTHON] [--skip-textures]

Small things come as handfuls: one piece is a dozen crumbs or six slivers lying about each other, so a thousand crumbs
cost a hundred instances. Rags are pieces of cloth that Blender's cloth solver dropped, gathered, onto lumpy ground;
paper is a sheet bent along random creases. Every piece comes in three versions (``name``, ``name_mid``,
``name_far``), lies at rest and is closed, so that the shader needs no second side.

The atlas (1024 square) takes its wood, mortar and plaster from the textures of the sets beside it and its cloth from
one Poly Haven scan; the print on the paper is drawn, and says nothing. Pillow and SciPy are not in Blender's Python,
so ``--pillow`` names one that has them. The output follows from ``--seed``, the scan, those textures and Blender's
version.
"""

from __future__ import annotations

import argparse
import math
import subprocess
import sys
import urllib.request
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np

SLOT = "litter"
ATLAS = 1024
GUTTER = 6
SIBLINGS = Path(__file__).resolve().parents[1] / "game/addons/aaa_rubble/pieces"
CLOTH_SCAN = "rough_linen"
SCAN_URL = "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/2k/{name}/{name}_{layer}_2k.jpg"
CLOTH_VALUE = 0.42  # linear value of the cloth, neutral: the piece's own colour multiplies it
# Rectangles of the atlas in pixels, y down, their gutter outside them.
REGIONS = {
    "cloth": (6, 6, 628, 628),
    "print": (646, 6, 372, 308),
    "letter": (646, 326, 372, 308),
    "rough": (6, 646, 1012, 84),
    "fresh": (6, 742, 1012, 84),
    "lath": (6, 838, 1012, 60),
    "mortar": (6, 910, 500, 108),
    "plaster": (518, 910, 500, 108),
}
# Where the borrowed ones lie in the 2048 pixel atlas of another set: set, x, y (width and height as in REGIONS).
BORROWED = {
    "rough": ("timber", 40, 1300),
    "fresh": ("timber", 40, 1455),
    "lath": ("timber", 40, 700),
    "mortar": ("concrete", 60, 900),
    "plaster": ("stucco", 60, 900),
}

Array = np.ndarray
Mapping = Callable[[Array], Array]


# --- the atlas (Pillow and SciPy) -----------------------------------------------------------------------------


def paint_atlas(out: Path, cache: Path, seed: int) -> None:
    from PIL import Image
    from scipy.ndimage import gaussian_filter

    rng = np.random.default_rng(seed)

    def cloud(shape: tuple[int, int], cell: float) -> Array:
        noise = gaussian_filter(rng.normal(size=shape), cell, mode="wrap")
        return np.asarray((noise - noise.mean()) / noise.std())

    def decoded(image: Any) -> Array:
        value = np.asarray(image.convert("RGB"), np.float64) / 255
        return np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)

    def encoded(value: Array) -> Array:
        value = np.clip(value, 0, 1)
        return np.where(value <= 0.0031308, value * 12.92, 1.055 * value ** (1 / 2.4) - 0.055)

    albedo = np.full((ATLAS, ATLAS, 3), 0.25)
    normal = np.zeros((ATLAS, ATLAS, 3)) + np.array((0.5, 0.5, 1.0))
    orm = np.zeros((ATLAS, ATLAS, 3)) + np.array((1.0, 0.95, 0.0))

    def put(name: str, colour: Array, bumps: Array, rough: Array) -> None:
        x, y, width, height = REGIONS[name]
        cell = (slice(y - GUTTER, y + height + GUTTER), slice(x - GUTTER, x + width + GUTTER))
        pad = [(GUTTER, GUTTER), (GUTTER, GUTTER), (0, 0)]
        for target, part in ((albedo, colour), (normal, bumps), (orm, rough)):
            whole = np.broadcast_to(part, (height, width, 3))
            target[cell] = np.pad(whole, pad, mode="edge")

    for name, (other, left, top) in BORROWED.items():
        _, _, width, height = REGIONS[name]
        box = (left, top, left + width, top + height)
        maps = [Image.open(SIBLINGS / f"{other}_{layer}.jpg").crop(box) for layer in ("albedo", "normal", "orm")]
        put(name, decoded(maps[0]), np.asarray(maps[1]) / 255, np.asarray(maps[2]) / 255)

    # Cloth: the weave from the scan, its colour taken out; washed-out patches and dirt of its own.
    layers = {}
    for layer in ("diff", "nor_gl"):
        path = cache / f"{CLOTH_SCAN}_{layer}_2k.jpg"
        if not path.exists():
            cache.mkdir(parents=True, exist_ok=True)
            address = SCAN_URL.format(name=CLOTH_SCAN, layer=layer)
            request = urllib.request.Request(address, headers={"User-Agent": "asset-fetch/1.0"})
            with urllib.request.urlopen(request) as answer:
                path.write_bytes(answer.read())
        layers[layer] = Image.open(path).convert("RGB").resize((REGIONS["cloth"][2],) * 2, Image.Resampling.LANCZOS)
    weave = decoded(layers["diff"]).mean(axis=2)
    shape = weave.shape
    worn = 1 + 0.07 * cloud(shape, 40) + 0.05 * cloud(shape, 9) + 0.05 * cloud(shape, 2)
    dirt = np.clip(0.12 * cloud(shape, 45) + 0.12 * cloud(shape, 12) + 0.08 * cloud(shape, 3), 0, 0.5)[..., None]
    value = (weave / weave.mean() * worn * CLOTH_VALUE)[..., None]
    put(
        "cloth",
        value * (1 - dirt) + np.array((0.16, 0.12, 0.08)) * dirt,
        np.asarray(layers["nor_gl"]) / 255,
        orm[:1, :1],
    )

    for name in ("print", "letter"):
        _, _, width, height = REGIONS[name]
        ink = printed(width, height, name == "print", rng)
        # Creases: ridges and valleys between random lines, in the normal map and as a worn, pale line.
        rows, cols = np.mgrid[0:height, 0:width].astype(float)
        relief = np.zeros((height, width))
        for _ in range(9):
            angle, at = rng.uniform(0, math.pi), rng.uniform(-0.35, 0.35) * width
            relief += np.abs(
                (cols - width / 2) * math.cos(angle) + (rows - height / 2) * math.sin(angle) - at
            ) * rng.normal(0, 0.09)
        relief += 1.1 * cloud((height, width), 7)
        down, right = np.gradient(gaussian_filter(relief, 0.8))
        bumps = np.dstack([-right, down, np.ones_like(relief)])
        bumps /= np.linalg.norm(bumps, axis=2, keepdims=True)
        stain = np.clip(0.3 * cloud((height, width), 40) + 0.12 * cloud((height, width), 6), 0, 0.55)[..., None]
        sheet = np.array((0.56, 0.52, 0.42) if name == "print" else (0.68, 0.67, 0.62))
        page = sheet * (1 - 0.85 * ink[..., None])
        put(name, page * (1 - stain) + np.array((0.27, 0.2, 0.12)) * stain, bumps * 0.5 + 0.5, orm[:1, :1])

    for name, pixels, quality in (
        ("albedo", encoded(np.clip(albedo, 0.03, 0.8)), 93),
        ("normal", normal, 93),
        ("orm", orm, 88),
    ):
        image = Image.fromarray((np.clip(pixels, 0, 1) * 255 + 0.5).astype(np.uint8))
        image.save(out / f"{SLOT}_{name}.jpg", quality=quality, subsampling=0, optimize=True)


def printed(width: int, height: int, news: bool, rng: np.random.Generator) -> Array:
    """Ink (0 to 1) of a page of type too small to read: columns, headlines and pictures, or a form's lines."""
    ink = np.zeros((height, width))
    columns = 6 if news else 1
    room = (width - 20) // columns
    for column in range(columns):
        x0, y = 10 + column * room, 14
        while y < height - 16:
            kind = rng.random()
            if news and kind < 0.02:  # a picture
                tall = int(rng.integers(30, 60))
                ink[y : min(y + tall, height - 10), x0 : x0 + room - 8] = rng.uniform(0.35, 0.7)
                y += tall + 6
            elif kind < (0.06 if news else 0.1):  # a headline
                ink[y : y + 4, x0 : x0 + int((room - 8) * rng.uniform(0.4, 1))] = 0.85
                y += 11
            else:
                x, end = x0, x0 + (room - 8 if rng.random() < 0.85 else int(room * 0.5))
                while x < end:
                    word = int(rng.integers(3, 13)) + (8 if news else 0)
                    ink[y : y + (1 if news else 2), x : min(x + word, end)] = rng.uniform(0.4, 0.7)
                    x += word + 3
                y += 3 if news else 8
    return ink * (0.55 if news else 1.0)


# --- shapes (meters, Z up) ------------------------------------------------------------------------------------


@dataclass
class Shape:
    points: Array
    triangles: Array
    pixels: Array  # of every corner of every triangle, (n, 3, 2)
    finish: bool = False  # takes the piece's own colour
    smooth: bool = False

    @staticmethod
    def joined(parts: Sequence[Shape]) -> Shape:
        starts = np.cumsum([0, *(len(part.points) for part in parts[:-1])])
        return Shape(
            np.concatenate([part.points for part in parts]),
            np.concatenate([part.triangles + start for part, start in zip(parts, starts, strict=True)]),
            np.concatenate([part.pixels for part in parts]),
            parts[0].finish,
            parts[0].smooth,
        )


def turned(points: Array, yaw: float, pitch: float, roll: float) -> Array:
    ca, sa, cb, sb, cc, sc = (f(v) for v in (yaw, pitch, roll) for f in (math.cos, math.sin))
    turn = np.array([[ca, -sa, 0], [sa, ca, 0], [0, 0, 1]]) @ np.array([[cb, 0, sb], [0, 1, 0], [-sb, 0, cb]])
    return np.asarray(points @ (turn @ np.array([[1, 0, 0], [0, cc, -sc], [0, sc, cc]])).T)


def hull(points: Array) -> Array:
    """Triangles of the convex hull of a handful of points, facing out."""
    middle = points.mean(axis=0)
    found = []
    count = len(points)
    for a in range(count):
        for b in range(a + 1, count):
            for c in range(b + 1, count):
                normal = np.cross(points[b] - points[a], points[c] - points[a])
                side = (points - points[a]) @ normal
                if np.linalg.norm(normal) > 1e-12 and ((side <= 1e-12).all() or (side >= -1e-12).all()):
                    out = np.dot(points[a] - middle, normal) > 0
                    found.append((a, b, c) if out else (a, c, b))
    return np.array(found)


def boxed(points: Array, triangles: Array, region: str, at: Sequence[float], per_meter: float) -> Array:
    """Pixels of the corners: every triangle seen square on, from ``at`` (0 to 1) in the region, folded at its edges."""
    x, y, width, height = REGIONS[region]
    corners = points[triangles]
    normal = np.abs(np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]))
    flat = np.empty((len(triangles), 3, 2))
    drop = normal.argmax(axis=1)
    for axis, keep in enumerate(((0, 1), (0, 1), (0, 1))):
        kept = keep if axis == 2 else ((1, 2) if axis == 0 else (0, 2))
        flat[drop == axis] = corners[drop == axis][:, :, kept]
    flat = flat * per_meter + np.array(at) * (width, height)
    room = np.array((width, height), float) - 2
    flat -= np.floor(flat.min(axis=1, keepdims=True) / room) * room  # the whole triangle by whole regions
    return np.clip(flat, 1, room + 1) + np.array((x, y))


def chip(size: float, corners: int, region: str, rng: np.random.Generator) -> Shape:
    ways = rng.normal(size=(corners, 3))
    points = (
        ways
        / np.linalg.norm(ways, axis=1, keepdims=True)
        * (0.5, 0.4, 0.24)
        * size
        * rng.uniform(0.8, 1.1, (corners, 1))
    )
    points = turned(points, *rng.uniform(-0.2, 0.2, 3))
    points[:, 2] -= points[:, 2].min()
    faces = hull(points)
    return Shape(points, faces, boxed(points, faces, region, rng.random(2), 1500))


def grit(rng: np.random.Generator) -> list[Shape]:
    """A handful of crumbs, the largest first; the coarser versions leave the small ones out."""
    sizes = np.sort(0.012 + 0.045 * rng.random(16) ** 2.2)[::-1]
    spread = rng.normal(size=(16, 2)) * 0.052
    spread *= np.minimum(1, 0.118 / np.maximum(np.linalg.norm(spread, axis=1, keepdims=True), 1e-9))
    turns, seeds = rng.uniform(0, math.tau, 16), rng.integers(1 << 30, size=16)
    versions = []
    for count, corners in ((16, 6), (9, 5), (5, 4)):
        parts = []
        for i in range(count):
            own = np.random.default_rng(seeds[i])
            part = chip(sizes[i], corners, "plaster" if i % 3 == 0 else "mortar", own)
            part.points = turned(part.points, turns[i], 0, 0) + np.array((*spread[i], 0))
            parts.append(part)
        versions.append(Shape.joined(parts))
    return versions


def sliver(length: float, width: float, thick: float, region: str, rings: int, rng: np.random.Generator) -> Shape:
    """A splinter along X: a wedge of three or four sides, torn to a point at one end and to a chisel at the other."""
    sides = 4 if rings > 2 else 3
    angles = np.arange(sides) / sides * math.tau + 0.6
    points = []
    bow = rng.uniform(-0.03, 0.03) * length
    for i in range(rings):
        t = i / (rings - 1)
        full = min(1.0, 0.75 + 2.2 * t) * min(1.0, 2.2 * (1 - t) + 0.12)
        jag = rng.uniform(-0.05, 0.05, sides) * length if i in (0, rings - 1) else np.zeros(sides)
        across = np.cos(angles) * width * 0.6 * full * rng.uniform(0.85, 1.1, sides) + bow * math.sin(math.pi * t)
        points.append(
            np.column_stack([np.full(sides, (t - 0.5) * length) + jag, across, np.sin(angles) * thick * 0.6 * full])
        )
    faces = []
    for i in range(rings - 1):
        for k in range(sides):
            a, b, c, d = (
                i * sides + k,
                i * sides + (k + 1) % sides,
                (i + 1) * sides + k,
                (i + 1) * sides + (k + 1) % sides,
            )
            faces += [(a, b, c), (b, d, c)]
    last = (rings - 1) * sides
    for k in range(1, sides - 1):
        faces += [(0, k + 1, k), (last, last + k, last + k + 1)]
    corners, triangles = np.concatenate(points), np.array(faces)
    if signed_volume(corners, triangles) < 0:
        triangles = triangles[:, ::-1]
    corners[:, 2] -= corners[:, 2].min()
    x, y, _, height = REGIONS[region]
    start = rng.uniform(0, 1012 - length * 1500 * 1.2)
    row = rng.uniform(0.25, 0.75) * height
    pixels = corners[triangles]
    flat = np.stack(
        [(pixels[..., 0] + 0.55 * length) * 1500 + start, row + (pixels[..., 1] + pixels[..., 2]) * 1100], axis=-1
    )
    return Shape(corners, triangles, np.clip(flat, 1, (1011, height - 1)) + np.array((x, y)))


def signed_volume(points: Array, triangles: Array) -> float:
    a, b, c = (points[triangles[:, k]] for k in range(3))
    return float(np.einsum("ij,ij->i", a, np.cross(b, c)).sum() / 6)


def splinters(rng: np.random.Generator) -> list[Shape]:
    """Six slivers that fell together."""
    lengths = np.sort(rng.uniform(0.05, 0.2, 6))[::-1]
    lengths[0] = 0.21
    places, turns, seeds = (
        rng.normal(size=(6, 2)) * (0.035, 0.05),
        rng.normal(0.0, 0.55, 6),
        rng.integers(1 << 30, size=6),
    )
    versions = []
    for count, rings in ((6, 4), (4, 3), (3, 2)):
        parts = []
        for i in range(count):
            own = np.random.default_rng(seeds[i])
            part = sliver(
                lengths[i],
                own.uniform(0.004, 0.011),
                own.uniform(0.003, 0.007),
                ("rough", "fresh", "lath")[i % 3],
                rings,
                own,
            )
            part.points = turned(part.points, turns[i], 0, 0) + np.array((*places[i], 0.003 * (i % 3)))
            parts.append(part)
        versions.append(Shape.joined(parts))
    return versions


def lath(rng: np.random.Generator) -> list[Shape]:
    """A snapped length of plaster lath with two slivers off it."""
    seeds = rng.integers(1 << 30, size=3)
    versions = []
    for count, rings in ((3, 6), (2, 4), (1, 2)):
        parts = []
        for i in range(count):
            own = np.random.default_rng(seeds[i])
            part = (
                sliver(0.265, 0.034, 0.008, "lath", rings, own)
                if i == 0
                else sliver(0.11, 0.009, 0.004, "fresh", 3, own)
            )
            part.points = turned(part.points, 0.0 if i == 0 else 0.5 * (-1) ** i, 0, 0) + np.array(
                (0.03 * i, 0.03 * (-1) ** i * (i > 0), 0)
            )
            parts.append(part)
        versions.append(Shape.joined(parts))
    return versions


def paper(width: float, depth: float, crease: float, region: str, rng: np.random.Generator) -> list[Shape]:
    """A sheet bent along random lines, and up at one corner."""
    lines = [(rng.uniform(0, math.pi), rng.uniform(-0.3, 0.3) * width, rng.normal(0, crease)) for _ in range(7)]
    corner, lift = rng.choice((-1, 1), 2), rng.uniform(0.1, 0.3)
    part = np.array(REGIONS[region], float)
    share = min(1.0, max(width / 0.297, depth / 0.246))
    part[:2] += rng.random(2) * part[2:] * (1 - share)
    part[2:] *= share
    versions = []
    for nx, ny in ((8, 6), (4, 3), (2, 1)):
        u, v = np.meshgrid(np.linspace(-0.5, 0.5, nx + 1), np.linspace(-0.5, 0.5, ny + 1))
        x, y = u.ravel() * width, v.ravel() * depth
        z = sum(np.abs(x * math.cos(a) + y * math.sin(a) - at) * bend for a, at, bend in lines)
        curl = np.clip((x * corner[0] / width + y * corner[1] / depth) - 0.3, 0, None)
        z = np.asarray(z) + lift * width * curl**1.5
        torn = np.where((np.abs(u.ravel()) > 0.49) | (np.abs(v.ravel()) > 0.49), 1.0, 0.0)
        ragged = np.sin(37 * x / width + 3) * np.cos(29 * y / depth) * 0.02 * torn
        points = np.column_stack([x * (0.94 + ragged), y * (0.94 + ragged), z])
        pixels = np.column_stack([u.ravel() + 0.5, 0.5 - v.ravel()]) * (part[2:] - 2) + part[:2] + 1
        faces = []
        for row in range(ny):
            for column in range(nx):
                a = row * (nx + 1) + column
                faces += [(a, a + 1, a + nx + 2), (a, a + nx + 2, a + nx + 1)]
        versions.append(two_sided(points, np.array(faces), pixels, 0.0008))
    return versions


def two_sided(points: Array, triangles: Array, pixels: Array, thick: float) -> Shape:
    """A sheet with a back a little under it and a rim, so that it is closed. ``pixels`` by point."""
    count = len(points)
    normals = np.zeros_like(points)
    corners = points[triangles]
    face = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
    for k in range(3):
        np.add.at(normals, triangles[:, k], face)
    normals /= np.maximum(np.linalg.norm(normals, axis=1, keepdims=True), 1e-12)
    edges = {(int(a), int(b)) for t in triangles for a, b in zip(t, np.roll(t, -1), strict=True)}
    rim = [(a, b) for a, b in sorted(edges) if (b, a) not in edges]
    sides = [t for a, b in rim for t in ((b, a, a + count), (b, a + count, b + count))]
    faces = np.concatenate([triangles, triangles[:, ::-1] + count, np.array(sides)])
    return Shape(np.concatenate([points, points - normals * thick]), faces, np.tile(pixels, (2, 1))[faces], smooth=True)


def scraps(rng: np.random.Generator) -> list[Shape]:
    """Three torn corners of paper."""
    sheets = [
        paper(w, w * rng.uniform(0.6, 0.9), 0.12, "print" if i else "letter", rng)
        for i, w in enumerate((0.12, 0.09, 0.065))
    ]
    places = ((-0.06, -0.03), (0.06, 0.05), (0.05, -0.07))
    turns = rng.uniform(0, math.tau, 3)
    versions = []
    for level, count in ((1, 3), (1, 1), (2, 1)):  # they are small: their first version is the second of a sheet
        parts = []
        for i in range(count):
            part = sheets[i][level]
            points = turned(part.points, turns[i], 0, 0)
            parts.append(
                Shape(points - (0, 0, points[:, 2].min()) + (*places[i], 0), part.triangles, part.pixels, smooth=True)
            )
        versions.append(Shape.joined(parts))
    return versions


# --- rags (Blender) -------------------------------------------------------------------------------------------


def rag(
    width: float, depth: float, gather: float, counts: tuple[int, int, int], rng: np.random.Generator
) -> list[Shape]:
    """Cloth of ``width`` by ``depth`` that fell: pushed together to ``gather`` of its size, then dropped."""
    import bpy

    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    step = 0.017
    nx, ny = round(width / step), round(depth / step)
    u, v = np.meshgrid(np.linspace(0, 1, nx + 1), np.linspace(0, 1, ny + 1))
    waves = [(rng.uniform(-22, 22, 2) * (1, 0.45), rng.uniform(0, math.tau)) for _ in range(4)]
    height = np.asarray(sum(np.sin(u * k[0] + v * k[1] + at) for k, at in waves)) * 0.02 + 0.13
    points = np.column_stack(
        [(u.ravel() - 0.5) * width * gather, (v.ravel() - 0.5) * depth * (gather + 1) / 2, height.ravel()]
    )
    index = np.arange((nx + 1) * (ny + 1)).reshape(ny + 1, nx + 1)
    # A torn outline: bites out of the edges, by whole squares.
    reach = np.minimum.reduce([u[:-1, :-1], 1 - u[1:, 1:], v[:-1, :-1], 1 - v[1:, 1:]])
    bite = sum(np.sin(u[:-1, :-1] * k[0] * 1.3 + v[:-1, :-1] * k[1] * 1.3 + at) for k, at in waves)
    keep = reach > 0.045 * np.clip(np.asarray(bite), -1, 3)
    quads = np.stack([index[:-1, :-1], index[:-1, 1:], index[1:, 1:], index[1:, :-1]], axis=-1)[keep]
    used, faces = np.unique(quads, return_inverse=True)
    faces = faces.reshape(quads.shape)
    mesh = bpy.data.meshes.new("rag")
    mesh.from_pydata(points[used].tolist(), [], faces.tolist())
    cloth = bpy.data.objects.new("rag", mesh)
    scene.collection.objects.link(cloth)
    x, y, w, h = REGIONS["cloth"]
    span = max(width, depth)
    pixels = np.column_stack([u.ravel() * width / span * (w - 2), v.ravel() * depth / span * (h - 2)])[used] + (
        x + 1,
        y + 1,
    )
    mesh.uv_layers.new(name="UVMap").data.foreach_set("uv", (pixels[faces.ravel()] / ATLAS).ravel().astype(np.float32))
    modifier = cloth.modifiers.new("cloth", "CLOTH")
    settings = modifier.settings
    # Folds are resisted hardly at all across the push, so the width that was taken away has to go into them.
    settings.quality, settings.mass, settings.air_damping = 12, 0.35, 4.0
    settings.tension_stiffness, settings.compression_stiffness = 15, 4
    settings.shear_stiffness, settings.bending_stiffness = 3, 0.6
    settings.tension_damping = settings.compression_damping = settings.shear_damping = 10
    modifier.collision_settings.use_self_collision = True
    modifier.collision_settings.self_distance_min = 0.007
    modifier.collision_settings.distance_min = 0.004
    modifier.collision_settings.collision_quality = 3

    side = 40
    gu, gv = np.meshgrid(np.linspace(-1.5, 1.5, side), np.linspace(-1.5, 1.5, side))
    lumps = sum(np.sin(gu * a + p) * np.sin(gv * b + q) for a, b, p, q in rng.uniform(3, 12, (5, 4)))
    ground = bpy.data.meshes.new("ground")
    cells = np.arange(side * side).reshape(side, side)
    ground.from_pydata(
        np.column_stack([gu.ravel(), gv.ravel(), np.asarray(lumps).ravel() * 0.01]).tolist(),
        [],
        np.stack([cells[:-1, :-1], cells[:-1, 1:], cells[1:, 1:], cells[1:, :-1]], axis=-1).reshape(-1, 4).tolist(),
    )
    floor = bpy.data.objects.new("ground", ground)
    scene.collection.objects.link(floor)
    floor.modifiers.new("collision", "COLLISION")
    floor.collision.thickness_outer = 0.004
    floor.collision.cloth_friction = 25
    frames = 110
    modifier.point_cache.frame_end = scene.frame_end = frames
    for frame in range(1, frames + 1):
        scene.frame_set(frame)
    graph = bpy.context.evaluated_depsgraph_get()
    settled = bpy.data.meshes.new_from_object(cloth.evaluated_get(graph))

    versions = []
    for count in counts:
        copy = bpy.data.objects.new("thin", settled.copy())
        scene.collection.objects.link(copy)
        soft = copy.modifiers.new("soft", "SMOOTH")  # the solver leaves a crinkle in every square
        soft.factor, soft.iterations = 0.5, 4
        copy.modifiers.new("triangles", "TRIANGULATE")
        thin = copy.modifiers.new("thin", "DECIMATE")
        thin.ratio = count / (2 * len(quads))
        final = copy.evaluated_get(bpy.context.evaluated_depsgraph_get()).to_mesh()
        final.calc_loop_triangles()
        corners = np.array([vertex.co for vertex in final.vertices])
        triangles = np.array([list(t.vertices) for t in final.loop_triangles])
        layer = final.uv_layers.active.data
        by_point = np.zeros((len(corners), 2))
        for t in final.loop_triangles:
            for vertex, loop in zip(t.vertices, t.loops, strict=True):
                by_point[vertex] = layer[loop].uv
        shape = two_sided(corners, triangles, by_point * ATLAS, 0.003)
        shape.finish = True
        versions.append(shape)
    return versions


# --- the set --------------------------------------------------------------------------------------------------

PLANS: dict[str, Callable[[np.random.Generator], list[Shape]]] = {
    "litter_grit_01": grit,
    "litter_grit_02": grit,
    "litter_grit_03": grit,
    "litter_splinters_01": splinters,
    "litter_splinters_02": splinters,
    "litter_lath_01": lath,
    "litter_scraps_01": scraps,
    "litter_large_sheet_01": lambda rng: paper(0.29, 0.21, 0.1, "letter", rng),
    "litter_large_sheet_02": lambda rng: paper(0.27, 0.22, 0.11, "print", rng),
    "litter_large_rag_01": lambda rng: rag(0.8, 0.7, 0.78, (640, 180, 48), rng),
    "litter_large_rag_02": lambda rng: rag(1.1, 0.45, 0.62, (640, 180, 48), rng),
    "litter_large_rag_03": lambda rng: rag(0.75, 0.75, 0.75, (640, 180, 48), rng),
}


def build_set(out: Path, seed: int) -> None:
    made = {name: plan(np.random.default_rng((seed, number))) for number, (name, plan) in enumerate(PLANS.items())}
    import bpy

    bpy.ops.wm.read_factory_settings(use_empty=True)
    material = bpy.data.materials.new(SLOT)
    for name, versions in made.items():
        low, high = versions[0].points.min(axis=0), versions[0].points.max(axis=0)
        for shape, suffix in zip(versions, ("", "_mid", "_far"), strict=True):
            mesh = bpy.data.meshes.new(name + suffix)
            mesh.from_pydata((shape.points - (low + high) / 2).tolist(), [], shape.triangles.tolist())
            uv = shape.pixels.reshape(-1, 2) / ATLAS
            uv[:, 1] = 1 - uv[:, 1]
            mesh.uv_layers.new(name="UVMap").data.foreach_set("uv", uv.ravel().astype(np.float32))
            colour = np.full((len(shape.triangles) * 3, 4), 1.0 if shape.finish else 0.0, np.float32)
            colour[:, 3] = 1
            mesh.color_attributes.new("Color", "BYTE_COLOR", "CORNER").data.foreach_set("color", colour.ravel())
            mesh.polygons.foreach_set("use_smooth", [shape.smooth or shape.finish] * len(mesh.polygons))
            mesh.materials.append(material)
            bpy.context.scene.collection.objects.link(bpy.data.objects.new(name + suffix, mesh))
        size = ((high - low) * 1000).round().astype(int).tolist()
        print(f"  {name}: {size} mm, {[len(shape.triangles) for shape in versions]} triangles")
    bpy.ops.export_scene.gltf(
        filepath=str(out / f"{SLOT}.glb"),
        export_format="GLB",
        export_yup=True,
        export_normals=True,
        export_tangents=True,
        export_vertex_color="ACTIVE",
        export_all_vertex_colors=False,
        export_image_format="NONE",
        export_animations=False,
    )


def main() -> None:
    here = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=here / "game/addons/aaa_rubble/pieces")
    parser.add_argument("--cache", type=Path, default=Path.home() / ".cache/rubble_scans")
    parser.add_argument("--seed", type=int, default=7)
    venv = ".venv/Scripts/python.exe" if sys.platform == "win32" else ".venv/bin/python"
    parser.add_argument("--pillow", type=Path, default=here / venv, help="a Python with Pillow and SciPy")
    parser.add_argument("--skip-textures", action="store_true", help="only rebuild the meshes")
    parser.add_argument("--only-textures", action="store_true", help="only paint the atlas, in this Python")
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    if options.only_textures:
        paint_atlas(options.out, options.cache, options.seed)
        return
    if not options.skip_textures:
        same = ["--out", options.out, "--cache", options.cache, "--seed", options.seed]
        subprocess.run([str(part) for part in (options.pillow, __file__, "--only-textures", *same)], check=True)
    build_set(options.out, options.seed)
    print(f"wrote {SLOT}.glb and its textures to {options.out}")


if __name__ == "__main__":
    sys.exit(main())
