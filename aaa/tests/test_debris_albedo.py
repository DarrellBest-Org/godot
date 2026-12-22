"""Debris must not be painted darker than real materials: soil at 2 % reflectance once left sunlit heaps black."""

from __future__ import annotations

import re
from pathlib import Path

ADDONS = Path(__file__).resolve().parents[1] / "game" / "addons"


def reflectance(shader: str, name: str) -> float:
    found = re.search(rf"{name} : source_color = vec3\(([^)]+)\)", (ADDONS / shader).read_text(encoding="utf-8"))
    assert found, f"{name} is not in {shader}"
    linear = [((float(c) + 0.055) / 1.055) ** 2.4 for c in found[1].split(",")]
    return sum(share * c for share, c in zip((0.2126, 0.7152, 0.0722), linear, strict=True))


def test_soil_is_no_darker_than_wet_mud_and_no_lighter_than_dry_sand() -> None:
    damp = reflectance("aaa_drift/drift_common.gdshaderinc", "grit_color")
    dry = reflectance("aaa_drift/drift_common.gdshaderinc", "dry_color")
    assert 0.05 < damp < dry < 0.35
    assert 0.05 < reflectance("aaa_rubble/rubble_common.gdshaderinc", "soil_color") < 0.35


def test_soaking_takes_about_half_the_light() -> None:
    source = (ADDONS / "aaa_rubble/rubble_common.gdshaderinc").read_text(encoding="utf-8")
    found = re.search(r"pow\(([\d.]+) \+ ([\d.]+) \* albedo", source)
    assert found, "the wetting law moved: update this test"
    floor, slope = float(found[1]), float(found[2])
    for dry in (0.1, 0.3, 0.6):
        assert 0.4 < floor + slope * dry < 0.7, f"a material of {dry} reflectance, soaked"
