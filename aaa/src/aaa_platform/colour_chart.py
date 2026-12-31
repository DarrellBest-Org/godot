"""Is a colourist's look the same in Godot as where it was made (P3)? A chart of known colours goes through a .cube look
in Godot (``lut_check.gd``) and every patch is held to a reference calculated here, in CIEDE2000 (delta-E: 1 is about
the smallest difference an eye finds side by side).

The reference shares nothing with Godot's loader or its shader: ``apply_cube`` reads the file again and interpolates
with SciPy. A still of the chart graded in Resolve takes its place when there is one.

Every run also draws a look with a seeded error. If that one passes, the check cannot see errors and fails itself."""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np
from numpy.typing import NDArray
from PIL import Image
from scipy.ndimage import map_coordinates
from skimage.color import deltaE_ciede2000, rgb2lab

from aaa_platform.errors import AaaError

Array = NDArray[np.float64]

COLUMNS, ROWS = 16, 15
PATCH = (120, 72)  # pixels: the chart fills 1920x1080, a Resolve timeline, so a still comes back unscaled
LIMIT = 1.0  # delta-E, P3's acceptance
SEED = 0.01  # the seeded error, of green's full range
BUDGET_MS = 0.2  # P3's acceptance, on the reference GPU
WORST = 5
MAX_TABLE, MAX_CURVE = 256, 65536  # entries a side, as cube_lut.gd
MAX_NUMBER = float(np.finfo(np.float32).max)
HEADERS = {  # and how many numbers follow each
    "LUT_1D_SIZE": 1,
    "LUT_3D_SIZE": 1,
    "LUT_1D_INPUT_RANGE": 2,
    "LUT_3D_INPUT_RANGE": 2,
    "DOMAIN_MIN": 3,
    "DOMAIN_MAX": 3,
}


def patches() -> NDArray[np.uint8]:
    """The chart's 240 colours, 8-bit sRGB: every mix of six levels a channel, then 24 greys, closer in the shadows."""
    levels = np.arange(6) * 51
    mixes = np.stack(np.meshgrid(levels, levels, levels, indexing="ij"), axis=-1).reshape(-1, 3)
    greys = np.round(255 * (np.arange(1, 25) / 25) ** 1.8)
    return np.concatenate([mixes, np.repeat(greys[:, None], 3, axis=1)]).astype(np.uint8)


def chart() -> Image.Image:
    grid = patches().reshape(ROWS, COLUMNS, 3)
    return Image.fromarray(grid.repeat(PATCH[1], axis=0).repeat(PATCH[0], axis=1))


def read_patches(picture: NDArray[Any]) -> Array:
    """Each patch's mean colour over its middle half, from a picture of the chart."""
    height, width = ROWS * PATCH[1], COLUMNS * PATCH[0]
    if picture.shape != (height, width, 3):
        raise AaaError("size_mismatch", f"The chart is {width}x{height} RGB, this picture is {picture.shape}.")
    cells = picture.astype(np.float64).reshape(ROWS, PATCH[1], COLUMNS, PATCH[0], 3)
    middle = cells[:, PATCH[1] // 4 : -(PATCH[1] // 4), :, PATCH[0] // 4 : -(PATCH[0] // 4)]
    return np.asarray(middle.mean(axis=(1, 3)).reshape(-1, 3))


def read_picture(path: Path) -> Array:
    """The patches of an 8-bit picture of the chart, 0 to 1."""
    with Image.open(path) as image:
        if image.mode not in ("RGB", "RGBA"):
            raise AaaError("bad_request", f"{path.name} is {image.mode}; save the still as an 8-bit RGB PNG or TIFF.")
        return read_patches(np.asarray(image.convert("RGB"))) / 255.0


def read_linear(path: Path) -> Array:
    """The patches of lut_check.gd's raw linear light, as sRGB."""
    light = np.fromfile(path, np.float32)
    if light.size != patches().size * PATCH[0] * PATCH[1] or not np.isfinite(light).all():
        raise AaaError("lut_check_failed", f"{path.name} is cut short or holds values that are not finite.")
    linear = np.clip(read_patches(light.reshape(ROWS * PATCH[1], COLUMNS * PATCH[0], 3)), 0.0, 1.0)
    return np.where(linear <= 0.0031308, linear * 12.92, 1.055 * linear ** (1 / 2.4) - 0.055)


def delta_e(ours: Array, reference: Array) -> Array:
    """CIEDE2000 between sRGB colours, each clipped to what a screen shows."""
    ours_lab, reference_lab = (rgb2lab(np.clip(colours, 0.0, 1.0)) for colours in (ours, reference))
    return np.asarray(deltaE_ciede2000(ours_lab, reference_lab), dtype=np.float64)  # type: ignore[no-untyped-call]


# --- .cube files ----------------------------------------------------------------------------------------------------


@dataclass
class Cube:
    """A .cube file: its 1D curve (n, 3) and its 3D table (blue, green, red, 3), either of which may be missing."""

    curve: Array | None = None
    table: Array | None = None
    curve_range: tuple[Array, Array] = field(default_factory=lambda: (np.zeros(3), np.ones(3)))
    table_range: tuple[Array, Array] = field(default_factory=lambda: (np.zeros(3), np.ones(3)))


def _parse_cube(text: str) -> tuple[dict[str, list[float]], list[list[float]]]:
    """A .cube file's headers and rows of colour. Anything odd is refused: a look read two ways is two looks.
    Numbers have to fit 32 bits, which is what Godot keeps them in."""
    headers: dict[str, list[float]] = {}
    rows: list[list[float]] = []
    for number, line in enumerate(text.split("\n"), 1):
        words = line.split()
        if not words or words[0].startswith("#") or words[0] == "TITLE":
            continue
        keyword = words[0] if words[0] in HEADERS else None
        values = [float(word) for word in (words[1:] if keyword else words)]
        fits = max(map(abs, values), default=0.0) <= MAX_NUMBER and not any(map(math.isnan, values))
        if len(values) != (HEADERS[keyword] if keyword else 3) or not fits or "_" in line.removeprefix(keyword or ""):
            raise ValueError(f"line {number}: wrong numbers")
        if keyword is None:
            rows.append(values)
        elif keyword in headers:
            raise ValueError(f"line {number}: a second {keyword}")
        elif rows:
            raise ValueError(f"line {number}: {keyword} after the first row of colour")
        else:
            headers[keyword] = values
    return headers, rows


def _table_size(headers: dict[str, list[float]], keyword: str, most: int) -> int:
    if keyword not in headers:
        return 0
    size = headers[keyword][0]
    if not size.is_integer() or not 2 <= size <= most:
        raise ValueError(f"{keyword} is a whole number from 2 to {most}")
    return int(size)


def read_cube(path: Path) -> Cube:
    try:
        headers, rows = _parse_cube(path.read_text(encoding="utf-8-sig"))
        curve_size = _table_size(headers, "LUT_1D_SIZE", MAX_CURVE)
        size = _table_size(headers, "LUT_3D_SIZE", MAX_TABLE)
        if not (curve_size or size) or len(rows) != curve_size + size**3:
            raise ValueError(f"{len(rows)} rows of colour where {curve_size + size**3} belong")
        numbers = np.array(rows, dtype=np.float64)

        def span(keyword: str, first: bool) -> tuple[Array, Array]:
            # Adobe's domain is the file's input, so it belongs to whichever table comes first.
            low, high = np.zeros(3), np.ones(3)
            if keyword in headers:
                low, high = (np.full(3, value) for value in headers[keyword])
            elif first:
                low = np.array(headers.get("DOMAIN_MIN", low))
                high = np.array(headers.get("DOMAIN_MAX", high))
            if not (low.astype(np.float32) < high.astype(np.float32)).all():
                raise ValueError("an input range that ends before it starts")
            return low, high

        return Cube(
            numbers[:curve_size] if curve_size else None,
            numbers[curve_size:].reshape(size, size, size, 3) if size else None,
            span("LUT_1D_INPUT_RANGE", True),
            span("LUT_3D_INPUT_RANGE", not curve_size),
        )
    except ValueError as error:
        raise AaaError("bad_request", f"{path.name} is not a .cube look: {error}") from error


def apply_cube(cube: Cube, colours: Array) -> Array:
    """The look on sRGB colours (n, 3), interpolated between the table's eight nearest entries."""
    if cube.curve is not None:
        low, high = cube.curve_range
        entries = np.linspace(0.0, 1.0, len(cube.curve))
        inputs = (colours - low) / (high - low)
        colours = np.stack([np.interp(inputs[:, i], entries, cube.curve[:, i]) for i in range(3)], axis=1)
    if cube.table is not None:
        low, high = cube.table_range
        places = np.clip((colours - low) / (high - low), 0.0, 1.0) * (len(cube.table) - 1)
        colours = np.stack([map_coordinates(cube.table[..., i], places.T[::-1], order=1) for i in range(3)], axis=1)
    return colours


def write_cube(path: Path, table: Array, title: str) -> None:
    """A 3D table (blue, green, red, 3) in Resolve's .cube format, which has no TITLE (Adobe's has)."""
    header = [f"# {title}", f"LUT_3D_SIZE {len(table)}", "LUT_3D_INPUT_RANGE 0.0 1.0", ""]
    rows = [f"{r:.6f} {g:.6f} {b:.6f}" for r, g, b in table.reshape(-1, 3)]
    path.write_text("\n".join([*header, *rows]) + "\n", encoding="utf-8", newline="\n")


def write_seeded_error(cube: Cube, path: Path) -> None:
    """The look with green ``SEED`` off, towards the middle so that it never clips away. 33 entries a side."""
    axis = np.linspace(0.0, 1.0, 33)
    blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij")
    look = np.clip(apply_cube(cube, np.stack([red, green, blue], axis=-1).reshape(-1, 3)), 0.0, 1.0)
    look[:, 1] += np.where(look[:, 1] > 0.5, -SEED, SEED)
    write_cube(path, look.reshape(33, 33, 33, 3), "seeded error")


# --- the verdict ----------------------------------------------------------------------------------------------------


def difference(ours: Array, reference: Array) -> dict[str, Any]:
    """Every patch's delta-E summed up (``max`` unrounded, for the verdict), with the worst patches as 8-bit colours."""
    apart = delta_e(ours, reference)
    if not np.isfinite(apart).all():  # a NaN is never over a limit, so it would pass
        raise AaaError("lut_check_failed", "A delta-E is not finite: the pictures or the look are broken.")
    worst = np.argsort(-apart)[:WORST]
    return {
        "max": float(np.max(apart)),
        "mean": round(float(apart.mean()), 3),
        "worst": [
            {
                "chart": patches()[i].tolist(),
                "drawn": [round(float(value) * 255, 1) for value in ours[i]],
                "reference": [round(float(value) * 255, 1) for value in reference[i]],
                "delta_e": round(float(apart[i]), 3),
            }
            for i in worst
        ],
    }


def cost(timed: dict[str, float]) -> dict[str, Any]:
    """Milliseconds each part of the grade adds, or why there are none. Never a number from a software renderer."""
    if not timed:
        return {"available": False, "reason": "software renderer: its times say nothing about a GPU"}
    if not all(np.isfinite(value) and value > 0.0 for value in timed.values()):
        return {"available": False, "reason": "the driver returned no usable GPU times"}
    added = {name: timed[name] - timed["plain"] for name in ("look", "grade", "both")}
    return {"available": True, "added_ms": added, "budget_ms": BUDGET_MS, "within_budget": added["both"] <= BUDGET_MS}


def measure(run: dict[str, Any], folder: Path, graded: Path | None = None, limit: float = LIMIT) -> dict[str, Any]:
    """The verdict on lut_check.gd's pictures in ``folder``, drawn from its ``look.cube``. ``graded`` is a still of the
    chart with the same look on, from the tool that made it."""
    source = patches() / 255.0
    calculated = np.clip(apply_cube(read_cube(folder / "look.cube"), source), 0.0, 1.0)
    reference = read_picture(graded) if graded else calculated
    drawn = {
        "screen": difference(read_picture(folder / "look.png"), reference),
        "hdr_2d": difference(read_linear(folder / "look.f32"), reference),
    }
    chart_error = max(
        difference(read_picture(folder / "plain.png"), source)["max"],
        difference(read_linear(folder / "plain.f32"), source)["max"],
    )
    seeded = difference(read_picture(folder / "seeded_error.png"), reference)["max"]
    failures = [
        f"{name}: delta-E {result['max']:.4f} over {limit}" for name, result in drawn.items() if result["max"] > limit
    ]
    if chart_error > limit / 2:
        failures.append(f"the chart without a look is already off by delta-E {chart_error:.4f}")
    if seeded <= limit:
        failures.append(f"the seeded error passed (delta-E {seeded:.4f}): this check cannot see errors")
    report = {
        "ok": not failures,
        "ok_covers": "colour only: the grade's GPU time has its own verdict, cost.within_budget",
        "failures": failures,
        "limit": limit,
        "reference": str(graded) if graded else "calculated from the .cube file",
        "delta_e": drawn,
        "chart_error": chart_error,
        "seeded_error": seeded,
        "cost": cost(run["timed_ms"]),
        **{key: run[key] for key in ("gpu", "driver", "method", "engine", "load_ms", "timed_size")},
    }
    if "as_is" in run["drawn"]:
        report["without_resampling"] = difference(read_picture(folder / "as_is.png"), reference)["max"]
    if graded:
        # Over the limit here means the file is not the grade in the still, whatever Godot does with it.
        report["file_against_still"] = difference(calculated, reference)
    return report
