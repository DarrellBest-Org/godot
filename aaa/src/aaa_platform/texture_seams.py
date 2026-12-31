"""Whether a texture tiles: SSIM across the join where its last line of pixels meets its first.

Comparing the two edge lines with each other does not work: in a noisy texture that tiles perfectly, neighbouring
lines already differ (``aaa tile-wear``'s pitting has an SSIM of about 0.25 between any two of them). So the join is
judged against the texture itself:

1. Take the strip of ``2 * REACH`` lines around a join, and the same strip *healed*: the step across the join is
   ramped away over ``REACH`` lines on each side. The SSIM of the two is 1 where there is no step to remove.
2. Do that at the wrap, and at the joins inside the texture with the largest steps (its own grain and hard edges).
3. ``ssim`` is 1 minus what the wrap loses beyond the median of those: 1 when the wrap looks like any other place in
   the texture, lower the more it stands out.

Every channel is measured on its own, along each axis the texture repeats on, and the worst one is the result. A
channel may hold data (a normal, a mask), so a fault in one is not averaged away by the others.

It finds discontinuities. It does not find a pattern of the wrong period: a brick wall cut through a brick has one
narrow brick and no step, because brick meets brick.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np
from numpy.typing import NDArray
from PIL import Image
from scipy.ndimage import gaussian_filter

from aaa_platform.errors import AaaError

FloatArray = NDArray[np.float64]

#: Lowest passing SSIM (docs/features/T14, "tile with SSIM 0.9 or higher across seams").
MIN_SEAM_SSIM = 0.90
#: What a texture may declare about how it repeats -> the image axes that wrap (0 = top to bottom, 1 = left to right).
TILING: dict[str, tuple[int, ...]] = {"both": (0, 1), "horizontal": (1,), "vertical": (0,), "none": ()}
AXIS_NAMES = ("vertical", "horizontal")
REACH = 8  # lines either side of a join that are compared
MIN_SIDE = 4 * REACH  # below this there are too few joins inside the texture to compare the wrap with
CORE = 4  # lines either side whose SSIM counts; further out the healed strip is nearly the original
SIGMA = 1.5  # SSIM's usual Gaussian window (Wang et al. 2004), with its usual constants
C1, C2 = 0.01**2, 0.03**2


@dataclass(frozen=True)
class Seam:
    """The worst join of a texture."""

    ssim: float  # what the gate judges: 1 - max(0, interior - raw)
    raw: float  # SSIM of the wrap's strip against its healed self
    interior: float  # the same at the roughest joins inside the texture (median)
    axis: str  # "horizontal": the left and right edges meet; "vertical": the top and bottom ones
    channel: int


def measure(image: Image.Image, tiling: str) -> Seam | None:
    """The worst seam of ``image`` along the axes ``tiling`` says it repeats on; None when it does not repeat."""
    axes = TILING[tiling]
    if not axes:
        return None
    if min(image.size) < MIN_SIDE:
        raise AaaError("bad_image", f"{image.width}x{image.height} is too small to measure ({MIN_SIDE} px a side).")
    channels = _channels(image)
    return min(
        (_seam(np.moveaxis(channel, axis, 0), axis, index) for axis in axes for index, channel in enumerate(channels)),
        key=lambda seam: seam.ssim,
    )


def _channels(image: Image.Image) -> list[NDArray[np.generic]]:
    """The image's channels as stored: a palette is looked up, 16-bit and float data keep their depth."""
    if image.mode in ("P", "PA", "CMYK", "YCbCr", "LAB", "HSV"):
        image = image.convert("RGBA" if image.has_transparency_data else "RGB")
    pixels = np.asarray(image)
    return [pixels] if pixels.ndim == 2 else [pixels[..., index] for index in range(pixels.shape[2])]


def _seam(stored: NDArray[np.generic], axis: int, channel: int) -> Seam:
    lines = _unit(stored)
    count = len(lines)
    # Join i lies between lines i and i + 1. Those whose strip would reach over the wrap are left out.
    steps = np.abs(np.diff(lines, axis=0)).mean(axis=1)[REACH : count - REACH - 1]
    rough = min(16, max(4, round(count * 0.02)))
    roughest = np.argsort(-steps, kind="stable")[:rough] + REACH
    scores = _healed_ssim(lines, np.concatenate([[count - 1], roughest]))
    raw, interior = float(scores[0]), float(np.median(scores[1:]))
    return Seam(1.0 - max(0.0, interior - raw), raw, interior, AXIS_NAMES[axis], channel)


def _unit(stored: NDArray[np.generic]) -> FloatArray:
    """Pixel values in 0..1, by the type's range (Pillow opens some 16-bit files as 32-bit integers)."""
    values = stored.astype(np.float64)
    if stored.dtype == np.bool_ or stored.dtype.kind == "f":
        return values
    return values / (255.0 if stored.dtype == np.uint8 else 65535.0)


def _healed_ssim(lines: FloatArray, joins: NDArray[np.intp]) -> FloatArray:
    """For each join, the SSIM of the strip around it against the same strip with the step ramped away."""
    strips = lines[(joins[:, None] + 1 + np.arange(-REACH, REACH)) % len(lines)]
    step = (strips[:, REACH] - strips[:, REACH - 1])[:, None, :]
    up = np.arange(1, REACH + 1) / (2.0 * REACH)
    ramp = np.concatenate([up, -up[::-1]])[None, :, None]
    healed = strips + ramp * step
    mean_a, mean_b = _blur(strips), _blur(healed)
    spread = _blur(strips**2) - mean_a**2 + _blur(healed**2) - mean_b**2
    shared = _blur(strips * healed) - mean_a * mean_b
    ssim = (2 * mean_a * mean_b + C1) * (2 * shared + C2) / ((mean_a**2 + mean_b**2 + C1) * (spread + C2))
    result: FloatArray = ssim[:, REACH - CORE : REACH + CORE].mean(axis=(1, 2))
    return result


def _blur(strips: FloatArray) -> FloatArray:
    # Lines wrap along their length only if the texture repeats that way too; at worst this mixes a few end pixels.
    result: FloatArray = gaussian_filter(strips, (0.0, SIGMA, SIGMA), mode=("nearest", "nearest", "wrap"), truncate=3.5)
    return result
