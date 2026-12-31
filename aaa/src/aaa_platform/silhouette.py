"""Outline of a displaced tile against a Blender Cycles render of it, in pixels (R21, ``aaa silhouette``).

``addons/aaa_render/silhouette_check.gd`` draws the tile with a clear background from two grazing angles, and
``blender_scripts/silhouette_render.py`` path-traces it from the same height field. This module measures how far the
outlines lie apart and gives the verdicts. ``displacement_cost.gd`` times the relief apart from that.

The fixture checks itself first. The tile as a real mesh must be within the limit, or the cameras or height fields
do not match. The flat tile must be outside it, or the view does not show the relief at the outline. If either is
wrong, there is no verdict on anything else.
"""

from __future__ import annotations

import math
import statistics
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw
from scipy.ndimage import binary_erosion, distance_transform_edt

from aaa_platform.errors import AaaError

BLENDER_SCRIPT = Path(__file__).resolve().parent / "blender_scripts" / "silhouette_render.py"
PASS, FAIL, CANNOT_TELL, NOT_CHECKED = "pass", "fail", "cannot_tell", "not_checked"
TRUE_MESH, FLAT, REFERENCE = "mesh", "flat", "cycles"
CONTROLS = (TRUE_MESH, FLAT)
VIEWS = ("grazing", "low")  # the angles silhouette_check.gd must have drawn, all of them
SIDES = ("relief", "no_march", "stock")  # the materials displacement_cost.gd must have timed, all of them
DEFAULT_LIMIT_PX = 2.0
DEFAULT_SIZE = (2560, 1440)
DEFAULT_SAMPLES = 32
STEP_M = 0.002  # the grid of the mesh and of the reference
DEFAULT_LIMIT_MS = 1.0
DEFAULT_GPU = "RTX 3080"  # docs/features/README.md, "Reference hardware and frame budget"
MIN_GPU_FRAMES = 20
# What each vendor's adapters are called in front of the model, by the vendor names Godot reports. The same rule as
# the decal gate's (R11): a card is known by its whole name, so nothing may follow the model.
BRANDS = {
    "NVIDIA": ("NVIDIA GeForce", "NVIDIA"),
    "AMD": ("AMD Radeon", "AMD"),
    "Intel": ("Intel(R) Arc(TM)", "Intel(R)"),
}
COST_MATERIAL = "res://materials/cobble_street.tres"  # the deepest relief that ships


@dataclass(frozen=True)
class CostConfig:
    """How long to time the relief, and the bar it is held to."""

    rounds: int = 6
    seconds: float = 2.0
    limit_ms: float = DEFAULT_LIMIT_MS
    gpu: str = DEFAULT_GPU

    def check(self) -> None:
        if not 1 <= self.rounds <= 50:
            raise AaaError("bad_request", f"rounds must be 1 to 50, got {self.rounds}.")
        if not (math.isfinite(self.seconds) and 0.1 <= self.seconds <= 60.0):
            raise AaaError("bad_request", f"seconds must be 0.1 to 60, got {self.seconds}.")
        if not (math.isfinite(self.limit_ms) and self.limit_ms > 0.0):
            raise AaaError("bad_request", f"limit_ms must be above 0, got {self.limit_ms}.")
        if not self.gpu.strip():
            raise AaaError("bad_request", "Name the GPU the limit is for.")


def check_request(size: tuple[int, int], samples: int, limit_px: float) -> None:
    if not all(64 <= side <= 8192 for side in size):
        raise AaaError("bad_request", f"The picture must be 64 to 8192 pixels a side, got {size}.")
    if not 1 <= samples <= 4096:
        raise AaaError("bad_request", f"samples must be 1 to 4096, got {samples}.")
    if not (math.isfinite(limit_px) and limit_px > 0.0):
        raise AaaError("bad_request", f"limit_px must be above 0, got {limit_px}.")


def coverage(path: Path) -> np.ndarray:
    """The pixels the tile covers by half or more."""
    if not path.is_file():
        raise AaaError("missing_image", f"No image at {path}.")
    with Image.open(path) as image:
        if "A" not in image.getbands():
            raise AaaError("no_alpha", f"{path.name} has no alpha channel, so it shows no outline.")
        covered: np.ndarray = np.asarray(image.getchannel("A")) >= 128
    if not covered.any() or covered.all():
        raise AaaError("no_outline", f"{path.name} is all tile or all background.")
    if covered[0].any() or covered[-1].any() or covered[:, 0].any() or covered[:, -1].any():
        raise AaaError("cut_outline", f"The tile in {path.name} reaches the picture's border, which cuts its outline.")
    return covered


def outline(covered: np.ndarray) -> np.ndarray:
    """The covered pixels that touch an uncovered one."""
    edge: np.ndarray = covered & ~binary_erosion(covered)
    return edge


def outline_distance(covered: np.ndarray, reference: np.ndarray, limit_px: float) -> dict[str, Any]:
    """How far each outline is from the other, both ways: a notch missing from one shows only from the other."""
    if covered.shape != reference.shape:
        raise AaaError("size_mismatch", f"The pictures are {covered.shape[::-1]} and {reference.shape[::-1]} pixels.")
    ours, theirs = outline(covered), outline(reference)
    distances, places = [], []
    for source, target in ((ours, theirs), (theirs, ours)):
        distances.append(distance_transform_edt(~target)[source])
        places.append(np.argwhere(source))
    every, where = np.concatenate(distances), np.concatenate(places)
    worst = int(np.argmax(every))
    return {
        "worst_px": float(every[worst]),
        "worst_at": [int(where[worst][1]), int(where[worst][0])],
        "p95_px": float(np.percentile(every, 95)),
        "mean_px": float(every.mean()),
        "over_limit_share": float((every > limit_px).mean()),
        "outline_px": int(ours.sum()),
        "reference_outline_px": int(theirs.sum()),
    }


def _number(value: object) -> float | None:
    """The value if it is a finite number of zero or more. NaN would pass any comparison written the wrong way round."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value) if math.isfinite(value) and value >= 0.0 else None


def judge_view(distances: Mapping[str, dict[str, Any]], limit_px: float) -> dict[str, Any]:
    """The verdict on each candidate (every mode that is not a control) in one view."""
    worst = {mode: _number(measured.get("worst_px")) for mode, measured in distances.items()}
    problems = [f"There is no {mode} control." for mode in CONTROLS if mode not in worst]
    problems += [f"The distance of {mode} is not a number." for mode, px in worst.items() if px is None]
    mesh, flat = (worst.get(mode) for mode in CONTROLS)
    if mesh is not None and mesh > limit_px:
        problems.append(
            f"The true mesh is {mesh:.1f} px from Cycles, so the two do not show the same tile from the same place."
        )
    if flat is not None and flat <= limit_px:
        problems.append(
            f"The flat control is only {flat:.1f} px from Cycles, so the relief does not show at the outline."
        )
    candidates = {
        mode: CANNOT_TELL if problems or px is None else PASS if px <= limit_px else FAIL
        for mode, px in worst.items()
        if mode not in CONTROLS
    }
    return {
        "status": worst_status(list(candidates.values())),
        "candidates": candidates,
        "problems": problems,
        "distances": dict(distances),
    }


def measure(folder: Path, info: Mapping[str, Any], limit_px: float) -> dict[str, Any]:
    """Every view of a run, and ``<view>_outlines.png``: the outlines round the worst place of the first candidate."""
    if set(info["views"]) != set(VIEWS):
        raise AaaError(
            "wrong_views", f"The run must have the views {', '.join(VIEWS)}, got {', '.join(info['views'])}."
        )
    if not set(CONTROLS) < set(info["modes"]):
        raise AaaError("wrong_modes", f"The run must have {' and '.join(CONTROLS)} and something to judge.")
    views = {}
    for view in info["views"]:
        reference = coverage(folder / f"{view}_{REFERENCE}.png")
        covered = {mode: coverage(folder / f"{view}_{mode}.png") for mode in info["modes"]}
        distances = {mode: outline_distance(mask, reference, limit_px) for mode, mask in covered.items()}
        views[view] = judge_view(distances, limit_px)
        candidate = next(mode for mode in info["modes"] if mode not in CONTROLS)
        _close_up(folder, view, [REFERENCE, TRUE_MESH, candidate, FLAT], reference, distances[candidate]["worst_at"])
    return views


def _close_up(folder: Path, view: str, names: Sequence[str], reference: np.ndarray, at: Sequence[int]) -> None:
    """The same crop of each picture, four times enlarged, with the reference's outline in red."""
    height, width = reference.shape
    across, down = min(200, width), min(100, height)
    left = min(max(at[0] - across // 2, 0), width - across)
    top = min(max(at[1] - down // 2, 0), height - down)
    box = (left, top, left + across, top + down)
    edge = outline(reference)[top : top + down, left : left + across]
    sheet = Image.new("RGB", (across * 4, (down * 4 + 24) * len(names)), "white")
    draw = ImageDraw.Draw(sheet)
    for row, name in enumerate(names):
        with Image.open(folder / f"{view}_{name}.png") as image:
            crop = Image.new("RGBA", (across, down), (120, 160, 210, 255))
            crop.alpha_composite(image.convert("RGBA").crop(box))
        pixels = np.asarray(crop.convert("RGB")).copy()
        pixels[edge] = (255, 0, 0)
        y = row * (down * 4 + 24)
        draw.text((6, y + 6), f"{view}: {name} (red: outline in Cycles)", fill="black")
        sheet.paste(Image.fromarray(pixels).resize((across * 4, down * 4), Image.Resampling.NEAREST), (0, y + 24))
    sheet.save(folder / f"{view}_outlines.png")


def judge_cost(raw: Mapping[str, Any], config: CostConfig) -> dict[str, Any]:
    """The relief's GPU time in each view: the frame with it less the frame with a stock material on the same floor,
    per round. Only a complete run on the GPU and at the size the bar is set for can pass or fail it."""
    result: dict[str, Any] = {key: value for key, value in raw.items() if key != "views"}
    result |= {"limit_ms": config.limit_ms, "reference_gpu": config.gpu, "reference_size": list(DEFAULT_SIZE)}
    problem = _run_problem(raw, config)
    if problem:
        return result | {"status": CANNOT_TELL, "reason": problem}
    views = {name: _view_cost(raw["views"][name], config.limit_ms) for name in VIEWS}
    result |= {"views": views}
    problem = _device_problem(raw, config)
    if problem:
        return result | {"status": CANNOT_TELL, "reason": problem}
    return result | {"status": worst_status([view["status"] for view in views.values()])}


def _run_problem(raw: Mapping[str, Any], config: CostConfig) -> str | None:
    """Why the timings cannot be used at all: an unknown source, no GPU, or not every sample that was asked for."""
    for key in ("gpu", "vendor", "device_type", "api_version", "engine"):
        if not _text(raw.get(key)):
            return f"The run does not name its {key}."
    if raw.get("software") is not (raw["device_type"] == "cpu"):
        return f"software is {raw.get('software')!r} on a {raw['device_type']} device."
    if raw["software"]:
        return f"{raw['gpu']} is a software renderer: no GPU was timed."
    views = raw.get("views") or {}
    if set(views) != set(VIEWS):
        return f"The run must time the views {', '.join(VIEWS)}, got {', '.join(views) or 'none'}."
    for name, rounds in views.items():
        if len(rounds) != config.rounds:
            return f"{name} has {len(rounds)} rounds, not the {config.rounds} asked for."
        for number, sides in enumerate(rounds, 1):
            for side in SIDES:
                sample = sides.get(side) or {}
                where = f"{name}, round {number}, {side}"
                if not _number(sample.get("gpu_total_ms")):
                    return f"{where}: the GPU time is missing, zero or not a number."
                frames = sample.get("gpu_frames")
                if not isinstance(frames, int) or isinstance(frames, bool) or frames < MIN_GPU_FRAMES:
                    return f"{where}: {frames!r} frames with GPU timestamps, at least {MIN_GPU_FRAMES} are needed."
    return None


def _device_problem(raw: Mapping[str, Any], config: CostConfig) -> str | None:
    """Why good timings still say nothing about the bar: another card, or another picture size."""
    if raw["device_type"] != "discrete" or not _is_model(raw["gpu"], raw["vendor"], config.gpu):
        return f"Timed on {raw['gpu']} ({raw['vendor']}, {raw['device_type']}), but the bar is for {config.gpu}."
    driver = raw.get("driver_info")
    if not isinstance(driver, list) or len(driver) < 2 or not all(_text(part) for part in driver):
        return f"The GPU driver's name and version are unknown ({driver!r}). On Linux Godot asks lspci and modinfo."
    if list(raw.get("size") or []) != list(DEFAULT_SIZE):
        return f"Timed at {raw.get('size')}, but the bar is for {DEFAULT_SIZE[0]}x{DEFAULT_SIZE[1]}."
    return None


def _text(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _is_model(name: str, vendor: str, model: str) -> bool:
    """Whether the adapter is this very model from a known vendor, by its whole name: an RTX 3080 Ti or a Laptop GPU
    is another card. ``model`` may be given with the vendor's brand or without."""
    brands = BRANDS.get(vendor, ())
    names = {model, *(f"{brand} {model}" for brand in brands)}
    known = any(name.startswith(f"{brand} ") for brand in brands)
    return known and name.lower() in {full.strip().lower() for full in names}


def _view_cost(rounds: Sequence[Mapping[str, Any]], limit_ms: float) -> dict[str, Any]:
    costs = [sides["relief"]["gpu_total_ms"] - sides["stock"]["gpu_total_ms"] for sides in rounds]
    march = [sides["relief"]["gpu_total_ms"] - sides["no_march"]["gpu_total_ms"] for sides in rounds]
    result: dict[str, Any] = {
        "relief_gpu_ms": statistics.median(costs),
        "lowest_ms": min(costs),
        "highest_ms": max(costs),
        "march_gpu_ms": statistics.median(march),
    }
    if min(costs) <= 0.0:
        reason = "A round came out at zero or less, so the noise is as large as the cost."
        return result | {"status": CANNOT_TELL, "reason": reason}
    if max(costs) <= limit_ms:
        return result | {"status": PASS}
    if min(costs) > limit_ms:
        return result | {"status": FAIL, "reason": f"Every round is over {limit_ms} ms."}
    return result | {"status": CANNOT_TELL, "reason": f"The rounds lie on both sides of {limit_ms} ms."}


def worst_status(statuses: Sequence[str]) -> str:
    """Fail before cannot tell before pass. Nothing judged is not a pass."""
    if FAIL in statuses:
        return FAIL
    return CANNOT_TELL if CANNOT_TELL in statuses or PASS not in statuses else PASS
