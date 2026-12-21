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
