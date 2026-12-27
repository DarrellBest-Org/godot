"""AaaShadowTuning (addons/aaa_render/shadow_tuning.gd) on real assets (slices/contact/assets_check.gd): a railing, a
fence, a ladder, a rack, a crate, chairs and plants under a low sun with the pool's shadow settings. The truth is the
same view with a 16384 shadow map fitted to it. Each case is its own process (the engine's contact-shadow setting makes
frames depend on what ran before)."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

SCRIPT = "res://slices/contact/assets_check.gd"
CASES = {
    "off": {"msaa": 0},
    "tight": {"msaa": 0, "tight": True},
    "reference": {"msaa": 0, "reference": True},
}


def _linear(path: Path) -> np.ndarray:
    srgb = np.asarray(Image.open(path).convert("RGB"), np.float32) / 255.0
    linear = np.where(srgb <= 0.04045, srgb / 12.92, ((srgb + 0.055) / 1.055) ** 2.4)
    return np.asarray(linear.mean(2))


@pytest.mark.godot
@pytest.mark.render
def test_shadow_tuning_is_closer_to_a_big_shadow_map(settings: Settings, tmp_path: Path) -> None:
    for name, case in CASES.items():
        Platform(settings).build(SCRIPT, [str(tmp_path / f"{name}.png"), json.dumps(case)], rendered=True)
    frames = {name: _linear(tmp_path / f"{name}.png") for name in CASES}

    # Shadow pixels: where the reference differs from no tuning by more than 0.01.
    mask = np.abs(frames["reference"] - frames["off"]) > 0.01
    assert mask.sum() > 1000
    error = {name: float(np.abs(frames[name] - frames["reference"])[mask].mean()) for name in ("off", "tight")}
    # Measured 0.0435 and 0.0197 on llvmpipe at 960x540; ask for a clear gain, not the exact number.
    assert error["tight"] < 0.7 * error["off"]
