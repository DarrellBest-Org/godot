"""Whether a game's memory stays where it is for an hour (``aaa soak``, T13): the request for
addons/aaa_world/world_soak.gd, the verdict on what it wrote down, and the picture. No Godot here.

The soak flies one lap through a streamed city again and again and frees the whole world every few laps. Memory goes up
and down along a lap, so growth is only read where the scene is the same: at the checkpoint that ends each lap, after
the warm-up. Every quantity is held to the same limit in two ways, and has to pass both:

- **growth**: the median of the last checkpoints against the median of the first ones;
- **trend**: the Theil-Sen slope through all of them, over the time measured. It sees a leak that one lucky last lap
  hides, and a single odd lap does not move it.

A pass needs all the acceptance criterion asks for: the fixed scene, 60 minutes after the warm-up, a real GPU. Anything
less can fail, as memory that grows in ten minutes grows in an hour, but otherwise says "cannot tell".
"""

from __future__ import annotations

import itertools
import json
import math
import re
import statistics
from collections.abc import Callable
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Any

from scipy.stats import theilslopes

from aaa_platform import perf_gate, world
from aaa_platform.errors import AaaError
from aaa_platform.perf_gate import CANNOT_TELL, FAIL, NOT_CHECKED, PASS, WORDS

LIMIT_PERCENT = 1.0  # T13: "RAM growth 1% or less". Not an option: a soak over it has found a defect
FULL_MINUTES = 60.0
MIN_CHECKPOINTS = 6
ENDS = 5  # checkpoints whose median is the start, and the end (fewer in a short soak); more than a reload cycle
LONGEST_GAP_SECONDS = 60.0  # between samples; or ten times what was asked for. More: the hour was not watched
QUIET_SECONDS = 420.0  # the game prints every minute, and may wait 120 s for the streamer
# What proves a real GPU. Each is a list of what is known to be right, so that anything new or left out is no proof.
REAL_ADAPTERS = ("discrete", "integrated")  # a virtual one may be a software renderer elsewhere
RENDERERS = ("forward_plus", "mobile")
DRIVERS = ("vulkan", "d3d12", "metal")
SYSTEMS = ("Linux", "Windows", "macOS")
NO_PROCESS_MEMORY = ("Windows", "macOS")  # systems where the game cannot read what its process uses
SOFTWARE = re.compile(r"llvmpipe|lavapipe|softpipe|swiftshader|software|basic render|\bwarp\b", re.IGNORECASE)
UNNAMED = re.compile(r"\W*|.*\b(unknown|none|null|n/a)\b.*", re.IGNORECASE)
MB = perf_gate.MB
Row = dict[str, Any]


@dataclass(frozen=True)
class Quantity:
    label: str
    memory: bool  # in bytes; zero is a counter that did not count


# All must be recorded, or the soak cannot pass. "process_bytes" alone may be null, and only where the game has no way
# to read it (NO_PROCESS_MEMORY): shown as not checked.
QUANTITIES = {
    "static_bytes": Quantity("RAM, Godot's own allocations", True),
    "process_bytes": Quantity("RAM, whole process", True),
    "video_bytes": Quantity("video memory", True),
    "texture_bytes": Quantity("texture memory", True),
    "tiles": Quantity("resident tiles", False),
    "objects": Quantity("objects", False),
    "nodes": Quantity("nodes", False),
    "resources": Quantity("resources", False),
    "orphans": Quantity("orphan nodes", False),
}
# A budget's memory limits, by the row's key that holds the peak since the row before.
PEAKS = {
    "ram_mb": "static_peak_bytes",
    "video_memory_mb": "video_peak_bytes",
    "texture_memory_mb": "texture_peak_bytes",
}


@dataclass(frozen=True)
class Scene:
    """What is flown through. The defaults are the soak's fixed scene: only they can pass."""

    cells: int = 16
    cell_size: float = 128.0
    texture_pixels: int = 256
    lap_metres: float = 2400.0
    speed: float = 60.0
    load_radius: float = 256.0
    unload_radius: float = 384.0
    reload_every: int = 4


@dataclass(frozen=True)
class SoakConfig:
    minutes: float = FULL_MINUTES
    warmup_minutes: float = 5.0
    sample_seconds: float = 5.0
    resolution: tuple[int, int] = (1920, 1080)
    headless: bool = False
    scene: Scene = Scene()

    def check(self) -> None:
        for name, value, low, high in (
            ("minutes", self.minutes, 0.05, 1440.0),
            ("warmup_minutes", self.warmup_minutes, 0.0, 240.0),
            ("sample_seconds", self.sample_seconds, 0.1, 600.0),
        ):
            if not math.isfinite(value) or not low <= value <= high:
                raise AaaError("bad_request", f"{name} is {low:g} to {high:g}, not {value}.")
        if not all(64 <= side <= 16384 for side in self.resolution):
            raise AaaError("bad_request", f"resolution is 64 to 16384 pixels a side, not {self.resolution}.")

    @property
    def timeout(self) -> float:
        """Seconds for the whole run: what was asked for, a last lap, and room for a slow machine to start."""
        return 900.0 + 1.25 * 60.0 * (self.minutes + self.warmup_minutes)

    def request(self, manifest: dict[str, Any], manifest_path: Path, out: Path) -> dict[str, Any]:
        scene = self.scene
        flight = world.Flight(
            speed=scene.speed,
            distance=scene.lap_metres,
            load_radius=scene.load_radius,
            unload_radius=scene.unload_radius,
            origin_threshold=0.0,
            shift_every=0.0,
        )
        return flight.request(manifest, manifest_path, out) | {
            "warmup_seconds": self.warmup_minutes * 60.0,
            "measure_seconds": self.minutes * 60.0,
            "sample_seconds": self.sample_seconds,
            "reload_every": scene.reload_every,
        }


def read_rows(path: Path) -> list[Row]:
    """The rows a soak wrote. The last may be cut short by a crash and is then left out."""
    if not path.is_file():
        return []
    rows: list[Row] = []
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    for index, line in enumerate(lines):
        try:
            rows.append(json.loads(line))
        except ValueError:
            if index < len(lines) - 1:
                raise AaaError("bad_samples", f"{path} line {index + 1} is not JSON.") from None
    return rows


# --- judging ---------------------------------------------------------------------------------------------------------


def _percent(change: float, start: float) -> float | None:
    """None: grown from nothing, which has no percentage."""
    return change / start * 100.0 if start else (0.0 if change <= 0 else None)


def _number(value: Any) -> float | None:
    """A counter's value, or None for anything that is not one: missing, text, true, NaN, infinite, below zero."""
    if isinstance(value, bool) or not isinstance(value, int | float) or not math.isfinite(value) or value < 0:
        return None
    return float(value)


def judge_quantity(
    key: str, checkpoints: list[Row], samples: list[Row], *, may_be_missing: bool = False
) -> dict[str, Any]:
    """One quantity's line: start, end, peak, growth and trend of the measured checkpoints, and its verdict."""
    quantity = QUANTITIES[key]
    highest = key.replace("_bytes", "_peak_bytes")  # since the row before, for what the game reads every frame
    everywhere = [value for row in samples for name in (key, highest) if (value := _number(row.get(name))) is not None]
    line: dict[str, Any] = {
        "name": key,
        "label": quantity.label,
        "unit": "bytes" if quantity.memory else "",
        "start": None,
        "end": None,
        "peak": max(everywhere, default=None),
        "growth_percent": None,
        "trend_percent": None,
        "limit_percent": LIMIT_PERCENT,
        "checkpoints": len(checkpoints),
        "status": CANNOT_TELL,
        "note": "",
    }
    if may_be_missing and checkpoints and all(row.get(key) is None for row in checkpoints):
        return line | {"status": NOT_CHECKED, "note": "this system does not report it"}
    recorded = [_number(row.get(key)) for row in checkpoints]
    values = [value for value in recorded if value is not None]
    if len(values) < len(recorded):
        return line | {"note": f"{len(recorded) - len(values)} of {len(recorded)} checkpoints did not record it"}
    if quantity.memory and values and min(values) <= 0:
        return line | {"note": "the counter read zero: a headless run or a release build"}
    if len(values) < MIN_CHECKPOINTS:
        return line | {"note": f"{len(values)} checkpoints after the warm-up, {MIN_CHECKPOINTS} needed"}
    count = min(ENDS, len(values) // 2)
    start, end = statistics.median(values[:count]), statistics.median(values[-count:])
    times = [float(row["t"]) for row in checkpoints]
    slope = float(theilslopes(values, times).slope)
    growth = _percent(end - start, start)
    trend = _percent(slope * (times[-1] - times[0]), start)
    line |= {"start": start, "end": end, "growth_percent": growth, "trend_percent": trend}
    if growth is None or trend is None:
        return line | {"status": FAIL, "note": "grew from zero"}
    over = [f"{name} {value:+.2f} %" for name, value in (("growth", growth), ("trend", trend)) if value > LIMIT_PERCENT]
    return line | {"status": FAIL if over else PASS, "note": f"over the limit: {', '.join(over)}" if over else ""}


def judge_budget(path: Path, machine: Row, samples: list[Row], resolution: str) -> tuple[str, list[dict[str, Any]]]:
    """The scene budget's platform and its memory limits against the soak's peaks. The performance gate picks the
    platform and refuses a budget for another machine. Its five runs are not asked for: a run there gives one peak of
    some seconds, a soak that of an hour."""
    full = perf_gate.load_budget(path)

    def memory_only(limits: dict[str, float]) -> dict[str, float]:
        return {key: limit for key, limit in limits.items() if key in PEAKS}

    platforms = tuple(replace(row, limits=memory_only(row.limits)) for row in full.platforms)
    budget = replace(full, limits=memory_only(full.limits), platforms=platforms, passes=(), hitches=())
    peaks: dict[str, float] = {}
    for name, key in PEAKS.items():
        values = [value for row in samples if (value := _number(row.get(key))) is not None]
        if values and len(values) == len(samples) and max(values) > 0:  # else not recorded: the gate cannot tell
            peaks[name] = max(values) / MB
    record = perf_gate.Record(
        run_id="soak",
        identity={"gpu": machine["gpu"], "quality": "", "resolution": resolution},
        environment={},
        software=machine["software"],
        headless=machine["headless"],
        capped="",
        values=peaks,
        passes={},
    )
    verdict = perf_gate.judge([record], budget, None)
    if not verdict["lines"]:
        raise AaaError("bad_budget", f"{path.name} has no memory limit for a soak: {', '.join(PEAKS)}.")
    for line in verdict["lines"]:
        if line["measured"] is not None and line["headroom"] is not None:  # none: a limit for a GPU this is not
            line["status"] = PASS if line["measured"] <= line["limit"] else FAIL
            line["note"] = "" if line["status"] == PASS else "the peak is over the budget"
    return str(verdict["platform"]), verdict["lines"]


def _known(value: Any) -> bool:
    return isinstance(value, str) and UNNAMED.fullmatch(value.strip()) is None


def _is_software(machine: Row) -> bool:
    """By the adapter's type or its name: either is enough, whatever the other says."""
    return machine["adapter"] == "cpu" or SOFTWARE.search(str(machine["gpu"])) is not None


def _machine_gaps(machine: Row) -> list[str]:
    """What the machine's row leaves open. A pass is one named machine's, so what it does not say is a gap."""
    gaps = []
    if machine["headless"] is True:
        gaps.append("headless: nothing was drawn, so there is no video memory")
    elif machine["software"]:
        gaps.append(f"software renderer ({machine['gpu']}): not a real GPU's memory")
    else:
        if machine["headless"] is not False or not _known(machine["gpu"]):
            gaps.append("the game did not say which GPU drew it")
        elif machine["adapter"] not in REAL_ADAPTERS:
            gaps.append(f"no proof of a real GPU: the adapter's type is {machine['adapter']}")
        if machine["renderer"] not in RENDERERS or machine["driver"] not in DRIVERS or not _known(machine["gpu_api"]):
            drawn = f"{machine['renderer']} on {machine['driver']}, API {machine['gpu_api'] or 'unknown'}"
            gaps.append(f"no proof of a real GPU: drawn by {drawn}")
    if _system(machine) not in SYSTEMS:
        gaps.append(f"not a system this soak knows: {machine['os']}")
    unknown = [key for key in ("engine", "cpu") if not _known(machine[key])]
    if unknown:
        gaps.append(f"the game did not say its {' and '.join(unknown)}")
    return gaps


def _system(machine: Row) -> str:
    return str(machine["os"]).partition(" ")[0]


def analyse(
    rows: list[Row], config: SoakConfig, *, aborted: dict[str, Any] | None = None, budget: Path | None = None
) -> dict[str, Any]:
    """The report on a soak. ``aborted`` is the error that ended it early: it fails, with what was measured so far."""
    machine = next((row for row in rows if row["kind"] == "machine"), None)
    if machine is not None:  # what an incomplete row leaves out is unknown, never assumed
        unknown = dict.fromkeys(("cpu", "os", "engine", "renderer", "driver", "gpu_api", "adapter"), "unknown")
        machine = {"gpu": "", "headless": None, "size": [], **unknown, **machine}
        machine["software"] = _is_software(machine)
    samples = [row for row in rows if row["kind"] in ("sample", "checkpoint")]
    if machine is None or not samples:
        raise AaaError("soak_failed", "The soak wrote no samples.")
    times = [_number(row.get("t")) for row in samples]
    if any(time is None for time in times) or any(b < a for a, b in itertools.pairwise(row["t"] for row in samples)):
        raise AaaError("bad_samples", "The samples' times are missing, not numbers or out of order.")
    if aborted is None and rows[-1]["kind"] != "end":
        aborted = {"code": "soak_failed", "message": "The game ended before the soak did."}
    checkpoints = [row for row in samples if row["kind"] == "checkpoint"]
    measured = [row for row in checkpoints if row["t"] >= config.warmup_minutes * 60.0]
    minutes = (measured[-1]["t"] - measured[0]["t"]) / 60.0 if measured else 0.0

    unreadable = _system(machine) in NO_PROCESS_MEMORY
    lines = [
        judge_quantity(key, measured, samples, may_be_missing=key == "process_bytes" and unreadable)
        for key in QUANTITIES
    ]
    size = "x".join(str(side) for side in machine["size"])
    gaps = []  # what a pass would still need
    platform, budget_lines = "", list[dict[str, Any]]()
    if budget:
        try:
            platform, budget_lines = judge_budget(budget, machine, samples, size)
        except AaaError as error:  # another machine's budget, say: the soak itself is still worth its report
            gaps.append(f"the budget was not applied: {error}")
    if minutes < FULL_MINUTES:
        gaps.append(f"measured {minutes:.1f} of {FULL_MINUTES:g} minutes after the warm-up")
    longest = max((b["t"] - a["t"] for a, b in itertools.pairwise(samples)), default=0.0)
    if longest > max(LONGEST_GAP_SECONDS, 10.0 * config.sample_seconds):
        gaps.append(f"nothing was sampled for {longest:.0f} s: that time was not watched")
    gaps += _machine_gaps(machine)
    if not machine["headless"] and tuple(machine["size"]) != config.resolution:
        gaps.append(f"drawn at {size}, not the {'x'.join(map(str, config.resolution))} asked for")
    if config.scene != Scene():
        gaps.append("not the soak's fixed scene")

    statuses = [line["status"] for line in (*lines, *budget_lines)]
    status = PASS
    if aborted or FAIL in statuses:
        status = FAIL
    elif gaps or CANNOT_TELL in statuses:
        status = CANNOT_TELL
    return {
        "ok": True,
        "status": status,
        "aborted": aborted,
        "gaps": gaps,
        "machine": {key: value for key, value in machine.items() if key not in ("kind", "t")},
        "scene": asdict(config.scene),
        "warmup_minutes": config.warmup_minutes,
        "measured_minutes": round(minutes, 2),
        "samples": len(samples),
        "checkpoints": len(checkpoints),
        "checkpoints_measured": len(measured),
        "laps": samples[-1]["cycle"],
        "reloads": samples[-1]["reloads"],
        "limit_percent": LIMIT_PERCENT,
        "lines": lines,
        "budget": str(budget) if budget else None,
        "platform": platform,
        "budget_lines": budget_lines,
    }


# --- the report ------------------------------------------------------------------------------------------------------


def _value(line: dict[str, Any], key: str) -> str:
    value = line[key]
    if value is None:
        return "-"
    return f"{value / MB:,.1f} MB" if line["unit"] == "bytes" else f"{value:,.0f}"


def _change(value: float | None) -> str:
    return "-" if value is None else f"{round(value, 2) + 0.0:+.2f} %"  # + 0.0: never "-0.00"


def render_text(report: dict[str, Any]) -> str:
    machine = report["machine"]
    out = [f"SOAK: {WORDS[report['status']]}", ""]
    if report["aborted"]:
        out.append(f"ABORTED   {report['aborted']['message']}")
        out += [f"          {error}" for error in report["aborted"].get("errors", [])[:5]]
        out += [f"log       {report['aborted']['log']}"] if report["aborted"].get("log") else []
    out += [f"NOTE      {gap}" for gap in report["gaps"]]
    out += [
        f"machine   {machine['gpu'] or 'no GPU (headless)'}; {machine['cpu']}; {machine['os']}",
        f"engine    {machine['engine']}, {machine['renderer']} on {machine['driver']}, "
        f"{'x'.join(map(str, machine['size']))}",
        f"measured  {report['measured_minutes']:g} minutes after {report['warmup_minutes']:g} of warm-up, "
        f"{report['checkpoints_measured']} checkpoints, {report['samples']} samples",
        f"flown     {report['laps']} laps, the world freed and built again {report['reloads']} times",
        "",
    ]
    table: list[tuple[str, ...]] = [
        ("", f"Growth (limit {report['limit_percent']:g} %)", "start", "end", "peak", "growth", "trend", "")
    ]
    for line in report["lines"]:
        values = [_value(line, key) for key in ("start", "end", "peak")]
        changes = [_change(line[key]) for key in ("growth_percent", "trend_percent")]
        table.append((WORDS[line["status"]], line["label"], *values, *changes, line["note"]))
    out += _aligned(table)
    if report["budget_lines"]:
        name = Path(report["budget"]).name + (f", {report['platform']}" if report["platform"] else "")
        table = [("", f"Peak against {name}", "measured", "limit", "")]
        for line in report["budget_lines"]:
            measured = "-" if line["measured"] is None else f"{line['measured']:,.1f} MB"
            table.append((WORDS[line["status"]], line["label"], measured, f"{line['limit']:,.1f} MB", line["note"]))
        out += ["", *_aligned(table)]
    return "\n".join(out) + "\n"


def _aligned(table: list[tuple[str, ...]]) -> list[str]:
    """Columns: the first two and the last to the left, the numbers to the right."""
    last = len(table[0]) - 1
    widths = [max(len(row[i]) for row in table) for i in range(last)]
    return [
        "  ".join(
            [*(row[i].ljust(widths[i]) if i < 2 else row[i].rjust(widths[i]) for i in range(last)), row[last]]
        ).rstrip()
        for row in table
    ]


def plot(rows: list[Row], report: dict[str, Any], target: Path) -> Path:
    """Growth at the checkpoints, then memory and resident counts over the whole run, on one time axis."""
    samples = [row for row in rows if row["kind"] in ("sample", "checkpoint")]
    warm = report["warmup_minutes"] * 60.0
    measured = [row for row in samples if row["kind"] == "checkpoint" and row["t"] >= warm]
    starts = {line["name"]: line["start"] for line in report["lines"]}

    def series(label: str, colour: str, chosen: list[Row], read: Callable[[Row], float | None]) -> world.Line:
        points = [math.nan if (value := read(row)) is None else value for row in chosen]
        return world.Line(label, colour, [row["t"] / 60.0 for row in chosen], points)

    def growth(key: str, label: str, colour: str) -> world.Line:
        start = starts[key]
        return series(label, colour, measured, lambda row: (row[key] / start - 1.0) * 100.0 if start else None)

    def scaled(key: str, label: str, colour: str, unit: float = MB) -> world.Line:
        return series(
            label, colour, samples, lambda row: None if (value := _number(row.get(key))) is None else value / unit
        )

    limit = report["limit_percent"]
    colours = (world.BLUE, world.ORANGE, world.GREEN)
    panels = [
        world.Panel(
            "Change since the start, same place each lap (%)",
            [
                growth(key, label, colour)
                for (key, label), colour in zip(
                    (("static_bytes", "Godot RAM"), ("process_bytes", "process RAM"), ("video_bytes", "video memory")),
                    colours,
                    strict=True,
                )
            ],
            f"limit, {limit:g} %",
            limit,
        ),
        world.Panel(
            "RAM (MB)",
            [scaled("static_bytes", "Godot", world.BLUE), scaled("process_bytes", "process", world.ORANGE)],
        ),
        world.Panel(
            "Video memory (MB)",
            [scaled("video_bytes", "all", world.BLUE), scaled("texture_bytes", "textures", world.ORANGE)],
        ),
        world.Panel("Resident tiles", [scaled("tiles", "tiles", world.BLUE, 1.0)]),
        world.Panel(
            "Resident objects (thousands)",
            [
                scaled(key, key, colour, 1000.0)
                for key, colour in zip(("objects", "nodes", "resources"), colours, strict=True)
            ],
        ),
    ]
    where = report["machine"]["gpu"] or "headless"
    title = f"Memory soak: {WORDS[report['status']]}, {report['measured_minutes']:g} minutes measured, {where}"
    return world.draw_panels(title, panels, target, unit="min", mark_at=("warm-up ends", report["warmup_minutes"]))
