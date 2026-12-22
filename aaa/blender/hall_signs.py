"""Paints the enamel signs of the swimming hall, and holds the letterforms its raised letters are cut from.

    python blender/hall_signs.py --out game/textures/signs

Each sign becomes ``<name>.png`` (colour) and ``<name>_orm.png`` (R ambient occlusion, G roughness, B metallic),
1024 px on the long side: vitreous enamel fired on sheet steel, the print faded, the enamel chipped down through its
blue-black ground coat to rusted steel where screws, corners and knocks broke it, rust run down from every chip,
grime in the edges. ``hall_props_kit.py`` makes the plates themselves and reads :data:`SIGNS` for their sizes.

The lettering is drawn here from strokes (a geometric sans of the 1920s, capitals and figures only), so no font file
is involved: same seed, same picture, on every machine with the same Pillow and NumPy.
"""

from __future__ import annotations

import argparse
import math
import random
import sys
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

try:
    import numpy as np
    from PIL import Image, ImageDraw
except ModuleNotFoundError:  # Blender's own Python has no Pillow, and the props kit only wants the letterforms
    Image = None

Point = tuple[float, float]
Color = tuple[int, int, int]


@dataclass(frozen=True)
class Sign:
    """A plate's size in meters, the distance of its screws from the edges, and its corner radius."""

    width: float
    height: float
    screw: float = 0.028
    corner: float = 0.018


SIGNS: dict[str, Sign] = {
    "sign_depth_shallow": Sign(0.62, 0.44),
    "sign_depth_deep": Sign(0.62, 0.44),
    "sign_changing": Sign(0.76, 0.28),
    "sign_hall": Sign(1.30, 0.34),
    "sign_rules": Sign(0.62, 0.90),
    "sign_no_running": Sign(0.44, 0.60),
    "sign_first_aid": Sign(0.42, 0.56),
}

# --- letterforms ---------------------------------------------------------------------------------------------
# A glyph is a set of strokes in units of the cap height (baseline 0, caps to 1), each an outline polygon. The
# strokes overlap; whoever draws them takes their union.


ARC_STEP = 5.0  # degrees per side of a curve


def _arc(cx: float, cy: float, rx: float, ry: float, start: float, end: float, steps: int = 0) -> list[Point]:
    steps = steps or max(4, round(abs(end - start) / ARC_STEP))
    turns = [math.radians(start + (end - start) * k / steps) for k in range(steps + 1)]
    return [(cx + rx * math.cos(t), cy + ry * math.sin(t)) for t in turns]


def _outline(path: Sequence[Point], weight: float) -> list[Point]:
    """The outline of a line of the given weight along ``path``: square ends, mitred corners."""
    left, right = [], []
    last = len(path) - 1
    for k, (x, y) in enumerate(path):
        bx, by = (x - path[k - 1][0], y - path[k - 1][1]) if k else (path[1][0] - x, path[1][1] - y)
        ax, ay = (path[k + 1][0] - x, path[k + 1][1] - y) if k < last else (bx, by)
        bl, al = math.hypot(bx, by), math.hypot(ax, ay)
        n0, n1 = (-by / bl, bx / bl), (-ay / al, ax / al)
        mx, my = n0[0] + n1[0], n0[1] + n1[1]
        length = math.hypot(mx, my) or 1.0
        mx, my = mx / length, my / length
        reach = weight / 2 / max(0.4, mx * n0[0] + my * n0[1])
        left.append((x + mx * reach, y + my * reach))
        right.append((x - mx * reach, y - my * reach))
    return left + right[::-1]


def _clip(polygon: list[Point], limit: float, keep_below: bool) -> list[Point]:
    out: list[Point] = []
    for k, (x1, y1) in enumerate(polygon):
        x0, y0 = polygon[k - 1]
        in0, in1 = ((y <= limit) if keep_below else (y >= limit) for y in (y0, y1))
        if in0 != in1:
            t = (limit - y0) / (y1 - y0)
            out.append((x0 + (x1 - x0) * t, limit))
        if in1:
            out.append((x1, y1))
    return out


def glyph(char: str, weight: float) -> tuple[float, list[list[Point]]]:
    """(width, stroke outlines) of a capital, figure or mark."""
    w, h = weight, weight / 2
    top, low, e = 1 - h, h, h * 1.1
    strokes: list[list[Point]] = []

    def path(*points: Point) -> None:
        strokes.append(_outline(points, w))

    def bar(y: float, x0: float, x1: float) -> None:
        path((x0, y), (x1, y))

    def stem(x: float, y0: float = 0.0, y1: float = 1.0) -> None:
        path((x, y0), (x, y1))

    def slant(x0: float, y0: float, x1: float, y1: float) -> None:
        """A diagonal; an end on the baseline or the cap line is cut level with it."""
        length = math.hypot(x1 - x0, y1 - y0)
        dx, dy = (x1 - x0) / length * w, (y1 - y0) / length * w
        if y0 in (0.0, 1.0):
            x0, y0 = x0 - dx, y0 - dy
        if y1 in (0.0, 1.0):
            x1, y1 = x1 + dx, y1 + dy
        strokes.append(_clip(_clip(_outline([(x0, y0), (x1, y1)], w), 1.0, True), 0.0, False))

    def ring(cx: float, cy: float, rx: float, ry: float) -> None:
        path(*_arc(cx, cy, rx, ry, -5, 185))
        path(*_arc(cx, cy, rx, ry, 175, 365))

    width = 0.0
    if char == " ":
        width = 0.50
    elif char == "A":
        width = 0.86
        slant(e, 0.0, width / 2, 1.0)
        slant(width - e, 0.0, width / 2, 1.0)
        bar(0.29, 0.22, width - 0.22)
    elif char == "B":
        width, mid = 0.60, 0.53
        r1, r2 = (top - mid) / 2, (mid - low) / 2
        stem(h)
        for r, right, cy in ((r1, width - 0.035, mid + r1), (r2, width, low + r2)):
            cx = right - h - r
            path((0.0, cy + r), *_arc(cx, cy, r, r, 90, -90), (0.0, cy - r))
    elif char == "C":
        width = 0.90
        path(*_arc(0.5, 0.5, 0.505 - h, 0.505 - h, 46, 314))
    elif char == "D":
        width = 0.80
        stem(h)
        path((0.0, top), *_arc(width - 0.5, 0.5, 0.5 - h, 0.5 - h, 90, -90), (0.0, low))
    elif char in "EF":
        width = 0.52 if char == "E" else 0.49
        stem(h)
        bar(top, 0, width)
        bar(0.52, 0, width - 0.05)
        if char == "E":
            bar(low, 0, width)
    elif char == "G":
        width = 0.98
        path(*_arc(0.5, 0.5, 0.505 - h, 0.505 - h, 44, 360))
        bar(0.5 - h, 0.54, 0.5 + 0.505)
    elif char == "H":
        width = 0.74
        stem(h)
        stem(width - h)
        bar(0.52, 0, width)
    elif char == "I":
        width = w
        stem(h)
    elif char == "J":
        width = 0.44
        r = width / 2 - h
        path((width - h, 1.0), *_arc(width / 2, r + h, r, r, 0, -165))
    elif char == "K":
        width = 0.70
        stem(h)
        slant(h, 0.36, width - e * 1.15, 1.0)
        slant(0.27, 0.56, width - e, 0.0)
    elif char == "L":
        width = 0.48
        stem(h)
        bar(low, 0, width)
    elif char == "M":
        width = 0.94
        stem(h)
        stem(width - h)
        slant(e * 1.15, 1.0, width / 2, 0.0)
        slant(width - e * 1.15, 1.0, width / 2, 0.0)
    elif char == "N":
        width = 0.78
        stem(h)
        stem(width - h)
        slant(e * 1.2, 1.0, width - e * 1.2, 0.0)
    elif char in "OQ":
        width = 1.0
        ring(0.5, 0.5, 0.505 - h, 0.505 - h)
        if char == "Q":
            slant(0.58, 0.34, 0.92, 0.0)
    elif char in "PR":
        width, mid = 0.58, 0.44
        r = (top - mid) / 2
        stem(h)
        path((0.0, top), *_arc(width - h - r, mid + r, r, r, 90, -90), (0.0, mid))
        if char == "R":
            width = 0.62
            slant(0.27, mid, width - e, 0.0)
    elif char == "S":
        width, mid = 0.58, 0.525
        r1, r2 = (top - mid) / 2, (mid - low) / 2
        upper = _arc(width / 2, mid + r1, width / 2 - h - 0.012, r1, 28, 270)
        lower = _arc(width / 2, low + r2, width / 2 - h, r2, 90, -152)
        path(*upper, *lower[1:])
    elif char == "T":
        width = 0.64
        bar(top, 0, width)
        stem(width / 2)
    elif char == "U":
        width = 0.72
        r = width / 2 - h
        path((h, 1.0), *_arc(width / 2, r + h, r, r, 180, 360), (width - h, 1.0))
    elif char == "V":
        width = 0.82
        slant(e, 1.0, width / 2, 0.0)
        slant(width - e, 1.0, width / 2, 0.0)
    elif char == "W":
        width = 1.24
        for a, b in ((e, 0.33), (0.62, 0.33), (0.62, width - 0.33), (width - e, width - 0.33)):
            slant(a, 1.0, b, 0.0)
    elif char == "X":
        width = 0.76
        slant(e * 1.2, 0.0, width - e * 1.2, 1.0)
        slant(e * 1.2, 1.0, width - e * 1.2, 0.0)
    elif char == "Y":
        width = 0.78
        slant(e * 1.1, 1.0, width / 2, 0.44)
        slant(width - e * 1.1, 1.0, width / 2, 0.44)
        stem(width / 2, 0.0, 0.47)
    elif char == "Z":
        width = 0.66
        bar(top, 0.02, width - 0.02)
        bar(low, 0, width)
        slant(e * 1.35, 0.0, width - e * 1.35, 1.0)
    elif char == "0":
        width = 0.68
        ring(width / 2, 0.5, width / 2 - h, 0.5 - h)
    elif char == "1":
        width = 0.34
        stem(width - h)
        path((0.0, 0.76), (width - h, top - 0.02))
    elif char == "2":
        width = 0.60
        r = width / 2 - h
        cy = 1 - h - r
        path(*_arc(width / 2, cy, r, r, 172, -38), (h * 1.5, h), (h * 1.5 + 0.001, h - 0.0005))
        bar(low, 0, width)
    elif char == "3":
        width, mid = 0.58, 0.54
        r1, r2 = (top - mid) / 2, (mid - low) / 2
        path(*_arc(width / 2 - 0.01, mid + r1, width / 2 - h - 0.02, r1, 152, -90))
        path(*_arc(width / 2, low + r2, width / 2 - h, r2, 90, -154))
    elif char == "4":
        width = 0.68
        stem(width - 0.12 - h)
        slant(e * 1.2, 0.25, width - 0.12 - e * 1.2, 1.0)
        bar(0.22 + h * 0.4, 0, width)
    elif char == "5":
        width = 0.60
        r = 0.315 - h * 0.45
        cy = low + r
        bar(top, 0.10, width - 0.04)
        path((0.10 + h, 1.0), (0.07 + h, 0.47))
        path(*_arc(width / 2 - 0.01, cy, width / 2 - h, r, 140, -150))
    elif char in "69":
        width = 0.64
        r = width / 2 - h
        ring(width / 2, r + h, r, r)
        path(*_arc(width / 2 + 0.30, r + h, 0.30 + r, 1 - h - r - h * 0.65, 180, 108))
        if char == "9":
            strokes = [[(width - x, 1 - y) for x, y in outline] for outline in strokes]
    elif char == "7":
        width = 0.58
        bar(top, 0, width)
        slant(0.10 + e, 0.0, width - e * 1.1, 1.0)
    elif char == "8":
        width, mid = 0.60, 0.54
        r1, r2 = (top - mid) / 2, (mid - low) / 2
        ring(width / 2, mid + r1, width / 2 - h - 0.03, r1)
        ring(width / 2, low + r2, width / 2 - h, r2)
    elif char in ".,":
        width = w * 1.1
        path((h * 1.1, 0.0), (h * 1.1, w * 1.1))
        if char == ",":
            path((h * 1.2, w * 0.4), (h * 0.5, -w * 0.9))
    elif char == "-":
        width = 0.30
        bar(0.45, 0, width)
    elif char == "'":
        width = w * 0.8
        path((width / 2, 0.72), (width / 2, 1.0))
    else:
        raise ValueError(f"no letterform for {char!r}")
    return width, strokes


#: Side bearings by a letter's flank: straight stems stand furthest apart, open and slanting sides closest.
_TIGHT = {**dict.fromkeys("AVWXY", 0.012), **dict.fromkeys("TLJZKF7", 0.045), **dict.fromkeys("COGQ0689S35", 0.06)}
_KERN = {
    "LT": -0.13, "LY": -0.13, "AT": -0.11, "TA": -0.11, "AV": -0.12, "VA": -0.12, "AY": -0.12, "YA": -0.12,
    "CY": -0.05, "YO": -0.07, "TO": -0.06, "LO": -0.05, "FA": -0.10, "PA": -0.10, "WA": -0.08, "RT": -0.05,
    "RY": -0.05, "OW": -0.03, "LC": -0.05, "T.": -0.08, "AW": -0.08,
}  # fmt: skip


def set_line(text: str, weight: float, tracking: float = 0.0) -> tuple[float, list[tuple[str, float, float]]]:
    """(total width, [(letter, its x, its width)]) of a line set in the hall's letters, in cap heights."""
    x, placed, previous = 0.0, [], ""
    for char in text:
        width, _ = glyph(char, weight)
        if previous:
            gap = _TIGHT.get(previous, 0.10) + _TIGHT.get(char, 0.10) if " " not in (previous, char) else 0.0
            x += gap + _KERN.get(previous + char, 0.0) + tracking
        placed.append((char, x, width))
        x += width
        previous = char
    return x, placed


# --- printing ------------------------------------------------------------------------------------------------

SCALE = 3  # the print is drawn this many times larger, then reduced


class Print:
    """The printed face: colour layers on an enamel ground, laid out in shares of the plate's width."""

    def __init__(self, sign: Sign, ground: Color) -> None:
        long = max(sign.width, sign.height)
        # Both sides a multiple of 4: video memory holds textures in 4 x 4 blocks.
        self.size = (4 * round(256 * sign.width / long), 4 * round(256 * sign.height / long))
        self.unit = self.size[0] * SCALE
        self.height = self.size[1] / self.size[0]
        self.image = Image.new("RGB", (self.size[0] * SCALE, self.size[1] * SCALE), ground)
        self.draw = ImageDraw.Draw(self.image)

    def polygon(self, points: Sequence[Point], color: Color) -> None:
        self.draw.polygon([(x * self.unit, y * self.unit) for x, y in points], fill=color)

    def disc(self, x: float, y: float, r: float, color: Color) -> None:
        u = self.unit
        self.draw.ellipse(((x - r) * u, (y - r) * u, (x + r) * u, (y + r) * u), fill=color)

    def limb(self, points: Sequence[Point], width: float, color: Color) -> None:
        """A round-ended line."""
        self.polygon(_outline(points, width), color)
        for x, y in points:
            self.disc(x, y, width / 2, color)

    def panel(self, inset: float, radius: float, color: Color) -> None:
        u = self.unit
        box = (inset * u, inset * u, (1 - inset) * u - 1, (self.height - inset) * u - 1)
        self.draw.rounded_rectangle(box, radius * u, fill=color)

    def rule(self, y: float, x0: float, x1: float, thick: float, color: Color) -> None:
        self.polygon([(x0, y - thick / 2), (x1, y - thick / 2), (x1, y + thick / 2), (x0, y + thick / 2)], color)

    def text(
        self,
        line: str,
        x: float,
        y: float,
        cap: float,
        color: Color,
        weight: float = 0.17,
        tracking: float = 0.0,
        align: str = "center",
        fit: float = 0.0,
    ) -> float:
        """Sets ``line`` with its baseline at ``y``; with ``fit`` it is spaced out or shrunk to that width."""
        width, placed = set_line(line, weight, tracking)
        if fit and width * cap > fit:
            cap *= fit / (width * cap)
        elif fit and len(line) > 1:
            cap *= min(1.22, fit / (width * cap))
            width, placed = set_line(line, weight, tracking + (fit / cap - width) / (len(line) - 1))
        left = {"center": x - width * cap / 2, "left": x, "right": x - width * cap}[align]
        for char, at, _ in placed:
            for outline in glyph(char, weight)[1]:
                self.polygon([(left + (at + px) * cap, y - py * cap) for px, py in outline], color)
        return cap

    def waves(self, y: float, x0: float, x1: float, count: int, amp: float, thick: float, color: Color) -> None:
        steps = count * 16
        line = [
            (x0 + (x1 - x0) * k / steps, y - amp * math.sin(2 * math.pi * count * k / steps)) for k in range(steps + 1)
        ]
        self.polygon(_outline(line, thick), color)

    def done(self) -> np.ndarray:
        return np.asarray(self.image.resize(self.size, Image.Resampling.LANCZOS), np.float32) / 255


WHITE, CREAM = (236, 234, 224), (232, 224, 200)
BLUE, NAVY = (22, 52, 118), (18, 30, 62)
GREEN, RED, BLACK = (22, 84, 58), (168, 30, 26), (28, 27, 27)


def _frame(p: Print, outer: Color, line: Color, inset: float, thick: float) -> None:
    """A border: a band of ``outer`` to the edge is the ground; then a line all round."""
    p.panel(inset, 0.030, line)
    p.panel(inset + thick, 0.030 - thick * 0.8, outer)


def depth(ground: Color, ink: Color, title: str, figure: str, note: str) -> Callable[[Sign], Print]:
    def draw(sign: Sign) -> Print:
        p = Print(sign, ground)
        _frame(p, ground, ink, 0.030, 0.009)
        p.text(title, 0.5, 0.178, 0.078, ink, 0.17, fit=0.74)
        p.rule(0.212, 0.12, 0.88, 0.006, ink)
        number, unit, *rest = figure.split(" ")
        # The figures large, FT small and raised beside them, as sign writers set it.
        cap, small = 0.285, 0.118
        parts = [(number, cap, 0.17), (unit, small, 0.18), *((r, cap, 0.17) for r in rest)]
        widths = [set_line(t, w)[0] * c for t, c, w in parts]
        gap = 0.040
        x = 0.5 - (sum(widths) + gap * (len(parts) - 1)) / 2
        base = 0.530
        for (t, c, w), width in zip(parts, widths, strict=True):
            raised = base - (cap - small) if c == small else base
            p.text(t, x, raised, c, ink, w, align="left")
            if c == small:
                p.rule(raised + 0.036, x, x + width, 0.012, ink)
            x += width + gap
        p.waves(0.588, 0.12, 0.88, 14, 0.006, 0.006, ink)
        p.text(note, 0.5, 0.647, 0.030, ink, 0.15, 0.03)
        return p

    return draw


def changing(sign: Sign) -> Print:
    p = Print(sign, CREAM)
    _frame(p, CREAM, GREEN, 0.020, 0.008)
    p.text("CHANGING", 0.055, 0.170, 0.098, GREEN, 0.17, align="left", fit=0.600)
    p.text("CUBICLES 1 TO 48", 0.055, 0.290, 0.052, GREEN, 0.155, align="left", fit=0.600)
    p.rule(0.205, 0.055, 0.655, 0.006, GREEN)
    # An arrow in a solid disc.
    cx, cy, r = 0.825, p.height / 2, 0.118
    p.disc(cx, cy, r, GREEN)
    p.polygon(
        [(cx - 0.078, cy - 0.017), (cx + 0.02, cy - 0.017), (cx + 0.02, cy + 0.017), (cx - 0.078, cy + 0.017)], CREAM
    )
    p.polygon([(cx + 0.012, cy - 0.062), (cx + 0.084, cy), (cx + 0.012, cy + 0.062)], CREAM)
    return p


def hall(sign: Sign) -> Print:
    """Over the passage's doorway: where it leads, and an arrow straight on."""
    p = Print(sign, BLUE)
    _frame(p, BLUE, WHITE, 0.022, 0.008)
    scale = p.height / 0.34
    p.text("SWIMMING HALL", 0.07, 0.180 * scale, 0.088, WHITE, 0.165, align="left", fit=0.68)
    p.text("PLEASE USE THE FOOT BATH", 0.07, 0.283 * scale, 0.034, WHITE, 0.15, align="left", fit=0.68)
    p.rule(0.200 * scale, 0.070, 0.750, 0.006, WHITE)
    cx, cy, r = 0.860, p.height / 2, 0.084
    p.disc(cx, cy, r, WHITE)
    p.polygon(
        [(cx - 0.014, cy + 0.06), (cx + 0.014, cy + 0.06), (cx + 0.014, cy - 0.01), (cx - 0.014, cy - 0.01)], BLUE
    )
    p.polygon([(cx - 0.05, cy), (cx, cy - 0.066), (cx + 0.05, cy)], BLUE)
    return p


RULES = (
    ("BATHERS MUST USE THE SHOWERS", "BEFORE ENTERING THE WATER."),
    ("CAPS ARE TO BE WORN BY ALL", "PERSONS WITH LONG HAIR."),
    ("NO RUNNING, PUSHING OR", "BALL GAMES ON THE DECK."),
    ("OUTDOOR SHOES ARE NOT TO", "PASS THE FOOT BATH."),
    ("CHILDREN UNDER TEN MUST BE", "WITH A GROWN PERSON."),
    ("ONE DIVER ON THE STAGE", "AT A TIME."),
    ("LEAVE THE WATER AT ONCE", "WHEN THE BELL IS RUNG."),
)


def rules(sign: Sign) -> Print:
    p = Print(sign, WHITE)
    _frame(p, WHITE, BLUE, 0.030, 0.010)
    p.polygon([(0.040, 0.040), (0.960, 0.040), (0.960, 0.262), (0.040, 0.262)], BLUE)
    p.text("RULES OF THE BATH", 0.5, 0.150, 0.070, WHITE, 0.17, fit=0.80)
    p.waves(0.186, 0.10, 0.90, 16, 0.0055, 0.0055, WHITE)
    p.text("FOR THE SAFETY AND COMFORT OF ALL", 0.5, 0.232, 0.0225, WHITE, 0.15, fit=0.80)
    y, step = 0.330, 0.1335
    for number, (first, second) in enumerate(RULES, start=1):
        p.disc(0.125, y + 0.006, 0.034, BLUE)
        p.text(str(number), 0.125, y + 0.006 + 0.017, 0.034, WHITE, 0.18)
        p.text(first, 0.190, y, 0.0275, BLACK, 0.155, 0.012, align="left")
        p.text(second, 0.190, y + 0.045, 0.0275, BLACK, 0.155, 0.012, align="left")
        if number < len(RULES):
            p.rule(y + 0.080, 0.190, 0.915, 0.0022, BLUE)
        y += step
    p.rule(1.262, 0.085, 0.915, 0.006, BLUE)
    p.text("BY ORDER, THE SUPERINTENDENT", 0.5, 1.332, 0.034, BLUE, 0.16, fit=0.80)
    p.text("PLEASE KEEP THIS HALL CLEAN", 0.5, 1.385, 0.021, BLACK, 0.15, 0.04)
    return p


def no_running(sign: Sign) -> Print:
    p = Print(sign, WHITE)
    _frame(p, WHITE, RED, 0.040, 0.014)
    cx, cy, r = 0.5, 0.432, 0.325
    p.disc(cx, cy, r, RED)
    p.disc(cx, cy, r - 0.052, WHITE)
    # A runner built from round-ended limbs, on a wet floor.
    s = 0.86

    def at(*points: Point) -> list[Point]:
        return [(cx + x * s, cy + y * s) for x, y in points]

    ink = BLACK
    p.disc(*at((0.062, -0.182))[0], 0.040, ink)
    p.limb(at((0.034, -0.104), (0.020, -0.072)), 0.070, ink)
    p.polygon(at((0.072, -0.104), (0.060, -0.066), (0.006, 0.046), (-0.050, 0.030), (-0.014, -0.090)), ink)
    p.limb(at((-0.018, 0.020), (-0.022, 0.030)), 0.050, ink)
    p.limb(at((0.040, -0.110), (0.098, -0.030), (0.168, -0.062)), 0.029, ink)  # arm forward
    p.limb(at((0.012, -0.112), (-0.092, -0.092), (-0.118, -0.010)), 0.029, ink)  # arm back
    p.limb(at((-0.020, 0.030), (0.078, 0.058), (0.050, 0.168), (0.092, 0.172)), 0.037, ink)  # leading leg
    p.limb(at((-0.030, 0.035), (-0.062, 0.128), (-0.172, 0.116), (-0.186, 0.082)), 0.037, ink)  # trailing leg
    c, d = math.cos(math.radians(45)), r - 0.026
    p.polygon(_outline([(cx - d * c, cy - d * c), (cx + d * c, cy + d * c)], 0.046), RED)
    p.text("NO RUNNING", 0.5, 0.945, 0.104, RED, 0.17, fit=0.80)
    p.rule(0.990, 0.10, 0.90, 0.007, RED)
    p.text("THE DECK IS SLIPPERY", 0.5, 1.080, 0.046, BLACK, 0.155, fit=0.80)
    p.text("WALK AT ALL TIMES", 0.5, 1.165, 0.046, BLACK, 0.155, fit=0.80)
    p.waves(1.228, 0.10, 0.90, 11, 0.009, 0.009, RED)
    return p


def first_aid(sign: Sign) -> Print:
    p = Print(sign, GREEN)
    _frame(p, GREEN, WHITE, 0.040, 0.012)
    cx, cy, arm, half = 0.5, 0.385, 0.255, 0.085
    cross = [
        (-half, -arm), (half, -arm), (half, -half), (arm, -half), (arm, half), (half, half),
        (half, arm), (-half, arm), (-half, half), (-arm, half), (-arm, -half), (-half, -half),
    ]  # fmt: skip
    p.polygon([(cx + x, cy + y) for x, y in cross], WHITE)
    p.text("FIRST AID", 0.5, 0.865, 0.128, WHITE, 0.17, fit=0.78)
    p.rule(0.915, 0.11, 0.89, 0.008, WHITE)
    p.text("RING FOR THE", 0.5, 1.010, 0.056, WHITE, 0.155, fit=0.78)
    p.text("ATTENDANT", 0.5, 1.115, 0.070, WHITE, 0.16, fit=0.78)
    p.waves(1.190, 0.11, 0.89, 11, 0.009, 0.009, WHITE)
    return p


FACES: dict[str, Callable[[Sign], Print]] = {
    "sign_depth_shallow": depth(WHITE, BLUE, "SHALLOW END", "3 FT", "NO DIVING FROM THIS END"),
    "sign_depth_deep": depth(BLUE, WHITE, "DEEP END", "6 FT", "FOR SWIMMERS ONLY"),
    "sign_changing": changing,
    "sign_hall": hall,
    "sign_rules": rules,
    "sign_no_running": no_running,
    "sign_first_aid": first_aid,
}

# --- weather -------------------------------------------------------------------------------------------------


def _field(rng: np.random.Generator, shape: tuple[int, int], cell: float, octaves: int = 4) -> np.ndarray:
    """Fractal noise in 0..1, mean 0.5; ``cell`` is the size of the coarsest grain in pixels."""
    height, width = shape
    total, amp, norm = np.zeros(shape, np.float32), 1.0, 0.0
    for _ in range(octaves):
        grid = rng.random((max(2, round(height / cell) + 1), max(2, round(width / cell) + 1)), np.float32)
        grown = Image.fromarray(grid).resize((width, height), Image.Resampling.BICUBIC)
        total += amp * np.asarray(grown, np.float32)
        norm += amp
        amp, cell = amp * 0.55, max(1.0, cell / 2.1)
    return np.clip(total / norm, 0, 1)


def _blur(field: np.ndarray, radius: float) -> np.ndarray:
    """A Gaussian blur (Pillow's own works on 8 bits only)."""
    reach = max(1, math.ceil(radius * 3))
    kernel = [math.exp(-0.5 * (k / radius) ** 2) for k in range(-reach, reach + 1)]
    out = field.astype(np.float32)
    for axis in (0, 1):
        padded = np.pad(out, [(reach, reach) if a == axis else (0, 0) for a in (0, 1)], mode="edge")
        size = out.shape[axis]
        out = sum(padded.take(range(k, k + size), axis) * (v / sum(kernel)) for k, v in enumerate(kernel))
    return out


def _step(value: np.ndarray, low: float, high: float) -> np.ndarray:
    t = np.clip((value - low) / (high - low), 0, 1)
    return t * t * (3 - 2 * t)


def _mix(rgb: np.ndarray, color: np.ndarray | Color, amount: np.ndarray) -> np.ndarray:
    tint = np.asarray(color, np.float32) / 255 if isinstance(color, tuple) else color
    return rgb * (1 - amount[..., None]) + tint * amount[..., None]


def weather(face: np.ndarray, sign: Sign, seed: int, wear: float) -> tuple[np.ndarray, np.ndarray]:
    """(colour, ORM) of a printed face after sixty years on a wet wall."""
    noise = np.random.default_rng(seed)
    rng = random.Random(seed)
    height, width = face.shape[:2]
    shape = (height, width)
    scale = width / sign.width  # pixels per meter
    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32)

    # Enamel is never quite flat or even: a slow waviness in its tone, pinholes, the odd firing speck.
    slow, grain = _field(noise, shape, 0.16 * scale), _field(noise, shape, 5, 2)
    rgb = face * (0.955 + 0.07 * slow)[..., None]
    # Faded print: the sun took colour unevenly, most of it near the top.
    luma = rgb.mean(axis=2, keepdims=True)
    fade = np.clip(0.10 + 0.30 * _field(noise, shape, 0.3 * scale) * (1.15 - 0.6 * ys / height), 0, 1) * wear
    rgb = rgb * (1 - fade[..., None]) + (luma * 0.72 + 0.22) * fade[..., None]
    # Rubbed print: fine scratches and scuffs where it was scrubbed for decades.
    scuffs = Image.new("L", (width, height), 0)
    pen = ImageDraw.Draw(scuffs)
    for _ in range(round(46 * wear)):
        x, y, turn = rng.uniform(0, width), rng.uniform(0, height), rng.gauss(0.2, 0.7)
        length = rng.uniform(0.01, 0.10) * scale
        end = (x + math.cos(turn) * length, y + math.sin(turn) * length)
        pen.line((x, y, *end), fill=rng.randint(30, 120), width=1)
    scuff = _blur(np.asarray(scuffs, np.float32) / 255, 0.7)
    rgb = _mix(rgb, (150, 142, 126), scuff * 0.55)

    # Chips. Each is a knock: enamel gone in a lobed shape, the blue-black ground coat left as a rim round the
    # bare steel. ``bare`` is 1 on steel, ``coat`` 1 where the colour coat is gone.
    warp_a, warp_b = _field(noise, shape, 0.030 * scale, 4), _field(noise, shape, 0.008 * scale, 3)
    knocks: list[tuple[float, float, float, float]] = []
    inset = sign.screw
    for sx in (inset, sign.width - inset):
        for sy in (inset, sign.height - inset):
            knocks.append((sx, sy, rng.uniform(0.0105, 0.020), rng.uniform(0.62, 0.80)))
    for cx, cy in ((0, 0), (1, 0), (0, 1), (1, 1)):
        if rng.random() < 0.25 + 0.6 * wear:
            size = rng.uniform(0.018, 0.045) * (0.6 + 0.6 * wear)
            knocks.append((cx * sign.width, cy * sign.height, size, rng.uniform(0.7, 0.85)))
    for _ in range(round(rng.uniform(9, 14) * wear)):  # along the edges
        t = rng.random()
        side = rng.choice(((t, 0.0), (t, 1.0), (0.0, t), (1.0, t), (t, 1.0)))
        size = 0.0035 + 0.016 * rng.random() ** 2.2
        knocks.append((side[0] * sign.width, side[1] * sign.height, size, rng.uniform(0.6, 0.85)))
    for _ in range(round(rng.uniform(9, 14) * wear)):  # stones and mops
        size = 0.002 + 0.020 * rng.random() ** 3.0
        spot = (rng.uniform(0.06, 0.94) * sign.width, rng.uniform(0.06, 0.94) * sign.height)
        knocks.append((*spot, size, rng.uniform(0.45, 0.8)))
    near = np.full(shape, 9.0, np.float32)
    nearer = np.full(shape, 9.0, np.float32)
    for x, y, size, core in knocks:
        dx, dy = (xs + 0.5) / scale - x, (ys + 0.5) / scale - y
        turn, squash = rng.uniform(0, math.pi), rng.uniform(0.62, 1.0)
        c, s = math.cos(turn), math.sin(turn)
        r = np.hypot((dx * c + dy * s) / squash, dy * c - dx * s) / size
        # Scallops: enamel breaks in overlapping shells, not in smooth blobs.
        lobes = rng.randint(4, 8)
        phase = rng.uniform(0, 6.28)
        r *= 1 + 0.10 * np.abs(np.sin(np.arctan2(dy, dx) * lobes / 2 + phase))
        r += (warp_a - 0.5) * 1.1 + (warp_b - 0.5) * 0.7
        near = np.minimum(near, r)
        nearer = np.minimum(nearer, r / core)
    soft = 0.05
    coat = 1 - _step(near, 1 - soft, 1 + soft)
    bare = np.minimum(1 - _step(nearer, 1 - soft * 2, 1 + soft * 2), coat)
    # Hairline cracks and small shell flakes round the knocks.
    ripple = np.abs(((near - 1.0) * 3.2 + (warp_b - 0.5) * 1.2) % 1.0 - 0.5)
    craze = (1 - _step(ripple, 0.0, 0.05)) * _step(near, 1.0, 1.05) * (1 - _step(near, 1.15, 1.55))
    craze *= _step(_field(noise, shape, 0.02 * scale), 0.46, 0.6)

    # Rust creeps under the enamel from the bare steel and runs down with the wet.
    halo = np.clip(_blur(bare, 0.0045 * scale) * 1.6, 0, 1) * (0.45 + 0.9 * _field(noise, shape, 0.012 * scale))
    column = _field(noise, (8, width), 0.006 * scale, 3)[3]
    column = np.clip((column - 0.34) * 2.6, 0, 1)
    source = bare * column
    run = np.zeros(shape, np.float32)
    carry = np.zeros(width, np.float32)
    keep = np.exp(-1.0 / ((0.035 + 0.15 * _field(noise, (8, width), 0.012 * scale, 2)[4]) * scale)).astype(np.float32)
    for row in range(height):
        spread = carry * 0.90 + (np.roll(carry, 1) + np.roll(carry, -1)) * 0.05
        carry = np.maximum(spread * keep, source[row])
        run[row] = carry
    run = _blur(run, 1.0) * (0.55 + 0.6 * _field(noise, shape, 0.02 * scale))
    run = np.clip(run, 0, 1)

    # Grime: a film, thick in the edges and under the top roll, washed into faint vertical runs; lime spots.
    edge = np.minimum(np.minimum(xs, width - 1 - xs), np.minimum(ys, height - 1 - ys)) / scale
    corner = np.exp(-edge / 0.010) * 0.7 + np.exp(-edge / 0.05) * 0.35
    wash = _field(noise, (6, width), 0.010 * scale, 4)[2][None, :]
    film = _field(noise, shape, 0.10 * scale)
    dirt = corner * (0.4 + film) + 0.30 * _step(film, 0.42, 0.75) + 0.26 * _step(wash, 0.5, 0.8) * (0.4 + film)
    dirt = np.clip(dirt * (0.45 + 0.55 * wear), 0, 0.85)
    lime = _step(_field(noise, shape, 0.014 * scale, 3), 0.70, 0.86) * _step(film, 0.45, 0.6) * 0.28

    rgb = _mix(rgb, (92, 80, 60), dirt * 0.62)
    rgb = _mix(rgb, (206, 202, 190), lime)
    rgb = _mix(rgb, (146, 78, 30), np.clip(run * 0.74, 0, 0.8))
    rgb = _mix(rgb, (120, 58, 22), np.clip(halo * 0.72, 0, 0.85))
    rgb = _mix(rgb, (58, 40, 30), craze * 0.75)
    # The broken wall of the coat: a pale line on the lower side of each chip, a shadow under its upper edge.
    slope = np.gradient(_blur(coat, 0.9), axis=0)
    rgb = np.clip(rgb + np.clip(-slope, 0, 1)[..., None] * 0.40, 0, 1)
    rgb = _mix(rgb, (26, 30, 44), np.clip(coat * 0.96 + np.clip(slope, 0, 1) * 0.5, 0, 0.97))
    rust = _field(noise, shape, 0.010 * scale, 5)
    dark, mid, bright = (np.array(c, np.float32) / 255 for c in ((40, 27, 22), (92, 50, 29), (142, 80, 42)))
    low = _step(rust, 0.30, 0.52)[..., None]
    high = (_step(rust, 0.52, 0.72) * (0.5 + grain))[..., None]
    steel = (dark * (1 - low) + mid * low) * (1 - high) + bright * high
    rgb = _mix(rgb, steel, bare)
    rgb *= (0.985 + 0.03 * grain)[..., None]

    occlusion = 1 - 0.30 * np.clip(_blur(coat, 2.0) - 0.0, 0, 1) - 0.22 * np.exp(-edge / 0.006)
    rough = 0.17 + 0.07 * slow + 0.36 * dirt + 0.30 * lime + 0.14 * scuff
    rough = np.maximum(rough, 0.17 + 0.42 * np.clip(run + halo, 0, 1))
    rough = rough * (1 - coat) + (0.42 + 0.2 * film) * coat
    rough = rough * (1 - bare) + (0.72 + 0.22 * rust) * bare
    metal = bare * (0.10 + 0.55 * (1 - _step(rust, 0.26, 0.40)))
    orm = np.dstack([occlusion, rough, metal])
    return np.clip(rgb, 0, 1), np.clip(orm, 0, 1)


#: Seed and wear (0..1) of each sign.
AGES = {
    "sign_depth_shallow": (11, 0.80),
    "sign_depth_deep": (23, 0.95),
    "sign_changing": (31, 0.70),
    "sign_hall": (37, 0.85),
    "sign_rules": (43, 0.75),
    "sign_no_running": (57, 0.85),
    "sign_first_aid": (61, 0.90),
}


def paint(name: str, out: Path) -> None:
    sign = SIGNS[name]
    seed, wear = AGES[name]
    color, orm = weather(FACES[name](sign).done(), sign, seed, wear)
    out.mkdir(parents=True, exist_ok=True)
    for pixels, tail in ((color, ""), (orm, "_orm")):
        picture = Image.fromarray(np.round(pixels * 255).astype(np.uint8), "RGB")
        picture.save(out / f"{name}{tail}.png", optimize=True)
    print(f"SIGN {name} {color.shape[1]}x{color.shape[0]}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    default = Path(__file__).resolve().parents[1] / "game" / "textures" / "signs"
    parser.add_argument("--out", type=Path, default=default, help="directory for the .png files")
    parser.add_argument("--only", nargs="*", choices=sorted(SIGNS), help="just these signs")
    args = parser.parse_args(argv)
    for name in args.only or SIGNS:
        paint(name, args.out)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
