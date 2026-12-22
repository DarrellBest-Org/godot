"""Volumetric fog multiple scattering (R8, T8): Environment.volumetric_fog_multiple_scattering adds octaves of
scattering to the froxel pass, so fog in a lamp's shadow is no longer pitch black. Measured on
fog_scatter_check.gd's frames: a wall puts the right half of the view in the lamp's shadow. Needs the fork's engine
(aaa/4.7); on a stock Godot the property is absent and the test skips."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

REFERENCE = Path(__file__).parent / "data" / "fog_ms0_stock_4.7.2.png"


@pytest.mark.godot
@pytest.mark.render
def test_multiple_scattering_lights_the_shadowed_fog(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_render/fog_scatter_check.gd", [str(tmp_path)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD FOGMS "))[len("BUILD FOGMS ") :])
    if not report["engine_has_ms"]:
        pytest.skip("this engine has no volumetric_fog_multiple_scattering (build the fork's aaa/4.7)")

    def load(name: str) -> np.ndarray:
        return np.asarray(Image.open(tmp_path / f"{name}.png").convert("L"), np.float64)

    wall = {name: load(name) for name in ("ms0", "ms50", "ms100")}
    open_ = {name: load(f"open_{name}") for name in ("ms0", "ms50", "ms100")}
    shadow = {name: float(frame[:, 480:].mean()) for name, frame in wall.items()}
    lit = {name: float(frame[:, :160].mean()) for name, frame in wall.items()}
    # How much of the unshadowed fog's light survives in the shadow, same region with the wall hidden.
    kept = {name: shadow[name] / float(open_[name][:, 480:].mean()) for name in wall}
    # Single scattering: the fog behind the wall is black. Measured (llvmpipe, 640x360): 0.0, 21.3, 38.8 of 255.
    assert shadow["ms0"] < 1.0, shadow
    assert shadow["ms50"] > 10.0 and shadow["ms100"] > shadow["ms50"], shadow
    # Shadows are filled, not erased: the shadowed fog never gets as bright as the same fog in the open
    # (kept: 0.0, 0.41, 0.59 measured).
    assert kept["ms50"] < 0.6 and kept["ms100"] < 0.75, kept
    # The lit side gains too, and never loses.
    assert lit["ms0"] < lit["ms50"] < lit["ms100"], lit

    # Strength 0 is stock Godot: this frame, downsampled 4x, against the one stock 4.7.2 rendered (the full frames were
    # bit identical on the same llvmpipe; the tolerance leaves room for another driver).
    reference = np.asarray(Image.open(REFERENCE).convert("RGB"), np.float64)
    small = np.asarray(Image.open(tmp_path / "ms0.png").convert("RGB").resize((160, 90), Image.BOX), np.float64)
    assert np.abs(small - reference).mean() < 2.0
