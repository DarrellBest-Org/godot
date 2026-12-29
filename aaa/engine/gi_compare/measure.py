"""Bounce light error of pictures against a reference, in stops. Usage: measure.py REFERENCE PICTURE..."""

from __future__ import annotations

import sys

import numpy as np
from PIL import Image

LUMA = np.array([0.2126, 0.7152, 0.0722])
FLOOR = 0.002  # Keeps near black from dominating.
DIRECT = 0.6  # Brighter than this in the reference is sunlit: direct light, the same in every mode.


def linear(path: str) -> np.ndarray:
    srgb = np.asarray(Image.open(path).convert("RGB"), dtype=np.float64) / 255
    return np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4)


def main() -> None:
    reference = linear(sys.argv[1])
    print(f"{'average':>8} {'bias':>7} {'worst 5%':>9}  picture")
    for path in sys.argv[2:]:
        picture = linear(path)
        mask = (reference.max(2) < DIRECT) & (picture.max(2) < 0.97)
        stops = np.log2(picture @ LUMA + FLOOR) - np.log2(reference @ LUMA + FLOOR)
        error = np.abs(stops[mask])
        print(f"{error.mean():8.3f} {stops[mask].mean():+7.3f} {np.percentile(error, 95):9.3f}  {path}")


if __name__ == "__main__":
    main()
