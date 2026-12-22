"""AaaWaterSurface (addons/aaa_water): the shader's answers against the physics, measured on water_check.gd's frames
(linear HDR, unlit scenes): Beer-Lambert absorption, Fresnel reflectance, the energy of the caustics, foreground
rejection in the refraction, and the mirror and caustic receivers being claimed and released. The test slice
(slices/water_test) is built and its scene checked too."""

from __future__ import annotations

import json
import math
import re
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

IOR = 1.333


def exact_fresnel(degrees: float) -> float:
    """Unpolarised reflectance, from Snell's law and the s and p amplitude ratios (not the shader's form of it)."""
    incidence = math.radians(degrees)
    refracted = math.asin(math.sin(incidence) / IOR)
    ci, ct = math.cos(incidence), math.cos(refracted)
    s = (ci - IOR * ct) / (ci + IOR * ct)
    p = (IOR * ci - ct) / (IOR * ci + ct)
    return (s * s + p * p) / 2


@pytest.fixture(scope="module")
def report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    """One run of water_check.gd for every test here."""
    out = tmp_path_factory.mktemp("water")
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv("AAA_ROOT", str(Path(__file__).resolve().parents[1]))
        patch.setenv("AAA_ARTIFACTS", str(out))
        platform = Platform(Settings.load())
    lines = platform.build("res://addons/aaa_water/water_check.gd", [str(out)], rendered=True)["lines"]
    marker = "BUILD WATER "
    found: dict[str, Any] = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])
    print(json.dumps(found, indent=1))
    return found


@pytest.mark.godot
@pytest.mark.render
def test_absorption_follows_beer_lambert(report: dict[str, Any]) -> None:
    measured = report["absorption"]
    entering = 1 - exact_fresnel(0)
    for depth, colour in zip(measured["depths"], measured["colours"], strict=True):
        for channel, absorption in zip(colour, measured["absorption"], strict=True):
            expected = measured["gain"] * entering * math.exp(-absorption * depth)
            assert channel == pytest.approx(expected, rel=0.01), (depth, colour)


@pytest.mark.godot
@pytest.mark.render
def test_reflectance_is_fresnels(report: dict[str, Any]) -> None:
    measured = report["fresnel"]
    for angle, mirror, sky in zip(measured["angles"], measured["mirror"], measured["sky"], strict=True):
        exact = exact_fresnel(angle)
        assert mirror == pytest.approx(exact, rel=0.02, abs=0.002), (angle, exact)
        # Without a mirror the engine adds the sky by Schlick's fit, which the shader corrects for.
        assert sky == pytest.approx(exact, rel=0.03, abs=0.002), (angle, exact)


@pytest.mark.godot
@pytest.mark.render
def test_caustics_move_light_but_make_none(report: dict[str, Any]) -> None:
    measured = report["caustics"]
    for depth, mean in zip(measured["depths"], measured["mean"], strict=True):
        assert mean == pytest.approx(measured["entering"], rel=0.05), depth
    # And they are caustics: contrast grows from almost none at 10 cm, with peaks well over the mean further down.
    assert measured["deviation"][0] < measured["deviation"][2]
    assert max(measured["peak"]) > 2.0


@pytest.mark.godot
@pytest.mark.render
def test_refraction_leaves_out_what_stands_in_front(report: dict[str, Any]) -> None:
    measured = report["foreground"]
    assert measured["patched"], "the control still has the rejection in it"
    assert measured["naive"] > 200, "without the rejection the post smears into the water"
    assert measured["kept"] <= measured["naive"] * 0.02, measured


@pytest.mark.godot
@pytest.mark.render
def test_receivers_are_claimed_and_released(report: dict[str, Any]) -> None:
    held = {"mirror_strength": 1.0, "mirror_receivers": 1, "caustic_layers": 6, "caustic_receivers": 1}
    dropped = {"mirror_strength": 0.0, "mirror_receivers": 0, "caustic_layers": 0, "caustic_receivers": 0}
    measured = report["receivers"]
    assert measured["before"] == held
    assert measured["after"] == dropped
    assert measured["again"] == held
    assert measured["mirror_off"]["mirror_strength"] == 0.0
    assert measured["other_receivers"] == 1


@pytest.mark.godot
def test_slice_is_what_its_script_builds(settings: Settings) -> None:
    scene = settings.project / "slices" / "water_test" / "water_test.tscn"
    committed = scene.read_bytes()
    try:
        lines = Platform(settings).build("res://slices/water_test/build_water_test.gd")["lines"]
        built = scene.read_text(encoding="utf-8")
    finally:
        scene.write_bytes(committed)
    assert any(line.startswith("BUILD OK") for line in lines), lines
    assert built.count('groups=["aaa_view"]') == 5
    ids = re.compile(r" unique_id=\d+")  # the engine draws these at random on every save
    assert ids.sub("", built) == ids.sub("", committed.decode("utf-8")), "rebuild and commit the scene"
