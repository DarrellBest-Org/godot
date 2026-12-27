"""Debris must not be painted darker than real materials: soil at 2 % reflectance once left sunlit heaps black."""

from __future__ import annotations

import re
from pathlib import Path

ADDONS = Path(__file__).resolve().parents[1] / "game" / "addons"


def reflectance(shader: str, name: str) -> float:
    found = re.search(rf"{name} : source_color = vec3\(([^)]+)\)", (ADDONS / shader).read_text(encoding="utf-8"))
    assert found, f"{name} is not in {shader}"
    return linear_luminance(found[1])


def linear_luminance(srgb: str) -> float:
    linear = [((float(c) + 0.055) / 1.055) ** 2.4 for c in srgb.split(",")[:3]]
    return sum(share * c for share, c in zip((0.2126, 0.7152, 0.0722), linear, strict=True))


# Measured ranges: engineeringtoolbox.com, "Light - Material Reflecting Factor". Dry soil 22 to 34 %, dark wet soil 7 to
# 14 %, rough concrete 20 to 30 %.
def test_dry_soil_is_as_pale_as_real_dry_soil() -> None:
    assert 0.2 < reflectance("aaa_drift/drift_common.gdshaderinc", "dry_color") < 0.34
    assert 0.2 < reflectance("aaa_rubble/rubble_common.gdshaderinc", "soil_color") < 0.34


def test_damp_soil_is_no_darker_than_real_wet_soil() -> None:
    assert 0.07 < reflectance("aaa_drift/drift_common.gdshaderinc", "grit_color") < 0.14


def test_litter_lies_in_the_same_soil_as_the_rubble() -> None:
    source = (ADDONS / "aaa_litter/litter_field.gd").read_text(encoding="utf-8")
    found = re.search(r"var soil_color := Color\(([^)]+)\)", source)
    assert found
    assert abs(linear_luminance(found[1]) - reflectance("aaa_rubble/rubble_common.gdshaderinc", "soil_color")) < 0.01


def test_the_pool_s_concrete_is_as_pale_as_real_concrete() -> None:
    scene = (ADDONS.parent / "slices/pool/pool.tscn").read_text(encoding="utf-8")
    colors = re.findall(r"^concrete_color = Color\(([^)]+)\)", scene, re.MULTILINE)
    assert colors
    assert all(0.2 < linear_luminance(color) < 0.3 for color in colors)


def test_soaking_takes_about_half_the_light() -> None:
    source = (ADDONS / "aaa_rubble/rubble_common.gdshaderinc").read_text(encoding="utf-8")
    found = re.search(r"pow\(([\d.]+) \+ ([\d.]+) \* albedo", source)
    assert found, "the wetting law moved: update this test"
    floor, slope = float(found[1]), float(found[2])
    for dry in (0.1, 0.3, 0.6):
        assert 0.4 < floor + slope * dry < 0.7, f"a material of {dry} reflectance, soaked"
