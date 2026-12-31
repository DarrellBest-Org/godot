"""Worn ceramic tile as data: a set of tiles in every state from sound to gone, and a tileable grime map.

``aaa tile-wear`` writes three images for ``addons/aaa_render/shaders/tile_surface.gdshaderinc``:

- ``<prefix>_shape.png``, a texture array of ``LAYERS`` tile faces. RG is the surface slope, B the height (0.96 on the
  glazed face, 0 at the bottom of the mortar bed), A the glaze that is left (0 where the clay body shows).
- ``<prefix>_look.png``, the same layers: R cracks and crazing (where dirt collects), G glaze tone, B ceramic (0 where
  the tile has gone and the bed shows), A roughness variation.
- ``<prefix>_grime.png``, one image that repeats in both directions: R flaking dirt film, G run-off streaks (V runs
  down), B settlement cracks that cross many tiles, A fine pitting. R, G and A are histogram-equalized, so a
  shader that keeps the values above ``1 - amount`` covers exactly ``amount`` of the surface.

``<prefix>.provenance.json`` records how they were made (provenance.py), for ``aaa validate``.

The layers are ordered by state (``STATES``). A shader picks a state per tile from how hard that place is worn and a
layer within it at random, so one set covers a whole building and nothing repeats in step. Breakage follows how glazed
tile fails: cracks run edge to edge and stop at older cracks, pieces between them drop out, the brittle glaze spalls
back from every broken edge and shows the clay. The same seed gives the same bytes.
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image
from scipy import ndimage

from aaa_platform import provenance
from aaa_platform.errors import AaaError

#: State name -> number of layers, in layer order. tile_surface.gdshaderinc has the same counts.
STATES = {"sound": 20, "chipped": 12, "cracked": 12, "broken": 12, "bed": 8}
LAYERS = sum(STATES.values())
COLUMNS = 8
#: Depth between the glazed face (height 1) and the bottom of the mortar bed (height 0), and the tile's width: they
#: set the slopes stored in RG, which are per meter and do not depend on the size a material lays the tile at.
BED_DEPTH_M = 0.009
TILE_M = 0.15
#: Slopes are stored as a signed square root of slope / SLOPE_RANGE, with 128 for level: a glaze's faint warp takes
#: more than one step of eight bits, and a level face is exactly level.
SLOPE_RANGE = 2.0
#: Stored height of the glazed face; the room above it keeps the warp from clipping.
FACE = 0.96
SUPERSAMPLE = 2

ARRAY_IMPORT = """[remap]

importer="2d_array_texture"
type="CompressedTexture2DArray"

[params]

compress/mode=2
compress/high_quality=true
compress/lossy_quality=0.7
compress/hdr_compression=1
compress/channel_pack=1
mipmaps/generate=true
mipmaps/limit=-1
slices/horizontal={columns}
slices/vertical={rows}
"""
IMAGE_IMPORT = """[remap]

importer="texture"
type="CompressedTexture2D"

[params]

compress/mode=2
compress/high_quality=true
compress/lossy_quality=0.7
compress/hdr_compression=1
compress/normal_map=2
compress/channel_pack=0
mipmaps/generate=true
mipmaps/limit=-1
roughness/mode=1
process/fix_alpha_border=false
process/premult_alpha=false
detect_3d/compress_to=0
"""


#: How each image repeats: the arrays are sheets of separate tiles, whose edges never meet.
TILING = {"shape": "none", "look": "none", "grime": "both"}


def generate(
    prefix: Path,
    seed: int = 0,
    tile_pixels: int = 256,
    grime_pixels: int = 2048,
    *,
    author: str,
    licence: str,
) -> dict[str, Any]:
    """Writes the set to ``<prefix>_{shape,look,grime}.png`` with import settings and a provenance record, and
    describes it. ``author`` holds the rights to the result and chose ``licence``: neither has a default."""
    author, licence = provenance.validate_author(author), provenance.validate_licence(licence)
    if tile_pixels not in (64, 128, 256, 512):
        raise AaaError("bad_request", "tile_pixels must be 64, 128, 256 or 512.")
    if grime_pixels not in (256, 512, 1024, 2048, 4096):
        raise AaaError("bad_request", "grime_pixels must be a power of two within 256..4096.")
    if seed < 0:
        raise AaaError("bad_request", "seed must be 0 or more.")
    if prefix.is_dir():
        raise AaaError("bad_path", f"{prefix} is a folder: give a prefix inside it, such as {prefix / 'worn'}.")
    shape, look = tiles(seed, tile_pixels)
    layout = {"columns": COLUMNS, "rows": LAYERS // COLUMNS}
    prefix.parent.mkdir(parents=True, exist_ok=True)
    files = {
        "shape": (sheet(shape), ARRAY_IMPORT.format(**layout)),
        "look": (sheet(look), ARRAY_IMPORT.format(**layout)),
        "grime": (grime(seed, grime_pixels), IMAGE_IMPORT),
    }
    written = {}
    for name, (image, settings) in files.items():
        path = prefix.with_name(f"{prefix.name}_{name}.png")
        # Settings first: an open editor may import the image the moment it lands. An import file Godot has filled in
        # (its uid and paths) is kept if it imports the right kind of texture.
        importer = path.with_name(path.name + ".import")
        kind = settings.split('importer="')[1].split('"')[0]
        if not importer.is_file() or f'importer="{kind}"' not in importer.read_text(encoding="utf-8"):
            importer.write_text(settings, encoding="utf-8")
        Image.fromarray(image, "RGBA").save(path)
        written[name] = str(path)
    record = provenance.write_record(
        prefix,
        generator="aaa tile-wear",
        source="aaa_platform.tilewear",
        revision=provenance.source_revision(__file__),
        seed=seed,
        author=author,
        licence=licence,
        parameters={"tile_pixels": tile_pixels, "grime_pixels": grime_pixels},
        files={name: (Path(path), TILING[name]) for name, path in written.items()},
    )
    return {
        "ok": True,
        "seed": seed,
        "layers": LAYERS,
        "states": STATES,
        "tile_pixels": tile_pixels,
        **written,
        "record": str(record),
    }


def tiles(seed: int, pixels: int) -> tuple[np.ndarray, np.ndarray]:
    """The shape and look layers as uint8 [layer, y, x, rgba]."""
    shape = np.empty((LAYERS, pixels, pixels, 4), np.uint8)
    look = np.empty_like(shape)
    layer = 0
    for state, count in STATES.items():
        for index in range(count):
            rng = np.random.default_rng([seed, layer])
            severity = (index + 0.5) / count
            fields = bed(rng, pixels) if state == "bed" else tile(rng, pixels, state, severity)
            shape[layer], look[layer] = pack(*fields, pixels)
            layer += 1
    # Shaders lay the last broken tiles next to the holes: most left first, least left last.
    first = STATES["sound"] + STATES["chipped"] + STATES["cracked"]
    broken = slice(first, first + STATES["broken"])
    order = np.argsort(-look[broken, ..., 2].mean((1, 2)), kind="stable")
    shape[broken], look[broken] = shape[broken][order], look[broken][order]
    return shape, look


def sheet(layers: np.ndarray) -> np.ndarray:
    """Layers laid out row by row in one image, the way Godot's array importer slices it."""
    count, height, width, channels = layers.shape
    grid = layers.reshape(count // COLUMNS, COLUMNS, height, width, channels)
    return grid.transpose(0, 2, 1, 3, 4).reshape(count // COLUMNS * height, COLUMNS * width, channels)


# --- one tile ---------------------------------------------------------------------------------------------------

Fields = tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, np.ndarray, np.ndarray]


def tile(rng: np.random.Generator, pixels: int, state: str, severity: float) -> Fields:
    """Height, glaze, cracks, tone, ceramic and roughness of one tile, at SUPERSAMPLE times ``pixels``."""
    n = pixels * SUPERSAMPLE
    y, x = (np.mgrid[0:n, 0:n] + 0.5) / n
    ragged = noise(rng, n, 5, 7) * 0.6 + noise(rng, n, 18, 4) * 0.25 + noise(rng, n, 60, 3) * 0.15

    border = np.minimum(np.minimum(x, 1.0 - x), np.minimum(y, 1.0 - y))
    ceramic = np.ones((n, n), bool)
    # Distance (in tile widths) to the nearest broken edge, for the spalled glaze beside it.
    broken_edge = np.full((n, n), 1.0)
    cracks = np.zeros((n, n))

    lines = {"sound": 0, "chipped": 0, "cracked": 1 + round(severity * 2), "broken": 2 + round(severity * 2)}[state]
    pieces = np.zeros((n, n), np.int64)
    line_distance = np.full((n, n), 1.0)
    for line in range(lines):
        angle = rng.uniform(0.0, np.pi)
        anchor = rng.uniform(0.25, 0.75, 2)
        bend = noise(rng, n, 2, 6) * 0.10 + ragged * 0.035
        side = (x - anchor[0]) * np.cos(angle) + (y - anchor[1]) * np.sin(angle) + bend
        # A later crack stops at the older ones: it splits one existing piece only.
        target = rng.choice(np.unique(pieces)) if line else 0
        inside = pieces == target
        line_distance = np.where(inside, np.minimum(line_distance, np.abs(side)), line_distance)
        pieces = np.where(inside & (side > 0.0), line + 1, pieces)
    if lines:
        width = rng.uniform(0.0025, 0.0055)
        cracks = np.maximum(cracks, 1.0 - smoothstep(width * 0.5, width * 1.6, line_distance))

    if state == "broken":
        names, areas = np.unique(pieces, return_counts=True)
        gone_share, order = 0.0, rng.permutation(len(names))
        wanted = 0.2 + 0.55 * severity
        for pick in order[:-1]:  # one piece always stays
            if gone_share >= wanted:
                break
            ceramic &= pieces != names[pick]
            gone_share += areas[pick] / n**2
        if ceramic.all():
            ceramic &= pieces != names[order[0]]
        broken_edge = ndimage.distance_transform_edt(ceramic) / n

    # Chips: shells knocked out of the edges and corners, glaze first.
    chips = {
        "sound": int(rng.integers(0, 3)),
        "chipped": 3 + round(severity * 6),
        "cracked": int(rng.integers(1, 5)),
        "broken": int(rng.integers(2, 6)),
    }[state]
    scale = {"sound": 0.03, "chipped": 0.05 + 0.13 * severity, "cracked": 0.05, "broken": 0.07}[state]
    shell = np.zeros((n, n))
    for _ in range(chips):
        along = rng.choice([0.0, 1.0]) if rng.random() < 0.3 else rng.random()  # corners go first
        across = rng.choice([0.0, 1.0])
        centre = (along, across) if rng.random() < 0.5 else (across, along)
        radius = scale * rng.uniform(0.5, 1.5)
        distance = np.hypot((x - centre[0]) * rng.uniform(0.7, 1.4), (y - centre[1]) * rng.uniform(0.7, 1.4))
        shell = np.maximum(shell, 1.0 - distance / radius + ragged * 0.7)
    chip_depth = np.clip(shell, 0.0, 1.0) * np.where(shell > 0.0, 1.0, 0.0)
    chipped = smoothstep(0.0, 0.06, shell)

    spall = 0.012 + 0.03 * np.clip(ragged + 0.35, 0.0, 1.0)  # how far the glaze broke back from the fracture
    lost = np.maximum(chipped, 1.0 - smoothstep(spall * 0.8, spall, broken_edge) if state == "broken" else 0.0)
    flecks = smoothstep(0.52, 0.56, noise(rng, n, 45, 3) * (0.5 + noise(rng, n, 4, 2)) + 0.12 * severity)
    if state != "sound":
        lost = np.maximum(lost, flecks * 0.9)
    along_crack = 1.0 - smoothstep(0.004, 0.010, line_distance + 0.012 * ragged)
    lost = np.maximum(lost, along_crack * smoothstep(0.1, 0.5, noise(rng, n, 7, 3)))
    glaze = np.clip(1.0 - lost, 0.0, 1.0) * ceramic

    # Height: a pressed face rounding over at its edge, a slow warp from the kiln, chips and spalls dished out.
    rounding = 0.022 + 0.008 * ragged
    edge = np.clip(border / np.maximum(rounding, 0.004), 0.0, 1.0)
    height = 1.0 - 0.14 * (1.0 - np.sqrt(np.clip(1.0 - (1.0 - edge) ** 2, 0.0, 1.0)))
    warp = noise(rng, n, 1.5, 2) * 0.020 + noise(rng, n, 9, 3) * 0.004
    height += warp - (1.0 - glaze) * 0.03 - 0.28 * chip_depth * (1.0 + 0.4 * ragged) - 0.10 * cracks
    grain = noise(rng, n, 90, 3)
    height += (1.0 - glaze) * grain * 0.02
    # Pieces of a cracked tile no longer sit level: each has let go by its own amount.
    if lines:
        tilt = rng.normal(0.0, 0.05, (lines + 1, 2))
        drop = rng.uniform(0.0, 0.035, lines + 1)
        height += (x - 0.5) * tilt[pieces, 0] + (y - 0.5) * tilt[pieces, 1] - drop[pieces]
    mortar = bed_height(rng, n)
    height = np.where(ceramic, height, mortar)

    crazing = cells(rng, n, 16, 0.10) * smoothstep(0.35, 0.65, 0.5 + noise(rng, n, 2.5, 3)) * 0.45
    crazing *= glaze if severity > 0.3 or state != "sound" else 0.0
    dirt = np.maximum(cracks, crazing) * ceramic
    # Glaze pools in the middle and thins over the edges; iron specks and cloudy firing marks.
    tone = 0.5 + noise(rng, n, 2.2, 4) * 0.42 - 0.16 * (1.0 - smoothstep(0.0, 0.05, border)) + grain * 0.05
    tone -= 0.35 * smoothstep(0.34, 0.42, noise(rng, n, 70, 2))
    tone = np.where(ceramic, tone, 0.5 + 0.5 * noise(rng, n, 8, 5) + 0.3 * grain)
    rough = 0.5 + 0.5 * noise(rng, n, 6, 5) + 0.25 * scratches(rng, n)
    return height, glaze, dirt, tone, ceramic.astype(np.float64), rough


def bed(rng: np.random.Generator, pixels: int) -> Fields:
    """What a fallen tile leaves: mortar combed by the trowel, squashed flat and torn where the tile stuck."""
    n = pixels * SUPERSAMPLE
    none = np.zeros((n, n))
    height = bed_height(rng, n)
    grain = noise(rng, n, 80, 3)
    tone = 0.5 + 0.5 * noise(rng, n, 5, 6) + 0.35 * grain + 0.5 * (height - 0.15)
    return height, none, smoothstep(0.55, 0.7, 0.5 + noise(rng, n, 22, 4)) * 0.5, tone, none, 0.6 + 0.3 * grain


def bed_height(rng: np.random.Generator, n: int) -> np.ndarray:
    y, x = (np.mgrid[0:n, 0:n] + 0.5) / n
    angle = rng.uniform(-0.5, 0.5) + rng.choice([0.0, np.pi / 2.0])
    sweep = (x * np.cos(angle) + y * np.sin(angle)) + 0.08 * noise(rng, n, 1.2, 3)
    ridges = 0.5 + 0.5 * np.cos(sweep * 2.0 * np.pi * rng.uniform(9.0, 13.0))
    squashed = smoothstep(-0.12, 0.22, noise(rng, n, 2.6, 5))  # the tile pressed these ridges flat
    torn = smoothstep(0.12, 0.2, noise(rng, n, 4, 6))
    height = 0.10 + 0.16 * ridges**1.5 * (1.0 - squashed) + 0.13 * squashed - 0.14 * torn
    result: np.ndarray = height + 0.05 * noise(rng, n, 30, 4) + 0.03 * noise(rng, n, 100, 2)
    return result


def pack(
    height: np.ndarray,
    glaze: np.ndarray,
    cracks: np.ndarray,
    tone: np.ndarray,
    ceramic: np.ndarray,
    rough: np.ndarray,
    pixels: int,
) -> tuple[np.ndarray, np.ndarray]:
    step = TILE_M / height.shape[0]
    down, right = np.gradient(ndimage.gaussian_filter(height, 0.7) * BED_DEPTH_M, step)
    slopes = shrink(np.stack([right, down], -1), pixels) / SLOPE_RANGE
    slopes = np.sign(slopes) * np.sqrt(np.minimum(np.abs(slopes), 1.0))
    rest = to_bytes(shrink(np.stack([height * FACE, glaze], -1), pixels))
    shape = np.concatenate([np.round(slopes * 127.0 + 128.0).astype(np.uint8), rest], -1)
    look = np.stack([cracks, tone, ceramic, rough], -1)
    return shape, to_bytes(shrink(look, pixels))


# --- the grime map ----------------------------------------------------------------------------------------------


def grime(seed: int, pixels: int) -> np.ndarray:
    """The tileable grime map as uint8 [y, x, rgba]; it is meant to span about 4 m."""
    rng = np.random.default_rng([seed, 1000])
    n = pixels
    # Dirt film: broad patches whose edges flake in small angular pieces.
    broad = wrapped(rng, n, 3, 5)
    flakes = plates(rng, n, 90) * 0.5 + plates(rng, n, 220) * 0.3
    film = equalize(broad + 0.10 * flakes + 0.10 * wrapped(rng, n, 40, 5))

    # Run-off: drips of every width, each a column that starts somewhere and thins as it runs down.
    columns = np.zeros((n, n))
    ramp = np.arange(n) / n
    for _ in range(420):
        centre, start = rng.random(2)
        length, width = rng.uniform(0.15, 0.95), 0.0011 * rng.lognormal(1.0, 0.65)
        fall = (ramp - start) % 1.0
        body = np.clip(1.0 - fall / length, 0.0, 1.0) ** 0.7 * smoothstep(0.0, rng.uniform(0.01, 0.12), fall)
        reach = min(int(width * 4 * n) + 2, n // 2)
        offsets = np.arange(-reach, reach + 1)
        wander = np.cumsum(rng.normal(0.0, 0.00012 * np.sqrt(2048 / n), n))
        wander -= ramp * wander[-1]
        x = (centre + np.roll(wander, int(start * n))) * n
        base = np.floor(x).astype(np.int64)
        across = (offsets[None, :] - (x - base)[:, None]) / (width * n)
        value = body[:, None] * np.exp(-(across**2)) * rng.uniform(0.4, 1.0)
        rows = np.repeat(np.arange(n)[:, None], len(offsets), 1)
        cells_x = (base[:, None] + offsets[None, :]) % n
        columns[rows, cells_x] = np.maximum(columns[rows, cells_x], value)
    veil = wrapped(rng, n, 4, 4)
    broken = np.clip(0.75 + 1.1 * wrapped(rng, n, 14, 6), 0.0, 1.0)  # dirt has let go here and there along a run
    streaks = equalize(columns * broken + 0.45 * veil + 0.12 * wrapped(rng, n, 24, 5))

    distance = settlement_cracks(rng, n)
    line = np.clip(1.0 - distance / 0.006, 0.0, 1.0)  # a soft ramp: the shader sets the width, mips stay smooth
    pits = equalize(wrapped(rng, n, 60, 5) + 0.5 * wrapped(rng, n, 300, 2))
    return to_bytes(np.stack([film, streaks, line, pits], -1))


def settlement_cracks(rng: np.random.Generator, n: int) -> np.ndarray:
    """Distance (in map widths) to cracks that wander across the map: some borders of large wrapped cells."""
    small = min(n, 1024)
    y, x = (np.mgrid[0:small, 0:small] + 0.5) / small
    x = x + 0.05 * wrapped(rng, small, 5, 6)
    y = y + 0.05 * wrapped(rng, small, 5, 6)
    points = rng.random((9, 2))
    near = np.full((3, small, small), 9.0)
    owner = np.zeros((2, small, small), np.int64)
    for index, point in enumerate(points):
        dx = np.abs(x % 1.0 - point[0])
        dy = np.abs(y % 1.0 - point[1])
        d = np.hypot(np.minimum(dx, 1.0 - dx), np.minimum(dy, 1.0 - dy))
        first, second = d < near[0], (d >= near[0]) & (d < near[1])
        near[1], owner[1] = np.where(first, near[0], near[1]), np.where(first, owner[0], owner[1])
        near[0], owner[0] = np.where(first, d, near[0]), np.where(first, index, owner[0])
        near[1], owner[1] = np.where(second, d, near[1]), np.where(second, index, owner[1])
    # Only some borders are cracked: decided per pair of cells.
    keep = rng.random((len(points), len(points))) < 0.45
    keep = keep & keep.T | np.triu(keep) | np.triu(keep).T
    distance = np.where(keep[owner[0], owner[1]], (near[1] - near[0]) * 0.5, 1.0)
    grown = Image.fromarray(distance.astype(np.float32)).resize((n, n), Image.Resampling.BILINEAR)
    return np.asarray(grown, np.float64)


# --- helpers ----------------------------------------------------------------------------------------------------


def smoothstep(low: Any, high: Any, value: Any) -> np.ndarray:
    t = np.clip((value - low) / np.maximum(np.asarray(high) - low, 1e-9), 0.0, 1.0)
    result: np.ndarray = t * t * (3.0 - 2.0 * t)
    return result


def wrapped(rng: np.random.Generator, n: int, cells_across: float, octaves: int) -> np.ndarray:
    """Fractal noise that repeats at the edges, about -0.5..0.5: random phases under a falling spectrum."""
    fy, fx = np.meshgrid(np.fft.fftfreq(n) * n, np.fft.rfftfreq(n) * n, indexing="ij")
    radius = np.hypot(fx, fy)
    low, high = max(float(cells_across), 1.0), cells_across * 2.0 ** (octaves - 1)
    power = np.where(radius > 0.0, np.maximum(radius, low) ** -1.9, 0.0) * np.exp(-((radius / high) ** 2))
    power *= np.minimum(radius / low, 1.0) ** 0.5  # keep some of the slower swell, or the field turns into a rash
    spectrum = power * np.exp(2j * np.pi * rng.random(radius.shape))
    field = np.fft.irfft2(spectrum, s=(n, n))
    result: np.ndarray = np.clip(field / (field.std() * 5.0), -0.6, 0.6)
    return result


def noise(rng: np.random.Generator, n: int, cells_across: float, octaves: int) -> np.ndarray:
    return wrapped(rng, n, cells_across, octaves)


def plates(rng: np.random.Generator, n: int, across: int) -> np.ndarray:
    """Flat angular plates with random levels (a wrapped Voronoi diagram), 0..1."""
    return voronoi(rng, n, across)[1]


def cells(rng: np.random.Generator, n: int, across: int, width: float) -> np.ndarray:
    """A fine net of lines (glaze crazing): the borders of wrapped Voronoi cells, 0..1."""
    net: np.ndarray = 1.0 - smoothstep(0.0, width, voronoi(rng, n, across)[0])
    return net


def voronoi(rng: np.random.Generator, n: int, across: int) -> tuple[np.ndarray, np.ndarray]:
    """Border distance (in cells) and a random level per cell, on one jittered point per cell of a wrapped grid."""
    points = rng.random((across, across, 2))
    level = rng.random((across, across))
    y, x = (np.mgrid[0:n, 0:n] + 0.5) / n * across
    cy, cx = np.floor(y).astype(np.int64), np.floor(x).astype(np.int64)
    best, second = np.full((n, n), 9.0), np.full((n, n), 9.0)
    value = np.zeros((n, n))
    for oy in (-1, 0, 1):
        for ox in (-1, 0, 1):
            iy, ix = (cy + oy) % across, (cx + ox) % across
            d = np.hypot(cy + oy + points[iy, ix, 0] - y, cx + ox + points[iy, ix, 1] - x)
            closer = d < best
            second = np.where(closer, best, np.minimum(second, d))
            value = np.where(closer, level[iy, ix], value)
            best = np.minimum(best, d)
    return second - best, value


def scratches(rng: np.random.Generator, n: int) -> np.ndarray:
    """Fine straight scuffs in a few directions, 0..1."""
    out = np.zeros((n, n))
    y, x = np.mgrid[0:n, 0:n] / n
    for _ in range(14):
        angle, offset = rng.uniform(0.0, np.pi), rng.uniform(-0.2, 1.2)
        across = np.abs(x * np.cos(angle) + y * np.sin(angle) - offset)
        middle = rng.uniform(0.0, 1.0)
        along = np.abs(-x * np.sin(angle) + y * np.cos(angle) - middle)
        out = np.maximum(out, (across < 0.0018) * np.clip(1.0 - along / rng.uniform(0.1, 0.5), 0.0, 1.0))
    return out


def equalize(field: np.ndarray) -> np.ndarray:
    """Ranks as 0..1: the share of the map below each value."""
    order = np.argsort(field, axis=None, kind="stable")
    ranks = np.empty(field.size)
    ranks[order] = np.arange(field.size) / (field.size - 1)
    return ranks.reshape(field.shape)


def shrink(field: np.ndarray, pixels: int) -> np.ndarray:
    factor = field.shape[0] // pixels
    reshaped = field.reshape(pixels, factor, pixels, factor, field.shape[2])
    result: np.ndarray = reshaped.mean((1, 3))
    return result


def to_bytes(field: np.ndarray) -> np.ndarray:
    result: np.ndarray = np.round(np.clip(field, 0.0, 1.0) * 255.0).astype(np.uint8)
    return result


def layer_ranges(source: str) -> dict[str, int]:
    """The layer counts a shader source declares (``const int TILE_SOUND = 20;``), so a test can hold them equal."""
    return {name.lower(): int(count) for name, count in re.findall(r"const int TILE_([A-Z]+) = (\d+);", source)}
