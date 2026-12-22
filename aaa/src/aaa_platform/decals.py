"""Procedural decal textures, so a scene can be dressed without stock art.

``leaf`` draws an ivy leaf (five pointed lobes, veins, a little damage) for foliage cards.

``graffiti`` paints a spray-can tag: each letter of a heavy sans font tilted, sheared and jostled off the
baseline, a thick outline in a second colour, a top-to-bottom fill fade, a highlight streak, overspray around
the piece, paint drips under it, and patchy ageing. The result is an RGBA PNG for a Decal node's albedo (its
alpha is the paint's coverage). One seed gives the same image on every machine with the same font file.
"""

from __future__ import annotations

import os
import random
import re
from itertools import pairwise
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont
from scipy.ndimage import distance_transform_edt

from aaa_platform.errors import AaaError

#: Heavy fonts tried in order (all free licences); AAA_DECAL_FONT overrides.
FONT_CANDIDATES = (
    "/usr/share/fonts/opentype/inter/InterDisplay-Black.otf",
    "/usr/share/fonts/opentype/inter/Inter-Black.otf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
    "C:/Windows/Fonts/arialbd.ttf",
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
)
PAINTS = (
    (230, 60, 50),
    (250, 190, 40),
    (80, 190, 220),
    (240, 240, 235),
    (170, 80, 200),
    (90, 200, 90),
    (245, 120, 40),
)
OUTLINES = ((20, 20, 24), (250, 250, 250), (30, 30, 90), (120, 20, 20))
MAX_TEXT = 12


def find_font() -> Path:
    chosen = os.environ.get("AAA_DECAL_FONT")
    for candidate in [chosen] if chosen else FONT_CANDIDATES:
        if candidate and Path(candidate).is_file():
            return Path(candidate)
    raise AaaError(
        "font_not_found",
        "No heavy font for decals. Install fonts-inter or fonts-dejavu, or set AAA_DECAL_FONT to a .ttf/.otf.",
    )


def graffiti(text: str, seed: int, out: Path, size: tuple[int, int] = (1024, 512), age: float = 0.5) -> dict[str, Any]:
    """Paints one tag into out (PNG, RGBA) and describes it."""
    if not re.fullmatch(rf"[A-Za-z0-9]{{1,{MAX_TEXT}}}", text):
        raise AaaError("bad_request", f"Tag text must be 1-{MAX_TEXT} letters or digits, got {text!r}.")
    if not 0.0 <= age <= 1.0:
        raise AaaError("bad_request", "age must be within 0..1.")
    width, height = size
    if not (128 <= width <= 4096 and 64 <= height <= 4096):
        raise AaaError("bad_request", "size must be within 128x64 .. 4096x4096.")
    font_path = find_font()
    rng = random.Random(seed)
    noise_rng = np.random.default_rng(seed)
    fill = np.array(rng.choice(PAINTS), np.float32)
    shade = fill * 0.55
    outline = np.array(rng.choice([o for o in OUTLINES if abs(sum(o) - fill.sum()) > 150]), np.float32)

    letters = _letters(text.upper(), font_path, rng, width, height)
    stroke = max(3, height // 30) | 1
    outline_mask = letters.filter(ImageFilter.MaxFilter(stroke))
    drips = _drips(letters, rng, height)
    overspray = np.asarray(outline_mask.filter(ImageFilter.GaussianBlur(height / 50)), np.float32) / 255

    paint = np.maximum(np.asarray(letters, np.float32) / 255, np.asarray(drips, np.float32) / 255 * 0.9)
    edge = np.asarray(outline_mask, np.float32) / 255
    rows = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None, None]
    fill_rgb = fill * (1.0 - rows) + shade * rows
    rgb = outline[None, None, :] * (1.0 - paint[..., None]) + fill_rgb * paint[..., None]

    # A highlight streak across the upper third of the letters, broken by the paint's speckle.
    core = np.asarray(letters.filter(ImageFilter.MinFilter(stroke * 2 + 1)), np.float32) / 255
    band = ((rows[..., 0] > 0.33) & (rows[..., 0] < 0.38)).astype(np.float32)
    speckle = _smooth_noise(noise_rng, (height, width), 1.2)
    streak = core * band * 0.35
    rgb = rgb * (1.0 - streak[..., None]) + 255.0 * streak[..., None]

    alpha = np.maximum(np.maximum(edge, paint), overspray * 0.3 * (0.5 + speckle))
    weathering = _smooth_noise(noise_rng, (height // 48 + 2, width // 48 + 2), 0.0)
    weathering = (
        np.asarray(
            Image.fromarray((weathering * 255).astype(np.uint8)).resize((width, height), Image.Resampling.BICUBIC),
            np.float32,
        )
        / 255
    )
    alpha *= np.clip(1.0 - age * 0.5 + (weathering - 0.5) * age * 1.6, 0.0, 1.0) * (0.92 + 0.08 * speckle)

    image = np.dstack([np.clip(rgb, 0, 255), np.clip(alpha * 255, 0, 255)]).astype(np.uint8)
    out.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(image, "RGBA").save(out)
    return {
        "ok": True,
        "path": str(out),
        "text": text.upper(),
        "seed": seed,
        "size": [width, height],
        "coverage": round(float((alpha > 0.1).mean()), 4),
        "font": font_path.name,
    }


def _letters(text: str, font_path: Path, rng: random.Random, width: int, height: int) -> Image.Image:
    """The letters as a coverage mask: each one tilted, sheared and off the baseline, packed tight so that
    neighbours overlap a little, then scaled to fit the image with a margin for the outline and drips."""
    glyph_size = int(height * 0.62)
    pieces: list[tuple[Image.Image, int]] = []
    for char in text:
        font = ImageFont.truetype(str(font_path), int(glyph_size * rng.uniform(0.85, 1.15)))
        canvas = Image.new("L", (glyph_size * 2, glyph_size * 2), 0)
        ImageDraw.Draw(canvas).text((glyph_size // 2, glyph_size // 3), char, font=font, fill=255)
        canvas = canvas.rotate(rng.uniform(-14, 14), resample=Image.Resampling.BICUBIC)
        shear = rng.uniform(-0.25, 0.1)
        canvas = canvas.transform(
            canvas.size, Image.Transform.AFFINE, (1, shear, 0, 0, 1, 0), resample=Image.Resampling.BICUBIC
        )
        box = canvas.getbbox()
        if box:
            pieces.append((canvas.crop(box), int(rng.uniform(-0.06, 0.06) * glyph_size)))
    overlap = [rng.uniform(0.78, 0.9) for _ in pieces]
    total = sum(int(piece.width * share) for (piece, _), share in zip(pieces, overlap, strict=True))
    total += pieces[-1][0].width if pieces else 0
    strip = Image.new("L", (max(total, 1), glyph_size * 2), 0)
    x = 0
    for (piece, lift), share in zip(pieces, overlap, strict=True):
        strip.paste(255, (x, glyph_size - piece.height // 2 + lift), piece)
        x += int(piece.width * share)
    box = strip.getbbox() or (0, 0, 1, 1)
    strip = strip.crop(box)
    scale = min(width * 0.88 / strip.width, height * 0.62 / strip.height)
    strip = strip.resize(
        (max(1, int(strip.width * scale)), max(1, int(strip.height * scale))), Image.Resampling.LANCZOS
    )
    mask = Image.new("L", (width, height), 0)
    mask.paste(strip, ((width - strip.width) // 2, int(height * 0.12)))
    return mask


def _drips(letters: Image.Image, rng: random.Random, height: int) -> Image.Image:
    """Paint runs from the lowest edge of a few letter columns."""
    coverage = np.asarray(letters) > 128
    drips = Image.new("L", letters.size, 0)
    columns = np.nonzero(coverage.any(axis=0))[0]
    if columns.size == 0:
        return drips
    draw = ImageDraw.Draw(drips)
    for _ in range(rng.randint(4, 9)):
        x = int(columns[rng.randrange(columns.size)])
        bottom = int(np.max(np.nonzero(coverage[:, x])[0]))
        length = int(height * rng.uniform(0.04, 0.2))
        width = max(2, height // rng.randint(80, 160))
        end = (x + rng.randint(-2, 2), min(bottom + length, height - width - 1))
        draw.line((x, bottom, *end), fill=255, width=width)
        draw.ellipse((end[0] - width, end[1] - width, end[0] + width, end[1] + width), fill=255)
    return drips


def _smooth_noise(rng: np.random.Generator, shape: tuple[int, int], blur: float) -> np.ndarray:
    """Seeded noise in 0..1, optionally blurred."""
    field = Image.fromarray((rng.random(shape, dtype=np.float32) * 255).astype(np.uint8))
    if blur > 0:
        field = field.filter(ImageFilter.GaussianBlur(blur))
    return np.asarray(field, np.float32) / 255


def leaf(seed: int, out: Path, size: int = 256) -> dict[str, Any]:
    """An ivy leaf as an RGBA PNG for alpha-cut foliage cards: a five-lobed outline, darker veins from the
    stalk, a lighter margin, colour noise and a few bites out of the edge. Leaf stalk at the bottom centre."""
    if not 32 <= size <= 2048:
        raise AaaError("bad_request", "size must be within 32..2048.")
    rng = random.Random(seed)
    noise_rng = np.random.default_rng(seed)
    scale = 4  # supersampled, then reduced: smooth edges without a vector library
    big = size * scale
    centre = np.array([big / 2, big * 0.6])
    points = []
    lobes = [(-84, 0.30), (-44, 0.40), (0, 0.46), (44, 0.40), (84, 0.30)]
    for angle in np.linspace(-118, 118, 240):
        weight = sum(
            length * rng.uniform(0.98, 1.0) * np.exp(-(((angle - lobe) / 24.0) ** 2)) for lobe, length in lobes
        )
        radius = big * max(weight, 0.2)
        theta = np.radians(angle - 90)
        points.append((centre[0] + radius * np.cos(theta), centre[1] + radius * np.sin(theta)))
    shape = Image.new("L", (big, big), 0)
    ImageDraw.Draw(shape).polygon(points, fill=255)
    draw = ImageDraw.Draw(shape)
    for _ in range(rng.randint(0, 3)):  # bites
        angle = np.radians(rng.uniform(-200, 20))
        reach = big * rng.uniform(0.36, 0.44)
        x, y = centre[0] + reach * np.cos(angle), centre[1] + reach * np.sin(angle)
        radius = big * rng.uniform(0.03, 0.07)
        draw.ellipse((x - radius, y - radius, x + radius, y + radius), fill=0)
    stalk = Image.new("L", (big, big), 0)
    ImageDraw.Draw(stalk).line((big / 2, centre[1], big / 2, big * 0.86), fill=255, width=max(2, big // 60))
    veins = Image.new("L", (big, big), 0)
    vein_draw = ImageDraw.Draw(veins)
    for lobe, length in lobes:
        theta = np.radians(lobe - 90)
        end = (centre[0] + big * length * 0.85 * np.cos(theta), centre[1] + big * length * 0.85 * np.sin(theta))
        vein_draw.line((centre[0], centre[1], *end), fill=255, width=max(1, big // 120))
    shape_a = np.asarray(shape, np.float32) / 255
    vein_a = np.asarray(veins.filter(ImageFilter.GaussianBlur(scale)), np.float32) / 255
    edge = shape_a - np.asarray(shape.filter(ImageFilter.MinFilter(scale * 6 + 1)), np.float32) / 255
    base = np.array(rng.choice([(48, 92, 34), (58, 102, 40), (70, 98, 36), (92, 96, 38)]), np.float32)
    mottling = (
        np.asarray(
            Image.fromarray((noise_rng.random((big // 32, big // 32)) * 255).astype(np.uint8))
            .resize((big, big), Image.Resampling.BICUBIC)
            .filter(ImageFilter.GaussianBlur(scale * 4)),
            np.float32,
        )[..., None]
        / 255
    )
    rgb = base * (0.8 + 0.4 * mottling)
    rgb = rgb * (1.0 - 0.35 * vein_a[..., None]) + np.array([140, 150, 90], np.float32) * 0.35 * vein_a[..., None]
    rgb = rgb * (1.0 + 0.25 * edge[..., None])
    stalk_a = np.asarray(stalk, np.float32) / 255
    rgb = rgb * (1.0 - stalk_a[..., None]) + np.array([70, 60, 35], np.float32) * stalk_a[..., None]
    alpha = np.maximum(shape_a, stalk_a)
    image = Image.fromarray(np.dstack([np.clip(rgb, 0, 255), alpha * 255]).astype(np.uint8), "RGBA")
    image = image.resize((size, size), Image.Resampling.LANCZOS)
    out.parent.mkdir(parents=True, exist_ok=True)
    image.save(out)
    return {"ok": True, "path": str(out), "seed": seed, "size": [size, size], "coverage": round(float(alpha.mean()), 4)}


def _fbm(rng: np.random.Generator, shape: tuple[int, int], cells: int, octaves: int = 4) -> np.ndarray:
    """Seeded fractal noise in about -1..1: coarse random grids upscaled smoothly, each octave finer and weaker."""
    height, width = shape
    total = np.zeros(shape, np.float32)
    amplitude, weight = 1.0, 0.0
    for octave in range(octaves):
        n = cells * 2**octave
        grid = Image.fromarray((rng.random((max(2, n * height // width), n)) * 255).astype(np.uint8))
        total += amplitude * (
            np.asarray(grid.resize((width, height), Image.Resampling.BICUBIC), np.float32) / 127.5 - 1
        )
        weight += amplitude
        amplitude *= 0.5
    return total / weight


def _edge_fade(height: int, width: int, margin: float = 0.08) -> np.ndarray:
    """1 inside, falling to 0 at the border, so a decal never shows its rectangle."""
    ys = np.minimum(np.arange(height), np.arange(height)[::-1]) / (height * margin)
    xs = np.minimum(np.arange(width), np.arange(width)[::-1]) / (width * margin)
    return np.clip(np.minimum.outer(ys, xs), 0.0, 1.0) ** 1.5


def _over(rgb: np.ndarray, alpha: np.ndarray, colour: tuple[int, int, int], cover: np.ndarray) -> np.ndarray:
    """Lays a colour over a straight-alpha layer; returns the new alpha and writes the colour into rgb."""
    total = cover + alpha * (1.0 - cover)
    share = np.where(total > 1e-4, cover / np.maximum(total, 1e-4), 0.0)[..., None]
    rgb += (np.array(colour, np.float32) - rgb) * share
    return np.asarray(total)


def _save_decal(rgb: np.ndarray, alpha: np.ndarray, out: Path) -> None:
    pixels = np.dstack([rgb, alpha * 255.0])
    out.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(np.clip(pixels + 0.5, 0, 255).astype(np.uint8), "RGBA").save(out)


#: Damp plaster dries to a warm brown; the tide line is darker (iron and dirt carried to the edge); salt is pale.
#: The renderer blends towards these in linear light, so each is darker than a dark concrete wall (sRGB 65-85):
#: a lighter damp or tide colour would brighten that wall instead of staining it.
STAIN_DAMP = ((44, 33, 17), (41, 32, 19), (46, 33, 16))
STAIN_TIDE = (26, 17, 9)
STAIN_SALT = (134, 125, 108)


def stain(seed: int, out: Path, size: tuple[int, int] = (512, 768), streaks: float = 0.5) -> dict[str, Any]:
    """A water stain from a leak as an RGBA PNG for a wall Decal, leak at the top, running down.

    Water seeps in along the top and runs down as a few broad tongues and thinner runs (``streaks`` 0..1 sets how
    many). It dries at its edge first and leaves what it dissolved there (the "coffee ring"), so every wet-dry cycle
    is a damp-darkened area with a dark tide line, sharp on the dry side and soft on the wet one; three to five
    cycles that reached differently overlap. Here and there salts crystallised just outside a line, a little paler.
    Transparent pixels keep the damp colour: mipmaps average colour without alpha, and a pale one would bleed in."""
    width, height = size
    if not (64 <= width <= 4096 and 64 <= height <= 4096):
        raise AaaError("bad_request", "size must be within 64..4096 on each side.")
    if not 0.0 <= streaks <= 1.0:
        raise AaaError("bad_request", "streaks must be within 0..1.")
    rng = random.Random(seed)
    noise_rng = np.random.default_rng(seed)
    shape = (height, width)
    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32)
    ys = ys / height
    aspect = height / width
    # Everything below is in image widths. The noise bends the paths: water follows the wall's bumps.
    xs = xs / width + 0.035 * _fbm(noise_rng, shape, 3, 2) + 0.007 * _fbm(noise_rng, shape, 16, 3)
    ragged = 0.03 * _fbm(noise_rng, shape, 7, 3) + 0.008 * _fbm(noise_rng, shape, 40, 3)
    top = 0.07
    centre = rng.uniform(0.44, 0.56)
    # [x, half width, length as a share of the height, how much of the width is left at the tip]
    tongues = [
        [centre + rng.uniform(-0.2, 0.2), rng.uniform(0.06, 0.17), rng.uniform(0.12, 0.5), rng.uniform(0.4, 0.8)]
        for _ in range(rng.randint(3, 5))
    ]
    runs = [
        [centre + rng.uniform(-0.25, 0.25), rng.uniform(0.009, 0.024), rng.uniform(0.35, 0.85), rng.uniform(0.15, 0.4)]
        for _ in range(round(streaks * rng.randint(6, 12)))
    ]

    dry = np.ones(shape, np.float32)  # what still shows of the wall under the damp of all cycles
    clean = np.ones(shape, np.float32)  # and under their tide lines
    salt = np.zeros(shape, np.float32)
    # Blotchy, and combed downwards by the running water.
    comb = np.asarray(
        Image.fromarray((noise_rng.random((5, 56)) * 255).astype(np.uint8)).resize(
            (width, height), Image.Resampling.BICUBIC
        ),
        np.float32,
    )
    blotch = _fbm(noise_rng, shape, 6, 5)
    uneven = np.clip(0.55 + 0.5 * comb / 255 + 0.75 * blotch, 0.25, 1.3)
    cycles = rng.randint(3, 5)
    for cycle in range(cycles):
        reach = 1.0 - 0.6 * cycle / cycles  # the first soaking went furthest
        inside = np.full(shape, -1.0, np.float32)  # distance in from the wet edge, about
        room = np.zeros(shape, np.float32)  # how ragged the edge may be: less on a thin run, or it falls apart
        for x, half, length, tip in tongues + [r for r in runs if rng.random() < 0.75]:
            long = length * reach * rng.uniform(0.85, 1.1)
            wide = half * (0.55 + 0.45 * reach) * rng.uniform(0.85, 1.15)
            along = np.clip((ys - top) / long, 0.0, 1.0)
            edge = wide * (1.0 - (1.0 - tip) * along**0.7)
            past = np.maximum(np.maximum(top - ys, ys - (top + long)), 0.0) * aspect
            finger = edge - np.hypot(xs - x - 0.02 * (cycle - 1) * along, past)
            blend = np.clip(0.5 + 0.5 * (finger - inside) / 0.03, 0.0, 1.0)  # neighbours run together smoothly
            room = room * (1.0 - blend) + np.clip(edge / 0.07, 0.1, 1.0) * blend
            inside = inside * (1.0 - blend) + finger * blend + 0.03 * blend * (1.0 - blend)
        inside += room * (ragged + 0.045 * _fbm(noise_rng, shape, 6, 4))
        wet = np.clip(inside * width / 2.0 + 0.5, 0.0, 1.0)  # a two pixel edge
        depth = np.maximum(inside, 0.0)
        low = np.clip((ys - top) / 0.45, 0.0, 1.0)  # the front rests lowest, so the line there is strongest
        patchy = np.clip(0.75 + 1.1 * _fbm(noise_rng, shape, 5, 3), 0.12, 1.2) * (0.45 + 0.55 * low)
        dry *= 1.0 - wet * uneven * (0.27 + 0.22 * np.exp(-depth / 0.045)) * rng.uniform(0.8, 1.2)
        clean *= 1.0 - np.clip(wet * patchy * np.exp(-depth / 0.0055) * rng.uniform(0.45, 0.75), 0.0, 1.0)
        crystals = np.clip(3.0 * _fbm(noise_rng, shape, 13, 4) - 0.75, 0.0, 1.0)
        salt = np.maximum(salt, crystals * np.exp(-(((inside + 0.007) / 0.008) ** 2)) * 0.13)
    # Fades in under the source, ends before every border, and gets thinner as the water ran out.
    seep = np.clip((ys - 0.02 + 0.05 * blotch) / 0.14, 0.0, 1.0)
    fade = seep * seep * (3.0 - 2.0 * seep) * _edge_fade(height, width, 0.05) * (1.0 - 0.35 * ys)

    rgb = np.zeros((*shape, 3), np.float32) + np.array(rng.choice(STAIN_DAMP), np.float32)
    alpha = (1.0 - dry) * fade
    alpha = _over(rgb, alpha, STAIN_SALT, salt * fade)
    alpha = _over(rgb, alpha, STAIN_TIDE, (1.0 - clean) * fade)
    _save_decal(rgb, alpha, out)
    return {
        "ok": True,
        "path": str(out),
        "seed": seed,
        "size": [width, height],
        "coverage": round(float(alpha.mean()), 4),
    }


CRACK_CORE = (13, 11, 9)
CRACK_SOIL = (50, 39, 28)
CRACK_DUST = (116, 108, 95)


def crack(seed: int, out: Path, size: int = 512, branches: int = 3) -> dict[str, Any]:
    """A plaster or concrete crack as an RGBA PNG for a Decal: any rotation fits, alpha is zero at the border.

    The path breaks at angles at every scale (midpoint displacement); its two edges are ragged on their own, so the
    near-black gap opens and pinches to a hairline; ``branches`` leave it at 35-80 degrees, thinner than the main
    crack there, some fork again. Bits chipped off one side show paler dust, and dirt that washed into the
    crack darkens a soft band along it. That band also carries it at a distance: the gap is a few millimetres, so
    mipmaps average it away. Transparent pixels hold the dirt's colour, never a pale one that would bleed in."""
    if not 64 <= size <= 4096:
        raise AaaError("bad_request", "size must be within 64..4096.")
    if not 0 <= branches <= 12:
        raise AaaError("bad_request", "branches must be within 0..12.")
    rng = random.Random(seed)
    noise_rng = np.random.default_rng(seed)
    scale = 4 if size <= 1024 else 2
    big = size * scale
    gap = Image.new("L", (big, big), 0)
    chips = Image.new("L", (big, big), 0)
    draw, chip_draw = ImageDraw.Draw(gap), ImageDraw.Draw(chips)

    def path(start: np.ndarray, end: np.ndarray) -> np.ndarray:
        points = [start, end]
        while float(np.hypot(*(points[1] - points[0]))) > big * 0.004:
            finer = [points[0]]
            for p, q in pairwise(points):
                across = np.array([p[1] - q[1], q[0] - p[0]])
                finer += [p + (q - p) * rng.uniform(0.35, 0.65) + across * rng.triangular(-0.24, 0.24), q]
            points = finer
        return np.array(points)

    def split(points: np.ndarray, widest: float, open_start: bool) -> np.ndarray:
        """Draws one crack along points and returns its width at each."""
        count = len(points)
        share = np.linspace(0.0, 1.0, count)
        taper = np.minimum(1.0, (1.0 - share) / 0.7) ** 0.8
        if not open_start:
            taper *= np.minimum(1.0, share / 0.25 + 0.15)
        knots = max(4, count // 14)
        pinch = np.interp(share * knots, np.arange(knots + 1), [rng.uniform(0.3, 1.25) for _ in range(knots + 1)])
        widths = np.maximum(widest * taper * pinch, scale * 0.55)
        tangent = np.gradient(points, axis=0)
        normal = np.column_stack([-tangent[:, 1], tangent[:, 0]]) / np.maximum(np.hypot(*tangent.T), 1e-6)[:, None]
        left, right = (
            points + side * normal * (widths * [rng.uniform(0.25, 0.75) for _ in range(count)])[:, None]
            for side in (1.0, -1.0)
        )
        for i in range(count - 1):
            draw.polygon([tuple(p) for p in (left[i], left[i + 1], right[i + 1], right[i])], fill=255)
        for i in range(1, count - 1):
            if widths[i] < widest * 0.35 or rng.random() > 0.11:
                continue
            side = rng.choice([-1.0, 1.0])
            radius = widths[i] * rng.uniform(0.7, 2.2)
            spin = rng.uniform(0, 2 * np.pi)
            corners = [
                points[i]
                + side * normal[i] * (widths[i] * 0.4 + radius * 0.4)
                + radius * rng.uniform(0.45, 1.0) * np.array([np.cos(spin + k), np.sin(spin + k)])
                for k in np.linspace(0, 2 * np.pi, rng.randint(5, 8), endpoint=False)
            ]
            (draw if radius < widths[i] * 1.1 else chip_draw).polygon([tuple(p) for p in corners], fill=255)
        return widths

    def grow(points: np.ndarray, widths: np.ndarray, number: int, level: int) -> None:
        for k in range(number):
            # Spread along the crack, so branches do not leave it in one bunch.
            at = int(len(points) * (0.12 + 0.7 * (k + rng.uniform(0.1, 0.9)) / number))
            ahead = points[min(at + 12, len(points) - 1)] - points[max(at - 12, 0)]
            angle = np.arctan2(ahead[1], ahead[0]) + rng.choice([-1, 1]) * np.radians(rng.uniform(35, 80))
            length = big * rng.uniform(0.13, 0.34) * 0.6**level
            child = path(points[at], points[at] + length * np.array([np.cos(angle), np.sin(angle)]))
            child_widths = split(child, max(widths[at] * rng.uniform(0.5, 0.85), scale * 0.8), True)
            if level == 0 and rng.random() < 0.55:
                grow(child, child_widths, 1, 1)

    heading = rng.uniform(0, 2 * np.pi)
    half = big * 0.44 * np.array([np.cos(heading), np.sin(heading)])
    middle = big / 2 + big * np.array([rng.uniform(-0.04, 0.04), rng.uniform(-0.04, 0.04)])
    main = path(middle - half, middle + half)
    grow(main, split(main, big * 0.0095, False), branches, 0)

    shape = (size, size)
    core, chipped = (np.asarray(m.resize(shape, Image.Resampling.BOX), np.float32) / 255 for m in (gap, chips))
    away = distance_transform_edt(core < 0.2).astype(np.float32) / size
    patchy = np.clip(0.6 + 1.3 * _fbm(noise_rng, shape, 7, 4), 0.1, 1.3)
    rgb = np.zeros((*shape, 3), np.float32) + np.array(CRACK_SOIL, np.float32)
    alpha = patchy * (0.34 * np.exp(-away / 0.006) + 0.12 * np.exp(-away / 0.026))
    alpha[away > 0.12] = 0.0
    grain = np.clip(0.7 + 0.8 * _fbm(noise_rng, shape, 60, 2), 0.0, 1.0)
    worn = np.clip(4.0 * _fbm(noise_rng, shape, 12, 3) - 0.6, 0.0, 1.0) * np.exp(-((away * size / 1.6) ** 2))
    alpha = _over(rgb, alpha, CRACK_DUST, np.maximum(chipped * 0.45, worn * 0.35) * grain)
    alpha = _over(rgb, alpha, CRACK_CORE, core)
    alpha = alpha * _edge_fade(size, size, 0.06)
    _save_decal(rgb, alpha, out)
    return {
        "ok": True,
        "path": str(out),
        "seed": seed,
        "size": [size, size],
        "coverage": round(float(alpha.mean()), 4),
    }


#: Church-glass colours: ruby, cobalt, amber, emerald, violet, gold, sky, rose.
GLASS = (
    (175, 25, 35),
    (30, 60, 170),
    (230, 140, 25),
    (25, 130, 70),
    (110, 40, 150),
    (235, 195, 60),
    (70, 150, 210),
    (210, 80, 120),
)


def stained_glass(seed: int, out: Path, size: tuple[int, int] = (512, 1024)) -> dict[str, Any]:
    """A leaded stained-glass window as an RGBA PNG: Voronoi panes mirrored left to right, a ring of warm panes
    round a rose in the upper middle, a lead border. Alpha is opacity: lead 1.0, glass about 0.86, so one image
    can colour a window's glass, the light a bake passes through it and the patch the sun throws on the floor."""
    width, height = size
    if not (64 <= width <= 4096 and 64 <= height <= 4096):
        raise AaaError("bad_size", "Width and height must be 64 to 4096.")
    rng = np.random.default_rng(seed)
    count = 14 + int(rng.integers(0, 6))  # panes on the left half; the right half mirrors them
    left = np.column_stack([rng.uniform(0, width / 2, count), rng.uniform(0, height, count)])
    points = np.vstack([left, np.column_stack([width - left[:, 0], left[:, 1]])])
    rose = np.array([width / 2, height * 0.3])
    warm = (0, 2, 5, 7)
    colours = np.array(
        [
            GLASS[warm[rng.integers(0, len(warm))]]
            if np.hypot(*(p - rose)) < width * 0.35
            else GLASS[rng.integers(0, 8)]
            for p in left
        ],
        np.float32,
    )
    colours = np.vstack([colours, colours])
    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32) + 0.5  # pixel centres, so the halves mirror exactly
    nearest = np.full((height, width), np.inf, np.float32)
    second = np.full((height, width), np.inf, np.float32)
    owner = np.zeros((height, width), np.int32)
    for index, (px, py) in enumerate(points):
        distance = np.hypot(xs - px, ys - py)
        closer = distance < nearest
        second = np.where(closer, nearest, np.minimum(second, distance))
        owner = np.where(closer, index, owner)
        nearest = np.minimum(nearest, distance)
    lead_width = max(2.0, width / 110)
    lead = (second - nearest) < lead_width
    ring = np.abs(np.hypot(xs - rose[0], ys - rose[1]) - width * 0.18) < lead_width * 0.6
    border = (
        (xs < lead_width * 2) | (xs >= width - lead_width * 2) | (ys < lead_width * 2) | (ys >= height - lead_width * 2)
    )
    lead = lead | ring | border
    # Seedy glass: slow streaks of thickness, so a pane is not one flat colour.
    streaks = np.asarray(
        Image.fromarray((rng.random((height // 16 + 1, width // 16 + 1)) * 255).astype(np.uint8)).resize(
            (width, height), Image.Resampling.BICUBIC
        ),
        np.float32,
    )
    streaks = (streaks + streaks[:, ::-1]) / 2  # mirrored like the panes
    shade = 0.8 + 0.4 * (streaks / 255)
    rgb = np.clip(colours[owner] * shade[..., None], 0, 255)
    rgb[lead] = (28, 25, 22)
    # Glass mostly opaque: a renderer blends it over the bright sky (it cannot filter), so the colour must come
    # from the glass itself (AaaStainedGlass makes it glow); 0.6 read as pastel over the sky (2026-12-21).
    alpha = np.where(lead, 255, 220).astype(np.float32)
    image = Image.fromarray(np.dstack([rgb, alpha]).astype(np.uint8), "RGBA")
    out.parent.mkdir(parents=True, exist_ok=True)
    image.save(out)
    return {
        "ok": True,
        "path": str(out),
        "seed": seed,
        "size": [width, height],
        "panes": len(points),
        "lead": round(float(lead.mean()), 4),
    }


#: The fork's own Inter Bold (SIL OFL, thirdparty/fonts), so poster text is the same on every machine; system
#: heavy fonts (find_font) are the fallback outside the fork.
POSTER_FONT = Path(__file__).resolve().parents[3] / "thirdparty" / "fonts" / "Inter_Bold.woff2"
#: Poster and sign colour schemes: (background, accent, ink).
POSTER_SCHEMES = {
    "paper": [
        ((238, 230, 208), (28, 70, 140), (34, 32, 30)),
        ((240, 232, 214), (176, 38, 36), (30, 30, 34)),
        ((236, 228, 204), (22, 112, 118), (36, 34, 30)),
    ],
    "sign": [((236, 236, 228), (180, 30, 30), (24, 24, 26)), ((236, 236, 228), (26, 66, 140), (24, 24, 26))],
}


def poster(
    lines: list[str], seed: int, out: Path, style: str = "paper", size: tuple[int, int] = (512, 724), age: float = 0.5
) -> dict[str, Any]:
    """An old poster or enamel sign as an RGBA PNG for a wall Decal: the first line is the title, the rest the body.

    ``paper``: a printed poster, a title band and body text, then age: the sun bleaches it towards yellow, a fold
    leaves creases, damp leaves a tide mark at the bottom, grime gathers at the edges and a corner is torn off
    (alpha 0 there). ``sign``: enamelled steel, a border and text, then age: the enamel chips (dark steel ringed
    by rust) and rust runs down from each chip. ``age`` 0..1 scales all of it. Same seed, same picture."""
    width, height = size
    if not (64 <= width <= 4096 and 64 <= height <= 4096):
        raise AaaError("bad_request", "size must be within 64..4096 on each side.")
    if style not in POSTER_SCHEMES:
        raise AaaError("bad_request", f"style must be one of {sorted(POSTER_SCHEMES)}.")
    if not 0.0 <= age <= 1.0:
        raise AaaError("bad_request", "age must be within 0..1.")
    if not lines or not lines[0].strip():
        raise AaaError("bad_request", "Give at least a title line.")
    font = POSTER_FONT if POSTER_FONT.is_file() else find_font()
    rng = random.Random(seed)
    noise_rng = np.random.default_rng(seed)
    background, accent, ink = rng.choice(POSTER_SCHEMES[style])
    image = Image.new("RGB", (width, height), background)
    draw = ImageDraw.Draw(image)
    margin = round(min(width, height) * 0.07)
    if style == "paper":
        band = round(height * 0.3)
        draw.rectangle((0, 0, width, band), fill=accent)
        _fit_text(draw, lines[0], font, (margin, margin, width - margin, band - margin), background)
        for wave in range(3):  # a printed wave motif under the band
            y0 = band + height * (0.05 + 0.03 * wave)
            points = [(x, y0 + height * 0.01 * np.sin(x / width * 4 * np.pi)) for x in range(0, width + 8, 8)]
            draw.line(points, fill=accent, width=max(2, height // 120))
        body_top = round(band + height * 0.18)
    else:
        stripe = max(3, round(min(width, height) * 0.035))
        margin = stripe * 4  # text clear of the border stripe
        draw.rectangle((stripe, stripe, width - 1 - stripe, height - 1 - stripe), outline=accent, width=stripe)
        title_h = round(height * (0.42 if len(lines) > 1 else 0.8))
        _fit_text(draw, lines[0], font, (margin, margin, width - margin, margin + title_h), accent)
        body_top = margin + title_h + round(height * 0.04)
    body = [line for line in lines[1:] if line.strip()]
    if body:
        step = (height - margin - body_top) / len(body)
        if step < 12:
            raise AaaError("bad_request", f"{len(body)} body lines do not fit a {width}x{height} {style}: give fewer.")
        boxes = [
            (margin, round(body_top + i * step), width - margin, round(body_top + (i + 0.8) * step))
            for i in range(len(body))
        ]
        common = min(_fit_size(draw, line, font, box) for line, box in zip(body, boxes, strict=True))
        for line, box in zip(body, boxes, strict=True):  # one size for the whole body, as a printer would set it
            _fit_text(draw, line, font, box, ink, common)
    rgb = np.asarray(image, np.float32)
    alpha = np.ones((height, width), np.float32)
    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32)
    if style == "paper":
        # Sun bleaching: everything drifts towards old-paper yellow, unevenly.
        fade = age * (0.35 + 0.25 * _fbm(noise_rng, (height, width), 3))
        rgb = rgb * (1 - fade[..., None]) + np.array((226, 210, 168), np.float32) * fade[..., None]
        # Fold creases: a thin light ridge with a dark side, across the middle and down the middle.
        crease = np.exp(-(((ys - height * rng.uniform(0.46, 0.54)) / 1.5) ** 2))
        crease += np.exp(-(((xs - width * rng.uniform(0.46, 0.54)) / 1.5) ** 2))
        rgb = rgb * (1 - 0.25 * age * crease[..., None])
        # Damp tide mark from the bottom: a darker wet zone with a brown line at its edge.
        wet = (height - ys) / height + 0.08 * _fbm(noise_rng, (height, width), 5) - rng.uniform(0.12, 0.25) * age
        line = np.exp(-((wet / 0.012) ** 2)) * age
        rgb = rgb * (1 - 0.18 * age * (wet < 0)[..., None]) * (1 - 0.45 * line[..., None])
        rgb += np.array((60, 36, 10), np.float32) * (0.3 * line)[..., None]
        # A torn corner: a jagged diagonal cut off one corner.
        corner = rng.choice([(0, 0), (1, 0), (0, 1), (1, 1)])
        u = xs / width if corner[0] == 0 else 1 - xs / width
        v = ys / height if corner[1] == 0 else 1 - ys / height
        # Never deeper than the margin, so the tear stays clear of the text box (u + v there >= the margin's share).
        depth = min(0.12 + 0.12 * age, 0.9 * (margin / width + margin / height))
        tear = (u + v) - depth - 0.03 * _fbm(noise_rng, (height, width), 24, 2)
        alpha = np.clip(tear * 80, 0.0, 1.0) if age > 0 else alpha
    else:
        # Enamel chips: where noise peaks, nearer the edges first; steel shows dark, rimmed with rust.
        edge = 1 - _edge_fade(height, width, 0.12)
        chip_field = _fbm(noise_rng, (height, width), 14) + 0.6 * edge - (1.45 - 0.9 * age)
        chip = np.clip(chip_field * 12, 0.0, 1.0)
        rim = np.clip(chip_field * 12 + 1.5, 0.0, 1.0) - chip
        rust = np.array((104, 52, 22), np.float32)
        rgb = rgb * (1 - chip[..., None]) + np.array((44, 40, 38), np.float32) * chip[..., None]
        rgb = rgb * (1 - 0.8 * rim[..., None]) + rust * (0.8 * rim)[..., None]
        # Rust runs: the chips' rust smeared downwards.
        runs = Image.fromarray((np.clip(chip + rim, 0, 1) * 255).astype(np.uint8))
        runs = runs.filter(ImageFilter.BoxBlur(1)).resize((width, height // 8)).resize((width, height))
        run = np.asarray(runs, np.float32) / 255 * age * 0.5
        shifted = np.roll(run, height // 16, axis=0)
        shifted[: height // 16] = 0
        rgb = rgb * (1 - shifted[..., None] * 0.6) + rust * (shifted * 0.6)[..., None]
        # Rounded corners.
        radius = min(width, height) * 0.06
        cx = np.clip(xs, radius, width - 1 - radius)
        cy = np.clip(ys, radius, height - 1 - radius)
        alpha = np.clip(radius - np.hypot(xs - cx, ys - cy) + 0.5, 0.0, 1.0)
    # Grime gathers at the edges.
    grime = (1 - _edge_fade(height, width, 0.1)) * age * (0.5 + 0.5 * _fbm(noise_rng, (height, width), 8))
    rgb *= (1 - 0.35 * grime)[..., None]
    picture = Image.fromarray(np.dstack([np.clip(rgb, 0, 255), alpha * 255]).astype(np.uint8), "RGBA")
    out.parent.mkdir(parents=True, exist_ok=True)
    picture.save(out)
    return {
        "ok": True,
        "path": str(out),
        "seed": seed,
        "style": style,
        "size": [width, height],
        "lines": lines,
        "font": font.name,
        "coverage": round(float(alpha.mean()), 4),
    }


def _fit_size(draw: ImageDraw.ImageDraw, text: str, font_path: Path, box: tuple[int, int, int, int]) -> int:
    """The largest font size at which ``text`` fits in ``box``."""
    left, top, right, bottom = box
    size = max(8, bottom - top)
    while size > 8:
        x0, y0, x1, y1 = draw.textbbox((0, 0), text, font=ImageFont.truetype(str(font_path), size))
        if x1 - x0 <= right - left and y1 - y0 <= bottom - top:
            break
        size = int(size * 0.92)
    return size


def _fit_text(
    draw: ImageDraw.ImageDraw,
    text: str,
    font_path: Path,
    box: tuple[int, int, int, int],
    fill: tuple[int, ...],
    size: int | None = None,
) -> None:
    """Draws ``text`` centred in ``box`` at ``size``, or the largest size that fits."""
    left, top, right, bottom = box
    size = size or _fit_size(draw, text, font_path, box)
    font = ImageFont.truetype(str(font_path), size)
    x0, y0, x1, y1 = draw.textbbox((0, 0), text, font=font)
    draw.text(((left + right - (x1 - x0)) / 2 - x0, (top + bottom - (y1 - y0)) / 2 - y0), text, font=font, fill=fill)
