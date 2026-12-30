"""Scores frames from assets_check.gd: mean linear-luminance error against the reference frame, over the whole frame
and over the pixels that shadows change (where the reference differs from the no-effect frame by more than 0.01).

    python assets_compare.py DIR off reference engine on ...

DIR holds <name>.png for each name."""

import sys
from pathlib import Path

import numpy as np
from PIL import Image


def linear(path: Path) -> np.ndarray:
    a = np.asarray(Image.open(path).convert("RGB"), dtype=np.float32) / 255
    return np.where(a <= 0.04045, a / 12.92, ((a + 0.055) / 1.055) ** 2.4).mean(2)


def main(argv: list[str]) -> None:
    folder = Path(argv[0])
    names = argv[1:]
    frames = {n: linear(folder / f"{n}.png") for n in names}
    mask = np.abs(frames["reference"] - frames["off"]) > 0.01
    print(f"{int(mask.sum())} shadow pixels")
    for n in names:
        if n == "reference":
            continue
        diff = np.abs(frames[n] - frames["reference"])
        print(f"{n:24s} whole {diff.mean():.5f}  shadow pixels {diff[mask].mean():.5f}")


if __name__ == "__main__":
    main(sys.argv[1:])
