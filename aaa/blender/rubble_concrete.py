"""Builds broken concrete: chips, chunks and slabs with bent rebar, and US concrete block, with one atlas.

    /root/tools/bpyenv/bin/python blender/rubble_concrete.py [--out game/addons/aaa_rubble/pieces] [--cache DIR]
        [--seed 7] [--pillow PYTHON]

A piece is a solid given by distance: cast planes and cavities, cut by breaks. A break is a plane (or the ragged rim of
a slab) pushed in and out by the height map of the atlas tile it shows, so the steps and stones of the mesh are the ones
in the texture, plus broader noise. The solid is meshed on a grid with marching tetrahedra, which always closes, and
then reduced to its triangle budget by an edge collapse that knows the material borders.

Every surface in the atlas is a tile that repeats without a seam. Triangles that cross a tile's border are cut there.
Tiles are composed from Poly Haven scans (CC0) at real scale; the gravel is pebbles lifted out of one of them. All work
is in millimeters with the piece at rest (Z up); the export turns that into meters with Y up. Vertex colour is white on
cast faces, which the game paints, and black on breaks, block, mortar and steel.
"""

from __future__ import annotations

import argparse
import math
import random
import subprocess
import sys
import zlib
from collections import defaultdict
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bpy  # isort: skip  (loads mathutils)
import numpy as np
from mathutils import Matrix, Vector
from rubble_brick import DENSITY, Layers, Scan, Solid, corner_normals, grid_box, ramp, reduced, to_srgb
from rubble_stucco import broken_outline, crosses, simplify

SET = "concrete"
ATLAS = 2048
GUTTER = 16  # pixels of the tile's own continuation painted round it
ALBEDO_RANGE = (0.046, 0.80)  # inside 0.04 to 0.85, for what JPEG adds

Array = np.ndarray
Point = Sequence[float]


# --- the atlas -----------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Tile:
    """A tile of the atlas: its place and size in pixels (from the top left) and its scale."""

    x: int
    y: int
    width: int
    height: int
    per_meter: float

    @property
    def size(self) -> tuple[float, float]:
        """In millimeters."""
        return self.width / self.per_meter * 1000, self.height / self.per_meter * 1000


CAST = Tile(16, 16, 1232, 720, 1450.0)
BREAK = Tile(16, 768, 1232, 688, 1600.0)
BOARDS = Tile(16, 1488, 1232, 544, 1185.0)
BLOCK = Tile(1280, 16, 752, 608, 1600.0)
BLOCK_BREAK = Tile(1280, 656, 752, 400, 1600.0)
RUBBED = Tile(1280, 1088, 752, 512, 1600.0)  # a finer break, for corners knocked off and small spalls
MORTAR = Tile(1280, 1632, 752, 240, 1600.0)
STEEL = Tile(1280, 1904, 752, 64, 1500.0)

# Pebbles in rock_embedded_concrete: middle x, y, half axes, and the long axis's angle (degrees, y down), 4k pixels.
PEBBLES = [
    (2661, 116, 44, 35, 107), (1164, 112, 44, 39, 174), (1674, 119, 66, 46, 179), (456, 124, 46, 37, 42),
    (2524, 127, 54, 36, 176), (1030, 139, 52, 35, 36), (2866, 170, 54, 38, 108), (124, 202, 65, 37, 116),
    (2360, 180, 57, 38, 20), (3940, 178, 54, 36, 6), (3662, 187, 63, 36, 21), (233, 209, 46, 34, 89),
    (1487, 208, 46, 43, 82), (1098, 234, 58, 34, 117), (627, 220, 56, 35, 175), (1655, 231, 69, 41, 15),
    (2486, 239, 65, 42, 156), (493, 249, 50, 39, 105), (1841, 278, 74, 44, 79), (1972, 307, 75, 50, 85),
    (1283, 282, 58, 34, 149), (2352, 316, 63, 42, 132), (2839, 313, 61, 43, 164), (954, 332, 48, 37, 42),
    (1654, 335, 54, 40, 17), (2547, 357, 55, 44, 125), (433, 371, 66, 46, 62), (2679, 376, 83, 44, 135),
    (3174, 355, 53, 40, 11), (846, 359, 55, 41, 12), (3851, 394, 51, 43, 161), (2945, 401, 60, 40, 154),
    (1066, 417, 60, 39, 139), (1603, 423, 51, 39, 62), (3625, 423, 67, 46, 168), (3338, 436, 68, 53, 4),
    (305, 430, 53, 39, 106), (1889, 431, 50, 40, 73), (631, 463, 74, 43, 123), (2308, 454, 59, 47, 0),
]  # fmt: skip
PEBBLE_PIXELS = 2048  # per meter in that scan


def smoothed(plane: Array, sigma: float) -> Array:
    """Gaussian blur of a tile that wraps round; ``sigma`` in pixels."""
    fy, fx = np.fft.fftfreq(plane.shape[0])[:, None], np.fft.rfftfreq(plane.shape[1])[None]
    kernel = np.exp(-2 * (math.pi * sigma) ** 2 * (fx * fx + fy * fy))
    return np.fft.irfft2(np.fft.rfft2(plane) * kernel, s=plane.shape).astype(np.float32)


class Painter:
    """Paints tiles from scans, noise and pebbles."""

    def __init__(self, cache: Path, seed: int) -> None:
        self.cache = cache
        self.rng = np.random.default_rng(seed)
        self.pebbles = self._pebbles()

    def _pebbles(self) -> list[Array]:
        """The colour of each pebble, turned so its long axis lies along x, 64 pixels square."""
        scan = Scan("rock_embedded_concrete", self.cache)
        out = []
        v, u = (np.mgrid[0:64, 0:64] + 0.5) / 32 - 1
        for x, y, a, b, degrees in PEBBLES:
            box = scan.crop(x - 100, y - 100, 200, 200, (200, 200)).albedo
            c, s = math.cos(math.radians(degrees)), math.sin(math.radians(degrees))
            px, py = u * a * 0.9, v * b * 0.9
            ix, iy = (100 + px * c - py * s).astype(int), (100 + px * s + py * c).astype(int)
            out.append(box[np.clip(iy, 0, 199), np.clip(ix, 0, 199)])
        return out

    def clouds(self, tile: Tile, cell: float) -> Array:
        """Smooth noise that wraps, mean 0 and deviation 1; ``cell`` is the size of its features in millimeters."""
        plane = smoothed(self.rng.standard_normal((tile.height, tile.width)), cell * tile.per_meter / 1000 / 2.5)
        return (plane - plane.mean()) / plane.std()

    def facets(self, tile: Tile, cell: float) -> Array:
        """Dents that meet in sharp ridges, 0 on the ridges to about -1: how a brittle break leaves its paste."""
        width, height = tile.size
        count = int(width * height / cell**2)
        seeds = self.rng.uniform(0, 1, (count, 2)) * (width, height)
        y, x = np.mgrid[0 : tile.height, 0 : tile.width].astype(np.float32) * 1000 / tile.per_meter
        x, y = x + self.clouds(tile, cell * 0.4) * cell * 0.10, y + self.clouds(tile, cell * 0.4) * cell * 0.10
        best = np.full(x.shape, np.inf, np.float32)
        for (sx, sy), tall in zip(seeds, self.rng.uniform(0.6, 1.5, count), strict=True):
            dx = (x - sx + width / 2) % width - width / 2
            dy = (y - sy + height / 2) % height - height / 2
            best = np.minimum(best, (dx * dx + dy * dy) * tall)
        return np.minimum(best / (0.55 * cell**2), 1.2) - 1

    def scanned(self, scan: Scan, meters: float, tile: Tile, left: float, top: float, overlap: float = 0.04) -> Layers:
        """A crop of a scan from the point (left, top) in meters at true scale, its borders blended so that it repeats.

        Heights come out in millimeters."""
        across = scan.colour.shape[0] / meters
        margin = round(overlap * tile.per_meter)
        rows, cols = tile.height + margin, tile.width + margin
        layers = scan.crop(
            left * across, top * across, cols / tile.per_meter * across, rows / tile.per_meter * across, (rows, cols)
        )
        layers.height *= DENSITY / tile.per_meter
        parts = []
        for part in vars(layers).values():
            for axis, size in ((0, tile.height), (1, tile.width)):
                part = np.moveaxis(part, axis, 0)
                weight = ramp(np.linspace(0, 1, margin), 0, 1).reshape(-1, *[1] * (part.ndim - 1))
                whole = part[:size].copy()
                whole[:margin] = part[size : size + margin] * (1 - weight) + part[:margin] * weight
                part = np.moveaxis(whole, 0, axis)
            parts.append(part.astype(np.float32))
        return Layers(*parts)

    def gravel(
        self, tile: Tile, layers: Layers, share: float, sizes: tuple[float, float], bury: float, uneven: float = 0
    ) -> Array:
        """Sets stones into a break over about ``share`` of it and returns their relief in millimeters.

        A crack runs round most stones: they stand proud, or leave a smooth socket on this side. Some are split.
        ``bury`` is how much of a stone's colour is lost under paste and dust. With ``uneven`` there are patches of
        that many millimeters where the crack ran on through paste and stones alike and left them nearly flush."""
        rng = self.rng
        proud = ramp(self.clouds(tile, uneven), -0.9, 0.8) if uneven else np.ones((tile.height, tile.width), np.float32)
        relief = np.zeros((tile.height, tile.width), np.float32)
        taken = np.zeros((tile.height, tile.width), bool)
        scale = tile.per_meter / 1000
        film = ramp(self.clouds(tile, 5.0) + 0.7 * self.clouds(tile, 1.5), -0.9, 1.6)
        goal = share * taken.size
        diameters: list[float] = []
        while sum(d * d * 0.6 for d in diameters) * scale**2 < goal:
            # Few large stones and many small ones, as concrete is graded.
            diameters.append(sizes[0] * (sizes[1] / sizes[0]) ** (rng.random() ** 1.5))
        for diameter in sorted(diameters, reverse=True):
            for _ in range(12):
                a = diameter / 2 * scale
                b = a * rng.uniform(0.62, 0.95)
                reach = int(a * 1.35) + 2
                cx, cy = int(rng.integers(tile.width)), int(rng.integers(tile.height))
                dy, dx = np.mgrid[-reach : reach + 1, -reach : reach + 1].astype(np.float32)
                rows = (cy + np.arange(-reach, reach + 1)) % tile.height
                cols = (cx + np.arange(-reach, reach + 1)) % tile.width
                here = np.ix_(rows, cols)
                turn = rng.uniform(0, math.tau)
                u = (dx * math.cos(turn) + dy * math.sin(turn)) / a
                v = (-dx * math.sin(turn) + dy * math.cos(turn)) / b
                angle = np.arctan2(v, u)
                lumpy = 1 + sum(
                    rng.uniform(0, 0.10) * np.cos(k * angle + rng.uniform(0, math.tau)) for k in (2, 3, 4, 5)
                )
                r = np.hypot(u, v) / lumpy
                inside = r < 1.05
                if (taken[here] & inside).any():
                    continue
                taken[here] |= r < 1.15
                edge = ramp(r, 1.02, 0.94)
                kind = rng.random()
                tilt = (u * rng.uniform(-1, 1) + v * rng.uniform(-1, 1)) * diameter * 0.05
                dome = np.sqrt(np.clip(1 - np.minimum(r, 1) ** 2, 0, 1)) * diameter
                pebble = self.pebbles[int(rng.integers(len(self.pebbles)))]
                iu = np.clip(((u / lumpy + 1) * 32).astype(int), 0, 63)
                iv = np.clip(((v / lumpy + 1) * 32).astype(int), 0, 63)
                skin = pebble[iv, iu]
                light = skin @ np.float32([0.2126, 0.7152, 0.0722])
                skin = light[..., None] * 0.62 + skin * 0.38  # river stone, but not a garden path
                skin = skin * (float(rng.uniform(0.20, 0.42)) / max(float(light.mean()), 0.02))
                cover = bury * (0.35 + 0.65 * film[here])
                if kind < 0.42:  # proud
                    lift = dome * rng.uniform(0.16, 0.36) + tilt
                elif kind < 0.72:  # a socket
                    lift = -dome * rng.uniform(0.14, 0.30) + tilt * 0.5
                    cover = np.full_like(cover, 0.94)
                else:  # split
                    lift = tilt + diameter * rng.uniform(-0.02, 0.05)
                    skin, cover = skin * 1.12, cover * 0.55
                relief[here] += np.where(r < 1.1, lift * edge, 0) * (0.18 + 0.82 * proud[cy, cx])
                mask = (edge * (1 - cover))[..., None]
                layers.albedo[here] = layers.albedo[here] * (1 - mask) + skin * mask
                calm = (0.75 * edge)[..., None]  # a stone, and the print of one, are smoother than the paste
                layers.slope[here] = layers.slope[here] * (1 - calm)
                ring = np.exp(-(((r - 1.03) / 0.07) ** 2)) * (0.55 if kind < 0.72 else 0.2)
                layers.albedo[here] *= (1 - 0.30 * ring)[..., None]
                layers.occlusion[here] *= 1 - 0.55 * ring
                layers.rough[here] = layers.rough[here] * (1 - 0.14 * edge * (1 - cover))
                break
        return relief

    def paste(self, tile: Tile, rough: Scan, at: tuple[float, float], colour: Point, contrast: float) -> Layers:
        """The scanned break of cement paste, evened out and brought to ``colour`` (linear)."""
        layers = self.scanned(rough, 1.23, tile, *at)
        light = layers.albedo @ np.float32([0.2126, 0.7152, 0.0722])
        light = light / smoothed(light, 60)
        hue = layers.albedo / np.maximum(layers.albedo.mean(axis=2, keepdims=True), 0.01)
        hue = 1 + (hue / hue.mean(axis=(0, 1)) - 1) * 0.5
        layers.slope *= 0.7
        layers.albedo = np.clip(light, 0.25, 1.7)[..., None] ** contrast * hue * np.float32(colour)
        return layers

    def finish(self, tile: Tile, layers: Layers, relief: Array, lost: float = 14.0, keep: float = 0.3) -> None:
        """Adds ``relief`` (mm) to the slopes, less most of what is broad enough (``lost`` mm) for the mesh to carry."""
        sigma = lost * tile.per_meter / 1000 / 2.5
        fine = relief - (1 - keep) * smoothed(relief, sigma)
        step = tile.per_meter / 1000 / 2
        across = (np.roll(fine, -1, 1) - np.roll(fine, 1, 1)) * step
        down = (np.roll(fine, -1, 0) - np.roll(fine, 1, 0)) * step
        layers.slope = layers.slope + np.stack([-across, down], axis=-1).astype(np.float32)
        hollow = np.clip((smoothed(relief, 3.0 * tile.per_meter / 1000) - relief) / 2.2, 0, 1)
        layers.occlusion = np.clip(layers.occlusion * (1 - 0.45 * hollow), 0, 1)
        layers.albedo = layers.albedo * (1 - 0.16 * hollow)[..., None]
        layers.height = smoothed(relief, 1.6 * tile.per_meter / 1000)

    def pores(self, tile: Tile, layers: Layers, size: float, share: float, deep: float) -> Array:
        """Small holes, ``size`` mm across, over ``share`` of the surface."""
        noise = self.clouds(tile, size)
        limit = float(np.quantile(noise, 1 - share))
        hole = ramp(noise, limit, limit + 0.7)
        layers.albedo = layers.albedo * (1 - 0.42 * hole)[..., None]
        layers.occlusion = layers.occlusion * (1 - 0.5 * hole)
        return -hole * deep

    def paint(self) -> dict[Tile, Layers]:
        rough = Scan("rough_concrete", self.cache)
        tiles = {}

        grey = (0.445, 0.425, 0.390)
        layers = self.paste(BREAK, rough, (0.10, 0.05), grey, 0.75)
        relief = (
            7.0 * self.facets(BREAK, 62) + 4.0 * self.facets(BREAK, 27)
            + 2.4 * self.clouds(BREAK, 30) + 0.8 * self.clouds(BREAK, 9)
        )  # fmt: skip
        relief += self.gravel(BREAK, layers, 0.30, (5.0, 25.0), 0.66, uneven=70)
        relief += self.pores(BREAK, layers, 2.2, 0.02, 0.8)
        layers.albedo *= (1 + 0.045 * self.clouds(BREAK, 110) + 0.035 * self.clouds(BREAK, 25))[..., None]
        self.finish(BREAK, layers, relief)
        tiles[BREAK] = layers

        layers = self.paste(RUBBED, rough, (0.35, 0.62), (0.475, 0.455, 0.420), 0.75)
        relief = 3.5 * self.facets(RUBBED, 40) + 2.0 * self.facets(RUBBED, 17) + 1.3 * self.clouds(RUBBED, 16)
        relief += self.gravel(RUBBED, layers, 0.24, (4.0, 14.0), 0.72)
        self.finish(RUBBED, layers, relief)
        tiles[RUBBED] = layers

        layers = self.paste(MORTAR, rough, (0.60, 0.05), (0.415, 0.395, 0.355), 0.6)
        layers.slope *= 0.8
        relief = 0.7 * self.clouds(MORTAR, 12) + 1.2 * self.facets(MORTAR, 14)
        self.finish(MORTAR, layers, relief)
        tiles[MORTAR] = layers
        del rough

        gravel = Scan("gravel_embedded_concrete", self.cache)
        for tile, grit, at, tone, contrast, slope in (
            (BLOCK, 1.1, (0.15, 0.20), 0.300, 0.36, 0.75),  # shrunk: a block's grit is half the size of that gravel
            (BLOCK_BREAK, 1.3, (0.65, 0.75), 0.345, 0.45, 1.25),
        ):
            layers = self.scanned(gravel, grit, tile, *at)
            light = layers.albedo @ np.float32([0.2126, 0.7152, 0.0722])
            light = np.clip(light / smoothed(light, 50), 0.2, 2.2) ** contrast
            hue = 1 + (layers.albedo / np.maximum(layers.albedo.mean(axis=2, keepdims=True), 0.01) - 1) * 0.30
            stain = 1 + 0.05 * self.clouds(tile, 90) + 0.03 * self.clouds(tile, 20)
            layers.albedo = hue * (light / light.mean() * stain)[..., None] * tone * np.float32([1.01, 1.0, 0.965])
            layers.slope *= slope
            relief = self.pores(tile, layers, 2.6, 0.075 if tile == BLOCK else 0.05, 1.3)
            if tile == BLOCK_BREAK:
                relief += 2.6 * self.facets(tile, 26) + 1.5 * self.facets(tile, 11) + 0.8 * self.clouds(tile, 8)
                relief += self.gravel(tile, layers, 0.16, (3.5, 9.0), 0.62)
            else:
                relief += 0.25 * self.clouds(tile, 14)
            self.finish(tile, layers, relief)
            tiles[tile] = layers
        del gravel

        wall = Scan("concrete_wall_009", self.cache)
        for x, y in ((676, 1486), (2042, 1486), (3412, 1486), (676, 2506), (2042, 2506), (3412, 2506)):
            _heal(wall, x, y, 58, 260)  # the plugs of the form ties would come round every 85 cm
        layers = self.scanned(wall, 1.805, CAST, 0.12, 0.612, 0.05)
        light = layers.albedo @ np.float32([0.2126, 0.7152, 0.0722])
        light = light / (0.75 * smoothed(light, 120) + 0.25 * light.mean())
        tone = 0.56 * light**1.3 * (1 + 0.05 * self.clouds(CAST, 130) + 0.03 * self.clouds(CAST, 35))
        layers.albedo = np.repeat(tone[..., None], 3, axis=2).astype(np.float32)
        relief = 0.25 * self.clouds(CAST, 45)
        self.finish(CAST, layers, relief, keep=1.0)
        layers.rough = np.clip(layers.rough, 0.80, 0.95)
        tiles[CAST] = layers
        del wall

        forms = Scan("concrete_layers_02", self.cache)
        layers = self.scanned(forms, 2.0, BOARDS, 0.30, 0.90, 0.05)
        light = layers.albedo @ np.float32([0.2126, 0.7152, 0.0722])
        light = light / (0.6 * smoothed(light, 110) + 0.4 * light.mean())
        layers.albedo = np.repeat((0.52 * light**1.05)[..., None], 3, axis=2).astype(np.float32)
        layers.slope *= 1.4
        self.finish(BOARDS, layers, np.zeros_like(light), keep=1.0)
        layers.rough = np.clip(layers.rough, 0.82, 0.95)
        tiles[BOARDS] = layers
        tiles[STEEL] = self.steel()
        return tiles

    def steel(self) -> Layers:
        """Deformed bar unrolled: slanting ribs every 9 mm, two ribs along it, and loose rust."""
        tile = STEEL
        y, x = np.mgrid[0 : tile.height, 0 : tile.width].astype(np.float32)
        along, round_ = x / tile.width, y / tile.height
        ribs = round(tile.width / tile.per_meter * 1000 / 9.0)
        slant = np.abs((round_ * 2) % 1 - 0.5) * 0.6
        wave = np.abs((along * ribs + slant) % 1 - 0.5)
        crescent = np.sin(np.pi * ((round_ * 2) % 1)) ** 0.5
        rib = ramp(wave, 0.17, 0.08) * crescent
        spine = ramp(np.abs((round_ * 2 + 0.5) % 1 - 0.5), 0.10, 0.05)
        relief = np.maximum(rib, spine) * 0.75 + 0.10 * self.clouds(tile, 2.0) + 0.12 * self.clouds(tile, 5.0)
        dark, bright = np.float32([0.090, 0.060, 0.048]), np.float32([0.185, 0.090, 0.050])
        orange = ramp(self.clouds(tile, 9.0) + 0.7 * self.clouds(tile, 2.5) + 0.6 * np.maximum(rib, spine), -0.6, 2.0)
        albedo = dark + (bright - dark) * orange[..., None]
        lime = ramp(self.clouds(tile, 12.0) + 0.8 * self.clouds(tile, 2.0) - rib, 1.5, 3.0) * 0.6
        lime[:, 70:130] = 0  # where the ends of the bars are cut from
        albedo = albedo * (1 - lime[..., None]) + np.float32([0.40, 0.37, 0.33]) * lime[..., None]
        shape = (tile.height, tile.width)
        layers = Layers(
            albedo.astype(np.float32),
            np.zeros((*shape, 2), np.float32),
            np.ones(shape, np.float32),
            np.full(shape, 0.88, np.float32),
            np.zeros(shape, np.float32),
        )
        self.finish(tile, layers, relief, keep=1.0)
        return layers


def _heal(scan: Scan, x: int, y: int, radius: int, shift: int) -> None:
    """Covers a round spot of a scan with the surface ``shift`` pixels to its right."""
    for layer in (scan.colour, scan.normal, scan.arm, scan.relief):
        dy, dx = np.mgrid[-radius : radius + 1, -radius : radius + 1]
        weight = ramp(np.hypot(dx, dy), radius, radius * 0.7)[..., None]
        here = (slice(y - radius, y + radius + 1), slice(x - radius, x + radius + 1))
        there = (here[0], slice(x + shift - radius, x + shift + radius + 1))
        layer[here] = (layer[here] * (1 - weight) + layer[there] * weight + 0.5).astype(np.uint8)


# bpy's own JPEGs halve the colour channels, which are directions in a normal map. Pillow need not.
_WRITER = """
import sys
from PIL import Image
path, size, quality = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
Image.frombytes("RGB", (size, size), sys.stdin.buffer.read()).save(path, quality=quality, subsampling=0, optimize=True)
"""


def save_atlas(tiles: dict[Tile, Layers], folder: Path, python: Path) -> None:
    """Writes the three textures; ``python`` is an interpreter that has Pillow."""
    albedo = np.full((ATLAS, ATLAS, 3), 0.35, np.float32)
    slope = np.zeros((ATLAS, ATLAS, 2), np.float32)
    orm = np.full((ATLAS, ATLAS, 3), (1.0, 0.9, 0.0), np.float32)
    for tile, layers in tiles.items():
        rows = np.arange(-GUTTER, tile.height + GUTTER) % tile.height
        cols = np.arange(-GUTTER, tile.width + GUTTER) % tile.width
        cell = (
            slice(tile.y - GUTTER, tile.y + tile.height + GUTTER),
            slice(tile.x - GUTTER, tile.x + tile.width + GUTTER),
        )
        albedo[cell] = layers.albedo[rows][:, cols]
        slope[cell] = layers.slope[rows][:, cols]
        orm[cell] = np.stack([layers.occlusion, layers.rough, np.zeros_like(layers.rough)], -1)[rows][:, cols]
    slope /= np.maximum(np.linalg.norm(slope, axis=2, keepdims=True) / 1.8, 1)
    normal = np.dstack([slope, np.ones((ATLAS, ATLAS), np.float32)])
    normal /= np.linalg.norm(normal, axis=2, keepdims=True)
    colour = to_srgb(np.clip(albedo, *ALBEDO_RANGE))
    for name, pixels, quality in (("albedo", colour, 93), ("normal", normal * 0.5 + 0.5, 88), ("orm", orm, 80)):
        stored = (np.clip(pixels, 0, 1) * 255 + 0.5).astype(np.uint8).tobytes()
        path = folder / f"{SET}_{name}.jpg"
        subprocess.run([python, "-c", _WRITER, path, str(ATLAS), str(quality)], input=stored, check=True)


# --- surfaces ------------------------------------------------------------------------------------------------


Part = Callable[[Array, Array, Array], tuple[Array, Array]]  # x, y, z to the distance (negative inside) and the tag


def lumps(x: Array, y: Array, z: Array, size: float, seed: int) -> Array:
    """Smooth noise in space, about -1 to 1, with features of ``size`` millimeters."""
    table = np.random.default_rng(seed).uniform(-1.15, 1.15, (32, 32, 32)).astype(np.float32)
    cells, weights = [], []
    for value in (x, y, z):
        scaled = value / size + 1000
        cell = np.floor(scaled)
        t = scaled - cell
        cells.append(cell.astype(np.int32) & 31)
        weights.append((t * t * (3 - 2 * t)).astype(np.float32))
    (i, j, k), (u, v, w) = cells, weights

    def line(di: int, dj: int) -> Array:
        a, b = (table[(i + di) & 31, (j + dj) & 31, (k + dk) & 31] for dk in (0, 1))
        return a + (b - a) * w

    low = line(0, 0) + (line(0, 1) - line(0, 0)) * v
    return low + (line(1, 0) + (line(1, 1) - line(1, 0)) * v - low) * u


@dataclass
class Surface:
    """What a tag shows: a tile, laid in the plane of ``normal`` (``across`` is the texture's u).

    Without a normal every triangle takes the axis nearest to it."""

    tile: Tile
    shift: tuple[float, float]
    normal: Array | None = None
    across: Array | None = None
    finish: bool = False

    def facing(self, points: Array) -> Array:
        return np.broadcast_to(self.normal, points.shape)

    def chart(self, points: Array) -> Array:
        """Millimeters across and down in the endless repeat of the tile."""
        upward = np.cross(self.normal, self.across)
        return np.stack([points @ self.across, -(points @ upward)], axis=-1) + self.shift


class Rim(Surface):
    """The broken edge all round a slab: across is the way along the outline, stretched to whole repeats."""

    def __init__(self, tile: Tile, shift: float, outline: Sequence[Point]) -> None:
        super().__init__(tile, (0.0, shift))
        self.ring = np.array(outline, np.float32)
        ahead = np.roll(self.ring, -1, 0) - self.ring
        self.lengths = np.hypot(*ahead.T)
        self.starts = np.concatenate([[0], np.cumsum(self.lengths)[:-1]])
        self.length = float(self.lengths.sum())
        self.stretch = max(round(self.length / tile.size[0]), 1) * tile.size[0] / self.length

    def nearest(self, x: Array, y: Array) -> tuple[Array, Array, Array]:
        """Signed distance to the outline (negative inside), the way along it, and which side of it is nearest."""
        a, b = self.ring, np.roll(self.ring, -1, 0)
        best = np.full(x.shape, np.inf, np.float32)
        along, side = np.zeros(x.shape, np.float32), np.zeros(x.shape, np.int32)
        inside = np.zeros(x.shape, bool)
        for k, ((ax, ay), (bx, by)) in enumerate(zip(a, b, strict=True)):
            ex, ey = bx - ax, by - ay
            t = np.clip(((x - ax) * ex + (y - ay) * ey) / max(ex * ex + ey * ey, 1e-9), 0, 1)
            gap = np.hypot(x - ax - ex * t, y - ay - ey * t)
            closer = gap < best
            best = np.where(closer, gap, best)
            along = np.where(closer, self.starts[k] + t * self.lengths[k], along)
            side = np.where(closer, k, side)
            if ay != by:
                inside ^= ((ay > y) != (by > y)) & (x < (y - ay) / (by - ay) * ex + ax)
        return np.where(inside, -best, best), along, side

    def place(self, along: Array, side: Array) -> tuple[Array, Array]:
        """The point of the outline that far along it."""
        t = ((along - self.starts[side]) / self.lengths[side])[..., None]
        spot = self.ring[side] * (1 - t) + np.roll(self.ring, -1, 0)[side] * t
        return spot[..., 0].astype(np.float32), spot[..., 1].astype(np.float32)

    def facing(self, points: Array) -> Array:
        _, _, side = self.nearest(points[:, 0], points[:, 1])
        ahead = np.roll(self.ring, -1, 0) - self.ring
        out = np.stack([ahead[:, 1], -ahead[:, 0], np.zeros(len(ahead))], axis=1)
        return (out / np.linalg.norm(out, axis=1, keepdims=True))[side]

    def chart(self, points: Array) -> Array:
        shape = points.shape[:-1]
        flat = points.reshape(-1, 3)
        _, along, _ = self.nearest(flat[:, 0], flat[:, 1])
        return np.stack([along * self.stretch, self.shift[1] - flat[:, 2]], axis=-1).reshape(*shape, 2)


def unit(vector: Point) -> Array:
    out = np.array(vector, float)
    return out / np.linalg.norm(out)


class Carver:
    """Makes the parts of one piece's solid and keeps the list of what their surfaces show."""

    def __init__(self, reliefs: dict[Tile, Array], seed: int) -> None:
        self.reliefs = reliefs
        self.rng = random.Random(seed)
        self.surfaces: list[Surface] = []

    def tag(self, surface: Surface) -> int:
        self.surfaces.append(surface)
        return len(self.surfaces) - 1

    def anywhere(self, tile: Tile) -> tuple[float, float]:
        width, height = tile.size
        return self.rng.uniform(0, width), self.rng.uniform(0, height)

    def seed(self) -> int:
        return self.rng.randrange(1 << 30)

    def relief(self, tile: Tile, across: Array, down: Array) -> Array:
        plane = self.reliefs[tile]
        x, y = across * tile.per_meter / 1000 - 0.5, down * tile.per_meter / 1000 - 0.5
        x0, y0 = np.floor(x).astype(np.int32), np.floor(y).astype(np.int32)
        u, v = x - x0, y - y0
        x1, y1 = (x0 + 1) % tile.width, (y0 + 1) % tile.height
        x0, y0 = x0 % tile.width, y0 % tile.height
        upper = plane[y0, x0] * (1 - u) + plane[y0, x1] * u
        return upper * (1 - v) + (plane[y1, x0] * (1 - u) + plane[y1, x1] * u) * v

    def cast(self, normal: Point, offset: float, tile: Tile = CAST, across: Point | None = None) -> Part:
        """A flat formed face at ``offset`` from the origin, with a hint of unevenness."""
        n = unit(normal)
        u = unit(np.cross((0, 0, 1), n) if across is None else across)
        tag, seed = self.tag(Surface(tile, self.anywhere(tile), n, u, True)), self.seed()

        def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
            d = x * n[0] + y * n[1] + z * n[2] - offset - 0.8 * lumps(x, y, z, 90, seed)
            return d, np.full(d.shape, tag, np.int16)

        return part

    def cracked(
        self, normal: Point, offset: float, tile: Tile = BREAK, gain: float = 1.0, broad: Sequence[Point] = ()
    ) -> Part:
        """A break about the plane at ``offset``: the tile's own relief times ``gain``, and ``broad`` noise, each a
        size and a depth in millimeters."""
        n = unit(normal)
        u = unit(np.cross(n, (0, 0, 1) if abs(n[2]) < 0.9 else (0, 1, 0)))
        angle = self.rng.uniform(0, math.tau)
        u = u * math.cos(angle) + np.cross(n, u) * math.sin(angle)
        w = np.cross(n, u)
        # A small piece keeps clear of the tile's borders, where triangles would have to be cut.
        shift = tuple(size * self.rng.uniform(0.38, 0.62) for size in tile.size)
        tag = self.tag(Surface(tile, shift, n, u))
        waves = [(size, depth, self.seed()) for size, depth in broad]
        flights = self.seed()

        def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
            d = x * n[0] + y * n[1] + z * n[2] - offset
            near = np.abs(d) < 90
            px, py, pz = (np.broadcast_to(v, d.shape)[near] for v in (x, y, z))
            across = px * u[0] + py * u[1] + pz * u[2] + shift[0]
            down = -(px * w[0] + py * w[1] + pz * w[2]) + shift[1]
            push = gain * self.relief(tile, across, down)
            for size, depth, seed in waves:
                push = push + depth * lumps(px, py, pz, size, seed)
            if waves:  # flats with steps between them
                size, depth, _ = waves[0]
                push = push + 0.55 * depth * np.tanh(5 * lumps(px, py, pz, 0.7 * size, flights))
            d[near] -= push
            return d, np.full(d.shape, tag, np.int16)

        return part

    def rim(self, outline: Sequence[Point], thick: float) -> Part:
        """A slab's broken edge: leaning, stepped where the bars lie, and spalled along both arrises."""
        rim = Rim(BREAK, self.rng.uniform(thick / 2 + 5, BREAK.size[1] - thick / 2 - 5), outline)
        tag = self.tag(rim)
        broad, lean, step, line, above, below = (self.seed() for _ in range(6))

        def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
            flat = x[..., :1], y[..., :1]
            gap, along, side = rim.nearest(*(np.asarray(v, np.float32) for v in flat))
            mouth = rim.place(along, side)  # what varies along the edge only, so that no spall is an island
            d = np.broadcast_to(gap, z.shape).copy() if gap.shape != z.shape else gap.copy()
            near = np.abs(d) < 170
            px, py, pz, s = (np.broadcast_to(v, d.shape)[near] for v in (x, y, z, along))
            mx, my = (np.broadcast_to(v, d.shape)[near] for v in mouth)
            flat_z = np.zeros_like(pz)
            back = 16 - 0.9 * self.relief(BREAK, s * rim.stretch, rim.shift[1] - pz)
            back += 20 * lumps(px, py, pz * 0.6, 130, broad) + 7 * lumps(px, py, pz, 48, broad + 1)
            back += pz * 0.42 * lumps(mx, my, flat_z, 260, lean)
            level = 0.3 * thick * lumps(mx, my, flat_z, 180, line)
            back += 24 * lumps(mx, my, flat_z, 210, step) * np.tanh((pz - level) / 7)
            back += 9 * np.tanh(5 * lumps(px, py, pz, 70, step + 1))
            for sign, seed in ((1, above), (-1, below)):
                wide = 70 * lumps(mx, my, flat_z, 95, seed) - 10 + 15 * lumps(px, py, pz, 34, seed + 1)
                back += np.maximum(wide - 1.5 * (thick / 2 - sign * pz), 0)
            d[near] += back
            return d, np.full(d.shape, tag, np.int16)

        return part


def both(*parts: Part) -> Part:
    """What all parts share."""

    def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
        d, tags = parts[0](x, y, z)
        for other in parts[1:]:
            e, more = other(x, y, z)
            d, tags = np.maximum(d, e), np.where(e > d, more, tags)
        return d, tags

    return part


def either(*parts: Part) -> Part:
    """All parts together."""

    def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
        d, tags = parts[0](x, y, z)
        for other in parts[1:]:
            e, more = other(x, y, z)
            d, tags = np.minimum(d, e), np.where(e < d, more, tags)
        return d, tags

    return part


# --- meshes --------------------------------------------------------------------------------------------------

# The six tetrahedra of a cube round its diagonal: three steps along the axes, in every order.
_ORDERS = [((0, 1, 2), 1), ((1, 2, 0), 1), ((2, 0, 1), 1), ((0, 2, 1), -1), ((2, 1, 0), -1), ((1, 0, 2), -1)]


def meshed(part: Part, half: Point, step: float, blunt: int) -> tuple[Array, Array]:
    """Points and triangles of a solid that lies within ``half`` of the origin: always closed, facing out.

    ``blunt`` times the distances are averaged with their neighbours: fins thinner than a step or two, which concrete
    cannot have, crumble away."""
    axes = [np.arange(-math.ceil(h / step) - 2, math.ceil(h / step) + 3, dtype=np.float32) * step for h in half]
    x, y, z = np.meshgrid(*axes, indexing="ij")
    values = np.concatenate([part(*(v[k : k + 24] for v in (x, y, z)))[0] for k in range(0, len(x), 24)])
    for _ in range(blunt):
        for axis in range(3):
            wide = np.pad(values, [(1, 1) if a == axis else (0, 0) for a in range(3)], mode="edge")
            ends = [[slice(None)] * 3 for _ in range(2)]
            ends[0][axis], ends[1][axis] = slice(None, -2), slice(2, None)
            values = values / 2 + (wide[tuple(ends[0])] + wide[tuple(ends[1])]) / 4
    values = np.where(np.abs(values) < 1e-3, 1e-3, values).astype(np.float32)
    for axis in range(3):
        border = [slice(None)] * 3
        border[axis] = [0, -1]
        values[tuple(border)] = step
    inside = values < 0
    count = np.zeros(tuple(n - 1 for n in values.shape), np.int8)
    corners = [np.array(c) for c in np.ndindex(2, 2, 2)]
    for c in corners:
        count += inside[tuple(slice(o, n - 1 + o) for o, n in zip(c, values.shape, strict=True))]
    cells = np.argwhere((count > 0) & (count < 8))
    strides = np.array([values.shape[1] * values.shape[2], values.shape[2], 1])
    flat = values.ravel()
    edges: list[Array] = []

    def triangle(points: Sequence[tuple[Array, Array]], flip: Array) -> None:
        keys = np.stack([np.stack([np.minimum(a, b), np.maximum(a, b)], 1) for a, b in points], 1)
        keys[flip] = keys[flip][:, ::-1]
        edges.append(keys)

    for order, sign in _ORDERS:
        corner = np.zeros(3, int)
        ids = [cells @ strides]
        for axis in order:
            corner[axis] += 1
            ids.append((cells + corner) @ strides)
        tet = np.stack(ids, 1)
        within = flat[tet] < 0
        code = within @ np.array([1, 2, 4, 8])
        for alone in range(4):
            others = [k for k in range(4) if k != alone]
            turned = (alone % 2 == 1) ^ (sign < 0)
            for case, flip in ((1 << alone, turned), (15 - (1 << alone), not turned)):
                t = tet[code == case]
                triangle([(t[:, alone], t[:, k]) for k in others], np.full(len(t), flip))
        for a, b, c, d, odd in ((0, 1, 2, 3, False), (0, 2, 1, 3, True), (0, 3, 1, 2, False)):
            for case, flip in (((1 << a) | (1 << b), odd), ((1 << c) | (1 << d), not odd)):
                t = tet[code == case]
                ring = [(t[:, a], t[:, c]), (t[:, a], t[:, d]), (t[:, b], t[:, d]), (t[:, b], t[:, c])]
                turned = np.full(len(t), flip ^ (sign < 0))
                triangle([ring[0], ring[1], ring[2]], turned)
                triangle([ring[0], ring[2], ring[3]], turned)
    keys = np.concatenate(edges)
    joined = keys[..., 0].astype(np.int64) * flat.size + keys[..., 1]
    used, triangles = np.unique(joined, return_inverse=True)
    a, b = used // flat.size, used % flat.size
    t = np.clip(flat[a] / (flat[a] - flat[b]), 0.04, 0.96)[:, None]
    grid = np.stack([x.ravel(), y.ravel(), z.ravel()], 1)
    return (grid[a] * (1 - t) + grid[b] * t).astype(float), triangles.reshape(-1, 3)


def thinned(points: Array, triangles: Array, target: int) -> Solid:
    """Blender's own, quick edge collapse, for the first and coarse cut."""
    mesh = bpy.data.meshes.new("solid")
    mesh.from_pydata(points.tolist(), [], triangles.tolist())
    item = bpy.data.objects.new("solid", mesh)
    bpy.context.scene.collection.objects.link(item)
    change = item.modifiers.new("thin", "DECIMATE")
    change.ratio = min(target / len(triangles), 1.0)
    result = item.evaluated_get(bpy.context.evaluated_depsgraph_get()).to_mesh()
    result.attributes.new("tag", "INT", "FACE")
    solid = Solid.of(result).largest_part()
    bpy.data.objects.remove(item)
    bpy.data.meshes.remove(mesh)
    return solid


def tagged(solid: Solid, part: Part, surfaces: Sequence[Surface]) -> Solid:
    """Asks the solid what each triangle shows. Cast faces keep only triangles that lie in them."""
    middles = solid.points[solid.triangles].mean(axis=1).astype(np.float32)
    _, tags = part(*(middles[:, None, k : k + 1] for k in range(3)))
    tags = tags.reshape(-1).astype(np.int32)
    normals = solid.normals()
    lost = np.zeros(len(tags), bool)
    for tag, surface in enumerate(surfaces):
        if surface.finish:
            lost |= (tags == tag) & (normals @ surface.normal < 0.9)
    sides: dict[tuple[int, int], list[int]] = defaultdict(list)
    for f, (a, b, c) in enumerate(solid.triangles.tolist()):
        for i, j in ((a, b), (b, c), (c, a)):
            sides[(min(i, j), max(i, j))].append(f)
    beside: list[list[int]] = [[] for _ in tags]
    for f, g in sides.values():
        beside[f].append(g)
        beside[g].append(f)
    finishes = {tag for tag, surface in enumerate(surfaces) if surface.finish}
    for _ in range(8):  # what was lost goes to the break next to it
        for f in np.flatnonzero(lost).tolist():
            found = [tags[g] for g in beside[f] if not lost[g] and tags[g] not in finishes]
            if found:
                tags[f], lost[f] = found[0], False
    # No crumbs of one surface inside another.
    for _ in range(3):
        for f, around in enumerate(beside):
            other = [tags[g] for g in around if tags[g] != tags[f]]
            if len(other) >= 2 and other[0] == other[1]:
                tags[f] = other[0]
    return Solid(solid.points, solid.triangles, tags)


# --- texture coordinates -------------------------------------------------------------------------------------

AXES = np.array([(1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)], float)
ACROSS = np.array([(0, 1, 0), (0, -1, 0), (-1, 0, 0), (1, 0, 0), (1, 0, 0), (-1, 0, 0)], float)


@dataclass
class Skinned:
    """A mesh ready to export: corners carry texture coordinates (atlas pixels, y down) and normals."""

    points: Array
    triangles: Array
    pixels: Array
    white: Array
    normals: Array

    def with_(self, other: Skinned) -> Skinned:
        return Skinned(
            np.concatenate([self.points, other.points]),
            np.concatenate([self.triangles, other.triangles + len(self.points)]),
            *(np.concatenate([getattr(self, n), getattr(other, n)]) for n in ("pixels", "white", "normals")),
        )


def stretch(corners: Array, chart: Array) -> tuple[Array, Array]:
    """The least and the greatest number of texture millimeters to a real one, over all directions in each triangle."""
    a, b = corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0]
    length = np.maximum(np.linalg.norm(a, axis=1), 1e-9)
    along = (a * b).sum(axis=1) / length
    off = np.maximum(np.linalg.norm(np.cross(a, b), axis=1) / length, 1e-9)
    p, q = chart[:, 1] - chart[:, 0], chart[:, 2] - chart[:, 0]
    u = p / length[:, None]
    v = (q - u * along[:, None]) / off[:, None]
    values = np.linalg.svd(np.stack([u, v], axis=-1), compute_uv=False)
    return values[:, 1], values[:, 0]


def charted(solid: Solid, surfaces: Sequence[Surface]) -> tuple[Array, list[Tile]]:
    """Each triangle's corners in the endless repeat of its tile, in millimeters."""
    normals = solid.normals()
    corners = solid.points[solid.triangles]
    out = np.zeros((len(corners), 3, 2))

    def fitted(chart: Array, surface: Surface) -> Array:
        """Moves a patch whose place on the tile is free to where no border crosses it, if it is small enough."""
        size, low = np.array(surface.tile.size), chart.min(axis=(0, 1))
        room = size - np.ptp(chart, axis=(0, 1))
        start = np.array(surface.shift) / size
        return chart + np.where(room > 0, start * room - low, 0)

    for tag in np.unique(solid.tags):
        surface = surfaces[tag]
        mine = np.flatnonzero(solid.tags == tag)
        steep = np.ones(len(mine), bool)
        if surface.normal is not None or isinstance(surface, Rim):
            steep = (normals[mine] * surface.facing(corners[mine].mean(axis=1))).sum(axis=1) < 0.55
            chart = surface.chart(corners[mine])
            if isinstance(surface, Rim):  # the outline starts again somewhere
                whole = surface.length * surface.stretch
                chart[..., 0] -= np.round((chart[..., 0] - chart[:, :1, 0]) / whole) * whole
                low, high = stretch(corners[mine], chart)
                steep |= (low < 0.5) | (high > 1.7)  # round the inside of a corner the way along it stands still
            flat, chart = mine[~steep], chart[~steep]
            out[flat] = fitted(chart, surface) if surface.finish and len(flat) else chart
        nearest = (normals[mine] @ AXES.T).argmax(axis=1)
        for axis in range(6):
            here = mine[steep & (nearest == axis)]
            if len(here):
                upward = np.cross(AXES[axis], ACROSS[axis])
                chart = np.stack([corners[here] @ ACROSS[axis], -(corners[here] @ upward)], axis=-1)
                out[here] = fitted(chart + surface.shift, surface)
    return out, [surfaces[tag].tile for tag in solid.tags]


def cut_at_tiles(solid: Solid, charts: Array, tiles: list[Tile]) -> tuple[Solid, Array, list[Tile]]:
    """Splits the triangles that cross a tile's border, and their neighbours with them, so the mesh stays closed."""
    points = solid.points.tolist()
    faces: list[list[int] | None] = solid.triangles.tolist()
    tags, charts = solid.tags.tolist(), [c.tolist() for c in charts]
    tiles = list(tiles)
    sides: dict[tuple[int, int], int] = {}
    for f, face in enumerate(solid.triangles.tolist()):
        for k in range(3):
            sides[(face[k], face[(k + 1) % 3])] = f

    def crossing(f: int) -> tuple[int, float] | None:
        """An edge of the triangle that crosses a border, and where."""
        for axis, period in enumerate(tiles[f].size):
            values = [corner[axis] for corner in charts[f]]
            line = (math.floor(min(values) / period + 1e-4) + 1) * period
            if line > max(values) - 1e-4 * period:
                continue
            for k in range(3):
                a, b = values[k], values[(k + 1) % 3]
                if min(a, b) < line - 1e-4 * period and max(a, b) > line + 1e-4 * period:
                    return k, (line - a) / (b - a)
        return None

    def split(f: int, k: int, t: float, middle: int) -> list[int]:
        a, b, c = (faces[f][(k + n) % 3] for n in range(3))
        ca, cb, cc = (charts[f][(k + n) % 3] for n in range(3))
        cm = [p + (q - p) * t for p, q in zip(ca, cb, strict=True)]
        faces[f], charts[f] = [a, middle, c], [ca, cm, cc]
        faces.append([middle, b, c])
        charts.append([cm, cb, cc])
        tags.append(tags[f])
        tiles.append(tiles[f])
        g = len(faces) - 1
        for h in (f, g):
            for n in range(3):
                sides[(faces[h][n], faces[h][(n + 1) % 3])] = h
        return [f, g]

    queue = list(range(len(faces)))
    while queue:
        f = queue.pop()
        found = crossing(f)
        if not found:
            continue
        k, t = found
        a, b = faces[f][k], faces[f][(k + 1) % 3]
        g = sides[(b, a)]
        points.append([p + (q - p) * t for p, q in zip(points[a], points[b], strict=True)])
        middle = len(points) - 1
        queue += split(f, k, t, middle)
        queue += split(g, next(n for n in range(3) if faces[g][n] == b), 1 - t, middle)
    return Solid(np.array(points), np.array(faces), np.array(tags)), np.array(charts), tiles


def skinned(solid: Solid, surfaces: Sequence[Surface], sharp: float, cut: bool = True) -> Skinned:
    """Lays the atlas on a mesh. Without ``cut`` each triangle is moved into its tile, and squeezed if too large."""
    charts, tiles = charted(solid, surfaces)
    if cut:
        solid, charts, tiles = cut_at_tiles(solid, charts, tiles)
    pixels = np.empty_like(charts)
    for f, (chart, tile) in enumerate(zip(charts, tiles, strict=True)):
        size = np.array(tile.size)
        if cut:
            local = chart - np.floor(chart.mean(axis=0) / size) * size
        else:
            low, extent = chart.min(axis=0), np.ptp(chart, axis=0)
            local = (chart - low) * np.minimum(size / np.maximum(extent, 1e-6), 1)
            local += np.minimum(low % size, np.maximum(size - extent, 0))
        pixels[f] = np.clip(local, 0, size) * tile.per_meter / 1000 + (tile.x, tile.y)
    white = np.array([surfaces[tag].finish for tag in solid.tags])
    return Skinned(solid.points, solid.triangles, pixels, white, corner_normals(solid, sharp))


# --- steel ---------------------------------------------------------------------------------------------------


def bar(path: Sequence[Vector], radius: float, sides: int, start: float) -> Skinned:
    """A reinforcing bar along ``path``, closed at both ends; ``start`` is where on the texture it begins (0 to 1)."""
    ring: list[Vector] = []
    ahead = (path[1] - path[0]).normalized()
    out = ahead.orthogonal().normalized()
    way, at = [0.0], path[0]
    for k, point in enumerate(path):
        new = (path[min(k + 1, len(path) - 1)] - path[max(k - 1, 0)]).normalized()
        out = (out - new * out.dot(new)).normalized()
        side = new.cross(out)
        for n in range(sides):
            angle = n / sides * math.tau
            ring.append(out * math.cos(angle) + side * math.sin(angle))
        way.append(way[-1] + (point - at).length)
        at = point
    way = way[1:]
    points = [path[i // sides] + r * radius for i, r in enumerate(ring)]
    way = [w * min(STEEL.size[0] / way[-1], 1) for w in way]  # a very long one is stretched a little
    offset = start * (STEEL.size[0] - way[-1])
    scale = STEEL.per_meter / 1000
    triangles, pixels, normals = [], [], []

    def corner(i: int, n: int) -> tuple[int, tuple[float, float], Vector]:
        place = i * sides + n % sides
        return place, (STEEL.x + (way[i] + offset) * scale, STEEL.y + n / sides * STEEL.height), ring[place]

    def add(*corners: tuple[int, tuple[float, float], Vector]) -> None:
        triangles.append([c[0] for c in corners])
        pixels.append([c[1] for c in corners])
        normals.append([c[2][:] for c in corners])

    for i in range(len(path) - 1):
        for n in range(sides):
            a, b, c, d = corner(i, n), corner(i, n + 1), corner(i + 1, n + 1), corner(i + 1, n)
            add(a, b, c)
            add(a, c, d)
    for i, sign in ((0, -1), (len(path) - 1, 1)):
        face = (path[1] - path[0] if i == 0 else path[-1] - path[-2]).normalized() * sign
        for n in range(1, sides - 1):
            trio = [i * sides + k for k in ((0, n, n + 1) if sign > 0 else (0, n + 1, n))]
            triangles.append(trio)
            spot = [
                (STEEL.x + 100 + ring[t].x * radius * scale, STEEL.y + 32 + ring[t].y * radius * scale) for t in trio
            ]
            pixels.append(spot)
            normals.append([face[:]] * 3)
    count = len(triangles)
    return Skinned(
        np.array([p[:] for p in points]),
        np.array(triangles),
        np.array(pixels),
        np.zeros(count, bool),
        np.array(normals),
    )


def bar_paths(
    carver: Carver, rim: Rim, thick: float, spacing: float, radius: float, reach: float
) -> list[list[Vector]]:
    """Two crossing layers of bars: the ends that stand out of the break, each bent its own way."""
    rng = carver.rng
    paths = []
    ring = rim.ring
    for axis in (0, 1):
        low, high = ring[:, 1 - axis].min() + 90, ring[:, 1 - axis].max() - 90
        count = int((high - low) / spacing) + 1
        first = (low + high) / 2 - (count - 1) * spacing / 2
        deep = -thick / 2 + 34 + axis * 2.1 * radius
        for k in range(count):
            place = first + k * spacing + rng.uniform(-12, 12)
            line = np.arange(ring[:, axis].min() - 5, ring[:, axis].max() + 5, 4.0, dtype=np.float32)
            other = np.full_like(line, place)
            gap, _, _ = rim.nearest(*((line, other) if axis == 0 else (other, line)))
            held = line[gap < -25]
            if len(held) < 30:
                continue
            for end, sign in ((held[0], -1), (held[-1], 1)):
                if rng.random() < 0.42:
                    continue  # broken off flush
                room = reach - sign * end
                length = min(rng.uniform(110, 460) if rng.random() < 0.6 else rng.uniform(90, 200), room)
                if length < 70:
                    continue
                paths.append(bent(rng, axis, sign, (float(end), place, deep), length, thick, radius))
    return paths


def bent(
    rng: random.Random, axis: int, sign: int, start: Point, length: float, thick: float, radius: float
) -> list[Vector]:
    """A bar from 70 mm inside the concrete to ``length`` outside: a hinge near the break and a bow after it."""
    along = Vector((sign, 0, 0)) if axis == 0 else Vector((0, sign, 0))
    at = Vector((start[0], start[1], start[2]) if axis == 0 else (start[1], start[0], start[2]))
    path = [at - along * 70, at + along * 15]
    hinge = math.radians(rng.gauss(0, 24)), math.radians(rng.triangular(-12, 60, 8))
    bow = math.radians(rng.gauss(0, 16)), math.radians(rng.gauss(-4, 16))
    flat, up = math.atan2(along.y, along.x), 0.0
    steps = 5
    for k in range(steps):
        share = 0.6 if k == 0 else 0.4 if k == 1 else 0.0
        flat += hinge[0] * share + bow[0] / steps
        up += hinge[1] * share + bow[1] / steps
        step = length / steps
        point = path[-1] + Vector((math.cos(flat) * math.cos(up), math.sin(flat) * math.cos(up), math.sin(up))) * step
        point.z = max(point.z, -thick / 2 + radius)
        path.append(point)
    return path


# --- pieces --------------------------------------------------------------------------------------------------


@dataclass
class Plan:
    """A piece before it is meshed.

    ``near`` counts the triangles of its near version, bars included; ``bars`` are drawn on the near and middle ones.
    ``blank`` makes the far version of a block, which a collapse would not leave its hollows. ``blunt``: `meshed`."""

    part: Part
    half: Point
    step: float
    near: int
    bars: Sequence[tuple[list[Vector], float]] = ()
    blank: Callable[[], Solid] | None = None
    blunt: int = 2


def ring_of_breaks(carver: Carver, size: Point, count: int, lean: float, **look: object) -> list[Part]:
    """Breaks all round, at uneven angles, that leave about ``size``."""
    rng = carver.rng
    turn = rng.uniform(0, math.tau)
    parts = []
    for k in range(count):
        angle = turn + (k + rng.uniform(-0.28, 0.28)) / count * math.tau
        c, s = math.cos(angle), math.sin(angle)
        reach = math.hypot(c * size[0] / 2, s * size[1] / 2) * rng.uniform(0.86, 1.04)
        parts.append(carver.cracked((c, s, rng.uniform(-lean, lean)), reach, **look))
    return parts


def bite(carver: Carver, at: Point, first: Point, second: Point, **look: object) -> Part:
    """Everything but a wedge broken out from ``at``; the two breaks face along ``first`` and ``second``."""
    return either(*(carver.cracked(n, float(np.dot(unit(n), at)), **look) for n in (first, second)))


def chip(carver: Carver, number: int) -> Plan:
    size = ((178, 128, 84), (124, 92, 66), (84, 62, 44))[number]
    small = size[0] / 178
    look = {"gain": 0.75, "broad": ((70 * small, 9 * small), (28 * small, 4.0 * small))}
    parts = ring_of_breaks(carver, size, (6, 5, 6)[number], 0.5, tile=BREAK, **look)
    rng = carver.rng
    top = (rng.uniform(-0.3, 0.3), rng.uniform(-0.3, 0.3), 1)
    if number == 0:
        parts.append(carver.cast((0, 0, 1), size[2] / 2, across=(1, 0, 0)))
    else:
        parts.append(carver.cracked(top, size[2] / 2, RUBBED, **look))
    parts.append(carver.cracked((rng.uniform(-0.25, 0.25), 0.1, -1), size[2] / 2, BREAK, **look))
    knocked = (size[0] * 0.27, -size[1] * 0.1, size[2] * 0.12)
    parts.append(bite(carver, knocked, (0.9, -0.5, 0.2), (0.25, -0.1, 1), tile=RUBBED, **look))
    return Plan(both(*parts), [s * 0.72 for s in size], 2.2 * max(small, 0.6), (620, 440, 320)[number])


def chunk(carver: Carver, number: int) -> Plan:
    size = ((660, 500, 270), (470, 350, 280), (370, 290, 180))[number]
    look = {"broad": ((190, 26), (75, 11))}
    parts = ring_of_breaks(carver, size, (6, 6, 5)[number], 0.32, tile=BREAK, **look)
    parts.append(carver.cast((0, 0, 1), size[2] / 2, across=(1, 0, 0)))
    if number == 1:  # the arris of a beam
        parts.append(carver.cast((0, -1, 0), size[1] * 0.40))
    if number == 2:  # right through a wall
        parts.append(carver.cast((0, 0, -1), size[2] / 2, BOARDS, (1, 0, 0)))
    else:
        parts.append(carver.cracked((0.12, -0.08, -1), size[2] / 2, BREAK, **look))
    bites = [
        ((0.20, -0.18, 0.10), (0.9, -0.35, 0.25), (0.25, -0.15, 1)),
        ((-0.16, 0.24, 0.02), (-0.5, 0.8, 0.2), (-0.3, 0.1, 1)),
    ]
    for at, first, second in (bites, bites[1:], bites[:1])[number]:
        at = [a * s for a, s in zip(at, size, strict=True)]
        parts.append(bite(carver, at, first, second, tile=BREAK, **look))
    return Plan(both(*parts), [s * 0.66 for s in size], (5.0, 4.0, 3.5)[number], (1500, 1400, 1200)[number])


def slab(carver: Carver, number: int) -> Plan:
    rng = carver.rng
    width, depth, thick = ((1700, 1080, 150), (1360, 900, 130), (1080, 760, 180), (880, 560, 120))[number]
    while True:
        line = broken_outline(rng, width / 1000, depth / 1000, (8, 7, 7, 6)[number], 0.055)
        line = [(x * 1000, y * 1000) for x, y in simplify(line, 110)]
        area = abs(sum(a[0] * b[1] - a[1] * b[0] for a, b in zip(line, line[1:] + line[:1], strict=True))) / 2
        if not crosses(line) and area > 0.70 * width * depth:
            break
    under = BOARDS if number != 2 else CAST
    parts = [
        carver.rim(line, thick),
        carver.cast((0, 0, 1), thick / 2, across=(1, 0, 0)),
        carver.cast((0, 0, -1), thick / 2, under, (1, 0, 0)),
    ]
    rim = carver.surfaces[0]
    if number == 1:  # one side is the slab's own formed edge
        parts.append(carver.cast((0.05, -1, 0), depth * 0.36))
    bars = []
    if number in (0, 2):
        radius = (6.4, 8.0)[number // 2]
        reach = (985, 760)[number // 2]
        bars = [(path, radius) for path in bar_paths(carver, rim, thick, (225, 190)[number // 2], radius, reach)]
    half = (width / 2 + 20, depth / 2 + 20, thick / 2)
    return Plan(both(*parts), half, (6.0, 5.0, 5.0, 4.0)[number], (3000, 2600, 2900, 1500)[number], bars)


LONG, WIDE, HIGH = 390.0, 190.0, 190.0  # a concrete masonry unit
CORE, SHELL, WEB, JOINT = 75.0, 32.0, 30.0, 10.0  # half a core's length; the walls round it


def unit_block(carver: Carver, at: Point = (0, 0, 0), wall: bool = False) -> Part:
    """A two core block, its cores along z, or along y with its face up when it lies in a bit of ``wall``."""
    skin = carver.tag(Surface(BLOCK, carver.anywhere(BLOCK)))
    knocked = carver.tag(Surface(BLOCK_BREAK, carver.anywhere(BLOCK_BREAK)))
    worn, chips = carver.seed(), carver.seed()

    def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
        u, a, b = x - at[0], y - at[1], z - at[2]
        w, h = (b, -a) if wall else (a, b)
        q = np.sort(np.stack([np.abs(u) - LONG / 2, np.abs(w) - WIDE / 2, np.abs(h) - HIGH / 2]) + 4, axis=0)
        d = np.linalg.norm(np.maximum(q, 0), axis=0) + np.minimum(q[2], 0) - 4
        gap = SHELL - 1 + (h + HIGH / 2) * 0.022  # the mould is drawn out, so the walls thicken
        cu, cw = np.abs(np.abs(u) - WEB / 2 - CORE) - CORE + gap - SHELL, np.abs(w) - WIDE / 2 + gap
        core = np.hypot(np.maximum(cu + 20, 0), np.maximum(cw + 20, 0)) + np.minimum(np.maximum(cu, cw) + 20, 0) - 20
        d = np.maximum(d, -core) + 0.9 * lumps(x, y, z, 42, worn)
        lost = np.clip(lumps(x, y, z, 34, chips) * 26 - 9, 0, 11) * ramp(q[1], -16, 1)
        return d + lost, np.where(lost > 1.5, knocked, skin).astype(np.int16)

    return part


BLOCK_LOOK = {"tile": BLOCK_BREAK, "gain": 1.1, "broad": ((85, 11), (30, 4))}


def block_blank(cuts: Sequence[tuple[Point, Point]] = ()) -> Solid:
    """The plainest block with its two hollows; each of ``cuts`` (a point, a way out) takes a side off."""

    def box(size: Point, frame: Matrix) -> Solid:
        points, triangles, faces = grid_box(size, 10000)
        return Solid(np.array([(frame @ Vector(p))[:] for p in points]), triangles, np.zeros(len(faces), int))

    solid = box((LONG, WIDE, HIGH), Matrix.Identity(4))
    for side in (-1, 1):
        hollow = box((2 * CORE, WIDE - 2 * SHELL, 2 * HIGH), Matrix.Translation((side * (WEB / 2 + CORE), 0, 0)))
        solid = solid.joined(hollow, "DIFFERENCE")
    for at, out in cuts:
        turn = Vector(out).to_track_quat("X", "Z").to_matrix().to_4x4()
        solid = solid.joined(
            box((1000, 1000, 1000), Matrix.Translation(at) @ turn @ Matrix.Translation((500, 0, 0))), "DIFFERENCE"
        )
    return solid


def block_whole(carver: Carver, _: int) -> Plan:
    return Plan(unit_block(carver), (LONG / 2, WIDE / 2, HIGH / 2), 3.0, 1500, blank=block_blank)


def block_broken(carver: Carver, number: int) -> Plan:
    if number == 0:  # one core snapped open
        cuts = [((88, 0, 0), (1, 0.22, -0.30))]
        parts = [unit_block(carver), *_snaps(carver, cuts)]
    else:  # an end, with half of its top knocked off
        cuts = [((52, 0, 0), (1, -0.28, 0.16))]
        fallen = bite(carver, (-70, 5, 22), (0.25, 0.1, 1), (0.35, 1, 0.1), **BLOCK_LOOK)
        parts = [unit_block(carver), *_snaps(carver, cuts), fallen]
    return Plan(both(*parts), (LONG / 2, WIDE / 2, HIGH / 2), 2.8, 1500, blank=lambda: block_blank(cuts))


def _snaps(carver: Carver, cuts: Sequence[tuple[Point, Point]]) -> list[Part]:
    return [carver.cracked(out, float(np.dot(unit(out), at)), **BLOCK_LOOK) for at, out in cuts]


# Blocks of the lump: course, middle along it (mm), and where it is snapped (mm) and which way.
LAID = [(0, 0, None), (0, 400, None), (1, -200, (-235, -1)), (1, 200, None), (1, 600, (640, 1)), (2, 400, (505, 1))]


def block_lump(carver: Carver, _: int) -> Plan:
    """Six blocks in running bond, lying on their faces: x along the courses, y up the wall."""
    rng = carver.rng
    pitch = HIGH + JOINT
    middle = 200.0
    parts = []
    for course, at, snap in LAID:
        jitter = rng.uniform(-2.5, 2.5)
        block = unit_block(carver, (at - middle, (course - 1) * pitch, jitter), wall=True)
        if snap:
            out = (snap[1], rng.uniform(-0.3, 0.3), rng.uniform(-0.3, 0.3))
            block = both(block, *_snaps(carver, [((snap[0] - middle, (course - 1) * pitch, 0), out)]))
        parts.append(block)
    skin = carver.tag(Surface(MORTAR, carver.anywhere(MORTAR)))

    def strip(low: Point, high: Point, ragged: float) -> Part:
        """Mortar between two corners on both face shells, tooled back from the face."""
        seed = carver.seed()

        def part(x: Array, y: Array, z: Array) -> tuple[Array, Array]:
            deep = np.maximum(np.abs(z) - WIDE / 2 + 5, WIDE / 2 - SHELL - 6 - np.abs(z))
            d = np.maximum(np.maximum(low[0] - x, x - high[0]), np.maximum(low[1] - y, y - high[1]))
            d = np.maximum(d, deep) + ragged * lumps(x, y, z, 26, seed) + 0.8 * lumps(x, y, z, 11, seed + 1)
            return d, np.full(d.shape, skin, np.int16)

        return part

    for course in (0, 1):
        floor = (course - 1) * pitch + HIGH / 2
        low, high = ((-205, 610), (175, 520))[course]
        parts.append(strip((low - middle, floor - 2), (high - middle, floor + JOINT + 2), 1.5))
    for course, at in ((0, 200), (1, 0), (1, 400)):
        floor = (course - 1) * pitch - HIGH / 2
        parts.append(strip((at - 7 - middle, floor + 3), (at + 7 - middle, floor + HIGH - 3), 1.5))
    crust = carver.seed()
    for low, high, floor in ((-190, 185, pitch + HIGH / 2 - pitch), (205, 500, pitch + HIGH / 2)):
        bed = strip((low - middle, floor - 3), (high - middle, floor + 9), 2.0)

        def patchy(x: Array, y: Array, z: Array, bed: Part = bed) -> tuple[Array, Array]:
            d, tags = bed(x, y, z)
            return d + np.maximum(lumps(x, y, z, 60, crust) * 16 + 1, 0), tags

        parts.append(patchy)

    def blank() -> Solid:
        solid: Solid | None = None
        for low, high, course in ((-195, 595, 0), (-235, 640, 1), (205, 505, 2)):
            points, triangles, faces = grid_box((high - low, pitch, WIDE), 10000)
            middles = np.array(((low + high) / 2 - middle, (course - 1) * pitch, 0))
            block = Solid(points + middles, triangles, np.zeros(len(faces), int))
            solid = block if solid is None else solid.joined(block, "UNION")
        return solid

    return Plan(either(*parts), (460, 312, 105), 4.0, 2400, blank=blank)


PIECES: list[tuple[str, int, Callable[[Carver, int], Plan]]] = [
    ("concrete_chip", 3, chip), ("concrete_chunk", 3, chunk), ("concrete_slab", 4, slab),
    ("block_whole", 1, block_whole), ("block_broken", 2, block_broken), ("block_lump", 1, block_lump),
]  # fmt: skip


def _start(path: Sequence[Vector]) -> float:
    return (path[0].x * 0.37 + path[0].y * 0.11) % 1


def versions_of(plan: Plan, surfaces: Sequence[Surface]) -> list[Skinned]:
    """The near, middle and far mesh of a piece, centred on the near one's bounding box."""
    points, triangles = meshed(plan.part, plan.half, plan.step, plan.blunt)
    dense = tagged(thinned(points, triangles, max(plan.near * 12, 14000)), plan.part, surfaces)
    steel = [bar(path, radius, 6, _start(path)) for path, radius in plan.bars]
    thin_steel = [bar([path[0], *path[2::2]], radius, 3, _start(path)) for path, radius in plan.bars]

    def version(dense: Solid, count: int, borders: float, needle: float, sharp: float) -> tuple[Solid, Skinned]:
        """Reduced to ``count`` triangles once those that the tiles' borders cut are counted too."""
        solid = reduced(dense, count, borders, needle)
        extra = len(skinned(solid, surfaces, sharp).triangles) - len(solid.triangles)
        solid = reduced(solid, count - extra, borders, needle)
        return solid, skinned(solid, surfaces, sharp)

    near, near_mesh = version(dense, plan.near - sum(len(b.triangles) for b in steel), 1.5, 0.05, 55)
    mid, mid_mesh = version(near, plan.near // 4 - sum(len(b.triangles) for b in thin_steel), 0.8, 0.03, 50)
    if plan.blank:
        blank = plan.blank()
        block = next(k for k, surface in enumerate(surfaces) if surface.tile == BLOCK)
        far = Solid(blank.points, blank.triangles, np.full(len(blank.triangles), block))
        if len(far.triangles) > 60:
            far = reduced(far, 60, 0.0, 0.002)
    else:
        far = reduced(mid, 56, 0.05, 0.015)
    for part in steel:
        near_mesh = near_mesh.with_(part)
    for part in thin_steel:
        mid_mesh = mid_mesh.with_(part)
    meshes = [near_mesh, mid_mesh, skinned(far, surfaces, 46, cut=False)]
    middle = (meshes[0].points.min(axis=0) + meshes[0].points.max(axis=0)) / 2
    for mesh in meshes:
        mesh.points = mesh.points - middle
    return meshes


def add_object(name: str, mesh: Skinned, material: bpy.types.Material) -> None:
    data = bpy.data.meshes.new(name)
    data.from_pydata((mesh.points / 1000).tolist(), [], mesh.triangles.tolist())
    uv = mesh.pixels.reshape(-1, 2) / ATLAS
    uv[:, 1] = 1 - uv[:, 1]
    data.uv_layers.new(name="UVMap").data.foreach_set("uv", uv.ravel().astype(np.float32))
    colour = np.ones((len(mesh.white) * 3, 4), np.float32)
    colour[:, :3] = np.repeat(mesh.white, 3)[:, None]
    paint = data.color_attributes.new("Color", "FLOAT_COLOR", "CORNER")
    paint.data.foreach_set("color", colour.ravel())
    data.color_attributes.active_color = paint
    data.color_attributes.render_color_index = 0
    data.polygons.foreach_set("use_smooth", [True] * len(data.polygons))
    data.normals_split_custom_set(mesh.normals.reshape(-1, 3).tolist())
    data.materials.append(material)
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, data))


def build_set(reliefs: dict[Tile, Array], seed: int, only: Sequence[str] = ()) -> None:
    material = bpy.data.materials.new(SET)
    for kind, count, design in PIECES:
        for number in range(count):
            name = f"{kind}_{number + 1:02}"
            if only and not any(part in name for part in only):
                continue
            carver = Carver(reliefs, zlib.crc32(f"{seed} {name}".encode()))
            meshes = versions_of(design(carver, number), carver.surfaces)
            for mesh, version in zip(meshes, ("", "_mid", "_far"), strict=True):
                add_object(name + version, mesh, material)
            size = np.ptp(meshes[0].points, axis=0).round().astype(int).tolist()
            print(f"  {name}: {size} mm, {[len(mesh.triangles) for mesh in meshes]} triangles", flush=True)


def export(folder: Path) -> None:
    bpy.ops.export_scene.gltf(
        filepath=str(folder / f"{SET}.glb"),
        export_format="GLB",
        export_yup=True,
        export_normals=True,
        export_tangents=True,
        export_materials="EXPORT",
        export_vertex_color="ACTIVE",
        export_all_vertex_colors=False,
        export_image_format="NONE",
        export_animations=False,
    )


def main() -> None:
    here = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=here.parent / "game/addons/aaa_rubble/pieces")
    parser.add_argument("--cache", type=Path, default=Path.home() / ".cache/rubble_scans")
    parser.add_argument("--seed", type=int, default=7)
    venv = ".venv/Scripts/python.exe" if sys.platform == "win32" else ".venv/bin/python"
    parser.add_argument("--pillow", type=Path, default=Path(__file__).resolve().parents[1] / venv, help="its Python")
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    tiles = Painter(options.cache, options.seed).paint()
    save_atlas(tiles, options.out, options.pillow)
    build_set({tile: layers.height for tile, layers in tiles.items()}, options.seed)
    export(options.out)
    print(f"wrote {SET}.glb and its textures to {options.out}")


if __name__ == "__main__":
    main()
