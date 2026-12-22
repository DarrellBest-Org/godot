"""Paints the maps every character can share: ``iris.png``, ``sclera.jpg``, ``knit_normal.png`` and ``knit_height.png``.

    python shared_maps.py <out dir>

The iris is grey, for eye.gdshader's ``iris_tint`` to colour, with its pupil at 0.32 of the radius. The knit is cotton
jersey, 8 x 8 stitches.
"""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np
from PIL import Image
from scipy import ndimage
from skin_maps import _srgb, smooth

PUPIL = 0.32


def _ring_noise(rng: np.random.Generator, angle: np.ndarray, radius: np.ndarray, spokes: int, rings: int) -> np.ndarray:
    """Noise that wraps around the eye: ``spokes`` cells around, ``rings`` cells from pupil to rim. 0 to 1."""
    grid = rng.random((rings + 3, spokes))
    grid = np.concatenate([grid, grid[:, :3]], 1)
    return ndimage.map_coordinates(
        grid, [radius * rings + 0.5, (angle / (2 * np.pi) % 1.0) * spokes], order=1, mode="nearest"
    )


def iris(size: int = 1024, seed: int = 3) -> np.ndarray:
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:size, 0:size] / (size - 1) * 2.0 - 1.0
    r, angle = np.hypot(x, y), np.arctan2(y, x)
    t = np.clip((r - PUPIL) / (1.0 - PUPIL), 0.0, 1.0)
    # Fibres run from pupil to rim, waver, part around small pits and meet at the collarette, a ragged ring a third of
    # the way out.
    collarette = 0.30 + 0.07 * (_ring_noise(rng, angle, t * 0, 22, 1) - 0.5)
    waver = angle + 0.05 * (_ring_noise(rng, angle, t, 26, 5) - 0.5)
    fibres = 0.0
    for spokes, rings, share in ((90, 2, 0.30), (190, 3, 0.38), (420, 4, 0.32)):
        fibres = fibres + share * _ring_noise(rng, waver, t, spokes, rings)
    fibres = np.clip((fibres - 0.5) * 2.3 + 0.5, 0.0, 1.0)
    pits = smooth(0.70, 0.95, _ring_noise(rng, waver, t, 34, 4)) * smooth(0.0, 0.1, t - collarette)
    furrows = np.exp(-(((t - 0.62 - 0.03 * _ring_noise(rng, angle, t * 0, 12, 1)) / 0.02) ** 2)) + np.exp(
        -(((t - 0.8) / 0.018) ** 2)
    )
    value = 0.16 + 0.62 * fibres**1.4
    value *= 1.0 - 0.6 * pits
    value *= 1.0 - 0.22 * furrows
    value *= 1.0 + 0.55 * np.exp(-(((t - collarette) / 0.05) ** 2))
    value *= 0.65 + 0.5 * smooth(0.0, 0.35, t)
    warm = np.exp(-(((t - 0.12) / 0.16) ** 2))[..., None] * np.array(
        [0.42, 0.10, -0.22]
    )  # the amber ring around the pupil
    colour = value[..., None] * (np.array([0.92, 1.0, 1.05]) + warm)
    return _srgb(colour * (r < 1.02)[..., None] + 0.05 * (r >= 1.02)[..., None])


def sclera(size: int = 1024, seed: int = 5) -> np.ndarray:
    """The front of the globe, pupil in the middle: off-white, yellower and redder to the corners, with branching
    veins.
    """
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:size, 0:size] / (size - 1) * 2.0 - 1.0
    r = np.hypot(x, y)
    veins = np.zeros((size, size))

    def branch(at: np.ndarray, heading: float, wide: float, steps: int) -> None:
        for _ in range(steps):
            heading += rng.normal(0.0, 0.20) + 0.05 * np.sin(np.arctan2(-at[1], -at[0]) - heading)
            at = at + 0.006 * np.array([np.cos(heading), np.sin(heading)])
            if np.hypot(*at) < 0.40 or np.abs(at).max() > 0.99:
                return
            px, py = ((at + 1.0) * 0.5 * (size - 1)).astype(int)
            veins[py, px] = max(veins[py, px], wide)
            wide *= 0.988
            if rng.random() < 0.035 and wide > 0.15:
                branch(at.copy(), heading + rng.choice([-1, 1]) * rng.uniform(0.3, 0.8), wide * 0.65, steps // 2)

    for _ in range(44):
        side = rng.choice([0.0, np.pi]) + rng.normal(0.0, 0.42)
        start = rng.uniform(0.86, 0.99) * np.array([np.cos(side), np.sin(side)])
        branch(start, np.arctan2(-start[1], -start[0]) + rng.normal(0.0, 0.5), rng.uniform(0.25, 1.0), 150)
    spread = 3.2 * ndimage.gaussian_filter(veins, 0.9) + 9.0 * ndimage.gaussian_filter(veins**2, 2.4)
    spread = np.clip(spread, 0.0, 1.0) * 0.55
    cloud = ndimage.gaussian_filter(rng.normal(size=(size, size)), 40)
    cloud /= np.abs(cloud).max()
    pink = 0.30 * smooth(0.55, 1.0, r) * smooth(0.3, 1.0, np.abs(x)) + 0.06 * cloud
    base = np.array([0.74, 0.69, 0.63]) * (1.0 + 0.04 * cloud[..., None])
    blood = (spread + np.clip(pink, 0, 1))[..., None]
    return _srgb(base * (1.0 - blood * np.array([0.22, 0.78, 0.80])))


def knit(size: int = 512, stitches: int = 8) -> tuple[np.ndarray, np.ndarray]:
    """Cotton jersey: columns of V stitches, each leg a yarn with a twist. Returns height (0-1) and its normal map."""
    y, x = np.mgrid[0:size, 0:size] / size * stitches
    u, v = x % 1.0, y % 1.0
    height = np.zeros((size, size))
    for side in (-1.0, 1.0):
        for row in (-1.0, 0.0, 1.0):
            # A leg climbs from the middle of the column to its edge.
            s = np.clip(v - row, -0.15, 1.15)
            centre = 0.5 + side * (0.10 + 0.27 * np.sin(np.clip(s, 0, 1) * np.pi * 0.62))
            away = np.minimum(np.abs(u - centre), 1.0 - np.abs(u - centre)) / 0.17
            inside = np.clip(1.0 - away**2, 0.0, 1.0) * (np.abs(v - row - 0.5) < 0.66)
            yarn = np.sqrt(inside) * (0.72 + 0.28 * np.sin(np.clip(s, 0, 1) * np.pi))
            twist = 0.06 * np.sin((s * 5.0 + away * side * 0.6) * 2.0 * np.pi)
            height = np.maximum(height, yarn + twist * inside)
    rng = np.random.default_rng(1)
    fluff = ndimage.gaussian_filter(rng.normal(size=(size, size)), 1.2, mode="wrap")
    height = np.clip(ndimage.gaussian_filter(height, 1.0, mode="wrap") + 0.10 * fluff, 0.0, 1.0)
    right = (np.roll(height, -1, 1) - np.roll(height, 1, 1)) * 14.0
    up = (np.roll(height, 1, 0) - np.roll(height, -1, 0)) * 14.0
    normal = np.stack([-right, -up, np.ones_like(height)], -1)
    normal /= np.linalg.norm(normal, axis=-1, keepdims=True)
    return (height * 255).astype(np.uint8), ((normal * 0.5 + 0.5) * 255 + 0.5).astype(np.uint8)


def main(argv: list[str]) -> None:
    out = Path(argv[0])
    out.mkdir(parents=True, exist_ok=True)
    Image.fromarray(iris()).save(out / "iris.png")
    Image.fromarray(sclera()).save(out / "sclera.jpg", quality=95, subsampling=0)
    height, normal = knit()
    Image.fromarray(height).save(out / "knit_height.png")
    Image.fromarray(normal).save(out / "knit_normal.png")
    print("SHARED", *sorted(p.name for p in out.iterdir()))


if __name__ == "__main__":
    main(sys.argv[1:])
