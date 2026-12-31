"""What sewing leaves on cloth: folded hems, rows of stitches, seams and ribbing, as a map over a garment's flat pieces.

The pieces lie beside each other in the map, at true size: texture coordinates are metres, with v counted from the top.
Red and green hold the slope of the relief (as in a normal map), blue how deep a place lies: 255 is on top. Alpha is 0
where it is not cloth but a button.
"""

from __future__ import annotations

import math
from dataclasses import dataclass

import numpy as np
import patterns
from scipy.ndimage import distance_transform_edt, gaussian_filter
from scipy.spatial import cKDTree

MARGIN = 0.012  # metres between two pieces
HARD = 0.003  # metres from the map's lower left corner, in both directions: all of a button is this one place
SHADE = 0.007  # metres that the shade of an edge that lies on the cloth reaches
STITCH = 0.0032  # metres from one stitch to the next
RIB = 0.0030  # metres from one rib to the next
STEEP = 0.6  # the slope that red and green reach at 0 and 255
DEEP = 0.0008  # metres under the top at which blue is 0


@dataclass
class Sheet:
    """Where the pieces lie in the map, and how wide it is (metres)."""

    at: dict[str, np.ndarray]
    size: float

    def uvs(self, cloth: patterns.Cloth) -> np.ndarray:
        shift = np.array([self.at[name] for name in cloth.names])[cloth.piece]
        out = cloth.points + shift
        return np.stack([out[:, 0], self.size - out[:, 1]], 1)


def lay(pattern: patterns.Pattern) -> Sheet:
    """Rows of pieces, the tallest first, in the smallest square that holds them."""
    boxes = {name: np.concatenate([line for _, line in outline]) for name, outline in pattern.outlines.items()}
    low = {name: points.min(0) for name, points in boxes.items()}
    size = {name: np.ptp(points, axis=0) + MARGIN for name, points in boxes.items()}
    order = sorted(size, key=lambda name: (-size[name][1], name))
    side = math.sqrt(sum(wide * tall for wide, tall in size.values()))
    while True:
        at, x, y, row = {}, MARGIN, MARGIN, 0.0
        for name in order:
            wide, tall = size[name]
            if x + wide > side:
                x, y, row = MARGIN, y + row, 0.0
            at[name] = np.array([x, y]) - low[name]
            x, row = x + wide, max(row, tall)
        if y + row <= side and max(wide for wide, _ in size.values()) + MARGIN <= side:
            return Sheet(at, side)
        side *= 1.02


def folded(pattern: patterns.Pattern, cloth: patterns.Cloth) -> np.ndarray:
    """How many layers of cloth are at each point: two where a hem is folded over."""
    out = np.ones(len(cloth.points))
    for number, name in enumerate(cloth.names):
        here = np.flatnonzero(cloth.piece == number)
        for edge, line in pattern.outlines[name]:
            hem = _finish(pattern, name, edge).get("hem", 0.0)
            if hem:
                out[here[cKDTree(line).query(cloth.points[here])[0] < 1.05 * hem]] = 2.0
    return out


def _finish(pattern: patterns.Pattern, piece: str, edge: str) -> dict:
    return pattern.about[piece].get("finish", {}).get(edge.rstrip("+-"), {})


def _whole(outline: list[tuple[str, np.ndarray]]) -> list[tuple[str, np.ndarray]]:
    """The edges of a piece, those as one that are the two halves of a mirrored edge."""
    out: list[tuple[str, np.ndarray]] = []
    for edge, line in outline:
        name = edge.rstrip("+-")
        if out and out[-1][0] == name:
            out[-1] = name, np.concatenate([out[-1][1], line[1:]])
        else:
            out.append((name, line))
    if len(out) > 1 and out[0][0] == out[-1][0]:
        name, line = out.pop()
        out[0] = name, np.concatenate([line, out[0][1][1:]])
    return out


def _on(line: np.ndarray, far: float) -> np.ndarray:
    """A line that runs straight on at both ends, so that what follows it does not turn around them."""
    first, last = line[0] - line[1], line[-1] - line[-2]
    ends = [point + far * way / np.linalg.norm(way) for point, way in ((line[0], first), (line[-1], last))]
    return np.concatenate([ends[:1], line, ends[1:]])


def _row(away: np.ndarray, along: np.ndarray, at: float) -> np.ndarray:
    """A row of stitches ``at`` metres from an edge: threads that lie in the groove that they pull."""
    across = (away - at) / 0.0007
    beat = np.abs((along / STITCH) % 1.0 - 0.5) * 2.0  # 1 where the needle went in
    thread = np.exp(-(across**2)) * np.sqrt(np.clip(1.0 - (beat / 0.86) ** 2, 0.0, 1.0))
    return 0.00055 * thread - 0.00055 * np.exp(-((across / 2.2) ** 2))


def draw(pattern: patterns.Pattern, sheet: Sheet, pixels: int = 4096, shade: np.ndarray | None = None) -> np.ndarray:
    """``shade``: lines in the map (both ends, metres, as texture coordinates) under the edges of what lies on it."""
    height = np.zeros((pixels, pixels))
    pixel = sheet.size / pixels
    held = [seam[:2] for i, seam in enumerate(pattern.seams) if i not in pattern.tacked]
    sewn = {(piece, edge.rstrip("+-")) for pair in held for piece, edge in pair}
    for name, outline in pattern.outlines.items():
        border = np.concatenate([line[:-1] for _, line in outline]) + sheet.at[name]
        low, high = border.min(0) - 0.45 * MARGIN, border.max(0) + 0.45 * MARGIN
        x = np.arange(max(0, int(low[0] / pixel)), min(pixels, int(high[0] / pixel) + 1))
        y = np.arange(max(0, int((sheet.size - high[1]) / pixel)), min(pixels, int((sheet.size - low[1]) / pixel) + 1))
        across, down = np.meshgrid((x + 0.5) * pixel, sheet.size - (y + 0.5) * pixel)
        spots = np.stack([across, down], -1).reshape(-1, 2)
        relief = np.zeros(len(spots))
        for edge, line in _whole(outline):
            how, ribbed = _finish(pattern, name, edge), pattern.about[name].get("rib") == edge
            line = _on(line, 0.03) if how or ribbed else line
            line = patterns.evenly(line + sheet.at[name], max(1, round(patterns.length(line) / 0.0004)))
            reach = max(0.03 if ribbed else 0.0, how.get("hem", 0.0) + 0.004, *how.get("stitch", [0.0]), 0.004) + 0.004
            away, near = cKDTree(line).query(spots, distance_upper_bound=reach)
            here = np.flatnonzero(np.isfinite(away))
            d, s = away[here], near[here] * 0.0004
            if ribbed:
                fade = np.clip((d - 0.0012) / 0.0015, 0.0, 1.0)
                relief[here] += 0.00042 * fade * np.cos(2.0 * np.pi * s / RIB)
            if hem := how.get("hem"):
                relief[here] += 0.0009 / (1.0 + np.exp((d - hem) / 0.0004))
                relief[here] += _row(d, s, hem - 0.0015) + _row(d, s + 0.5 * STITCH, hem - 0.0065)
            for at in how.get("stitch", []):
                relief[here] += _row(d, s, at)
            if (name, edge) in sewn and not how.get("plain"):
                relief[here] -= 0.0007 * np.exp(-((d / 0.0011) ** 2))
        for line in pattern.about[name].get("lines", []):
            ends = np.array([[patterns.value(v, pattern.sizes) for v in point] for point in line])
            for way in (1.0, -1.0) if pattern.about[name].get("mirror") or name.endswith("-") else (1.0,):
                row = patterns.evenly(ends * [way, 1.0] + sheet.at[name], max(1, round(patterns.length(ends) / 0.0004)))
                relief -= 0.0009 * np.exp(-((cKDTree(row).query(spots, distance_upper_bound=0.01)[0] / 0.0011) ** 2))
        height[np.ix_(y, x)] = relief.reshape(len(y), len(x))
    height = gaussian_filter(height, 0.6)
    rise, run = np.gradient(height, pixel)
    slope = np.stack([-run, rise], -1) / STEEP * 0.5 + 0.5  # v goes down in the map, and up in the engine
    deep = 1.0 - (gaussian_filter(height, 0.0012 / pixel) - height).clip(0.0) / DEEP
    if shade is not None and len(shade):
        free = np.ones((pixels, pixels), bool)
        share = np.linspace(0.0, 1.0, 40)[:, None, None]
        spots = ((1.0 - share) * shade[:, 0] + share * shade[:, 1]).reshape(-1, 2)
        free[tuple(np.clip((spots / pixel).astype(int), 0, pixels - 1).T[::-1])] = False
        deep = deep * (1.0 - 0.6 * np.exp(-((distance_transform_edt(free) * pixel / SHADE) ** 2)))
    cloth = np.ones((pixels, pixels))
    cloth[pixels - int(2.0 * HARD / pixel) :, : int(2.0 * HARD / pixel)] = 0.0
    return np.round(np.clip(np.dstack([slope, deep, cloth]), 0.0, 1.0) * 255.0).astype(np.uint8)
