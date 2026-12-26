"""The background energy and the camera's exposure scale the sky's light once, like the visible sky.

Stock Godot 4.7.2 counts both twice for the light and the reflections a sky gives (upstream issue 125139, closed as not
planned), so our engine differs from stock on purpose: docs/ENGINE.md, "Where our engine differs from stock". A uniform
sky of radiance 0.1 lights a grey ball (albedo 0.5) and a mirror ball, and every case is compared with the same scene at
energy 1. This runs only on an engine built from aaa/4.7: an official Godot build skips.
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

from aaa_platform.config import Settings

pytestmark = [pytest.mark.godot, pytest.mark.render]

SCRIPT = Path(__file__).parent / "gdscripts" / "sky_energy.gd"
SCENE = """[gd_scene load_steps=2 format=3]
[ext_resource type="Script" path="res://sky_energy.gd" id="1"]
[node name="Main" type="Node3D"]
script = ExtResource("1")
"""
SKY = 0.1


def _measure(settings: Settings, folder: Path, mode: str, renderer: str) -> dict[float, dict[str, float]]:
    version = subprocess.run([str(settings.godot), "--version"], capture_output=True, text=True, check=True).stdout
    if ".official" in version:
        pytest.skip("stock Godot counts the background energy twice (build the fork's aaa/4.7)")
    (folder / "project.godot").write_text('config_version=5\n[application]\nconfig/name="sky energy"\n')
    (folder / "main.tscn").write_text(SCENE)
    shutil.copy(SCRIPT, folder)
    screen = ["xvfb-run", "-a", "-s", "-screen 0 640x480x24"] if settings.display == "xvfb" else []
    command = [str(settings.godot), "--path", str(folder), "--rendering-method", renderer, "--resolution", "256x128"]
    run = subprocess.run(
        [*screen, *command, "main.tscn", "--", mode], capture_output=True, text=True, timeout=300, check=False
    )
    cases = [json.loads(line[5:]) for line in run.stdout.splitlines() if line.startswith("CASE ")]
    assert len(cases) == 3, run.stdout + run.stderr
    return {case["energy"]: case for case in cases}


@pytest.mark.parametrize(
    ("mode", "renderer"),
    [
        ("sky", "forward_plus"),
        ("sky", "mobile"),
        ("sky", "gl_compatibility"),
        ("half", "forward_plus"),  # a sky shader that draws part of itself at half resolution
        ("fog", "forward_plus"),  # aerial perspective takes the fog's colour from the sky
        ("volfog", "forward_plus"),
        ("sdfgi", "forward_plus"),
        ("probe", "forward_plus"),
    ],
)
def test_the_energy_scales_every_kind_of_sky_light_once(
    settings: Settings, tmp_path: Path, mode: str, renderer: str
) -> None:
    cases = _measure(settings, tmp_path, mode, renderer)
    for energy in (2.0, 0.5):
        for part in ("sky", "grey", "mirror", "bake"):  # bake: the sky the lightmapper is given
            # 8-bit frames: a step is about 3% at these levels.
            assert cases[energy][part] == pytest.approx(energy * cases[1.0][part], rel=0.08, abs=0.002), (part, cases)


@pytest.mark.parametrize("mode", ["probe_sweep", "probe_only"])
def test_probes_read_the_first_sky_and_relight_in_one_sweep(settings: Settings, tmp_path: Path, mode: str) -> None:
    cases = _measure(settings, tmp_path, mode, "forward_plus")
    # The first probe sees a filled radiance map, even on the very first draw.
    assert cases[1.0]["first"] == pytest.approx(SKY, rel=0.02), cases
    for energy in (1.0, 2.0, 0.5):
        for limit in ("low", "high"):
            assert cases[energy][limit] == pytest.approx(energy * SKY, rel=0.02), cases


def test_the_camera_exposure_scales_sky_light_once(settings: Settings, tmp_path: Path) -> None:
    case = _measure(settings, tmp_path, "exposure", "forward_plus")[1.0]  # exposure 2
    assert case["sky"] == pytest.approx(2.0 * SKY, rel=0.05), case
    _lights_like_the_sky(case)


@pytest.mark.parametrize("renderer", ["forward_plus", "mobile"])
def test_physical_light_units_scale_sky_light_once(settings: Settings, tmp_path: Path, renderer: str) -> None:
    for case in _measure(settings, tmp_path, "physical", renderer).values():
        _lights_like_the_sky(case)


def _lights_like_the_sky(case: dict[str, float]) -> None:
    assert case["mirror"] == pytest.approx(case["sky"], rel=0.08, abs=0.002), case
    assert case["grey"] == pytest.approx(0.5 * case["sky"], rel=0.08, abs=0.002), case


@pytest.mark.parametrize("renderer", ["forward_plus", "gl_compatibility"])
def test_the_light_follows_an_energy_raised_from_zero(settings: Settings, tmp_path: Path, renderer: str) -> None:
    """Upstream issue 111214: the sky came back, its light stayed black."""
    cases = _measure(settings, tmp_path, "stale", renderer)
    assert cases[0.0]["grey"] == 0.0
    for energy in (1.0, 2.0):
        _lights_like_the_sky(cases[energy])
