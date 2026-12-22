"""Moire and shimmer on tile and debris: the small scene slices/shimmer (the pool's deck tile to the horizon, a wet
patch in the sun's glare, a field of thin litter), the camera creeping 2 mm a frame, with the analytic filter of
surface_filter.gdshaderinc off (the shaders as they were) and on (as shipped)."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

SCENE = "res://slices/shimmer/shimmer.tscn"
CREEP_M = 0.002
VIEWS = ("view_1_floor", "view_2_debris", "view_3_wet")
# The floor from about 5 m on: the whole frame's TSTAB is set by the tiles at the viewer's feet, which really do move
# a quarter of a pixel a frame here, and by the still sky.
FAR_FLOOR = (0.0, 0.22, 1.0, 0.5)
# TSTAB of that band as shipped, measured 2026-12-22 with llvmpipe at 640x360, medium preset (MSAA 2x + FXAA), 16
# frames, on the worn tile and the debris of PR 94 and 138. With the filter off: 0.9917, 0.9622, 0.9828.
SHIPPED = {"view_1_floor": 0.9964, "view_2_debris": 0.9799, "view_3_wet": 0.9929}
MARGIN = 0.0015  # another driver rounds differently; a third of the smallest gain


@pytest.mark.godot
@pytest.mark.render
def test_the_filter_steadies_the_floor_and_the_debris(settings: Settings, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AAA_RUBBLE_SCALE", "1")  # the debris is what is measured: all of it
    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(640, 360), quality="medium", scene=SCENE)["run_id"]
    reports: dict[tuple[str, str], dict[str, Any]] = {}
    try:
        for state, strength in (("off", "0.0"), ("on", "1.0")):
            platform.runs.request(
                run_id, {"op": "set", "node": "/root/Shimmer", "property": "surface_filter", "value": strength}
            )
            for view in VIEWS:
                reports[view, state] = platform.stability(run_id, view, frames=16, dolly=CREEP_M, region=FAR_FLOOR)
        log = platform.runs.request(run_id, {"op": "log"})
    finally:
        platform.runs.stop(run_id)
    print(
        json.dumps(
            {
                f"{view} {state}": [report["tstab"], report["mean_change"], report["sharpness"], report["region"]]
                for (view, state), report in reports.items()
            },
            indent=1,
        )
    )
    assert log["error_count"] == 0, log["errors"]
    for view in VIEWS:
        off, on = reports[view, "off"], reports[view, "on"]
        far_off, far_on = off["region"], on["region"]
        assert far_on["tstab"] >= SHIPPED[view] - MARGIN, view
        assert far_off["tstab"] < SHIPPED[view] - 2.0 * MARGIN, f"{view}: the shaders as they were shimmer more"
        # In plain levels, which SSIM's division by the local contrast hides: measured, 0.52 to 0.62 of the change is
        # left (the outlines of the debris, and the floor really moving).
        assert far_on["mean_change"] < 0.7 * far_off["mean_change"], view
        assert on["mean_change"] < 0.9 * off["mean_change"], view  # measured 0.76 to 0.82
        # The far floor keeps detail (puddles, stains, tiles): measured 0.85 to 0.88 of the aliased frame's gradients.
        assert far_on["sharpness"] > 0.75 * far_off["sharpness"], view
