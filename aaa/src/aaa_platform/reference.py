"""Path-traced lighting reference: measure how far the game's lighting is from ground truth.

The game renders a view in clay mode (every surface the same grey, addons/aaa_render/clay_override.gd) and
Blender Cycles path-traces the same geometry, sun, sky and camera (blender_scripts/reference_render.py). With
the materials taken away, what is left between the two frames is the lighting: missing bounce light, light
leaks, over-bright ambient, wrong sun-to-sky balance.

``lighting_gap`` compares the two frames region by region in stops (log2 of the luminance ratio) after
matching their median brightness, so a global exposure difference does not count, only where light is
distributed differently. Both frames are tonemapped (AgX in both engines), so the stops are display stops,
which is close to scene stops in the mid-tones and compresses highlights.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import TYPE_CHECKING, Any

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from aaa_platform.errors import AaaError

if TYPE_CHECKING:
    from aaa_platform.blender import Blender
    from aaa_platform.godot import Godot

BLENDER_SCRIPT = Path(__file__).resolve().parent / "blender_scripts" / "reference_render.py"
DEFAULT_GRID = (6, 8)  # rows, columns
LUMA = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
FLOOR = 1e-3  # linear luminance below which a pixel counts as black (keeps log2 finite)


def to_linear(image: Image.Image, size: tuple[int, int]) -> np.ndarray:
    """sRGB pixels to linear RGB floats, resized to size (width, height)."""
    pixels = np.asarray(image.convert("RGB").resize(size, Image.Resampling.BILINEAR), dtype=np.float32) / 255.0
    return np.where(pixels <= 0.04045, pixels / 12.92, ((pixels + 0.055) / 1.055) ** 2.4)


def lighting_gap(
    game: Path,
    reference: Path,
    out: Path | None = None,
    grid: tuple[int, int] = DEFAULT_GRID,
    caption: str = "",
) -> dict[str, Any]:
    """Region-by-region brightness difference of the game's frame against the reference, in stops.

    Positive cells are brighter in the game than in the reference. Writes ``side_by_side.png`` and
    ``gap.png`` (the game frame with each cell tinted red where too bright, blue where too dark, and labelled)
    and ``gap.json`` into ``out`` when given.
    """
    for path in (game, reference):
        if not path.is_file():
            raise AaaError("missing_image", f"No image at {path}.")
    rows, cols = grid
    if rows < 1 or cols < 1:
        raise AaaError("bad_grid", f"The grid needs at least one row and column, got {rows}x{cols}.")
    with Image.open(reference) as image:
        size = image.size
        reference_rgb = to_linear(image, size)
    with Image.open(game) as image:
        game_rgb = to_linear(image, size)
    game_luma = game_rgb @ LUMA
    reference_luma = reference_rgb @ LUMA
    game_median = float(np.median(game_luma))
    reference_median = float(np.median(reference_luma))
    if game_median < FLOOR or reference_median < FLOOR:
        raise AaaError("black_frame", "One of the frames is black; there is no lighting to compare.")
    scale = reference_median / game_median
    stops = np.log2((game_luma * scale + FLOOR) / (reference_luma + FLOOR))

    height, width = stops.shape
    cells: list[list[float]] = []
    for row in range(rows):
        y0, y1 = row * height // rows, (row + 1) * height // rows
        cells.append(
            [
                round(float(stops[y0:y1, col * width // cols : (col + 1) * width // cols].mean()), 2)
                for col in range(cols)
            ]
        )
    flat = sorted(
        ((value, row, col) for row, line in enumerate(cells) for col, value in enumerate(line)),
        key=lambda item: -abs(item[0]),
    )
    worst = [
        {"row": row, "col": col, "stops": value, "game": "brighter" if value > 0 else "darker"}
        for value, row, col in flat[:5]
    ]

    def tint(rgb: np.ndarray) -> list[float]:
        mean = rgb.reshape(-1, 3).mean(axis=0)
        return [round(float(v), 3) for v in mean / max(float(mean.mean()), FLOOR)]

    report: dict[str, Any] = {
        "ok": True,
        "game": str(game),
        "reference": str(reference),
        "size": list(size),
        "grid": [rows, cols],
        # How much brighter the game's frame is overall (light units and exposure differ between engines).
        "exposure_ratio": round(game_median / reference_median, 3),
        "mean_abs_stops": round(float(np.abs(stops).mean()), 3),
        "cells": cells,
        "worst": worst,
        "tint": {"game": tint(game_rgb), "reference": tint(reference_rgb)},
    }
    if out is not None:
        out.mkdir(parents=True, exist_ok=True)
        report["side_by_side"] = str(_side_by_side(game, reference, size, out / "side_by_side.png"))
        report["heatmap"] = str(_heatmap(game, size, cells, out / "gap.png"))
        report["evidence"] = str(_evidence(game, reference, size, report, caption, out / "evidence.png"))
        (out / "gap.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    return report


LABEL_HEIGHT = 28


def _font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    return ImageFont.load_default(size=size)


def _label(canvas: Image.Image, text: str, at: tuple[int, int]) -> None:
    draw = ImageDraw.Draw(canvas)
    font = _font(18)
    draw.rectangle(
        (at[0], at[1], at[0] + int(draw.textlength(text, font=font)) + 16, at[1] + LABEL_HEIGHT), fill="black"
    )
    draw.text((at[0] + 8, at[1] + 4), text, fill="white", font=font)


def _side_by_side(game: Path, reference: Path, size: tuple[int, int], target: Path) -> Path:
    canvas = Image.new("RGB", (size[0] * 2, size[1]))
    with Image.open(game) as left, Image.open(reference) as right:
        canvas.paste(left.convert("RGB").resize(size), (0, 0))
        canvas.paste(right.convert("RGB").resize(size), (size[0], 0))
    _label(canvas, "Game (clay)", (0, 0))
    _label(canvas, "Path-traced reference (Blender Cycles)", (size[0], 0))
    canvas.save(target)
    return target


def _edges(path: Path, size: tuple[int, int]) -> np.ndarray:
    with Image.open(path) as image:
        luma = np.asarray(image.convert("L").resize(size), dtype=np.float32)
    gy, gx = np.gradient(luma)
    magnitude = np.hypot(gx, gy)
    edges: np.ndarray = np.clip(magnitude / max(float(np.percentile(magnitude, 99)), 1e-6), 0.0, 1.0)
    return edges


def _overlay(game: Path, reference: Path, size: tuple[int, int]) -> Image.Image:
    """Edges of the game frame in red and the reference's in cyan: where they coincide the lines turn white, so
    matching framing (same camera) is visible at a glance."""
    game_edges, reference_edges = _edges(game, size), _edges(reference, size)
    rgb = np.stack([game_edges, reference_edges, reference_edges], axis=-1)
    return Image.fromarray((rgb * 255).astype(np.uint8))


def _evidence(
    game: Path, reference: Path, size: tuple[int, int], report: dict[str, Any], caption: str, target: Path
) -> Path:
    """One sheet that reads on its own: both frames labelled, an edge overlay proving the camera matches, the gap
    per region in stops, and the summary numbers."""
    footer = 64
    canvas = Image.new("RGB", (size[0] * 2, size[1] * 2 + footer), "black")
    with Image.open(game) as left, Image.open(reference) as right:
        canvas.paste(left.convert("RGB").resize(size), (0, 0))
        canvas.paste(right.convert("RGB").resize(size), (size[0], 0))
    canvas.paste(_overlay(game, reference, size), (0, size[1]))
    with Image.open(_heatmap(game, size, report["cells"], target.with_name("gap.png"))) as heat:
        canvas.paste(heat.convert("RGB"), (size[0], size[1]))
    _label(canvas, "Game (clay)", (0, 0))
    _label(canvas, "Path-traced reference (Blender Cycles)", (size[0], 0))
    _label(canvas, "Framing: game edges red, reference cyan, white where they match", (0, size[1]))
    _label(canvas, "Gap per region in stops (+ game brighter, - darker)", (size[0], size[1]))
    ratio = report["exposure_ratio"]
    overall = abs(float(np.log2(ratio)))
    direction = "brighter" if ratio > 1 else "darker"
    summary = (
        f"Mean gap {report['mean_abs_stops']:.2f} stops per region after matching overall brightness. "
        f"Overall the game frame is {overall:.1f} stops {direction} than the reference at its own exposure."
    )
    draw = ImageDraw.Draw(canvas)
    draw.text((10, size[1] * 2 + 8), summary, fill="white", font=_font(18))
    if caption:
        draw.text((10, size[1] * 2 + 36), caption, fill=(200, 200, 200), font=_font(16))
    canvas.save(target)
    return target


def _heatmap(game: Path, size: tuple[int, int], cells: list[list[float]], target: Path) -> Path:
    with Image.open(game) as image:
        base = image.convert("RGB").resize(size)
    overlay = Image.new("RGBA", size, (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    rows, cols = len(cells), len(cells[0])
    for row, line in enumerate(cells):
        for col, value in enumerate(line):
            left, right = col * size[0] // cols, (col + 1) * size[0] // cols
            box = (left, row * size[1] // rows, right, (row + 1) * size[1] // rows)
            strength = int(min(abs(value), 3.0) / 3.0 * 150)
            colour = (230, 40, 30, strength) if value > 0 else (30, 90, 230, strength)
            draw.rectangle(box, fill=colour, outline=(255, 255, 255, 60))
            draw.text((box[0] + 4, box[1] + 3), f"{value:+.1f}", fill=(255, 255, 255, 230))
    Image.alpha_composite(base.convert("RGBA"), overlay).convert("RGB").save(target)
    return target


def tagged(lines: list[str], tag: str) -> dict[str, Any]:
    """The JSON payload of the first ``<tag> {...}`` line (e.g. ``BUILD EXPORT``)."""
    for line in lines:
        if line.startswith(tag + " "):
            payload: dict[str, Any] = json.loads(line[len(tag) + 1 :])
            return payload
    raise AaaError("no_result", f"No {tag} line in the output.", lines=lines[-10:])


class LightingReference:
    """The whole comparison for one view: export the scene, path-trace it, render the game's clay frame of the
    same view and measure the gap. The game and Blender are passed in, so tests can stand in for them."""

    def __init__(self, godot: Godot, blender: Blender, project: Path) -> None:
        self.godot = godot
        self.blender = blender
        self.project = project

    def run(
        self,
        scene: str,
        view: str,
        out: Path,
        size: tuple[int, int] = (640, 360),
        samples: int = 64,
        grid: tuple[int, int] = DEFAULT_GRID,
    ) -> dict[str, Any]:
        out.mkdir(parents=True, exist_ok=True)
        exported = self.godot.run_tool("scene_export", [scene, str(out / "export")])
        export = tagged(exported["lines"], "BUILD EXPORT")
        if not export.get("ok"):
            raise AaaError("export_failed", f"Exporting {scene} failed.", report=export, errors=exported["errors"])
        if view not in export["views"]:
            raise AaaError("unknown_view", f"{scene} has no view {view!r}.", views=export["views"])

        reference_png = out / "reference.png"
        args = [str(out / "export"), view, str(reference_png), str(size[0]), str(size[1]), str(samples)]
        rendered = tagged(self.blender.run_script(BLENDER_SCRIPT, args)["lines"], "REFERENCE")

        built = self.godot.run_tool("clay_scene", [scene])
        clay = tagged(built["lines"], "BUILD CLAY")
        if not clay.get("ok"):
            raise AaaError("clay_failed", f"Saving the clay variant of {scene} failed.", errors=built["errors"])
        clay_file = self.project / clay["scene"].removeprefix("res://")
        try:
            run = self.godot.playtest(
                shots=True, route=None, perf_seconds=0, smoke_seconds=0, scene=clay["scene"], resolution=size
            )
        finally:
            clay_file.unlink(missing_ok=True)
        game_png = Path(run["artifacts"]) / "shots" / f"{view}.png"
        renderer = run.get("run", {}).get("renderer", "unknown renderer")
        caption = f"{scene}, {view}. Game: {renderer}, the scene's own lightmap. Cycles: {samples} samples."
        gap = lighting_gap(game_png, reference_png, out, grid, caption)
        return {
            **gap,
            "scene": scene,
            "view": view,
            "samples": samples,
            "run_id": run.get("run_id"),
            "reference_seconds": rendered.get("seconds"),
            "warnings": rendered.get("warnings", []),
            "out": str(out),
        }
