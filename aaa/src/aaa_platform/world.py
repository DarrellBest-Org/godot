"""What a flight through a streamed world says (``aaa world-stream``): the request for addons/aaa_world/world_fly.gd,
the numbers from its frames and events, and their picture. No Godot here."""

from __future__ import annotations

import math
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
import numpy.typing as npt
from PIL import Image, ImageDraw, ImageFont

from aaa_platform.errors import AaaError

FRAME_MS = 1000.0 / 60.0
# No frame may spend more than the budget and this on instantiation: the last step of a frame can run longer than
# guessed (up to 1.7 ms seen in 6,000 frames).
BUDGET_SLACK_MS = 4.0
# The streamer's whole time may pass that in this share of the frames. Once or twice in 6,000 frames an unload waits up
# to 7 ms for the rendering server to take in what a loader thread has queued, or the thread loses its core.
RARE = 0.001
OBJECTS_TOLERANCE = 0.02
# How much longer than the median frame the worst frame with an origin shift may take. Measured on the synthetic city:
# 9 to 13 ms with the far tiles left for later, 22 to 31 with all tiles moved at once.
SHIFT_SLACK_MS = 16.0

SURFACE, INK, INK_2, GRID, AXIS = "#ffffff", "#191919", "#666666", "#e7e7e7", "#c2c2c2"
Series = npt.NDArray[np.float64]
BLUE, ORANGE, GREEN = "#257de0", "#f47230", "#0aac23"


@dataclass(frozen=True)
class Flight:
    """How to fly. ``distance`` is one lap: a triangle that ends where it began, so that every lap ends with the same
    tiles. Radii left out: the load radius is the view distance and one cell, the unload radius one more cell.

    ``thrash_seconds`` must stay below the time the gap between the radii takes to cross, or a tile that a sharp turn
    leaves behind counts. ``shift_every``: seconds between origin shifts of ``origin_threshold`` metres made on purpose,
    far more often than a game would, so that a flight has enough of them to judge."""

    speed: float = 60.0
    distance: float = 3000.0
    laps: int = 2
    view: float = 512.0
    load_radius: float | None = None
    unload_radius: float | None = None
    budget_ms: float = 2.0
    thrash_seconds: float = 2.0
    origin_threshold: float = 2048.0
    shift_every: float = 2.5
    shift_near: float | None = None  # the streamer's own; inf: every tile moves in the shift's frame (the control)
    naive: bool = False  # the control: whole tiles instantiated on the main thread, no budget

    def check(self) -> None:
        numbers = {
            "speed": (self.speed, 0.1, 2000.0),
            "distance": (self.distance, 10.0, 1e6),
            "laps": (self.laps, 1, 20),
            "view": (self.view, 1.0, 1e5),
            "budget_ms": (self.budget_ms, 0.1, 1000.0),
            "thrash_seconds": (self.thrash_seconds, 0.0, 3600.0),
            "origin_threshold": (self.origin_threshold, 0.0, 1e6),
            "shift_every": (self.shift_every, 0.0, 3600.0),
        }
        for name, (value, low, high) in numbers.items():
            if not math.isfinite(value) or not low <= value <= high:
                raise AaaError("bad_request", f"{name} is {low:g} to {high:g}, not {value}.")
        if self.shift_near is not None and not self.shift_near >= 0:
            raise AaaError("bad_request", f"shift_near is metres, 0 or more, or inf, not {self.shift_near}.")
        for name, radius in (("load_radius", self.load_radius), ("unload_radius", self.unload_radius)):
            if radius is not None and (not math.isfinite(radius) or radius <= 0):
                raise AaaError("bad_request", f"{name} is metres above 0.")

    def radii(self, cell_size: float) -> tuple[float, float]:
        load = self.load_radius if self.load_radius is not None else self.view + cell_size
        unload = self.unload_radius if self.unload_radius is not None else load + cell_size
        if unload < load:
            raise AaaError("bad_request", f"unload_radius ({unload:g}) is below load_radius ({load:g}).")
        return load, unload

    def request(self, manifest: dict[str, Any], manifest_path: Path, out: Path) -> dict[str, Any]:
        cell = float(manifest.get("cell_size", 0))
        if cell <= 0 or not manifest.get("tiles"):
            raise AaaError("bad_manifest", f"{manifest_path} needs a cell_size and tiles.")
        load, unload = self.radii(cell)
        streamer: dict[str, Any] = {"load_radius": load, "unload_radius": unload, "budget_ms": self.budget_ms}
        if self.shift_near is not None:
            streamer["shift_near"] = min(self.shift_near, 1e9)  # JSON has no infinity
        if self.naive:
            streamer |= {"budget_ms": 0.0, "instantiate_on_worker": False}
        return {
            "manifest": str(manifest_path),
            "out": str(out),
            "path": triangle(centre(manifest), self.distance),
            "speed": self.speed,
            "laps": self.laps,
            "frame_ms": FRAME_MS,
            "view_distance": self.view,
            "settle_seconds": 120.0,
            "origin_threshold": self.origin_threshold,
            "shift_every": self.shift_every,
            "streamer": streamer,
        }


def centre(manifest: dict[str, Any]) -> tuple[float, float]:
    """The middle of a manifest's tiles, in metres."""
    try:
        cells = np.array([[int(part) for part in key.split(",")] for key in manifest["tiles"]])
        low, high = cells.min(axis=0), cells.max(axis=0) + 1
        x, z = (low + high) / 2 * float(manifest["cell_size"])
        return float(x), float(z)
    except (ValueError, IndexError):
        raise AaaError("bad_manifest", 'A manifest\'s tiles are named by cell, "x,z".') from None


def triangle(middle: tuple[float, float], length: float, height: float = 60.0) -> list[list[float]]:
    """An equilateral triangle round a point, back to its start: straight legs across the grid at three angles."""
    radius = length / 3 / math.sqrt(3)
    points = [
        [middle[0] + radius * math.cos(a), height, middle[1] + radius * math.sin(a)]
        for a in (math.radians(100 + 120 * corner) for corner in range(3))
    ]
    return [*points, points[0]]


def cells_within(x: float, z: float, size: float, radius: float) -> set[tuple[int, int]]:
    """The cells a streamer must have loaded, by trying every one: the check on AaaWorldGrid."""
    reach = int(radius // size) + 2
    i0, j0 = math.floor(x / size), math.floor(z / size)
    found = set()
    for i in range(i0 - reach, i0 + reach + 1):
        for j in range(j0 - reach, j0 + reach + 1):
            dx, dz = max(i * size - x, x - (i + 1) * size, 0.0), max(j * size - z, z - (j + 1) * size, 0.0)
            if math.hypot(dx, dz) <= radius:
                found.add((i, j))
    return found


def turnovers(events: list[list[float]], seconds: float) -> dict[str, int]:
    """Tiles that came and went within ``seconds`` (thrash) and tiles that were let go and fetched again (reloads).
    ``events`` are [t, cell x, cell z, loaded, ...] in order."""
    last: dict[tuple[float, float], tuple[float, bool]] = {}
    thrash = reloads = 0
    for t, x, z, loaded, *_ in events:
        before = last.get((x, z))
        if before is not None and before[1] != bool(loaded) and t - before[0] <= seconds:
            if loaded:
                reloads += 1
            else:
                thrash += 1
        last[(x, z)] = (t, bool(loaded))
    return {"thrash": thrash, "reloads": reloads}


def _spread(values: Series) -> dict[str, float]:
    return {
        "median": round(float(np.median(values)), 3),
        "p99": round(float(np.percentile(values, 99)), 3),
        "worst": round(float(np.max(values)), 3),
    }


def analyse(run: dict[str, Any], flight: Flight, load_radius: float) -> dict[str, Any]:
    """The report on a flight. Frame numbers are of the laps only, not of filling the world at the start."""
    table = np.array(run["frames"], dtype=np.float64).reshape(-1, len(run["columns"]))
    column: dict[str, Series] = {name: table[:, index] for index, name in enumerate(run["columns"])}
    laps = column["lap"] > 0
    if not laps.any():
        raise AaaError("world_stream_failed", "The flight has no frames.")
    work, streamer, shift = (column[name][laps] for name in ("work_ms", "streamer_ms", "shift_ms"))
    clear = column["clear_m"][laps]
    clear = clear[clear >= 0]
    appeared = [event[4] for event in run["events"] if event[3] and event[5] > 0]
    snapshots = {shot["name"]: shot for shot in run["snapshots"]}
    empty, start, left = snapshots["empty"], snapshots["start"], snapshots["left"]
    first, last = snapshots["lap_1"], snapshots[f"lap_{flight.laps}"]

    def change(now: dict[str, Any], then: dict[str, Any]) -> float:
        return round(float(now["objects"]) / float(then["objects"]) - 1.0, 5)

    worst = [
        {
            "t": round(float(column["t"][laps][i]), 2),
            "work_ms": round(float(work[i]), 2),
            "streamer_ms": round(float(streamer[i]), 2),
            "shift_ms": round(float(shift[i]), 2),
        }
        for i in np.argsort(work)[::-1][:5]
    ]
    shifted, moved, late = work[shift > 0], column["moved"][laps][shift > 0], column["late"][laps]
    others = work[shift == 0]
    catching_up = work[(shift == 0) & (late > 0)]
    limit = flight.budget_ms + BUDGET_SLACK_MS
    memory = column["memory_mb"]
    report: dict[str, Any] = {
        "frames": int(laps.sum()),
        "frame_ms": _spread(work),
        "streamer_ms": _spread(streamer),
        "instantiate_ms": _spread(column["instantiate_ms"][laps]),
        "frames_over_frame_budget": int((work > FRAME_MS).sum()),
        "frame_budget_ms": round(FRAME_MS, 2),
        "frames_over_instantiate_limit": int((column["instantiate_ms"][laps] > limit).sum()),
        "frames_over_streamer_budget": int((streamer > flight.budget_ms).sum()),
        "frames_over_streamer_limit": int((streamer > limit).sum()),
        "streamer_limit_ms": limit,
        "worst_frames": worst,
        "tiles": {
            "peak": int(np.max(column["loaded"])),
            "settled": start["loaded"],
            "loads": sum(1 for event in run["events"] if event[3]),
            "peak_queue": int(np.max(column["queue"][laps])),
        },
        "memory_mb": {
            "empty": round(empty["memory_mb"], 1),
            "settled": round(start["memory_mb"], 1),
            "laps": [round(shot["memory_mb"], 1) for name, shot in snapshots.items() if name.startswith("lap_")],
            "peak": round(float(np.max(memory)), 1),
            "left": round(left["memory_mb"], 1),
        },
        "objects": {
            "empty": int(empty["objects"]),
            "settled": int(start["objects"]),
            "peak": int(np.max(column["objects"])),
            "left": int(left["objects"]),
        },
        "objects_after_leaving": change(left, empty),
        "objects_lap_on_lap": change(last, first) if flight.laps > 1 else None,
        "orphan_nodes": int(left["orphans"]),
        "view_distance": flight.view,
        "load_radius": load_radius,
        "pop_in_m": round(min(appeared), 1) if appeared else None,
        "nearest_hole_m": round(float(np.min(clear)), 1) if clear.size else None,
        **turnovers([event for event in run["events"] if event[5] > 0], flight.thrash_seconds),
        "thrash_seconds": flight.thrash_seconds,
        "origin_shifts": run["shifts"],
        "worst_shift_ms": round(run["worst_shift_ms"], 2),
        "worst_shift_frame_ms": round(float(np.max(shifted)), 2) if shifted.size else None,
        "worst_other_frame_ms": round(float(np.max(others)), 2),
        "shift_frames": {
            "count": int(shifted.size),
            "ms": _spread(shifted) if shifted.size else None,
            "worst_over_other_worst_ms": round(float(np.max(shifted) - np.max(others)), 2) if shifted.size else None,
            "worst_over_median_ms": round(float(np.max(shifted) - np.median(others)), 2) if shifted.size else None,
            "limit_over_median_ms": SHIFT_SLACK_MS,
            "tiles_moved_at_once": _spread(moved) if shifted.size else None,
            "tiles_left_for_later": int(np.max(late)),
            "catch_up_frames": int(catching_up.size),
            "worst_catch_up_frame_ms": round(float(np.max(catching_up)), 2) if catching_up.size else None,
        },
        "failed_tiles": run["failed"],
        "renderer": run["renderer"],
    }
    holes = [value for value in (report["pop_in_m"], report["nearest_hole_m"]) if value is not None]
    report["passed"] = {
        "budget": report["frames_over_instantiate_limit"] == 0
        and report["frames_over_streamer_limit"] <= RARE * report["frames"],
        "pop_in": not holes or min(holes) >= flight.view,
        "thrash": report["thrash"] == 0,
        "unload": abs(report["objects_after_leaving"]) <= OBJECTS_TOLERANCE and report["orphan_nodes"] == 0,
        "tiles": not run["failed"],
        "shift": not shifted.size or report["shift_frames"]["worst_over_median_ms"] <= SHIFT_SLACK_MS,
    }
    return report


# --- the picture --------------------------------------------------------------------------------------------------


def _font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    return ImageFont.load_default(size=size)


def _ticks(low: float, high: float) -> list[float]:
    raw = (high - low) / 4
    power = 10 ** math.floor(math.log10(raw))
    step = next(m * power for m in (1, 2, 5, 10) if m * power >= raw)
    return [step * i for i in range(math.ceil(low / step), int(high / step) + 1)]


@dataclass(frozen=True)
class Line:
    label: str
    colour: str
    x: Sequence[float]
    y: Sequence[float]  # NaN: a gap


@dataclass(frozen=True)
class Panel:
    """Lines on one axis, which takes in zero. ``mark`` names a dashed line at ``level``."""

    title: str
    lines: list[Line]
    mark: str = ""
    level: float = 0.0


def plot(run: dict[str, Any], flight: Flight, title: str, target: Path) -> Path:
    """Frame times, tiles and the nearest gap over the whole run, one panel each on one time axis."""
    table = np.array(run["frames"], dtype=np.float64).reshape(-1, len(run["columns"]))
    column: dict[str, Any] = {name: table[:, index] for index, name in enumerate(run["columns"])}
    t = column["t"]
    hole = np.where(column["clear_m"] < 0, np.nan, column["clear_m"])
    panels = [
        Panel(
            "Main-thread time a frame (ms)",
            [Line("whole frame", BLUE, t, column["work_ms"]), Line("streamer", ORANGE, t, column["streamer_ms"])],
            f"60 fps, {FRAME_MS:.1f} ms",
            FRAME_MS,
        ),
        Panel("Tiles loaded", [Line("loaded", BLUE, t, column["loaded"])]),
        Panel(
            "Nearest tile still missing (m; no line: none missing)",
            [Line("nearest", BLUE, t, hole)],
            f"view distance, {flight.view:g} m",
            flight.view,
        ),
    ]
    return draw_panels(title, panels, target)


def draw_panels(
    title: str, panels: list[Panel], target: Path, *, unit: str = "s", mark_at: tuple[str, float] | None = None
) -> Path:
    """Line panels under each other on one time axis in ``unit``. ``mark_at`` names a moment, marked in all of them."""
    width, left, right, head, tall, gap = 1400, 80, 30, 70, 230, 70
    canvas = Image.new("RGB", (width, head + len(panels) * (tall + gap)), SURFACE)
    draw = ImageDraw.Draw(canvas)
    draw.text((left, 18), title, fill=INK, font=_font(22))
    plot_width = width - left - right
    length = max([1e-6, *(float(line.x[-1]) for panel in panels for line in panel.lines if len(line.x))])
    for index, panel in enumerate(panels):
        top = head + index * (tall + gap) + 28
        base = top + tall - 28
        draw.text((left, top - 26), panel.title, fill=INK, font=_font(16))
        shown = [float(value) for line in panel.lines for value in line.y if not math.isnan(value)]
        highest = max([panel.level or 1.0, 1e-3, *shown]) * 1.08
        lowest = min([0.0, *shown]) * 1.08

        def y(value: float, base: int = base, top: int = top, low: float = lowest, high: float = highest) -> float:
            return base - (base - top) * (value - low) / (high - low)

        for tick in _ticks(lowest, highest):
            draw.line((left, y(tick), width - right, y(tick)), fill=GRID if tick else AXIS)
            draw.text((left - 8, y(tick)), f"{tick:g}", fill=INK_2, font=_font(13), anchor="rm")
        for tick in _ticks(0.0, length):
            x = left + plot_width * tick / length
            draw.text((x, base + 6), f"{tick:g} {unit}", fill=INK_2, font=_font(13), anchor="mt")
        if mark_at and 0.0 < mark_at[1] < length:
            x = left + plot_width * mark_at[1] / length
            draw.line((x, top, x, base), fill=INK_2)
            draw.text((x + 5, base - 4), mark_at[0], fill=INK_2, font=_font(13), anchor="lb")
        if panel.mark:
            for start in range(left, width - right, 10):
                dash = (start, y(panel.level), min(start + 6, width - right), y(panel.level))
                draw.line(dash, fill=INK_2, width=2)
        for line in panel.lines:
            pen: list[tuple[float, float]] = []
            for at, value in zip(line.x, line.y, strict=True):
                if math.isnan(value):
                    if len(pen) > 1:
                        draw.line(pen, fill=line.colour, width=2, joint="curve")
                    pen = []
                else:
                    pen.append((left + plot_width * float(at) / length, y(float(value))))
            if len(pen) > 1:
                draw.line(pen, fill=line.colour, width=2, joint="curve")
        if panel.mark:
            corner = (width - right - 4, y(panel.level) - 5)
            box = draw.textbbox(corner, panel.mark, font=_font(13), anchor="rb")
            draw.rectangle(box, fill=SURFACE)
            draw.text(corner, panel.mark, fill=INK_2, font=_font(13), anchor="rb")
        if len(panel.lines) > 1:
            x_key = float(width - right)
            for line in reversed(panel.lines):
                x_key -= draw.textlength(line.label, font=_font(14))
                draw.text((x_key, top - 24), line.label, fill=INK_2, font=_font(14))
                draw.line((x_key - 26, top - 15, x_key - 6, top - 15), fill=line.colour, width=3)
                x_key -= 44
    canvas.save(target)
    return target
