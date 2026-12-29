"""Automated exploratory QA bot support (T12, ``aaa explore``): argument validation, coverage map rendering
with marked faults, and report summarisation. No Godot here."""

from __future__ import annotations

import math
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw, ImageFont

from aaa_platform.errors import AaaError

BOT_CPU_LIMIT_MS = 0.5
FAULT_KINDS = ("fall_out_of_world", "hole", "stuck", "error")
FAULT_COLORS: dict[str, tuple[int, int, int]] = {
    "fall_out_of_world": (229, 57, 53),
    "hole": (251, 140, 0),
    "stuck": (216, 27, 96),
    "error": (253, 216, 53),
}
FAULT_LABELS: dict[str, str] = {
    "fall_out_of_world": "Fall",
    "hole": "Hole",
    "stuck": "Stuck",
    "error": "Error",
}
FAULT_PREFIX: dict[str, str] = {
    "fall_out_of_world": "F",
    "hole": "H",
    "stuck": "S",
    "error": "E",
}

BG_COLOR = (22, 25, 31)
PANEL_COLOR = (30, 34, 42)
GRID_COLOR = (42, 47, 58)
VISITED_COLOR = (46, 143, 122)
HAZARD_COLOR = (140, 61, 36)
TRAIL_COLOR = (191, 239, 255)
TEXT_COLOR = (232, 236, 242)
MUTED_TEXT = (156, 164, 178)

HEADER_PX = 56
FOOTER_PX = 48
PAD_X = 24
PAD_Y = 20


def check_args(minutes: float, cell_size: float = 1.5, fall_depth: float = 6.0) -> None:
    """Validates explore arguments before Godot starts."""
    if not math.isfinite(minutes) or not (0.0 < minutes <= 240.0):
        raise AaaError("bad_request", f"minutes must be above 0 and at most 240, not {minutes}.")
    if not math.isfinite(cell_size) or not (0.5 <= cell_size <= 10.0):
        raise AaaError("bad_request", f"cell_size must be 0.5 to 10.0 metres, not {cell_size}.")
    if not math.isfinite(fall_depth) or not (1.0 <= fall_depth <= 200.0):
        raise AaaError("bad_request", f"fall_depth must be 1.0 to 200.0 metres, not {fall_depth}.")


def map_layout(coverage: dict[str, Any]) -> dict[str, Any]:
    """Computes the pixel canvas geometry for ``coverage`` so rendering and tests share one transform."""
    bounds = coverage.get("bounds") or [0, 0, 0, 0]
    min_cx = int(bounds[0]) - 2
    max_cx = int(bounds[1]) + 2
    min_cz = int(bounds[2]) - 2
    max_cz = int(bounds[3]) + 2
    span_x = max(1, max_cx - min_cx + 1)
    span_z = max(1, max_cz - min_cz + 1)
    px_per_cell = max(10, min(32, 560 // max(span_x, span_z)))
    map_w = span_x * px_per_cell
    map_h = span_z * px_per_cell
    width = max(560, map_w + PAD_X * 2)
    height = HEADER_PX + map_h + PAD_Y * 2 + FOOTER_PX
    origin_x = (width - map_w) // 2
    origin_y = HEADER_PX + PAD_Y
    return {
        "min_cx": min_cx,
        "max_cx": max_cx,
        "min_cz": min_cz,
        "max_cz": max_cz,
        "span_x": span_x,
        "span_z": span_z,
        "px_per_cell": px_per_cell,
        "origin_x": origin_x,
        "origin_y": origin_y,
        "map_w": map_w,
        "map_h": map_h,
        "width": width,
        "height": height,
    }


def world_to_pixel(
    wx: float,
    wz: float,
    world_origin: tuple[float, float],
    cell_size: float,
    layout: dict[str, Any],
) -> tuple[int, int]:
    """Maps world (x, z) metres to pixel coordinates on the coverage map."""
    ox, oz = world_origin
    px_per_cell = int(layout["px_per_cell"])
    gx = (wx - ox) / cell_size - float(layout["min_cx"]) + 0.5
    gz = (wz - oz) / cell_size - float(layout["min_cz"]) + 0.5
    return (
        int(layout["origin_x"]) + round(gx * px_per_cell),
        int(layout["origin_y"]) + round(gz * px_per_cell),
    )


def render_coverage_map(
    explore_report: dict[str, Any],
    out_path: Path,
    *,
    title: str = "Exploration coverage map",
) -> Path:
    """Renders a top-down PNG coverage map with visited cells, bot trail, spawn point, and marked faults."""
    coverage: dict[str, Any] = explore_report.get("coverage") or {}
    raw_origin = coverage.get("origin") or [0.0, 0.0]
    world_origin = (float(raw_origin[0]), float(raw_origin[1]))
    cell_size = max(float(coverage.get("cell_size", 1.5)), 0.1)
    layout = map_layout(coverage)

    img = Image.new("RGB", (int(layout["width"]), int(layout["height"])), BG_COLOR)
    draw = ImageDraw.Draw(img)
    font = ImageFont.load_default()

    # Header and footer panels.
    draw.rectangle([0, 0, int(layout["width"]), HEADER_PX], fill=PANEL_COLOR)
    draw.rectangle(
        [0, int(layout["height"]) - FOOTER_PX, int(layout["width"]), int(layout["height"])],
        fill=PANEL_COLOR,
    )

    visited_count = int(coverage.get("visited_count", len(coverage.get("visited_cells", []))))
    area = float(coverage.get("covered_area_m2", visited_count * cell_size * cell_size))
    faults: list[dict[str, Any]] = list(explore_report.get("faults") or [])
    game_s = float(explore_report.get("game_seconds", 0.0))
    cpu_ms = float(explore_report.get("cpu_ms", 0.0))
    draw.text((14, 10), title, fill=TEXT_COLOR, font=font)
    stats_line = (
        f"visited {visited_count} cells ({area:.1f} m^2)  |  faults {len(faults)}  |  "
        f"game {game_s:.1f} s  |  bot p95 {cpu_ms:.3f} ms/frame"
    )
    draw.text((14, 30), stats_line, fill=MUTED_TEXT, font=font)

    # Background grid.
    ox = int(layout["origin_x"])
    oy = int(layout["origin_y"])
    step = int(layout["px_per_cell"])
    for i in range(int(layout["span_x"]) + 1):
        x = ox + i * step
        draw.line([(x, oy), (x, oy + int(layout["map_h"]))], fill=GRID_COLOR, width=1)
    for j in range(int(layout["span_z"]) + 1):
        y = oy + j * step
        draw.line([(ox, y), (ox + int(layout["map_w"]), y)], fill=GRID_COLOR, width=1)

    min_cx = int(layout["min_cx"])
    min_cz = int(layout["min_cz"])

    # Visited and hazard cells.
    for cx, cz in coverage.get("visited_cells", []):
        x0 = ox + (int(cx) - min_cx) * step + 1
        y0 = oy + (int(cz) - min_cz) * step + 1
        draw.rectangle([x0, y0, x0 + step - 2, y0 + step - 2], fill=VISITED_COLOR)
    for cx, cz in coverage.get("hazard_cells", []):
        x0 = ox + (int(cx) - min_cx) * step + 1
        y0 = oy + (int(cz) - min_cz) * step + 1
        draw.rectangle([x0, y0, x0 + step - 2, y0 + step - 2], fill=HAZARD_COLOR)

    # Trail polyline.
    trail_pts = [
        world_to_pixel(float(pt[0]), float(pt[1]), world_origin, cell_size, layout)
        for pt in coverage.get("trail", [])
        if len(pt) >= 2
    ]
    if len(trail_pts) >= 2:
        draw.line(trail_pts, fill=TRAIL_COLOR, width=2)
    elif len(trail_pts) == 1:
        tx, ty = trail_pts[0]
        draw.ellipse([tx - 2, ty - 2, tx + 2, ty + 2], fill=TRAIL_COLOR)

    # Spawn diamond at world_origin.
    sx, sy = world_to_pixel(world_origin[0], world_origin[1], world_origin, cell_size, layout)
    draw.polygon([(sx, sy - 6), (sx + 6, sy), (sx, sy + 6), (sx - 6, sy)], fill=(255, 255, 255), outline=(0, 0, 0))

    # Color-coded fault markers with short labels.
    kind_seq: dict[str, int] = {}
    for fault in faults:
        kind = str(fault.get("kind", "error"))
        pos = fault.get("fault_position") or fault.get("position") or [world_origin[0], 0.0, world_origin[1]]
        fx, fy = world_to_pixel(float(pos[0]), float(pos[2]), world_origin, cell_size, layout)
        color = FAULT_COLORS.get(kind, (255, 80, 80))
        kind_seq[kind] = kind_seq.get(kind, 0) + 1
        tag = f"{FAULT_PREFIX.get(kind, '?')}{kind_seq[kind]}"
        draw.ellipse([fx - 6, fy - 6, fx + 6, fy + 6], fill=color, outline=(12, 12, 16), width=2)
        draw.text((fx + 8, fy - 6), tag, fill=TEXT_COLOR, font=font)

    # Footer legend.
    ly = int(layout["height"]) - FOOTER_PX + 16
    lx = 14
    legend_items: list[tuple[tuple[int, int, int], str]] = [
        (VISITED_COLOR, "Visited"),
        (HAZARD_COLOR, "Hazard"),
        *((FAULT_COLORS[k], FAULT_LABELS[k]) for k in FAULT_KINDS),
    ]
    for swatch, label in legend_items:
        draw.rectangle([lx, ly, lx + 12, ly + 12], fill=swatch, outline=(12, 12, 16))
        draw.text((lx + 16, ly), label, fill=TEXT_COLOR, font=font)
        lx += 16 + len(label) * 7 + 16

    out_path.parent.mkdir(parents=True, exist_ok=True)
    img.save(out_path)
    return out_path


def summarize(
    run_report: dict[str, Any],
    explore_data: dict[str, Any],
    *,
    scene: str | None,
    minutes: float,
    coverage_map: Path,
    explore_json: Path,
) -> dict[str, Any]:
    """Assembles the public JSON report for ``aaa explore``."""
    faults = list(explore_data.get("faults") or [])
    cov = explore_data.get("coverage") or {}
    passed = not faults and run_report.get("status") == "pass" and explore_data.get("ok") is not False
    return {
        "ok": True,
        "status": "pass" if passed else "fail",
        "scene": scene or (run_report.get("run") or {}).get("scene", ""),
        "seed": int(explore_data.get("seed", 0)),
        "minutes_limit": minutes,
        "game_seconds": float(explore_data.get("game_seconds", 0.0)),
        "stop_reason": str(explore_data.get("stop_reason", "")),
        "fault_count": len(faults),
        "faults_by_kind": dict(explore_data.get("faults_by_kind") or {}),
        "faults": faults,
        "left_area": int(explore_data.get("left_area", 0)),
        "left_area_sides": dict(explore_data.get("left_area_sides") or {}),
        "coverage": {
            "visited_count": int(cov.get("visited_count", 0)),
            "hazard_count": int(cov.get("hazard_count", 0)),
            "left_area": int(cov.get("left_area", explore_data.get("left_area", 0))),
            "covered_area_m2": float(cov.get("covered_area_m2", 0.0)),
            "cell_size": float(cov.get("cell_size", 1.5)),
            "bounds": list(cov.get("bounds") or [0, 0, 0, 0]),
        },
        "coverage_map": str(coverage_map),
        "explore_json": str(explore_json),
        "cpu_ms": float(explore_data.get("cpu_ms", 0.0)),
        "cpu_ms_stats": dict(explore_data.get("cpu_ms_stats") or {}),
        "memory_bytes": int(explore_data.get("memory_bytes", 0)),
        "artifacts": str(run_report.get("artifacts", "")),
        "run": run_report.get("run", {}),
    }
