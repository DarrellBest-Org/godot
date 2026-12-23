"""Compares frames of the many lights checks: error against a reference, or the stability of a sequence."""

import sys
from itertools import pairwise
from pathlib import Path

import numpy as np
from PIL import Image


def load(path):
    return np.asarray(Image.open(path).convert("RGB"), dtype=np.float32) / 255.0


def flip(reference, candidate):
    import flip_evaluator

    return flip_evaluator.evaluate(reference, candidate, "LDR", applyMagma=False)[1]


def ssim(a, b):
    from scipy.ndimage import uniform_filter

    a, b = (x @ np.array([0.2126, 0.7152, 0.0722], dtype=np.float32) for x in (a, b))
    ma, mb = uniform_filter(a, 7), uniform_filter(b, 7)
    va, vb = uniform_filter(a * a, 7) - ma * ma, uniform_filter(b * b, 7) - mb * mb
    cov = uniform_filter(a * b, 7) - ma * mb
    return float((((2 * ma * mb + 1e-4) * (2 * cov + 9e-4)) / ((ma * ma + mb * mb + 1e-4) * (va + vb + 9e-4))).mean())


if __name__ == "__main__":
    if sys.argv[1] == "stability":
        frames = [load(f) for f in sorted(Path(sys.argv[2]).parent.glob(Path(sys.argv[2]).name))]
        scores = [ssim(a, b) for a, b in pairwise(frames)]
        print(f"{sys.argv[2]}: {len(frames)} frames, TSTAB {np.mean(scores):.4f}, worst {min(scores):.4f}")
    else:
        reference = load(sys.argv[1])
        for path in sys.argv[2:]:
            image = load(path)
            error = np.abs(reference - image) * 255
            print(
                f"{path}: FLIP {flip(reference, image):.4f}, mean abs {error.mean():.3f}/255, "
                f"max {error.max():.0f}, brightness {image.mean() / reference.mean():.4f}"
            )
