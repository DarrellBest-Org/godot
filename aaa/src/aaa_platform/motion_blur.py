"""Motion blur measured against the truth (P6): a blurred frame next to the mean, in linear light, of many sharp
frames spread over the open shutter. motion_blur_check.gd draws both; these functions only read pictures.
All pictures are display RGB in 0 to 1, height x width x 3, unless they say linear.
"""

from __future__ import annotations

from pathlib import Path
from typing import Any

import numpy as np
from numpy.typing import NDArray

from aaa_platform import compare as image_compare
from aaa_platform.compare import FloatImage

Rect = tuple[float, float, float, float]  # left, top, right, bottom, in pixels

# An object's smear reaches as far as it still changes the background by this much linear luminance. The test's box
# is about 0.8 over a board of about 0.1, so this is near one eighth of the shutter time.
SMEAR_LEVEL = 0.1
# Rows this near the object's top and bottom are left out: anti-aliasing blends them.
EDGE_ROWS = 4


def to_linear(display: FloatImage) -> FloatImage:
    """sRGB display values to linear light."""
    linear: FloatImage = np.where(display <= 0.04045, display / 12.92, ((display + 0.055) / 1.055) ** 2.4)
    return linear


def to_display(linear: FloatImage) -> FloatImage:
    """Linear light to sRGB display values."""
    display: FloatImage = np.where(
        linear <= 0.0031308, linear * 12.92, 1.055 * np.maximum(linear, 0.0) ** (1 / 2.4) - 0.055
    )
    return display


def exposure(path: Path, size: tuple[int, int], poses: int) -> FloatImage:
    """The truth: ``poses`` raw RGB8 frames (width, height) in one file, averaged in linear light, as display RGB."""
    width, height = size
    frames = np.fromfile(path, dtype=np.uint8).reshape(poses, height, width, 3)
    table = to_linear(np.arange(256) / 255.0)
    total = np.zeros((height, width, 3))
    for frame in frames:
        total += table[frame]
    return to_display(total / poses)


def _reach(change: FloatImage, middle: int) -> tuple[NDArray[np.int64], NDArray[np.int64]]:
    """Per row, how many pixels left and right of the middle column the change still clears SMEAR_LEVEL. The
    farthest such pixel counts, gaps included: a detached ghost is still a ghost."""
    over = change > SMEAR_LEVEL
    left, right = over[:, :middle][:, ::-1], over[:, middle:]
    reaches = []
    for side in (left, right):
        columns = np.arange(1, side.shape[1] + 1)
        reaches.append(np.max(np.where(side, columns, 0), axis=1))
    return reaches[0], reaches[1]


def edge_ghost(
    picture: FloatImage,
    truth: FloatImage,
    background: FloatImage,
    rect: Rect,
    speed: float,
) -> dict[str, float]:
    """GHOST in pixels: how far past the truth's smear the picture's reaches, on the left and right of an object at
    ``rect`` (left, top, right, bottom), over all rows and both sides. ``background`` is the truth without the object.
    Positive is a ghost beyond the true smear, negative a smear cut short. Only pixels within two frames of motion
    of the object are read."""
    left, top, right, bottom = rect
    margin = int(np.ceil(2 * abs(speed))) + 8
    first, last = max(0, int(left) - margin), min(picture.shape[1], int(np.ceil(right)) + margin)
    window = (slice(int(np.ceil(top)) + EDGE_ROWS, int(bottom) - EDGE_ROWS), slice(first, last))
    middle = int((left + right) / 2) - first
    behind = image_compare.luminance(to_linear(background[window]))
    reach = [
        np.concatenate(_reach(np.abs(image_compare.luminance(to_linear(p[window])) - behind), middle))
        for p in (picture, truth)
    ]
    beyond = (reach[0] - reach[1]).astype(np.float64)
    return {
        "median_px": round(float(np.median(beyond)), 2),
        "p95_px": round(float(np.percentile(beyond, 95)), 2),
        "p05_px": round(float(np.percentile(beyond, 5)), 2),
    }


def errors(picture: FloatImage, truth: FloatImage) -> dict[str, float]:
    """How far a picture is from the truth: mean absolute difference in linear light, and mean FLIP."""
    flip, _ = image_compare._flip(truth, picture)
    return {
        "linear": round(float(np.abs(to_linear(picture) - to_linear(truth)).mean()), 5),
        "flip": round(float(flip.mean()), 5),
    }


def halo(picture: FloatImage, truth: FloatImage, rect: Rect, width: int = 16) -> dict[str, float]:
    """Mean linear difference from the truth in the ``width`` pixels left and right of a sharp object at ``rect``:
    its colour leaking into the blurred background, or the background left sharp beside it, both show here."""
    left, top, right, bottom = rect
    rows = slice(int(np.ceil(top)) + EDGE_ROWS, int(bottom) - EDGE_ROWS)
    difference = np.abs(to_linear(picture) - to_linear(truth))[rows]
    sides = (slice(max(0, int(left) - width), int(left)), slice(int(np.ceil(right)), int(np.ceil(right)) + width))
    return {name: round(float(difference[:, s].mean()), 5) for name, s in zip(("left", "right"), sides, strict=True)}


def max_change(picture: FloatImage, other: FloatImage, rect: Rect | None = None, inset: int = 3) -> int:
    """The largest difference of any channel, in 8-bit steps; inside ``rect`` less ``inset`` pixels if given."""
    area = (slice(None), slice(None))
    if rect is not None:
        left, top, right, bottom = rect
        area = (
            slice(int(np.ceil(top)) + inset, int(bottom) - inset),
            slice(int(np.ceil(left)) + inset, int(right) - inset),
        )
    return round(float(np.abs(picture[area] - other[area]).max()) * 255)


def measure(run: dict[str, Any], folder: Path) -> dict[str, Any]:
    """Every number for a motion_blur_check.gd result; writes each case's truth as truth.png in its folder."""
    size = (int(run["size"][0]), int(run["size"][1]))
    report: dict[str, Any] = {}
    for case, result in run["cases"].items():
        truth = background = None
        entry: dict[str, Any] = {"modes": {}}
        if "truth" in result:
            truth = exposure(Path(result["truth"]), size, run["poses"])
            entry["truth"] = str(_save(truth, folder / case / "truth.png"))
        if "background" in result:
            background = exposure(Path(result["background"]), size, run["poses"])
        rect = tuple(result["rect"]) if result["rect"] else None
        for mode, files in result["modes"].items():
            blurred, sharp = (image_compare.load(Path(files[name])) for name in ("blurred", "sharp"))
            numbers: dict[str, Any] = {"blurred": files["blurred"], "sharp": files["sharp"]}
            if truth is None:
                numbers["max_change"] = max_change(blurred, sharp)
            else:
                error, before = errors(blurred, truth), errors(sharp, truth)
                numbers["error"] = error
                numbers["error_without"] = before
                # Below 1 the blur brings the frame closer to the truth.
                numbers["error_ratio"] = {k: round(error[k] / max(before[k], 1e-9), 3) for k in error}
            if truth is not None and background is not None and rect is not None:
                numbers["ghost"] = edge_ghost(blurred, truth, background, rect, run["speed"])
                numbers["ghost_without"] = edge_ghost(sharp, truth, background, rect, run["speed"])
            if case == "foreground" and truth is not None and rect is not None:
                numbers["halo"] = halo(blurred, truth, rect)
                numbers["halo_without"] = halo(sharp, truth, rect)
                numbers["plate_max_change"] = max_change(blurred, sharp, rect)
            entry["modes"][mode] = numbers
        report[case] = entry
    return report


def _save(picture: FloatImage, path: Path) -> Path:
    from PIL import Image

    Image.fromarray((np.clip(picture, 0.0, 1.0) * 255.0 + 0.5).astype(np.uint8)).save(path)
    return path
