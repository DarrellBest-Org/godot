"""AaaLens (addons/aaa_render/lens.gd): anamorphic streaks, chromatic aberration and film grain, each measured on
lens_check.gd's test frames. The scene: grey background (sRGB 0.5), a lamp at pixel (128, 179), a white bar centred at
column 230 (rows 39-115), orthographic, 25.6 pixels a metre, 256 x 256."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

LAMP = (179, 128)  # row, column
BAR_ROW = 77
POISON_ROW, POISON_COLUMN = 51, 51  # the infinite-colour box at (-3, 3)
SKY = (slice(0, 30), slice(0, 100))  # plain background, away from the lamp and the bar


def _centroid(profile: np.ndarray, background: float) -> float:
    weight = np.clip(profile - background, 0.0, None)
    return float((weight * np.arange(profile.size)).sum() / weight.sum())


@pytest.mark.godot
@pytest.mark.render
def test_lens_streaks_fringes_and_grain(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_render/lens_check.gd", [str(tmp_path)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD LENS "))[len("BUILD LENS ") :])
    frames = {
        Path(name).stem: np.asarray(Image.open(tmp_path / name).convert("RGB"), np.float64) for name in report["files"]
    }
    off = frames["off"]

    # Everything at 0: the frame is untouched, bit for bit.
    assert np.array_equal(frames["zero"], off)

    # Streaks: the lamp's light runs sideways along its row, not up or down, and it is blue.
    streak = frames["streak"] - off
    row, column = LAMP
    sideways = [streak[row, column + dx].mean() for dx in (-60, 60)]
    upright = [np.abs(streak[row + dy, column]).max() for dy in (-40, 40)]
    assert min(sideways) > 5.0, sideways
    assert max(upright) <= 1.0, upright
    assert streak[row, column + 60, 2] > streak[row, column + 60, 0], "anamorphic streaks are tinted blue"
    # A lamp 100x brighter (a sun glint) throws no more streak than the cap allows: same as the 40x lamp, whose
    # 36 above the threshold is already over the cap of 4. Uncapped it was 100x the light (clipped white).
    hot = frames["streak_hot"] - off
    capped, hotter = streak[row, column + 60].mean(), hot[row, column + 60].mean()
    assert abs(hotter - capped) <= 0.1 * capped + 1.0, (hotter, capped)
    print(json.dumps({"streak_60px": [float(v) for v in streak[row, column + 60]], "hot_60px": hotter}))
    # An infinite pixel (the box at (-3, 3): row 51, column 51; the old bright pass made it NaN) throws no streak:
    # beside it the frame is the plain streak frame (review on PR 16). Without the guard the row changed by 127.
    nan_streak = np.abs(
        frames["streak_nan"][POISON_ROW, POISON_COLUMN + 60] - frames["streak"][POISON_ROW, POISON_COLUMN + 60]
    )
    nan_left = np.abs(
        frames["streak_nan"][POISON_ROW, POISON_COLUMN - 40] - frames["streak"][POISON_ROW, POISON_COLUMN - 40]
    )
    print(json.dumps({"nan_row_change": [float(nan_streak.max()), float(nan_left.max())]}))
    assert max(nan_streak.max(), nan_left.max()) <= 1.0

    # Chromatic aberration grows outward from the centre: at the bar, 102 px right of it, red sits about 1 px
    # farther right and blue 1 px farther left (k = 0.01); at the lamp, 51 px straight below the centre, the shift
    # is downward and half as big.
    fringed = frames["aberration"]
    bar = slice(200, 256)
    red = _centroid(fringed[BAR_ROW, bar, 0], off[0, 0, 0])
    blue = _centroid(fringed[BAR_ROW, bar, 2], off[0, 0, 2])
    assert 1.5 <= red - blue <= 2.6, (red, blue)
    down = slice(150, 210)
    lamp_red = _centroid(fringed[down, column, 0], off[0, 0, 0])
    lamp_blue = _centroid(fringed[down, column, 2], off[0, 0, 2])
    assert 0.6 <= lamp_red - lamp_blue <= 1.4, (lamp_red, lamp_blue)
    across_red = _centroid(fringed[row, 100:156, 0], off[0, 0, 0])
    across_blue = _centroid(fringed[row, 100:156, 2], off[0, 0, 2])
    assert abs(across_red - across_blue) < 0.3, "no sideways shift straight below the centre"

    # Grain: noise of the asked spread in stops (grain 0.1 times the triangular noise's 0.408 = 0.041), measured
    # in linear light on the flat background; brightness kept; new every frame unless held.
    def stops(picture: np.ndarray) -> np.ndarray:
        srgb = picture[SKY][..., 1] / 255.0
        linear = np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4)
        return np.log2(linear / linear.mean())

    assert off[SKY].std() < 0.01
    spread = float(stops(frames["grain_a"]).std())
    assert 0.03 <= spread <= 0.055, spread
    assert abs(frames["grain_a"][SKY].mean() - off[SKY].mean()) < 1.0
    assert not np.array_equal(frames["grain_a"], frames["grain_b"]), "animated grain changes every frame"
    assert np.array_equal(frames["still_a"], frames["still_b"]), "held grain does not"
    assert not np.array_equal(frames["still_a"], off)


@pytest.mark.godot
@pytest.mark.render
def test_lens_film_look(settings: Settings, tmp_path: Path) -> None:
    """Halation glows red-orange around the lamp, both ways (the streaks only go sideways); the vignette darkens the
    corners and leaves the centre; split toning moves hue only (the grey background keeps its brightness, the white bar
    turns warm)."""
    lines = Platform(settings).build("res://addons/aaa_render/lens_check.gd", [str(tmp_path)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD LENS "))[len("BUILD LENS ") :])
    frames = {
        Path(name).stem: np.asarray(Image.open(tmp_path / name).convert("RGB"), np.float64) for name in report["files"]
    }
    off = frames["off"]
    row, column = LAMP

    glow = frames["halation"] - off
    near = [glow[row + dy, column] for dy in (-30, 30)] + [glow[row, column + dx] for dx in (-30, 30)]
    assert all(v[0] > 3.0 for v in near), near
    assert all(v[0] > v[2] * 1.5 for v in near), "halation is red-orange, not white"
    assert glow[row - 30, column].mean() > 3.0, "it glows up and down too"
    assert np.abs(glow[SKY]).max() <= 1.0, "far from any light nothing changes"
    print(json.dumps({"halation_30px_rgb": [float(v) for v in glow[row, column + 30]]}))

    vignette = frames["vignette"]
    assert abs(vignette[128, 128].mean() - off[128, 128].mean()) <= 1.0, "the centre is untouched"
    assert vignette[3, 3].mean() < off[3, 3].mean() * 0.6, "the corner loses most of its light"

    tone = frames["tone"]
    grey = off[SKY].mean(axis=(0, 1))
    toned = tone[SKY].mean(axis=(0, 1))
    # The background (linear 0.21) is a touch over middle grey (0.18): about 55 % highlight tint, so slightly warm.
    assert toned[0] >= toned[2], "mid grey leans a touch to the highlight colour"
    bar_tone = tone[BAR_ROW, 230]
    assert bar_tone[0] - bar_tone[2] >= 10.0, "the white bar (2.5 stops over grey) takes the warm highlight tint"
    assert abs(off[BAR_ROW, 230][0] - off[BAR_ROW, 230][2]) < 1.0
    assert abs(toned.mean() - grey.mean()) <= 0.06 * grey.mean() + 1.0, "luminance stays"
    assert abs(grey[0] - grey[2]) < 1.0
