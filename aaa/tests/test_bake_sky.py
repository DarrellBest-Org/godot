"""Sky light in a lightmap bake comes from the same side as the real-time sky light.

A sphere under a panorama sky that is bright in one quarter of its azimuth only, turned by a yaw, is baked through
the editor (addons/aaa_bake) and drawn twice from above: with its lightmap, and without it (real-time sky light,
the same radiance the visible sky uses). The bright side of the sphere should point the same way in both.

Measured on Godot 4.7.2 (RTX 3080, 2026-12-21): the baked bright side is turned -174 +/- 1.5 degrees from the
real-time one at every yaw tried (0, 45, 90, 180, 270), and the visible sky agrees with the real-time sphere. So
the lightmapper's environment is turned about 180 degrees about +Y (a constant turn, not the yaw applied twice,
which BACKLOG suspected). Marked xfail(strict): when an engine fix lands this test passes and fails the suite, so
the mark is removed and the pool rebaked.
"""

from __future__ import annotations

import dataclasses
import math
import shutil
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.godot import Godot

pytestmark = [pytest.mark.godot, pytest.mark.render]

ADDON = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_bake"
PROJECT = """config_version=5

[application]

config/name="sky turn"

[editor_plugins]

enabled=PackedStringArray("res://addons/aaa_bake/plugin.cfg")
"""
SHOT = """extends SceneTree
func _init() -> void:
	var folder: String = OS.get_cmdline_user_args()[0]
	var level := (load("res://level.tscn") as PackedScene).instantiate()
	root.add_child(level)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 1.2
	level.add_child(camera)
	camera.look_at_from_position(Vector3(0, 5, 0), Vector3.ZERO, Vector3(0, 0, -1))  # screen up is -Z
	for i in 240:  # shaders compile and the sky's radiance is drawn
		await process_frame
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(folder + "/baked.png")
	level.get_node("LightmapGI").queue_free()
	for i in 60:
		await process_frame
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(folder + "/realtime.png")
	quit()
"""


def _scene(yaw_degrees: float) -> str:
    # bounces = 1: the lightmapper gathers the environment in its bounce pass; with 0 the sky adds nothing.
    return f"""[gd_scene format=3]

[ext_resource type="Texture2D" path="res://sky.png" id="1"]

[sub_resource type="PanoramaSkyMaterial" id="p"]
panorama = ExtResource("1")

[sub_resource type="Sky" id="s"]
sky_material = SubResource("p")

[sub_resource type="Environment" id="e"]
background_mode = 2
sky = SubResource("s")
sky_rotation = Vector3(0, {math.radians(yaw_degrees):.6f}, 0)
ambient_light_source = 3
reflected_light_source = 2
tonemap_mode = 0

[sub_resource type="SphereMesh" id="m"]
add_uv2 = true
radial_segments = 64
rings = 32

[node name="Level" type="Node3D"]

[node name="WorldEnvironment" type="WorldEnvironment" parent="."]
environment = SubResource("e")

[node name="Ball" type="MeshInstance3D" parent="."]
mesh = SubResource("m")

[node name="LightmapGI" type="LightmapGI" parent="."]
quality = 1
bounces = 1
texel_scale = 8.0
"""


def _bright_side(path: Path) -> float:
    """Screen angle (degrees, counter-clockwise from +X) of the sphere's brightness-weighted side."""
    image = np.asarray(Image.open(path).convert("L"), dtype=np.float64)
    height, width = image.shape
    ys, xs = np.mgrid[0:height, 0:width]
    dx, dy = xs - width / 2, height / 2 - ys
    radius = np.hypot(dx, dy) / (height / 1.2 * 0.5)  # the sphere's radius 0.5 in a 1.2-high view
    ring = (radius > 0.3) & (radius < 0.95)
    weight = image[ring] ** 2
    return math.degrees(math.atan2((weight * dy[ring]).sum(), (weight * dx[ring]).sum()))


@pytest.mark.xfail(strict=True, reason="Godot 4.7.2's lightmapper turns the environment about 180 degrees")
def test_baked_sky_light_comes_from_the_same_side_as_the_real_time_sky_light(
    settings: Settings, tmp_path: Path
) -> None:
    project = tmp_path / "sky_turn"
    shutil.copytree(ADDON, project / "addons" / "aaa_bake")
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    sky = np.zeros((128, 256, 3), dtype=np.uint8)
    sky[:64, :64] = 255  # one quarter of the azimuth, upper half only: everything else is black
    Image.fromarray(sky).save(project / "sky.png")
    (project / "level.tscn").write_text(_scene(90.0), encoding="utf-8")
    (project / "shot.gd").write_text(SHOT, encoding="utf-8")
    godot = Godot(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    godot.import_assets()
    assert godot.bake("res://level.tscn")["ok"]
    godot.run_script("res://shot.gd", [str(project)], rendered=True)
    real_time, baked = _bright_side(project / "realtime.png"), _bright_side(project / "baked.png")
    turn = (baked - real_time + 180.0) % 360.0 - 180.0
    print("SKY TURN real-time", round(real_time, 1), "baked", round(baked, 1), "turn", round(turn, 1))
    assert abs(turn) < 20.0, f"baked sky light is turned {turn:.1f} degrees from the real-time sky light"
