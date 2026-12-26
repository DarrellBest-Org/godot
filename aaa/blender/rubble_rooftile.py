"""Builds the ``rooftile`` rubble pieces: broken and whole clay tiles of a Los Angeles Spanish style roof.

    python blender/rubble_rooftile.py [--out game/addons/aaa_rubble/pieces] [--seed 5] [--skip-textures]

Writes ``rooftile.glb`` (no textures inside) and the atlas ``rooftile_albedo.jpg``, ``rooftile_normal.jpg`` (OpenGL) and
``rooftile_orm.jpg``. Single tiles are cut out of Poly Haven roof scans (CC0), unrolled by the shape of a barrel and
freed of the shading of its sides; the scans are downloaded once into ``~/.cache/aaa_rubble``.

A tile is a bent sheet: every outline is drawn on the unrolled sheet (``t`` across, ``s`` along the tile, meters), then
:class:`Barrel` or :class:`Wave` bends it. Edges are either moulded (the tile's own) or broken. Each piece lies in a
pose it can rest in and comes in three versions (``name``, ``name_mid``, ``name_far``) thinned from one outline.
Vertex colour is white on fired clay and black on mortar, which a clay colour must not tint.
"""

from __future__ import annotations

import argparse
import itertools
import math
import random
import shutil
import subprocess
import sys
import urllib.request
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Protocol

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bpy  # isort: skip  (loads mathutils)
import bmesh
import numpy as np
from arch_core import noise2
from mathutils import Matrix, Vector
from mathutils.geometry import delaunay_2d_cdt

SET = "rooftile"
OUT = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_rubble" / "pieces"
CACHE = Path.home() / ".cache" / "aaa_rubble"
MM = 0.001

Point = tuple[float, float]
Outline = list[Point]
Array = np.ndarray


# --- the atlas's layout --------------------------------------------------------------------------------------

ATLAS = 2048
MARGIN = 8  # pixels of real texture painted beyond every region; the gutter between two regions is twice this
PER_METER = 1500.0
PER_METER_BROKEN = 2800.0  # a break is only 14 mm wide, so it gets finer pixels


@dataclass(frozen=True)
class Region:
    """A rectangle of the atlas in pixels from the top left, and its scale."""

    x: int
    y: int
    width: int
    height: int
    per_meter: float = PER_METER

    @property
    def size(self) -> Point:
        return self.width / self.per_meter, self.height / self.per_meter

    def uv(self, across: float, down: float) -> Point:
        """Texture coordinates (V up) of a point given in meters from the region's top left corner."""
        x = self.x + min(max(across * self.per_meter, 0.0), self.width)
        y = self.y + min(max(down * self.per_meter, 0.0), self.height)
        return x / ATLAS, 1.0 - y / ATLAS


# A tile's face stands upright in the atlas: its wide, lower end (s = 0) at the bottom, as it lay on the roof.
OUTER = [Region(16 + 406 * i, 16, 390, 660) for i in range(5)] + [Region(16, 692, 390, 660)]
UNDER = [Region(422, 692, 390, 660), Region(828, 692, 390, 660)]
WAVE = Region(1234, 692, 585, 660)
WAVE_UNDER = Region(16, 1368, 585, 660)
BREAKS = [Region(617, 1368 + 80 * i, 1415, 64, PER_METER_BROKEN) for i in range(4)]
RIMS = [Region(617, 1688 + 64 * i, 1415, 48) for i in range(2)]
MORTAR = Region(617, 1816, 700, 212)
SPALL = Region(1333, 1816, 699, 212, PER_METER_BROKEN)  # a broad broken face, where a tile split through its thickness
MORTAR_SMALL = Region(1835, 692, 197, 660)

BARREL_LONG = 440 * MM
BARREL_WIDE = 250 * MM  # across the wide end, measured round the arc
WAVE_LONG = 430 * MM
WAVE_WIDE = 388 * MM
NAIL_HOLE = 20 * MM  # its distance from the tile's upper end


# --- scans ---------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Scan:
    """A Poly Haven texture set."""

    name: str
    resolution: str

    def load(self, kind: str) -> Array:
        """The map ``kind`` as 8-bit RGB, top row first, as stored."""
        path = CACHE / f"{self.name}_{kind}_{self.resolution}.jpg"
        if not path.is_file():
            CACHE.mkdir(parents=True, exist_ok=True)
            url = f"https://dl.polyhaven.org/file/ph-assets/Textures/jpg/{self.resolution}/{self.name}/{path.name}"
            request = urllib.request.Request(url, headers={"User-Agent": "asset-fetch/1.0"})
            with urllib.request.urlopen(request, timeout=300) as response:
                path.write_bytes(response.read())
        image = bpy.data.images.load(str(path))
        image.colorspace_settings.name = "Non-Color"
        width, height = image.size
        pixels = np.empty(width * height * 4, np.float32)
        image.pixels.foreach_get(pixels)
        bpy.data.images.remove(image)
        view = pixels.reshape(height, width, 4)[::-1, :, :3]
        stored = np.empty((height, width, 3), np.uint8)
        for row in range(0, height, 512):  # an 8K map as floats takes a gigabyte, so no second copy of it
            stored[row : row + 512] = np.round(view[row : row + 512] * 255)
        return stored

    def maps(self) -> dict[str, Array]:
        return {kind: self.load(kind) for kind in ("diff", "nor_gl", "arm")}


ORANGE_ROOF = Scan("clay_roof_tiles_02", "8k")
LICHEN_ROOF = Scan("roof_09", "8k")
BROKEN_BRICK = Scan("castle_brick_broken_06", "8k")
DEBRIS = Scan("concrete_debris", "4k")

Quad = tuple[
    Point, Point, Point, Point
]  # corners in fractions of a scan: top left, top right, bottom right, bottom left


def roof_quad(per_half: float, *corners: float) -> Quad:
    """Corners measured on a picture of the scan's upper left quarter that is ``per_half`` pixels wide."""
    c = [v / per_half / 2 for v in corners]
    return (c[0], c[1]), (c[2], c[3]), (c[4], c[5]), (c[6], c[7])


#: Single tiles in the roof scans, a little inside their edges.
MOTTLED = roof_quad(1800, 1366, 786, 1496, 786, 1512, 1118, 1356, 1118)
HALF_BLACK = roof_quad(1800, 163, 350, 268, 350, 292, 645, 142, 645)
RUNS = roof_quad(1800, 641, 756, 750, 756, 764, 1112, 612, 1112)
BROWN = roof_quad(1800, 1534, 940, 1662, 940, 1688, 1262, 1534, 1254)
CLEAN = roof_quad(1800, 1086, 902, 1190, 900, 1206, 1160, 1080, 1160)
PALE = roof_quad(1800, 786, 450, 880, 450, 908, 728, 780, 724)
LICHEN = roof_quad(1400, 698, 178, 934, 178, 934, 604, 694, 600)
RED = roof_quad(1400, 180, 672, 414, 672, 412, 1040, 184, 1036)
SPOTTED = roof_quad(1400, 436, 190, 672, 190, 672, 606, 446, 586)

#: Broken brick faces (left, top, right, bottom) on an 1800 x 1200 picture of the brick scan's (0, 0.1, 0.42, 0.38).
BRICK_FACES = (
    (125, 45, 505, 118),
    (455, 612, 845, 688),
    (885, 618, 1225, 690),
    (645, 842, 1025, 925),
    (310, 265, 695, 345),
    (535, 38, 725, 115),
    (690, 145, 865, 235),
    (1010, 265, 1220, 345),
    (970, 728, 1150, 802),
    (430, 150, 655, 228),
)


# --- pictures ------------------------------------------------------------------------------------------------


def linear(srgb: Array) -> Array:
    return np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4).astype(np.float32)


def encoded(light: Array) -> Array:
    return np.where(light <= 0.0031308, light * 12.92, 1.055 * np.maximum(light, 1e-6) ** (1 / 2.4) - 0.055)


def luminance(rgb: Array) -> Array:
    return rgb @ np.array([0.2126, 0.7152, 0.0722], np.float32)


def blur(plane: Array, sigma: float, along: float | None = None) -> Array:
    """Gaussian blur in pixels, mirrored at the borders. ``along`` is the vertical sigma when it differs."""
    along = sigma if along is None else along
    if plane.ndim == 3:
        return np.stack([blur(plane[..., i], sigma, along) for i in range(plane.shape[2])], -1)
    pad = [min(int(3 * s) + 1, size) for s, size in zip((along, sigma), plane.shape, strict=True)]
    padded = np.pad(plane, ((pad[0],) * 2, (pad[1],) * 2), mode="symmetric")
    fy, fx = np.fft.fftfreq(padded.shape[0])[:, None], np.fft.rfftfreq(padded.shape[1])[None]
    kernel = np.exp(-2 * math.pi**2 * ((fx * sigma) ** 2 + (fy * along) ** 2))
    smooth_ = np.fft.irfft2(np.fft.rfft2(padded) * kernel, s=padded.shape)
    return smooth_[pad[0] : -pad[0], pad[1] : -pad[1]].astype(np.float32)


def clouds(shape: tuple[int, int], cell: float, seed: int, stretch: float = 1.0) -> Array:
    """Smooth noise of unit variance with features of ``cell`` pixels, ``stretch`` times longer downwards."""
    white = np.random.default_rng(seed).standard_normal(shape).astype(np.float32)
    plane = blur(white, cell / 2.5, cell * stretch / 2.5)
    return (plane - plane.mean()) / max(float(plane.std()), 1e-6)


def step(low: float, high: float, value: Array) -> Array:
    t = np.clip((value - low) / (high - low), 0.0, 1.0)
    return t * t * (3 - 2 * t)


def mix(a: Array, b: Array | Sequence[float], weight: Array) -> Array:
    return a + (np.asarray(b, np.float32) - a) * weight[..., None]


@dataclass
class Patch:
    """One region's maps with its margin: linear albedo, tangent slopes (right, up), occlusion and roughness."""

    albedo: Array
    slope: Array
    occlusion: Array
    rough: Array

    @property
    def shape(self) -> tuple[int, int]:
        return self.rough.shape

    def relief(self, height: Array, per_meter: float = PER_METER) -> None:
        """Adds the slopes of a height field in meters."""
        down, across = np.gradient(height * per_meter)
        self.slope += np.stack([-across, down], -1)

    def lay(self, other: Patch, top: int, left: int, weight: Array) -> None:
        """Blends a smaller patch in."""
        rows, columns = other.shape
        window = slice(top, top + rows), slice(left, left + columns)
        for name in ("albedo", "slope", "occlusion", "rough"):
            mine, theirs = getattr(self, name)[window], getattr(other, name)
            share = weight if mine.ndim == 2 else weight[..., None]
            mine += (theirs - mine) * share

    def turned(self) -> Patch:
        """The patch turned a quarter anticlockwise."""
        slope = np.rot90(self.slope)
        return Patch(
            np.rot90(self.albedo).copy(),
            np.stack([-slope[..., 1], slope[..., 0]], -1),
            np.rot90(self.occlusion).copy(),
            np.rot90(self.rough).copy(),
        )

    def cut(self, width: int) -> Patch:
        return Patch(self.albedo[:, :width], self.slope[:, :width], self.occlusion[:, :width], self.rough[:, :width])


def cut_out(maps: dict[str, Array], quad: Quad, width: int, height: int, curl: float = 0.0, margin: int = 0) -> Patch:
    """Straightens a four-cornered part of a scan. ``curl`` is the half angle of the barrel it is seen on from above:
    its sides are foreshortened there and are widened back, by half, as they would blur."""
    fine = 2
    down = (np.arange(-margin * fine, (height + margin) * fine) + 0.5) / (height * fine)
    across = (np.arange(-margin * fine, (width + margin) * fine) + 0.5) / (width * fine) * 2 - 1
    if curl:
        across = 0.5 * across + 0.5 * np.sin(across * curl) / math.sin(curl)
    a = ((across + 1) / 2)[None, :, None]
    b = down[:, None, None]
    corners = [np.array(c) for c in quad]
    spot = (corners[0] * (1 - a) + corners[1] * a) * (1 - b) + (corners[3] * (1 - a) + corners[2] * a) * b

    def read(kind: str) -> Array:
        image = maps[kind]
        size = image.shape[0]
        x, y = spot[..., 0] * size - 0.5, spot[..., 1] * size - 0.5
        x0, y0 = np.floor(x).astype(int), np.floor(y).astype(int)
        fx, fy = (x - x0)[..., None].astype(np.float32), (y - y0)[..., None].astype(np.float32)
        x0, x1, y0, y1 = x0 % size, (x0 + 1) % size, y0 % size, (y0 + 1) % size
        upper = image[y0, x0] * (1 - fx) + image[y0, x1] * fx
        lower = image[y1, x0] * (1 - fx) + image[y1, x1] * fx
        value = (upper * (1 - fy) + lower * fy) / 255
        if kind == "diff":
            value = linear(value)
        rows, columns = value.shape[0] // fine, value.shape[1] // fine
        return value.reshape(rows, fine, columns, fine, 3).mean((1, 3)).astype(np.float32)

    normal = read("nor_gl") * 2 - 1
    arm = read("arm")
    return Patch(read("diff"), normal[..., :2] / np.maximum(normal[..., 2:], 0.3), arm[..., 0], arm[..., 1])


def grade(
    patch: Patch, light: float, chroma: float, hue: Sequence[float] | None = None, pull: float = 0.5, vary: float = 1.0
) -> None:
    """Sets the mean brightness, scales the colourfulness and how much the hue varies, and pulls the hue to ``hue``."""
    tone = luminance(patch.albedo)
    keep = patch.albedo / np.maximum(tone, 0.004)[..., None]
    if hue is not None:
        target = np.asarray(hue, np.float32) / float(luminance(np.asarray(hue, np.float32)))
        mean = (patch.albedo.mean((0, 1)) / tone.mean()).astype(np.float32)
        clay = np.clip((keep[..., 0] - keep[..., 2]) / max(float(mean[0] - mean[2]), 0.1), 0.0, 1.0)  # not the lichen
        keep = mean + (keep - mean) * vary
        keep = np.maximum(keep * (1 + (target / mean - 1) * pull * clay[..., None]), 0.02)
        keep /= luminance(keep)[..., None]
    patch.albedo = np.maximum(1 + (keep - 1) * chroma, 0.02) * (tone * light / float(tone.mean()))[..., None]


def grain(patch: Patch, sigma: float) -> Array:
    """Fine detail of the brightness, about -1..1."""
    tone = luminance(patch.albedo)
    detail = tone / np.maximum(blur(tone, sigma), 0.01) - 1.0
    return np.clip(detail / (2.5 * detail.std()), -1.0, 1.0)


# --- the faces of the tiles ----------------------------------------------------------------------------------

CLAY = (0.42, 0.155, 0.072)  # the linear colour the tiles are pulled towards


def flattened(patch: Patch, sides: float, ends: float) -> None:
    """Takes the scan's shading of the barrel's sides, and of the tile above it, out of the colour and the relief."""
    tone = luminance(patch.albedo)
    columns = blur(np.tile(np.median(tone, 0), (8, 1)), 9.0)[0]
    rows = blur(np.tile(np.median(tone, 1), (8, 1)), 14.0)[0]
    gain = (columns.mean() / columns) ** sides * ((rows.mean() / rows) ** ends)[:, None]
    patch.albedo *= np.clip(gain, 0.6, 1.9)[..., None]
    patch.slope -= blur(patch.slope, 22.0)
    patch.occlusion = np.clip(patch.occlusion / np.maximum(blur(patch.occlusion, 22.0), 0.2), 0.4, 1.0)


def nail_hole(patch: Patch, across: float) -> None:
    """The hole a barrel is nailed through, ``across`` meters from the patch's left and near its upper end."""
    y, x = np.mgrid[0 : patch.shape[0], 0 : patch.shape[1]].astype(np.float32)
    reach = np.hypot(x - MARGIN - across * PER_METER, y - MARGIN - NAIL_HOLE * PER_METER) / PER_METER
    reach = reach + clouds(patch.shape, 6.0, 5) * 0.25 * MM
    hole, lip = 1 - step(2.2 * MM, 3.2 * MM, reach), np.exp(-(((reach - 4 * MM) / (1.2 * MM)) ** 2))
    patch.albedo = mix(patch.albedo, (0.045, 0.042, 0.041), hole)
    patch.occlusion = patch.occlusion * (1 - 0.8 * hole)
    patch.relief(lip * 0.5 * MM - hole * 1.5 * MM)


def mortar_smears(patch: Patch, spots: Sequence[tuple[float, float, float]], seed: int) -> None:
    """The skin mortar leaves where it was pressed on or has come off: spots as (t, s, radius) in millimeters."""
    y, x = np.mgrid[0 : patch.shape[0], 0 : patch.shape[1]].astype(np.float32)
    t = (x - patch.shape[1] / 2) / PER_METER
    s = BARREL_LONG - (y - MARGIN) / PER_METER
    ragged = 0.45 * clouds(patch.shape, 34.0, seed) + 0.30 * clouds(patch.shape, 9.0, seed + 1)
    ragged += 0.16 * clouds(patch.shape, 3.0, seed + 2)
    cover = np.zeros(patch.shape, np.float32)
    for t0, s0, radius in spots:
        reach = np.hypot(t - t0 * MM, s - s0 * MM) / (radius * MM)
        cover = np.maximum(cover, step(0.0, 0.35, 1.0 - reach + ragged * 0.55))
    skin = np.array([0.30, 0.255, 0.20], np.float32) * (1 + 0.10 * clouds(patch.shape, 1.8, seed + 3))[..., None]
    patch.albedo += (skin - patch.albedo) * (0.85 * cover * (0.75 + 0.25 * np.clip(ragged + 0.5, 0, 1)))[..., None]
    patch.slope *= (1 - 0.5 * cover)[..., None]
    patch.relief(cover * (0.7 + 0.25 * clouds(patch.shape, 7.0, seed + 4)) * 0.8 * MM)
    patch.rough = np.maximum(patch.rough, 0.93 * cover)


@dataclass(frozen=True)
class Face:
    """How a weathered outer face is cut and graded."""

    quad: Quad
    light: float
    chroma: float
    soot: float = 0.0
    sides: float = 0.8
    ends: float = 0.45


def outer_patch(maps: dict[str, Array], region: Region, face: Face, seed: int, curl: float) -> Patch:
    patch = cut_out(maps, face.quad, region.width, region.height, curl, MARGIN)
    flattened(patch, face.sides, face.ends)
    grade(patch, face.light, face.chroma, CLAY)
    shape = patch.shape
    # Rain draws dirt down the tile, so it lies in streaks along the length, thickest under the lap.
    runs = (
        clouds(shape, 16.0, seed, 14.0) + 0.7 * clouds(shape, 70.0, seed + 1, 2.0) + 0.35 * clouds(shape, 3.0, seed + 2)
    )
    dirt = step(0.1, 2.2, runs) * face.soot
    patch.albedo = mix(patch.albedo, (0.055, 0.047, 0.042), dirt)
    pits = step(1.9, 2.6, clouds(shape, 3.2, seed + 3)) * step(-0.2, 1.0, clouds(shape, 60.0, seed + 4))
    sand = clouds(shape, 1.6, seed + 5)  # the clay's own grain, finer than the scan holds at this scale
    tone = luminance(patch.albedo)
    crisp = 1 + 0.9 * np.clip(tone / np.maximum(blur(tone, 1.6), 0.01) - 1, -0.25, 0.25)
    patch.albedo *= (crisp * (1 + 0.07 * sand) * (1 - 0.45 * pits))[..., None]
    patch.slope *= 1.35
    patch.relief(blur(grain(patch, 4.0), 0.5) * 0.20 * MM + sand * 0.07 * MM - pits * 0.5 * MM)
    patch.rough = np.clip(patch.rough, 0.78, 0.96)
    return patch


def under_patch(maps: dict[str, Array], region: Region, quad: Quad, seed: int, light: float) -> Patch:
    """The hidden side: clay smoothed over a sanded mould, paler, with drag marks along the tile and little dirt."""
    patch = cut_out(maps, quad, region.width, region.height, 0.0, MARGIN)
    flattened(patch, 1.0, 1.0)
    tone = luminance(patch.albedo)
    patch.albedo *= (tone.mean() / np.maximum(blur(tone, 30.0), 0.01) * 0.75 + 0.25)[..., None]
    grade(patch, light, 0.84, CLAY, 1.0, 0.4)
    shape = patch.shape
    drag = clouds(shape, 5.0, seed, 60.0) * step(-0.8, 0.8, clouds(shape, 90.0, seed + 1, 2.0))
    sand = clouds(shape, 1.7, seed + 2)
    pits = step(1.5, 2.4, clouds(shape, 4.0, seed + 3))
    bloom = step(0.2, 2.0, clouds(shape, 110.0, seed + 4) + 0.3 * clouds(shape, 8.0, seed + 5))
    damp = step(0.9, 2.2, clouds(shape, 80.0, seed + 6, 2.0) + 0.3 * clouds(shape, 5.0, seed + 7))
    patch.albedo = mix(patch.albedo, (0.49, 0.305, 0.185), 0.45 * bloom)
    patch.albedo = mix(patch.albedo, (0.12, 0.08, 0.06), 0.45 * damp)
    patch.albedo *= (1 + 0.045 * drag + 0.09 * sand - 0.35 * pits)[..., None]
    patch.slope *= 0.8
    patch.relief(drag * 0.16 * MM + sand * 0.07 * MM - pits * 0.5 * MM)
    patch.occlusion = patch.occlusion * (1 - 0.3 * pits)
    patch.rough = np.clip(patch.rough, 0.86, 0.97)
    return patch


def rim_patch(faces: Sequence[Patch], region: Region, seed: int) -> Patch:
    """A tile's own edge: the skin of several tiles, laid end to end along the strip."""
    height, width = region.height + 2 * MARGIN, region.width + 2 * MARGIN
    strips = [face.cut(150).turned() for face in faces]
    strips = [
        Patch(
            s.albedo[20 : 20 + height],
            s.slope[20 : 20 + height],
            s.occlusion[20 : 20 + height],
            s.rough[20 : 20 + height],
        )
        for s in strips
    ]
    blank = np.zeros((height, width), np.float32)
    joined = Patch(
        np.zeros((height, width, 3), np.float32), np.zeros((height, width, 2), np.float32), blank, blank.copy()
    )
    overlap, left = 90, 0
    for strip in itertools.cycle(strips):
        strip = strip.cut(width - left)
        fade = np.ones(strip.shape, np.float32)
        if left:
            ramp = np.linspace(0, 1, overlap, dtype=np.float32)[: strip.shape[1]]
            fade[:, : len(ramp)] = step(0.0, 1.0, ramp)
        joined.lay(strip, 0, left, fade)
        left += strip.shape[1] - overlap
        if left + overlap >= width:
            break
    joined.relief(clouds(joined.shape, 7.0, seed) * 0.18 * MM)
    return joined


def broken_clay(maps: dict[str, Array], region: Region, seed: int, core: float) -> Patch:
    """Granular broken clay, pieced from the faces of spalled bricks. ``core`` darkens the middle of the thickness,
    where the kiln's heat did not burn the clay through."""
    rng = random.Random(seed)
    height, width = region.height + 2 * MARGIN, region.width + 2 * MARGIN
    piece = (round(0.090 * region.per_meter), round(0.036 * region.per_meter))
    pad = 110
    whole = (height + 2 * pad, width + 2 * pad)
    blank = np.zeros(whole, np.float32)
    clay = Patch(np.full((*whole, 3), 0.2, np.float32), np.zeros((*whole, 2), np.float32), blank + 1, blank + 0.9)
    ramps = [np.minimum(np.arange(n) + 0.5, n - np.arange(n) - 0.5) / (n * 0.3) for n in piece]
    feather = np.minimum(ramps[0][None], ramps[1][:, None]).astype(np.float32)
    per_pixel = 1800 / (0.42 * 2.5 * region.per_meter)  # pixels of the picture BRICK_FACES was measured on
    for top in range(0, whole[0] - piece[1] + 1, 42):
        for left in range(rng.randrange(40), whole[1] - piece[0] + 1, 130):
            x0, y0, x1, y1 = rng.choice(BRICK_FACES)
            wide, tall = piece[0] * per_pixel, piece[1] * per_pixel
            x, y = rng.uniform(x0, max(x0, x1 - wide)), rng.uniform(y0, max(y0, y1 - tall))
            a, b, c, d = (
                (px / 1800 * 0.42, 0.1 + py / 1200 * 0.28)
                for px, py in (
                    (x, y),
                    (min(x + wide, x1), y),
                    (min(x + wide, x1), min(y + tall, y1)),
                    (x, min(y + tall, y1)),
                )
            )
            part = cut_out(maps, (a, b, c, d), *piece)
            tone = luminance(part.albedo)
            part.albedo *= (0.2 / np.maximum(blur(tone, 24.0), 0.02))[..., None]
            part.slope -= blur(part.slope, 30.0) * 0.8
            clay.lay(part, top, left, step(0.35, 0.75, feather + 0.35 * clouds(part.shape, 16.0, rng.randrange(10**6))))
    clay = Patch(*(getattr(clay, n)[pad:-pad, pad:-pad].copy() for n in ("albedo", "slope", "occlusion", "rough")))
    grade(clay, 0.245, 0.88, CLAY, 0.9, 0.5)
    shape = clay.shape
    grit = clouds(shape, 2.2, seed + 1)
    pale, dark = step(1.9, 2.3, clouds(shape, 4.0, seed + 2)), step(2.0, 2.4, clouds(shape, 5.0, seed + 3))
    clay.albedo *= (1 + 0.13 * grit)[..., None]
    clay.albedo = mix(clay.albedo, (0.50, 0.40, 0.31), 0.55 * pale)  # sand and grog in the body
    clay.albedo = mix(clay.albedo, (0.10, 0.06, 0.045), 0.6 * dark)
    if core:
        depth = (np.arange(-MARGIN, region.height + MARGIN) + 0.5)[:, None] / region.per_meter
        wander = clouds(shape, 240.0, seed + 4) * 1.3 * MM + clouds(shape, 30.0, seed + 5) * 0.5 * MM
        middle = np.exp(-(((depth - 7.5 * MM - wander) / (4.2 * MM)) ** 4)) * step(
            -1.2, 0.4, clouds(shape, 320.0, seed + 6)
        )
        grey = luminance(clay.albedo)[..., None] * np.array([1.28, 0.95, 0.76], np.float32) * 0.62
        clay.albedo += (grey - clay.albedo) * (core * middle)[..., None]
    lumps = clouds(shape, 20.0, seed + 7) * 0.40 * MM + clouds(shape, 8.0, seed + 8) * 0.20 * MM
    clay.slope *= 1.3
    clay.relief(lumps + grit * 0.08 * MM + (pale - dark) * 0.25 * MM, region.per_meter)
    clay.occlusion = np.clip(clay.occlusion, 0.6, 1.0) * np.clip(1 + 0.12 * lumps / (0.4 * MM), 0.65, 1.0)
    clay.rough = np.clip(clay.rough, 0.9, 1.0)
    return clay


def mortar_patch(maps: dict[str, Array], region: Region, left: float, top: float, seed: int) -> Patch:
    """Old lime and cement mortar: sandy, pale, stained by the clay it held."""
    right, bottom = left + region.size[0] / 2.0, top + region.size[1] / 2.0  # the scan covers 2 m
    quad = (left, top), (right, top), (right, bottom), (left, bottom)
    patch = cut_out(maps, quad, region.width, region.height, 0.0, MARGIN)
    tone = luminance(patch.albedo)
    patch.albedo *= (tone.mean() / np.maximum(blur(tone, 24.0), 0.02))[..., None]
    grade(patch, 0.26, 1.15)
    shape = patch.shape
    sand = clouds(shape, 2.4, seed)
    stain = step(0.3, 2.0, clouds(shape, 60.0, seed + 1) + 0.4 * clouds(shape, 7.0, seed + 2))
    soot = step(0.6, 2.2, clouds(shape, 80.0, seed + 3) + 0.4 * clouds(shape, 6.0, seed + 4))
    patch.albedo *= (1 + 0.08 * sand)[..., None]
    patch.albedo = mix(patch.albedo, (0.27, 0.15, 0.10), 0.5 * stain)
    patch.albedo = mix(patch.albedo, (0.09, 0.08, 0.07), 0.55 * soot)
    patch.slope *= 0.5
    patch.relief(sand * 0.10 * MM + (clouds(shape, 5.0, seed + 5) * 0.16 + clouds(shape, 2.8, seed + 6) * 0.12) * MM)
    patch.rough = np.clip(patch.rough, 0.9, 1.0)
    return patch


#: The barrels' outer faces, in the order of OUTER; the first four come from the orange roof.
ORANGE_FACES = {
    0: Face(MOTTLED, 0.120, 0.86, soot=0.25),
    1: Face(HALF_BLACK, 0.150, 0.80, soot=0.10),
    4: Face(RUNS, 0.185, 0.80, soot=0.18),
    5: Face(BROWN, 0.135, 0.88, soot=0.15),
}
LICHEN_FACES = {2: Face(RED, 0.170, 1.0, soot=0.22), 3: Face(LICHEN, 0.205, 1.0, soot=0.45)}
WAVE_FACE = Face(SPOTTED, 0.165, 1.0, soot=0.20)


def pillow_python() -> str:
    """The project's own Python. A git worktree has none, so the folders above it are searched as well."""
    for folder in Path(__file__).resolve().parents:
        venv = ".venv/Scripts/python.exe" if sys.platform == "win32" else ".venv/bin/python"
        for candidate in (folder / venv, folder / "aaa" / venv):
            if candidate.is_file():
                return str(candidate)
    return shutil.which("python3") or "python3"


def save_map(pixels: Array, path: Path, quality: int) -> None:
    """Writes stored values (0..1, top row first) as a JPEG with full colour resolution. Blender halves it, which blurs
    normals, so a Python with Pillow (the project's own environment) writes the file."""
    lossless = path.with_suffix(".png")
    image = bpy.data.images.new(path.stem, ATLAS, ATLAS)
    image.colorspace_settings.name = "Non-Color"
    rgba = np.ones((ATLAS, ATLAS, 4), np.float32)
    rgba[..., :3] = np.clip(pixels, 0.0, 1.0)[::-1]
    image.pixels.foreach_set(rgba.ravel())
    image.file_format = "PNG"
    image.save(filepath=str(lossless))
    bpy.data.images.remove(image)
    convert = "import sys; from PIL import Image; a = sys.argv; "
    convert += "Image.open(a[1]).convert('RGB').save(a[2], quality=int(a[3]), subsampling=0, optimize=True)"
    subprocess.run([pillow_python(), "-I", "-c", convert, str(lossless), str(path), str(quality)], check=True)
    lossless.unlink()


def paint_atlas(out: Path) -> None:
    albedo = np.full((ATLAS, ATLAS, 3), CLAY, np.float32)
    normal = np.full((ATLAS, ATLAS, 3), (0.5, 0.5, 1.0), np.float32)
    orm = np.full((ATLAS, ATLAS, 3), (1.0, 0.9, 0.0), np.float32)
    clay: list[Array] = []

    def place(region: Region, patch: Patch) -> None:
        rows = slice(region.y - MARGIN, region.y + region.height + MARGIN)
        window = rows, slice(region.x - MARGIN, region.x + region.width + MARGIN)
        albedo[window] = np.clip(patch.albedo, 0.044, 0.80)
        slope = np.clip(patch.slope, -2.0, 2.0)
        up = 1 / np.sqrt(1 + (slope**2).sum(-1))
        normal[window] = np.stack([slope[..., 0] * up, slope[..., 1] * up, up], -1) * 0.5 + 0.5
        orm[window] = np.stack([patch.occlusion, patch.rough, np.zeros_like(patch.rough)], -1)
        if region not in (MORTAR, MORTAR_SMALL):
            clay.append(albedo[window].reshape(-1, 3))

    curl = math.radians(BARREL_ANGLE)
    maps = ORANGE_ROOF.maps()
    faces = {i: outer_patch(maps, OUTER[i], face, 100 + 10 * i, curl) for i, face in ORANGE_FACES.items()}
    place(UNDER[0], under_patch(maps, UNDER[0], CLEAN, 200, 0.235))
    place(UNDER[1], under_patch(maps, UNDER[1], PALE, 210, 0.215))
    place(WAVE_UNDER, under_patch(maps, WAVE_UNDER, PALE[1::-1] + PALE[:1:-1], 220, 0.225))
    del maps
    maps = LICHEN_ROOF.maps()
    faces |= {i: outer_patch(maps, OUTER[i], face, 100 + 10 * i, 0.0) for i, face in LICHEN_FACES.items()}
    place(WAVE, outer_patch(maps, WAVE, WAVE_FACE, 170, 0.0))
    del maps
    mortar_smears(faces[5], [(m.middle[0], m.middle[1], 0.52 * max(m.size)) for m in LAP_MORTAR], 700)
    mortar_smears(faces[2], [(4, 40, 70)], 710)
    nail_hole(faces[3], OUTER[3].size[0] / 2)
    for i, face in faces.items():
        place(OUTER[i], face)
    for i, region in enumerate(RIMS):
        place(region, rim_patch([faces[k] for k in ((0, 2, 4), (5, 1, 2))[i]], region, 300 + i))
    maps = BROKEN_BRICK.maps()
    for i, region in enumerate(BREAKS):
        place(region, broken_clay(maps, region, 400 + 20 * i, (0.0, 0.85, 0.45, 0.7)[i]))
    place(SPALL, broken_clay(maps, SPALL, 500, 0.0))
    del maps
    maps = DEBRIS.maps()
    place(MORTAR, mortar_patch(maps, MORTAR, 0.37, 0.82, 600))
    place(MORTAR_SMALL, mortar_patch(maps, MORTAR_SMALL, 0.62, 0.72, 610))
    save_map(encoded(albedo), out / f"{SET}_albedo.jpg", 94)
    save_map(normal, out / f"{SET}_normal.jpg", 94)
    save_map(orm, out / f"{SET}_orm.jpg", 90)
    outer = np.concatenate([albedo[r.y : r.y + r.height, r.x : r.x + r.width].reshape(-1, 3) for r in (*OUTER, WAVE)])
    for name, pixels in (("outer faces", outer), ("all clay", np.concatenate(clay))):
        print(f"mean colour of {name}: sRGB {np.round(encoded(pixels.mean(0)), 3).tolist()}")


# --- the shapes of the tiles ---------------------------------------------------------------------------------

BARREL_ANGLE = 67.0  # half the arc, degrees


class Profile(Protocol):
    """Bends the unrolled sheet. ``h`` is the height over the outer face, negative into the clay."""

    long: float
    wide: float

    def place(self, t: float, s: float, h: float) -> Vector: ...

    def across(self, t: float, s: float) -> float:
        """The true distance from the middle line that the texture must show at ``t``."""
        ...


@dataclass(frozen=True)
class Warp:
    """What drying and the kiln did to a hand-made tile, meters."""

    seed: int
    dent: float = 1.8 * MM
    sag: float = 3 * MM
    twist: float = 4 * MM

    def bump(self, t: float, s: float) -> float:
        return self.dent * (2 * noise2(t * 13 + 5.3, s * 9 + 7.1, self.seed) - 1)


@dataclass(frozen=True)
class Barrel:
    """Half a tapered pipe, thrown over a mould: 197 mm wide at its lower end and 160 mm at its upper one."""

    warp: Warp
    long: float = BARREL_LONG
    wide: float = BARREL_WIDE
    taper: float = 0.19

    def radius(self, s: float) -> float:
        return self.wide / 2 / math.radians(BARREL_ANGLE) * (1 - self.taper * s / self.long)

    def place(self, t: float, s: float, h: float) -> Vector:
        angle = t / self.wide * 2 * math.radians(BARREL_ANGLE)
        radius, along = self.radius(s), s / self.long
        reach = radius + h + self.warp.bump(t, s)
        base = radius * math.cos(math.radians(BARREL_ANGLE))
        lift = self.warp.sag * 4 * along * (1 - along) + self.warp.twist * (along - 0.5) * 2 * t / self.wide
        return Vector((reach * math.sin(angle), s - self.long / 2, reach * math.cos(angle) - base + lift))

    def across(self, t: float, s: float) -> float:
        return t * (1 - self.taper * s / self.long)


@dataclass(frozen=True)
class Wave:
    """A one-piece S tile: a roll on the left that runs into a shallow pan on the right."""

    warp: Warp
    long: float = WAVE_LONG
    wide: float = WAVE_WIDE

    def place(self, t: float, s: float, h: float) -> Vector:
        at = (t / self.wide + 0.5) * (len(WAVE_CURVE) - 1)
        i = min(max(int(at), 0), len(WAVE_CURVE) - 2)
        spot = WAVE_CURVE[i].lerp(WAVE_CURVE[i + 1], at - i)
        ahead = WAVE_CURVE[min(i + 5, len(WAVE_CURVE) - 1)] - WAVE_CURVE[max(i - 4, 0)]
        normal = Vector((-ahead.y, ahead.x)).normalized()
        along = s / self.long
        spot = spot + normal * (h + self.warp.bump(t, s))
        lift = self.warp.sag * 4 * along * (1 - along) + self.warp.twist * (along - 0.5) * 2 * t / self.wide
        return Vector((spot.x, s - self.long / 2, spot.y + lift))

    def across(self, t: float, s: float) -> float:
        return t


def wave_curve(count: int = 200) -> list[Vector]:
    """The S tile's section as evenly spaced points."""
    knots = [
        (0, 6),
        (4, 34),
        (24, 63),
        (62, 80),
        (102, 76),
        (134, 52),
        (156, 26),
        (188, 8),
        (232, 3),
        (272, 10),
        (304, 30),
    ]
    points = [Vector(k) * MM for k in knots]
    points = [points[0] * 2 - points[1], *points, points[-1] * 2 - points[-2]]
    fine = []
    for a, b, c, d in zip(points, points[1:], points[2:], points[3:], strict=False):
        for k in range(40):
            u = k / 40
            fine.append(
                0.5 * (2 * b + (c - a) * u + (2 * a - 5 * b + 4 * c - d) * u * u + (3 * b - a - 3 * c + d) * u**3)
            )
    fine.append(points[-2])
    run = [0.0, *itertools.accumulate((q - p).length for p, q in itertools.pairwise(fine))]
    even = np.linspace(0, run[-1], count)
    return [Vector(xy) for xy in zip(*(np.interp(even, run, [p[k] for p in fine]) for k in (0, 1)), strict=True)]


WAVE_CURVE = wave_curve()


# --- outlines on the unrolled sheet --------------------------------------------------------------------------

Corner = tuple[float, float, str]  # t and s in millimeters, and the edge that starts there: "m"oulded or "b"roken


@dataclass(frozen=True)
class Detail:
    """How finely a version is cut."""

    level: int
    slack: float  # how far a thinned outline may leave the fine one
    across: float  # longest step round the arc
    along: float  # longest step along the tile


DETAILS = (
    Detail(0, 0.6 * MM, 17 * MM, 100 * MM),
    Detail(1, 3.5 * MM, 45 * MM, 230 * MM),
    Detail(2, 14 * MM, 68 * MM, 1.0),
)


def fracture(rng: random.Random, a: Point, b: Point, rough: float, grain_: float) -> Outline:
    """A broken line from ``a`` to ``b`` (``b`` left out) with a point about every ``grain_`` meters."""
    length = math.dist(a, b)
    if length < grain_:
        return [a]
    along, off = rng.uniform(0.36, 0.64), max(-1.8, min(1.8, rng.gauss(0.0, 1.0))) * rough * length
    dx, dy = (b[0] - a[0]) / length, (b[1] - a[1]) / length
    middle = (a[0] + (b[0] - a[0]) * along - dy * off, a[1] + (b[1] - a[1]) * along + dx * off)
    return fracture(rng, a, middle, rough, grain_) + fracture(rng, middle, b, rough, grain_)


def thinned(line: Outline, detail: Detail) -> Outline:
    """Drops points of an open line that the version does not need. Keeps both ends."""
    if len(line) < 3:
        return line
    points = np.array(line)
    chord = points[-1] - points[0]
    length = max(float(np.hypot(*chord)), 1e-9)
    away = np.abs(chord[0] * (points[:, 1] - points[0, 1]) - chord[1] * (points[:, 0] - points[0, 0])) / length
    worst = int(np.argmax(away[1:-1])) + 1
    if away[worst] <= detail.slack:
        if abs(chord[0]) <= detail.across and abs(chord[1]) <= detail.along:
            return [line[0], line[-1]]
        worst = 1 + int(np.argmin(np.abs(np.hypot(*(points[1:-1] - (points[0] + chord / 2)).T))))
    return thinned(line[: worst + 1], detail)[:-1] + thinned(line[worst:], detail)


def plain(corners: Sequence[Corner], least: float) -> list[Corner]:
    """Leaves out the bites and clipped corners less than ``least`` millimeters off their neighbours' line."""
    kept = list(corners)
    while len(kept) > 4:
        off = []
        for i, corner in enumerate(kept):
            a, b = (Vector(k[:2]) for k in (kept[i - 1], kept[(i + 1) % len(kept)]))
            off.append(abs((b - a).normalized().cross(Vector(corner[:2]) - a)))
        if min(off) >= least:
            break
        kept.pop(off.index(min(off)))
    return kept


@dataclass
class Edge:
    """A closed outline, counter-clockwise, and whether the edge that starts at each point is broken."""

    points: Outline
    broken: list[bool]

    @staticmethod
    def of(corners: Sequence[Corner], seed: int, detail: Detail, grain_: float, rough: float) -> Edge:
        rng = random.Random(seed)
        if detail.level == 2:
            corners = plain(corners, 22.0)
        points: Outline = []
        broken: list[bool] = []
        for (t0, s0, kind), (t1, s1, _) in zip(corners, [*corners[1:], corners[0]], strict=True):
            a, b = (t0 * MM, s0 * MM), (t1 * MM, s1 * MM)
            if kind == "b":
                line = [*fracture(rng, a, b, rough, grain_), b]
            else:  # a moulded edge is straight but was cut by hand
                count = max(2, math.ceil(math.dist(a, b) / (10 * MM)))
                line = [a]
                for i in range(1, count):
                    t, s = a[0] + (b[0] - a[0]) * i / count, a[1] + (b[1] - a[1]) * i / count
                    push = 1.3 * MM * (noise2(t * 40 + 3, s * 40 + 9, seed) + noise2(t * 15 + 3, s * 15 + 9, seed) - 1)
                    line.append((t, s + push) if abs(t1 - t0) > abs(s1 - s0) else (t + push, s))
                line.append(b)
            line = thinned(line, detail)[:-1]
            points += line
            broken += [kind == "b"] * len(line)
        return Edge(points, broken)


def outward_normals(outline: Outline) -> list[Vector]:
    """The miter direction at every point of a counter-clockwise outline, at most 1.6 long."""
    normals = []
    for i, point in enumerate(outline):
        before, after = Vector(point) - Vector(outline[i - 1]), Vector(outline[(i + 1) % len(outline)]) - Vector(point)
        n0 = Vector((before.y, -before.x)).normalized()
        n1 = Vector((after.y, -after.x)).normalized()
        total = n0 + n1
        total = total.normalized() if total.length > 1e-6 else n0
        normals.append(total * min(1 / max(total.dot(n0), 0.1), 1.6))
    return normals


def crosses(ring: Outline) -> bool:
    """Whether a closed line meets itself."""
    points = np.array(ring)
    a, b = points, np.roll(points, -1, 0)

    def side(p: Array, q: Array, r: Array) -> Array:
        return (q[..., 0] - p[..., 0]) * (r[..., 1] - p[..., 1]) - (q[..., 1] - p[..., 1]) * (r[..., 0] - p[..., 0])

    a0, b0, a1, b1 = a[:, None], b[:, None], a[None], b[None]
    hit = (side(a0, b0, a1) * side(a0, b0, b1) < 0) & (side(a1, b1, a0) * side(a1, b1, b0) < 0)
    return bool(hit.any())


def distance_to(outline: Outline, point: Point) -> float:
    """Distance to an outline, negative inside it."""
    a = np.array(outline)
    b = np.roll(a, -1, 0)
    p = np.array(point)
    edge = b - a
    t = np.clip(((p - a) * edge).sum(1) / np.maximum((edge * edge).sum(1), 1e-12), 0, 1)
    gap = float(np.min(np.hypot(*(p - a - edge * t[:, None]).T)))
    above = (a[:, 1] > p[1]) != (b[:, 1] > p[1])
    rise = np.where(edge[:, 1] == 0, 1e-12, edge[:, 1])
    inside = int((above & (p[0] < a[:, 0] + (p[1] - a[:, 1]) / rise * edge[:, 0])).sum()) % 2
    return -gap if inside else gap


def inset(outline: Outline, amounts: Sequence[float]) -> Outline:
    """Moves an outline inwards point by point, less where that would make it cross itself."""
    normals = outward_normals(outline)
    scale = 1.0
    while True:
        moved = [
            (p[0] - n.x * a * scale, p[1] - n.y * a * scale) for p, n, a in zip(outline, normals, amounts, strict=True)
        ]
        if not crosses(moved) or scale < 0.05:
            return moved
        scale *= 0.7


# --- meshes --------------------------------------------------------------------------------------------------

Projection = Callable[[Point], Point]


@dataclass
class Shape:
    """Triangles with their own texture coordinates. ``groups`` keeps surfaces apart: the edge between is hard."""

    points: list[Vector] = field(default_factory=list)
    faces: list[tuple[int, int, int]] = field(default_factory=list)
    uvs: list[Point] = field(default_factory=list)
    groups: list[str] = field(default_factory=list)

    def ring(self, points: Sequence[Vector]) -> list[int]:
        start = len(self.points)
        self.points.extend(points)
        return list(range(start, len(self.points)))

    def triangle(self, corners: Sequence[int], uvs: Sequence[Point], group: str) -> None:
        self.faces.append((corners[0], corners[1], corners[2]))
        self.uvs.extend(uvs)
        self.groups.append(group)

    def quad(self, corners: Sequence[int], uvs: Sequence[Point], group: str) -> None:
        """Two triangles, split along the shorter diagonal."""
        p = [self.points[i] for i in corners]
        order = ((0, 1, 2), (0, 2, 3)) if (p[0] - p[2]).length <= (p[1] - p[3]).length else ((0, 1, 3), (1, 2, 3))
        for triple in order:
            self.triangle([corners[i] for i in triple], [uvs[i] for i in triple], group)

    def cap(
        self,
        ring: list[int],
        flat: Outline,
        inner: Sequence[tuple[Point, Vector]],
        up: bool,
        uv: Projection,
        group: str,
    ) -> None:
        """Fills a ring whose place on the unrolled sheet is ``flat``, through the ``inner`` points."""
        ids = ring + self.ring([p for _, p in inner])
        sheet = flat + [p for p, _ in inner]
        # A barrel bends across and not along, so its triangles may be long: triangulate a shortened sheet.
        squeezed = [Vector((t, s * 0.35)) for t, s in sheet]
        _, _, faces, source, _, _ = delaunay_2d_cdt(squeezed, [], [list(range(len(ring)))], 1, 1e-7)
        for face in faces:
            corners = [source[i][0] for i in face]
            a, b, c = (squeezed[i] for i in corners)
            if ((b - a).cross(c - a) > 0) != up:
                corners.reverse()
            self.triangle([ids[i] for i in corners], [uv(sheet[i]) for i in corners], group)

    def join(self, other: Shape) -> None:
        base = len(self.points)
        self.points.extend(other.points)
        self.faces.extend((a + base, b + base, c + base) for a, b, c in other.faces)
        self.uvs.extend(other.uvs)
        self.groups.extend(other.groups)

    def move(self, matrix: Matrix) -> None:
        self.points = [matrix @ p for p in self.points]

    def bounds(self) -> tuple[Vector, Vector]:
        axes = list(zip(*self.points, strict=True))
        return Vector([min(a) for a in axes]), Vector([max(a) for a in axes])


def smooth(low: float, high: float, value: float) -> float:
    t = min(max((value - low) / (high - low), 0.0), 1.0)
    return t * t * (3 - 2 * t)


@dataclass(frozen=True)
class Skin:
    """The parts of the atlas a tile shows."""

    outer: Region
    under: Region
    broken: Region
    rim: Region
    mirrored: bool = False


def tile(profile: Profile, corners: Sequence[Corner], skin: Skin, seed: int, detail: Detail, cut: Cut) -> Shape:
    """One tile or a broken part of it."""
    edge = Edge.of(corners, seed, detail, cut.grain, cut.rough)
    outline, broken, thick = edge.points, edge.broken, cut.thick
    fractured = [broken[i] and broken[i - 1] for i in range(len(outline))]
    if crosses(outline):
        raise ValueError("the outline meets itself: try another seed")
    shape = Shape()

    def noise(p: Point, per_meter: float, salt: int) -> float:
        return noise2(p[0] * per_meter + 91.7, p[1] * per_meter + 37.3, seed * 17 + salt)

    def ring(
        amount: Callable[[Point, bool], float], height: Callable[[Point, bool], float]
    ) -> tuple[list[int], Outline]:
        flat = inset(outline, [amount(p, f) for p, f in zip(outline, fractured, strict=True)])
        heights = [height(p, f) for p, f in zip(outline, fractured, strict=True)]
        return shape.ring([profile.place(*q, h) for q, h in zip(flat, heights, strict=True)]), flat

    def lost(p: Point, f: bool) -> float:
        """How far the outer skin has flaked back from the break."""
        return (0.3 + 5.5 * smooth(0.45, 0.8, noise(p, 38, 1)) + 1.6 * noise(p, 160, 2)) * MM if f else 1.8 * MM

    def lean(p: Point, f: bool) -> float:
        """How far the break slants under."""
        return ((2 * noise(p, 14, 3) - 1) * 5 + (2 * noise(p, 120, 4) - 1) * 2.2) * MM if f else 0.0

    def behind(p: Point, f: bool) -> float:
        return max(lean(p, f) * 1.5 + 3 * MM * noise(p, 90, 5), -5 * MM) if f else 1.5 * MM

    if detail.level == 0:
        rings = [
            ring(lost, lambda p, f: -0.2 * MM * noise(p, 90, 6)),
            ring(
                lambda p, f: lost(p, f) * 0.45 if f else 0.0,
                lambda p, f: -(1.2 * MM + lost(p, f) * 0.45 if f else 2.6 * MM),
            ),
            ring(
                lambda p, f: lean(p, f) + 1.5 * MM * (noise(p, 200, 7) - 0.5),
                lambda p, f: -thick * (0.42 + 0.26 * noise(p, 110, 8) if f else 0.5),
            ),
            ring(behind, lambda p, f: -thick),
        ]
    elif detail.level == 1:
        rings = [
            ring(lambda p, f: 0.6 * lost(p, f), lambda p, f: 0.0),
            ring(lambda p, f: lean(p, f) * 0.6, lambda p, f: -thick * 0.45),
            ring(behind, lambda p, f: -thick),
        ]
    else:
        rings = [ring(lambda p, f: 0.0, lambda p, f: 0.0), ring(lambda p, f: 0.0, lambda p, f: -thick)]

    travelled = 0.35 * noise(outline[0], 5, 12)
    count = len(outline)
    for i in range(count):
        j = (i + 1) % count
        strip = skin.broken if broken[i] else skin.rim
        run = math.dist(outline[i], outline[j])
        if travelled + run > strip.size[0]:
            travelled = 0.0
        down_i = down_j = 0.5 * MM
        for depth, ((upper, _), (lower, _)) in enumerate(itertools.pairwise(rings)):
            next_i = down_i + (shape.points[upper[i]] - shape.points[lower[i]]).length
            next_j = down_j + (shape.points[upper[j]] - shape.points[lower[j]]).length
            uvs = [
                strip.uv(travelled, next_i),
                strip.uv(travelled + run, next_j),
                strip.uv(travelled + run, down_j),
                strip.uv(travelled, down_i),
            ]
            group = "rim" if not broken[i] else "flake" if detail.level == 0 and depth == 0 else "break"
            shape.quad([lower[i], lower[j], upper[j], upper[i]], uvs, group)
            down_i, down_j = next_i, next_j
        travelled += run

    side = -1.0 if skin.mirrored else 1.0

    def face_uv(region: Region, sign: float) -> Projection:
        def uv(p: Point) -> Point:
            return region.uv(
                region.size[0] / 2 + sign * profile.across(*p),
                region.size[1] - p[1] - (region.size[1] - profile.long) / 2,
            )

        return uv

    def spall_uv(p: Point) -> Point:
        return SPALL.uv(SPALL.size[0] / 2 - p[0] + cut.spall[0] * MM, cut.spall[1] * MM - p[1])

    inner = lattice(profile, outline, detail)
    front = [(p, profile.place(*p, 0.0)) for p in inner]
    rough = 1.8 * MM if cut.spalled else 0.5 * MM
    back = [(p, profile.place(*p, -thick + rough * (2 * noise(p, 60, 14) - 1))) for p in inner]
    shape.cap(*rings[0], front, True, face_uv(skin.outer, side), "outer")
    under = (spall_uv, "spall") if cut.spalled else (face_uv(skin.under, -side), "under")
    shape.cap(*rings[-1], back, False, *under)
    return shape


def lattice(profile: Profile, outline: Outline, detail: Detail) -> Outline:
    """Points inside an outline, in rows along the tile, that carry the bend."""
    if detail.level == 2:
        return []
    across, along = detail.across * 0.95, detail.along
    columns = round(profile.wide / across)
    rows = max(1, round(profile.long / along))
    found = []
    for i in range(1, columns):
        for j in range(rows + 1):
            spot = ((i / columns - 0.5) * profile.wide, (j + (0.5 if i % 2 else 0.0)) / rows * profile.long)
            if distance_to(outline, spot) < -(0.35 * across + 3 * MM):
                found.append(spot)
    return found


@dataclass(frozen=True)
class Cut:
    """How a tile broke."""

    thick: float = 14 * MM
    grain: float = 5.5 * MM
    rough: float = 0.06
    spall: Point = (0.0, 0.0)  # millimeters: where the piece lies on the spall's texture
    spalled: bool = False  # split through its thickness, so the back is a break too


@dataclass(frozen=True)
class Mortar:
    """A lump of mortar on a tile's outer face, millimeters."""

    middle: Point
    size: Point
    high: float
    corners: int = 7


def mortar(profile: Profile, lump: Mortar, seed: int, detail: Detail) -> Shape:
    """A crumbling lump, sunk a little into the tile it sticks to."""
    rng = random.Random(seed)
    corners: list[Corner] = []
    for i in range(lump.corners):
        angle, reach = (i + rng.uniform(-0.3, 0.3)) / lump.corners * math.tau, rng.uniform(0.78, 1.05) / 2
        t, s = math.cos(angle) * reach * lump.size[0], math.sin(angle) * reach * lump.size[1]
        corners.append((lump.middle[0] + t, lump.middle[1] + s, "b"))
    step_ = (11 * MM, 26 * MM)[detail.level]
    detail = replace(detail, slack=detail.slack * 1.5, across=step_ * 1.6, along=step_ * 1.6)
    outline = Edge.of(corners, seed, detail, step_ * 0.7, 0.13).points
    shape = Shape()
    limit = min(0.32 * min(lump.size), lump.high * 1.6) * MM

    def noise(p: Point, per_meter: float, salt: int) -> float:
        return noise2(p[0] * per_meter + 11.3, p[1] * per_meter + 71.9, seed * 7 + salt)

    def height(p: Point, inside: float) -> float:
        dome = smooth(-0.2, 1.0, inside / limit)
        return lump.high * MM * dome * (0.68 + 0.5 * noise(p, 17, 1)) + 3.0 * MM * (noise(p, 150, 2) - 0.5)

    def ring(flat: Outline, heights: Sequence[float]) -> list[int]:
        return shape.ring([profile.place(*p, h) for p, h in zip(flat, heights, strict=True)])

    top = inset(outline, [(2 + 3 * noise(p, 90, 3)) * MM for p in outline])
    rim = ring(top, [max(height(p, 2 * MM), 0.8 * MM) for p in top])
    base = ring(outline, [-1.5 * MM] * len(outline))
    region = MORTAR if max(lump.size) > 100 else MORTAR_SMALL
    size = region.size
    shift = (rng.uniform(0.35, 0.65) * size[0], rng.uniform(0.45, 0.55) * size[1])
    middle = (lump.middle[0] * MM, lump.middle[1] * MM)

    def uv(p: Point) -> Point:
        return region.uv(shift[0] + p[0] - middle[0], shift[1] - p[1] + middle[1])

    for i in range(len(outline)):
        j = (i + 1) % len(outline)
        out_i, out_j = (outward_normals(outline)[k] * 5 * MM for k in (i, j))
        uvs = [
            uv((outline[i][0] + out_i.x, outline[i][1] + out_i.y)),
            uv((outline[j][0] + out_j.x, outline[j][1] + out_j.y)),
            uv(top[j]),
            uv(top[i]),
        ]
        shape.quad([base[i], base[j], rim[j], rim[i]], uvs, "mortar")
    inner = []
    (t0, t1), (s0, s1) = ((min(v), max(v)) for v in zip(*top, strict=True))
    for t in np.arange(t0, t1, step_):
        for s in np.arange(s0, s1, step_):
            p = (float(t) + rng.uniform(-0.35, 0.35) * step_, float(s) + rng.uniform(-0.35, 0.35) * step_)
            inside = -distance_to(top, p)
            if inside > 0.4 * step_:
                inner.append((p, profile.place(*p, max(height(p, inside + 2 * MM), 0.8 * MM))))
    shape.cap(rim, top, inner, True, uv, "mortar")
    shape.cap(base, outline, [], False, uv, "mortar under")
    return shape


# --- the pieces ----------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Plan:
    """What sets one piece apart."""

    profile: Profile
    corners: tuple[Corner, ...]
    skin: Skin
    cut: Cut = Cut()
    face_up: bool = True  # whether the weathered face looks up as the piece rests
    lumps: tuple[Mortar, ...] = ()


#: What is left of the mortar at the lap of the tile above: its skin is painted on OUTER[5], the lumps are modelled.
LAP_MORTAR = (
    Mortar((-46, 386), (92, 62), 7.5, 12),
    Mortar((30, 362), (40, 30), 5, 9),
    Mortar((88, 344), (38, 84), 6, 11),
)
HALF, LONG = BARREL_WIDE / 2 / MM, BARREL_LONG / MM
SIDE, REACH = WAVE_WIDE / 2 / MM, WAVE_LONG / MM

PLANS: dict[str, Plan] = {
    "rooftile_chip_01": Plan(
        Barrel(Warp(11)),
        ((-HALF, 60, "b"), (-72, 72, "b"), (-52, 118, "b"), (-84, 158, "b"), (-HALF, 146, "m")),
        Skin(OUTER[5], UNDER[0], BREAKS[0], RIMS[0]),
        Cut(grain=5 * MM, rough=0.09),
    ),
    "rooftile_chip_02": Plan(
        Barrel(Warp(12)),
        ((-44, 58, "b"), (30, 40, "b"), (74, 96, "b"), (12, 142, "b"), (-38, 118, "b")),
        Skin(OUTER[1], UNDER[1], BREAKS[1], RIMS[0]),
        Cut(thick=13 * MM, grain=5 * MM, rough=0.09),
        face_up=False,
    ),
    "rooftile_chip_03": Plan(
        Barrel(Warp(13)),
        ((-20, 300, "b"), (18, 288, "b"), (34, 318, "b"), (2, 336, "b")),
        Skin(OUTER[2], UNDER[0], BREAKS[2], RIMS[0]),
        Cut(thick=9 * MM, grain=4 * MM, rough=0.10, spall=(0, 400), spalled=True),
    ),
    "rooftile_half_01": Plan(  # snapped across
        Barrel(Warp(21)),
        (
            (-HALF, 0, "m"),
            (40, 0, "b"),
            (58, 10, "b"),
            (74, 0, "m"),
            (HALF, 0, "m"),
            (HALF, 178, "b"),
            (52, 236, "b"),
            (-34, 198, "b"),
            (-HALF, 262, "m"),
        ),
        Skin(OUTER[0], UNDER[0], BREAKS[1], RIMS[0]),
        Cut(thick=15 * MM),
    ),
    "rooftile_half_02": Plan(  # split lengthways, lying on its back
        Barrel(Warp(22, sag=5 * MM)),
        ((-HALF, 0, "m"), (-8, 0, "b"), (14, 168, "b"), (-18, 262, "b"), (-2, LONG, "m"), (-HALF, LONG, "m")),
        Skin(OUTER[4], UNDER[1], BREAKS[2], RIMS[1]),
        Cut(thick=14 * MM),
        face_up=False,
    ),
    "rooftile_half_03": Plan(  # the upper end with a corner gone
        Barrel(Warp(23)),
        ((HALF, LONG, "m"), (-52, LONG, "b"), (-96, 368, "b"), (-30, 292, "b"), (18, 196, "b"), (HALF, 148, "m")),
        Skin(OUTER[2], UNDER[0], BREAKS[3], RIMS[1]),
        Cut(thick=14 * MM, rough=0.085),
    ),
    "rooftile_whole_01": Plan(
        Barrel(Warp(31, dent=2.5 * MM, twist=5 * MM)),
        (
            (-HALF, 16, "b"),
            (-108, 0, "m"),
            (12, 0, "b"),
            (34, 12, "b"),
            (58, 0, "m"),
            (HALF, 0, "m"),
            (HALF, 276, "b"),
            (117, 322, "b"),
            (HALF, 356, "m"),
            (HALF, LONG, "m"),
            (-84, LONG, "b"),
            (-HALF, 398, "m"),
        ),
        Skin(OUTER[3], UNDER[0], BREAKS[0], RIMS[0]),
        Cut(thick=14 * MM),
    ),
    "rooftile_whole_02": Plan(
        Barrel(Warp(32, sag=5 * MM, twist=-6 * MM)),
        (
            (-HALF, 0, "m"),
            (72, 0, "b"),
            (HALF, 44, "m"),
            (HALF, LONG, "m"),
            (24, LONG, "b"),
            (2, LONG - 13, "b"),
            (-26, LONG, "m"),
            (-HALF, LONG, "m"),
            (-HALF, 214, "b"),
            (-117, 176, "b"),
            (-HALF, 128, "m"),
        ),
        Skin(OUTER[5], UNDER[1], BREAKS[3], RIMS[1]),
        Cut(thick=15 * MM),
        lumps=LAP_MORTAR,
    ),
    "rooftile_s_01": Plan(
        Wave(Warp(41, dent=1.5 * MM)),
        (
            (-SIDE, 0, "m"),
            (92, 0, "b"),
            (112, 12, "b"),
            (138, 0, "m"),
            (SIDE, 0, "m"),
            (SIDE, 392, "b"),
            (150, REACH, "m"),
            (-SIDE, REACH, "m"),
            (-SIDE, 238, "b"),
            (-SIDE + 9, 214, "b"),
            (-SIDE, 190, "m"),
        ),
        Skin(WAVE, WAVE_UNDER, BREAKS[1], RIMS[1]),
        Cut(thick=13 * MM),
    ),
    "rooftile_s_half_01": Plan(
        Wave(Warp(42)),
        (
            (-SIDE, 0, "m"),
            (104, 0, "b"),
            (70, 92, "b"),
            (88, 176, "b"),
            (-8, 232, "b"),
            (-92, 214, "b"),
            (-SIDE, 286, "m"),
        ),
        Skin(WAVE, WAVE_UNDER, BREAKS[0], RIMS[0], mirrored=True),
        Cut(thick=13 * MM),
    ),
}


def built(plan: Plan, seed: int, detail: Detail) -> Shape:
    if detail.level == 2:  # an S needs no more steps than a barrel
        detail = replace(detail, across=max(detail.across, plan.profile.wide / 3.7))
    piece = tile(plan.profile, plan.corners, plan.skin, seed, detail, plan.cut)
    if detail.level < 2:
        for i, lump in enumerate(plan.lumps):
            piece.join(mortar(plan.profile, lump, seed * 10 + i, detail))
    return piece


@dataclass(frozen=True)
class Nested:
    """One barrel of the stack and how it lies on the one below."""

    plan: Plan
    shift: tuple[float, float, float]  # millimeters
    tilt: tuple[float, float, float]  # degrees

    def pose(self) -> Matrix:
        turn = Matrix.Translation(Vector(self.shift) * MM)
        for angle, axis in zip(self.tilt, "XYZ", strict=True):
            turn = turn @ Matrix.Rotation(math.radians(angle), 4, axis)
        return turn


STACK = (
    Nested(
        Plan(
            Barrel(Warp(51)),
            ((-HALF, 0, "m"), (HALF, 0, "m"), (HALF, LONG, "m"), (-40, LONG, "b"), (-HALF, 372, "m")),
            Skin(OUTER[2], UNDER[1], BREAKS[3], RIMS[0]),
            lumps=(Mortar((4, 40), (150, 84), 27, 8),),
        ),
        (0, 0, 0),
        (0, 0, 0),
    ),
    Nested(
        Plan(
            Barrel(Warp(52)),
            (
                (-HALF, 0, "m"),
                (18, 0, "b"),
                (40, 14, "b"),
                (70, 0, "m"),
                (HALF, 0, "m"),
                (HALF, LONG, "m"),
                (-HALF, LONG, "m"),
            ),
            Skin(OUTER[5], UNDER[0], BREAKS[0], RIMS[1]),
            lumps=(Mortar((-14, 196), (140, 70), 26, 8),),
        ),
        (3, 58, 39),
        (0.8, 0.5, 0.9),
    ),
    Nested(
        Plan(
            Barrel(Warp(53)),
            (
                (-HALF, 190, "b"),
                (-40, 236, "b"),
                (36, 206, "b"),
                (HALF, 262, "m"),
                (HALF, LONG, "m"),
                (-HALF, LONG, "m"),
            ),
            Skin(OUTER[0], UNDER[1], BREAKS[1], RIMS[0]),
        ),
        (-3, 30, 79),
        (1.2, -1.0, -1.3),
    ),
)


def stack(seed: int, detail: Detail) -> Shape:
    """Barrels still one inside the other, held by the mortar between them."""
    if detail.level == 2:
        return far_stack()
    piece = Shape()
    if detail.level == 0:  # much of each barrel is out of sight
        detail = replace(detail, slack=1.3 * MM, across=30 * MM, along=150 * MM)
    for i, nested in enumerate(STACK):
        body = built(nested.plan, seed + i, detail)
        body.move(nested.pose())
        piece.join(body)
    return piece


def far_stack() -> Shape:
    """The stack from a distance: one solid with a step where each barrel ends."""
    shape = Shape()
    arc = [(k / 4 - 0.5) * BARREL_WIDE for k in range(5)]
    starts = [0.0, 0.0, 225 * MM]  # where each barrel begins along itself
    rows: list[tuple[int, float]] = []
    for i, nested in enumerate(STACK):
        behind = (LONG + 28) * MM  # the last one stands for the barrel that reaches out behind it, too
        if i + 1 < len(STACK):
            behind = starts[i + 1] + (STACK[i + 1].shift[1] - nested.shift[1]) * MM
        rows += [(i, starts[i]), (i, behind)]
    rings = []
    for i, s in rows:
        points = [STACK[i].pose() @ STACK[i].plan.profile.place(t, s, 0.0) for t in arc]
        for k in (0, -1):
            points[k].z = 0.0
        rings.append(shape.ring(points))
    for k, ((i, s0), (j, s1)) in enumerate(itertools.pairwise(rows)):
        plan = STACK[i].plan
        region, near, far = plan.skin.outer, rings[k], rings[k + 1]
        for m in range(4):
            corners = [near[m], near[m + 1], far[m + 1], far[m]]
            if i == j:
                spots = [(arc[m], s0), (arc[m + 1], s0), (arc[m + 1], s1), (arc[m], s1)]
                uvs = [region.uv(region.size[0] / 2 + plan.profile.across(*p), region.size[1] - p[1]) for p in spots]
                shape.quad(corners, uvs, "outer")
            else:
                strip = BREAKS[1]
                uvs = [
                    strip.uv(arc[n] - arc[0], down) for n, down in ((m, 14 * MM), (m + 1, 14 * MM), (m + 1, 0), (m, 0))
                ]
                shape.quad(corners, uvs, "break")
        corners = [near[4], near[0], far[0], far[4]]
        shape.quad(corners, [UNDER[1].uv(x, y * 0.1) for x, y in ((0.2, k), (0, k), (0, k + 1), (0.2, k + 1))], "under")
    dark = OUTER[0]  # its sooty lower end stands for the hollow under the barrels
    for ring, order in ((rings[0], (0, 4, 3, 2, 1)), (rings[-1], (0, 1, 2, 3, 4))):
        for a, b in itertools.pairwise(order[1:]):
            corners = [ring[order[0]], ring[a], ring[b]]
            uvs = [dark.uv(0.13 + shape.points[c].x, 0.42 - shape.points[c].z) for c in corners]
            shape.triangle(corners, uvs, "rim")
    return shape


def resting(shape: Shape, face_up: bool) -> Matrix:
    """Turns a piece into the lowest pose in which it stays put, with its outer face mostly up or mostly down."""
    mesh = bmesh.new()
    for p in shape.points:
        mesh.verts.new(p)
    hull = bmesh.ops.convex_hull(mesh, input=mesh.verts)["geom"]
    middle, weight, facing = Vector(), 0.0, Vector()
    for face, group in zip(shape.faces, shape.groups, strict=True):
        a, b, c = (shape.points[i] for i in face)
        normal = (b - a).cross(c - a)
        middle += (a + b + c) / 3 * normal.length
        weight += normal.length
        facing += normal if group == "outer" else Vector()
    middle /= weight
    best, down = math.inf, Vector((0, 0, -1))
    for face in hull:
        if not isinstance(face, bmesh.types.BMFace):
            continue
        a, b, c = (v.co for v in face.verts)
        normal = (b - a).cross(c - a).normalized()
        if normal.dot(a - middle) < 0:
            normal, b, c = -normal, c, b
        high = normal.dot(a - middle)
        foot = middle + normal * high
        held = all((q - p).cross(foot - p).dot(normal) >= -1e-9 for p, q in ((a, b), (b, c), (c, a)))
        if held and (facing.dot(-normal) > 0) == face_up and high < best:
            best, down = high, normal.copy()
    mesh.free()
    return down.rotation_difference(Vector((0, 0, -1))).to_matrix().to_4x4()


# --- export --------------------------------------------------------------------------------------------------


def to_object(shape: Shape, name: str, origin: Vector, material: bpy.types.Material) -> None:
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata([p - origin for p in shape.points], [], shape.faces)
    mesh.materials.append(material)
    mesh.uv_layers.new(name="UVMap").uv.foreach_set("vector", np.array(shape.uvs, np.float32).ravel())
    mesh.shade_smooth()
    mesh.set_sharp_from_angle(angle=math.radians(40))
    sides: dict[tuple[int, int], set[str]] = {}
    for face, group in zip(shape.faces, shape.groups, strict=True):
        for a, b in itertools.pairwise((*face, face[0])):
            sides.setdefault((min(a, b), max(a, b)), set()).add(group)
    for edge in mesh.edges:
        a, b = edge.vertices
        groups = sides[min(a, b), max(a, b)]
        if len(groups) > 1:
            edge.use_edge_sharp = True
        elif groups <= {"outer", "under"}:  # the bend itself is smooth, however few triangles carry it
            edge.use_edge_sharp = False
    mask = mesh.color_attributes.new("Color", "FLOAT_COLOR", "CORNER")
    # White on the clay, black on mortar: the engine multiplies it by each instance's colour.
    clay = np.repeat([0.0 if group.startswith("mortar") else 1.0 for group in shape.groups], 3)
    colors = np.ones((len(clay), 4), np.float32)
    colors[:, :3] = clay[:, None]
    mask.data.foreach_set("color", colors.ravel())
    mesh.color_attributes.active_color = mask
    mesh.color_attributes.render_color_index = 0
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, mesh))


def build_pieces(out: Path, seed: int) -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    material = bpy.data.materials.new(SET)
    material.roughness = 0.9
    builders: dict[str, tuple[Callable[[Detail], Shape], bool]] = {}
    for index, (name, plan) in enumerate(PLANS.items()):
        builders[name] = (lambda detail, p=plan, s=seed * 100 + index: built(p, s, detail)), plan.face_up
    builders["rooftile_stack_01"] = (lambda detail: stack(seed * 100 + 50, detail)), True
    for name, (build, face_up) in builders.items():
        shapes = [build(detail) for detail in DETAILS]
        pose = resting(shapes[0], face_up)
        for shape in shapes:
            shape.move(pose)
        low, high = shapes[0].bounds()
        for shape, suffix in zip(shapes, ("", "_mid", "_far"), strict=True):
            to_object(shape, name + suffix, (low + high) / 2, material)
        size = " x ".join(f"{v:.3f}" for v in high - low)
        print(f"{name}: {size} m, triangles {[len(shape.faces) for shape in shapes]}")
    bpy.ops.export_scene.gltf(
        filepath=str(out / f"{SET}.glb"),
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
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=OUT)
    parser.add_argument("--seed", type=int, default=5)
    parser.add_argument("--skip-textures", action="store_true", help="only rebuild the meshes")
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    if not options.skip_textures:
        paint_atlas(options.out)
    build_pieces(options.out, options.seed)


if __name__ == "__main__":
    main()
