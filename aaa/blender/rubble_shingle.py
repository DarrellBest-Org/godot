"""Builds the ``shingle`` rubble pieces: a composition roof torn up, from scraps to pieces of the whole deck.

    /root/tools/bpyenv/bin/python blender/rubble_shingle.py [--out game/addons/aaa_rubble/pieces] [--seed 11]
        [--pillow PYTHON] [--skip-textures]

Asphalt shingles are strips of three tabs, 91 by 30 cm. Each course is nailed over the last with 14 cm of it showing,
on roofing felt over boards. The pieces are strips (whole, torn, curled), mats of a few courses still stuck together and
decks: boards on snapped rafters with their courses on. Every piece comes in three versions (``name``, ``name_mid``,
``name_far``) made from the same curves on coarser grids, lies at rest and is closed.

The granules, the tabs' slots and the felt are drawn (no free scan of composition shingles exists); the wood comes from
the ``timber`` set beside this one. Vertex colour is white on the granules, which take the roof's colour, and black on
everything else. Pillow and SciPy are not in Blender's Python, so ``--pillow`` names one that has them.
"""

from __future__ import annotations

import argparse
import math
import subprocess
import sys
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rubble_litter import turned, two_sided

SLOT = "shingle"
ATLAS = 2048
GUTTER = 7
PER_METER = 1100.0
SIBLINGS = Path(__file__).resolve().parents[1] / "game/addons/aaa_rubble/pieces"

LONG, DEEP = 0.91, 0.305  # a strip
SHOWN = 0.143  # how much of a course shows below the next
THICK = 0.0045
TABS = 3
STRIPS = [f"strip_{i}" for i in range(6)]
PLANKS = ["plank_a", "plank_b", "rafter"]
# Rectangles of the atlas in pixels, y down, their gutter outside them.
REGIONS = {
    **{name: (8 + 1015 * (i % 2), 8 + 352 * (i // 2), 1001, 336) for i, name in enumerate(STRIPS)},
    "plank_a": (8, 1064, 2032, 150),
    "plank_b": (8, 1230, 2032, 150),
    "rafter": (8, 1396, 2032, 104),
    "felt": (8, 1516, 1001, 520),
    "under": (1023, 1516, 1001, 520),
}
# Where the wood lies in the timber set's atlas: its rows of boards.
BORROWED = {"plank_a": 680, "plank_b": 1250, "rafter": 1090}

Array = np.ndarray
Ground = Callable[[Array, Array], Array]


# --- the atlas (Pillow and SciPy) -----------------------------------------------------------------------------


def paint_atlas(out: Path, seed: int) -> None:
    from PIL import Image
    from scipy.ndimage import gaussian_filter

    rng = np.random.default_rng(seed)

    def cloud(shape: tuple[int, int], cell: float | tuple[float, float]) -> Array:
        noise = gaussian_filter(rng.normal(size=shape), cell, mode="wrap")
        return np.asarray((noise - noise.mean()) / noise.std())

    def step(low: float, high: float, value: Array) -> Array:
        t = np.clip((value - low) / (high - low), 0, 1)
        return np.asarray(t * t * (3 - 2 * t))

    def decoded(image: Image.Image) -> Array:
        value = np.asarray(image.convert("RGB"), np.float64) / 255
        return np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)

    def encoded(value: Array) -> Array:
        value = np.clip(value, 0, 1)
        return np.where(value <= 0.0031308, value * 12.92, 1.055 * value ** (1 / 2.4) - 0.055)

    albedo = np.full((ATLAS, ATLAS, 3), 0.1)
    normal = np.zeros((ATLAS, ATLAS, 3)) + np.array((0.5, 0.5, 1.0))
    orm = np.zeros((ATLAS, ATLAS, 3)) + np.array((1.0, 0.95, 0.0))

    def put(name: str, colour: Array, bumps: Array, rough: Array) -> None:
        x, y, width, height = REGIONS[name]
        cell = (slice(y - GUTTER, y + height + GUTTER), slice(x - GUTTER, x + width + GUTTER))
        pad = [(GUTTER, GUTTER), (GUTTER, GUTTER), (0, 0)]
        for target, part in ((albedo, colour), (normal, bumps), (orm, rough)):
            target[cell] = np.pad(np.broadcast_to(part, (height, width, 3)), pad, mode="edge")

    def relief(height: Array, scale: float) -> Array:
        down, right = np.gradient(height * scale)
        bumps = np.dstack([-right, down, np.ones_like(height)])
        return np.asarray(bumps / np.linalg.norm(bumps, axis=2, keepdims=True) * 0.5 + 0.5)

    def surface(rough: Array, shade: Array) -> Array:
        return np.dstack([shade, np.broadcast_to(rough, shade.shape), np.zeros_like(shade)])

    for name in STRIPS:
        _, _, width, height = REGIONS[name]
        shape = (height, width)
        rows, cols = np.mgrid[0:height, 0:width].astype(float)
        # Crushed mineral, a millimetre or two a grain, a blend of pale, dark and brown ones, other in each tab.
        grain, fine, kind = cloud(shape, 0.85), cloud(shape, 0.6), cloud(shape, 0.8)
        tab = np.minimum((cols / width * TABS).astype(int), TABS - 1)
        tone = rng.uniform(0.78, 1.12, TABS)[tab] * (1 + 0.05 * cloud(shape, 60) + 0.05 * cloud(shape, 14))
        value = (0.60 * tone * (1 + 0.24 * grain + 0.10 * fine))[..., None]
        value = value * np.where((kind > 1.3)[..., None], (1.25, 1.02, 0.80), 1.0)
        value = value * np.where((kind < -1.35)[..., None], (0.42, 0.42, 0.45), 1.0)
        # Rain washes granules off, first at the lower edge and in runs, down to black asphalt.
        low = step(0.9, 1.0, rows / height) + step(0.965, 1.0, np.abs((cols / width * TABS) % 1 - 0.5) * 2) * 0.6
        bald = cloud(shape, (34, 11)) * 0.6 + cloud(shape, 5) * 0.45 + cloud(shape, 1.6) * 0.35 + 0.9 * low
        bald = step(1.55, 1.9, bald)
        asphalt = np.array((0.050, 0.047, 0.045)) * (1 + 0.25 * grain[..., None])
        value = value * (1 - bald[..., None]) + asphalt * bald[..., None]
        runs = step(0.2, 2.2, cloud(shape, (90, 9)) + 0.4 * cloud(shape, 5))[..., None] * 0.35
        value = value * (1 - runs) + np.array((0.12, 0.105, 0.085)) * runs
        # What lay under the next course kept its colour, and carries the line of tar that glued it.
        hidden = 1 - step(0.50, 0.55, rows / height)
        value = value * (1 + 0.18 * hidden[..., None])
        tar = np.exp(-(((rows / height - 0.46) / 0.018) ** 2)) * (cloud(shape, (3, 14)) > -0.4)
        value = value * (1 - 0.85 * tar[..., None])
        # The slots between the tabs.
        across = np.abs((cols / width * TABS + 0.5) % 1 - 0.5) * LONG / TABS * PER_METER
        slot = step(5.5, 3.5, across + 0.5 * cloud(shape, 3)) * step(0.53, 0.55, rows / height)
        slot *= (cols > 40) & (cols < width - 40)
        value = value * (1 - 0.93 * slot[..., None])
        lift = 0.32 * grain + 0.16 * fine - 1.0 * bald - 2.5 * slot + 0.4 * tar
        put(name, value, relief(gaussian_filter(lift, 0.5), 0.75), surface(0.93 - 0.18 * bald, 1 - 0.75 * slot))

    for name, dusty in (("felt", 0.18), ("under", 0.42)):
        _, _, width, height = REGIONS[name]
        shape = (height, width)
        wrinkle = cloud(shape, (5, 60)) + 0.6 * cloud(shape, 18)
        sand = cloud(shape, 0.9)
        dust = np.clip(dusty + 0.16 * cloud(shape, 40) + 0.1 * cloud(shape, 7) + 0.06 * sand, 0, 0.8)[..., None]
        value = np.array((0.050, 0.048, 0.047)) * (1 + 0.12 * sand[..., None])
        value = value * (1 - dust) + np.array((0.27, 0.24, 0.20)) * dust
        put(
            name,
            value,
            relief(gaussian_filter(1.2 * wrinkle + 0.12 * sand, 0.7), 0.35),
            surface(np.array(0.9), np.ones(shape)),
        )

    maps = [Image.open(SIBLINGS / f"timber_{layer}.jpg") for layer in ("albedo", "normal", "orm")]
    for name, top in BORROWED.items():
        _, _, width, height = REGIONS[name]
        parts = [image.crop((8, top, 8 + width, top + height)) for image in maps]
        put(name, decoded(parts[0]) * 0.8, np.asarray(parts[1]) / 255, np.asarray(parts[2]) / 255)

    for name, pixels, quality in (
        ("albedo", encoded(np.clip(albedo, 0.02, 0.85)), 92),
        ("normal", normal, 91),
        ("orm", orm, 88),
    ):
        image = Image.fromarray((np.clip(pixels, 0, 1) * 255 + 0.5).astype(np.uint8))
        image.save(out / f"{SLOT}_{name}.jpg", quality=quality, subsampling=0, optimize=True)


# --- shapes (meters, Z up, courses along X, downhill along -Y) ------------------------------------------------


@dataclass
class Part:
    points: Array
    triangles: Array
    pixels: Array  # of every corner of every triangle, (n, 3, 2)
    finish: Array  # which triangles are granules

    @staticmethod
    def joined(parts: Sequence[Part]) -> Part:
        starts = np.cumsum([0, *(len(part.points) for part in parts[:-1])])
        return Part(
            np.concatenate([part.points for part in parts]),
            np.concatenate([part.triangles + start for part, start in zip(parts, starts, strict=True)]),
            np.concatenate([part.pixels for part in parts]),
            np.concatenate([part.finish for part in parts]),
        )


class Edge:
    """A torn edge: how far (0..1 of ``deep``) it is bitten in along its length. The same curve at every grid."""

    def __init__(self, rng: np.random.Generator, deep: float) -> None:
        self.deep = deep
        self.waves = [(rng.uniform(3, 9) * k, rng.uniform(0, math.tau), 1 / k) for k in (1, 2.3, 5.1)]
        self.bias = rng.uniform(0.2, 0.6)

    def __call__(self, t: Array) -> Array:
        wave = sum(np.sin(t * k + at) * size for k, at, size in self.waves)
        return np.asarray(np.clip(self.bias + 0.35 * np.asarray(wave), 0, 1.3) * self.deep)


@dataclass
class Sheet:
    """A flat rectangle with edges torn or straight (depth 0), its texture on top and another beneath."""

    x0: float
    x1: float
    y0: float
    y1: float
    left: Edge
    right: Edge
    bottom: Edge
    top: Edge
    region: str
    back: str
    offset: tuple[float, float]  # pixels of (x0, y1) in the region
    thick: float = THICK
    finish: bool = True

    def part(self, nx: int, ny: int, ground: Ground) -> Part:
        u, v = np.meshgrid(np.linspace(0, 1, nx + 1), np.linspace(0, 1, ny + 1))
        u, v = u.ravel(), v.ravel()
        low, high = self.x0 + self.left(v), self.x1 - self.right(v + 7)
        base, end = self.y0 + self.bottom(u + 3), self.y1 - self.top(u + 5)
        x, y = low + (high - low) * u, base + (end - base) * v
        cells = np.arange((nx + 1) * (ny + 1)).reshape(ny + 1, nx + 1)
        a, b, c, d = (part.ravel() for part in (cells[:-1, :-1], cells[:-1, 1:], cells[1:, 1:], cells[1:, :-1]))
        triangles = np.concatenate([np.stack([a, b, c], 1), np.stack([a, c, d], 1)])
        points = np.column_stack([x, y, ground(x, y)])
        spots = np.column_stack([(x - self.x0) * PER_METER, (self.y1 - y) * PER_METER]) + self.offset
        shape = two_sided(points, triangles, spots, self.thick)
        n = len(triangles)
        pixels = np.empty_like(shape.pixels)
        for name, rows in ((self.region, slice(0, n)), (self.back, slice(n, None))):
            left, up, width, height = REGIONS[name]
            scale = min(
                1.0, (width - 2) / max(float(np.ptp(spots[:, 0])), 1), (height - 2) / max(float(np.ptp(spots[:, 1])), 1)
            )
            taken = shape.pixels[rows] * (scale if name == self.back else 1.0)
            pixels[rows] = np.clip(taken, 1, (width - 1, height - 1)) + np.array((left, up))
        finish = np.zeros(len(shape.triangles), bool)
        finish[:n] = self.finish
        return Part(shape.points, shape.triangles, pixels, finish)


def straight(rng: np.random.Generator) -> Edge:
    return Edge(rng, 0.0)


def strip(
    rng: np.random.Generator, x0: float, y0: float, tears: tuple[float, float, float], long: float = LONG
) -> Sheet:
    """One strip of three tabs with its left end, right end and upper edge torn this deep (meters)."""
    start = rng.uniform(0, max(LONG - long, 0)) * PER_METER
    return Sheet(
        x0, x0 + long, y0, y0 + DEEP, Edge(rng, tears[0]), Edge(rng, tears[1]), Edge(rng, 0.006), Edge(rng, tears[2]),
        str(rng.choice(STRIPS)), "under", (start, 0.0),
    )  # fmt: skip


def bent(rng: np.random.Generator, size: float, amount: float) -> Ground:
    """How a limp sheet lies: a few folds across, and one corner or end curled up."""
    folds = [(rng.uniform(0, math.pi), rng.uniform(2, 6) / size, rng.uniform(0, math.tau)) for _ in range(3)]
    way, curl = rng.uniform(0, math.tau), rng.uniform(0.6, 1.4) * amount

    def ground(x: Array, y: Array) -> Array:
        z = sum(np.sin((x * math.cos(a) + y * math.sin(a)) * k + at) for a, k, at in folds) * 0.018 * amount * size
        out = np.clip((x * math.cos(way) + y * math.sin(way)) / size - 0.12, 0, None)
        return np.asarray(z + curl * size * out**2)

    return ground


def loose(long: float, tears: tuple[float, float, float], amount: float) -> Callable[[np.random.Generator], list[Part]]:
    """A strip, or what is left of one, on its own."""

    def made(rng: np.random.Generator) -> list[Part]:
        sheet = strip(rng, -long / 2, -DEEP / 2, tears, long)
        ground = bent(rng, long, amount)
        wide = max(3, round(long / 0.07))
        return [sheet.part(wide, 5, ground), sheet.part(max(2, wide // 2), 2, ground), sheet.part(2, 1, ground)]

    return made


def scrap(size: float) -> Callable[[np.random.Generator], list[Part]]:
    def made(rng: np.random.Generator) -> list[Part]:
        name = str(rng.choice(STRIPS))
        at = (rng.uniform(0, LONG - size) * PER_METER, rng.uniform(0.02, DEEP - size) * PER_METER)
        edges = [Edge(rng, size * 0.35) for _ in range(4)]
        sheet = Sheet(-size / 2, size / 2, -size * 0.35, size * 0.35, *edges, name, "under", at)
        ground = bent(rng, size, 1.2)
        return [sheet.part(5, 5, ground), sheet.part(3, 2, ground), sheet.part(1, 1, ground)]

    return made


def laid(rng: np.random.Generator, wide: float, courses: int, torn: float) -> list[tuple[Sheet, float]]:
    """Courses as they lie on a roof, and how high each lies: every one over the upper part of the one below it."""
    sheets = []
    y = -courses * SHOWN / 2
    for row in range(courses):
        x = -wide / 2 - rng.uniform(0, LONG * 0.8)
        spread = rng.uniform(-0.5, 0.5, 2) * torn
        while x < wide / 2:
            low, high = max(x, -wide / 2 + spread[0]), min(x + LONG, wide / 2 + spread[1])
            if high - low > 0.12 and not (row > 0 and rng.random() < 0.06):
                ends = (torn * 0.6 if low > x + 1e-6 else 0.001, torn * 0.6 if high < x + LONG - 1e-6 else 0.001)
                last = torn * 0.8 if row == courses - 1 else 0.002
                sheet = strip(rng, low, y, (*ends, last), high - low)
                sheet.offset = ((low - x) * PER_METER, 0.0)
                sheets.append((sheet, 0.0))
            x += LONG + 0.004
        y += SHOWN
    return sheets


def lying(ground: Ground, y0: float, lift: float) -> Ground:
    """A course's own ground: its lower edge lies on the course below, its upper one on the deck."""
    return lambda x, y: ground(x, y) + lift + THICK * 1.9 * np.clip(1 - (y - y0) / DEEP, 0, 1) + THICK


def mat(wide: float, courses: int, amount: float) -> Callable[[np.random.Generator], list[Part]]:
    """A few courses torn off together with the felt under them, limp."""

    def made(rng: np.random.Generator) -> list[Part]:
        sheets = laid(rng, wide, courses, 0.12)
        ground = bent(rng, wide, amount)
        depth = courses * SHOWN
        felt = Sheet(-wide / 2, wide / 2, -depth / 2, depth / 2 + 0.16, *(Edge(rng, 0.1) for _ in range(4)),
            "felt", "felt", (0.0, 0.0), 0.002, False)  # fmt: skip
        versions = []
        for step, rows in ((0.09, 3), (0.2, 1), (0.45, 1)):
            parts = (
                [felt.part(max(2, round(wide / step)), max(1, round(depth / step)), ground)]
                if rows > 1 or step < 0.3
                else []
            )
            for sheet, lift in sheets:
                parts.append(
                    sheet.part(max(1, round((sheet.x1 - sheet.x0) / step)), rows, lying(ground, sheet.y0, lift))
                )
            versions.append(Part.joined(parts))
        return versions

    return made


def beam(
    x0: float,
    x1: float,
    y: float,
    z: float,
    wide: float,
    high: float,
    region: str,
    rng: np.random.Generator,
    rings: int,
    ground: Ground,
) -> Part:
    """A length of lumber along X under or on the deck, its ends snapped."""
    x = np.linspace(0, 1, rings + 1)
    corners = np.array(((-1, 0), (1, 0), (1, 1), (-1, 1)), float) * (wide / 2, high)
    torn = rng.uniform(-0.09, 0.05, (2, 4)) * min(1.0, (x1 - x0))
    points = []
    for i, t in enumerate(x):
        along = np.full(4, x0 + (x1 - x0) * t) - (torn[0] if i == 0 else 0) + (torn[1] if i == rings else 0)
        across = y + corners[:, 0]
        points.append(np.column_stack([along, across, z + corners[:, 1] + ground(along, np.full(4, y))]))
    left, up, width, height = REGIONS[region]
    start, faces, pixels = rng.uniform(0, 200), [], []
    stretch = min(1.0, (width - 260) / ((x1 - x0) * PER_METER))
    tall = [0.0, wide, wide + high, 2 * wide + high, 2 * (wide + high)]
    squeeze = min(1.0, (height - 4) / (max(wide, high) * PER_METER))
    all_points = np.concatenate(points)
    for i in range(rings):
        for k in range(4):
            a, b, c, d = i * 4 + k, i * 4 + (k + 1) % 4, (i + 1) * 4 + (k + 1) % 4, (i + 1) * 4 + k
            faces += [(d, a, c), (c, a, b)]
            near, far = 2.0, 2.0 + (tall[k + 1] - tall[k]) * PER_METER * squeeze
            u0, u1 = (left + 60 + start + (all_points[j, 0] - x0) * PER_METER * stretch for j in (a, d))
            pixels += [
                ((u1, up + near), (u0, up + near), (u1, up + far)),
                ((u1, up + far), (u0, up + near), (u0, up + far)),
            ]
    last = rings * 4
    for order in ((0, 2, 1), (0, 3, 2), (last, last + 1, last + 2), (last, last + 2, last + 3)):
        faces.append(order)
        spot = [((all_points[j, 1] - y) * 700 + left + 90, (all_points[j, 2] % 0.12) * 700 + up + 4) for j in order]
        pixels.append(tuple(spot))
    return Part(all_points, np.array(faces), np.array(pixels), np.zeros(len(faces), bool))


def deck(wide: float, courses: int, rafters: int) -> Callable[[np.random.Generator], list[Part]]:
    """A piece of the roof itself: boards on what is left of the rafters, felt and courses still nailed on."""

    def made(rng: np.random.Generator) -> list[Part]:
        depth = courses * SHOWN + 0.1
        bow = rng.uniform(-0.05, 0.05) / wide
        twist = rng.uniform(-0.05, 0.05)

        def ground(x: Array, y: Array) -> Array:
            return np.asarray(bow * x * x + twist * x * y)

        sheets = laid(rng, wide * 0.93, courses, 0.22)
        planks, y = [], -depth / 2
        while y < depth / 2:
            ends = rng.uniform(-0.02, 0.16, 2)
            planks.append(
                (
                    -wide / 2 + ends[0],
                    wide / 2 - ends[1],
                    y + 0.069,
                    str(rng.choice(PLANKS[:2])),
                    int(rng.integers(1 << 30)),
                )
            )
            y += 0.143
        under = [
            (at, rng.uniform(-0.1, 0.15, 2), int(rng.integers(1 << 30)))
            for at in (np.arange(rafters) - (rafters - 1) / 2) * 0.6
        ]
        felt = Sheet(-wide / 2, wide / 2, -depth / 2 + 0.03, depth / 2, *(Edge(rng, 0.14) for _ in range(4)),
            "felt", "felt", (0.0, 0.0), 0.002, False)  # fmt: skip
        versions = []
        for step, rows, rings in ((0.16, 2, 4), (0.45, 1, 2), (1.2, 1, 1)):
            parts = []
            for x0, x1, at, region, own in planks:
                parts.append(beam(x0, x1, at, -0.019, 0.138, 0.019, region, np.random.default_rng(own), rings, ground))
            for at, ends, own in under:  # rafters run up the roof: lumber along X, turned a quarter
                part = beam(
                    -depth / 2 + ends[0],
                    depth / 2 - ends[1],
                    0.0,
                    0.0,
                    0.038,
                    0.14,
                    "rafter",
                    np.random.default_rng(own),
                    rings,
                    lambda x, y: 0 * x,
                )
                part.points = turned(part.points, math.pi / 2, 0, 0) + np.array((at, 0.0, 0.0))
                part.points[:, 2] += -0.158 + ground(part.points[:, 0], part.points[:, 1])
                parts.append(part)
            if step < 1:
                parts.append(
                    felt.part(
                        max(2, round(wide / step)), max(2, round(depth / step)), lambda x, y: ground(x, y) + 0.003
                    )
                )
            for sheet, lift in sheets:
                parts.append(
                    sheet.part(max(1, round((sheet.x1 - sheet.x0) / step)), rows, lying(ground, sheet.y0, lift + 0.003))
                )
            versions.append(Part.joined(parts))
        return versions

    return made


# --- the set --------------------------------------------------------------------------------------------------

PLANS: dict[str, Callable[[np.random.Generator], list[Part]]] = {
    "shingle_scrap_01": scrap(0.07),
    "shingle_scrap_02": scrap(0.11),
    "shingle_scrap_03": scrap(0.16),
    "shingle_tab_01": loose(0.31, (0.05, 0.002, 0.08), 0.8),
    "shingle_tab_02": loose(0.36, (0.09, 0.09, 0.05), 1.2),
    "shingle_strip_01": loose(0.62, (0.12, 0.002, 0.04), 0.8),
    "shingle_strip_02": loose(LONG, (0.002, 0.002, 0.01), 0.45),
    "shingle_mat_01": mat(0.75, 3, 0.7),
    "shingle_mat_02": mat(1.15, 4, 0.55),
    "shingle_mat_03": mat(1.0, 6, 0.6),
    "shingle_deck_01": deck(1.25, 6, 2),
    "shingle_deck_02": deck(1.9, 7, 3),
    "shingle_deck_03": deck(2.3, 10, 4),
}


def build_set(out: Path, seed: int) -> None:
    import bpy

    made = {name: plan(np.random.default_rng((seed, number))) for number, (name, plan) in enumerate(PLANS.items())}
    bpy.ops.wm.read_factory_settings(use_empty=True)
    material = bpy.data.materials.new(SLOT)
    for name, versions in made.items():
        low, high = versions[0].points.min(axis=0), versions[0].points.max(axis=0)
        for part, suffix in zip(versions, ("", "_mid", "_far"), strict=True):
            mesh = bpy.data.meshes.new(name + suffix)
            mesh.from_pydata((part.points - (low + high) / 2).tolist(), [], part.triangles.tolist())
            uv = part.pixels.reshape(-1, 2) / ATLAS
            uv[:, 1] = 1 - uv[:, 1]
            mesh.uv_layers.new(name="UVMap").data.foreach_set("uv", uv.ravel().astype(np.float32))
            colour = np.zeros((len(part.triangles) * 3, 4), np.float32)
            colour[:, :3] = np.repeat(part.finish, 3)[:, None]
            colour[:, 3] = 1
            mesh.color_attributes.new("Color", "BYTE_COLOR", "CORNER").data.foreach_set("color", colour.ravel())
            mesh.materials.append(material)
            bpy.context.scene.collection.objects.link(bpy.data.objects.new(name + suffix, mesh))
        size = ((high - low) * 1000).round().astype(int).tolist()
        print(f"  {name}: {size} mm, {[len(part.triangles) for part in versions]} triangles")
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
    parser.add_argument("--seed", type=int, default=11)
    venv = ".venv/Scripts/python.exe" if sys.platform == "win32" else ".venv/bin/python"
    parser.add_argument("--pillow", type=Path, default=here / venv, help="a Python with Pillow and SciPy")
    parser.add_argument("--skip-textures", action="store_true", help="only rebuild the meshes")
    parser.add_argument("--only-textures", action="store_true", help="only paint the atlas, in this Python")
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    if options.only_textures:
        paint_atlas(options.out, options.seed)
        return
    if not options.skip_textures:
        command = [options.pillow, __file__, "--only-textures", "--out", options.out, "--seed", options.seed]
        subprocess.run([str(part) for part in command], check=True)
    build_set(options.out, options.seed)
    print(f"wrote {SLOT}.glb and its textures to {options.out}")


if __name__ == "__main__":
    sys.exit(main())
