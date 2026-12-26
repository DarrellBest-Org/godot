"""Builds broken Los Angeles house framing: Douglas fir studs, joists, boards, plywood and splinters, with one atlas.

    /root/tools/bpyenv/bin/python blender/rubble_timber.py [--out game/addons/aaa_rubble/pieces] [--cache DIR]
        [--seed 7] [--pillow PYTHON] [--skip-textures]

Softwood breaks along the grain. The cross-section of a stick is therefore divided into bundles of fibres, flat along
the growth rings, and each bundle ends at a length of its own: the end is a height field over the cross-section whose
steps are 50 to 200 mm long walls of torn fibre. A split is a line of the cross-section that ends far inside the stick.
A noise field then bends all of it a little, and the edge collapse of the brick set brings it down to its budget. All
work is in millimeters, the grain along X and the piece at rest (Z up); the export turns that into meters with Y up.

The atlas (2048 square, 1500 pixels per meter) holds strips of board that repeat along the grain every 1344 mm, so that
a stick of any length shows no seam: its mesh is split where the strip starts again. The output is a pure function of
``--seed`` and the scans. Blender's JPEGs thin out the colour of a normal map, so ``--pillow`` names a Python that has
Pillow to write them.
"""

from __future__ import annotations

import argparse
import itertools
import math
import random
import subprocess
import sys
import tempfile
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bpy  # isort: skip  (loads mathutils)
import bmesh
import numpy as np
from mathutils import Matrix, Vector, noise
from mathutils.geometry import delaunay_2d_cdt
from rubble_brick import Layers, Scan, Solid, blur, cloud, corner_normals, ramp, to_srgb

SLOT = "timber"
ATLAS = 2048
DENSITY = 1500  # pixels per meter, everywhere
GUTTER = 16
PERIOD = ATLAS - 2 * GUTTER  # pixels after which a strip repeats
PERIOD_MM = PERIOD * 1000 / DENSITY
FADE = 120  # pixels over which the end of a strip turns into its start
PAINT = 0.64  # linear value of the painted finish, neutral
ALBEDO_RANGE = (0.045, 0.80)

Point = Sequence[float]
Array = np.ndarray


# --- the atlas's layout --------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Region:
    """A rectangle of the atlas in pixels, y down, its gutter outside it."""

    x: int
    y: int
    width: int
    height: int


def _strips(heights: dict[str, int]) -> dict[str, Region]:
    regions, y = {}, 0
    for name, height in heights.items():
        regions[name] = Region(GUTTER, y + GUTTER, PERIOD, height)
        y += height + 2 * GUTTER
    return regions


REGIONS = _strips(
    {"joist": 354, "painted": 210, "board": 210, "stud_a": 150, "stud_b": 150, "rough": 150, "fresh": 140}
)
_ROW = REGIONS["fresh"].y + REGIONS["fresh"].height + 2 * GUTTER
_SIDE = GUTTER + 1080 + 2 * GUTTER
REGIONS |= {
    "veneer": Region(GUTTER, _ROW, 1080, 354),
    "end_joist": Region(_SIDE, _ROW, 354, 76),
    "end_a": Region(_SIDE + 386, _ROW, 152, 76),
    "end_b": Region(_SIDE + 570, _ROW, 152, 76),
    "rust": Region(_SIDE + 754, _ROW, 150, 76),
    "torn": Region(_SIDE, _ROW + 108, 904, 246),
    "ply_edge": Region(GUTTER, _ROW + 386, PERIOD, 42),
}
WRAPPED = {"joist", "painted", "board", "stud_a", "stud_b", "rough", "fresh", "ply_edge"}


@dataclass(frozen=True)
class Board:
    """Where a strip comes from: a board of a scan, in the pixels of its 4K colour layer with the grain along x."""

    scan: str
    x: float
    y: float
    width: float
    height: float
    colour: tuple[float, float, float]  # linear mean in the atlas
    contrast: float = 1.0


# The boards are longer in the atlas than in the scan by up to a fifth, which grain does not show.
BOARDS = {
    "joist": Board("old_planks_02", 60, 2915, 2920, 480, (0.272, 0.205, 0.138), 0.95),
    "painted": Board("hinoki_planks", 700, 3155, 3080, 300, (0.27, 0.205, 0.135), 1.0),
    "board": Board("hinoki_planks", 900, 955, 3080, 296, (0.262, 0.198, 0.133), 1.15),
    "stud_a": Board("hinoki_planks", 330, 2216, 3080, 222, (0.375, 0.268, 0.160), 1.0),
    "stud_b": Board("wooden_planks", 1100, 874, 2920, 216, (0.315, 0.232, 0.148), 1.1),
    "rough": Board("raw_plank_wall", 535, 3568, 2480, 182, (0.245, 0.182, 0.121), 1.35),
}


# --- images --------------------------------------------------------------------------------------------------


def slope_of(height: Array) -> Array:
    """Slopes (x right, y up) of a height in millimeters."""
    down, right = np.gradient(height * DENSITY / 1000)
    return np.stack([-right, down], axis=-1).astype(np.float32)


def light(rgb: Array) -> Array:
    return (rgb @ np.float32((0.2126, 0.7152, 0.0722))).astype(np.float32)


def fibres(shape: tuple[int, int], length: float, width: float, rng: np.random.Generator) -> Array:
    """Noise drawn out along x, mean 0 and standard deviation 1; ``length`` and ``width`` in pixels."""
    rows, cols = shape
    squeeze = max(1.0, length / max(width, 1.0))
    small = cloud((rows, int(cols / squeeze) + 4), width * 2.5, rng, 3)
    at = np.linspace(0, small.shape[1] - 1.001, cols)
    left = at.astype(int)
    share = (at - left).astype(np.float32)
    drawn = small[:, left] * (1 - share) + small[:, left + 1] * share
    return ((drawn - drawn.mean()) / drawn.std()).astype(np.float32)


def crop(scan: Scan, board: Board, out: tuple[int, int]) -> Layers:
    """The board as ``out`` (rows, columns) with its grain along x. Scans that run up the picture are turned."""
    if scan.name not in ("old_planks_02", "rough_wood"):
        return scan.crop(board.x, board.y, board.width, board.height, out)
    side = scan.colour.shape[1]
    upright = scan.crop(side - board.y - board.height, board.x, board.height, board.width, (out[1], out[0]))
    parts = [np.rot90(part).copy() for part in vars(upright).values()]
    parts[1] = np.stack([-parts[1][..., 1], parts[1][..., 0]], axis=-1)
    return Layers(*parts)


def coloured(layers: Layers, colour: Point, contrast: float, chroma: float = 0.45) -> Layers:
    """Moves the mean to ``colour`` (linear) and keeps ``chroma`` of the scan's own changes of hue."""
    value = light(layers.albedo)
    mean = layers.albedo.mean(axis=(0, 1))
    hue = (layers.albedo / value[..., None]) / (mean / light(mean))
    shade = (value / value.mean()) ** contrast
    out = np.float32(colour) * (shade / shade.mean())[..., None] * hue**chroma
    return Layers(np.clip(out, 0.03, 0.8), layers.slope, layers.occlusion, layers.rough, layers.height)


def repeated(layers: Layers, rng: np.random.Generator) -> Layers:
    """Cuts a strip ``FADE`` pixels too long to one that repeats, thread of grain by thread of grain."""
    rows, cols = layers.occlusion.shape
    keep = cols - FADE
    line = np.linspace(-0.6, 1.6, FADE)[None, :] + 0.32 * fibres((rows, FADE), 400, 3, rng)
    mask = ramp(line, 0.25, 0.75)
    parts = []
    for part in vars(layers).values():
        head, tail = part[:, :FADE], part[:, keep:]
        m = mask[..., None] if part.ndim == 3 else mask
        parts.append(np.concatenate([tail * (1 - m) + head * m, part[:, FADE:keep]], axis=1))
    return Layers(*parts)


def weathered(wood: Layers) -> Array:
    """Relief (millimeters) that the scans' smooth faces lack: the hard dark lines of the grain stand proud."""
    value = light(wood.albedo)
    lines = np.clip(1 - value / blur(value, 9), -0.3, 0.3)
    return 0.45 * lines


def grimy(layers: Layers, amount: float, rng: np.random.Generator) -> Layers:
    """Dust and handling: broad greyish stains, darker streaks along the grain, a few scuffs down to paler wood."""
    shape = layers.occlusion.shape
    stain = ramp(cloud(shape, 260, rng, 5), 0.0, 2.2) * 0.5 * amount
    streak = ramp(fibres(shape, 500, 7, rng) + 0.5 * cloud(shape, 300, rng, 3), 0.9, 2.6) * 0.45 * amount
    scuff = ramp(fibres(shape, 70, 2.2, rng) + 0.7 * cloud(shape, 200, rng, 3), 2.3, 3.6) * 0.4
    mean = layers.albedo.mean(axis=(0, 1))
    dust = np.float32((0.29, 0.245, 0.19))
    colour = layers.albedo * (1 - stain[..., None]) + dust * light(layers.albedo / mean)[..., None] * stain[..., None]
    colour = colour * (1 - streak[..., None] * np.float32((0.62, 0.66, 0.70)))
    colour = colour * (1 - scuff[..., None]) + np.float32((0.46, 0.35, 0.22)) * scuff[..., None]
    return Layers(colour, layers.slope, layers.occlusion, layers.rough, layers.height)


def with_nail_holes(layers: Layers, places: Sequence[tuple[float, float]], rng: np.random.Generator) -> Layers:
    """Pulled nails: a 4 mm hole, crushed fibre round it, and an iron stain drawn out along the grain."""
    rows, cols = layers.occlusion.shape
    y, x = np.mgrid[0:rows, 0:cols].astype(np.float32)
    dent = np.zeros((rows, cols), np.float32)
    wander = fibres((rows, cols), 120, 3, rng)
    for along, across in places:
        dx, dy = (x - along * cols), (y - across * rows)
        far = np.sqrt(dx**2 + (dy * rng.uniform(1.0, 1.25)) ** 2)
        hole = 1 - ramp(far, 2.2, 3.6)
        stain = np.exp(-np.abs(dx) / rng.uniform(16, 45) - (dy / rng.uniform(3.5, 6.5)) ** 2)
        stain = stain * np.clip(0.75 + 0.35 * wander, 0, 1)
        layers.albedo = layers.albedo * (1 - stain[..., None] * np.float32((0.50, 0.62, 0.70)))
        layers.albedo = layers.albedo * (1 - hole[..., None]) + np.float32((0.05, 0.045, 0.04)) * hole[..., None]
        layers.occlusion = layers.occlusion * (1 - 0.7 * hole)
        dent -= 1.6 * hole + 0.35 * np.exp(-((far / 7) ** 2))
    layers.slope = layers.slope + slope_of(dent)
    return layers


def painted(wood: Layers, rng: np.random.Generator) -> Layers:
    """Old white paint over the board: a neutral film that follows the grain, cracked and flaked off along it."""
    shape = wood.occlusion.shape
    relief = light(wood.albedo) / light(wood.albedo).mean()
    lines = fibres(shape, 260, 3, rng)
    patch = cloud(shape, 230, rng, 5)
    edge = np.abs(np.linspace(-1, 1, shape[0]))[:, None] ** 6
    field = lines * 0.55 + patch * 0.8 + 0.7 * edge - 0.35 * (relief - 1) / relief.std()
    gone = ramp(field, 1.72, 1.86)
    crack = ramp(-fibres(shape, 150, 1.6, rng) + 0.3 * patch, 2.0, 2.7) * (1 - gone)
    grime = 1 - 0.16 * ramp(cloud(shape, 300, rng, 5), -0.2, 2.2) - 0.07 * ramp(lines, 0.5, 2.5)
    film = PAINT * grime * np.clip(1 + 0.05 * (relief - 1) / relief.std(), 0.85, 1.1) * (1 - 0.55 * crack)
    m = gone[..., None]
    return Layers(
        film[..., None] * np.ones(3, np.float32) * (1 - m) + wood.albedo * m,
        wood.slope * (0.45 + 0.55 * m) + slope_of(0.35 * (1 - blur(gone, 0.7)) - 0.25 * crack),
        wood.occlusion * (1 - 0.3 * crack),
        0.58 * (1 - gone) + wood.rough * gone,
        wood.height,
    )


def fresh_wood(scan: Scan, shape: tuple[int, int], rng: np.random.Generator) -> Layers:
    """Torn wood, grain along x: pale fibre with the darker, pinker latewood of the rings, stringy and matt."""
    rows, cols = shape
    big = (rows, cols)
    split = Board("rough_wood", 0, 2350, 4096, 900, (1, 1, 1))
    base = [np.concatenate([p, p, p], axis=1) for p in vars(crop(scan, split, (rows, 1024))).values()]
    base = [part[:, :cols] for part in base]
    value = light(base[0])
    fine = np.clip(value / blur(value, 6), 0.55, 1.4)
    bow = np.cumsum(cloud((1, cols), 500, rng, 2)[0]) * 0.035
    at = np.arange(rows)[:, None] + bow[None, :] + 1.2 * cloud(big, 160, rng, 3)
    ring = (at / rng.uniform(9, 11) + 0.8 * np.sin(at / 31)) % 1.0
    late = ramp(ring, 0.45, 0.93) * (1 - ramp(ring, 0.95, 1.0))
    string, thread = fibres(big, 190, 1.7, rng), fibres(big, 60, 1.1, rng)
    lifted = ramp(fibres(big, 150, 4, rng) + 0.4 * thread, 0.9, 2.0)
    shade = fine**0.55 * (1 + 0.075 * string + 0.05 * thread + 0.10 * lifted)
    early, dark = np.float32((0.565, 0.432, 0.268)), np.float32((0.405, 0.262, 0.140))
    colour = early * (1 - 0.62 * late[..., None]) + dark * 0.62 * late[..., None]
    rise = 0.16 * string + 0.07 * thread + 0.55 * lifted - 0.12 * late
    return Layers(
        (colour * np.clip(shade, 0.5, 1.35)[..., None]).astype(np.float32),
        0.8 * base[1] + slope_of(rise) * np.float32((0.6, 0.75)),
        np.clip(base[2] * (1 - 0.18 * ramp(-string, 0.8, 2.2)), 0, 1),
        np.full(big, 0.93, np.float32),
        rise.astype(np.float32),
    )


def torn_ends(shape: tuple[int, int], rng: np.random.Generator) -> Layers:
    """Where fibre broke across: a brush of short ends, pale, with dark gaps between the bundles."""
    tuft, hair = cloud(shape, 13, rng, 3), cloud(shape, 4, rng, 2)
    gap = ramp(-tuft - 0.8 * hair, 1.5, 3.2)
    shade = 1 + 0.09 * tuft + 0.13 * hair
    colour = np.float32((0.50, 0.372, 0.225)) * (np.clip(shade, 0.55, 1.35) * (1 - 0.5 * gap))[..., None]
    rise = 0.7 * tuft + 0.32 * hair - 0.8 * gap
    return Layers(
        colour,
        0.8 * slope_of(blur(rise, 0.7)),
        1 - 0.5 * gap,
        np.full(shape, 0.95, np.float32),
        rise.astype(np.float32),
    )


def sawn_end(shape: tuple[int, int], pith: Point, ring: float, rng: np.random.Generator) -> Layers:
    """End grain: growth rings about ``pith`` (pixels), thin dark latewood, saw marks, checks, and years of dirt."""
    y, x = np.mgrid[0 : shape[0], 0 : shape[1]].astype(np.float32)
    dx, dy = x - pith[0], y - pith[1]
    far = np.hypot(dx, dy) + 1.1 * cloud(shape, 60, rng, 3)
    steps = np.cumsum(ring * np.clip(rng.lognormal(0, 0.28, 900), 0.55, 1.9))
    index = np.clip(np.searchsorted(steps, far), 1, len(steps) - 1)
    share = (far - steps[index - 1]) / (steps[index] - steps[index - 1])
    late = ramp(share, 0.35, 0.92) * (1 - ramp(share, 0.93, 1.0) * 0.8)
    angle = np.arctan2(dy, dx) * np.hypot(*pith)
    rays = np.interp(angle.ravel(), np.linspace(-4000, 4000, 9000), blur(rng.normal(size=(1, 9000)), 1.0)[0])
    rays = rays.reshape(shape).astype(np.float32)
    check = ramp(rays, 0.92, 1.25) * ramp(cloud(shape, 50, rng, 3), -0.1, 0.8)
    saw = np.sin((x * 0.35 + y) * 0.9 + 2 * cloud(shape, 80, rng, 2)) * ramp(cloud(shape, 60, rng, 3), -0.8, 1.2)
    early, dark = np.float32((0.300, 0.222, 0.142)), np.float32((0.165, 0.108, 0.064))
    colour = early * (1 - late[..., None]) + dark * late[..., None]
    grime = 1 - 0.30 * ramp(cloud(shape, 70, rng, 5), -0.3, 1.8)
    grime = grime * (1 + 0.05 * saw + 0.05 * rays) * (1 - 0.62 * check)
    rise = 0.10 * late + 0.05 * saw - 0.7 * check
    return Layers(
        (colour * grime[..., None]).astype(np.float32),
        slope_of(rise),
        1 - 0.5 * check,
        np.full(shape, 0.9, np.float32),
        rise.astype(np.float32),
    )


def ply_edge(shape: tuple[int, int], rng: np.random.Generator) -> Layers:
    """The sawn edge of a five-ply sheet, 13 mm in the middle of the strip: plies along and across, dark glue lines."""
    rows, cols = shape
    depth = (np.arange(rows)[:, None] - rows / 2) / (13 * DENSITY / 1000) + 0.5
    depth = np.clip(depth + 0.012 * cloud((1, cols), 220, rng, 2), 0, 0.999) * 5
    across = (depth.astype(int) % 2 == 1).astype(np.float32)
    glue = 1 - ramp(np.abs(depth - np.round(depth)), 0.03, 0.17)
    pores, lines = cloud(shape, 4, rng, 2), fibres(shape, 90, 1.3, rng)
    shade = 1 + across * (0.16 * pores - 0.16) + (1 - across) * 0.10 * lines
    void = ramp(cloud(shape, 40, rng, 3), 2.2, 2.6) * across
    colour = np.float32((0.335, 0.243, 0.150)) * (shade * (1 - 0.5 * glue) * (1 - 0.6 * void))[..., None]
    rise = 0.12 * across * pores + 0.1 * lines * (1 - across) - 0.15 * glue - 0.8 * void
    return Layers(
        colour.astype(np.float32),
        slope_of(rise),
        1 - 0.5 * void,
        np.full(shape, 0.88, np.float32),
        rise.astype(np.float32),
    )


def rust(shape: tuple[int, int], rng: np.random.Generator) -> Layers:
    """An old bright nail: brown rust, paler and more orange where it flowers."""
    spots = ramp(cloud(shape, 14, rng, 4), -0.4, 1.4)[..., None]
    colour = np.float32((0.085, 0.056, 0.042)) * (1 - spots) + np.float32((0.175, 0.083, 0.044)) * spots
    rise = 0.12 * cloud(shape, 7, rng, 3)
    return Layers(
        colour.astype(np.float32),
        slope_of(rise),
        np.ones(shape, np.float32),
        np.full(shape, 0.82, np.float32),
        rise.astype(np.float32),
    )


def veneer(scan: Scan, shape: tuple[int, int], rng: np.random.Generator) -> Layers:
    """The face of construction plywood, from a hardwood veneer: its fine grain, and the wide waves of peeled fir."""
    rows, cols = shape
    wood = scan.crop(0, 200, 4096, 4096 * rows / cols * 1.4, shape)
    y, x = np.mgrid[0:rows, 0:cols].astype(np.float32)
    wave = y / 62 + 1.15 * cloud((rows, cols // 5 + 2), 90, rng, 2)[:, (x[0] / 5).astype(int)]
    ring = blur(wave, 2) % 1.0
    late = ramp(ring, 0.35, 0.93) * (1 - ramp(ring, 0.95, 1.0))
    wood = coloured(wood, (0.345, 0.255, 0.158), 0.8)
    wood.albedo = wood.albedo * (1.06 - late[..., None] * np.float32((0.20, 0.30, 0.38)))
    wood.slope = wood.slope * 0.8 + slope_of(0.08 * late)
    return grimy(wood, 0.8, rng)


def paint_atlas(out: Path, cache: Path, seed: int, pillow: Path) -> None:
    rng = np.random.default_rng(seed)
    albedo = np.full((ATLAS, ATLAS, 3), 0.25, np.float32)
    slope = np.zeros((ATLAS, ATLAS, 2), np.float32)
    occlusion, rough = np.ones((ATLAS, ATLAS), np.float32), np.full((ATLAS, ATLAS), 0.9, np.float32)

    def place(name: str, layers: Layers) -> None:
        region = REGIONS[name]
        cell = (
            slice(region.y - GUTTER, region.y + region.height + GUTTER),
            slice(region.x - GUTTER, region.x + region.width + GUTTER),
        )
        maps = (albedo, slope, occlusion, rough)
        for target, part in zip(maps, (layers.albedo, layers.slope, layers.occlusion, layers.rough), strict=True):
            rest = [(0, 0)] * (part.ndim - 1)
            part = np.pad(part, [(0, 0), (GUTTER, GUTTER), *rest[1:]], mode="wrap" if name in WRAPPED else "edge")
            target[cell] = np.pad(part, [(GUTTER, GUTTER), *rest], mode="edge")

    scans = sorted({board.scan for board in BOARDS.values()})
    for scan_name in scans:
        scan = Scan(scan_name, cache)
        for name, board in BOARDS.items():
            if board.scan != scan_name:
                continue
            region = REGIONS[name]
            wood = coloured(crop(scan, board, (region.height, region.width + FADE)), board.colour, board.contrast)
            wood.slope = 1.5 * wood.slope + slope_of(weathered(wood))
            wood = grimy(wood, {"stud_a": 0.35, "stud_b": 0.7}.get(name, 1.0), rng)
            if name == "painted":
                wood = painted(wood, rng)
            wood = repeated(wood, rng)
            if name in ("painted", "board"):
                pairs = [(k / 4 + rng.uniform(0.06, 0.2), side) for k in range(4) for side in (0.2, 0.8)]
                wood = with_nail_holes(wood, [(u, v + rng.uniform(-0.06, 0.06)) for u, v in pairs], rng)
            wood.rough = np.clip(wood.rough, 0.55, 1) if name == "painted" else np.clip(wood.rough, 0.72, 1)
            place(name, wood)
        del scan

    def size(name: str) -> tuple[int, int]:
        return REGIONS[name].height, REGIONS[name].width

    scan = Scan("rough_wood", cache)
    place("fresh", repeated(fresh_wood(scan, (size("fresh")[0], PERIOD + FADE), rng), rng))
    del scan
    place("veneer", veneer(Scan("plywood", cache), size("veneer"), rng))
    place("end_joist", sawn_end(size("end_joist"), (150, 330), 3.4, rng))
    place("end_a", sawn_end(size("end_a"), (30, 130), 4.6, rng))
    place("end_b", sawn_end(size("end_b"), (190, -90), 2.9, rng))
    place("rust", rust(size("rust"), rng))
    place("torn", torn_ends(size("torn"), rng))
    place("ply_edge", repeated(ply_edge((size("ply_edge")[0], PERIOD + FADE), rng), rng))

    steep = np.maximum(np.linalg.norm(slope, axis=2, keepdims=True) / 1.8, 1)
    normal = np.dstack([slope / steep, np.ones((ATLAS, ATLAS), np.float32)])
    normal /= np.linalg.norm(normal, axis=2, keepdims=True)
    orm = np.dstack([occlusion, rough, np.zeros((ATLAS, ATLAS), np.float32)])
    colour = to_srgb(np.clip(albedo, ALBEDO_RANGE[0], ALBEDO_RANGE[1]))
    save_maps(out, {"albedo": (colour, 93), "normal": (normal * 0.5 + 0.5, 93), "orm": (orm, 88)}, pillow)


def save_maps(out: Path, maps: dict[str, tuple[Array, int]], pillow: Path) -> None:
    """Writes stored values (0..1, top row first) as JPEGs with full colour resolution."""
    code = (
        "import sys; from pathlib import Path; from PIL import Image; raw, out, side, quality = sys.argv[1:]; "
        "Image.frombytes('RGB', (int(side),) * 2, Path(raw).read_bytes())"
        ".save(out, quality=int(quality), subsampling=0, optimize=True)"
    )
    with tempfile.TemporaryDirectory() as folder:
        for name, (pixels, quality) in maps.items():
            raw = Path(folder) / name
            raw.write_bytes((np.clip(pixels, 0, 1) * 255 + 0.5).astype(np.uint8).tobytes())
            command = [pillow, "-c", code, raw, out / f"{SLOT}_{name}.jpg", ATLAS, quality]
            subprocess.run([str(part) for part in command], check=True)


# --- surfaces and texture coordinates ------------------------------------------------------------------------


@dataclass(frozen=True)
class Surface:
    """What a triangle shows.

    ``strip`` names a region laid along the grain on the plane ``normal``; None is torn wood, laid on whichever plane is
    nearest. ``way`` is the direction of the texture along the grain, ``slide`` moves it across (millimeters)."""

    normal: tuple[float, float, float] = (0, 0, 1)
    strip: str | None = None
    way: int = 1
    slide: float = 0.0
    grain: int = 0  # the axis the fibre runs along


@dataclass
class Part:
    """A finished mesh with atlas pixels (y down) for each triangle's corners, and which triangles are painted."""

    points: Array
    triangles: Array
    normals: Array
    pixels: Array
    finish: Array
    torn: Array  # which triangles are broken wood

    @staticmethod
    def joined(parts: Sequence[Part]) -> Part:
        starts = np.cumsum([0, *(len(part.points) for part in parts)])
        return Part(
            np.concatenate([part.points for part in parts]),
            np.concatenate([part.triangles + start for part, start in zip(parts, starts, strict=False)]),
            np.concatenate([part.normals for part in parts]),
            np.concatenate([part.pixels for part in parts]),
            np.concatenate([part.finish for part in parts]),
            np.concatenate([part.torn for part in parts]),
        )

    def moved(self, matrix: Matrix) -> Part:
        turn, shift = np.array(matrix.to_3x3()), np.array(matrix.translation)
        return Part(
            self.points @ turn.T + shift, self.triangles, self.normals @ turn.T, self.pixels, self.finish, self.torn
        )


def with_bmesh(solid: Solid, change: Callable[[bmesh.types.BMesh], None]) -> Solid:
    """Runs ``change`` on the mesh; the faces it cuts keep their tags."""
    mesh = bpy.data.meshes.new("work")
    mesh.from_pydata(solid.points.tolist(), [], solid.triangles.tolist())
    mesh.attributes.new("tag", "INT", "FACE").data.foreach_set("value", solid.tags.astype(np.int32))
    edit = bmesh.new()
    edit.from_mesh(mesh)
    change(edit)
    bmesh.ops.triangulate(edit, faces=[f for f in edit.faces if len(f.verts) > 3])
    edit.to_mesh(mesh)
    edit.free()
    result = Solid.of(mesh)
    bpy.data.meshes.remove(mesh)
    return without_flaps(result)


def without_flaps(solid: Solid) -> Solid:
    """A thin tip can end as two triangles back to back: both go, and what is left is still closed."""
    corners = np.sort(solid.triangles, axis=1)
    _, twin, times = np.unique(corners, axis=0, return_inverse=True, return_counts=True)
    return solid.only(times[twin.reshape(-1)] == 1)


def split_at(solid: Solid, places: Sequence[tuple[int, float]]) -> Solid:
    """Lays edges along the planes (axis, coordinate), so that texture may jump there."""

    def cut(edit: bmesh.types.BMesh) -> None:
        for axis, place in places:
            normal = Vector((0, 0, 0))
            normal[axis] = 1
            everything = [*edit.verts, *edit.edges, *edit.faces]
            bmesh.ops.bisect_plane(edit, geom=everything, dist=0.05, plane_co=normal * place, plane_no=normal)

        bmesh.ops.dissolve_degenerate(edit, dist=0.02, edges=edit.edges[:])

    return with_bmesh(solid, cut)


def skinned(solid: Solid, surfaces: Sequence[Surface], start: float, sharp: float) -> Part:
    """Lays the atlas on a mesh. Strips repeat from ``start`` (millimeters along the grain) on."""
    span = PERIOD_MM
    low, high = solid.points[:, 0].min(), solid.points[:, 0].max()
    solid = split_at(solid, [(0, start + k * span) for k in range(-3, 4) if low < start + k * span < high])
    if any(surface.strip == "veneer" for surface in surfaces):
        solid = split_at(solid, [(1, 0.0)])
    normals = solid.normals()
    corners = solid.points[solid.triangles]
    middles = corners.mean(axis=1)
    extent = np.ptp(solid.points, axis=0)
    pixels = np.empty((len(corners), 3, 2))
    scale = DENSITY / 1000
    for f, (normal, corner, middle) in enumerate(zip(normals, corners, middles, strict=True)):
        surface = surfaces[solid.tags[f]]
        facing = float(normal @ np.array(surface.normal))
        if surface.strip and facing > 0.3:
            pixels[f] = _on_strip(surface, corner, middle, start)
            continue
        axis = surface.grain
        others = [k for k in range(3) if k != axis]
        if abs(normal[axis]) > 0.72:  # fibre broken across
            region = REGIONS["torn"]
            wide, tall = others if extent[others[0]] > extent[others[1]] else others[::-1]
            u = corner[:, wide] * math.copysign(1, normal[axis])
            turn = 1 if (wide, tall) == (others[0], others[1]) else -1
            v = corner[:, tall] * turn
            pixels[f, :, 0] = _folded(u, region.width / scale, 40) * scale + region.x
            pixels[f, :, 1] = region.y + region.height - _folded(v, region.height / scale, 40) * scale
            continue
        out = max(others, key=lambda k: abs(normal[k]))
        side = next(k for k in others if k != out)
        # Along the grain, up across it: right-handed about the outward axis.
        order = 1 if (axis, side, out) in ((0, 1, 2), (1, 2, 0), (2, 0, 1)) else -1
        region = REGIONS["fresh"]
        turns = math.floor((middle[axis] - start) / span) if axis == 0 else 0
        u = (corner[:, axis] - start) / span - turns if axis == 0 else (corner[:, axis] + 500) / span
        v = corner[:, side] * order * math.copysign(1, normal[out]) + 17.0 * out
        pixels[f, :, 0] = region.x + np.clip(u, 0, 1) * region.width
        pixels[f, :, 1] = region.y + region.height - _folded(v, region.height / scale, 26) * scale
    finish = np.array([surfaces[tag].strip == "painted" for tag in solid.tags]) & (
        np.einsum("ij,ij->i", normals, np.array([surfaces[tag].normal for tag in solid.tags], float)) > 0.3
    )
    torn = np.array([surfaces[tag].strip is None for tag in solid.tags])
    return Part(solid.points, solid.triangles, shading(solid, torn, sharp), pixels, finish, torn)


def shading(solid: Solid, torn: Array, sharp: float) -> Array:
    """A normal for each corner of each triangle: torn wood smooth over edges flatter than ``sharp`` degrees, worked
    faces flat, or the eased arrises would shade a whole face like a cushion."""
    smooth, flat = corner_normals(solid, sharp), corner_normals(solid, 9)
    return np.where(torn[:, None, None], smooth, flat)


def _folded(value: Array, room: float, margin: float) -> Array:
    """Moves a triangle's coordinate into ``room`` millimeters by whole steps, with ``margin`` for what hangs over."""
    step = room - margin
    middle = float(value.min() + value.max()) / 2
    return np.clip(value - math.floor(middle / step) * step + margin / 2, 0, room)


def _on_strip(surface: Surface, corner: Array, middle: Array, start: float) -> Array:
    region = REGIONS[surface.strip]
    scale = DENSITY / 1000
    normal = Vector(surface.normal)
    if surface.strip.startswith("end_"):  # a sawn end: its long side along the region's
        across = Vector((0, 1, 0)) * normal.x if abs(normal.x) > 0.5 else Vector((1, 0, 0))
        u = corner @ np.array(across) * scale + region.width / 2
    else:
        across = Vector((1, 0, 0)) * surface.way
        if surface.strip == "ply_edge" and abs(normal.x) > 0.5:
            across = Vector((0, 1, 0)) * normal.x
        u = corner @ np.array(across)
        if surface.strip in WRAPPED and abs(across.x) > 0.5:
            share = (corner[:, 0] - start) / PERIOD_MM - math.floor((middle[0] - start) / PERIOD_MM)
            u = (share if surface.way > 0 else 1 - share) * region.width
        else:
            u = u * scale + region.width / 2
    upward = np.array(normal.cross(across))
    v = corner @ upward
    if surface.strip == "veneer":  # two sheets of veneer edge to edge, the second turned end for end
        half = region.height / 2
        up = middle @ upward > 0
        v = v * scale - half if up else -v * scale - half
        u = u if up else region.width - u
    else:
        v = (v + surface.slide) * scale
    return np.stack(
        [region.x + np.clip(u, 0, region.width), region.y + np.clip(region.height / 2 - v, 0, region.height)], axis=1
    )


# --- sticks --------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Break:
    """How an end broke. ``reach`` is the length of the tears in millimeters, ``toward`` the side that was pulled, where
    they are longest (y, z), ``cracks`` how many short splits run on into the stick."""

    reach: float = 110
    toward: tuple[float, float] = (1, 0.2)
    bundle: tuple[float, float] = (6.5, 26)  # thickness and width of a bundle of fibres
    cracks: int = 4


@dataclass(frozen=True)
class Split:
    """A split from an end into the stick, on the line ``at`` (millimeters across), opened by ``spread``."""

    at: float
    depth: float
    spread: float


@dataclass(frozen=True)
class Stick:
    """A length of timber. Faces are listed top, bottom, +y, -y; None is torn wood."""

    length: float
    width: float
    thick: float
    faces: tuple[str | None, str | None, str | None, str | None]
    left: Break | None = None  # None is a sawn end
    right: Break | None = None
    end: str = "end_a"
    round: float = 3.0
    step: float = 2.3
    wear: float = 1.0  # dents along the arrises
    split: Split | None = None
    lost: tuple[float, float] | None = None  # the side beyond y is gone over this length at the right end
    bow: float = 0.0  # rise in the middle, to the side (+y)
    twist: float = 0.0  # degrees from end to end
    planes: int = 4  # strips across the wide faces of the far version


def smooth(value: Array) -> Array:
    value = np.clip(value, 0, 1)
    return value * value * (3 - 2 * value)


class Noise:
    """Smooth noise in space, about -1 to 1."""

    def __init__(self, rng: random.Random) -> None:
        self.shift = Vector([rng.uniform(-400, 400) for _ in range(3)])

    def __call__(self, points: Array, scale: Point) -> Array:
        points = points / np.array(scale)
        return np.array([noise.noise(Vector(p) + self.shift) for p in points.tolist()]) * 1.5


class TornEnd:
    """The lengths at which the fibres of one end broke, over the cross-section."""

    def __init__(self, plan: Break, stick: Stick, rng: random.Random) -> None:
        self.rng = rng
        half = np.array((stick.width, stick.thick)) / 2
        lean = rng.uniform(-0.5, 0.5) + (math.pi / 2 if rng.random() < 0.25 else 0)
        self.turn = np.array(((math.cos(lean), math.sin(lean)), (-math.sin(lean), math.cos(lean))))  # t, r
        thin, wide = plan.bundle
        self.scale = np.array((wide, thin))
        count = max(3, round(4 * half[0] * half[1] / (thin * wide) * 1.1))
        self.sites = np.array([(rng.uniform(-1, 1) * half[0], rng.uniform(-1, 1) * half[1]) for _ in range(count)])
        pull = np.array(plan.toward) / np.linalg.norm(plan.toward)
        share = np.clip((self.sites @ pull) / (np.abs(pull) @ half) / 2 + 0.5, 0, 1)
        own = np.array([min(rng.expovariate(1 / 0.30), 1.0) for _ in range(count)])
        self.base = plan.reach * 0.62 * share**1.7
        self.tongue = plan.reach * own * (0.30 + 0.70 * share)
        self.point = np.array([rng.uniform(0.25, 1.0) for _ in range(count)])
        away = self.sites / half
        self.bend = away / np.maximum(np.linalg.norm(away, axis=1, keepdims=True), 0.3)
        self.bend *= np.array([[rng.uniform(-0.01, 0.055)] for _ in range(count)])
        self.fuzz = Noise(rng)
        self.lines = []
        for _ in range(plan.cracks):
            place = np.array((rng.uniform(-0.9, 0.9) * half[0], rng.uniform(-0.8, 0.8) * half[1]))
            self.lines.append((place, rng.uniform(0.5, 1.6) * wide, rng.uniform(0.35, 1.3) * plan.reach))

    def nearest(self, across: Array) -> tuple[Array, Array]:
        away = ((across[:, None] - self.sites[None]) @ self.turn.T) / self.scale
        far = np.linalg.norm(away, axis=2)
        cell = far.argmin(axis=1)
        return cell, far[np.arange(len(cell)), cell]

    def lengths(self, across: Array, step: float) -> Array:
        cell, far = self.nearest(across)
        out = self.base[cell] + self.tongue[cell] * (1 - self.point[cell] * np.clip(far, 0, 1))
        flat = np.column_stack([across, np.zeros(len(across))])
        out += 4.5 * self.fuzz(flat, (3.1, 3.1, 1)) + 5 * self.fuzz(flat, (9, 9, 1))
        for place, wide, deep in self.lines:
            along, through = ((across - place) @ self.turn.T).T
            hit = (np.abs(through) < step * 0.55) & (np.abs(along) < wide)
            out[hit] -= deep * (1 - (along[hit] / wide) ** 2)
        return out


def cross_lines(size: float, step: float, edge: float) -> Array:
    count = max(2, round((size - 2 * edge) / step))
    return np.array([-size / 2, *np.linspace(-size / 2 + edge, size / 2 - edge, count + 1), size / 2])


def loft(ys: Array, zs: Array, across: Array, lefts: Array, rights: Array, rings: Sequence[Array]) -> Solid:
    """The solid between two height fields over a grid of the cross-section, with ``rings`` of its skin between, each
    the places of all lines of the grid along the stick.

    Tags: 0 to 3 the faces top, bottom, +y, -y; 4 the left end, 5 the right one."""
    ny, nz, count = len(ys), len(zs), len(across)
    loop = [(y, 0) for y in range(ny)] + [(ny - 1, z) for z in range(1, nz)]
    loop += [(y, nz - 1) for y in range(ny - 2, -1, -1)] + [(0, z) for z in range(nz - 2, 0, -1)]
    rim = np.array([y * nz + z for y, z in loop])
    sides = [1 if z == z2 == 0 else 0 if z == z2 == nz - 1 else 2 if y == y2 == ny - 1 else 3
             for (y, z), (y2, z2) in zip(loop, loop[1:] + loop[:1], strict=True)]  # fmt: skip
    points = [np.column_stack([lefts, across]), np.column_stack([rights, across])]
    points += [np.column_stack([ring[rim], across[rim]]) for ring in rings]
    rows = [rim, *(2 * count + j * len(rim) + np.arange(len(rim)) for j in range(len(rings))), count + rim]
    triangles, tags = [], []
    for low, high in itertools.pairwise(rows):
        for p, side in enumerate(sides):
            q = (p + 1) % len(rim)
            triangles += [(low[p], low[q], high[q]), (low[p], high[q], high[p])]
            tags += [side, side]
    for right in (0, 1):
        for y in range(ny - 1):
            for z in range(nz - 1):
                a, b, c, d = (right * count + i * nz + k for i, k in ((y, z), (y + 1, z), (y + 1, z + 1), (y, z + 1)))
                pair = [(a, b, c), (a, c, d)] if (y + z) % 2 else [(a, b, d), (b, c, d)]
                triangles += pair if right else [t[::-1] for t in pair]
                tags += [4 + right] * 2
    return Solid(np.concatenate(points), np.array(triangles), np.array(tags))


@dataclass
class Carved:
    """A stick in full detail and as a few planes, and what their triangles show."""

    fine: Solid
    plain: Solid
    surfaces: list[Surface]
    squeeze: tuple[Array, Array]


def carve(stick: Stick, seam: float, rng: random.Random) -> Carved:
    ys, zs = (cross_lines(size, stick.step, stick.round) for size in (stick.width, stick.thick))
    ny, nz = len(ys), len(zs)
    across = np.array([(y, z) for y in ys for z in zs])
    half = np.array((stick.width, stick.thick)) / 2
    for y in (0, ny - 1):  # ease the arrises
        for z in (0, nz - 1):
            across[y * nz + z] -= np.sign(across[y * nz + z]) * stick.round * 0.29
    torn = [TornEnd(plan, stick, rng) if plan else None for plan in (stick.left, stick.right)]
    flat = np.column_stack([across, np.zeros(len(across))])
    ends = [end.lengths(across, stick.step) if end else 0.35 * Noise(rng)(flat, (12, 12, 1)) for end in torn]
    if stick.lost:
        at, gone = stick.lost
        wander = 3.0 * Noise(rng)(flat, (9, 14, 1))
        ends[1] = np.where(across[:, 0] + 0.25 * across[:, 1] + wander > at, ends[1] * 0.8 - gone, ends[1])
    solid_ends = [end.copy() for end in ends]
    if stick.split:
        column = np.abs(ys - stick.split.at).argmin()
        ends[1 if stick.right else 0].reshape(ny, nz)[column] = -stick.split.depth
    lefts = -stick.length / 2 + ends[0].max() - ends[0]
    rights = stick.length / 2 - ends[1].max() + ends[1]

    # Every line along the stick divides its own length evenly, so no ring folds over.
    steps = max(4, round(stick.length / 20))
    rings = [lefts + (rights - lefts) * k / steps for k in range(1, steps)]
    fine = finer(loft(ys, zs, across, lefts, rights, rings), 40.0)
    fine.points = worn(fine, stick, rng, torn, half)

    few_ys = np.linspace(-half[0], half[0], stick.planes + 1)
    if stick.lost:
        few_ys = np.array([-half[0], -half[0] / 2, stick.lost[0] - 7, stick.lost[0] + 7, half[0]])
    few_zs = np.array([-half[1], half[1]])
    few = np.array([(y, z) for y in few_ys for z in few_zs])
    far_ends = []
    for end in solid_ends:
        count = 4 if stick.lost else max(6, len(end) // 14)
        for_each = [np.argsort((((across - spot) / half) ** 2).sum(axis=1))[:count] for spot in few]
        far_ends.append(np.array([np.quantile(end[near], 0.88) for near in for_each]) - end.max())
    few_lefts, few_rights = -stick.length / 2 - far_ends[0], stick.length / 2 + far_ends[1]
    rings = []
    if seam < stick.length / 2 or stick.bow:
        rings = [np.minimum(seam if seam < stick.length / 2 else 0.0, few_rights - 15)]
    plain = loft(few_ys, few_zs, few, few_lefts, few_rights, rings)

    normals = ((0, 0, 1), (0, 0, -1), (0, 1, 0), (0, -1, 0))
    surfaces = []
    for normal, strip in zip(normals, stick.faces, strict=True):
        room = 0.0
        if strip:
            size = stick.width if normal[2] else stick.thick
            room = max(REGIONS[strip].height * 1000 / DENSITY - size, 0) / 2 - 0.5
        surfaces.append(Surface(normal, strip, rng.choice((-1, 1)), rng.uniform(-room, room) if room > 0 else 0.0))
    for side, end in ((-1, torn[0]), (1, torn[1])):
        surfaces.append(Surface((side, 0, 0), None if end else stick.end))
    return Carved(fine, plain, surfaces, squeeze_map(stick, lefts, rights))


def shaped(points: Array, stick: Stick, back: bool = False) -> Array:
    """Gives a straight stick its bow and twist, or takes them ``back``."""
    share = points[:, 0] / stick.length
    angle = np.radians(stick.twist) * share * (-1 if back else 1)
    rise = stick.bow * (1 - 4 * share**2)
    y, z = points[:, 1] - (rise if back else 0), points[:, 2]
    y, z = y * np.cos(angle) - z * np.sin(angle), y * np.sin(angle) + z * np.cos(angle)
    return np.column_stack([points[:, 0], y + (0 if back else rise), z])


def thinned(solid: Solid, count: int) -> Solid:
    """Blender's edge collapse down to ``count`` triangles. The mesh stays closed and triangles keep their tags."""
    mesh = bpy.data.meshes.new("work")
    mesh.from_pydata(solid.points.tolist(), [], solid.triangles.tolist())
    mesh.attributes.new("tag", "INT", "FACE").data.foreach_set("value", solid.tags.astype(np.int32))
    item = bpy.data.objects.new("work", mesh)
    bpy.context.scene.collection.objects.link(item)
    change = item.modifiers.new("fewer", "DECIMATE")
    change.ratio = count / len(solid.triangles)
    result = Solid.of(item.evaluated_get(bpy.context.evaluated_depsgraph_get()).to_mesh())
    bpy.data.objects.remove(item)
    bpy.data.meshes.remove(mesh)
    return without_flaps(result)


def squeeze_map(stick: Stick, lefts: Array, rights: Array) -> tuple[Array, Array]:
    """Places along the stick, and where they lie while its triangles are chosen.

    The edge collapse weighs errors by area, so a long plain face would take every triangle from the ends. For it the
    plain length is squeezed."""
    near = 25.0
    places = [lefts.min() - 1, np.sort(lefts)[-3:].max() + near]
    shares = [1.0]
    plain = rights.min() - near
    if stick.split or stick.lost:  # the long walls inside, and what is left beside them
        plain = np.sort(rights)[-len(rights) // 3] - 160
        shares += [0.12, 0.3]
        places.append(rights.min() - near)
    else:
        shares.append(0.1)
    places += [max(plain, places[-1] + 1), rights.max() + 1]
    shares.append(1.0)
    squeezed = np.concatenate([[0], np.cumsum(np.diff(places) * shares)])
    return np.array(places), squeezed


def finer(solid: Solid, longest: float) -> Solid:
    """Halves edges until none is longer than ``longest``."""
    points = [tuple(p) for p in solid.points.tolist()]
    faces = list(zip(solid.triangles.tolist(), solid.tags.tolist(), strict=True))
    whole = []
    halves: dict[tuple[int, int], int] = {}

    def halfway(a: int, b: int) -> int | None:
        if math.dist(points[a], points[b]) <= longest:
            return None
        key = (min(a, b), max(a, b))
        if key not in halves:
            halves[key] = len(points)
            points.append(tuple((p + q) / 2 for p, q in zip(points[a], points[b], strict=True)))
        return halves[key]

    while faces:
        (a, b, c), tag = faces.pop()
        # The longest edge first, whichever triangle asks: two neighbours always cut their edge at the same point.
        a, b, c = max(((a, b, c), (b, c, a), (c, a, b)), key=lambda t: math.dist(points[t[0]], points[t[1]]))
        middle = halfway(a, b)
        if middle is None:
            whole.append(((a, b, c), tag))
        else:
            faces += [((a, middle, c), tag), ((middle, b, c), tag)]
    return Solid(np.array(points), np.array([t for t, _ in whole]), np.array([tag for _, tag in whole]))


def worn(
    solid: Solid,
    stick: Stick,
    rng: random.Random,
    torn: Sequence[TornEnd | None],
    half: Array,
) -> Array:
    """Everything that is not straight: dents, wandering grain, tears that lean out, the gape of a split."""
    points = solid.points
    x, across = points[:, 0], points[:, 1:]
    fresh = np.zeros(len(points), bool)
    fresh[solid.triangles[solid.tags > 3]] = True
    skin = np.zeros(len(points), bool)
    skin[solid.triangles[solid.tags <= 3]] = True
    inside = half - np.abs(across)  # how deep below each pair of faces
    move = np.zeros_like(across)

    # The grain wanders: what is inside moves freely, a face only along itself.
    for k in range(2):
        drift = Noise(rng)(points, 150) * 3.2 + Noise(rng)(points, (45, 20, 20)) * 0.9
        move[:, k] += drift * smooth(inside[:, k] / (0.45 * half[k]))
        ridge = Noise(rng)(points, (48, 4.5, 4.5)) * 0.9
        move[:, k] += ridge * (fresh & ~skin) * smooth(inside[:, k] / 3)
        swell = Noise(rng)(points, 160) * 0.12 * stick.wear
        move[:, k] += np.sign(across[:, k]) * swell * (inside[:, k] < 0.01)

    # Knocks along the arrises.
    corner = np.sign(across) + (np.sign(across) == 0)
    near = np.hypot(*np.maximum(inside, 0).T)
    key = np.column_stack([x, corner * 300])
    often = 0.62 - 0.35 * Noise(rng)(key, (330, 100, 100))
    knock = np.maximum(Noise(rng)(key, (47, 100, 100)) - often, 0) * 11
    knock += np.maximum(Noise(rng)(key, (14, 100, 100)) - often, 0) * 5
    size = min(12.0, half.min())
    move -= corner * (np.minimum(knock * stick.wear, 0.4 * half.min()) * np.clip(1 - near / size, 0, 1))[:, None]

    # Tears lean out of the break, the more the longer they are.
    for side, end, plan in ((-1, torn[0], stick.left), (1, torn[1], stick.right)):
        if end is None:
            continue
        beyond = np.maximum(x * side - stick.length / 2 + plan.reach, 0)
        cell, _ = end.nearest(across)
        move += end.bend[cell] * (beyond * smooth(beyond / 90))[:, None]
    if stick.split:
        side = 1 if stick.right else -1
        root = side * (stick.length / 2) - side * stick.split.depth
        share = np.clip((x - root) * side / stick.split.depth, 0, 1.3)
        move[:, 0] += np.sign(across[:, 0] - stick.split.at) * stick.split.spread / 2 * share**1.5
    out = points.copy()
    out[:, 1:] += move
    return out


def stick_versions(stick: Stick, counts: tuple[int, int], rng: random.Random) -> list[Part]:
    """The near, mid and far mesh of a stick, textured."""
    # Where the strips start again: beyond the ends, or once if the stick is longer than they are.
    room = PERIOD_MM - stick.length / 2
    seam = room if stick.length < PERIOD_MM else rng.uniform(-0.8, 0.8) * room
    start = seam - PERIOD_MM + (rng.uniform(-0.98, -0.02) * (PERIOD_MM - stick.length) if seam == room else 0)
    carved = carve(stick, seam, rng)
    places, squeezed = carved.squeeze

    def laid(solid: Solid, sharp: float) -> Part:
        """Textures a bowed mesh as if it were straight."""
        part = skinned(
            Solid(shaped(solid.points, stick, True), solid.triangles, solid.tags), carved.surfaces, start, sharp
        )
        bent = Solid(shaped(part.points, stick), part.triangles, np.zeros(len(part.triangles), int))
        return Part(bent.points, part.triangles, shading(bent, part.torn, sharp), part.pixels, part.finish, part.torn)

    bent = Solid(shaped(carved.fine.points, stick), carved.fine.triangles, carved.fine.tags)
    bent.points[:, 0] = np.interp(bent.points[:, 0], places, squeezed)
    parts = []
    for count, sharp in ((counts[0], 40), (counts[1], 46)):
        target = count
        for _ in range(4):  # the line where the strips start again costs some triangles
            fewer = thinned(bent, target)
            whole = Solid(fewer.points.copy(), fewer.triangles, fewer.tags)
            whole.points[:, 0] = np.interp(whole.points[:, 0], squeezed, places)
            part = laid(whole, sharp)
            if len(part.triangles) <= count:
                break
            target -= len(part.triangles) - count + 2
        parts.append(part)
        bent = fewer
    far = Solid(shaped(carved.plain.points, stick), carved.plain.triangles, carved.plain.tags)
    return [*parts, laid(far, 55)]


# --- nails ---------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Nail:
    """A 3.5 mm common nail: a path in millimeters, the head at its last point if it has one there."""

    path: tuple[tuple[float, float, float], ...]
    head: bool = True


def nail_part(nail: Nail, sides: int, rng: random.Random) -> Part:
    path = [Vector(p) for p in nail.path]
    radii = [1.75] * len(path)
    if nail.head:
        way = (path[-1] - path[-2]).normalized()
        path += [path[-1], path[-1] + way * 1.4]
        radii += [4.1, 3.7]
    else:
        way = (path[-1] - path[-2]).normalized()
        path.append(path[-1] + way * 4)
        radii.append(0.35)
    points, triangles, pixels = [], [], []
    region, scale = REGIONS["rust"], DENSITY / 1000
    side = (path[1] - path[0]).orthogonal().normalized()
    run, runs = 0.0, []
    for k, (place, radius) in enumerate(zip(path, radii, strict=True)):
        before, after = path[max(k - 1, 0)], path[min(k + 1, len(path) - 1)]
        way = (after - before).normalized()
        side = (side - way * side.dot(way)).normalized()
        up = way.cross(side)
        run += (place - before).length + abs(radius - radii[max(k - 1, 0)])
        runs.append(run)
        for j in range(sides):
            angle = 2 * math.pi * j / sides
            points.append(place + (side * math.cos(angle) + up * math.sin(angle)) * radius)
    left = rng.uniform(2, max(region.width - runs[-1] * scale - 2, 3))

    def at(k: int, j: int) -> tuple[float, float]:
        return region.x + left + runs[k] * scale, region.y + 12 + (sides - j) * 11 * scale / sides * 2

    for k in range(len(path) - 1):
        for j in range(sides):
            a, b, c, d = (
                k * sides + j,
                k * sides + (j + 1) % sides,
                (k + 1) * sides + (j + 1) % sides,
                (k + 1) * sides + j,
            )
            triangles += [(a, b, c), (a, c, d)]
            pixels += [(at(k, j), at(k, j + 1), at(k + 1, j + 1)), (at(k, j), at(k + 1, j + 1), at(k + 1, j))]
    last = (len(path) - 1) * sides
    for j in range(1, sides - 1):
        for fan in ((0, j + 1, j), (last, last + j, last + j + 1)):
            triangles.append(fan)
            ring = [2 * math.pi * (i % sides) / sides for i in fan]
            flip = -1 if fan[0] == 0 else 1
            pixels.append([(region.x + 75 + 6 * math.cos(a) * flip, region.y + 60 - 6 * math.sin(a)) for a in ring])
    solid = Solid(np.array(points), np.array(triangles), np.zeros(len(triangles), int))
    none = np.zeros(len(triangles), bool)
    return Part(solid.points, solid.triangles, corner_normals(solid, 50), np.array(pixels), none, none)


# --- plywood -------------------------------------------------------------------------------------------------

PLY_SIZE = (700.0, 470.0)
PLY = 2.6  # thickness of one of the five plies


def torn_line(length: float, along_grain: bool, base: Callable[[float], float], rng: random.Random) -> list[Point]:
    """How far a ply reaches past the break (second value), along the break (first).

    Broken across its grain a ply leaves fingers, along it a clean line that steps now and then."""
    out: list[Point] = []
    at, own = 0.0, rng.uniform(-6, 6)
    while at < length:
        if along_grain:
            wide = rng.uniform(25, 120)
            level = base(at) * 0.75 + own + rng.gauss(0, 7)
            steps = max(2, int(wide / 22))
            out += [(at + wide * k / steps, level + rng.gauss(0, 0.7)) for k in range(steps)]
        else:
            wide = min(rng.lognormvariate(2.5, 0.8), 70)
            level = base(at) + own + min(rng.expovariate(1 / 6), 30)
            slope = rng.uniform(-0.5, 0.5) * min(wide, 14)
            steps = max(1, int(wide / 9))
            out += [(at + 0.4 + (wide - 1) * k / steps, level + slope * (k / steps - 0.5) + rng.gauss(0, 1.3))
                    for k in range(steps + 1)]  # fmt: skip
        at += wide
    return [(min(p[0], length), p[1]) for p in out if p[0] < length - 1]


def ply_solid(rng: random.Random) -> tuple[Solid, Solid, list[Surface]]:
    """A corner of a sheet: two sawn edges (-x, -y), torn across the face grain on +x and along it on +y.

    Returned in full detail, as one plain slab, and with what the triangles show."""
    long, wide = PLY_SIZE
    surfaces = [
        Surface((0, 0, 1), "veneer"),
        Surface((0, 0, -1), "veneer"),
        Surface((-1, 0, 0), "ply_edge"),
        Surface((0, -1, 0), "ply_edge"),
        Surface(grain=0),
        Surface(grain=1),
    ]
    waves = [Noise(rng), Noise(rng)]

    def edge(k: int, size: float, reach: float) -> Callable[[float], float]:
        return lambda at: reach * float(waves[k](np.array([[at, 0, 0]]), (size, 1, 1))[0])

    result: Solid | None = None
    for ply in range(5):
        lengthwise = ply % 2 == 0
        right = [
            (long / 2 - 62 + reach, y - wide / 2)
            for y, reach in torn_line(wide - 30, not lengthwise, edge(0, 130, 26), rng)
        ]
        top = [
            (x - long / 2, wide / 2 - 48 + reach)
            for x, reach in torn_line(long - 85, lengthwise, edge(1, 170, 24), rng)
        ]
        outline = [(-long / 2, -wide / 2), (right[0][0], -wide / 2), *right[1:], *top[:0:-1], (-long / 2, top[0][1])]
        low = (ply - 2.5) * PLY - (0.06 if ply else 0)
        if ply == 2:
            few_right = [_middle(right, k, 4) for k in range(4)]
            few_top = [_middle(top, k, 4) for k in range(4)]
            corner = (few_right[-1][0], few_top[-1][1])
            few = [(-long / 2, -wide / 2), (few_right[0][0], -wide / 2), *few_right[1:-1], corner, *few_top[-2:0:-1],
                   (-long / 2, few_top[0][1])]  # fmt: skip
        slab = _slab(outline, low, (ply - 1.5) * PLY, ply, 4 if lengthwise else 5)
        result = slab if result is None else result.joined(slab, "UNION")
    assert result is not None
    solid = finer(result.largest_part(), 45)
    points = solid.points
    # Torn plies curl up, and the sheet is a little warped.
    x, y = points[:, 0], points[:, 1]
    margin = np.maximum(x - (long / 2 - 105), y - (wide / 2 - 85))
    curl = np.clip(margin / 105, 0, 1.2) ** 2
    lift = (points[:, 2] / (2.5 * PLY)) * curl * (5 + 5 * Noise(rng)(points * (1, 1, 0), (90, 90, 1)))
    points[:, 2] += lift + 7 * (x / long) ** 2 + 4 * (x / long) * (y / wide)
    plain = _slab(few, -2.5 * PLY, 2.5 * PLY, -1, 5)
    return solid, plain, surfaces


def _middle(line: Sequence[Point], part: int, parts: int) -> Point:
    """The mean of one of ``parts`` stretches of a line."""
    return tuple(np.mean(line[len(line) * part // parts : len(line) * (part + 1) // parts], axis=0).tolist())


def _slab(outline: Sequence[Point], low: float, high: float, ply: int, torn: int) -> Solid:
    """One ply (counted from below) as a flat closed solid, or the whole sheet if ``ply`` is -1."""
    count = len(outline)
    border = [(k, (k + 1) % count) for k in range(count)]
    corners, _, faces, *_ = delaunay_2d_cdt([Vector(p) for p in outline], border, [], 1, 1e-4)
    size = len(corners)
    points = [(p.x, p.y, z) for z in (low, high) for p in corners]
    triangles = [(c, b, a) for a, b, c in faces] + [(a + size, b + size, c + size) for a, b, c in faces]
    tags = [1 if ply in (0, -1) else torn] * len(faces) + [0 if ply in (4, -1) else torn] * len(faces)
    ring = {(a, b) for f in faces for a, b in zip(f, (*f[1:], f[0]), strict=True)}
    for a, b in sorted(ring):
        if (b, a) in ring:
            continue
        triangles += [(a, b, b + size), (a, b + size, a + size)]
        flat = -PLY_SIZE[0] / 2 + 0.01, -PLY_SIZE[1] / 2 + 0.01
        tag = (
            2 if max(corners[a].x, corners[b].x) < flat[0] else 3 if max(corners[a].y, corners[b].y) < flat[1] else torn
        )
        tags += [tag, tag]
    return Solid(np.array(points), np.array(triangles), np.array(tags))


def ply_versions(counts: tuple[int, int], rng: random.Random) -> list[Part]:
    solid, plain, surfaces = ply_solid(rng)
    parts = []
    for count, sharp in zip(counts, (35, 40), strict=True):
        target, part = count, None
        while part is None or len(part.triangles) > count:
            fewer = thinned(solid, target)
            part = skinned(fewer, surfaces, -PERIOD_MM / 2, sharp)
            target -= max(len(part.triangles) - count, 0) + 2
        parts.append(part)
        solid = fewer
    return [*parts, skinned(plain, surfaces, -PERIOD_MM / 2, 50)]


# --- pieces --------------------------------------------------------------------------------------------------

STUD_A = ("stud_a", "stud_a", "stud_a", "stud_b")
STUD_B = ("stud_b", "stud_b", "stud_b", "stud_a")
ROUGH = ("rough", "rough", "rough", "rough")
JOIST = ("joist", "joist", "board", "joist")
FINE = (3.2, 9.0)


@dataclass(frozen=True)
class Plan:
    stick: Stick
    count: int  # triangles near by; the mid version has a quarter
    nails: tuple[Nail, ...] = field(default=())


PLANS: dict[str, Plan] = {
    "timber_splinter_01": Plan(
        Stick(238, 24, 10, ("stud_b", None, None, None), Break(95, (1, 0.4), FINE, 1), Break(120, (-1, 0.3), FINE, 1),
              round=1.0, step=1.5, wear=0.6, bow=3, planes=3), 420),
    "timber_splinter_02": Plan(
        Stick(128, 17, 7, (None, None, "stud_a", None), Break(48, (-1, 0.5), FINE, 1), Break(62, (0.4, -1), FINE, 0),
              round=0.8, step=1.2, wear=0.5, twist=14), 300),
    "timber_stud_01": Plan(  # newer, sawn at one end, snapped at the other
        Stick(620, 89, 38, STUD_A, None, Break(150, (1, 0.35)), end="end_a", wear=0.7), 1500,
        (Nail(((-262, 22, 10), (-262, 22, 24), (-261, 23, 38), (-255, 27, 50), (-243, 31, 57))),
         Nail(((-255, -20, 8), (-255, -20, 23), (-256, -19, 30))))),
    "timber_stud_02": Plan(  # snapped at both ends
        Stick(1180, 89, 38, STUD_B, Break(120, (-1, -0.3)), Break(190, (0.5, 1)), twist=3), 2400),
    "timber_stud_03": Plan(  # half of its right side split away
        Stick(1650, 89, 38, STUD_A, None, Break(130, (-1, 0.4)), end="end_b", lost=(4, 780)),
        2800),
    "timber_stud_04": Plan(  # old, full size, rough from the saw, bowed
        Stick(2160, 98, 48, ROUGH, Break(170, (1, -0.3), (8, 30)), None, end="end_b", round=2.0, wear=1.9, bow=24,
              planes=3, twist=4),
        3000,
        (Nail(((905, 28, 12), (905, 28, 30), (903, 27, 44), (894, 24, 57), (880, 20, 64)), False),
         Nail(((1010, -25, 10), (1010, -25, 28), (1011, -25, 33))),
         Nail(((-520, 48, 6), (-520, 62, 6), (-516, 76, 8), (-505, 86, 12)), False))),
    "timber_joist_01": Plan(
        Stick(1320, 235, 38, JOIST, None, Break(170, (1, 0.2), (8, 34), 5), end="end_joist", step=3.4,
              split=Split(-38, 560, 17)), 2600),
    "timber_joist_02": Plan(
        Stick(2350, 235, 41, ("joist", "joist", "joist", "board"), Break(200, (-1, 0.3), (8, 36), 5), None,
              end="end_joist", round=2.2, step=3.4, wear=1.6, bow=9, twist=2, planes=3), 3000),
    "timber_board_01": Plan(  # painted on one side
        Stick(1240, 140, 19, ("painted", "board", "painted", "board"), None, Break(130, (1, 0.6), (5, 22), 4),
              end="end_joist", round=1.6, step=2.7, bow=4, twist=4, planes=3), 2200),
    "timber_board_02": Plan(
        Stick(610, 140, 19, ("board", "board", "board", "board"), Break(70, (-1, -0.4), (5, 20), 2),
              Break(150, (-0.6, 1), (5, 22), 3), round=1.6, step=2.7, wear=1.4,
              split=Split(31, 260, 7)), 1500),
}  # fmt: skip


def frame_versions(rng: random.Random) -> list[Part]:
    """Two studs still nailed to a piece of the plate, pushed out of square. It lies on the wall's face."""
    plate = Stick(880, 89, 38, STUD_B, Break(90, (0.4, 1)), None, end="end_a", planes=2)
    long = Stick(930, 89, 38, STUD_A, None, Break(170, (1, 0.5)), end="end_b", twist=2, planes=2)
    short = Stick(520, 89, 38, STUD_B, None, Break(140, (-1, 0.5)), end="end_a", planes=2)
    upright = Matrix.Rotation(math.pi / 2, 4, "X")  # the 89 mm side stands up

    def nailed(x: float, z: float, degrees: float, middle: float) -> Matrix:
        turn = Matrix.Rotation(math.radians(degrees), 4, "Z")
        return Matrix.Translation((x, 0, z)) @ turn @ Matrix.Translation((middle, 0, 0)) @ upright

    lie = [upright, nailed(-205, 1.5, 79, 490), nailed(212, 0.5, 101, 291)]
    shares = (820, 1040, 820)
    sticks = [
        stick_versions(s, (share, share // 4), rng) for s, share in zip((plate, long, short), shares, strict=True)
    ]
    nails = []
    for x, lean in ((-205, -1), (212, 1)):
        for z in (-21, 19):
            bend = lean * rng.uniform(5, 9)
            head = -19.5 - rng.uniform(0, 7)
            nails.append(Nail(((x - bend * 1.7, 62, z), (x - bend, 38, z), (x, 19, z), (x, 0, z), (x + lean, head, z))))
    versions = []
    for level in range(3):
        parts = [part[level].moved(matrix) for part, matrix in zip(sticks, lie, strict=True)]
        if level < 2:
            parts += [nail_part(nail, 6 - 2 * level, rng) for nail in nails]
        versions.append(Part.joined(parts))
    return versions


def piece_versions(name: str, rng: random.Random) -> list[Part]:
    if name == "timber_frame_01":
        return frame_versions(rng)
    if name == "timber_ply_01":
        return ply_versions((1500, 375), rng)
    plan = PLANS[name]
    steel = [sum(len(nail_part(nail, sides, rng).triangles) for nail in plan.nails) for sides in (6, 4)]
    counts = tuple(count - used for count, used in zip((plan.count, plan.count // 4), steel, strict=True))
    versions = stick_versions(plan.stick, counts, rng)
    bow = plan.stick.bow
    for level, sides in ((0, 6), (1, 4)):
        lifted = [nail_part(nail, sides, rng) for nail in plan.nails]
        for nail, part in zip(plan.nails, lifted, strict=True):
            x, y, _ = nail.path[0]
            share = x / plan.stick.length
            part.points += (0, bow * (1 - 4 * share**2), y * math.sin(math.radians(plan.stick.twist) * share))
        versions[level] = Part.joined([versions[level], *lifted])
    return versions


def add_object(name: str, part: Part, middle: Array, material: bpy.types.Material) -> None:
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(((part.points - middle) / 1000).tolist(), [], part.triangles.tolist())
    uv = part.pixels.reshape(-1, 2) / ATLAS
    uv[:, 1] = 1 - uv[:, 1]
    mesh.uv_layers.new(name="UVMap").data.foreach_set("uv", uv.ravel().astype(np.float32))
    colour = np.repeat(np.where(part.finish[:, None], 1.0, 0.0), 12, axis=1)
    colour[:, 3::4] = 1
    mesh.color_attributes.new("Color", "BYTE_COLOR", "CORNER").data.foreach_set(
        "color", colour.ravel().astype(np.float32)
    )
    mesh.polygons.foreach_set("use_smooth", [True] * len(mesh.polygons))
    mesh.normals_split_custom_set(part.normals.reshape(-1, 3).tolist())
    mesh.materials.append(material)
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, mesh))


def build_set(out: Path, seed: int) -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    material = bpy.data.materials.new(SLOT)
    for number, name in enumerate([*PLANS, "timber_frame_01", "timber_ply_01"]):
        versions = piece_versions(name, random.Random(seed * 1000 + number))
        low, high = versions[0].points.min(axis=0), versions[0].points.max(axis=0)
        for part, suffix in zip(versions, ("", "_mid", "_far"), strict=True):
            add_object(name + suffix, part, (low + high) / 2, material)
        size = (high - low).round().astype(int).tolist()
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
    parser.add_argument("--cache", type=Path, default=Path.home() / ".cache/rubble_scans")
    parser.add_argument("--seed", type=int, default=7)
    venv = ".venv/Scripts/python.exe" if sys.platform == "win32" else ".venv/bin/python"
    parser.add_argument("--pillow", type=Path, default=here / venv, help="a Python that has Pillow")
    parser.add_argument("--skip-textures", action="store_true", help="only rebuild the meshes")
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    if not options.skip_textures:
        paint_atlas(options.out, options.cache, options.seed, options.pillow)
    build_set(options.out, options.seed)
    print(f"wrote {SLOT}.glb and its textures to {options.out}")


if __name__ == "__main__":
    main()
