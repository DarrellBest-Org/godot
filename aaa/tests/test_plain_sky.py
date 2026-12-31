"""A plain-colour sky lights a scene with the colour it shows.

Stock Godot 4.7.2 gives SDFGI the environment's background colour without converting it from sRGB, so a mid grey-blue
sky lights about 1 stop too brightly and with the wrong tint, and our ProbeGIVolume copied that (issue 511). The clear
colour was always converted. A grey ball of albedo 0.5 under each of them must show half the sky, channel by channel.
This runs only on an engine built from aaa/4.7: an official Godot build skips.
"""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import pytest

from aaa_platform.config import Settings

pytestmark = [pytest.mark.godot, pytest.mark.render]

SCRIPT = Path(__file__).parent / "gdscripts" / "plain_sky.gd"
SCENE = """[gd_scene load_steps=2 format=3]
[ext_resource type="Script" path="res://plain_sky.gd" id="1"]
[node name="Main" type="Node3D"]
script = ExtResource("1")
"""
SOURCES = ["color", "clear_color"]
SKY = [0.1706, 0.2633, 0.4480]  # plain_sky.gd's SKY, Color(0.45, 0.55, 0.7), in linear light.
ALBEDO = 0.5
TOLERANCE = {"probes": 0.08, "sdfgi": 0.2}  # SDFGI is about 14% too bright here whatever the sky's colour space.


def _measure(settings: Settings, folder: Path, method: str) -> dict[str, dict[str, list[float]]]:
    version = subprocess.run([str(settings.godot), "--version"], capture_output=True, text=True, check=True).stdout
    if ".official" in version:
        pytest.skip("stock Godot reads the colour as linear light (build the fork's aaa/4.7)")
    (folder / "project.godot").write_text('config_version=5\n[application]\nconfig/name="plain sky"\n')
    (folder / "main.tscn").write_text(SCENE)
    shutil.copy(SCRIPT, folder)
    screen = ["xvfb-run", "-a", "-s", "-screen 0 640x480x24"] if settings.display == "xvfb" else []
    command = [str(settings.godot), "--path", str(folder), "--rendering-method", "forward_plus"]
    run = subprocess.run(
        [*screen, *command, "--resolution", "256x128", "main.tscn", "--", method],
        capture_output=True,
        text=True,
        timeout=300,
        check=False,
    )
    log = run.stdout + run.stderr
    assert run.returncode == 0, log
    cases = [json.loads(line[5:]) for line in run.stdout.splitlines() if line.startswith("CASE ")]
    assert [case["source"] for case in cases] == SOURCES, log
    for case in cases:
        assert case["sky"] == pytest.approx(SKY, rel=0.02), f"the scene did not draw its sky: {case}\n{log}"
        assert min(case["ball"]) > 0.01, f"the ball is black: {case}\n{log}"
    return {case["source"]: case for case in cases}


@pytest.mark.parametrize("method", ["probes", "sdfgi"])
def test_a_plain_sky_lights_with_the_colour_it_shows(settings: Settings, tmp_path: Path, method: str) -> None:
    cases = _measure(settings, tmp_path, method)
    for case in cases.values():
        expected = [ALBEDO * channel for channel in case["sky"]]
        assert case["ball"] == pytest.approx(expected, rel=TOLERANCE[method]), cases
    assert cases["color"]["ball"] == pytest.approx(cases["clear_color"]["ball"], rel=0.03), cases
