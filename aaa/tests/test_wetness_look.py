"""What the wetness shader draws (wetness.gdshaderinc) on a floor whose water level rises from 24 mm under the glaze to
8 mm over it, measured by wetness_check.gd's frames, and where AaaFloatingDebris puts its pieces."""

from __future__ import annotations

import json
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.fixture(scope="module")
def report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    out = tmp_path_factory.mktemp("wetness")
    lines = Platform(Settings.load()).build("res://addons/aaa_water/wetness_check.gd", [str(out)], rendered=True)[
        "lines"
    ]
    line = next(x for x in lines if x.startswith("BUILD WETNESS "))
    found: dict[str, Any] = json.loads(line.removeprefix("BUILD WETNESS "))
    return found


@pytest.mark.godot
@pytest.mark.render
def test_standing_water_reflects_by_fresnel_and_dry_floor_does_not(report: dict[str, Any]) -> None:
    assert report["flooded_reflection"] == pytest.approx(report["flooded_fresnel"], rel=0.15), report
    assert report["dry_reflection"] < 0.1 * report["flooded_reflection"], report


@pytest.mark.godot
@pytest.mark.render
def test_an_orthographic_capture_stores_no_mirror_image(report: dict[str, Any]) -> None:
    # The engine's ray tracing surface cache captures materials that way (R7).
    assert report["orthographic_reflection"] == 0.0, report


@pytest.mark.godot
@pytest.mark.render
def test_joints_fill_before_the_glaze_goes_under(report: dict[str, Any]) -> None:
    assert report["joint_pixels"] > 100, report
    # The strip lies 0.6 to 1.6 mm below the glaze: joints 2 mm deep hold water there (0.35 measured, their
    # softened edges included), the glaze none (0.0001).
    assert report["joint_sheet"] > 0.2, report
    assert report["glaze_sheet"] < 0.01, report


@pytest.mark.godot
@pytest.mark.render
def test_water_darkens_the_floor_and_strength_zero_changes_nothing(report: dict[str, Any]) -> None:
    assert report["flooded_albedo"] < 0.8 * report["dry_albedo"], report
    assert report["off_reflection"] == 0.0, report
    assert report["off_albedo"] == pytest.approx(0.5, abs=0.01), report


@pytest.mark.godot
@pytest.mark.render
def test_floating_debris_lies_on_water_gathers_at_the_shore_and_repeats(report: dict[str, Any]) -> None:
    assert report["floating"] > 20, report
    assert report["floating_least_depth"] >= 0.0012, report
    assert report["floating_repeats"], report
    assert report["floating_shore_share"] > 0.4, report  # the shore is a quarter of the water's area here
