"""Depth of field measured against the truth (P5): AaaDepthOfField and Godot's own depth of field next to the mean of
many sharp pictures taken from points all over the lens. dof_check.gd draws them; these functions only read pictures.
Pictures are linear light, not clipped at white, height x width x 3.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform import compare as image_compare
from aaa_platform.compare import FloatImage
from aaa_platform.motion_blur import to_display

KINDS = ("sharp", "ours", "stock")
# Pixels either side of the bar whose light is compared with the truth.
HALO_PIXELS = 16


def circle_of_confusion(
    distance: float, focus: float, focal_mm: float, f_stop: float, sensor_mm: float, height: float
) -> float:
    """Thin-lens blur disc diameter in pixels of a point ``distance`` metres away, focused at ``focus`` metres."""
    focus_mm, distance_mm = focus * 1000.0, distance * 1000.0
    aperture = focal_mm / f_stop
    on_sensor = aperture * abs(distance_mm - focus_mm) / distance_mm * focal_mm / (focus_mm - focal_mm)
    return on_sensor / sensor_mm * height


def load(path: Path, size: tuple[int, int]) -> FloatImage:
    """One raw picture of RGB half floats (width, height)."""
    return np.fromfile(path, dtype=np.float16).reshape(size[1], size[0], 3).astype(np.float64)


def mean_of_poses(path: Path, size: tuple[int, int], poses: int) -> FloatImage:
    """The truth: ``poses`` raw pictures in one file, averaged in linear light."""
    frames = np.memmap(path, dtype=np.float16, mode="r").reshape(poses, size[1], size[0], 3)
    total = np.zeros((size[1], size[0], 3))
    for frame in frames:
        total += frame
    return total / poses


def shown(linear: FloatImage) -> FloatImage:
    """As a display shows it: clipped at white, sRGB."""
    return to_display(np.clip(linear, 0.0, 1.0))


def errors(picture: FloatImage, truth: FloatImage) -> dict[str, float]:
    """Mean absolute difference in linear light clipped at white, and mean FLIP of the displayed pictures."""
    flip, _ = image_compare._flip(shown(truth), shown(picture))
    difference = np.abs(np.clip(picture, 0.0, 1.0) - np.clip(truth, 0.0, 1.0))
    return {"linear": round(float(difference.mean()), 5), "flip": round(float(flip.mean()), 5)}


def disc(picture: FloatImage, x: float, y: float, reach: int) -> dict[str, float]:
    """The blurred light centred near pixel (x, y): its diameter (of the circle with the area above half its level),
    light (sum over the background), width and height at half level, and evenness (standard deviation over mean,
    inside 0.7 of its radius)."""
    top, left = max(0, round(y) - reach), max(0, round(x) - reach)
    window = image_compare.luminance(picture[top : top + 2 * reach + 1, left : left + 2 * reach + 1])
    border = np.concatenate([window[0], window[-1], window[:, 0], window[:, -1]])
    window = window - float(np.median(border))
    # The disc's level is the middle of what is clearly lit, so neither its soft rim nor a hot pixel sets it.
    level = float(np.median(window[window > 0.25 * np.percentile(window, 99.5)]))
    inside = window > 0.5 * level
    rows, columns = np.nonzero(inside)
    diameter = 2.0 * float(np.sqrt(inside.sum() / np.pi))
    across, down = np.meshgrid(np.arange(window.shape[1]), np.arange(window.shape[0]))
    core = window[np.hypot(across - columns.mean(), down - rows.mean()) < 0.35 * diameter]
    return {
        "diameter": round(diameter, 2),
        "light": round(float(window.sum()), 2),
        "level": round(level, 4),
        "width": int(np.ptp(columns)) + 1,
        "height": int(np.ptp(rows)) + 1,
        "unevenness": round(float(core.std() / max(core.mean(), 1e-9)), 4),
    }


def halo(picture: FloatImage, truth: FloatImage, left: float, right: float, rows: slice) -> dict[str, float]:
    """Light beside a sharp dark bar between columns ``left`` and ``right``, against the truth: the mean difference,
    and how far the brightest and darkest column (averaged over the rows) go past the truth's, all as a share of the
    truth's mean there. Positive ``bright`` is a halo, positive ``dark`` the bar's colour leaking out."""
    sides = [
        slice(round(left) - 1 - HALO_PIXELS, round(left) - 1),
        slice(round(right) + 1, round(right) + 1 + HALO_PIXELS),
    ]
    ours = np.concatenate([image_compare.luminance(picture[rows, s]) for s in sides], axis=1)
    real = np.concatenate([image_compare.luminance(truth[rows, s]) for s in sides], axis=1)
    difference = ours.mean(axis=0) - real.mean(axis=0)
    level = float(real.mean())
    return {
        "mean": round(float(np.abs(difference).mean()) / level, 4),
        "bright": round(float(difference.max()) / level, 4),
        "dark": round(float(-difference.min()) / level, 4),
    }


def sharpness(picture: FloatImage, area: tuple[slice, slice]) -> float:
    """Gradient energy: the mean squared step between neighbours."""
    values = image_compare.luminance(picture[area])
    return float((np.diff(values, axis=0) ** 2).mean() + (np.diff(values, axis=1) ** 2).mean())


def bar_columns(width: int, height: int) -> tuple[float, float]:
    """The columns of dof_scene.gd's in-focus bar: 0.04 frame heights wide, centred at -0.3 of the half width."""
    centre = (1.0 - 0.3) * 0.5 * width
    return centre - 0.02 * height, centre + 0.02 * height


def card_area(width: int, height: int, inset: int = 4) -> tuple[slice, slice]:
    """The pixels of the bar case's in-focus card (0.4 x 0.5 frame heights at 0.4), less ``inset`` at the edges."""
    x, y, half_width, half_height = 0.7 * width, 0.5 * height, 0.2 * height, 0.25 * height
    return (
        slice(int(y - half_height) + inset, int(y + half_height) - inset),
        slice(int(x - half_width) + inset, int(x + half_width) - inset),
    )


def measure(run: dict[str, Any], folder: Path) -> dict[str, Any]:
    """Every number for a dof_check.gd result; writes each picture as a PNG and, per case, sheet.png (sharp, Godot's,
    ours, truth)."""
    size = (int(run["size"][0]), int(run["size"][1]))
    report: dict[str, Any] = {}
    for case, result in run["cases"].items():
        truth_path = Path(result["truth"])
        truth = mean_of_poses(truth_path, size, run["points"])
        truth_path.unlink()  # hundreds of megabytes
        truth_png = _save(truth, folder / case / "truth.png")
        entry: dict[str, Any] = {"truth": str(truth_png), "modes": {}}
        if case == "lamps":
            entry["truth_discs"] = _discs(truth, run["lamps"])
        for mode, files in result["modes"].items():
            pictures = {kind: load(Path(files[kind]), size) for kind in KINDS}
            numbers: dict[str, Any] = {}
            for kind, picture in pictures.items():
                numbers[kind] = {"error": errors(picture, truth)}
                _save(picture, folder / case / f"{mode}_{kind}.png")
                if case == "lamps" and kind != "sharp":
                    numbers[kind]["discs"] = _discs(picture, run["lamps"])
                if case == "bar":
                    left, right = bar_columns(*size)
                    numbers[kind]["halo"] = halo(picture, truth, left, right, slice(90, 270))
                    area = card_area(*size)
                    numbers[kind]["focus_sharpness"] = round(
                        sharpness(picture, area) / sharpness(pictures["sharp"], area), 4
                    )
                    numbers[kind]["focus_max_change"] = float(np.abs(picture[area] - pictures["sharp"][area]).max())
            entry["modes"][mode] = numbers
            sheet = np.vstack([np.hstack([pictures["sharp"], pictures["stock"]]), np.hstack([pictures["ours"], truth])])
            entry["modes"][mode]["sheet"] = str(_save(sheet, folder / case / f"{mode}_sheet.png"))
        report[case] = entry
    return report


def extras(run: dict[str, Any], folder: Path) -> dict[str, Any]:
    """The settings drawn once: largest differences where nothing may change, autofocus against the same focus set by
    hand, and the shapes of the lamps through five blades, with cat's eyes and
    clamped."""
    size = (int(run["size"][0]), int(run["size"][1]))
    pictures = {name: load(Path(path), size) for name, path in run["extras"].items()}
    for name, picture in pictures.items():
        _save(picture, folder / f"extra_{name}.png")

    def largest(a: str, b: str) -> float:
        return float(np.abs(pictures[a] - pictures[b]).max())

    return {
        "f_stop_0": largest("no_f_stop", "sharp"),
        "strength_0": largest("no_strength", "sharp"),
        "autofocus": largest("autofocus", "manual"),
        "autofocus_held": largest("held", "manual"),
        "autofocus_cut": largest("cut", "manual_wall"),
        "wall_from_manual": largest("manual_wall", "manual"),
        "blades": _discs(pictures["blades"], run["lamps"]),
        "cat_eye": _discs(pictures["cat_eye"], run["lamps"]),
        "clamped": _discs(pictures["clamped"], run["lamps"]),
    }


def _discs(picture: FloatImage, lamps: list[dict[str, float]]) -> list[dict[str, float]]:
    return [
        {
            "distance": lamp["distance"],
            "formula": round(lamp["diameter"], 2),
            **disc(picture, lamp["x"], lamp["y"], int(lamp["diameter"] * 0.5) + 14),
        }
        for lamp in lamps
    ]


def _save(picture: FloatImage, path: Path) -> Path:
    from PIL import Image

    Image.fromarray((shown(picture) * 255.0 + 0.5).astype(np.uint8)).save(path)
    return path
