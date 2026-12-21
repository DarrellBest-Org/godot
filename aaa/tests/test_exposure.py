"""AaaAutoExposure (addons/aaa_render/auto_exposure.gd), measured on exposure_check.gd's stages: the exposure it
applied is the wall's linear value in the frame over the wall's own linear value, in stops."""

from __future__ import annotations

import json
import math
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

WALL = (slice(160, 250), slice(10, 100))  # lower left: wall only, away from the window (upper right)


def _stops(picture: Path, wall_level: float) -> float:
    """The exposure applied to the wall, in stops, from the 8-bit sRGB frame."""
    srgb = np.asarray(Image.open(picture).convert("RGB"), np.float64)[WALL][..., 1].mean() / 255.0
    linear = srgb / 12.92 if srgb <= 0.04045 else ((srgb + 0.055) / 1.055) ** 2.4
    return math.log2(linear / wall_level)


@pytest.mark.godot
@pytest.mark.render
def test_auto_exposure_meters_past_windows_clamps_eases_and_snaps(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_render/exposure_check.gd", [str(tmp_path)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD EXPOSURE "))[len("BUILD EXPOSURE ") :])
    mid, dark = report["mid"], report["dark"]
    stops = {
        stage: _stops(tmp_path / f"{stage}.png", dark if stage in ("dark", "jump") else mid)
        for stage in report["stages"]
    }

    # The key's own brightness gets no correction (8-bit sRGB resolves about 0.03 stops here).
    assert abs(stops["mid"]) < 0.06, stops
    window = np.asarray(Image.open(tmp_path / "window.png").convert("L"), np.float64)
    assert window[40:80, 180:220].mean() > 250, "the window is in the window frame"
    # A window 50x the wall on 12 % of the frame barely moves the exposure: the meter leaves it out.
    assert abs(stops["window"] - stops["mid"]) < 0.1, stops
    # Two stops under the key: brightened, but only by the clamp's 1.5.
    assert abs(stops["dark"] - 1.5) < 0.06, stops
    # The wall back at the key without moving: one frame later the exposure is still well up (easing), and settled
    # 6 s later (speed 1: e^-6 of the gap left).
    assert stops["step_1"] > 0.5 and abs(stops["step_settled"]) < 0.06, stops
    # A jump with a darker wall in the same frame: snapped to the clamp at once, not eased.
    assert abs(stops["jump"] - 1.5) < 0.06, stops
    # Held: the mid wall and a camera jump, yet the exposure stays at the +1.5 it had; released, the next jump snaps.
    assert abs(stops["held"] - 1.5) < 0.06 and abs(stops["released"]) < 0.06, stops
    # The readout agrees with the frames: applied stops, the metered log2 luminance of the wall (scene light) and
    # the target the clamp allows.
    readouts = report["readouts"]
    print(json.dumps(readouts))
    for stage, applied, wall, target in [
        ("mid", 0.0, mid, 0.0),
        ("jump", 1.5, dark, 1.5),
        ("held", 1.5, mid, 0.0),
        ("released", 0.0, mid, 0.0),
    ]:
        readout = readouts[stage]
        assert readout["fresh"], (stage, readout)  # served this stage's request, not an older one
        assert abs(readout["exposure_stops"] - applied) < 0.02, (stage, readout)
        assert abs(readout["exposure_stops"] - stops[stage]) < 0.06, (stage, readout, stops[stage])
        assert abs(readout["metered_log2"] - math.log2(wall)) < 0.05, (stage, readout)
        assert abs(readout["target_stops"] - target) < 0.02, (stage, readout)
    assert readouts["held"]["hold"] and not readouts["released"]["hold"]
    # Godot's own auto exposure, same scenes: the window darkens the wall by more than a stop.
    stock_shift = stops["stock_window"] - stops["stock_mid"]
    assert stock_shift < -1.0, stops
    print(json.dumps({stage: round(value, 3) for stage, value in stops.items()}))
