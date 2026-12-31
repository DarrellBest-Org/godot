"""Path-traced lighting reference: measure how far the game's lighting is from ground truth.

The game renders a view in clay mode (every surface the same grey, addons/aaa_render/clay_override.gd) and
Blender Cycles path-traces the same geometry, sun, sky and camera (blender_scripts/reference_render.py). With
the materials taken away, what is left between the two frames is the lighting: missing bounce light, light
leaks, over-bright ambient, wrong sun-to-sky balance.

``lighting_gap`` compares the two frames region by region in stops (log2 of the luminance ratio) after
matching their median brightness, so a global exposure difference does not count, only where light is
distributed differently. Both frames are tonemapped (AgX in both engines), so the stops are display stops,
which is close to scene stops in the mid-tones and compresses highlights.

Matching the medians also hides a frame that is too dark or too bright everywhere. When both exposures are
known, the report therefore adds the same grid at equal exposure, and ``acceptance`` holds that grid against
the 0.5 stop limit of baked light (docs/features/R2-baked-global-illumination.md).
"""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import TYPE_CHECKING, Any, NamedTuple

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
WHITE = 0.995  # linear luminance above which a pixel counts as clipped (sRGB 255)
REGION_LIMIT_STOPS = 0.5  # R2: every region within this of Cycles at equal exposure
MAX_OUT_OF_RANGE = 0.5  # a region with a larger share of black or clipped pixels than this cannot be measured
Exposures = tuple[float | None, float | None]


def to_linear(image: Image.Image, size: tuple[int, int]) -> np.ndarray:
    """sRGB pixels to linear RGB floats, resized to size (width, height)."""
    pixels = np.asarray(image.convert("RGB").resize(size, Image.Resampling.BILINEAR), dtype=np.float32) / 255.0
    return np.where(pixels <= 0.04045, pixels / 12.92, ((pixels + 0.055) / 1.055) ** 2.4)


def _region_means(stops: np.ndarray, grid: tuple[int, int]) -> np.ndarray:
    """Mean of each grid cell, as a rows by columns array."""
    rows, cols = grid
    height, width = stops.shape
    return np.array(
        [
            [
                stops[
                    row * height // rows : (row + 1) * height // rows, col * width // cols : (col + 1) * width // cols
                ].mean()
                for col in range(cols)
            ]
            for row in range(rows)
        ],
        dtype=np.float64,
    )


def _calibration(exposures: Exposures | None) -> tuple[tuple[float, float] | None, str]:
    """The (game, reference) exposures when both are usable multipliers, else None and what is wrong with them."""
    if exposures is None:
        return None, "The exposures of the two frames were not given."
    usable: list[float] = []
    for name, value in zip(("game", "reference"), exposures, strict=True):
        if isinstance(value, bool) or not isinstance(value, int | float) or not (math.isfinite(value) and value > 0):
            return None, f"The {name} exposure must be a finite number above 0, got {value!r}."
        usable.append(float(value))
    return (usable[0], usable[1]), ""


class RegionStops(NamedTuple):
    """Rows by columns arrays, one value per region, with both frames at the same exposure."""

    signed: np.ndarray  # mean stops, positive where the game is brighter
    absolute: np.ndarray  # mean of the stops' size: errors in both directions add up instead of cancelling
    unreadable: np.ndarray  # share of pixels black or clipped in either frame, where no difference can be read


def _equal_exposure(
    game_luma: np.ndarray, reference_luma: np.ndarray, exposures: tuple[float, float], grid: tuple[int, int]
) -> RegionStops:
    """The lighting difference of each region, apart from how each frame was exposed."""
    game, reference = game_luma.astype(np.float64), reference_luma.astype(np.float64)
    stops = np.log2(np.maximum(game, FLOOR)) - np.log2(np.maximum(reference, FLOOR))
    stops -= math.log2(exposures[0]) - math.log2(exposures[1])
    unreadable = (np.minimum(game, reference) < FLOOR) | (np.maximum(game, reference) > WHITE)
    return RegionStops(
        _region_means(stops, grid),
        _region_means(np.abs(stops), grid),
        _region_means(unreadable.astype(np.float64), grid),
    )


def _acceptance(regions: RegionStops | None, problem: str, framing: dict[str, Any]) -> dict[str, Any]:
    """Whether every region is within the limit. Anything that makes the numbers unusable gives ``unavailable``,
    never ``pass``. The limit is on the unrounded signed means, so 0.504 does not pass as 0.5."""
    status, reasons = "pass", []
    if regions is None:
        status, reasons = "unavailable", [problem]
    if not framing["aligned"]:
        status = "unavailable"
        reasons.append("The two frames do not show the same view (framing.aligned is false).")
    if regions is not None and status == "pass":
        readable = regions.unreadable <= MAX_OUT_OF_RANGE
        over = readable & (np.abs(regions.signed) > REGION_LIMIT_STOPS + 1e-6)  # the limit itself passes
        if over.any():
            status, reasons = "fail", [f"{int(over.sum())} of {over.size} regions are over the limit."]
        elif not readable.all():
            status = "unavailable"
            where = ", ".join(f"({row}, {col})" for row, col in np.argwhere(~readable))
            reasons = [f"Mostly black or clipped pixels in region (row, col) {where}: no difference can be read there."]
    return {
        "metric": "equal_exposure_cells",
        "limit_stops": REGION_LIMIT_STOPS,
        "status": status,
        "reasons": reasons,
    }


def lighting_gap(
    game: Path,
    reference: Path,
    out: Path | None = None,
    grid: tuple[int, int] = DEFAULT_GRID,
    caption: str = "",
    exposures: Exposures | None = None,
) -> dict[str, Any]:
    """Region-by-region brightness difference of the game's frame against the reference, in stops.

    Positive cells are brighter in the game than in the reference. Writes ``side_by_side.png`` and
    ``gap.png`` (the game frame with each cell tinted red where too bright, blue where too dark, and labelled)
    and ``gap.json`` into ``out`` when given.

    ``exposures`` (game, reference), as linear multipliers, turns the overall ratio into stops at equal
    exposure: what the lighting itself does, apart from how each frame was exposed. It also adds the grid at equal
    exposure: ``equal_exposure_cells``, its largest region in ``equal_exposure_worst``, the mean size of the
    difference in each region in ``equal_exposure_abs_cells``, and ``equal_exposure_gap.png``. ``acceptance``
    says whether every signed region is within ``REGION_LIMIT_STOPS``: ``pass``, ``fail``, or ``unavailable`` with
    the reasons when an exposure is missing or invalid, the framing differs or a region is mostly black or
    clipped. The report's ``framing``
    says whether the two frames show the same view (see ``framing_offset``); a gap measured on misaligned
    frames is partly misalignment.
    """
    for path in (game, reference):
        if not path.is_file():
            raise AaaError("missing_image", f"No image at {path}.")
    rows, cols = grid
    if rows < 1 or cols < 1:
        raise AaaError("bad_grid", f"The grid needs at least one row and column, got {rows}x{cols}.")
    with Image.open(reference) as image:
        size = image.size
        if rows > size[1] or cols > size[0]:
            raise AaaError("bad_grid", f"A {rows}x{cols} grid has empty regions in a {size[0]}x{size[1]} frame.")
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

    cells: list[list[float]] = [[round(float(value), 2) for value in line] for line in _region_means(stops, grid)]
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
        "framing": framing_offset(game, reference, size),
    }
    calibration, problem = _calibration(exposures)
    regions: RegionStops | None = None
    if calibration is not None:
        game_exposure, reference_exposure = calibration
        report["exposures"] = {"game": game_exposure, "reference": reference_exposure}
        # Overall stops with both frames at the same exposure: negative means the game's lighting is darker.
        report["equal_exposure_stops"] = round(
            float(np.log2(game_median / reference_median) - np.log2(game_exposure / reference_exposure)), 2
        )
        regions = _equal_exposure(game_luma, reference_luma, calibration, grid)
        report["equal_exposure_cells"] = [[round(float(value), 3) for value in line] for line in regions.signed]
        report["equal_exposure_abs_cells"] = [[round(float(value), 3) for value in line] for line in regions.absolute]
        row, col = (int(index) for index in np.unravel_index(np.abs(regions.signed).argmax(), regions.signed.shape))
        value = report["equal_exposure_cells"][row][col]
        report["equal_exposure_worst"] = {
            "row": row,
            "col": col,
            "stops": value,
            "game": "brighter" if value > 0 else "darker" if value < 0 else "equal",
        }
    report["acceptance"] = _acceptance(regions, problem, report["framing"])
    if out is not None:
        out.mkdir(parents=True, exist_ok=True)
        report["side_by_side"] = str(_side_by_side(game, reference, size, out / "side_by_side.png"))
        report["heatmap"] = str(_heatmap(game, size, cells, out / "gap.png"))
        if regions is not None:
            report["equal_exposure_heatmap"] = str(
                _heatmap(game, size, report["equal_exposure_cells"], out / "equal_exposure_gap.png")
            )
        report["evidence"] = str(_evidence(game, reference, size, report, caption, out / "evidence.png"))
        (out / "gap.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    return report


FRAMING_WIDTH = 320
FRAMING_SCALES = tuple(round(0.97 + 0.005 * i, 3) for i in range(13))
FRAMING_SHIFT = 6


def framing_offset(game: Path, reference: Path, size: tuple[int, int]) -> dict[str, Any]:
    """How far the game frame must be scaled and shifted to line up with the reference, from their edges.

    Searches scales 0.97 to 1.03 and shifts of up to 6 pixels at 320 pixels wide, and reports the best match in
    the frames' own pixels. ``aligned`` is true when it is within one analysis pixel and 0.5 percent: then the
    two cameras match and edges that differ are content or shading, not framing.
    """
    small = (FRAMING_WIDTH, max(1, round(size[1] * FRAMING_WIDTH / size[0])))
    target = _normalised(_edges(reference, small))
    game_edges = _edges(game, small)
    best = (-np.inf, 1.0, 0, 0)
    for scale in FRAMING_SCALES:
        scaled = _scaled(game_edges, scale)
        for dy in range(-FRAMING_SHIFT, FRAMING_SHIFT + 1):
            for dx in range(-FRAMING_SHIFT, FRAMING_SHIFT + 1):
                shifted = np.roll(scaled, (dy, dx), axis=(0, 1))
                m = FRAMING_SHIFT
                score = float((_normalised(shifted[m:-m, m:-m]) * target[m:-m, m:-m]).mean())
                if score > best[0]:
                    best = (score, scale, dx, dy)
    score, scale, dx, dy = best
    factor = size[0] / small[0]
    return {
        "scale": scale,
        "dx_px": round(dx * factor, 1),
        "dy_px": round(dy * factor, 1),
        "match": round(score, 3),
        "aligned": abs(dx) <= 1 and abs(dy) <= 1 and abs(scale - 1.0) <= 0.005,
    }


def _normalised(values: np.ndarray) -> np.ndarray:
    normalised: np.ndarray = (values - values.mean()) / (float(values.std()) + 1e-6)
    return normalised


def _scaled(values: np.ndarray, scale: float) -> np.ndarray:
    """``values`` zoomed by ``scale`` about the centre, same shape."""
    if scale == 1.0:
        return values
    height, width = values.shape
    image = Image.fromarray(values.astype(np.float32), mode="F")
    big = image.resize((round(width * scale), round(height * scale)), Image.Resampling.BILINEAR)
    left, top = (big.width - width) // 2, (big.height - height) // 2
    if scale > 1.0:
        return np.asarray(big.crop((left, top, left + width, top + height)), dtype=np.float32)
    canvas = Image.new("F", (width, height), 0.0)
    canvas.paste(big, (-left, -top))
    return np.asarray(canvas, dtype=np.float32)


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
    footer = 92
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
    _label(canvas, "Gap per region in stops, brightness matched (+ game brighter, - darker)", (size[0], size[1]))
    ratio = report["exposure_ratio"]
    overall = abs(float(np.log2(ratio)))
    direction = "brighter" if ratio > 1 else "darker"
    summary = f"Mean gap {report['mean_abs_stops']:.2f} stops per region after matching overall brightness. "
    exposures = report.get("exposures")
    if exposures is not None:
        equal = report["equal_exposure_stops"]
        summary += (
            f"At equal exposure the game is {abs(equal):.1f} stops {'brighter' if equal > 0 else 'darker'} "
            f"(game exposure {exposures['game']:g}, reference {exposures['reference']:g})."
        )
    else:
        summary += f"As rendered, the game frame is {overall:.1f} stops {direction} (exposures not given)."
    framing = report["framing"]
    framing_line = (
        f"Framing: {'aligned' if framing['aligned'] else 'NOT aligned'} (best fit shift "
        f"{framing['dx_px']:+g},{framing['dy_px']:+g} px, scale {framing['scale']:g})."
    )
    draw = ImageDraw.Draw(canvas)
    draw.text((10, size[1] * 2 + 8), summary, fill="white", font=_font(18))
    draw.text(
        (10, size[1] * 2 + 36), framing_line + (" " + caption if caption else ""), fill=(200, 200, 200), font=_font(16)
    )
    draw.text((10, size[1] * 2 + 62), _acceptance_line(report), fill="white", font=_font(16))
    canvas.save(target)
    return target


def _acceptance_line(report: dict[str, Any]) -> str:
    acceptance = report["acceptance"]
    line = f"Every region within {acceptance['limit_stops']:g} stops at equal exposure: {acceptance['status'].upper()}."
    worst = report.get("equal_exposure_worst")
    if worst is not None:
        line += f" Worst {worst['stops']:+.2f} at row {worst['row']}, col {worst['col']}."
    return " ".join([line, *acceptance["reasons"]])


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
        bake: str | None = "scene",
        keep_glass: bool = False,
    ) -> dict[str, Any]:
        """``bake``: bake the clay variant's lightmap before rendering it, at a quality (low, medium, high, ultra) or
        at the scene's own LightmapGI settings ("scene"), so the game's bounce light is clay's, as in Cycles.
        None renders the variant with the source's lightmap (baked with the real albedos): quicker, not like for
        like. ``keep_glass``: keep stained glass and the coloured light through it in both (else it is clear)."""
        out.mkdir(parents=True, exist_ok=True)
        exported = self.godot.run_tool("scene_export", [scene, str(out / "export")])
        export = tagged(exported["lines"], "BUILD EXPORT")
        if not export.get("ok"):
            raise AaaError("export_failed", f"Exporting {scene} failed.", report=export, errors=exported["errors"])
        if view not in export["views"]:
            raise AaaError("unknown_view", f"{scene} has no view {view!r}.", views=export["views"])

        reference_png = out / "reference.png"
        args = [str(out / "export"), view, str(reference_png), str(size[0]), str(size[1]), str(samples)]
        args += ["keep-glass"] if keep_glass else []
        rendered = tagged(self.blender.run_script(BLENDER_SCRIPT, args)["lines"], "REFERENCE")

        built = self.godot.run_tool(
            "clay_scene", [scene, *([] if bake else ["keep-lightmap"]), *(["keep-glass"] if keep_glass else [])]
        )
        clay = tagged(built["lines"], "BUILD CLAY")
        if not clay.get("ok"):
            raise AaaError("clay_failed", f"Saving the clay variant of {scene} failed.", errors=built["errors"])
        clay_file = self.project / clay["scene"].removeprefix("res://")
        if not clay.get("lightmaps", 0):
            bake = None  # No LightmapGI: nothing to bake, and nothing baked to keep.
        baked: dict[str, Any] = {}
        try:
            if bake:
                baked = self.godot.bake(clay["scene"], quality=None if bake == "scene" else bake)
            run = self.godot.playtest(
                shots=True, route=None, perf_seconds=0, smoke_seconds=0, scene=clay["scene"], resolution=size
            )
        finally:
            # The variant and its bake: named one by one, so nothing else in the folder can go with them.
            stem = clay_file.stem
            for name in (clay_file.name, f"{stem}.exr", f"{stem}.exr.import", f"{stem}.lmbake"):
                (clay_file.parent / name).unlink(missing_ok=True)
        game_png = Path(run["artifacts"]) / "shots" / f"{view}.png"
        renderer = run.get("run", {}).get("renderer", "unknown renderer")
        lightmap = (
            f"a clay lightmap baked for it ({bake}, {baked.get('seconds', '?')} s)"
            if bake
            else "the scene's own lightmap (real albedos)"
        )
        caption = f"{scene}, {view}. Game: {renderer}, {lightmap}. Cycles: {samples} samples."
        # The clay frame and the Cycles frame both use the scene's own tonemap exposure.
        exposure = export.get("exposure")
        gap = lighting_gap(game_png, reference_png, out, grid, caption, (exposure, exposure))
        return {
            **gap,
            "scene": scene,
            "view": view,
            "samples": samples,
            "bake": bake,
            "bake_seconds": baked.get("seconds"),
            "run_id": run.get("run_id"),
            "reference_seconds": rendered.get("seconds"),
            "warnings": rendered.get("warnings", []),
            "out": str(out),
        }
