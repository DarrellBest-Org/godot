"""Leaded stained-glass windows as RGBA textures, for ``AaaStainedGlass`` (one image colours a window's glass and the
sunlight through it).

An Art Nouveau panel: irises on sword leaves against pale opalescent glass, inside a border of small panes. It is
drawn as closed shapes, one pane each, painted back to front into a map of pane numbers; lead lies wherever two panes
meet, so the lines always follow the drawing. Most of the glass is pale because pale glass is what lights a room: the
deep colours are the flowers' and leaves'.
"""

from __future__ import annotations

import itertools
import math
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

from aaa_platform.errors import AaaError

Colour = tuple[int, int, int]
Points = list[tuple[float, float]]

#: Petal schemes: (standards, falls), each (at the heart, at the tip). Violet, rose, blue-white.
FLOWERS: tuple[tuple[tuple[Colour, Colour], tuple[Colour, Colour]], ...] = (
    (((190, 150, 240), (96, 48, 190)), ((222, 190, 246), (66, 24, 158))),
    (((250, 160, 172), (214, 44, 88)), ((255, 200, 180), (182, 18, 56))),
    (((176, 216, 255), (56, 120, 228)), ((214, 234, 255), (22, 60, 196))),
)
#: The pale glass adds up to a warm white and the leaves let little through, as real leaf-green glass does. With green
#: in most grounds and bright leaves, the light on the floor was half as green again as red and turned rubble green.
GROUNDS: tuple[Colour, ...] = ((250, 226, 160), (252, 240, 220), (196, 216, 236), (252, 200, 120), (250, 212, 196))
LEAVES: tuple[Colour, ...] = ((24, 92, 48), (74, 116, 36), (14, 76, 70))
BORDER: tuple[Colour, ...] = ((232, 140, 24), (30, 148, 156), (250, 208, 104), (196, 44, 40))
BEARD: Colour = (255, 196, 30)
LEAD: Colour = (24, 22, 20)
#: Alpha of the glass. A renderer blends it over the bright sky (it cannot filter), so the colour must come from the
#: glass itself, which AaaStainedGlass makes glow.
GLASS_ALPHA = 240
SUPERSAMPLE = 2


class _Panes:
    """The window's left half and centre as pane numbers, in units of the window's width."""

    def __init__(self, width: int, height: int) -> None:
        self.scale = width
        self.image = Image.new("I", (width, height), 0)
        self.draw = ImageDraw.Draw(self.image)
        self.colours: list[tuple[Colour, Colour, tuple[float, float], float]] = []

    def add(
        self, points: Points, near: Colour, far: Colour | None = None, heart: tuple[float, float] | None = None
    ) -> None:
        """One pane, shading from ``near`` at ``heart`` to ``far`` at its farthest point."""
        heart = heart or points[0]
        reach = max(math.dist(heart, p) for p in points)
        self.colours.append((near, far or near, heart, reach))
        self.draw.polygon([(x * self.scale, y * self.scale) for x, y in points], fill=len(self.colours) - 1)


def stained_glass(seed: int, out: Path, size: tuple[int, int] = (512, 1024)) -> dict[str, Any]:
    """A leaded stained-glass window as an RGBA PNG, mirrored left to right. Alpha is opacity: lead 1.0, glass about
    0.86. The seed picks the flowers' colour, their heights and the glass's streaks."""
    width, height = size
    if not (64 <= width <= 4096 and 64 <= height <= 4096):
        raise AaaError("bad_size", "Width and height must be 64 to 4096.")
    rng = np.random.default_rng(seed)
    big_w, big_h = width * SUPERSAMPLE, height * SUPERSAMPLE
    panes = _Panes(big_w, big_h)
    tall = height / width
    _ground(panes, rng, tall)
    standards, falls = FLOWERS[seed % len(FLOWERS)]
    other = FLOWERS[(seed + 1) % len(FLOWERS)]
    top = tall * float(rng.uniform(0.25, 0.32))
    low = tall * float(rng.uniform(0.5, 0.58))
    _leaves(panes, rng, tall, top, low)
    _iris(panes, 0.25, low, 0.17, *other)
    _iris(panes, 0.5, top, 0.27, standards, falls)
    _border(panes, tall)

    ids = np.asarray(panes.image)
    lead = _lead(ids, big_w)
    rgb = _colour(panes, ids, rng)
    rgb[lead] = LEAD
    alpha = np.where(lead, 255, GLASS_ALPHA).astype(np.float32)
    pixels = np.dstack([rgb, alpha]).reshape(height, SUPERSAMPLE, width, SUPERSAMPLE, 4).mean(axis=(1, 3))
    pixels[:, width - width // 2 :] = pixels[:, : width // 2][:, ::-1]
    out.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(np.round(pixels).astype(np.uint8), "RGBA").save(out)
    count = 2 * len(np.unique(ids[:, : big_w // 2]))
    return {"ok": True, "path": str(out), "seed": seed, "size": [width, height], "panes": count,
            "lead": round(float(lead[:, : big_w // 2].mean()), 4)}  # fmt: skip


def _curve(points: Points, steps: int = 14) -> Points:
    """A smooth line through the points (Catmull-Rom)."""
    padded = [points[0], *points, points[-1]]
    line: Points = []
    for a, b, c, d in zip(padded, padded[1:], padded[2:], padded[3:], strict=False):
        for i in range(steps):
            t = i / steps
            line.append(tuple(  # type: ignore[arg-type]
                0.5 * (2 * q + (r - p) * t + (2 * p - 5 * q + 4 * r - s) * t**2 + (3 * q - p - 3 * r + s) * t**3)
                for p, q, r, s in zip(a, b, c, d, strict=True)
            ))  # fmt: skip
    return [*line, points[-1]]


def _ground(panes: _Panes, rng: np.random.Generator, tall: float) -> None:
    """Pale glass cut by long rising curves and a few crossings, as a glazier breaks up a background."""
    rises = [0.0, 0.13, 0.25, 0.37, 0.5]
    lines = []
    for i, x in enumerate(rises):
        bend = 0.0 if i in (0, len(rises) - 1) else 0.07
        lines.append(_curve([(x + bend * math.sin(3.4 * k / 6 + i * 1.7), tall * k / 6) for k in range(7)], 20))
    for left, right in itertools.pairwise(lines):
        cuts = [0, *sorted(int(len(left) * (k + rng.uniform(0.2, 0.8)) / 6) for k in range(6)), len(left) - 1]
        for start, stop in itertools.pairwise(cuts):
            slip = 5 if stop < len(left) - 1 else 0
            begin = 5 if start else 0
            edge = left[start : stop + 1] + right[max(start - begin, 0) : max(stop - slip, 0) + 1][::-1]
            near, far = (GROUNDS[i] for i in rng.integers(0, len(GROUNDS), 2))
            if len(edge) > 2:
                panes.add(edge, near, far)


def _leaves(panes: _Panes, rng: np.random.Generator, tall: float, top: float, low: float) -> None:
    def blade(root: float, tip: tuple[float, float], bow: float, wide: float, colour: Colour) -> None:
        middle = ((root + tip[0]) / 2 + bow, (tall + tip[1]) / 2)
        spine = _curve([(root, tall), middle, tip], 16)
        for piece, (start, stop) in enumerate([(0, 11), (11, 22), (22, len(spine) - 1)]):
            left, right = [], []
            for i in range(start, stop + 1):
                w = wide * min(1.0, 3.2 * (1 - i / (len(spine) - 1))) ** 0.7  # sword-shaped: even, then a point
                left.append((spine[i][0] - w, spine[i][1]))
                right.append((spine[i][0] + w, spine[i][1]))
            pale = tuple(min(255, c + 22 + 8 * piece) for c in colour)
            panes.add(left + right[::-1], colour, pale)  # type: ignore[arg-type]

    blade(0.5, (0.5, top), 0.0, 0.016, LEAVES[1])  # the stems
    blade(0.33, (0.25, low), 0.03, 0.013, LEAVES[1])
    blade(0.2, (0.08, tall * float(rng.uniform(0.56, 0.62))), -0.06, 0.05, LEAVES[2])
    blade(0.44, (0.4, tall * float(rng.uniform(0.42, 0.48))), -0.05, 0.05, LEAVES[0])
    blade(0.28, (0.13, tall * float(rng.uniform(0.7, 0.76))), 0.06, 0.05, LEAVES[1])


def _petal(
    panes: _Panes, at: tuple[float, float], angle: float, long: float, wide: float, shade: tuple[Colour, Colour]
) -> None:
    """A petal from ``at`` along ``angle`` (degrees, 0 up, clockwise), split down its rib."""
    turn = math.radians(angle)
    outline = [(0.0, 0.0), (0.42, 0.22), (1.0, 0.62), (0.72, 0.93), (0.0, 1.0)]

    def place(x: float, y: float) -> tuple[float, float]:
        x, y = x * wide, -y * long
        return at[0] + x * math.cos(turn) - y * math.sin(turn), at[1] + x * math.sin(turn) + y * math.cos(turn)

    for side in (-1, 1):
        panes.add([place(side * x, y) for x, y in _curve(outline)], shade[0], shade[1], at)


def _iris(panes: _Panes, x: float, y: float, size: float, standards: Any, falls: Any) -> None:
    for angle in (-38, 38):
        _petal(panes, (x, y), angle, size * 1.05, size * 0.36, standards)
    _petal(panes, (x, y), 0, size * 1.2, size * 0.36, standards)
    for angle in (-112, 112):
        _petal(panes, (x, y), angle, size * 1.05, size * 0.34, falls)
    _petal(panes, (x, y), 180, size * 1.15, size * 0.4, falls)
    for angle in (-112, 112, 180):
        _petal(panes, (x, y), angle, size * 0.42, size * 0.1, (BEARD, BEARD))


def _border(panes: _Panes, tall: float) -> None:
    band = 0.055
    count = max(4, round(tall / 0.16))
    for i in range(count):
        y0, y1 = tall * i / count, tall * (i + 1) / count
        panes.add([(0, y0), (band, y0), (band, y1), (0, y1)], BORDER[i % 4], BORDER[(i + 2) % 4])
    for i in range(4):
        x0, x1 = band + (0.5 - band) * i / 4, band + (0.5 - band) * (i + 1) / 4
        for y0 in (0.0, tall - band):
            panes.add([(x0, y0), (x1, y0), (x1, y0 + band), (x0, y0 + band)], BORDER[(i + 1) % 4])


def _lead(ids: np.ndarray, width: int) -> np.ndarray:
    """Where panes meet, widened to a came's width, and the outer frame."""
    edge = np.zeros(ids.shape, bool)
    edge[:, 1:] |= ids[:, 1:] != ids[:, :-1]
    edge[1:, :] |= ids[1:, :] != ids[:-1, :]
    came = max(3, round(width / 190))
    edge[:came], edge[-came:], edge[:, :came], edge[:, -came:] = True, True, True, True
    grown = Image.fromarray((edge * 255).astype(np.uint8)).filter(ImageFilter.MaxFilter(came | 1))
    # Blurred and cut again: solder rounds the corners where cames meet.
    return np.asarray(grown.filter(ImageFilter.GaussianBlur(came * 0.6))) > 118


def _colour(panes: _Panes, ids: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    """Each pane's shading times streaks: opalescent glass is swirled, darker and milkier in bands."""
    height, width = ids.shape
    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32) / width
    near, far = (np.array([c[k] for c in panes.colours], np.float32) for k in (0, 1))
    heart = np.array([c[2] for c in panes.colours], np.float32)
    reach = np.array([c[3] for c in panes.colours], np.float32)
    along = np.clip(np.hypot(xs - heart[ids, 0], ys - heart[ids, 1]) / reach[ids], 0, 1)

    def noise(cells_x: int, cells_y: int) -> np.ndarray:
        grid = Image.fromarray((rng.random((cells_y, cells_x)) * 255).astype(np.uint8))
        return np.asarray(grid.resize((width, height), Image.Resampling.BICUBIC), np.float32) / 255

    streaks = 0.55 * noise(9, 40) + 0.3 * noise(24, 60) + 0.15 * noise(70, 140)
    along = np.clip(along + (streaks - 0.5) * 0.7, 0, 1)[..., None]
    rgb = near[ids] * (1 - along) + far[ids] * along
    rgb *= (0.72 + 0.5 * streaks)[..., None]
    milk = np.clip(noise(14, 30) * 1.6 - 0.95, 0, 0.25)[..., None]
    shaded: np.ndarray = np.clip(rgb * (1 - milk) + 250.0 * milk, 0, 255)
    return shaded
