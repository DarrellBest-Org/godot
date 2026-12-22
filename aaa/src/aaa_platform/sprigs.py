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
    cell = size // columns
    leaves = [_cut(entry, look, folder) for entry in look["photos"]]
    colour = np.zeros((cell * rows, size, 4), np.float32)
    normal = np.zeros((cell * rows, size, 3), np.float32)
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

    # The twig: a bent line from the bottom centre, with side twigs, and a leaf stalk where every leaf sits.
    bend = rng.uniform(-0.14, 0.14)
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
    seats = []
    lines = []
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
