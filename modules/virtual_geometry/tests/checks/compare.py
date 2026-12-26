#!/usr/bin/env python3
"""Compares the pictures of the virtual geometry checks, and fails if they show a defect.

compare.py cull DIR        cull.gd: culling on, and by the frustum only, against off. Fails on any pixel off by more than 8 of 255.
compare.py characters DIR  characters.gd: virtual against ordinary meshes. Fails on holes in a character. A pixel or two may open
                           between pieces the model never joined, such as an eye and its lid.
compare.py pages DIR       skinned_pages.gd: paged against whole, and culling on against off. Fails like cull.
"""

import pathlib
import sys

import numpy as np
from PIL import Image

BACKGROUND = (255, 0, 255)  # characters.gd's
ALLOWED = {"cull": 0, "characters": 2, "pages": 0}  # Pixels in the worst picture.


def picture(path: pathlib.Path) -> np.ndarray:
    return np.asarray(Image.open(path).convert("RGB")).astype(int)


def shrink(mask: np.ndarray, pixels: int) -> np.ndarray:
    """The mask without its outermost pixels, where edges are drawn a little differently."""
    for _ in range(pixels):
        padded = np.pad(mask, 1)
        mask = mask & padded[2:, 1:-1] & padded[:-2, 1:-1] & padded[1:-1, 2:] & padded[1:-1, :-2]
    return mask


def cull(folder: pathlib.Path) -> tuple[int, int]:
    pictures = worst = 0
    for mode in ("frustum", "on"):
        for path in sorted(folder.glob(f"{mode}_*.png")):
            difference = np.abs(picture(path) - picture(folder / path.name.replace(mode, "off", 1))).max(axis=2)
            wrong = int((difference > 8).sum())
            pictures, worst = pictures + 1, max(worst, wrong)
            print(f"{path.stem}: largest difference {difference.max()}, pixels over 8: {wrong}")
    return pictures, worst


def pages(folder: pathlib.Path) -> tuple[int, int]:
    pictures = worst = 0
    for of, to in (("_paged_", "_whole_"), ("_on_", "_off_")):
        for path in sorted(folder.glob(f"*{of}*.png")):
            difference = np.abs(picture(path) - picture(folder / path.name.replace(of, to, 1))).max(axis=2)
            wrong = int((difference > 8).sum())
            pictures, worst = pictures + 1, max(worst, wrong)
            print(
                f"{path.stem} against {to.strip('_')}: largest difference {difference.max()}, "
                f"pixels that differ: {int((difference > 0).sum())}, over 8: {wrong}"
            )
    return pictures, worst


def characters(folder: pathlib.Path) -> tuple[int, int]:
    pictures = worst = 0
    for path in sorted(folder.glob("*_virt.png")):
        virtual, full = picture(path), picture(path.with_name(path.name.replace("_virt", "_full")))
        empty, body = (virtual == BACKGROUND).all(axis=2), ~(full == BACKGROUND).all(axis=2)
        holes = int((empty & shrink(body, 2)).sum())
        off = np.abs(virtual - full).max(axis=2)[body]
        pictures, worst = pictures + 1, max(worst, holes)
        print(
            f"{path.stem}: hole pixels {holes}, mean difference on the character {off.mean() if off.size else 0:.2f} of 255"
        )
    return pictures, worst


def main() -> int:
    checks = {"cull": cull, "characters": characters, "pages": pages}
    if len(sys.argv) != 3 or sys.argv[1] not in checks:
        print(__doc__)
        return 2
    pictures, worst = checks[sys.argv[1]](pathlib.Path(sys.argv[2]))
    passed = pictures > 0 and worst <= ALLOWED[sys.argv[1]]
    print(f"{'PASS' if passed else 'FAIL'}: {pictures} pictures, worst {worst}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
