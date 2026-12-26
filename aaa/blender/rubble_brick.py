"""Builds broken Los Angeles common brick: whole bricks, halves, chips and lumps still held by mortar, with one atlas.

    /root/tools/bpyenv/bin/python blender/rubble_brick.py [--out game/addons/aaa_rubble/pieces] [--cache DIR] [--seed 7]

Every piece is carved: bricks are worn boxes, breaks are rough height fields cut out of them, mortar is unioned in, and
an edge collapse that knows the material borders brings the result down to its triangle budget. All work is in
millimeters with the piece at rest (Z up); the export turns that into meters with Y up.

The atlas (2048 square) holds single brick faces rectified out of Poly Haven wall scans, patches of broken clay and of
mortar, all at 2048 pixels per meter, and at the bottom six flat views of each piece at a lower density. ``<name>``
takes the faces and patches; ``<name>_far``, and ``<name>_mid`` of the lumps, take the views, because a mesh of 40
triangles has no edges left where the joints are. The output is a pure function of ``--seed`` and the scans.
"""

from __future__ import annotations

import argparse
import heapq
import itertools
import math
import random
import sys
import urllib.request
from collections import defaultdict
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

import bpy  # isort: skip  (loads mathutils)
import numpy as np
from mathutils import Euler, Matrix, Vector, noise

ATLAS = 2048
DENSITY = 2048  # pixels per meter on brick faces, broken clay and mortar
VIEW_DENSITY = 440  # pixels per meter of the flat views
GUTTER = 16  # round each region; two regions are twice that apart
BRICK = (203.0, 92.0, 57.0)  # length, width, height
JOINT = 10.0
SLOT = "brick"
ALBEDO_RANGE = (0.04, 0.85)

SCAN_URL = "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/{size}/{name}/{name}_{layer}_{size}.jpg"

# Bricks to lift out of the wall scans: x, y, width, height in the pixels of the 4k colour layer.
STRETCHERS = {
    "medieval_red_brick": [
        (0, 36, 406, 104), (2148, 40, 438, 94), (2358, 572, 424, 108), (3318, 580, 460, 88),
        (694, 588, 444, 94), (1870, 1960, 440, 82), (2086, 2496, 428, 90), (3072, 2498, 466, 100),
        (3472, 2906, 444, 94), (2366, 2764, 412, 100), (416, 3580, 458, 110),
    ],
    "red_brick_03": [
        (2822, 650, 788, 232), (2812, 1814, 788, 236), (1630, 362, 696, 226),
    ],
    "red_brick": [
        (2534, 1474, 644, 148), (2862, 2894, 622, 156),
    ],
}  # fmt: skip
BED_HALVES = {
    "medieval_red_brick": [
        (462, 48, 406, 92), (906, 42, 452, 106), (202, 582, 450, 92), (3118, 1394, 444, 102),
        (3082, 2242, 436, 88), (2574, 2490, 460, 106), (2132, 3852, 460, 86), (2590, 3580, 430, 84),
    ],
    "red_brick": [
        (2530, 228, 618, 160), (2890, 852, 642, 152), (2190, 1668, 636, 154), (136, 1678, 640, 150),
        (3206, 1880, 644, 154), (1196, 3092, 642, 162), (2530, 3922, 628, 154), (2192, 1266, 650, 150),
    ],
}  # fmt: skip
HEADERS = {
    "medieval_red_brick": [
        (790, 178, 212, 96), (598, 460, 196, 94), (2244, 1806, 180, 104), (2268, 2902, 184, 84),
        (2914, 3718, 222, 102), (1540, 448, 188, 106),
    ],
}  # fmt: skip
# Bare broken clay and bare mortar in the scans: x, y, width, height in the pixels of the size that is loaded.
BROKEN_CLAY = {
    "orange": [
        (610, 1325, 690, 160), (20, 1575, 280, 125), (830, 1565, 330, 120), (1245, 1565, 320, 145),
        (60, 1800, 430, 115), (445, 1995, 330, 145), (195, 2225, 340, 145), (1240, 2440, 350, 140),
        (1100, 2010, 490, 120),
    ],
    "red": [
        (395, 1565, 170, 150), (1045, 2260, 320, 110), (480, 2905, 300, 135), (845, 2910, 330, 120),
        (15, 2690, 160, 145), (1275, 2895, 320, 125), (20, 1575, 280, 125),
    ],
}  # fmt: skip
SANDY_GROUND = [(3180, 3050, 250, 230), (2190, 3690, 150, 130), (2250, 3170, 120, 110), (2080, 3410, 160, 130)]
BROKEN_MORTAR = [(640, 2425, 120, 340), (330, 2640, 170, 120), (520, 2560, 230, 160), (190, 2690, 80, 110)]

Point = Sequence[float]
Rect = tuple[int, int, int, int]  # x, y, width, height in atlas pixels, y down


# --- images --------------------------------------------------------------------------------------------------


def to_linear(value: np.ndarray) -> np.ndarray:
    return np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4).astype(np.float32)


def to_srgb(value: np.ndarray) -> np.ndarray:
    value = np.clip(value, 0, 1)
    return np.where(value <= 0.0031308, value * 12.92, 1.055 * value ** (1 / 2.4) - 0.055).astype(np.float32)


def blur(image: np.ndarray, sigma: float) -> np.ndarray:
    """A Gaussian blur with mirrored edges."""
    radius = max(1, int(3 * sigma))
    kernel = np.exp(-0.5 * (np.arange(-radius, radius + 1) / sigma) ** 2)
    kernel /= kernel.sum()
    for axis in (0, 1):
        pad = [(0, 0)] * image.ndim
        pad[axis] = (radius, radius)
        wide = np.pad(image, pad, mode="symmetric")
        image = sum(
            weight * np.take(wide, range(k, k + image.shape[axis]), axis) for k, weight in enumerate(kernel)
        ).astype(np.float32)
    return image


def resample(image: np.ndarray, x: float, y: float, width: float, height: float, out: tuple[int, int]) -> np.ndarray:
    """The rectangle ``x, y, width, height`` of ``image`` as ``out`` (rows, columns), four samples to the pixel."""
    rows, cols = out
    ys = y + (np.arange(rows * 2) + 0.5) * height / (rows * 2) - 0.5
    xs = x + (np.arange(cols * 2) + 0.5) * width / (cols * 2) - 0.5
    ys, xs = np.clip(ys, 0, image.shape[0] - 1.001), np.clip(xs, 0, image.shape[1] - 1.001)
    y0, x0 = ys.astype(int), xs.astype(int)
    shape = (1,) * (image.ndim - 2)
    fy, fx = (ys - y0).reshape(-1, 1, *shape), (xs - x0).reshape(1, -1, *shape)
    top = image[y0][:, x0] * (1 - fx) + image[y0][:, x0 + 1] * fx
    low = image[y0 + 1][:, x0] * (1 - fx) + image[y0 + 1][:, x0 + 1] * fx
    full = top * (1 - fy) + low * fy
    return full.reshape(rows, 2, cols, 2, *image.shape[2:]).mean(axis=(1, 3)).astype(np.float32)


def cloud(shape: tuple[int, int], cell: float, rng: np.random.Generator, octaves: int = 4) -> np.ndarray:
    """Fractal value noise, mean 0 and standard deviation 1; ``cell`` is the largest feature in pixels."""
    total = np.zeros(shape, np.float32)
    for octave in range(octaves):
        size = cell / 2**octave
        grid = rng.normal(size=(int(shape[0] / size) + 4, int(shape[1] / size) + 4)).astype(np.float32)
        spline = resample(grid, 1, 1, shape[1] / size, shape[0] / size, shape)
        total += blur(spline, size / 3) * 0.55**octave if size > 3 else spline * 0.55**octave
    return (total - total.mean()) / total.std()


def ramp(value: np.ndarray, low: float, high: float) -> np.ndarray:
    t = np.clip((value - low) / (high - low), 0, 1)
    return t * t * (3 - 2 * t)


@dataclass
class Layers:
    """A patch of surface: linear colour, slopes (x right, y up), occlusion, roughness and height in millimeters."""

    albedo: np.ndarray
    slope: np.ndarray
    occlusion: np.ndarray
    rough: np.ndarray
    height: np.ndarray

    def mixed(self, over: Layers, mask: np.ndarray, raised: float = 0.0) -> Layers:
        """``over`` where ``mask`` is 1, standing ``raised`` millimeters proud with a real edge."""
        m = mask[..., None]
        step = Layers.slope_of(mask * raised)
        return Layers(
            self.albedo * (1 - m) + over.albedo * m,
            self.slope * (1 - m) + over.slope * m + step,
            np.minimum(self.occlusion * (1 - mask) + over.occlusion * mask, 1),
            self.rough * (1 - mask) + over.rough * mask,
            self.height * (1 - mask) + (over.height + raised) * mask,
        )

    @staticmethod
    def slope_of(height: np.ndarray) -> np.ndarray:
        down, right = np.gradient(height * DENSITY / 1000)
        return np.stack([-right, down], axis=-1).astype(np.float32)

    def flipped(self, across: bool, down: bool) -> Layers:
        parts = [self.albedo, self.slope.copy(), self.occlusion, self.rough, self.height]
        if across:
            parts = [part[:, ::-1] for part in parts]
            parts[1] = parts[1] * np.float32([-1, 1])
        if down:
            parts = [part[::-1] for part in parts]
            parts[1] = parts[1] * np.float32([1, -1])
        return Layers(*parts)

    def tinted(self, gain: Point) -> Layers:
        return Layers(self.albedo * np.float32(gain), self.slope, self.occlusion, self.rough, self.height)


class Scan:
    """One Poly Haven texture, downloaded once into the cache. Kept as bytes; a crop decodes what it needs."""

    def __init__(self, name: str, cache: Path, size: str = "4k") -> None:
        self.name = name
        self.colour = self._load(cache, "diff", size)
        self.normal = self._load(cache, "nor_gl", size)
        self.arm = self._load(cache, "arm", "4k")
        self.relief = self._load(cache, "disp", "4k")

    def _load(self, cache: Path, layer: str, size: str) -> np.ndarray:
        path = cache / f"{self.name}_{layer}_{size}.jpg"
        if not path.exists():
            request = urllib.request.Request(
                SCAN_URL.format(name=self.name, layer=layer, size=size), headers={"User-Agent": "asset-fetch/1.0"}
            )
            cache.mkdir(parents=True, exist_ok=True)
            with urllib.request.urlopen(request) as answer:
                path.write_bytes(answer.read())
        image = bpy.data.images.load(str(path))
        image.colorspace_settings.name = "Non-Color"
        width, height = image.size
        pixels = np.empty(width * height * 4, np.float32)
        image.pixels.foreach_get(pixels)
        bpy.data.images.remove(image)
        pixels *= 255
        pixels += 0.5
        return pixels.astype(np.uint8).reshape(height, width, 4)[::-1, :, :3].copy()

    def crop(self, x: float, y: float, width: float, height: float, out: tuple[int, int]) -> Layers:
        """A rectangle in the pixels of the colour layer, resampled to ``out`` (rows, columns)."""
        full = self.colour.shape[0]

        def layer(image: np.ndarray, decode: Callable[[np.ndarray], np.ndarray]) -> np.ndarray:
            k = image.shape[0] / full
            x0, y0 = max(int(x * k) - 2, 0), max(int(y * k) - 2, 0)
            part = image[y0 : int((y + height) * k) + 3, x0 : int((x + width) * k) + 3]
            return resample(decode(part / np.float32(255)), x * k - x0, y * k - y0, width * k, height * k, out)

        def slopes(value: np.ndarray) -> np.ndarray:
            value = value * 2 - 1
            return value[..., :2] / np.maximum(value[..., 2:], 0.3)

        slope, relief = layer(self.normal, slopes), layer(self.relief, lambda value: value[..., 0])
        arm = layer(self.arm, lambda value: value)
        # The displacement comes without a unit: the normal map says how many millimeters its range is worth.
        unit, smooth = Layers.slope_of(blur(relief, 2)), blur(slope, 2)
        scale = float((unit * smooth).sum() / max((unit * unit).sum(), 1e-9))
        relief = (relief - np.median(relief)) * np.clip(scale, 0, 60)
        return Layers(layer(self.colour, to_linear), slope, arm[..., 0], arm[..., 1], relief)

    def brick(self, spot: Point, out: tuple[int, int], trim: float) -> Layers:
        """One brick of the wall, stretched onto ``out``; ``trim`` is the share cut off each side."""
        x, y, width, height = spot
        return self.crop(x + width * trim, y + height * trim, width * (1 - 2 * trim), height * (1 - 2 * trim), out)


def splat(scan: Scan, spots: Sequence[Point], scale: float, out: tuple[int, int], rng: np.random.Generator) -> Layers:
    """Covers ``out`` with overlapping pieces of the ``spots``; ragged borders, and no low-frequency patchwork.

    ``scale`` is atlas pixels per scan pixel."""
    rows, cols = out
    pad = 30
    big = (rows + 2 * pad, cols + 2 * pad)
    total = Layers(*(np.zeros((*big, *tail), np.float32) for tail in ((3,), (2,), (), (), ())))
    best = np.full(big, -1.0, np.float32)
    mean = np.mean([scan.crop(*spot, (24, 24)).albedo.mean(axis=(0, 1)) for spot in spots], axis=0)
    ragged = cloud(big, 26, rng) * 0.16
    size = 74
    places = [(x, y) for y in range(-size // 3, big[0], size // 2) for x in range(-size // 3, big[1], size * 2 // 3)]
    rng.shuffle(places)
    for px, py in places:
        spot = spots[rng.integers(len(spots))]
        w = min(int(size * rng.uniform(1.3, 2.2)), int(spot[2] * scale) - 1)
        h = min(int(size * rng.uniform(1.0, 1.3)), int(spot[3] * scale) - 1)
        x = spot[0] + rng.uniform(0, spot[2] - w / scale)
        y = spot[1] + rng.uniform(0, spot[3] - h / scale)
        piece = scan.crop(x, y, w / scale, h / scale, (h, w)).flipped(rng.random() < 0.5, rng.random() < 0.5)
        # The scan's own hollows and shadows would repeat: keep the grain, and a third of the rest.
        shade = blur(piece.albedo, 9)
        piece.albedo = piece.albedo * (mean / shade) ** 0.7
        piece.slope = piece.slope - 0.6 * blur(piece.slope, 9)
        piece.occlusion = piece.occlusion**0.6
        jx, jy = px + int(rng.integers(-10, 10)), py + int(rng.integers(-10, 10))
        x0, y0, x1, y1 = max(jx, 0), max(jy, 0), min(jx + w, big[1]), min(jy + h, big[0])
        if x1 <= x0 or y1 <= y0:
            continue
        u, v = np.meshgrid(np.linspace(-1, 1, w), np.linspace(-1, 1, h))
        weight = (1 - np.maximum(np.abs(u), np.abs(v)) ** 2).astype(np.float32)
        cut = (slice(y0 - jy, y1 - jy), slice(x0 - jx, x1 - jx))
        here = (slice(y0, y1), slice(x0, x1))
        weight = weight[cut] + ragged[here] * (1 - weight[cut] ** 2)
        mask = ramp(weight - best[here], -0.05, 0.12) * (weight > 0.02)
        mask = np.where(best[here] < 0, 1.0, mask).astype(np.float32)
        for name in ("albedo", "slope", "occlusion", "rough", "height"):
            target, source = getattr(total, name)[here], getattr(piece, name)[cut]
            m = mask[..., None] if target.ndim == 3 else mask
            target[:] = target * (1 - m) + source * m
        best[here] = np.maximum(best[here] * (1 - mask) + weight * mask, 0)
    return Layers(*(part[pad:-pad, pad:-pad] for part in vars(total).values()))


# --- atlas ---------------------------------------------------------------------------------------------------


class Atlas:
    """The three textures, and where each region lies in them."""

    def __init__(self) -> None:
        self.albedo = np.zeros((ATLAS, ATLAS, 3), np.float32)
        self.slope = np.zeros((ATLAS, ATLAS, 2), np.float32)
        self.occlusion = np.ones((ATLAS, ATLAS), np.float32)
        self.rough = np.full((ATLAS, ATLAS), 0.95, np.float32)
        self.regions: dict[str, list[Rect]] = defaultdict(list)
        self.relief: dict[Rect, np.ndarray] = {}

    def put(self, kind: str, layers: Layers, x: int, y: int) -> Rect:
        """Pastes a region whose cell (gutter included) starts at ``x, y``; the gutter mirrors the region."""
        rows, cols = layers.occlusion.shape
        rect = (x + GUTTER, y + GUTTER, cols, rows)
        cell = (slice(y, y + rows + 2 * GUTTER), slice(x, x + cols + 2 * GUTTER))
        for name in ("albedo", "slope", "occlusion", "rough"):
            part = getattr(layers, name)
            pad = [(GUTTER, GUTTER), (GUTTER, GUTTER)] + [(0, 0)] * (part.ndim - 2)
            getattr(self, name)[cell] = np.pad(part, pad, mode="edge")
        self.regions[kind].append(rect)
        self.relief[rect] = layers.height
        return rect

    def save(self, folder: Path) -> None:
        steep = np.maximum(np.linalg.norm(self.slope, axis=2, keepdims=True) / 1.8, 1)
        normal = np.dstack([self.slope / steep, np.ones((ATLAS, ATLAS), np.float32)])
        normal /= np.linalg.norm(normal, axis=2, keepdims=True)
        orm = np.dstack([self.occlusion, self.rough, np.zeros((ATLAS, ATLAS), np.float32)])
        # A little inside the range, for what JPEG adds.
        colour = to_srgb(np.clip(self.albedo, ALBEDO_RANGE[0] * 1.15, ALBEDO_RANGE[1] * 0.95))
        for name, pixels, quality in (("albedo", colour, 95), ("normal", normal * 0.5 + 0.5, 96), ("orm", orm, 90)):
            image = bpy.data.images.new(name, ATLAS, ATLAS)
            image.colorspace_settings.name = "Non-Color"
            rgba = np.dstack([np.clip(pixels, 0, 1), np.ones((ATLAS, ATLAS), np.float32)])
            image.pixels.foreach_set(rgba[::-1].ravel().astype(np.float32))
            image.filepath_raw = str(folder / f"{SLOT}_{name}.jpg")
            image.file_format = "JPEG"
            image.save(quality=quality)
            bpy.data.images.remove(image)


def pixels_of(length_mm: float) -> int:
    return round(length_mm * DENSITY / 1000)


def paint_atlas(cache: Path, seed: int) -> Atlas:
    """Everything but the flat views: single brick faces above, broken clay and mortar below."""
    rng = np.random.default_rng(seed)
    atlas = Atlas()
    long, wide, high = (pixels_of(size) for size in BRICK)
    patch = (508, 480)

    castle = Scan("castle_brick_broken_06", cache, "8k")
    true = DENSITY / (castle.colour.shape[0] / 2.5)  # that scan is 2.5 m across
    clays = [splat(castle, BROKEN_CLAY[tone], true, patch, rng) for tone in ("orange", "red")]
    crumbs = splat(castle, BROKEN_MORTAR, true, patch, rng)
    del castle
    debris = Scan("concrete_debris", cache)
    sand = splat(debris, SANDY_GROUND, 1.0, patch, rng)  # 2 m across at 4k: 2048 pixels per meter already
    del debris

    def level(layers: Layers, colour: Point, hold: float = 1.0) -> Layers:
        """Moves the mean colour to ``colour`` (linear)."""
        gain = np.float32(colour) / layers.albedo.mean(axis=(0, 1))
        return layers.tinted(gain**hold)

    clays = [level(clays[0], (0.37, 0.145, 0.068)), level(clays[1], (0.30, 0.100, 0.053))]
    sand, crumbs = level(sand, (0.30, 0.258, 0.20)), level(crumbs, (0.345, 0.295, 0.225))
    crumbs.albedo = 0.55 * crumbs.albedo + 0.45 * crumbs.albedo.mean(axis=(0, 1))
    dirt = level(sand, (0.27, 0.205, 0.15))

    def gritty(layers: Layers, strength: float) -> Layers:
        """Sand grains and pores, half a millimeter to two across, which the scans are a little too soft to hold."""
        shape = layers.occlusion.shape
        grain = blur(rng.normal(size=shape).astype(np.float32), 0.6) * 2.1
        pores = ramp(blur(rng.normal(size=shape).astype(np.float32), 1.3) * 4.6, 2.3, 3.0)
        sparks = ramp(blur(rng.normal(size=shape).astype(np.float32), 0.8) * 2.8, 2.7, 3.2)
        shade = 1 + strength * (0.10 * grain - 0.45 * pores + 0.45 * sparks)
        layers.albedo = layers.albedo * np.clip(shade, 0.45, 1.6)[..., None]
        layers.slope = layers.slope + strength * Layers.slope_of(0.10 * grain - 0.35 * pores)
        return layers

    clays = [clay.mixed(dirt, 0.14 + 0.3 * ramp(cloud(patch, 120, rng, 6), -0.8, 2.0)) for clay in clays]
    clays = [gritty(clay, 1.0) for clay in clays]

    def swatch(layers: Layers, shape: tuple[int, int]) -> Layers:
        x, y = rng.integers(0, patch[1] - shape[1] + 1), rng.integers(0, patch[0] - shape[0] + 1)
        return Layers(*(part[y : y + shape[0], x : x + shape[1]] for part in vars(layers).values()))

    def wear(face: Layers, residue: float) -> Layers:
        """Dust in the hollows and, over the share ``residue`` of the face, what is left of the mortar bed."""
        shape = face.occlusion.shape
        film = ramp(cloud(shape, 90, rng, 6) - face.height * 0.6, -0.6, 2.2) * rng.uniform(0.25, 0.50)
        face = face.mixed(swatch(dirt, shape), film)
        if residue <= 0:
            return face
        field = cloud(shape, 75, rng, 5)
        edge = float(np.quantile(field, 1 - residue))
        thin = ramp(field, edge - 0.55, edge + 0.1) * 0.55
        thick = ramp(field, edge - 0.02, edge + 0.16)
        cut = swatch(sand if rng.random() < 0.5 else crumbs, shape)
        return face.mixed(cut, thin).mixed(cut, thick, raised=1.3)

    walls = {name: Scan(name, cache) for name in ("medieval_red_brick", "red_brick_03", "red_brick")}
    stretchers = [walls[n].brick(spot, (high, long), 0.012) for n, spots in STRETCHERS.items() for spot in spots]
    headers = [walls[n].brick(spot, (high, wide), 0.02) for n, spots in HEADERS.items() for spot in spots]
    beds = []
    halves = [walls[n].brick(spot, (high, long), 0.07) for n, spots in BED_HALVES.items() for spot in spots]
    order = rng.permutation(len(halves))
    for k in range(8):
        # A bed is 92 mm deep and the scans show 57 mm: two faces laid over each other along a ragged line.
        parts = [halves[order[(2 * k + side) % len(halves)]].flipped(rng.random() < 0.5, side == 1) for side in (0, 1)]
        level_to = (parts[0].albedo.mean(axis=(0, 1)) + parts[1].albedo.mean(axis=(0, 1))) / 2
        parts = [level(part, level_to, 0.85) for part in parts]
        gap = wide - high
        tall = [
            Layers(*(np.pad(p, [(0, gap) if s == 0 else (gap, 0)] + [(0, 0)] * (p.ndim - 1), mode="symmetric")
                     for p in vars(part).values()))
            for s, part in enumerate(parts)
        ]  # fmt: skip
        line = np.linspace(-1, 1, wide)[:, None] * 3.2 + cloud((wide, long), 60, rng) * 0.55
        beds.append(tall[0].mixed(tall[1], ramp(line, -0.35, 0.35)))
    del walls

    step_x = long + 2 * GUTTER
    side_x = 4 * step_x
    row = high + 2 * GUTTER
    for k, face in enumerate(stretchers):
        atlas.put("stretcher", gritty(wear(face, 0.10 if k % 4 == 1 else 0.0), 0.5), k % 4 * step_x, k // 4 * row)
    below = 4 * row
    for k, face in enumerate(beds):
        residue = (0.0, 0.12, 0.45, 0.65)[k % 4]
        atlas.put(
            "bed_mortar" if k % 4 > 1 else "bed",
            gritty(wear(face, residue), 0.6),
            k % 4 * step_x,
            below + k // 4 * (wide + 2 * GUTTER),
        )
    for k, face in enumerate(headers):
        y = k * row if k < 4 else below + (k - 4) * row
        atlas.put("header", gritty(wear(face, 0.15 if k % 3 == 1 else 0.0), 0.5), side_x, y)
    base = below + 2 * (wide + 2 * GUTTER)
    for k, face in enumerate([*clays, sand, crumbs]):
        atlas.put("patch", face, k * (patch[1] + 2 * GUTTER), base)
    empty = atlas.albedo.sum(axis=2) == 0
    atlas.albedo[empty] = atlas.albedo[~empty].mean(axis=0)
    atlas.regions["views"].append((0, base + patch[0] + 2 * GUTTER, ATLAS, 0))
    return atlas


# --- solids --------------------------------------------------------------------------------------------------


@dataclass
class Surface:
    """What a triangle shows. A brick face has a region of its own; a patch is laid on in the plane nearest to it."""

    normal: Vector
    across: Vector  # the direction of the texture's u
    patch: int = -1  # index into the atlas's patches, or -1 for a brick face
    region: Rect | None = None
    corner: Vector | None = None  # where the region's lower left corner lies
    size: tuple[float, float] = (1.0, 1.0)

    @property
    def upward(self) -> Vector:
        return self.normal.cross(self.across)


ORANGE, RED, SAND, CRUMBS = range(4)  # the patches, in the order paint_atlas lays them


@dataclass
class Solid:
    """A closed triangle mesh; ``tags`` says which surface of its piece each triangle shows."""

    points: np.ndarray
    triangles: np.ndarray
    tags: np.ndarray

    def joined(self, tool: Solid, operation: str) -> Solid:
        """``operation`` is UNION or DIFFERENCE. Triangles keep their tags."""
        objects = []
        for solid in (self, tool):
            mesh = bpy.data.meshes.new("solid")
            mesh.from_pydata(solid.points.tolist(), [], solid.triangles.tolist())
            mesh.attributes.new("tag", "INT", "FACE").data.foreach_set("value", solid.tags.astype(np.int32))
            objects.append(bpy.data.objects.new("solid", mesh))
            bpy.context.scene.collection.objects.link(objects[-1])
        change = objects[0].modifiers.new("cut", "BOOLEAN")
        change.solver, change.operation, change.object = "MANIFOLD", operation, objects[1]
        result = objects[0].evaluated_get(bpy.context.evaluated_depsgraph_get()).to_mesh()
        solid = Solid.of(result)
        for item in objects:
            mesh = item.data
            bpy.data.objects.remove(item)
            bpy.data.meshes.remove(mesh)
        return solid

    @staticmethod
    def of(mesh: bpy.types.Mesh) -> Solid:
        mesh.calc_loop_triangles()
        points = np.empty(len(mesh.vertices) * 3, np.float32)
        mesh.vertices.foreach_get("co", points)
        triangles = np.empty(len(mesh.loop_triangles) * 3, np.int32)
        mesh.loop_triangles.foreach_get("vertices", triangles)
        polygons = np.empty(len(mesh.loop_triangles), np.int32)
        mesh.loop_triangles.foreach_get("polygon_index", polygons)
        tags = np.empty(len(mesh.polygons), np.int32)
        mesh.attributes["tag"].data.foreach_get("value", tags)
        return Solid(points.reshape(-1, 3).astype(float), triangles.reshape(-1, 3), tags[polygons])

    def largest_part(self) -> Solid:
        """Drops crumbs that a cut left floating, and hollows shut inside."""
        parent = list(range(len(self.points)))

        def root(i: int) -> int:
            while parent[i] != i:
                parent[i] = parent[parent[i]]
                i = parent[i]
            return i

        for a, b, c in self.triangles.tolist():
            parent[root(a)] = root(b)
            parent[root(b)] = root(c)
        roots = np.array([root(a) for a in self.triangles[:, 0].tolist()])
        names, counts = np.unique(roots, return_counts=True)
        return self.only(roots == names[counts.argmax()])

    def only(self, keep: np.ndarray) -> Solid:
        used, triangles = np.unique(self.triangles[keep], return_inverse=True)
        return Solid(self.points[used], triangles.reshape(-1, 3), self.tags[keep])

    def normals(self) -> np.ndarray:
        a, b, c = (self.points[self.triangles[:, k]] for k in range(3))
        normal = np.cross(b - a, c - a)
        return normal / np.maximum(np.linalg.norm(normal, axis=1, keepdims=True), 1e-12)


def grid_box(size: Point, step: float, edge: Sequence[float] = ()) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """A box round the origin as a fine grid: points, triangles, and the face of each (+x, -x, +y, -y, +z, -z).

    ``edge`` lists extra grid lines at these distances from every border."""
    lines = []
    for length in size:
        inner = [*edge, length - (edge[-1] if edge else 0)] if edge and length > 3 * edge[-1] else [0.0, length]
        start = inner[-2] if edge and length > 3 * edge[-1] else 0.0
        count = max(1, round((inner[-1] - start) / step))
        middle = [start + (inner[-1] - start) * k / count for k in range(count + 1)]
        at = sorted({0.0, *inner[:-2], *middle, *(length - e for e in inner[:-2]), length})
        lines.append([value - length / 2 for value in at])
    index: dict[tuple[int, int, int], int] = {}
    points: list[Point] = []

    def vertex(key: tuple[int, int, int]) -> int:
        if key not in index:
            index[key] = len(points)
            points.append([lines[axis][key[axis]] for axis in range(3)])
        return index[key]

    triangles, faces = [], []
    for face in range(6):
        axis, high = face // 2, face % 2 == 0
        u, v = (axis + 1) % 3, (axis + 2) % 3
        for i, j in itertools.product(range(len(lines[u]) - 1), range(len(lines[v]) - 1)):
            corners = []
            for di, dj in ((0, 0), (1, 0), (1, 1), (0, 1)):
                key = [0, 0, 0]
                key[axis], key[u], key[v] = len(lines[axis]) - 1 if high else 0, i + di, j + dj
                corners.append(vertex((key[0], key[1], key[2])))
            if not high:
                corners.reverse()
            a, b, c, d = corners
            triangles += [[a, b, c], [a, c, d]] if (i + j) % 2 else [[a, b, d], [b, c, d]]
            faces += [face, face]
    return np.array(points), np.array(triangles), np.array(faces)


class Carver:
    """Makes the solids of one piece and keeps the list of what their surfaces show."""

    def __init__(self, atlas: Atlas, rng: random.Random, step: float) -> None:
        self.atlas, self.rng, self.step = atlas, rng, step
        self.surfaces: list[Surface] = []
        self.unused: dict[str, list[Rect]] = {}

    def tag(self, surface: Surface) -> int:
        self.surfaces.append(surface)
        return len(self.surfaces) - 1

    def field(self, scale: float, octaves: int = 4) -> Callable[[Point], float]:
        """Fractal noise in space, about -1 to 1, with features of ``scale`` millimeters."""
        shift = Vector([self.rng.uniform(-500, 500) for _ in range(3)])

        def at(point: Point) -> float:
            return noise.fractal(Vector(point) / scale + shift, 0.9, 2.1, octaves) * 1.4

        return at

    def region(self, kind: str) -> Rect:
        """One of the atlas's faces; none comes twice in a piece before all have come."""
        if not self.unused.get(kind):
            self.unused[kind] = self.rng.sample(self.atlas.regions[kind], len(self.atlas.regions[kind]))
        return self.unused[kind].pop()

    def brick(self, frame: Matrix, chips: int, in_wall: bool = False) -> tuple[Solid, Vector]:
        """A worn brick, its length along x, width along y and height along z of ``frame``.

        A brick ``in_wall`` has mortar on both beds, and its chips on the side of +y, which the wall shows."""
        rng = self.rng
        size = Vector([length * rng.uniform(0.985, 1.015) for length in BRICK])
        points, triangles, faces = grid_box(size, self.step, (2.0, 6.5))
        half = np.array(size) / 2
        round_at, warp = self.field(38, 3), self.field(110, 2)
        grain = self.field(17, 2)
        reliefs, tags = [], np.empty(6, int)
        beds = ("bed_mortar", "bed_mortar") if in_wall else ("bed", rng.choice(("bed", "bed_mortar")))
        kinds = ("header", "header", "stretcher", "stretcher", *beds)
        for face, kind in enumerate(kinds):
            normal = Vector([0, 0, 0])
            normal[face // 2] = 1 if face % 2 == 0 else -1
            across = Vector((0, 1, 0)) if kind == "header" else Vector((1, 0, 0))
            across = across if rng.random() < 0.5 else -across
            region = self.region(kind)
            upward = normal.cross(across)
            extent = (abs(across.dot(size)), abs(upward.dot(size)))
            corner = normal * abs(normal.dot(size)) / 2 - across * extent[0] / 2 - upward * extent[1] / 2
            turn = frame.to_3x3()
            tags[face] = self.tag(Surface(turn @ normal, turn @ across, -1, region, frame @ corner, extent))
            reliefs.append(
                (np.array(across), np.array(upward), np.array(corner), extent, blur(self.atlas.relief[region], 7))
            )
        out = np.empty_like(points)
        for k, point in enumerate(points):
            radius = min(max(4.6 + 4.6 * round_at(point), 1.2), 12.0)
            core = np.clip(point, -half + radius, half - radius)
            away = point - core
            moved = core + away * (radius / max(float(np.linalg.norm(away)), 1e-9))
            on = np.abs(point) > half - 1e-6
            for axis in np.flatnonzero(on):
                side = 1.0 if point[axis] > 0 else -1.0
                across, upward, corner, extent, relief = reliefs[axis * 2 + (0 if side > 0 else 1)]
                rows, cols = relief.shape
                u = (point - corner) @ across / extent[0]
                v = (point - corner) @ upward / extent[1]
                dent = relief[min(int((1 - v) * rows), rows - 1), min(int(max(u, 0) * cols), cols - 1)]
                dent = min(max(float(dent), -2.4), 0.6) if on.sum() == 1 else 0.0
                moved[axis] += side * (0.9 * warp(point) + 0.35 * grain(point) + 0.8 * dent - 0.5)
            out[k] = frame @ Vector(moved)
        solid = Solid(out, triangles, tags[faces])
        clay = RED if rng.random() < 0.5 else ORANGE
        for _ in range(chips):
            solid = self.chip(solid, frame, size, clay, in_wall)
        return solid, size

    def slab(
        self, frame: Matrix, half: Point, step: float, top: Callable[[float, float], float], floor: float, tag: int
    ) -> Solid:
        """A solid between ``z = floor`` and the height field ``top`` in ``frame``."""
        size = (half[0] * 2, half[1] * 2, 2.0)
        points, triangles, faces = grid_box(size, step)
        # One layer thick: the box's sides take whatever height the field has there.
        for point in points:
            height = top(point[0], point[1])
            point[2] = floor if (point[2] > 0) == (floor > height) else height
        out = np.array([frame @ Vector(point) for point in points])
        return Solid(out, triangles, np.full(len(faces), tag))

    def cut(self, solid: Solid, at: Point, normal: Point, patch: int, reach: float, rough: float, bowl: float) -> Solid:
        """Breaks off everything beyond the plane through ``at``. ``rough`` is the relief in millimeters, ``bowl``
        how far the break is hollowed (one over millimeters)."""
        rng = self.rng
        normal = Vector(normal).normalized()
        across = normal.orthogonal().normalized()
        across.rotate(Matrix.Rotation(rng.uniform(0, 2 * math.pi), 3, normal))
        upward = normal.cross(across)
        frame = Matrix.Translation(Vector(at)) @ Matrix((across, upward, normal)).transposed().to_4x4()
        broad, ridges, grain = self.field(58, 3), self.field(26, 3), self.field(9, 2)
        squash = rng.uniform(0.55, 1.0)

        def top(x: float, y: float) -> float:
            point = (x, y, 0)
            crest = 1 - 2 * abs(ridges(point))
            near = 1 / (1 + (x * x + y * y) / (4 * reach * reach))
            return rough * (broad(point) + 0.45 * crest * abs(broad((y, x, 9))) + 0.16 * grain(point)) * near + bowl * (
                x * x + squash * y * y
            )

        tag = self.tag(Surface(normal, across, patch))
        tool = self.slab(frame, (reach, reach), max(self.step * 0.75, 3.0), top, 2.5 * reach, tag)
        return solid.joined(tool, "DIFFERENCE")

    def chip(self, solid: Solid, frame: Matrix, size: Vector, patch: int, front: bool) -> Solid:
        """Knocks a flake off a corner or an arris."""
        rng = self.rng
        signs = [rng.choice((-1, 1)) for _ in range(3)]
        signs[1] = 1 if front else signs[1]
        place = Vector([sign * length / 2 for sign, length in zip(signs, size, strict=True)])
        out = Vector([sign * rng.uniform(0.35, 1.0) for sign in signs])
        if rng.random() < 0.55:  # along an arris rather than at the corner
            axis = rng.choice((0, 0, 2) if front else (0, 0, 1, 2))
            place[axis] *= rng.uniform(-0.8, 0.8)
            out[axis] = rng.uniform(-0.12, 0.12)
        out.normalize()
        deep = rng.uniform(3.0, 11.0) if rng.random() < 0.75 else rng.uniform(11.0, 19.0)
        turned = (frame.to_3x3() @ out).normalized()
        at = frame @ place - turned * deep
        reach = 60
        # Hollow enough that the bowl comes out of the brick again before the tool ends.
        bowl = max(rng.uniform(0.004, 0.012), 2 * (deep + 4) / reach**2)
        return self.cut(solid, at, turned, patch, reach, 0.22 * deep + 0.8, bowl)

    def crust(self, solid: Solid, frame: Matrix, half: Point, thick: float, share: float, least: float = 900) -> Solid:
        """Mortar left on the face at ``z = 0`` of ``frame``, over about ``share`` of it, with a ragged border and no
        island smaller than ``least`` square millimeters."""
        lay, grain, rag = self.field(70, 4), self.field(14, 3), self.field(24, 3)
        limit = 0.55 - 1.1 * share

        def top(x: float, y: float) -> float:
            point = (x, y, 0)
            border = min(half[0] - abs(x), half[1] - abs(y))
            body = (lay(point) + 0.35 * rag(point) - limit) * 3.0
            body = min(body, border / 6 + rag((y, x, 5)) - 0.1, 1.0)
            return thick * (body * (0.75 + 0.35 * grain(point)) if body > 0 else body) - 0.4

        # Only the large islands: a crumb of six triangles looks folded out of paper.
        cell = 4.0
        cols, rows = int(half[0] * 2 / cell) + 1, int(half[1] * 2 / cell) + 1
        high = {(i, j) for i in range(cols) for j in range(rows) if top(i * cell - half[0], j * cell - half[1]) > 0}
        kept: set[tuple[int, int]] = set()
        while high:
            island, edge = set(), [high.pop()]
            while edge:
                i, j = edge.pop()
                island.add((i, j))
                beside = {(i + 1, j), (i - 1, j), (i, j + 1), (i, j - 1)} & high
                high -= beside
                edge += beside
            if len(island) * cell * cell > least:
                kept |= island
        near = {(i + di, j + dj) for i, j in kept for di in (-1, 0, 1) for dj in (-1, 0, 1)}
        if not kept:
            return solid

        def sunk(x: float, y: float) -> float:
            at = (round((x + half[0]) / cell), round((y + half[1]) / cell))
            return max(top(x, y), -3.0) if at in near else -3.0

        turn = frame.to_3x3()
        tag = self.tag(Surface(turn @ Vector((0, 0, 1)), turn @ Vector((1, 0, 0)), CRUMBS))
        return solid.joined(self.slab(frame, half, self.step * 0.8, sunk, -5.0, tag), "UNION")

    def mortar(self, low: Point, high: Point, ragged: Point) -> Solid:
        """A joint's worth of mortar between two corners; ``ragged`` is the unevenness along each axis."""
        size = [b - a for a, b in zip(low, high, strict=True)]
        middle = (Vector(low) + Vector(high)) / 2
        points, triangles, faces = grid_box(size, self.step)
        half = np.array(size) / 2
        fields = [self.field(24, 3) for _ in range(3)]
        out = np.empty_like(points)
        for k, point in enumerate(points):
            moved = point.copy()
            for axis in np.flatnonzero(np.abs(point) > half - 1e-6):
                moved[axis] += math.copysign(1, point[axis]) * ragged[axis] * fields[axis](Vector(point) + middle)
            out[k] = Vector(moved) + middle
        tags = np.empty(6, int)
        for face in range(6):
            normal = Vector((0, 0, 0))
            normal[face // 2] = 1 if face % 2 == 0 else -1
            across = Vector((0, 1, 0)) if face < 2 else Vector((1, 0, 0))
            tags[face] = self.tag(Surface(normal, across, SAND if face == 4 else CRUMBS))
        return Solid(out, triangles, tags[faces])


# --- fewer triangles -----------------------------------------------------------------------------------------


Quadric = list[float]


def _plane(normal: Point, offset: float, weight: float) -> Quadric:
    a, b, c = normal
    d = offset
    return [weight * q for q in (a * a, a * b, a * c, a * d, b * b, b * c, b * d, c * c, c * d, d * d)]


def _error(q: Quadric, p: Point) -> float:
    x, y, z = p
    return (
        q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x
        + q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y + q[7] * z * z + 2 * q[8] * z + q[9]
    )  # fmt: skip


def _best(q: Quadric, a: Point, b: Point) -> tuple[float, Point]:
    """The cheapest point to put both ends of an edge, and its cost."""
    middle = ((a[0] + b[0]) / 2, (a[1] + b[1]) / 2, (a[2] + b[2]) / 2)
    choices = [a, b, middle]
    m00, m01, m02, m11, m12, m22 = q[0], q[1], q[2], q[4], q[5], q[7]
    c00, c01, c02 = m11 * m22 - m12 * m12, m02 * m12 - m01 * m22, m01 * m12 - m02 * m11
    det = m00 * c00 + m01 * c01 + m02 * c02
    trace = m00 + m11 + m22
    if det > 1e-4 * trace**3:
        r0, r1, r2 = -q[3], -q[6], -q[8]
        x = (c00 * r0 + c01 * r1 + c02 * r2) / det
        y = (c01 * r0 + (m00 * m22 - m02 * m02) * r1 + (m01 * m02 - m00 * m12) * r2) / det
        z = (c02 * r0 + (m01 * m02 - m00 * m12) * r1 + (m00 * m11 - m01 * m01) * r2) / det
        reach = math.dist(a, b)
        if math.dist((x, y, z), middle) < 1.5 * reach:
            choices.append((x, y, z))
    return min((_error(q, p), p) for p in choices)


def _cross(a: Point, b: Point, c: Point) -> tuple[float, float, float]:
    ux, uy, uz = b[0] - a[0], b[1] - a[1], b[2] - a[2]
    vx, vy, vz = c[0] - a[0], c[1] - a[1], c[2] - a[2]
    return uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx


def reduced(
    solid: Solid, target: int, borders: float = 1.0, needle: float = 0.035, shuffle: random.Random | None = None
) -> Solid:
    """Collapses edges, cheapest first (Garland and Heckbert), until ``target`` triangles are left.

    The mesh stays closed. Lines where the tags change are held with the weight ``borders``. No
    triangle gets slimmer than ``needle`` (area over longest side squared, doubled); ``shuffle`` disturbs the order."""
    points: list[Point] = [tuple(p) for p in solid.points.tolist()]
    faces: list[list[int] | None] = solid.triangles.tolist()
    tags = solid.tags.tolist()
    around: list[set[int]] = [set() for _ in points]
    quadrics: list[Quadric] = [[0.0] * 10 for _ in points]
    sides: dict[tuple[int, int], list[int]] = defaultdict(list)
    normals = solid.normals()
    for f, face in enumerate(solid.triangles.tolist()):
        a, b, c = (points[i] for i in face)
        area = math.hypot(*_cross(a, b, c)) / 2
        normal = normals[f].tolist()
        plane = _plane(normal, -sum(n * p for n, p in zip(normal, a, strict=True)), area + 1e-6)
        for k, i in enumerate(face):
            around[i].add(f)
            quadrics[i] = [p + q for p, q in zip(quadrics[i], plane, strict=True)]
            j = face[(k + 1) % 3]
            sides[(min(i, j), max(i, j))].append(f)
    if borders:
        for (i, j), pair in sides.items():
            if len(pair) == 2 and tags[pair[0]] == tags[pair[1]]:
                continue
            a, b = points[i], points[j]
            along = [q - p for p, q in zip(a, b, strict=True)]
            for f in pair:
                wall = _cross((0, 0, 0), along, normals[f].tolist())
                length = math.hypot(*wall)
                if length < 1e-9:
                    continue
                wall = [w / length for w in wall]
                offset = -sum(n * p for n, p in zip(wall, a, strict=True))
                plane = _plane(wall, offset, borders * sum(d * d for d in along))
                for end in (i, j):
                    quadrics[end] = [p + q for p, q in zip(quadrics[end], plane, strict=True)]
    version = [0] * len(points)
    heap: list[tuple[float, int, int, int, int, Point]] = []

    def push(i: int, j: int) -> None:
        cost, place = _best([p + q for p, q in zip(quadrics[i], quadrics[j], strict=True)], points[i], points[j])
        # A little for length, so that flat ground does not fill with needles.
        cost += 1e-4 * math.dist(points[i], points[j]) ** 2
        if shuffle:
            cost *= shuffle.uniform(0.6, 1.6)
        heapq.heappush(heap, (cost, i, j, version[i], version[j], place))

    def flips(i: int, other: int, place: Point) -> bool:
        for f in around[i]:
            face = faces[f]
            if other in face:
                continue
            old = [points[v] for v in face]
            new = [place if v == i else points[v] for v in face]
            before, after = _cross(*old), _cross(*new)
            size0, size1 = math.hypot(*before), math.hypot(*after)
            longest = max(math.dist(new[0], new[1]), math.dist(new[1], new[2]), math.dist(new[2], new[0]))
            if size1 < needle * longest * longest and size1 < size0 * 0.9:
                return True
            if size0 > 1e-6 and sum(p * q for p, q in zip(before, after, strict=True)) < 0.25 * size0 * size1:
                return True
        return False

    for i, j in sides:
        push(i, j)
    left = len(faces)
    while left > target and heap:
        _, i, j, vi, vj, place = heapq.heappop(heap)
        if version[i] != vi or version[j] != vj:
            continue
        ring_i = {v for f in around[i] for v in faces[f]} - {i, j}
        ring_j = {v for f in around[j] for v in faces[f]} - {i, j}
        if len(ring_i & ring_j) != 2 or len(ring_i | ring_j) < 4 or flips(i, j, place) or flips(j, i, place):
            continue
        for f in around[i] & around[j]:
            for v in faces[f]:
                if v != i:
                    around[v].discard(f)
            faces[f] = None
            left -= 1
        around[i] = {f for f in around[i] if faces[f] is not None}
        for f in around[j]:
            faces[f] = [i if v == j else v for v in faces[f]]
            around[i].add(f)
        around[j] = set()
        points[i] = place
        quadrics[i] = [p + q for p, q in zip(quadrics[i], quadrics[j], strict=True)]
        version[j] = -1
        version[i] += 1
        for v in ring_i | ring_j:
            push(i, v)
    keep = np.array([face is not None for face in faces])
    triangles = np.array([face if face is not None else [0, 0, 0] for face in faces])
    return Solid(np.array(points), triangles, solid.tags).only(keep)


def depths(solid: Solid, cell: float = 6.0) -> list[np.ndarray]:
    """How far the piece reaches both ways along each axis, on a grid round the origin; 0 where it is not."""
    reach = 320.0
    size = int(2 * reach / cell)
    maps = []
    for axis in range(3):
        u, v = (axis + 1) % 3, (axis + 2) % 3
        high, low = np.full((size, size), -np.inf), np.full((size, size), np.inf)
        for a, b, c in solid.points[solid.triangles]:
            area = (b[u] - a[u]) * (c[v] - a[v]) - (b[v] - a[v]) * (c[u] - a[u])
            if abs(area) < 1e-6:
                continue
            x0, x1 = (int((f([a[u], b[u], c[u]]) + reach) / cell) for f in (min, max))
            y0, y1 = (int((f([a[v], b[v], c[v]]) + reach) / cell) for f in (min, max))
            y, x = np.mgrid[y0 : y1 + 1, x0 : x1 + 1]
            px, py = (x + 0.5) * cell - reach - a[u], (y + 0.5) * cell - reach - a[v]
            s = (px * (c[v] - a[v]) - py * (c[u] - a[u])) / area
            t = ((b[u] - a[u]) * py - (b[v] - a[v]) * px) / area
            z = a[axis] + s * (b[axis] - a[axis]) + t * (c[axis] - a[axis])
            inside = (s >= 0) & (t >= 0) & (s + t <= 1)
            here = (slice(y0, y1 + 1), slice(x0, x1 + 1))
            high[here] = np.maximum(high[here], np.where(inside, z, -np.inf))
            low[here] = np.minimum(low[here], np.where(inside, z, np.inf))
        empty = np.isinf(high)
        maps.append(np.where(empty, 0, np.maximum(high - low, 0)))
        maps.append(np.where(empty, 0, high + low) / 2)
    return maps


def outline(starts: Sequence[Solid], target: int, model: Solid, rng: random.Random) -> Solid:
    """One of ``starts`` in very few triangles.

    At this size the order of the collapses decides whether a step of the wall or a whole corner goes, so several
    orders are tried on each, and the one that fills the same space as ``model`` wins."""
    wanted = depths(model)
    tries = [
        reduced(start, target, 0.0, needle, rng)
        for start, needle, _ in itertools.product(starts, (0.03, 0.012, 0.004), range(6))
    ]
    return min(tries, key=lambda t: sum(float(np.abs(a - b).sum()) for a, b in zip(depths(t), wanted, strict=True)))


# --- texture coordinates -------------------------------------------------------------------------------------

AXES = [
    (Vector((1, 0, 0)), Vector((0, 1, 0))),
    (Vector((-1, 0, 0)), Vector((0, -1, 0))),
    (Vector((0, 1, 0)), Vector((-1, 0, 0))),
    (Vector((0, -1, 0)), Vector((1, 0, 0))),
    (Vector((0, 0, 1)), Vector((1, 0, 0))),
    (Vector((0, 0, -1)), Vector((-1, 0, 0))),
]  # normal and u of the six flat views


@dataclass
class Skin:
    """Atlas pixels (y down) for each triangle's corners, and the direction of the texture's u and v there."""

    pixels: np.ndarray
    across: np.ndarray
    upward: np.ndarray

    @staticmethod
    def blank(count: int) -> Skin:
        return Skin(np.zeros((count, 3, 2)), np.zeros((count, 3)), np.zeros((count, 3)))


def lay_faces(solid: Solid, surfaces: Sequence[Surface], atlas: Atlas, rng: random.Random) -> Skin:
    """Puts brick faces on their regions, and broken clay and mortar on the patches at true scale."""
    count = len(solid.triangles)
    skin = Skin.blank(count)
    normals = [Vector(n) for n in solid.normals()]
    plan: list[tuple[int, Vector, Vector]] = [(0, Vector(), Vector())] * count
    loose = []
    for f in range(count):
        surface, normal = surfaces[solid.tags[f]], normals[f]
        facing = normal.dot(surface.normal)
        if surface.patch < 0 and facing > 0.42:
            x, y, w, h = surface.region
            for k, i in enumerate(solid.triangles[f]):
                away = Vector(solid.points[i]) - surface.corner
                u = min(max(away.dot(surface.across) / surface.size[0], 0), 1)
                v = min(max(away.dot(surface.upward) / surface.size[1], 0), 1)
                skin.pixels[f, k] = x + u * w, y + (1 - v) * h
            skin.across[f], skin.upward[f] = surface.across, surface.upward
            continue
        patch = surface.patch if surface.patch >= 0 else ORANGE
        if surface.patch >= 0 and facing > 0.55:
            plan[f] = (patch, surface.normal, surface.across)
        else:
            plan[f] = (patch, *max(AXES, key=lambda axis: normal.dot(axis[0])))
        loose.append(f)
    # Neighbours in one plane share a stretch of the patch, as far as the patch goes.
    sides: dict[tuple[int, int], list[int]] = defaultdict(list)
    for f in loose:
        for a, b in itertools.combinations(sorted(solid.triangles[f].tolist()), 2):
            sides[(a, b)].append(f)
    beside: dict[int, list[int]] = defaultdict(list)
    for pair in sides.values():
        for f, g in itertools.permutations(pair, 2):
            beside[f].append(g)
    done: set[int] = set()
    for start in loose:
        if start in done:
            continue
        patch, normal, across = plan[start]
        upward = normal.cross(across)
        x, y, w, h = atlas.regions["patch"][patch]
        flat = {}
        low, high = np.full(2, np.inf), np.full(2, -np.inf)
        queue = [start]
        while queue:
            f = queue.pop(0)
            if f in done or plan[f] != plan[start]:
                continue
            corners = solid.points[solid.triangles[f]]
            uv = np.stack([corners @ np.array(across), -(corners @ np.array(upward))], axis=1) * DENSITY / 1000
            new_low, new_high = np.minimum(low, uv.min(axis=0)), np.maximum(high, uv.max(axis=0))
            if flat and ((new_high - new_low) > (w, h)).any():
                continue
            low, high = new_low, new_high
            flat[f] = uv
            done.add(f)
            queue += beside[f]
        room = np.array((w, h)) - (high - low)
        # Triangles longer than the patch exist only where a joint runs the length of a lump: squeeze those.
        squeeze = np.minimum(np.array((w, h)) / (high - low + 1e-9), 1)
        shift = np.array((x, y)) + np.maximum(room, 0) * (rng.random(), rng.random())
        for f, uv in flat.items():
            skin.pixels[f] = (uv - low) * squeeze + shift
            skin.across[f], skin.upward[f] = across, upward
    return skin


class Views:
    """Six flat pictures of a piece, taken from its near mesh, for the meshes that have too few triangles for joints."""

    SUPER = 4

    def __init__(self, atlas: Atlas, pieces: Sequence[Sequence[Solid]]) -> None:
        """Finds room for all views of all ``pieces`` (each the versions of one piece), the tallest first."""
        self.atlas = atlas
        self.places: dict[tuple[int, int], tuple[int, int]] = {}
        sizes = {}
        for number, versions in enumerate(pieces):
            for side in range(len(AXES)):
                _, rows, cols = self._frame(versions, side)
                sizes[(number, side)] = (rows + GUTTER, cols + GUTTER)
        top = self.end = atlas.regions["views"][0][1]
        shelves: list[list[int]] = []  # y, height, and how far each is filled
        for key, (rows, cols) in sorted(sizes.items(), key=lambda item: (-item[1][0], -item[1][1], item[0])):
            shelf = next((s for s in shelves if s[2] + cols <= ATLAS), None)
            if shelf is None:
                shelf = [self.end, rows, 0]
                shelves.append(shelf)
                self.end += rows
            self.places[key] = (shelf[2], shelf[0])
            shelf[2] += cols
        if self.end > ATLAS:
            raise RuntimeError(f"the flat views need {self.end - top} rows, there are {ATLAS - top}")

    @staticmethod
    def _frame(versions: Sequence[Solid], side: int) -> tuple[np.ndarray, int, int]:
        """The upper left corner of a view (pixels), its rows and its columns."""
        normal, across = AXES[side]
        points = np.concatenate([solid.points for solid in versions])
        down = -points @ np.cross(np.array(normal), np.array(across))
        flat = np.stack([points @ np.array(across), down], axis=1) * VIEW_DENSITY / 1000
        low = flat.min(axis=0)
        cols, rows = np.ceil(flat.max(axis=0) - low).astype(int).tolist()
        return low, rows, cols

    def lay(
        self, number: int, near: Solid, skin: Skin, meshes: Sequence[Solid], versions: Sequence[Solid]
    ) -> list[Skin]:
        """Bakes the six views of ``near`` and projects ``meshes`` onto them."""
        skins = [Skin.blank(len(mesh.triangles)) for mesh in meshes]
        choice = [(m.normals() @ np.array([list(n) for n, _ in AXES]).T).argmax(axis=1) for m in meshes]
        gutter = GUTTER // 2
        for side, (normal, across) in enumerate(AXES):
            n, u = np.array(normal), np.array(across)
            v = np.cross(n, u)
            scale = VIEW_DENSITY / 1000
            low, rows, cols = self._frame(versions, side)
            x, y = self.places[(number, side)]
            self._shoot(near, skin, (n, u, v), low, (rows, cols), (x, y), gutter)
            for mesh, target, axis in zip(meshes, skins, choice, strict=True):
                for f in np.flatnonzero(axis == side):
                    corners = mesh.points[mesh.triangles[f]]
                    uv = np.stack([corners @ u, -(corners @ v)], axis=1) * scale - low
                    target.pixels[f] = uv + np.array((x + gutter, y + gutter))
                    target.across[f], target.upward[f] = u, v
        return skins

    def _shoot(
        self,
        near: Solid,
        skin: Skin,
        axes: tuple[np.ndarray, np.ndarray, np.ndarray],
        low: np.ndarray,
        shape: tuple[int, int],
        at: tuple[int, int],
        gutter: int,
    ) -> None:
        n, u, v = axes
        fine = self.SUPER
        rows, cols = (shape[0] + 2 * gutter) * fine, (shape[1] + 2 * gutter) * fine
        depth = np.full((rows, cols), -np.inf, np.float32)
        colour, slope = np.zeros((rows, cols, 3), np.float32), np.zeros((rows, cols, 2), np.float32)
        other = np.zeros((rows, cols, 2), np.float32)
        scale = VIEW_DENSITY / 1000
        flat = (np.stack([near.points @ u, -(near.points @ v)], axis=1) * scale - low + gutter) * fine
        high = near.points @ n
        normals = near.normals()
        for f in np.flatnonzero(normals @ n > 0.03):
            face = near.triangles[f]
            a, b, c = flat[face]
            x0, y0 = np.maximum(np.floor(np.minimum(np.minimum(a, b), c)).astype(int), 0)
            x1, y1 = np.ceil(np.maximum(np.maximum(a, b), c)).astype(int) + 1
            px, py = np.meshgrid(np.arange(x0, min(x1, cols)) + 0.5, np.arange(y0, min(y1, rows)) + 0.5)
            area = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
            if abs(area) < 1e-6:
                continue
            s = ((px - a[0]) * (c[1] - a[1]) - (py - a[1]) * (c[0] - a[0])) / area
            t = ((b[0] - a[0]) * (py - a[1]) - (b[1] - a[1]) * (px - a[0])) / area
            z = high[face[0]] * (1 - s - t) + high[face[1]] * s + high[face[2]] * t
            here = (slice(y0, y0 + z.shape[0]), slice(x0, x0 + z.shape[1]))
            seen = (s >= -1e-4) & (t >= -1e-4) & (s + t <= 1 + 1e-4) & (z > depth[here])
            if not seen.any():
                continue
            s, t = s[seen][:, None], t[seen][:, None]
            where = skin.pixels[f][0] * (1 - s - t) + skin.pixels[f][1] * s + skin.pixels[f][2] * t
            ix, iy = np.clip(where.astype(int), 0, ATLAS - 1).T
            bump = self.atlas.slope[iy, ix]
            world = normals[f] + bump[:, :1] * skin.across[f] + bump[:, 1:] * skin.upward[f]
            out = np.maximum(world @ n, 0.25)
            depth[here][seen] = z[seen]
            colour[here][seen] = self.atlas.albedo[iy, ix]
            slope[here][seen] = np.stack([world @ u / out, world @ v / out], axis=1)
            other[here][seen] = np.stack([self.atlas.occlusion[iy, ix], self.atlas.rough[iy, ix]], axis=1)
        covered = np.isfinite(depth)
        # What lies in a joint is darker, from far off as well as near.
        filled = np.where(covered, depth, depth[covered].min())
        sunk = np.maximum(blur(filled, 5 * fine) - filled, 0) * covered
        shade = 1 / (1 + 0.09 * np.minimum(sunk, 14))
        stack = np.dstack([colour * shade[..., None] ** 0.6, slope, other * np.dstack([shade, np.ones_like(shade)])])
        size = (rows // fine, fine, cols // fine, fine)
        weight = covered.astype(np.float32).reshape(size).mean(axis=(1, 3))
        small = (stack * covered[..., None]).reshape(*size, 7).mean(axis=(1, 3))
        whole = small / np.maximum(weight, 1e-6)[..., None]
        empty = weight < 0.05
        spread_value, spread_weight = small, weight
        while empty.any():
            spread_value, spread_weight = blur(spread_value, 2), blur(spread_weight, 2)
            ready = empty & (spread_weight > 1e-4)
            whole[ready] = (spread_value / np.maximum(spread_weight, 1e-9)[..., None])[ready]
            empty &= ~ready
        # The meshes that use this still have the large shapes themselves.
        whole[..., 3:5] = np.clip(whole[..., 3:5] - 0.6 * blur(whole[..., 3:5], 6), -1.2, 1.2)
        cell = (slice(at[1], at[1] + rows // fine), slice(at[0], at[0] + cols // fine))
        self.atlas.albedo[cell] = whole[..., :3]
        self.atlas.slope[cell] = whole[..., 3:5]
        self.atlas.occlusion[cell], self.atlas.rough[cell] = whole[..., 5], whole[..., 6]


# --- pieces --------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Laid:
    """A brick of a lump: its course, where it starts and ends along the wall, and its wythe (0 in front).

    An end that is not a whole brick away from the other was snapped: ``snapped`` says which (-1 left, 1 right).
    Wythe -1 is a header that lies through both."""

    course: int
    start: float
    end: float
    wythe: int = 0
    snapped: int = 0


STEP = BRICK[0] + JOINT  # from brick to brick along a course
RISE = BRICK[2] + JOINT


def _course(course: int, first: float, bricks: int, wythe: int = 0, left: float = 0, right: float = 0) -> list[Laid]:
    """Stretchers in a row from ``first`` (in bricks), the outer ones cut down by ``left`` and ``right`` mm."""
    row = []
    for k in range(bricks):
        start, end = (first + k) * STEP, (first + k) * STEP + BRICK[0]
        cut_left, cut_right = left if k == 0 else 0, right if k == bricks - 1 else 0
        row.append(Laid(course, start + cut_left, end - cut_right, wythe, -1 if cut_left else 1 if cut_right else 0))
    return row


LUMPS: dict[str, list[Laid]] = {
    "brick_lump_01": [*_course(0, 0, 1), *_course(1, -0.5, 2, left=88)],
    "brick_lump_02": [*_course(0, 0.5, 1), *_course(1, 0, 2, right=70), *_course(2, 0.5, 1, left=62)],
    "brick_lump_03": [
        *_course(0, 0, 2, right=118), *_course(1, -0.5, 2), *_course(2, 0, 1), *_course(3, -0.5, 1, left=75),
    ],
    "brick_lump_04": [
        *_course(0, 0, 2, left=96), *_course(0, 0.5, 1, 1),
        *[Laid(1, k * (BRICK[1] + JOINT) + 40, k * (BRICK[1] + JOINT) + 40 + BRICK[1], -1) for k in range(3)],
        *_course(2, 0.25, 1), *_course(2, -0.25, 2, 1, right=105),
    ],
    "brick_lump_05": [
        *_course(0, 0.5, 2, right=60), *_course(1, 0, 3, left=112, right=150), *_course(2, 0.5, 2),
        *_course(3, 0, 3, left=45, right=92), *_course(4, 0.5, 2),
    ],
}  # fmt: skip


def build_lump(carver: Carver, bricks: Sequence[Laid]) -> Solid:
    """A bit of wall lying on its back: x along the courses, y up the wall, z out of its weathered face."""
    rng = carver.rng
    length, width, height = BRICK
    behind = -(width + JOINT)
    solid: Solid | None = None

    def add(part: Solid) -> None:
        nonlocal solid
        solid = part if solid is None else solid.joined(part, "UNION")

    def in_wythe(course: int, wythe: int) -> list[Laid]:
        return sorted((b for b in bricks if b.course == course and b.wythe in (wythe, -1)), key=lambda b: b.start)

    lying = Matrix(((1, 0, 0), (0, 0, -1), (0, 1, 0)))  # width out of the wall, height along the courses' stack
    through = Matrix(((0, -1, 0), (0, 0, -1), (1, 0, 0)))
    for brick in bricks:
        low = brick.course * RISE + height / 2
        if brick.wythe < 0:
            at = Vector(((brick.start + brick.end) / 2, low, behind / 2 + rng.uniform(-2, 2)))
            turn = through
        else:
            start = brick.start if brick.snapped >= 0 else brick.end - length
            at = Vector((start + length / 2, low, behind * brick.wythe + rng.uniform(-2.6, 2.6)))
            turn = lying
        wonky = Euler([math.radians(rng.gauss(0, 0.8)) for _ in range(3)]).to_matrix()
        frame = Matrix.Translation(at) @ (wonky @ turn).to_4x4()
        part, _ = carver.brick(frame, rng.randint(2, 4), in_wall=True)
        if brick.snapped:
            face = Vector((brick.snapped, rng.uniform(-0.3, 0.3), rng.uniform(-0.35, 0.35)))
            edge = brick.end if brick.snapped > 0 else brick.start
            part = carver.cut(part, (edge, at.y, at.z), face, rng.choice((ORANGE, RED)), 95, 9, 0.0)
        add(part)

    wythes = sorted({b.wythe for b in bricks if b.wythe >= 0})
    for wythe in wythes:
        middle = behind * wythe
        front = middle + width / 2 - (rng.uniform(5, 8) if wythe == 0 else -JOINT / 2 - 1)
        last = wythe == wythes[-1]
        back = middle - width / 2 + (rng.uniform(0, 2) if last else -JOINT / 2 - 1)
        for course in range(max(b.course for b in bricks) + 1):
            row, over = in_wythe(course, wythe), in_wythe(course + 1, wythe)
            floor = course * RISE
            for a, b in itertools.pairwise(row):
                if b.start - a.end < 2 * JOINT:
                    add(
                        carver.mortar(
                            (a.end - 4, floor + 2, back), (b.start + 4, floor + height - 2, front), (1, 2, 1.6)
                        )
                    )
            spans = [(max(a.start, b.start), min(a.end, b.end)) for a in row for b in over]
            spans = sorted(s for s in spans if s[1] - s[0] > 12)
            if not spans:
                continue
            low, high = spans[0][0], max(end for _, end in spans)
            # The bed runs on past the last brick that lies on it, as far as the other one reaches.
            low = max(low - rng.uniform(5, 55), min(row[0].start, over[0].start) + 8)
            high = min(high + rng.uniform(5, 55), max(row[-1].end, over[-1].end) - 8)
            add(carver.mortar((low, floor + height - 4, back), (high, floor + RISE + 4, front), (6, 1, 1.6)))
    if len(wythes) > 1:
        for course in {b.course for b in bricks}:
            rows = [[b for b in bricks if b.course == course and b.wythe == wythe] for wythe in (0, 1)]
            if all(rows):
                low = max(min(b.start for b in row) for row in rows) + 6
                high = min(max(b.end for b in row) for row in rows) - 6
                floor = course * RISE
                front, back = -width / 2 + 4, behind + width / 2 - 4
                add(carver.mortar((low, floor + 3, back), (high, floor + height - 3, front), (5, 3, 1)))
    assert solid is not None
    return solid


def build_blocks(bricks: Sequence[Laid]) -> Solid:
    """The same bit of wall as one plain block for each course of each wythe, ends that nearly meet made flush."""
    _, width, _ = BRICK
    rows: dict[tuple[int, int], list[Laid]] = defaultdict(list)
    for brick in bricks:
        rows[(brick.course, brick.wythe)].append(brick)
    spans = {key: (min(b.start for b in row), max(b.end for b in row)) for key, row in rows.items()}
    flush: dict[float, float] = {}
    group: list[float] = []
    for end in [*sorted(end for span in spans.values() for end in span), math.inf]:
        if group and end - group[0] > 45:
            flush |= dict.fromkeys(group, sum(group) / len(group))
            group = []
        group.append(end)
    behind = -(width + JOINT)
    solid: Solid | None = None
    for (course, wythe), (start, end) in spans.items():
        back, front = (behind if wythe < 0 else behind * wythe) - width / 2, behind * max(wythe, 0) + width / 2
        back -= JOINT if wythe == 0 and any(b.wythe for b in bricks) else 0
        low = Vector((flush[start], course * RISE - JOINT / 2, back))
        high = Vector((flush[end], (course + 1) * RISE - JOINT / 2, front))
        points, triangles, faces = grid_box(high - low, 1000)
        block = Solid(points + np.array((low + high) / 2), triangles, np.zeros(len(faces), int))
        solid = block if solid is None else solid.joined(block, "UNION")
    assert solid is not None
    return solid


def build_whole(carver: Carver, number: int) -> Solid:
    solid, size = carver.brick(Matrix.Identity(4), 8 + number)
    top = Matrix.Translation((0, 0, size.z / 2))
    half = (size.x / 2 - 5, size.y / 2 - 3)
    solid = carver.crust(solid, top, half, (4.0, 8.5, 6.0)[number], (0.2, 0.55, 0.3)[number])
    if number:
        side = Matrix.Translation((0, 0, -size.z / 2)) @ Matrix.Rotation(math.pi, 4, "X")
        if number == 2:
            side = Matrix.Translation((size.x / 2, 0, 0)) @ Matrix.Rotation(math.pi / 2, 4, "Y")
            half = (size.z / 2 - 3, size.y / 2 - 3)
        solid = carver.crust(solid, side, half, 5.0, 0.45)
    return solid


def build_half(carver: Carver, number: int) -> Solid:
    rng = carver.rng
    solid, size = carver.brick(Matrix.Identity(4), 5 + number % 3)
    if number != 1:
        top = Matrix.Translation((0, 0, size.z / 2))
        half = (size.x / 2 - 5, size.y / 2 - 3)
        solid = carver.crust(solid, top, half, (7.0, 0, 5.0, 9.0)[number], (0.35, 0, 0.25, 0.6)[number])
    at = ((12, 0, 0), (-22, 0, 0), (30, 0, 0), (-4, 0, 0))[number]
    lean = ((1, 0.28, 0.25), (1, -0.42, 0.2), (1, 0.15, -0.5), (1, -0.2, -0.3))[number]
    solid = carver.cut(solid, at, lean, (ORANGE, RED, RED, ORANGE)[number], 85, (9, 12, 8, 13)[number], 0.0)
    if number in (1, 3):  # a second break took a corner along
        away = (1, 1.1, 0.3) if number == 1 else (0.8, -1.3, -0.2)
        corner = (at[0] - 18, math.copysign(size.y / 2 - 16, away[1]), rng.uniform(-8, 8))
        solid = carver.cut(solid, corner, away, (RED, ORANGE)[number // 2], 70, 6, 0.0)
    return solid


# What is left of a corner or face of a brick: the breaks, each a point and the way out, in the brick's own frame.
CHIPS: list[tuple[list[tuple[Point, Point]], int]] = [
    ([((28, 0, 0), (-1, 0.45, 0.25)), ((60, 4, 0), (-0.35, -1, 0.35)), ((70, 20, 8), (-0.2, -0.3, 1))], 320),
    ([((0, 33, 0), (0.05, -1, 0.16)), ((-20, 40, 0), (-1, 0.1, -0.5)), ((26, 40, 0), (1, 0.2, 0.35))], 380),
    ([((0, 26, 8), (0.1, -0.85, -0.65)), ((-34, 40, 20), (-1, 0.3, 0.3)), ((17, 40, 20), (1, 0.1, -0.35))], 360),
    ([((74, 30, 0), (-1, -0.2, 0.4)), ((80, 24, 0), (0.1, -1, 0.3)), ((80, 30, 8), (0.3, -0.2, -1)),
      ((92, 34, 20), (1, 0.3, -0.35))], 300),
]  # fmt: skip


def build_chip(carver: Carver, number: int) -> Solid:
    solid, _ = carver.brick(Matrix.Identity(4), 0)
    clay = (ORANGE, RED, ORANGE, RED)[number]
    for at, out in CHIPS[number][0]:
        solid = carver.cut(solid, at, out, clay, 130, 5, 0.0)
    return solid


def laid_down(solid: Solid, surfaces: Sequence[Surface]) -> Solid:
    """Turns a chip onto its broadest side, with what is left of the brick's skin on top."""
    middle = solid.points.mean(axis=0)
    _, axes = np.linalg.eigh(np.cov((solid.points - middle).T))
    thin = axes[:, 0]
    normals = solid.normals()
    skin = np.array([surfaces[tag].patch < 0 for tag in solid.tags])
    if (normals[skin] @ thin).sum() < 0:
        thin = -thin
    turn = np.stack([axes[:, 2], np.cross(thin, axes[:, 2]), thin])
    for surface in surfaces:
        for name in ("normal", "across", "corner"):
            value = getattr(surface, name)
            if value is not None:
                setattr(surface, name, Vector(turn @ np.array(value)))
    return Solid(solid.points @ turn.T, solid.triangles, solid.tags)


def centred(solids: Sequence[Solid], surfaces: Sequence[Surface]) -> None:
    """Moves a piece, all versions alike, so that the near one's bounding box lies round the origin."""
    middle = (solids[0].points.min(axis=0) + solids[0].points.max(axis=0)) / 2
    for solid in solids:
        solid.points -= middle
    for surface in surfaces:
        if surface.corner is not None:
            surface.corner = surface.corner - Vector(middle)


def corner_normals(solid: Solid, sharp: float) -> np.ndarray:
    """A normal for each corner of each triangle, smooth over edges flatter than ``sharp`` degrees."""
    flat = solid.normals()
    a, b, c = (solid.points[solid.triangles[:, k]] for k in range(3))
    area = np.linalg.norm(np.cross(b - a, c - a), axis=1)
    around: dict[int, list[int]] = defaultdict(list)
    for f, face in enumerate(solid.triangles.tolist()):
        for i in face:
            around[i].append(f)
    limit = math.cos(math.radians(sharp))
    out = np.empty((len(flat), 3, 3))
    for f, face in enumerate(solid.triangles.tolist()):
        for k, i in enumerate(face):
            near = [g for g in around[i] if flat[g] @ flat[f] > limit]
            total = (flat[near] * area[near, None]).sum(axis=0)
            out[f, k] = total / np.linalg.norm(total)
    return out


def add_object(name: str, solid: Solid, skin: Skin, sharp: float, material: bpy.types.Material) -> None:
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata((solid.points / 1000).tolist(), [], solid.triangles.tolist())
    uv = skin.pixels.reshape(-1, 2) / ATLAS
    uv[:, 1] = 1 - uv[:, 1]
    mesh.uv_layers.new(name="UVMap").data.foreach_set("uv", uv.ravel().astype(np.float32))
    mesh.polygons.foreach_set("use_smooth", [True] * len(mesh.polygons))
    mesh.normals_split_custom_set(corner_normals(solid, sharp).reshape(-1, 3).tolist())
    mesh.materials.append(material)
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, mesh))


def build_set(atlas: Atlas, seed: int) -> None:
    """Carves every piece, lays it on the atlas and adds its three versions to the scene."""
    material = bpy.data.materials.new(SLOT)
    jobs: list[tuple[str, Callable[[Carver], Solid], float, tuple[int, int, int]]] = []
    for k in range(3):
        jobs.append((f"brick_whole_{k + 1:02}", lambda c, k=k: build_whole(c, k), 5.0, (900, 225, 40)))
    for k in range(4):
        jobs.append((f"brick_half_{k + 1:02}", lambda c, k=k: build_half(c, k), 4.5, (760, 190, 36)))
    for k, (_, near) in enumerate(CHIPS):
        jobs.append((f"brick_chip_{k + 1:02}", lambda c, k=k: build_chip(c, k), 3.5, (near, near // 4, 20)))
    for name, bricks in LUMPS.items():
        near = min(500 + 170 * len(bricks), 1500)
        jobs.append((name, lambda c, bricks=bricks: build_lump(c, bricks), 8.0, (near, near // 4, 60)))
    carved = []
    for number, (name, build, step, counts) in enumerate(jobs):
        rng = random.Random(seed * 1000 + number)
        carver = Carver(atlas, rng, step)
        rough = build(carver).largest_part()
        if "chip" in name:
            rough = laid_down(rough, carver.surfaces)
        near = reduced(rough, counts[0], 0.6)
        mid = reduced(near, counts[1], 0.0 if name in LUMPS else 0.6)
        starts = [mid, build_blocks(LUMPS[name])] if name in LUMPS else [mid]
        centred((near, *starts), carver.surfaces)
        versions = (near, mid, outline(starts, counts[2], near, rng))
        carved.append((name, versions, carver.surfaces, rng))
        size = np.ptp(near.points, axis=0).round().astype(int).tolist()
        print(f"  {name}: {size} mm, {[len(solid.triangles) for solid in versions]} triangles")
    views = Views(atlas, [versions for _, versions, _, _ in carved])
    print(f"  the flat views end at row {views.end} of {ATLAS}")
    for number, (name, versions, surfaces, rng) in enumerate(carved):
        near, mid, far = versions
        skin = lay_faces(near, surfaces, atlas, rng)
        if name in LUMPS:
            mid_skin, far_skin = views.lay(number, near, skin, (mid, far), versions)
        else:
            mid_skin = lay_faces(mid, surfaces, atlas, rng)
            (far_skin,) = views.lay(number, near, skin, (far,), versions)
        add_object(name, near, skin, 38, material)
        add_object(f"{name}_mid", mid, mid_skin, 42, material)
        add_object(f"{name}_far", far, far_skin, 48, material)


def main() -> None:
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=here.parent / "game/addons/aaa_rubble/pieces")
    parser.add_argument("--cache", type=Path, default=Path.home() / ".cache/rubble_scans")
    parser.add_argument("--seed", type=int, default=7)
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    atlas = paint_atlas(options.cache, options.seed)
    build_set(atlas, options.seed)
    atlas.save(options.out)
    bpy.ops.export_scene.gltf(
        filepath=str(options.out / f"{SLOT}.glb"),
        export_format="GLB",
        export_yup=True,
        export_normals=True,
        export_tangents=True,
        export_materials="EXPORT",
        export_image_format="NONE",
        export_animations=False,
    )
    print(f"wrote {SLOT}.glb and its textures to {options.out}")


if __name__ == "__main__":
    main()
