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
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, ImageFont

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


def stain(seed: int, out: Path, size: tuple[int, int] = (512, 768), streaks: float = 0.5) -> dict[str, Any]:
    """A water stain from a leak as an RGBA PNG for a wall Decal, leak at the top, running down.

    Dried water leaves its dissolved minerals at the edge, where it evaporates fastest (the "coffee ring"), and
    every wet-dry cycle leaves one more edge: the stain is a damp-darkened patch with darker nested tide lines,
    plus streaks that ran down from it. Alpha fades to zero before the border. ``streaks`` 0..1 sets how many."""
    width, height = size
    if not (64 <= width <= 4096 and 64 <= height <= 4096):
        raise AaaError("bad_request", "size must be within 64..4096 on each side.")
    if not 0.0 <= streaks <= 1.0:
        raise AaaError("bad_request", "streaks must be within 0..1.")
    rng = random.Random(seed)
    noise_rng = np.random.default_rng(seed)
    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32)
    # The wet area: an upright blob, widest near the top where the water came in, ragged by noise.
    cx, top = width * rng.uniform(0.42, 0.58), height * 0.12
    reach = height * rng.uniform(0.5, 0.62)
    across = width * rng.uniform(0.28, 0.38)
    down = np.clip((ys - top) / reach, 0.0, None)
    shape = 1.0 - np.hypot((xs - cx) / (across * (1.0 - 0.45 * np.clip(down, 0, 1))), down)
    wet = shape + 0.45 * _fbm(noise_rng, (height, width), 3)
    mottle = 0.5 + 0.5 * _fbm(noise_rng, (height, width), 10, 3)
    stain_a = np.clip(wet * 2.5, 0.0, 1.0) * (0.35 + 0.35 * mottle)
    # Tide lines: thin dark bands where the wet edge stopped; one per drying cycle, the oldest outermost. Each
    # cycle reached a little differently, so each line wanders on its own and fades in and out along its length.
    rings = np.zeros_like(wet)
    bloom = np.zeros_like(wet)
    for level in sorted(rng.uniform(0.0, 0.4) for _ in range(rng.randint(2, 4))):
        edge = wet + 0.08 * _fbm(noise_rng, (height, width), 6)
        strength = np.clip(0.6 + 0.8 * _fbm(noise_rng, (height, width), 4), 0.0, 1.0)
        rings = np.maximum(rings, np.exp(-(((edge - level) / 0.015) ** 2)) * strength * rng.uniform(0.6, 0.9))
        # Salts that crystallised as the edge dried: a pale band on the dry side of the line (efflorescence).
        bloom = np.maximum(bloom, np.exp(-(((edge - level + 0.035) / 0.025) ** 2)) * strength * rng.uniform(0.3, 0.6))
    # Streaks: water that ran down from the wet area's lower edge, fading and thinning as it went.
    runs = Image.new("L", (width, height), 0)
    draw = ImageDraw.Draw(runs)
    for _ in range(round(streaks * rng.randint(4, 9))):
        x = cx + across * rng.uniform(-0.6, 0.6)
        y = top + reach * rng.uniform(0.4, 0.8)
        length = height * rng.uniform(0.15, 0.4)
        thick = rng.uniform(0.006, 0.02) * width
        drift = rng.uniform(-1.0, 1.0)
        for step in range(24):
            t = step / 24
            drift += rng.uniform(-0.8, 0.8)
            nx, ny = x + drift, y + length / 24
            draw.line((x, y, nx, ny), fill=int(200 * (1.0 - t)), width=max(1, int(thick * (1.0 - 0.7 * t))))
            x, y = nx, ny
    run_a = np.asarray(runs.filter(ImageFilter.GaussianBlur(width * 0.004)), np.float32) / 255 * 0.6
    alpha = np.clip(np.maximum(stain_a, run_a) + rings * 0.7 + bloom * 0.6, 0.0, 1.0) * _edge_fade(height, width)
    alpha *= np.clip(ys / (height * 0.2), 0.0, 1.0) ** 1.5  # soft at the top too: no straight box edge on the wall
    # Colour: damp grey-brown, tide lines a darker rust-brown (iron and lime carried out of plaster).
    damp = np.array(rng.choice([(52, 46, 38), (46, 43, 40), (56, 46, 34)]), np.float32)
    tide = np.array((40, 28, 18), np.float32)
    salt = np.array((196, 190, 176), np.float32)
    mix = np.clip(rings * 1.5, 0.0, 1.0)[..., None]
    pale = np.clip(bloom * 1.5 - rings, 0.0, 1.0)[..., None]
    rgb = (damp * (1.0 - mix) + tide * mix) * (1.0 - pale) + salt * pale
    rgb *= (0.88 + 0.24 * mottle)[..., None]
    image = Image.fromarray(np.dstack([np.clip(rgb, 0, 255), alpha * 255]).astype(np.uint8), "RGBA")
    out.parent.mkdir(parents=True, exist_ok=True)
    image.save(out)
    return {
        "ok": True,
        "path": str(out),
        "seed": seed,
        "size": [width, height],
        "coverage": round(float(alpha.mean()), 4),
    }


def crack(seed: int, out: Path, size: int = 512, branches: int = 3) -> dict[str, Any]:
    """A plaster or concrete crack as an RGBA PNG for a Decal: a main crack wandering across, finer branches off
    it, a dark core with a lighter chipped margin, alpha fading out before the border. Any rotation fits."""
    if not 64 <= size <= 4096:
        raise AaaError("bad_request", "size must be within 64..4096.")
    if not 0 <= branches <= 12:
        raise AaaError("bad_request", "branches must be within 0..12.")
    rng = random.Random(seed)
    scale = 2
    big = size * scale
    core = Image.new("L", (big, big), 0)
    draw = ImageDraw.Draw(core)

    def walk(x: float, y: float, heading: float, length: float, width: float) -> list[tuple[float, float]]:
        points = [(x, y)]
        steps = max(4, int(length / (big * 0.02)))
        for i in range(steps):
            heading += rng.gauss(0.0, 0.35)
            x += np.cos(heading) * length / steps
            y += np.sin(heading) * length / steps
            points.append((x, y))
            taper = 1.0 - 0.8 * i / steps
            draw.line((*points[-2], x, y), fill=255, width=max(scale + 1, int(width * taper)))
        return points

    heading = rng.uniform(0, 2 * np.pi)
    start = (big / 2 - np.cos(heading) * big * 0.38, big / 2 - np.sin(heading) * big * 0.38)
    main = walk(*start, heading, big * 0.76, big * 0.014)
    for _ in range(branches):
        x, y = main[rng.randint(len(main) // 5, len(main) - 2)]
        walk(x, y, heading + rng.choice([-1, 1]) * rng.uniform(0.5, 1.2), big * rng.uniform(0.12, 0.3), big * 0.007)
    core_a = np.asarray(core.filter(ImageFilter.GaussianBlur(scale * 0.6)), np.float32) / 255
    margin = (
        np.asarray(
            core.filter(ImageFilter.MaxFilter(scale * 4 + 1)).filter(ImageFilter.GaussianBlur(scale * 2)), np.float32
        )
        / 255
    )
    margin = np.clip(margin - core_a, 0.0, 1.0)
    rgb: np.ndarray = np.zeros((big, big, 3), np.float32) + np.array(
        (200, 196, 186), np.float32
    )  # chipped edge: paler dust
    rgb = rgb * (1.0 - core_a[..., None]) + np.array((22, 20, 18), np.float32) * core_a[..., None]
    alpha = np.clip(core_a * 1.4 + 0.12 * margin, 0.0, 1.0)
    image = Image.fromarray(np.dstack([np.clip(rgb, 0, 255), alpha * 255]).astype(np.uint8), "RGBA")
    image = image.resize((size, size), Image.Resampling.LANCZOS)
    pixels = np.asarray(image, np.float32)
    pixels[..., 3] *= _edge_fade(size, size, 0.06)
    image = Image.fromarray(pixels.astype(np.uint8), "RGBA")
    out.parent.mkdir(parents=True, exist_ok=True)
    image.save(out)
    return {
        "ok": True,
        "path": str(out),
        "seed": seed,
        "size": [size, size],
        "coverage": round(float(pixels[..., 3].mean() / 255), 4),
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
