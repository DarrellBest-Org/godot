"""The performance gate's picture: each budget limit as a bar of how much of it is used, and each comparison with the
baseline as its change with the interval it is sure of. The numbers behind it are in report.txt beside it."""

from __future__ import annotations

from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw, ImageFont

SCALE = 2  # drawn at twice the size, so text and thin lines stay sharp
WIDTH, MARGIN, ROW, BAR = 1180, 28, 30, 14
LABEL, STATUS, VALUE = 300, 110, 200  # column widths; the plot takes the rest
SURFACE, INK, SECOND, GRID, TRACK = "#ffffff", "#191919", "#666666", "#dedede", "#f2f2f2"
COLOURS = {"pass": "#0aac23", "fail": "#dc3c3d", "cannot_tell": "#e8a30c", "not_checked": "#b5b5b5"}
WORDS = {"pass": "PASS", "fail": "FAIL", "cannot_tell": "CANNOT TELL", "not_checked": "not checked"}
BUDGET_TOP = 150.0  # percent of the limit where the budget axis ends


class _Canvas:
    """Draws in layout pixels."""

    def __init__(self, height: int) -> None:
        self.image = Image.new("RGB", (WIDTH * SCALE, height * SCALE), SURFACE)
        self.pen = ImageDraw.Draw(self.image)

    def text(self, x: float, y: float, text: str, size: int = 13, fill: str = INK, anchor: str = "lm") -> None:
        self.pen.text((x * SCALE, y * SCALE), text, fill, ImageFont.load_default(size * SCALE), anchor)

    def line(self, x0: float, y0: float, x1: float, y1: float, fill: str, width: float = 1.0) -> None:
        self.pen.line([v * SCALE for v in (x0, y0, x1, y1)], fill, round(width * SCALE))

    def dashed(self, x: float, y0: float, y1: float, fill: str) -> None:
        while y0 < y1:
            self.line(x, y0, x, min(y0 + 6, y1), fill, 1.5)
            y0 += 10

    def box(self, x0: float, y0: float, x1: float, y1: float, fill: str, radius: float = 0.0) -> None:
        if x1 > x0:
            corners = (False, True, True, False)
            box = [v * SCALE for v in (x0, y0, x1, y1)]
            self.pen.rounded_rectangle(box, min(radius, (x1 - x0) / 2) * SCALE, fill, corners=corners)

    def dot(self, x: float, y: float, fill: str) -> None:
        for radius, colour in ((7, SURFACE), (5, fill)):
            self.pen.ellipse([v * SCALE for v in (x - radius, y - radius, x + radius, y + radius)], colour)


def _number(value: float | None) -> str:
    if value is None:
        return "-"
    if abs(value) >= 1000 or value == int(value):
        return f"{value:,.0f}"
    return f"{value:.{4 if abs(value) >= 1 else 2}g}"


def _fit(text: str, width: int, size: int = 13) -> str:
    font = ImageFont.load_default(size)
    while font.getlength(text) > width and len(text) > 4:
        text = text[:-4] + "..."
    return text


def _step(reach: float) -> float:
    return next(step for step in (1.0, 2.0, 5.0, 10.0, 20.0, 50.0, 100.0) if reach / step <= 5 or step == 100.0)


def draw(report: dict[str, Any], path: Path) -> None:
    budget = [line for line in report["lines"] if line["kind"] == "budget"]
    baseline = [line for line in report["lines"] if line["kind"] == "baseline"]
    panels = [rows for rows in (budget, baseline) if rows]
    canvas = _Canvas(76 + sum(96 + ROW * len(rows) for rows in panels) + 8)
    setup = report["setup"]
    word = WORDS[report["status"]]
    canvas.box(MARGIN, 18, MARGIN + 14, 38, COLOURS[report["status"]])
    canvas.text(MARGIN + 24, 28, f"Performance gate: {word}", 20)
    where = f"{setup['scene']}, {setup['quality']}, {setup['resolution']}, {len(report['runs'])} runs on {setup['gpu']}"
    if report["software_renderer"]:
        where += " (software renderer: not GPU speed)"
    canvas.text(MARGIN, 56, _fit(where, WIDTH - 2 * MARGIN), 13, SECOND)
    top = 84.0
    if budget:
        _budget(canvas, budget, top)
        top += 96 + ROW * len(budget)
    if baseline:
        _baseline(canvas, baseline, top)
    path.parent.mkdir(parents=True, exist_ok=True)
    canvas.image.save(path)


LEFT = MARGIN + STATUS + LABEL
RIGHT = WIDTH - MARGIN - VALUE


def _row(canvas: _Canvas, line: dict[str, Any], y: float, value: str) -> None:
    grey = line["status"] == "not_checked"
    canvas.box(MARGIN, y - 5, MARGIN + 10, y + 5, COLOURS[line["status"]])
    canvas.text(MARGIN + 16, y, WORDS[line["status"]], 12, SECOND if grey else INK)
    canvas.text(MARGIN + STATUS, y, _fit(line["label"], LABEL - 12), 13, SECOND if grey else INK)
    canvas.text(WIDTH - MARGIN, y, value, 12, SECOND if grey else INK, "rm")


def _budget(canvas: _Canvas, lines: list[dict[str, Any]], top: float) -> None:
    canvas.text(MARGIN, top + 8, "Budget: how much of each limit is used", 15)
    canvas.text(WIDTH - MARGIN, top + 34, "measured / limit", 12, SECOND, "rm")
    first, last = top + 48, top + 48 + ROW * len(lines)

    def at(percent: float) -> float:
        return LEFT + (RIGHT - LEFT) * min(max(percent, 0.0), BUDGET_TOP) / BUDGET_TOP

    for tick in (0, 50, 100, 150):
        canvas.line(at(tick), first, at(tick), last, GRID)
        canvas.text(at(tick), top + 34, "limit 100 %" if tick == 100 else f"{tick} %", 12, SECOND, "mm")
    for index, line in enumerate(lines):
        y = first + ROW * (index + 0.5)
        unit = f" {line['unit']}" if line["unit"] else ""
        # What was measured where the limit does not apply is not set against it here: report.txt has it, and why.
        measured = None if line["status"] == "not_checked" else line["measured"]
        _row(canvas, line, y, f"{_number(measured)} / {_number(line['limit'])}{unit}")
        if measured is None:
            continue
        used = _share(line, "measured")
        canvas.box(at(0), y - BAR / 2, at(used), y + BAR / 2, COLOURS[line["status"]], 4)
        if used > BUDGET_TOP:
            canvas.text(at(BUDGET_TOP) - 6, y, f"{used:,.0f} %  >", 12, SURFACE, "rm")
        elif line["low"] is not None and line["high"] != line["low"]:
            _whisker(canvas, at(_share(line, "low")), at(_share(line, "high")), y)
    canvas.dashed(at(100), first, last, INK)


def _share(line: dict[str, Any], key: str) -> float:
    """Percent of the limit; anything above a limit of zero is off the axis."""
    if not line["limit"]:
        return 0.0 if not line[key] else 10 * BUDGET_TOP
    return float(line[key] / line["limit"] * 100.0)


def _whisker(canvas: _Canvas, x0: float, x1: float, y: float) -> None:
    canvas.line(x0, y, x1, y, INK, 1.5)
    for x in (x0, x1):
        canvas.line(x, y - 4, x, y + 4, INK, 1.5)


def _baseline(canvas: _Canvas, lines: list[dict[str, Any]], top: float) -> None:
    canvas.text(MARGIN, top + 8, "Against the baseline: change, and the range it is sure of", 15)
    canvas.text(WIDTH - MARGIN, top + 34, "baseline to measured", 12, SECOND, "rm")
    first, last = top + 48, top + 48 + ROW * len(lines)
    shown = [line for line in lines if line["status"] != "not_checked" and line.get("change_percent") is not None]
    ends = [line[key] for line in shown for key in ("change_percent", "change_low_percent", "change_high_percent")]
    reach = min(max([12.0, *(abs(end) * 1.1 for end in ends if end is not None)]), 60.0)

    def at(percent: float) -> float:
        middle = (LEFT + RIGHT) / 2
        return middle + (RIGHT - LEFT) / 2 * min(max(percent, -reach), reach) / reach

    step = _step(reach)
    tick = -step * (reach // step)
    while tick <= reach:
        canvas.line(at(tick), first, at(tick), last, SECOND if tick == 0 else GRID)
        canvas.text(at(tick), top + 34, "no change" if tick == 0 else f"{tick:+.0f} %", 12, SECOND, "mm")
        tick += step
    for index, line in enumerate(lines):
        y = first + ROW * (index + 0.5)
        unit = f" {line['unit']}" if line["unit"] else ""
        compared = line in shown
        _row(canvas, line, y, f"{_number(line['baseline'])} to {_number(line['measured'])}{unit}" if compared else "-")
        if not compared:
            continue
        limit = (line["limit"] / line["baseline"] - 1.0) * 100.0
        if limit <= reach:
            canvas.line(at(limit), y - ROW / 2 + 3, at(limit), y + ROW / 2 - 3, SECOND, 1.5)
        low, high, change = line["change_low_percent"], line["change_high_percent"], line["change_percent"]
        _whisker(canvas, at(-reach if low is None else low), at(reach if high is None else high), y)
        canvas.dot(at(change), y, COLOURS[line["status"]])
        if abs(change) > reach:
            canvas.text(at(change) - 12, y - 9, f"{change:+,.0f} %", 12, INK, "rm")
    canvas.text(
        LEFT,
        last + 14,
        "The short line in a row is its tolerance (off the scale if missing): a sure change past it fails.",
        12,
        SECOND,
    )
