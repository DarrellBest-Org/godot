"""POP at a mesh's automatic LOD switches (G1, `aaa lod-pop`): the switches are found and scored against the same
frames at full detail."""

from __future__ import annotations

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

pytestmark = [pytest.mark.godot, pytest.mark.render]

BARREL = "res://assets/polyhaven/Barrel_02/Barrel_02_1k.gltf"  # imported with meshes/generate_lods=true


def test_a_barrel_switches_lod_on_the_dolly_and_each_switch_is_scored(settings: Settings, tmp_path) -> None:
    report = Platform(settings).lod_pop(BARREL, out=str(tmp_path / "barrel"))
    print("LODPOP", {key: report[key] for key in ("pop", "full_detail_pop", "worst_switch_drop", "triangles")})
    print("LODPOP switches", report["switches"])
    assert report["switches"], "Godot's default 1 px threshold swaps the barrel's LOD within 24 radii"
    triangles = report["triangles"]
    assert triangles["last"] < triangles["first"] == triangles["full_detail_first"] == triangles["full_detail_last"]
    for switch in report["switches"]:
        assert switch["triangles"][1] < triangles["first"] and switch["switch_drop"] >= 0
    # Measured (RTX 3080, 2026-12-21): one switch, 2688 -> 1344 triangles at 7.4 radii, switch_drop 0.00036. The
    # run's POP (0.067) is the same with LODs off: the worst pair is not a LOD swap (the sun's shadow cascades on
    # the dolly), which is why each switch is scored against the same pair at full detail.
    assert report["worst_switch_drop"] <= 0.02, "G1's budget: POP 0.02 or less at a switch"
    assert 0 <= report["pop"] < 0.2 and 0 <= report["full_detail_pop"] < 0.2


def test_lod_pop_refuses_a_threshold_that_turns_lods_off(settings: Settings) -> None:
    for threshold in (0, float("nan"), float("inf")):
        with pytest.raises(AaaError):
            Platform(settings).lod_pop(BARREL, threshold=threshold)
