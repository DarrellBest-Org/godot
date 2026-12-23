"""Sprigs for grown trees (``treegrow.py``): photographed leaves, cut out and set along a twig, one sprig per cell.

A recipe's ``leaves`` name photographs beside the recipe with the outline of each leaf to use, its tip and its stalk,
in pixels of the photograph. The light of the day it was taken goes (sheen and shade are evened out), the colour is
brought to the species' own mean, and a normal is read from the veins. Every cell is another seeded arrangement of
those leaves on a twig with its foot at the bottom centre, as ``treegrow`` hangs its cards.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw
from scipy import ndimage

from aaa_platform.errors import AaaError
from aaa_platform.foliage import _bleed, _blur

LUMA = np.array([0.2126, 0.7152, 0.0722], np.float32)
LEAF = 512  # pixels of a cut leaf's length


@dataclass(frozen=True)
class Leaf:
    """Tip up, stalk at the bottom centre, on a square: colour, coverage and height, all 0..1."""

    colour: np.ndarray
    mask: np.ndarray
    height: np.ndarray


def compose(recipe: dict[str, Any], folder: Path, seed: int = 0) -> tuple[Image.Image, Image.Image]:
    """The sprig atlas: colour with alpha, and OpenGL normals."""
    look, rules = recipe["leaves"], recipe["sprigs"]
    columns, rows = rules["grid"]
    size = int(look.get("size", 2048))
    cell = max(16, size // columns)
    leaves = [_cut(entry, look, folder) for entry in look.get("photos", [])] + [
        _shape_leaf(entry, look, index) for index, entry in enumerate(look.get("shapes", []))
    ]
    colour = np.zeros((cell * rows, cell * columns, 4), np.float32)
    normal = np.zeros((cell * rows, cell * columns, 3), np.float32)
    for index in range(columns * rows):
        rng = np.random.default_rng([seed, index])
        picture, facing = _sprig(leaves, recipe, cell, rng)
        y, x = index // columns * cell, index % columns * cell
        colour[y : y + cell, x : x + cell] = picture
        normal[y : y + cell, x : x + cell] = facing
    return (
        Image.fromarray((np.clip(colour, 0, 1) * 255 + 0.5).astype(np.uint8), "RGBA"),
        Image.fromarray(((np.clip(normal, -1, 1) * 0.5 + 0.5) * 255 + 0.5).astype(np.uint8), "RGB"),
    )


def _shape_leaf(entry: dict[str, Any], look: dict[str, Any], index: int = 0) -> Leaf:
    """A botanical leaf blade drawn from measurements instead of a photograph (e.g. deeply lobed *Quercus lobata*)."""
    kind = str(entry.get("kind", "lobed"))
    if kind != "lobed":
        raise AaaError("bad_recipe", f"Unknown leaf shape kind {kind!r}.")
    side = LEAF * 3 // 2
    rng = np.random.default_rng(int(entry.get("seed", index)) + 101)
    lobes = max(5, int(entry.get("lobes", 9)))
    pairs = (lobes - 1) // 2
    sinus = float(np.clip(entry.get("sinus", 0.72), 0.2, 0.9))
    width = max(0.1, float(entry.get("width", 0.62)))
    skew = float(entry.get("asymmetry", 0.03))
    yy, xx = np.mgrid[0:side, 0:side].astype(np.float32)
    v = (side - 1 - yy) / LEAF  # 0 at stalk, 1 at tip
    u = (xx - side * 0.5) / LEAF
    # Obovate outer envelope (widest near v = 0.6, cuneate base): half-width as a share of leaf length.
    t = np.clip(v, 0.0, 1.0)
    env = width * 0.5 * np.maximum(np.sin(np.pi * t**0.78), 0.0) ** 0.72
    core_w = np.maximum(0.022, env * (1.0 - sinus))
    dist = np.maximum(np.abs(u) - core_w, np.maximum(0.04 - v, v - 0.92))
    # Rounded terminal lobe at the tip.
    term_r = width * 0.14
    dist = np.minimum(dist, np.hypot(u / (term_r * 0.85), (v - (1.0 - term_r)) / term_r) * term_r - term_r)
    veins = np.exp(-((u / np.maximum(0.011 * (1.05 - 0.7 * t), 0.002)) ** 2)) * ((v > 0.01) & (v < 0.94))
    for k in range(pairs):
        frac = (k + 0.55) / (pairs + 0.35)
        for sign in (-1.0, 1.0):
            v0 = float(np.clip(0.11 + 0.64 * frac + sign * skew * 0.5 + rng.uniform(-0.015, 0.015), 0.08, 0.78))
            env_tip = float(width * 0.5 * max(np.sin(np.pi * min(v0 + 0.14, 0.95) ** 0.78), 0.0) ** 0.72)
            tip_cap = 0.056 * (0.75 + 0.45 * np.sin(np.pi * frac)) * (width / 0.62)
            r_lobe = max(0.04, env_tip * float(rng.uniform(0.92, 1.04)) - tip_cap)
            v1 = min(0.90, v0 + r_lobe * float(rng.uniform(0.42, 0.58)))
            dx, dy = sign * r_lobe, v1 - v0
            seg_len2 = max(dx * dx + dy * dy, 1e-6)
            proj = np.clip((u * dx + (v - v0) * dy) / seg_len2, 0.0, 1.0)
            px, py = u - proj * dx, (v - v0) - proj * dy
            seg_d = np.hypot(px, py)
            # Slightly clubbed rounded lobe, wider near its tip like white oak lobes.
            cap_r = (0.032 + 0.024 * proj) * (0.75 + 0.45 * np.sin(np.pi * frac)) * (width / 0.62)
            # Smooth union creates organic rounded U-sinuses between adjacent lobes.
            h = np.clip(0.5 + 0.5 * ((seg_d - cap_r) - dist) / 0.02, 0.0, 1.0)
            dist = (seg_d - cap_r) * (1.0 - h) + dist * h - 0.02 * h * (1.0 - h)
            veins = np.maximum(veins, np.exp(-((seg_d / 0.0055) ** 2)) * (proj < 0.92) * 0.75)
    mask = np.clip(0.5 - dist * LEAF / 1.8, 0.0, 1.0).astype(np.float32)
    coarse = Image.fromarray((rng.random((24, 24)) * 255).astype(np.uint8))
    mottle = np.asarray(coarse.resize((side, side), Image.Resampling.BICUBIC), np.float32) / 255.0 - 0.5
    wanted = np.asarray(look["colour"], np.float32)
    tone = (1.0 + 0.14 * mottle + 0.16 * veins)[..., None]
    vein_tint = np.array([1.08, 1.12, 0.92], np.float32)
    colour = np.clip(wanted * tone * (1.0 + (vein_tint - 1.0) * veins[..., None]), 0.0, 1.0)
    inside = mask > 0.6
    if inside.any():
        colour = np.clip(colour * wanted / np.maximum(colour[inside].mean(axis=0), 0.01), 0.0, 1.0)
    colour = _bleed(colour.astype(np.float32), (mask * 255).astype(np.uint8))
    height = np.clip(0.5 + 0.24 * veins + 0.08 * mottle, 0.0, 1.0) * mask + 0.5 * (1.0 - mask)
    return Leaf(colour, mask, height.astype(np.float32))


def _cut(entry: dict[str, Any], look: dict[str, Any], folder: Path) -> Leaf:
    path = (folder / str(entry["photo"])).resolve()
    if not path.is_relative_to(folder.resolve()) or not path.is_file():
        raise AaaError("bad_recipe", f"No photograph {entry['photo']!r} beside the recipe.")
    photo = Image.open(path).convert("RGB")
    outline = Image.new("L", (photo.width * 2, photo.height * 2))
    ImageDraw.Draw(outline).polygon([(x * 2, y * 2) for x, y in entry["outline"]], fill=255)
    outline = outline.resize(photo.size, Image.Resampling.BOX)
    tip, stalk = np.asarray(entry["tip"], float), np.asarray(entry["stalk"], float)
    up = tip - stalk
    length = float(np.hypot(*up))
    up /= length
    right = np.array([-up[1], up[0]])
    side = LEAF * 3 // 2  # room for leaves wider than long
    step = length / LEAF
    corner = stalk - right * step * side / 2 + up * step * (side - 1)
    matrix = (right[0] * step, -up[0] * step, corner[0], right[1] * step, -up[1] * step, corner[1])
    colour, mask = (
        np.asarray(image.transform((side, side), Image.Transform.AFFINE, matrix, Image.Resampling.BICUBIC), np.float32)
        / 255
        for image in (photo, outline)
    )
    if max(float(np.max(edge)) for edge in (mask[0], mask[:, 0], mask[:, -1])) > 0.5:
        raise AaaError("bad_recipe", f"A leaf of {entry['photo']} is over half as wide again as it is long.")
    return Leaf(*_even(colour, mask, np.asarray(look["colour"], np.float32)))


def _even(colour: np.ndarray, mask: np.ndarray, wanted: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Takes the photograph's own light off a leaf, keeping its veins, spots and blemishes."""
    inside = mask > 0.6
    luma = colour @ LUMA
    middle = float(np.median(luma[inside]))
    weight = np.maximum(_blur(mask, 24), 1e-3)
    broad = _blur(np.where(inside, luma, 0.0), 24) / weight
    detail = np.clip(luma / np.maximum(broad, 0.02), 0.4, 1.9) ** 0.8
    level = middle * detail * (np.maximum(broad, 0.02) / middle) ** 0.25
    chroma = colour / np.maximum(luma, 0.03)[..., None]
    typical = np.median(chroma[inside], axis=0)
    sheen = np.clip((luma / middle - 1.0) * 1.2, 0.0, 0.85)[
        ..., None
    ]  # highlights take the sky's colour, not the leaf's
    even = level[..., None] * (chroma * (1 - sheen) + typical * sheen)
    even = np.clip(even * wanted / np.maximum(even[inside].mean(axis=0), 0.01), 0, 1)
    even = _bleed(even.astype(np.float32), (mask * 255).astype(np.uint8))
    height = np.clip(0.5 + (detail - 1.0) * 0.5, 0, 1) * mask + 0.5 * (1 - mask)
    return even, mask, height


def _turned(field: np.ndarray, matrix: tuple[float, ...], size: tuple[int, int]) -> np.ndarray:
    more = 2 if matrix[0] ** 2 + matrix[3] ** 2 > 1.7 else 1
    fine = tuple(v / more if k % 3 < 2 else v for k, v in enumerate(matrix))
    big = Image.fromarray((np.clip(field, 0, 1) * 255 + 0.5).astype(np.uint8)).transform(
        (size[0] * more, size[1] * more), Image.Transform.AFFINE, fine, Image.Resampling.BILINEAR
    )
    return np.asarray(big.resize(size, Image.Resampling.BOX) if more > 1 else big, np.float32) / 255


def _sprig(
    leaves: list[Leaf], recipe: dict[str, Any], cell: int, rng: np.random.Generator
) -> tuple[np.ndarray, np.ndarray]:
    look, reach = recipe["leaves"], recipe["sprigs"]["length"]
    pixels = cell / reach  # per metre
    picture = np.zeros((cell, cell, 3), np.float32)
    normal = np.zeros((cell, cell, 3), np.float32)
    normal[..., 2] = 1.0

    # The twig: either a forked oak tuft (rosettes of leaves on short stubby shoots) or a single/branched stem.
    bend = rng.uniform(-0.14, 0.14)
    seats = []
    lines = []
    if look.get("layout") == "tuft":
        twigs = [(np.array([0.5, 0.0]), np.pi / 2 - bend, look.get("twig_length", 0.56))]
        n_shoots = int(look.get("side_twigs", 5))
        for number in range(n_shoots):
            share = 0.22 + 0.58 * (number + rng.uniform(0.1, 0.9)) / max(n_shoots, 1)
            turn = (1 if number % 2 else -1) * np.radians(rng.uniform(28, 68))
            twigs.append(
                (
                    _along(twigs[0], share, bend),
                    np.pi / 2 - bend + turn,
                    rng.uniform(*look.get("side_length", [0.18, 0.34])),
                )
            )
        for number, twig in enumerate(twigs):
            curve = bend if number == 0 else rng.uniform(-0.35, 0.35)
            shares = np.linspace(0, 1, 8)
            lines.append((np.stack([_along(twig, s, curve) for s in shares]), 1.0 if number == 0 else 0.7))
            # Small well-spaced oak leaf rosettes (3-5 leaves each) with air between tufts so 5-10 cm leaves read crisp.
            clusters = [0.54, 1.0] if number > 0 else [0.35, 0.68, 1.0]
            per_tuft = int(look.get("tuft_leaves", 4))
            for c_share in clusters:
                hub = _along(twig, c_share, curve)
                heading = twig[1] + 2 * curve * c_share
                base_a = rng.uniform(0.0, 2 * np.pi)
                for k in range(per_tuft):
                    angle = (
                        heading + np.radians(rng.uniform(-110, 110))
                        if c_share < 1.0
                        else base_a + k * 2 * np.pi / per_tuft + rng.uniform(-0.35, 0.35)
                    )
                    jitter = rng.normal(0.0, 0.045, 2)
                    seats.append((hub + jitter, float(angle), c_share))
    else:
        twigs = [(np.array([0.5, 0.0]), np.pi / 2 - bend, look.get("twig_length", 0.78))]
        for number in range(int(look.get("side_twigs", 2))):
            share = 0.12 + look.get("side_reach", 0.56) * (number + rng.uniform(0.1, 0.9)) / max(
                int(look.get("side_twigs", 2)), 1
            )
            turn = (1 if (number + rng.integers(0, 2)) % 2 else -1) * np.radians(rng.uniform(32, 58))
            twigs.append(
                (
                    _along(twigs[0], share, bend),
                    np.pi / 2 - bend + turn,
                    rng.uniform(*look.get("side_length", [0.28, 0.42])),
                )
            )
        for number, twig in enumerate(twigs):
            curve = bend if number == 0 else rng.uniform(-0.3, 0.3)
            shares = np.linspace(0, 1, 12)
            lines.append((np.stack([_along(twig, s, curve) for s in shares]), 1.0 if number == 0 else 0.65))
            count = max(2, round(twig[2] * reach / look["spacing"]))
            for k in range(count):
                share = (0.22 if number == 0 else 0.2) + (0.8 * (k + 0.5) / count)
                hand = 1 if k % 2 else -1
                heading = twig[1] + 2 * curve * share
                angle = heading + hand * np.radians(rng.uniform(*look.get("angle", [35, 75])))
                seats.append((_along(twig, share, curve), angle, share))
            seats.append((_along(twig, 1.0, curve), twig[1] + 2 * curve + rng.normal(0, 0.15), 1.0))
    canvas = Image.new("L", (cell * 2, cell * 2))
    draw = ImageDraw.Draw(canvas)
    wide = look.get("twig_width", 0.0028) * pixels
    for line, thick in lines:
        spots = [(p[0] * cell * 2, (1 - p[1]) * cell * 2) for p in line]
        for k in range(len(spots) - 1):
            draw.line([spots[k], spots[k + 1]], fill=255, width=max(3, round(wide * 2 * thick * (1.15 - k / 14))))
    stalk = look.get("stalk", 0.012)
    placed = []
    for seat, angle, _ in seats:
        base = seat + np.array([np.cos(angle), np.sin(angle)]) * stalk / reach
        draw.line([tuple(np.array([p[0], 1 - p[1]]) * cell * 2) for p in (seat, base)], fill=255, width=3)
        placed.append((base, angle))
    wood = np.asarray(canvas.resize((cell, cell), Image.Resampling.BOX), np.float32) / 255
    picture[:] = np.asarray(look.get("twig_colour", [0.36, 0.30, 0.22]), np.float32)
    cover = wood.copy()

    grid_y, grid_x = np.mgrid[0:cell, 0:cell].astype(np.float32)
    for number in rng.permutation(len(placed)):
        base, angle = placed[number]
        leaf = leaves[rng.integers(0, len(leaves))]
        long = rng.uniform(*look["length"]) * pixels
        flip = 1.0 if rng.uniform() < 0.5 else -1.0
        squash = rng.uniform(0.62, 1.0)  # a leaf seen aslant is narrower
        up = np.array([np.cos(angle), -np.sin(angle)])
        right = np.array([-up[1], up[0]]) * flip
        side = leaf.mask.shape[0]
        step = LEAF / long
        foot = np.array([base[0] * cell, (1 - base[1]) * cell])
        # Only the pixels round this leaf: a cell holds fifty.
        reach_px = long * 1.35 + cell * 0.04
        x0, y0 = np.maximum(foot - reach_px, 0).astype(int)
        x1, y1 = np.minimum(foot + reach_px, cell).astype(int)
        window, size = np.s_[y0:y1, x0:x1], (int(x1 - x0), int(y1 - y0))
        foot -= (x0, y0)
        # Window pixel to leaf pixel: along `right` from the middle column, down from the last row against `up`.
        ax, ay = right * step / squash, -up * step
        matrix = (ax[0], ax[1], side / 2 - ax @ foot, ay[0], ay[1], side - 1 - ay @ foot)
        mask = _turned(leaf.mask, matrix, size)
        cut = (x0 == 0, x1 == cell, y0 == 0)
        if any(near and line.max() > 0.3 for near, line in zip(cut, (mask[:, 0], mask[:, -1], mask[0]), strict=True)):
            continue  # it would be sliced by the cell's edge
        shown = np.dstack([_turned(leaf.colour[..., k], matrix, size) for k in range(3)])
        height = _turned(leaf.height, matrix, size)
        gain = rng.uniform(*look.get("shade", [0.82, 1.14])) * (1 + rng.normal(0, 0.03, 3))
        # What lies under a leaf is in its shade.
        shade = np.roll(_blur(mask, cell * 0.012), round(cell * 0.008), axis=0)
        under = picture[window] * (1 - 0.42 * shade * (1 - mask))[..., None]
        picture[window] = under * (1 - mask[..., None]) + shown * gain.astype(np.float32) * mask[..., None]
        cover[window] = np.maximum(cover[window], mask)
        slope_y, slope_x = np.gradient(_blur(height, 0.8) * look.get("relief", 3.0))
        tilt = rng.normal(0, look.get("tilt", 0.28), 2)
        # A blade folds along its midrib: its halves face a little apart.
        across = ((grid_x[window] - x0 - foot[0]) * right[0] + (grid_y[window] - y0 - foot[1]) * right[1]) / (
            long * 0.5
        )
        fold = np.clip(across, -1, 1) * look.get("fold", 0.3)
        facing = np.dstack(
            [-slope_x + tilt[0] + fold * right[0], slope_y + tilt[1] - fold * right[1], np.ones_like(slope_x)]
        )
        normal[window] = normal[window] * (1 - mask[..., None]) + facing * mask[..., None]
    normal /= np.maximum(np.linalg.norm(normal, axis=2, keepdims=True), 1e-4)
    normal = np.where(cover[..., None] > 0.4, normal, np.array([0, 0, 1], np.float32))
    rim = np.minimum(np.minimum(grid_x, grid_y), cell - 1 - grid_x)  # nothing may touch the next cell
    cover = cover * np.clip(rim / 4 - 0.5, 0, 1)
    picture = _bleed(np.clip(picture, 0, 1), (cover * 255).astype(np.uint8))
    return np.dstack([picture, cover]), normal


def _along(twig: tuple[np.ndarray, float, float], share: float, bend: float) -> np.ndarray:
    start, heading, length = twig
    angle = heading + bend * share
    return np.asarray(start + np.array([np.cos(angle), np.sin(angle)]) * length * share)


def compose_fruit(recipe: dict[str, Any], seed: int = 0) -> tuple[Image.Image, Image.Image]:
    """Fruit cluster atlas: hanging berry panicles (e.g. toyon) or flat-topped umbel heads (e.g. blue elderberry)."""
    rules = recipe["fruit"]
    columns, rows = rules.get("grid", [2, 2])
    size = int(rules.get("size", 512))
    cell = max(16, size // columns)
    colour = np.zeros((cell * rows, cell * columns, 4), np.float32)
    normal = np.zeros((cell * rows, cell * columns, 3), np.float32)
    for index in range(columns * rows):
        rng = np.random.default_rng([seed, 700 + index])
        picture, facing = _fruit_cell(rules, cell, rng)
        y, x = index // columns * cell, index % columns * cell
        colour[y : y + cell, x : x + cell] = picture
        normal[y : y + cell, x : x + cell] = facing
    return (
        Image.fromarray((np.clip(colour, 0, 1) * 255 + 0.5).astype(np.uint8), "RGBA"),
        Image.fromarray(((np.clip(normal, -1, 1) * 0.5 + 0.5) * 255 + 0.5).astype(np.uint8), "RGB"),
    )


def _fruit_cell(rules: dict[str, Any], cell: int, rng: np.random.Generator) -> tuple[np.ndarray, np.ndarray]:
    kind = str(rules["kind"])
    span = float(rules["span"])
    radius_px = max(2.2, float(rules["berry_radius"]) / span * cell * 0.85)
    count = int(rules["berries"])
    base_rgb = np.asarray(rules["colour"], np.float32)
    stem_rgb = np.asarray(rules.get("stem_colour", [0.32, 0.28, 0.18]), np.float32)
    bloom = float(rules.get("bloom", 0.0))

    canvas = Image.new("L", (cell, cell))
    draw = ImageDraw.Draw(canvas)
    berries = []
    if kind == "panicle":
        origin = (cell * 0.5, cell * 0.06)
        draw.line([origin, (cell * 0.5, cell * 0.58)], fill=255, width=max(2, round(cell * 0.012)))
        for _ in range(count):
            t = float(rng.uniform(0.14, 0.90))
            width_t = 0.36 * np.sin(np.pi * ((t - 0.10) / 0.85)) ** 0.7
            cx = (0.5 + float(rng.uniform(-width_t, width_t))) * cell
            cy = t * cell
            depth = float(rng.uniform(-1.0, 1.0))
            branch_y = max(cell * 0.08, cy - cell * float(rng.uniform(0.06, 0.16)))
            draw.line([(cell * 0.5, branch_y), (cx, cy)], fill=255, width=max(1, round(cell * 0.006)))
            berries.append((depth, cx, cy, radius_px * float(rng.uniform(0.86, 1.14))))
    else:  # "umbel": flat-topped circular corymb/cyme seen from above and oblique angles
        origin = (cell * 0.5, cell * 0.5)
        rays = [
            (origin[0] + np.cos(a) * cell * 0.22, origin[1] + np.sin(a) * cell * 0.22)
            for a in np.linspace(0.0, 2 * np.pi, 7, endpoint=False) + float(rng.uniform(0.0, 0.9))
        ]
        for ray in rays:
            draw.line([origin, ray], fill=255, width=max(1, round(cell * 0.006)))
        for k in range(count):
            angle = float(rng.uniform(0.0, 2 * np.pi))
            rad = float(np.sqrt(rng.uniform(0.01, 0.86))) * cell * 0.41
            cx, cy = origin[0] + np.cos(angle) * rad, origin[1] + np.sin(angle) * rad
            depth = float(rng.uniform(-1.0, 1.0))
            hub = min(rays, key=lambda p: (p[0] - cx) ** 2 + (p[1] - cy) ** 2)
            if k % 2 == 0:
                draw.line([hub, (cx, cy)], fill=255, width=1)
            berries.append((depth, cx, cy, radius_px * float(rng.uniform(0.88, 1.14))))

    stems = np.asarray(canvas, np.float32) / 255.0
    picture = np.broadcast_to(stem_rgb, (cell, cell, 3)).copy()
    cover = stems.copy()
    normal = np.zeros((cell, cell, 3), np.float32)
    normal[..., 2] = 1.0
    yy, xx = np.mgrid[0:cell, 0:cell].astype(np.float32)
    for _depth, cx, cy, r in sorted(berries, key=lambda b: b[0]):
        pad = int(np.ceil(r + 2.5))
        x0, x1 = max(0, int(cx) - pad), min(cell, int(cx) + pad + 1)
        y0, y1 = max(0, int(cy) - pad), min(cell, int(cy) + pad + 1)
        if x1 <= x0 or y1 <= y0:
            continue
        dx = (xx[y0:y1, x0:x1] - cx) / r
        dy = (yy[y0:y1, x0:x1] - cy) / r
        r2 = dx * dx + dy * dy
        mask = np.clip((1.0 - np.sqrt(np.maximum(r2, 0.0))) * r * 1.4, 0.0, 1.0)
        shadow = np.clip((1.35 - np.sqrt(np.maximum(r2, 0.0))) * 0.7, 0.0, 1.0) * (1.0 - mask)
        nz = np.sqrt(np.maximum(1.0 - np.minimum(r2, 1.0), 0.02))
        tint = base_rgb * rng.uniform(0.84, 1.14) * (1.0 + rng.normal(0.0, 0.03, 3)).astype(np.float32)
        # Subtle self-shading + powdery glaucous waxy bloom on grazing edges (elderberry) + tiny dark calyx spot.
        shade = 0.78 + 0.22 * nz
        wax = bloom * ((1.0 - nz) ** 1.4)
        berry_rgb = np.clip(
            tint * shade[..., None] * (1.0 - wax[..., None])
            + np.array([0.56, 0.66, 0.80], np.float32) * wax[..., None],
            0.0,
            1.0,
        )
        calyx = np.exp(-((dx * dx + (dy - 0.35) ** 2) / 0.04)) * 0.45
        berry_rgb *= 1.0 - calyx[..., None]
        win = np.s_[y0:y1, x0:x1]
        picture[win] = (
            picture[win] * (1.0 - 0.38 * shadow)[..., None] * (1.0 - mask[..., None]) + berry_rgb * mask[..., None]
        )
        cover[win] = np.maximum(cover[win], mask)
        facing = np.dstack([dx, -dy, nz])
        normal[win] = normal[win] * (1.0 - mask[..., None]) + facing * mask[..., None]

    normal /= np.maximum(np.linalg.norm(normal, axis=2, keepdims=True), 1e-4)
    normal = np.where(cover[..., None] > 0.3, normal, np.array([0.0, 0.0, 1.0], np.float32))
    rim = np.minimum(np.minimum(xx, yy), np.minimum(cell - 1 - xx, cell - 1 - yy))
    cover = cover * np.clip(rim / 4.0 - 0.5, 0.0, 1.0)
    picture = _bleed(np.clip(picture, 0.0, 1.0), (cover * 255).astype(np.uint8))
    return np.dstack([picture, cover]), normal


def _periodic_noise(shape: tuple[int, int], grid: tuple[int, int], rng: np.random.Generator) -> np.ndarray:
    """C2-periodic tileable 2D noise on ``shape`` sampled from a wrapped coarse ``grid`` (zero wrap seams)."""
    coarse = rng.normal(0.0, 1.0, grid).astype(np.float32)
    yy = np.linspace(0.0, grid[0], shape[0], endpoint=False, dtype=np.float32)[:, None]
    xx = np.linspace(0.0, grid[1], shape[1], endpoint=False, dtype=np.float32)[None, :]
    coords = np.broadcast_arrays(yy, xx)
    return np.asarray(ndimage.map_coordinates(coarse, coords, order=3, mode="grid-wrap"), np.float32)


def bare_wood_textures(rules: dict[str, Any], size: int = 512, seed: int = 0) -> tuple[Image.Image, Image.Image]:
    """Seamless periodic weathered silver-tan checked sapwood/heartwood exposed under peeled bark."""
    size = max(2, int(size))
    rng = np.random.default_rng(seed + 909)
    base = np.asarray(rules.get("wood_colour", [0.56, 0.52, 0.46]), np.float32)
    # Periodic vertical wood fibers and longitudinal drying checks (seamless across both u and v).
    grain = _periodic_noise((size, size), (max(4, size // 32), max(8, size // 4)), rng) * 0.28
    fine = _periodic_noise((size, size), (max(8, size // 12), max(16, size // 2)), rng) * 0.14
    checks = np.clip((grain + 0.45 * fine - 0.22) * 4.5, 0.0, 1.0)
    height = np.clip(0.55 + 0.36 * grain + 0.16 * fine - 0.48 * checks, 0.0, 1.0).astype(np.float32)
    tone = (0.88 + 0.40 * grain + 0.14 * fine - 0.44 * checks)[..., None]
    albedo = np.clip(base * tone, 0.0, 1.0)
    # Periodic central differences for seamless normal map wrap in both U and V.
    sx = (np.roll(height, -1, axis=1) - np.roll(height, 1, axis=1)) * 2.25
    sy = (np.roll(height, -1, axis=0) - np.roll(height, 1, axis=0)) * 2.25
    normal = np.dstack([-sx, sy, np.ones_like(sx)])
    normal /= np.maximum(np.linalg.norm(normal, axis=2, keepdims=True), 1e-4)
    return (
        Image.fromarray((albedo * 255 + 0.5).astype(np.uint8), "RGB"),
        Image.fromarray(((normal * 0.5 + 0.5) * 255 + 0.5).astype(np.uint8), "RGB"),
    )


def peeled_bark_texture(albedo: Image.Image, rules: dict[str, Any], seed: int = 0) -> tuple[Image.Image, float]:
    """Adds a periodic ragged vertical bark-plate alpha mask to ``albedo`` so dead trees peel organically with
    zero stair-stepping, and returns ``(rgba_image, bare_share)``."""
    size = max(64, int(rules.get("bark_mask_size", min(albedo.width, 1024))))
    rgb = np.asarray(albedo.convert("RGB").resize((size, size), Image.Resampling.LANCZOS), np.float32) / 255.0
    loss = float(np.clip(rules.get("bark_loss", 0.45), 0.0, 1.0))
    if loss <= 0.0:
        alpha = np.full((size, size), 255, np.uint8)
        return Image.fromarray(np.dstack([(rgb * 255 + 0.5).astype(np.uint8), alpha]), "RGBA"), 0.0
    if loss >= 1.0:
        alpha = np.zeros((size, size), np.uint8)
        return Image.fromarray(np.dstack([(rgb * 255 + 0.5).astype(np.uint8), alpha]), "RGBA"), 1.0
    rng = np.random.default_rng(seed + 1303)
    # Three octaves stretched vertically (long strips + jagged fibrous bark edges), 100% periodic in U and V.
    broad = _periodic_noise((size, size), (3, 7), rng)
    plates = _periodic_noise((size, size), (10, 22), rng) * 0.45
    fibers = _periodic_noise((size, size), (28, 72), rng) * 0.22
    field = broad + plates + fibers
    cutoff = float(np.quantile(field, loss))
    mask = np.clip((field - cutoff) * 14.0 + 0.5, 0.0, 1.0)
    alpha = (mask * 255.0 + 0.5).astype(np.uint8)
    rgb = _bleed(rgb, alpha)
    return (
        Image.fromarray(np.dstack([(np.clip(rgb, 0, 1) * 255 + 0.5).astype(np.uint8), alpha]), "RGBA"),
        round(1.0 - float((alpha > 127).mean()), 3),
    )
