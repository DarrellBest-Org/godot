"""Builds the ``stucco`` rubble pieces: broken Los Angeles stucco, and interior plaster still on its wood lath.

    python blender/rubble_stucco.py [--out game/addons/aaa_rubble/pieces] [--seed 7] [--skip-textures]

Writes ``stucco.glb`` (no textures inside) and the atlas ``stucco_albedo.jpg``, ``stucco_normal.jpg`` (OpenGL) and
``stucco_orm.jpg``. The atlas is composed from Poly Haven scans (CC0) at their real size; they are downloaded once into
``~/.cache/aaa_rubble``.

A piece lies flat: X and Y are the wall's face, Z (glTF Y) its thickness, the finish on top. Exterior stucco is three
coats: a scratch coat pressed through hexagonal wire, a brown coat and a painted finish coat. Each piece comes in three
versions (``name``, ``name_mid``, ``name_far``) cut from one fine fracture outline, so their silhouettes agree.
Vertex colour is white on the painted finish and black on everything a paint colour must not tint.
"""

from __future__ import annotations

import argparse
import itertools
import math
import random
import sys
import urllib.request
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bpy  # isort: skip  (loads mathutils)
import numpy as np
from arch_core import noise2
from mathutils import Matrix, Vector
from mathutils.geometry import delaunay_2d_cdt

SET = "stucco"
OUT = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_rubble" / "pieces"
CACHE = Path.home() / ".cache" / "aaa_rubble"
MM = 0.001

Point = tuple[float, float]
Outline = list[Point]
Array = np.ndarray


# --- the atlas's layout --------------------------------------------------------------------------------------

ATLAS = 2048
MARGIN = 8  # pixels of real texture painted beyond every region; the gutter between two regions is twice this


@dataclass(frozen=True)
class Region:
    """A rectangle of the atlas in pixels from the top left, and its scale."""

    x: int
    y: int
    width: int
    height: int
    per_meter: float = 1600.0

    @property
    def size(self) -> Point:
        return self.width / self.per_meter, self.height / self.per_meter

    def uv(self, across: float, down: float) -> Point:
        """Texture coordinates (V up) of a point given in meters from the region's top left corner."""
        x = self.x + min(max(across * self.per_meter, 0.0), self.width)
        y = self.y + min(max(down * self.per_meter, 0.0), self.height)
        return x / ATLAS, 1.0 - y / ATLAS


PAINT = Region(16, 16, 1632, 800)
KEY = Region(1680, 16, 352, 576)  # raw lime plaster, for the keys and the back
SPLINTER = Region(1680, 624, 352, 64)
GALVANISED = Region(1680, 704, 352, 48)
RUST = Region(1680, 768, 352, 48)
INTERIOR = Region(16, 848, 1084, 600, 1400.0)
SCRATCH = Region(1132, 848, 900, 600, 880.0)
EDGES = [Region(16, y, 2016, 48) for y in (1480, 1544, 1608)]  # the three coats in section
LEDGE = Region(16, 1672, 2016, 40)  # brown coat bared where the finish has chipped off
PLASTER_EDGE = Region(16, 1728, 2016, 40)
LATHS = [Region(16, y, 1616, 64) for y in (1784, 1864, 1944)]

STUCCO_THICK, FINISH_COAT, SCRATCH_COAT = 22 * MM, 3 * MM, 10 * MM
PLASTER_THICK, PUTTY_COAT = 18 * MM, 2.5 * MM
EDGE_TOP = 4 * MM  # an edge strip starts this far above the finish, so a bulge stays on the strip
HEX = 38 * MM  # wire netting: cell width across the flats
WIRE_PLANE = 5 * MM  # height of the netting in the scratch coat
LATH_WIDE, LATH_THICK, LATH_GAP = 38 * MM, 8 * MM, 8 * MM


# --- textures ------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Scan:
    """A Poly Haven texture set and the real size it covers."""

    name: str
    meters: float
    resolution: str

    def load(self, kind: str) -> Array:
        """The map ``kind`` as float RGB, top row first, as stored (not linearised)."""
        path = CACHE / f"{self.name}_{kind}_{self.resolution}.jpg"
        if not path.is_file():
            CACHE.mkdir(parents=True, exist_ok=True)
            url = f"https://dl.polyhaven.org/file/ph-assets/Textures/jpg/{self.resolution}/{self.name}/{path.name}"
            request = urllib.request.Request(url, headers={"User-Agent": "asset-fetch/1.0"})
            with urllib.request.urlopen(request, timeout=120) as response:
                path.write_bytes(response.read())
        image = bpy.data.images.load(str(path))
        image.colorspace_settings.name = "Non-Color"
        width, height = image.size
        pixels = np.empty(width * height * 4, np.float32)
        image.pixels.foreach_get(pixels)
        bpy.data.images.remove(image)
        return pixels.reshape(height, width, 4)[::-1, :, :3].copy()


CEMENT = Scan("grey_plaster_02", 1.0, "2k")
STUCCO = Scan("white_stucco_02", 1.8, "4k")
SMOOTH = Scan("white_plaster_02", 1.0, "2k")
BOARDS = Scan("raw_plank_wall", 1.87, "4k")
#: Boards without a joint in the plank scan, as fractions (left, top) of it: pale, weathered grey, and brown.
BOARD_STARTS = ((0.085, 0.090), (0.075, 0.252), (0.352, 0.827))


def linear(srgb: Array) -> Array:
    return np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4)


def encoded(light: Array) -> Array:
    return np.where(light <= 0.0031308, light * 12.92, 1.055 * np.maximum(light, 1e-6) ** (1 / 2.4) - 0.055)


def luminance(rgb: Array) -> Array:
    return rgb @ np.array([0.2126, 0.7152, 0.0722], np.float32)


def blur(plane: Array, sigma: float) -> Array:
    """Gaussian blur of one channel, in pixels, mirrored at the borders."""
    pad = int(3 * sigma) + 1
    padded = np.pad(plane, pad, mode="symmetric")
    fy, fx = np.fft.fftfreq(padded.shape[0])[:, None], np.fft.rfftfreq(padded.shape[1])[None]
    kernel = np.exp(-2 * (math.pi * sigma) ** 2 * (fx * fx + fy * fy))
    smooth = np.fft.irfft2(np.fft.rfft2(padded) * kernel, s=padded.shape)
    return smooth[pad:-pad, pad:-pad].astype(np.float32)


def clouds(shape: tuple[int, int], cell: float, seed: int) -> Array:
    """Smooth noise of about unit variance with features of ``cell`` pixels."""
    field_ = blur(np.random.default_rng(seed).standard_normal(shape).astype(np.float32), cell / 2.5)
    return (field_ - field_.mean()) / max(float(field_.std()), 1e-6)


def step(low: float, high: float, value: Array) -> Array:
    t = np.clip((value - low) / (high - low), 0.0, 1.0)
    return t * t * (3 - 2 * t)


def mix(a: Array, b: Array | Sequence[float], weight: Array) -> Array:
    return a + (np.asarray(b, np.float32) - a) * weight[..., None]


@dataclass
class Patch:
    """One region's maps with its margin: linear albedo, tangent slopes, occlusion, roughness and metal."""

    albedo: Array
    slope: Array
    occlusion: Array
    rough: Array
    metal: Array

    def relief(self, height: Array, per_meter: float) -> None:
        """Adds the slopes of a height field in meters."""
        down, across = np.gradient(height * per_meter)
        self.slope += np.stack([-across, down], -1)


def sample(maps: dict[str, Array], scan: Scan, region: Region, left: float, top: float) -> Patch:
    """Cuts ``region`` out of a scan at real scale, from the point (left, top) in meters. Scans tile."""
    rows = (np.arange(-MARGIN, region.height + MARGIN) + 0.5) / region.per_meter + top
    columns = (np.arange(-MARGIN, region.width + MARGIN) + 0.5) / region.per_meter + left

    def cut(image: Array) -> Array:
        size = image.shape[0]
        y, x = rows / scan.meters * size - 0.5, columns / scan.meters * size - 0.5
        y0, x0 = np.floor(y).astype(int), np.floor(x).astype(int)
        fy, fx = (y - y0)[:, None, None], (x - x0)[None, :, None]
        y0, y1, x0, x1 = y0 % size, (y0 + 1) % size, x0 % size, (x0 + 1) % size
        upper = image[y0][:, x0] * (1 - fx) + image[y0][:, x1] * fx
        lower = image[y1][:, x0] * (1 - fx) + image[y1][:, x1] * fx
        return (upper * (1 - fy) + lower * fy).astype(np.float32)

    normal = cut(maps["nor_gl"]) * 2 - 1
    arm = cut(maps["arm"])
    slope = normal[..., :2] / np.maximum(normal[..., 2:], 0.2)
    return Patch(linear(cut(maps["diff"])), slope, arm[..., 0], arm[..., 1], np.zeros_like(arm[..., 0]))


def grain(patch: Patch, sigma: float) -> Array:
    """Fine detail of the scan's brightness, about -1..1: sand grains stand proud and pale, pores are dark."""
    light = luminance(patch.albedo)
    detail = light / np.maximum(blur(light, sigma), 0.01) - 1.0
    return np.clip(detail / (2.5 * detail.std()), -1.0, 1.0)


def hairline(shape: tuple[int, int], start: Point, heading: float, length: int, seed: int) -> Array:
    """A wandering crack about a pixel wide, 0..1."""
    rng = random.Random(seed)
    plane = np.zeros(shape, np.float32)
    x, y, turn = *start, heading
    for i in range(length):
        if i % 9 == 0:
            turn = heading + rng.gauss(0.0, 0.55)
        x, y = x + math.cos(turn), y + math.sin(turn)
        if 0 <= int(y) < shape[0] and 0 <= int(x) < shape[1]:
            plane[int(y), int(x)] = 1.0 - (i / length) ** 3
    return np.clip(blur(plane, 0.7) * 2.2, 0.0, 1.0)


def paint_patch(stucco: Patch, cement: Patch) -> Patch:
    """Painted sand finish: the painted scan's stains and pits over the sandy scan's grit, without any hue."""
    light = luminance(stucco.albedo)
    sand = grain(cement, 6.0)
    tone = 0.62 * (light / light.mean()) ** 0.65 * (1 + 0.10 * sand)
    crack = np.maximum(
        hairline(light.shape, (40.0, 610.0), -0.35, 900, 11), hairline(light.shape, (1220.0, 20.0), 1.25, 620, 12)
    )
    tone *= 1 - 0.65 * crack
    stucco.albedo = np.repeat(tone[..., None], 3, -1)
    stucco.slope *= 0.4  # the scan is a heavier dash coat than the sand finish wanted here
    stucco.relief(blur(sand, 0.6) * 0.28 * MM - crack * 0.8 * MM, PAINT.per_meter)
    stucco.occlusion = stucco.occlusion * (1 - 0.5 * crack) * (1 + 0.12 * np.minimum(sand, 0))
    stucco.rough = np.clip(stucco.rough, 0.82, 0.95)
    return stucco


def broken_cement(patch: Patch, per_meter: float, gain: float, chroma: float = 0.42) -> None:
    """Turns the weathered sandy scan into a fresh break: less brown, evener, rougher."""
    light = luminance(patch.albedo)
    even = light / np.maximum(blur(light, 14.0), 0.01) * light.mean()
    keep = patch.albedo / np.maximum(light, 0.01)[..., None]
    middle = keep.mean((0, 1))
    hue = 1 + (middle - 1) * chroma + np.clip(keep - middle, -0.12, 0.12) * chroma  # stray brick crumbs go grey
    patch.albedo = hue * (even * 0.85 + light * 0.15)[..., None] * gain
    lumps = clouds(light.shape, 9.0, 31) * 0.35 * MM + clouds(light.shape, 4.0, 32) * 0.16 * MM
    patch.relief(blur(grain(patch, 5.0), 0.6) * 0.35 * MM + lumps, per_meter)
    patch.occlusion = patch.occlusion * np.clip(1 + 0.12 * lumps / (0.35 * MM), 0.6, 1.0)
    patch.rough = np.clip(patch.rough, 0.9, 1.0)


def coats(patch: Patch, region: Region, thick: float, bounds: Sequence[tuple[float, float]], seed: int) -> Patch:
    """An edge strip in section. ``bounds`` lists (height of a coat's underside, its brightness), top coat first."""
    broken_cement(patch, region.per_meter, 1.0)
    shape = patch.rough.shape
    height = thick + EDGE_TOP - (np.arange(-MARGIN, region.height + MARGIN) + 0.5)[:, None] / region.per_meter
    wander = (clouds(shape, 60.0, seed) * 0.7 + clouds(shape, 14.0, seed + 1) * 0.35) * MM
    gain = np.full(shape, bounds[-1][1], np.float32)
    shelf = np.zeros(shape, np.float32)
    joint = np.zeros(shape, np.float32)
    for underside, brightness in reversed(bounds[:-1]):
        above = step(-0.5 * MM, 0.5 * MM, height - underside - wander)
        gain += (brightness - gain) * above
        shelf += 0.5 * MM * above
        open_joint = step(-0.2, 1.0, clouds(shape, 45.0, seed + 5))
        joint = np.maximum(joint, np.exp(-(((height - underside - wander) / (0.6 * MM)) ** 2)) * open_joint)
    grey = luminance(patch.albedo)[..., None]
    pale = np.clip((gain - 1.2) / 0.6, 0.0, 1.0)[..., None]
    patch.albedo = (patch.albedo * (1 - 0.6 * pale) + grey * 0.6 * pale) * (gain * (1 - 0.45 * joint))[..., None]
    patch.relief(shelf - joint * 0.6 * MM, region.per_meter)
    patch.occlusion = patch.occlusion * (1 - 0.45 * joint)
    return patch


def hex_distance(x: Array, y: Array) -> Array:
    """Distance in meters from the nearest wire of the netting (see :func:`netting`)."""
    row = HEX * math.sqrt(3)
    best = np.full(x.shape, 1.0, np.float32)
    second = best.copy()
    for shift_x, shift_y in ((0.0, 0.0), (HEX / 2, row / 2)):
        for offset in (-1, 0, 1):
            cx = (np.round((x - shift_x) / HEX) + offset) * HEX + shift_x
            cy = np.round((y - shift_y) / row) * row + shift_y
            for lift in (-row, 0.0, row) if offset == 0 else (0.0,):
                reach = np.hypot(x - cx, y - cy - lift)
                second = np.where(reach < best, best, np.minimum(second, reach))
                best = np.minimum(best, reach)
    return (second - best) / 2


def scratch_patch(patch: Patch) -> Patch:
    """The hidden side: cement cushions squeezed through the netting against building paper, wires partly bare."""
    broken_cement(patch, SCRATCH.per_meter, 0.92)
    shape = patch.rough.shape
    down, across = np.mgrid[0 : shape[0], 0 : shape[1]].astype(np.float32)
    x, y = (across - MARGIN) / SCRATCH.per_meter, (down - MARGIN) / SCRATCH.per_meter
    x = x + clouds(shape, 50.0, 41) * 1.2 * MM
    y = y + clouds(shape, 50.0, 42) * 1.2 * MM
    distance = hex_distance(x, y)
    printed = 0.4 + 0.6 * step(-0.9, 0.5, clouds(shape, 75.0, 49))  # elsewhere the cement closed over the wire
    fullness = np.clip(0.75 + 0.35 * clouds(shape, 38.0, 43), 0.15, 1.4) * printed
    cushion = step(0.0, 9 * MM, distance) * 2.6 * MM * fullness
    wrinkle = np.maximum(clouds(shape, 30.0, 45), 0.4) * 0.5 * MM
    bare = step(0.2, 0.8, clouds(shape, 34.0, 46)) * step(0.55, 0.85, printed)
    wire = np.exp(-((distance / (0.9 * MM)) ** 2)) * bare
    patch.relief(cushion + wrinkle + wire * 1.0 * MM, SCRATCH.per_meter)
    valley = (1 - step(0.0, 5 * MM, distance)) * printed
    patch.occlusion = patch.occlusion * (1 - 0.4 * valley * (1 - wire))
    patch.albedo *= (1 - 0.22 * valley)[..., None]
    patch.albedo = mix(patch.albedo, (0.17, 0.10, 0.065), np.clip(blur(wire, 3.0) * 0.9, 0, 0.4))
    patch.albedo = mix(patch.albedo, (0.11, 0.07, 0.052), wire * 0.85)
    paper = step(1.05, 1.15, clouds(shape, 70.0, 47) + 0.25 * clouds(shape, 7.0, 48))
    patch.albedo = mix(patch.albedo, (0.050, 0.047, 0.044), paper * 0.92)
    return patch


def interior_patch(patch: Patch) -> Patch:
    """Trowelled putty coat under old paint, brought to the same neutral light grey as the stucco finish."""
    light = luminance(patch.albedo)
    tone = 0.64 * (light / light.mean()) ** 0.6
    crack = np.maximum(
        hairline(light.shape, (20.0, 380.0), 0.12, 700, 21), hairline(light.shape, (640.0, 10.0), 1.8, 430, 22)
    )
    patch.albedo = np.repeat((tone * (1 - 0.6 * crack))[..., None], 3, -1)
    patch.relief(-crack * 0.6 * MM, INTERIOR.per_meter)
    patch.rough = np.clip(patch.rough * 0.9, 0.6, 0.85)
    return patch


def lath_patch(patch: Patch, index: int) -> Patch:
    """Sawn softwood darkened by eighty years behind plaster, with lime left on it."""
    grey = luminance(patch.albedo)[..., None]
    patch.albedo = (
        (patch.albedo * 0.5 + grey * 0.5) * (0.58, 0.85, 1.1)[index] * np.array([0.95, 0.98, 0.88], np.float32)
    )
    patch.slope *= 1.3
    shape = patch.rough.shape
    edge = np.abs(np.linspace(-1, 1, shape[0], dtype=np.float32))[:, None] ** 3  # plaster gripped the strips' arrises
    lime = blur(step(1.2, 2.6, clouds(shape, 9.0, 60 + index) + clouds(shape, 2.5, 70 + index) + 1.1 * edge), 0.7)
    patch.albedo = mix(patch.albedo, (0.42, 0.40, 0.36), 0.10 + 0.32 * blur(lime, 1.5))
    patch.rough = np.clip(patch.rough, 0.8, 0.95)
    return patch


def wire_patch(patch: Patch, rusted: bool) -> Patch:
    shape = patch.rough.shape
    spots = step(-0.4 if rusted else 0.6, 1.2, clouds(shape, 14.0, 81) + 0.5 * clouds(shape, 4.0, 82))
    base = np.full((*shape, 3), (0.105, 0.066, 0.05) if rusted else (0.34, 0.35, 0.35), np.float32)
    patch.albedo = mix(base, (0.17, 0.078, 0.042), spots * 0.9)
    patch.slope *= 0.0
    patch.rough = 0.55 + 0.35 * spots if not rusted else 0.8 + 0.12 * spots
    patch.metal = np.zeros(shape, np.float32) if rusted else 0.75 * (1 - spots)
    return patch


def save_map(pixels: Array, path: Path, quality: int) -> None:
    """Writes stored values (0..1, top row first) as a JPEG."""
    image = bpy.data.images.new(path.stem, ATLAS, ATLAS)
    image.colorspace_settings.name = "Non-Color"
    alpha = np.ones((ATLAS, ATLAS, 4), np.float32)
    alpha[..., :3] = np.clip(pixels, 0.0, 1.0)[::-1]
    image.pixels.foreach_set(alpha.ravel())
    image.file_format = "JPEG"
    image.save(filepath=str(path), quality=quality)
    bpy.data.images.remove(image)


def paint_atlas(out: Path) -> None:
    albedo = np.full((ATLAS, ATLAS, 3), 0.25, np.float32)
    normal = np.full((ATLAS, ATLAS, 3), (0.5, 0.5, 1.0), np.float32)
    orm = np.full((ATLAS, ATLAS, 3), (1.0, 0.9, 0.0), np.float32)

    def place(region: Region, patch: Patch) -> None:
        window = (
            slice(region.y - MARGIN, region.y + region.height + MARGIN),
            slice(region.x - MARGIN, region.x + region.width + MARGIN),
        )
        albedo[window] = np.clip(patch.albedo, 0.042, 0.83)
        slope = np.clip(patch.slope, -2.5, 2.5)
        up = 1 / np.sqrt(1 + (slope**2).sum(-1))
        normal[window] = np.stack([slope[..., 0] * up, slope[..., 1] * up, up], -1) * 0.5 + 0.5
        orm[window] = np.stack([patch.occlusion, patch.rough, patch.metal], -1)

    def load(scan: Scan) -> dict[str, Array]:
        return {kind: scan.load(kind) for kind in ("diff", "nor_gl", "arm")}

    cement = load(CEMENT)
    painted = load(STUCCO)
    place(PAINT, paint_patch(sample(painted, STUCCO, PAINT, 0.50, 0.55), sample(cement, CEMENT, PAINT, 0.0, 0.05)))
    del painted
    place(SCRATCH, scratch_patch(sample(cement, CEMENT, SCRATCH, 0.0, 0.25)))
    sections = [(STUCCO_THICK - FINISH_COAT, 1.75), (SCRATCH_COAT, 1.22), (0.0, 0.74)]
    for i, region in enumerate(EDGES):
        cut = sample(cement, CEMENT, region, 0.13 * i, 0.12 + 0.17 * i)
        place(region, coats(cut, region, STUCCO_THICK, sections, 100 + 10 * i))
    ledge = sample(cement, CEMENT, LEDGE, 0.31, 0.44)
    broken_cement(ledge, LEDGE.per_meter, 1.12)
    place(LEDGE, ledge)
    putty = [(PLASTER_THICK - PUTTY_COAT, 2.1), (0.0, 1.30)]
    section = sample(cement, CEMENT, PLASTER_EDGE, 0.05, 0.62)
    place(PLASTER_EDGE, coats(section, PLASTER_EDGE, PLASTER_THICK, putty, 140))
    key = sample(cement, CEMENT, KEY, 0.55, 0.30)
    broken_cement(key, KEY.per_meter, 1.30, chroma=0.8)
    place(KEY, key)
    del cement
    place(INTERIOR, interior_patch(sample(load(SMOOTH), SMOOTH, INTERIOR, 0.1, 0.45)))
    boards = load(BOARDS)
    for i, region in enumerate(LATHS):
        left, top = (f * BOARDS.meters for f in BOARD_STARTS[i])
        place(region, lath_patch(sample(boards, BOARDS, region, left, top), i))
    left, top = (f * BOARDS.meters for f in BOARD_STARTS[0])
    splinter = sample(boards, BOARDS, SPLINTER, left + 0.3, top)
    splinter.albedo = mix(splinter.albedo, luminance(splinter.albedo)[..., None], np.full(splinter.rough.shape, 0.6))
    splinter.slope *= 2.0
    place(SPLINTER, splinter)
    for region, rusted in ((GALVANISED, False), (RUST, True)):
        place(region, wire_patch(sample(boards, BOARDS, region, 0.0, 0.0), rusted))
    save_map(encoded(albedo), out / f"{SET}_albedo.jpg", 93)
    save_map(normal, out / f"{SET}_normal.jpg", 93)
    save_map(orm, out / f"{SET}_orm.jpg", 90)


# --- fracture outlines ---------------------------------------------------------------------------------------


def fracture(rng: random.Random, a: Point, b: Point, rough: float) -> Outline:
    """A broken line from ``a`` to ``b`` (``b`` left out), about 6 mm between points."""
    length = math.dist(a, b)
    if length < 7 * MM:
        return [a]
    along, off = rng.uniform(0.38, 0.62), rng.gauss(0.0, rough) * length
    dx, dy = (b[0] - a[0]) / length, (b[1] - a[1]) / length
    middle = (a[0] + (b[0] - a[0]) * along - dy * off, a[1] + (b[1] - a[1]) * along + dx * off)
    return fracture(rng, a, middle, rough) + fracture(rng, middle, b, rough)


def broken_outline(rng: random.Random, width: float, depth: float, corners: int, rough: float = 0.075) -> Outline:
    """A ragged counter-clockwise outline that fills ``width`` by ``depth`` meters."""
    angles = [(i + rng.uniform(-0.33, 0.33)) / corners * math.tau for i in range(corners)]
    turn = rng.uniform(0, math.tau)
    points = []
    for angle in angles:
        c, s = math.cos(angle + turn), math.sin(angle + turn)
        reach = min(1 / max(abs(c), 1e-6), 1 / max(abs(s), 1e-6), 1.36) * rng.uniform(0.62, 1.0)
        points.append((c * reach * width / 2, s * reach * depth / 2))
    line = [p for a, b in zip(points, points[1:] + points[:1], strict=True) for p in fracture(rng, a, b, rough)]
    (x0, x1), (y0, y1) = ((min(v), max(v)) for v in zip(*line, strict=True))
    return [((x - (x0 + x1) / 2) * width / (x1 - x0), (y - (y0 + y1) / 2) * depth / (y1 - y0)) for x, y in line]


def split_outline(rng: random.Random, outline: Outline, first: float, last: float) -> tuple[Outline, Outline]:
    """Breaks an outline in two along a crack between two places on it (fractions of its length)."""
    i, j = int(first * len(outline)), int(last * len(outline))
    while True:
        crack = fracture(rng, outline[i], outline[j], 0.09)[1:]
        halves = outline[j:] + outline[: i + 1] + crack, outline[i : j + 1] + crack[::-1]
        if not any(crosses(half) for half in halves):
            return halves


def simplify(outline: Outline, count: int, longest: float = 1e9) -> Outline:
    """The ``count`` points of a closed outline that matter most, none further apart than ``longest``."""
    points = np.array(outline)
    size = len(points)
    start = int(np.argmax(np.hypot(*points.T)))
    away = int(np.argmax(np.hypot(*(points - points[start]).T)))
    kept = {start, away}
    while len(kept) < min(count, size):
        ordered = sorted(kept)
        worst, pick = -1.0, -1
        for a, b in zip(ordered, [*ordered[1:], ordered[0] + size], strict=True):
            if b - a < 2:
                continue
            inner = np.arange(a + 1, b) % size
            p, q = points[a], points[b % size]
            chord = q - p
            length = max(float(np.hypot(*chord)), 1e-9)
            offset = np.abs(np.cross(np.append(chord, 0), np.pad(points[inner] - p, ((0, 0), (0, 1))))[:, 2]) / length
            best = int(np.argmax(offset))
            score, at = float(offset[best]), int(inner[best])
            if length > longest and score < length:
                score, at = length, int((a + b) // 2 % size)
            if score > worst:
                worst, pick = score, at
        if pick < 0:
            break
        kept.add(pick)
    return [outline[i] for i in sorted(kept)]


def add_crack(rng: random.Random, outline: Outline, at: int, length: float, heading: float, steps: int) -> Outline:
    """Cuts a thin open crack into the outline at point ``at``, running ``length`` meters inwards."""
    mouth = Vector(outline[at])
    inward = -outward_normals(outline)[at].normalized()
    inward.rotate(Matrix.Rotation(heading, 2))
    side = Vector((-inward.y, inward.x))
    left, right = [], []
    for i in range(steps):
        t = i / steps
        wander = 0.0 if i == 0 else rng.uniform(-0.055, 0.055) * length
        spot = mouth + inward * (length * t) + side * wander
        half = (2.6 * (1 - t) + 0.5) * MM * rng.uniform(0.8, 1.3)
        left.append((spot + side * half)[:])
        right.append((spot - side * half)[:])
    tip = (mouth + inward * length)[:]
    return outline[:at] + left + [tip] + right[::-1] + outline[at + 1 :]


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


# --- meshes --------------------------------------------------------------------------------------------------


@dataclass
class Shape:
    """Triangles with their own texture coordinates. ``groups`` keeps surfaces apart: the edge between is hard."""

    points: list[Vector] = field(default_factory=list)
    faces: list[tuple[int, int, int]] = field(default_factory=list)
    uvs: list[Point] = field(default_factory=list)
    groups: list[str] = field(default_factory=list)

    def ring(self, points: Sequence[Sequence[float]]) -> list[int]:
        start = len(self.points)
        self.points.extend(Vector(p) for p in points)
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

    def cap(self, ring: list[int], extra: Sequence[Sequence[float]], up: bool, uv: Projection, group: str) -> None:
        """Fills a counter-clockwise ring, through the ``extra`` points inside it."""
        inner = self.ring(extra)
        ids = ring + inner
        flat = [self.points[i].xy for i in ids]
        _, _, faces, source, _, _ = delaunay_2d_cdt(flat, [], [list(range(len(ring)))], 1, 1e-7)
        for face in faces:
            corners = [ids[source[i][0]] for i in face]
            a, b, c = (self.points[i].xy for i in corners)
            if ((b - a).cross(c - a) > 0) != up:
                corners.reverse()
            self.triangle(corners, [uv(self.points[i].xy) for i in corners], group)


Projection = Callable[[Sequence[float]], Point]


def flat_mapping(region: Region, center: Point, turned: bool = False, mirrored: bool = False) -> Projection:
    """Planar mapping at true scale. ``center`` (0..1) places the piece's middle in the region."""
    width, height = region.size

    def uv(p: Sequence[float]) -> Point:
        x, y = (-p[0], -p[1]) if turned else (p[0], p[1])
        return region.uv(center[0] * width + (-x if mirrored else x), center[1] * height - y)

    return uv


@dataclass(frozen=True)
class Coat:
    """What a broken sheet is made of: total thickness, finish coat and the atlas regions that show it."""

    thick: float
    finish: float
    front: Projection
    back: Projection
    edge: Region
    seed: int
    chips: float = 14 * MM  # deepest loss of the finish at the arris
    slant: float = 7 * MM  # how far the break leans in or out


def smooth(low: float, high: float, value: float) -> float:
    t = min(max((value - low) / (high - low), 0.0), 1.0)
    return t * t * (3 - 2 * t)


def sheet(outline: Outline, coat: Coat, level: int, inner: Outline, crack: Callable[[Point], bool]) -> Shape:
    """A broken sheet. Level 0 has the chipped finish, a bared ledge and an uneven break; 2 is a plain prism."""
    if crosses(outline):
        raise ValueError("the outline meets itself: move the crack")
    shape = Shape()
    normals = outward_normals(outline)
    thick, seed = coat.thick, coat.seed

    def ring(inset: Callable[[Point], float], height: Callable[[Point], float]) -> list[int]:
        scale = 1.0
        while True:
            flat = [
                (p[0] - n.x * inset(p) * scale, p[1] - n.y * inset(p) * scale)
                for p, n in zip(outline, normals, strict=True)
            ]
            if not crosses(flat) or scale < 0.05:
                return shape.ring([(x, y, height(p)) for (x, y), p in zip(flat, outline, strict=True)])
            scale *= 0.7

    def noise(p: Point, per_meter: float, salt: int) -> float:
        return noise2(p[0] * per_meter + 91.7, p[1] * per_meter + 37.3, seed + salt)

    def lost(p: Point) -> float:
        if crack(p):
            return 0.4 * MM
        return 1.2 * MM + coat.chips * smooth(0.42, 0.78, noise(p, 18, 1)) + 3 * MM * noise(p, 90, 2)

    def lean(p: Point) -> float:
        return 0.0 if crack(p) else coat.slant * (noise(p, 7, 3) * 2 - 1) + 3 * MM * (noise(p, 60, 4) * 2 - 1)

    def under(p: Point) -> float:
        return 0.0 if crack(p) else max(lean(p) * 1.4 + 4 * MM * (noise(p, 45, 5) * 2 - 1), -4 * MM)

    bottom = ring(under, lambda p: 1.2 * MM * noise(p, 40, 9))
    if level == 0:
        finish = ring(lost, lambda p: thick - 0.5 * MM * noise(p, 50, 6))
        foot = ring(lambda p: lost(p) * 0.86, lambda p: thick - coat.finish * (0.8 + 0.4 * noise(p, 50, 7)))
        ledge = ring(
            lambda p: 0.3 * MM + 1.5 * MM * noise(p, 80, 10),
            lambda p: thick - coat.finish * 1.2 - lost(p) * 0.22 * noise(p, 60, 8),
        )
        middle = ring(lean, lambda p: thick * (0.34 + 0.25 * noise(p, 70, 11)))
        rings = [finish, foot, ledge, middle, bottom]
    elif level == 1:
        rings = [ring(lost, lambda _: thick), ring(lambda p: lean(p) * 0.4, lambda _: thick * 0.62), bottom]
    else:
        rings = [ring(lambda p: lost(p) * 0.5, lambda _: thick), bottom]

    travelled = coat.edge.size[0] * noise(outline[0], 5, 12) * 0.4
    count = len(outline)
    for i in range(count):
        j = (i + 1) % count
        run = math.dist(outline[i], outline[j])
        if travelled + run > coat.edge.size[0]:
            travelled = 0.0
        for depth, (upper, lower) in enumerate(itertools.pairwise(rings)):
            corners = [lower[i], lower[j], upper[j], upper[i]]
            ends = (travelled, travelled + run, travelled + run, travelled)
            if level == 0 and depth == 1:
                reach = [0.0, 0.0] + [
                    math.dist(shape.points[a].xy, shape.points[b].xy)
                    for a, b in ((upper[j], lower[j]), (upper[i], lower[i]))
                ]
                uvs = [LEDGE.uv(u, 2 * MM + r) for u, r in zip(ends, reach, strict=True)]
                shape.quad(corners, uvs, "ledge")
            else:
                uvs = [
                    coat.edge.uv(u, thick + EDGE_TOP - shape.points[c].z) for u, c in zip(ends, corners, strict=True)
                ]
                shape.quad(corners, uvs, "finish edge" if level == 0 and depth == 0 else "break")
        travelled += run

    if level == 2:
        inner = []
    front = [(x, y, thick + 1.2 * MM * (noise((x, y), 9, 13) * 2 - 1)) for x, y in inner]
    back = [(x, y, 2.4 * MM * (noise((x, y), 25, 14) * 2 - 1)) for x, y in inner]
    shape.cap(rings[0], front, True, coat.front, "paint")
    shape.cap(bottom, back, False, coat.back, "back")
    return shape


def inner_points(rng: random.Random, outline: Outline, spacing: float) -> Outline:
    """Loose grid of points well inside an outline, so a sheet can bend and its back can be uneven."""
    points = np.array(outline)
    low, high = points.min(0), points.max(0)
    found = []
    for x in np.arange(low[0] + spacing * 0.6, high[0], spacing):
        for y in np.arange(low[1] + spacing * 0.6, high[1], spacing):
            spot = (float(x) + rng.uniform(-0.3, 0.3) * spacing, float(y) + rng.uniform(-0.3, 0.3) * spacing)
            if distance_to(outline, spot) < -max(0.3 * spacing, 24 * MM):
                found.append(spot)
    return found


def tube(path: Sequence[Vector], radius: float, region: Region, start: float) -> Shape:
    """A three-sided wire along ``path``, closed at both ends."""
    shape = Shape()
    rings, along = [], [0.0]
    for i, point in enumerate(path):
        heading = (path[min(i + 1, len(path) - 1)] - path[max(i - 1, 0)]).normalized()
        side = heading.cross(Vector((0.13, 0.21, 1.0))).normalized()
        up = side.cross(heading)
        rings.append(
            shape.ring([point + (side * math.cos(a) + up * math.sin(a)) * radius for a in (0.5, 2.594, 4.689)])
        )
        if i:
            along.append(along[-1] + (point - path[i - 1]).length)
    for i, (r0, r1) in enumerate(itertools.pairwise(rings)):
        for k in range(3):
            m = (k + 1) % 3
            uvs = [region.uv(start + along[i + d], (4 + 7 * (k + e)) * MM) for d, e in ((0, 0), (0, 1), (1, 1), (1, 0))]
            shape.quad([r0[k], r0[m], r1[m], r1[k]], uvs, "wire")
    spot = [region.uv(start, 4 * MM + 2 * MM * k) for k in range(3)]
    shape.triangle(rings[0][::-1], spot, "wire")
    shape.triangle(rings[-1], spot, "wire")
    return shape


def netting(low: Point, high: Point) -> list[tuple[Point, Point, bool]]:
    """The hexagonal netting's wires over a rectangle as (end, end, twisted): cells as in :func:`hex_distance`."""
    row = HEX * math.sqrt(3) / 2
    side = HEX / math.sqrt(3)
    wires = []
    for j in range(math.floor(low[1] / row) - 1, math.ceil(high[1] / row) + 2):
        for i in range(math.floor(low[0] / HEX) - 1, math.ceil(high[0] / HEX) + 2):
            x, y = (i + (j % 2) / 2) * HEX, j * row
            top, corner = (x, y + side), (x + HEX / 2, y + side / 2)
            wires.append((top, corner, False))
            wires.append((top, (x - HEX / 2, y + side / 2), False))
            wires.append((corner, (x + HEX / 2, y - side / 2), True))
    return wires


@dataclass(frozen=True)
class Netting:
    """Torn wire sticking out of a slab where ``where`` says so (0..1, how much of ``reach``)."""

    region: Region
    reach: float
    where: Callable[[Point], float]
    offset: Point
    curl: float


def torn_wire(rng: random.Random, outline: Outline, net: Netting, seed: int) -> Shape:
    shape = Shape()
    points = np.array(outline)
    pad = net.reach + HEX
    ox, oy = net.offset
    low = (points[:, 0].min() - pad + ox, points[:, 1].min() - pad + oy)
    high = (points[:, 0].max() + pad + ox, points[:, 1].max() + pad + oy)

    def bent(p: Point, out: float) -> Vector:
        """Wire outside the cement is pulled about; inside it stays in its plane."""
        out = max(out, 0.0)
        pull = min(out / (30 * MM), 1.0)
        x = p[0] + pull * 9 * MM * (noise2(p[0] * 21, p[1] * 21, seed) * 2 - 1)
        y = p[1] + pull * 9 * MM * (noise2(p[0] * 21, p[1] * 21, seed + 1) * 2 - 1)
        lift = net.curl * out * (noise2(p[0] * 6, p[1] * 6, seed + 2) * 1.6 - 0.35) + pull * 6 * MM * (
            noise2(p[0] * 30, p[1] * 30, seed + 3) * 2 - 1
        )
        return Vector((x, y, WIRE_PLANE + lift))

    kept: list[tuple[Point, float, Point, float, float, bool]] = []
    for end_a, end_b, twisted in netting(low, high):
        a, b = (end_a[0] - ox, end_a[1] - oy), (end_b[0] - ox, end_b[1] - oy)
        out_a, out_b = distance_to(outline, a), distance_to(outline, b)
        if out_a > out_b:
            a, b, out_a, out_b = b, a, out_b, out_a
        limit = net.reach * net.where(((a[0] + b[0]) / 2, (a[1] + b[1]) / 2))
        if limit < 12 * MM or out_b < 2 * MM or out_a > limit:
            continue
        if out_b <= limit and rng.random() < 0.06:  # a wire missing inside the net
            continue
        kept.append((a, out_a, b, out_b, limit, twisted))

    def knot(p: Point) -> tuple[int, int]:
        return round((p[0] + ox) / (HEX / 8)), round((p[1] + oy) / (HEX / 8))

    held = {knot(a) for a, out_a, *_ in kept if out_a <= 0}
    while True:  # wires that hang on nothing fell off
        more = {k for a, _, b, *_ in kept for k in (knot(a), knot(b)) if {knot(a), knot(b)} & held} - held
        if not more:
            break
        held |= more

    for a, out_a, b, out_b, limit, twisted in kept:
        if knot(a) not in held:
            continue
        path = [bent(a, out_a), bent(b, out_b)]
        if out_b > limit and rng.random() < 0.6:  # torn here: the end is bent away
            free = path[0].lerp(path[1], rng.uniform(0.5, 1.0))
            kink = Vector((rng.uniform(-1, 1), rng.uniform(-1, 1), rng.uniform(-0.6, 1.2))) * rng.uniform(4, 10) * MM
            path = [path[0], free, free + kink]
        shape.join(tube(path, (1.05 if twisted else 0.8) * MM, net.region, rng.uniform(0.0, 0.12)))
    return shape


# --- stucco --------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class SlabPlan:
    """What sets one stucco piece apart."""

    size: Point
    corners: int
    points: tuple[int, int, int]  # outline points per level
    thick: float = STUCCO_THICK
    cracks: tuple[tuple[float, float, float], ...] = ()  # (place on the outline 0..1, length, heading)
    dish: float = 0.0  # rise of the ends, meters
    wire: tuple[Region, float, float, float] | None = None  # (region, reach, facing direction in turns, curl)
    corner: tuple[float, float, float] | None = None  # (crack start, crack end, hinge angle): held by the wire


STUCCO_PLANS: dict[str, SlabPlan] = {
    "stucco_shard_01": SlabPlan((0.072, 0.055), 4, (33, 12, 6)),
    "stucco_shard_02": SlabPlan((0.110, 0.066), 5, (33, 13, 6), thick=19 * MM),
    "stucco_shard_03": SlabPlan((0.150, 0.118), 5, (36, 14, 7)),
    "stucco_shard_04": SlabPlan((0.198, 0.105), 4, (40, 15, 7), thick=21 * MM),
    "stucco_slab_01": SlabPlan((0.34, 0.25), 5, (48, 17, 9), cracks=((0.18, 0.11, 0.3),)),
    "stucco_slab_02": SlabPlan((0.46, 0.33), 5, (52, 19, 10), wire=(RUST, 62 * MM, 0.04, 0.5)),
    "stucco_slab_03": SlabPlan(
        (0.60, 0.36), 5, (56, 20, 10), cracks=((0.30, 0.17, -0.4), (0.76, 0.10, 0.2)), dish=9 * MM
    ),
    "stucco_slab_04": SlabPlan(
        (0.72, 0.44), 5, (52, 20, 10), wire=(GALVANISED, 70 * MM, 0.55, 0.35), corner=(0.10, 0.34, 13.0)
    ),
    "stucco_slab_05": SlabPlan(
        (0.92, 0.47), 6, (48, 22, 11), cracks=((0.62, 0.21, 0.35),), dish=16 * MM, wire=(RUST, 60 * MM, 0.30, 0.6)
    ),
}


def stucco_piece(plan: SlabPlan, seed: int, level: int) -> Shape:
    rng = random.Random(seed)
    fine = broken_outline(rng, *plan.size, plan.corners)
    room = [max(0.0, 1 - (extent + 0.02) / whole) for extent, whole in zip(plan.size, PAINT.size, strict=True)]
    center = tuple(0.5 + rng.uniform(-0.5, 0.5) * r for r in room)
    turned, edge = rng.random() < 0.5, EDGES[seed % len(EDGES)]
    spread = [max(0.0, 1 - (extent + 0.02) / whole) for extent, whole in zip(plan.size, SCRATCH.size, strict=True)]
    behind = tuple(0.5 + rng.uniform(-0.5, 0.5) * r for r in spread)
    # The back is seen from below, where the atlas's X runs along the piece's X and its V along minus Y.
    coat = Coat(
        plan.thick,
        FINISH_COAT,
        flat_mapping(PAINT, (center[0], center[1]), turned),
        lambda p: SCRATCH.uv(behind[0] * SCRATCH.size[0] + p[0], behind[1] * SCRATCH.size[1] + p[1]),
        edge,
        seed * 13,
        chips=min(14 * MM, 0.10 * min(plan.size)),
        slant=min(7 * MM, 0.07 * min(plan.size)),
    )
    parts = [fine]
    if plan.corner:
        parts = list(split_outline(rng, fine, plan.corner[0], plan.corner[1]))
    piece = Shape()
    spacing = max(0.115, max(plan.size) / 6)
    for index, part in enumerate(parts):
        share = len(part) / len(fine)
        count = plan.points[level] if len(parts) == 1 else max(5, round(plan.points[level] * share))
        outline = simplify(part, count, (0.075, 0.2, 1e9)[level] if index == 0 else 1e9)
        inner = inner_points(random.Random(seed + 5), outline, spacing * (1 + level * 0.6))
        cut: set[Point] = set()
        if level < 2:
            for place, length, heading in plan.cracks:
                before = set(outline)
                at = min(range(len(outline)), key=lambda i: math.dist(outline[i], part[int(place * len(part))]))
                outline = add_crack(random.Random(seed + int(place * 100)), outline, at, length, heading, (6, 3)[level])
                cut |= set(outline) - before
            inner = [p for p in inner if distance_to(outline, p) < -22 * MM]
        body = sheet(outline, coat, level, inner, cut.__contains__)
        if plan.corner and index == 1:
            a, b = (Vector((*fine[int(place * len(fine))], 0.0)) for place in plan.corner[:2])
            axis = (b - a).normalized()
            gap = Vector((axis.y, -axis.x, 0.0)) * 5 * MM
            hinge = Matrix.Translation(a + gap) @ Matrix.Rotation(math.radians(-plan.corner[2]), 4, axis)
            body.move(hinge @ Matrix.Translation(-a))
        piece.join(body)
    if plan.wire and level == 0:
        region, reach, facing, curl = plan.wire
        toward = Vector((math.cos(facing * math.tau), math.sin(facing * math.tau)))

        def where(p: Point) -> float:
            aim = Vector((p[0] / plan.size[0], p[1] / plan.size[1])).normalized().dot(toward)
            return smooth(0.45, 0.85, aim) * (0.35 + 0.75 * noise2(p[0] * 14, p[1] * 14, seed + 40))

        offset = (behind[0] * SCRATCH.size[0], behind[1] * SCRATCH.size[1])
        piece.join(torn_wire(random.Random(seed + 9), fine, Netting(region, reach, where, offset, curl), seed))
    lean, half = rng.uniform(-0.4, 0.4), plan.size[0] / 2
    for p in piece.points:
        along = (p.x * math.cos(lean) + p.y * math.sin(lean)) / half
        p.z += plan.dish * along * abs(along) ** 0.6 * (1 if along > 0 else -0.5)
    return piece


# --- plaster on lath -----------------------------------------------------------------------------------------


@dataclass(frozen=True)
class LathPlan:
    size: Point  # of the plaster
    laths: int
    points: tuple[int, int, int]
    overhang: tuple[float, float]  # shortest and longest bare lath past the plaster's middle line


LATH_PLANS: dict[str, LathPlan] = {
    "plaster_lath_01": LathPlan((0.24, 0.15), 3, (30, 12, 6), (0.01, 0.09)),
    "plaster_lath_02": LathPlan((0.38, 0.23), 5, (34, 13, 5), (0.02, 0.14)),
    "plaster_lath_03": LathPlan((0.52, 0.275), 6, (36, 14, 5), (0.02, 0.17)),
}


def snapped_end(rng: random.Random, level: int) -> list[tuple[float, float]]:
    """Points across a lath's broken end as (place across 0..1, meters short of its longest splinter)."""
    if level == 1:
        return [(0.0, rng.uniform(0, 20) * MM), (rng.uniform(0.3, 0.7), 0.0), (1.0, rng.uniform(5, 30) * MM)]
    slope = rng.uniform(-30, 30) * MM  # the break runs off along the grain to one side
    places = [0.0, *sorted(rng.uniform(0.05, 0.95) for _ in range(5)), 1.0]
    points = [(place, 40 * MM + slope * (place - 0.5) + rng.gauss(0, 4.5) * MM) for place in places]
    for _ in range(rng.choice((1, 1, 2))):  # one or two long slivers stand out of a fairly blunt break
        root, wide, tall = rng.uniform(0.05, 0.75), rng.uniform(0.07, 0.2), rng.uniform(12, 34) * MM
        base = 40 * MM + slope * (root - 0.5)
        points = [p for p in points if not root - 0.03 < p[0] < root + wide + 0.03 or p[0] in (0.0, 1.0)]
        points += [(root, base), (root + wide * rng.uniform(0.2, 0.8), base - tall), (root + wide, base)]
    points.sort()
    return [(place, max(short, 0.0)) for place, short in points]


def lath(rng: random.Random, left: float, right: float, y: float, level: int, region: Region) -> Shape:
    """One sawn strip from ``left`` to ``right`` behind the plaster, both ends snapped."""
    shape = Shape()
    low, tilt = y - LATH_WIDE / 2, rng.uniform(-1.2, 1.2) * MM
    ends = [snapped_end(rng, level) for _ in range(2)]
    outline = [(left + short, low + LATH_WIDE * place) for place, short in reversed(ends[0])]
    outline += [(right - short, low + LATH_WIDE * place) for place, short in ends[1]]
    start = rng.uniform(0.0, max(region.size[0] - (right - left) - 0.01, 0.0))
    bow = rng.uniform(0.0, 3.5) * MM if level == 0 else 0.0

    def height(x: float) -> float:
        return tilt - bow * ((x - left) / (right - left) * 2 - 1) ** 2

    split = len(ends[0])
    top = shape.ring([(x, py, height(x)) for x, py in outline])
    under = []
    rising = rng.random() < 0.5  # which face the splinters stay with
    for i, (x, py) in enumerate(outline):  # the break slants through the thickness, and slivers run out thin
        inner = level == 0 and i not in (0, split - 1, split, len(outline) - 1)
        slip = rng.uniform(-3, 7) * MM if inner else 0.0
        side = outline[:split] if i < split else outline[split:]
        blunt = sorted(q[0] for q in side)[len(side) // 2]
        thin = 0.88 * smooth(4 * MM, 14 * MM, blunt - x if i < split else x - blunt) if inner else 0.0
        if not rising:
            shape.points[top[i]].z -= LATH_THICK * thin
        under.append((x + (slip if i < split else -slip), py, height(x) - LATH_THICK * (1 - thin if rising else 1)))
    bottom = shape.ring(under)
    down = 1 * MM

    def along(p: Sequence[float]) -> Point:
        return region.uv(start + p[0] - left, down + low + LATH_WIDE - p[1])

    def beneath(p: Sequence[float]) -> Point:
        return region.uv(start + right - p[0], down + p[1] - low)

    shape.cap(top, [], True, along, "wood")
    shape.cap(bottom, [], False, beneath, "wood under")
    for i in range(len(outline)):
        j = (i + 1) % len(outline)
        corners = [bottom[i], bottom[j], top[j], top[i]]
        (x0, y0), (x1, y1) = outline[i], outline[j]
        if i in (split - 1, len(outline) - 1):  # the two sawn sides
            uvs = [
                region.uv(start + abs(x - left), d)
                for x, d in ((x0, 12 * MM), (x1, 12 * MM), (x1, 4 * MM), (x0, 4 * MM))
            ]
            shape.quad(corners, uvs, "sawn")
        else:
            run = math.dist((x0, y0), (x1, y1))
            at = rng.uniform(0.0, SPLINTER.size[0] - run)
            uvs = [SPLINTER.uv(at + u, d) for u, d in ((0, 12 * MM), (run, 12 * MM), (run, 4 * MM), (0, 4 * MM))]
            shape.quad(corners, uvs, "splinter")
    return shape


def plaster_key(rng: random.Random, left: float, right: float, y: float) -> Shape:
    """Plaster squeezed through the gap between two laths, slumped over their backs and broken at its ends."""
    shape = Shape()
    steps = max(2, round((right - left) / 0.034))
    rings = []
    corner = (rng.uniform(0.02, 0.15), rng.uniform(0.05, 0.2))
    for i in range(steps + 1):
        x = left + (right - left) * i / steps + rng.uniform(-5, 5) * MM
        end = 0.55 if i in (0, steps) else 1.0
        wide_a, wide_b = (rng.uniform(6, 13) * MM * end for _ in range(2))
        drop = -LATH_THICK - rng.uniform(4, 9) * MM * end
        slump = rng.uniform(-3, 3) * MM
        stem = LATH_GAP / 2 - 0.3 * MM
        section = [
            (stem, 2 * MM),
            (-stem, 2 * MM),
            (-stem, -LATH_THICK),
            (-wide_a, -LATH_THICK - 1.5 * MM),
            (slump, drop),
            (wide_b, -LATH_THICK - 1.0 * MM),
            (stem, -LATH_THICK),
        ]
        rings.append(shape.ring([(x + rng.uniform(-3, 3) * MM, y + a, b) for a, b in section]))
    lengths = [0.0, 8, 18, 27, 38, 48, 56, 64]
    for r0, r1 in itertools.pairwise(rings):
        for k in range(7):
            m = (k + 1) % 7
            x0, x1 = (shape.points[r[k]].x - left + corner[0] * 0.3 for r in (r0, r1))
            d0, d1 = corner[1] + lengths[k] * MM, corner[1] + lengths[k + 1] * MM
            width = KEY.size[0]
            fold = math.floor(min(x0, x1) / (width * 0.75)) * width * 0.75
            uvs = [KEY.uv(x0 - fold, d0), KEY.uv(x0 - fold, d1), KEY.uv(x1 - fold, d1), KEY.uv(x1 - fold, d0)]
            shape.quad([r0[k], r0[m], r1[m], r1[k]], uvs, "key")
    for ring, flip in ((rings[0], True), (rings[-1], False)):
        for fan in ((0, 1, 2), (0, 2, 6), (2, 3, 4), (2, 4, 5), (2, 5, 6)):
            ids = [ring[k] for k in (fan[::-1] if flip else fan)]
            uvs = [KEY.uv(0.05 + shape.points[c].y - y, corner[1] - shape.points[c].z) for c in ids]
            shape.triangle(ids, uvs, "key end")
    return shape


def lath_comb(spans: Sequence[tuple[float, float]], rows: Sequence[float]) -> Shape:
    """All laths of the far version as one board whose ends follow theirs."""
    shape = Shape()
    outline = [(right, y) for (_, right), y in zip(spans, rows, strict=True)]
    outline += [(left, y) for (left, _), y in zip(spans[::-1], rows[::-1], strict=True)]
    stretch = (LATHS[-1].y + LATHS[-1].height - LATHS[0].y) / ATLAS
    low, high = rows[0] - LATH_WIDE / 2, rows[-1] + LATH_WIDE / 2
    tall = {rows[0]: low, rows[-1]: high}
    outline = [(x, tall.get(y, y)) for x, y in outline]
    left = min(x for x, _ in outline)

    def uv(p: Sequence[float]) -> Point:
        u, v = LATHS[0].uv(p[0] - left, 0.0)
        return u, v - (high - p[1]) / (high - low) * stretch

    top = shape.ring([(*p, 0.0) for p in outline])
    bottom = shape.ring([(*p, -LATH_THICK) for p in outline])
    shape.cap(top, [], True, uv, "wood")
    shape.cap(bottom, [], False, uv, "wood under")
    for i in range(len(outline)):
        j = (i + 1) % len(outline)
        run = min(math.dist(outline[i], outline[j]), SPLINTER.size[0])
        uvs = [SPLINTER.uv(u, d) for u, d in ((0, 12 * MM), (run, 12 * MM), (run, 4 * MM), (0, 4 * MM))]
        shape.quad([bottom[i], bottom[j], top[j], top[i]], uvs, "splinter")
    return shape


def lath_piece(plan: LathPlan, seed: int, level: int) -> Shape:
    rng = random.Random(seed)
    fine = broken_outline(rng, *plan.size, 5, 0.10)
    room = [max(0.0, 1 - (extent + 0.02) / whole) for extent, whole in zip(plan.size, INTERIOR.size, strict=True)]
    center = (0.5 + rng.uniform(-0.5, 0.5) * room[0], 0.5 + rng.uniform(-0.5, 0.5) * room[1])

    def back(p: Sequence[float]) -> Point:
        """Only slits of the back show between the laths, so folding the small region over it is not seen."""
        return KEY.uv(abs((p[0] + 2) % 0.4 - 0.2), abs((p[1] + 2) % 0.4 - 0.2))

    coat = Coat(PLASTER_THICK, PUTTY_COAT, flat_mapping(INTERIOR, center), back, PLASTER_EDGE, seed * 13, 16 * MM)
    outline = simplify(fine, plan.points[level], (0.06, 0.2, 1e9)[level])
    piece = sheet(outline, coat, level, inner_points(random.Random(seed + 5), outline, 0.12), lambda _: False)

    pitch = LATH_WIDE + LATH_GAP
    rows = [(i - (plan.laths - 1) / 2) * pitch + rng.uniform(-1.5, 1.5) * MM for i in range(plan.laths)]
    points = np.array(fine)
    spans = []
    for y in rows:
        near = points[np.abs(points[:, 1] - y) < LATH_WIDE]
        near = near if len(near) else points
        spans.append(
            (
                float(near[:, 0].min()) - rng.uniform(*plan.overhang),
                float(near[:, 0].max()) + rng.uniform(*plan.overhang),
            )
        )
    if level == 2:
        piece.join(lath_comb(spans, rows))
        return piece
    for i, ((left, right), y) in enumerate(zip(spans, rows, strict=True)):
        piece.join(lath(random.Random(seed + 100 + i), left, right, y, level, LATHS[(i + seed) % 3]))
    if level == 0:
        for (y0, y1), (span0, span1) in zip(itertools.pairwise(rows), itertools.pairwise(spans), strict=True):
            x, stop = max(span0[0], span1[0]) + 0.05, min(span0[1], span1[1]) - 0.05
            while x < stop:
                end = min(x + rng.uniform(0.05, 0.17), stop)
                if end - x > 0.03 and distance_to(fine, ((x + end) / 2, (y0 + y1) / 2)) < -5 * MM:
                    piece.join(plaster_key(rng, x, end, (y0 + y1) / 2))
                x = end + rng.uniform(0.01, 0.05)
    return piece


# --- export --------------------------------------------------------------------------------------------------


def to_object(shape: Shape, name: str, origin: Vector, material: bpy.types.Material) -> bpy.types.Object:
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata([p - origin for p in shape.points], [], shape.faces)
    mesh.materials.append(material)
    mesh.uv_layers.new(name="UVMap").uv.foreach_set("vector", np.array(shape.uvs, np.float32).ravel())
    mesh.shade_smooth()
    mesh.set_sharp_from_angle(angle=math.radians(38))
    sides: dict[tuple[int, int], set[str]] = {}
    for face, group in zip(shape.faces, shape.groups, strict=True):
        for a, b in itertools.pairwise((*face, face[0])):
            sides.setdefault((min(a, b), max(a, b)), set()).add(group)
    for edge in mesh.edges:
        a, b = edge.vertices
        if len(sides[min(a, b), max(a, b)]) > 1:
            edge.use_edge_sharp = True
    mask = mesh.color_attributes.new("Color", "FLOAT_COLOR", "CORNER")
    # White on the paint, black elsewhere: the engine multiplies it by each instance's colour.
    painted = np.repeat([1.0 if group == "paint" else 0.0 for group in shape.groups], 3)
    colors = np.ones((len(painted), 4), np.float32)
    colors[:, :3] = painted[:, None]
    mask.data.foreach_set("color", colors.ravel())
    mesh.color_attributes.active_color = mask
    mesh.color_attributes.render_color_index = 0
    built = bpy.data.objects.new(name, mesh)
    bpy.context.scene.collection.objects.link(built)
    return built


def build_pieces(out: Path, seed: int) -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    material = bpy.data.materials.new(SET)
    material.roughness = 0.9
    builders: list[tuple[str, Callable[[int], Shape]]] = []
    for index, (name, plan) in enumerate(STUCCO_PLANS.items()):
        builders.append((name, lambda level, p=plan, s=seed * 100 + index: stucco_piece(p, s, level)))
    for index, (name, lath_plan) in enumerate(LATH_PLANS.items()):
        builders.append((name, lambda level, p=lath_plan, s=seed * 100 + 50 + index: lath_piece(p, s, level)))
    for name, build in builders:
        shapes = [build(level) for level in range(3)]
        low, high = shapes[0].bounds()
        counts = []
        for shape, suffix in zip(shapes, ("", "_mid", "_far"), strict=True):
            to_object(shape, name + suffix, (low + high) / 2, material)
            counts.append(len(shape.faces))
        size = " x ".join(f"{v:.3f}" for v in high - low)
        print(f"{name}: {size} m, triangles {counts}")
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
    parser.add_argument("--seed", type=int, default=7)
    parser.add_argument("--skip-textures", action="store_true", help="only rebuild the meshes")
    argv = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]  # after Blender's own
    options = parser.parse_args(argv)
    options.out.mkdir(parents=True, exist_ok=True)
    if not options.skip_textures:
        paint_atlas(options.out)
    build_pieces(options.out, options.seed)


if __name__ == "__main__":
    main()
