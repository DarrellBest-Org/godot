"""Sky light in a lightmap bake comes from the same side as the real-time sky light.

A sphere under a panorama sky that is bright in one quarter of its azimuth only, turned by a yaw, is baked through
the editor (addons/aaa_bake) and drawn twice from above: with its lightmap, and without it (real-time sky light,
the same radiance the visible sky uses). The bright side of the sphere should point the same way in both.

Godot 4.7's lightmapper samples the environment 180 degrees off about the sky's Y axis (fixed upstream in 4.8 by
https://github.com/godotengine/godot/commit/1333bd6012), so aaa_bake turns the scene's sky by the other half for the
bake and turns it back before saving. Without that the baked bright side was -174 +/- 1.5 degrees from the real-time
one at all five yaws (stock 4.7.2, 2026-12-21). The tilted case fails when the half turn is added in the world's
frame instead of the sky's: for yaws alone the two are the same. Only azimuth is measured (the view is from above).
"""

from __future__ import annotations

import dataclasses
import math
import re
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
	for i in 240:  # shaders compile and the sky's radiance is drawn (about 4 s; 30 frames gave a black first image)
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


def _scene(rotation: tuple[float, float, float]) -> str:
    x, y, z = (math.radians(degrees) for degrees in rotation)
    # bounces = 1: with 0 the baked lightmap came out all zeros (its EXR's max texel 0.0, measured 2026-12-21).
    return f"""[gd_scene format=3]

[ext_resource type="Texture2D" path="res://sky.png" id="1"]

[sub_resource type="PanoramaSkyMaterial" id="p"]
panorama = ExtResource("1")

[sub_resource type="Sky" id="s"]
sky_material = SubResource("p")

[sub_resource type="Environment" id="e"]
background_mode = 2
sky = SubResource("s")
sky_rotation = Vector3({x:.6f}, {y:.6f}, {z:.6f})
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
    if weight.sum() < ring.sum() * 10.0**2:  # a mean brightness under about 10 of 255: nothing was lit or drawn
        pytest.fail(f"{path.name} is blank: no sky light reached the sphere")
    return math.degrees(math.atan2((weight * dy[ring]).sum(), (weight * dx[ring]).sum()))


@pytest.mark.parametrize(
    "rotation",
    [(0.0, 0.0, 0.0), (0.0, 45.0, 0.0), (0.0, 90.0, 0.0), (0.0, 180.0, 0.0), (0.0, 270.0, 0.0), (30.0, 30.0, -25.0)],
    ids=["yaw0", "yaw45", "yaw90", "yaw180", "yaw270", "tilted"],
)
def test_baked_sky_light_comes_from_the_same_side_as_the_real_time_sky_light(
    settings: Settings, tmp_path: Path, rotation: tuple[float, float, float]
) -> None:
    project = tmp_path / "sky_turn"
    shutil.copytree(ADDON, project / "addons" / "aaa_bake")
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    sky = np.zeros((128, 256, 3), dtype=np.uint8)
    sky[:64, :64] = 255  # one quarter of the azimuth, upper half only: everything else is black
    Image.fromarray(sky).save(project / "sky.png")
    (project / "level.tscn").write_text(_scene(rotation), encoding="utf-8")
    (project / "shot.gd").write_text(SHOT, encoding="utf-8")
    godot = Godot(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    godot.import_assets()
    assert godot.bake("res://level.tscn")["ok"]
    saved = re.search(r"sky_rotation = Vector3\((.+)\)", (project / "level.tscn").read_text(encoding="utf-8"))
    kept = tuple(float(value) for value in saved[1].split(",")) if saved else (0.0, 0.0, 0.0)
    wanted = tuple(math.radians(degrees) for degrees in rotation)
    assert kept == pytest.approx(wanted, abs=1e-5), "the bake saved the scene with its sky still turned"
    godot.run_script("res://shot.gd", [str(project)], rendered=True)
    real_time, baked = _bright_side(project / "realtime.png"), _bright_side(project / "baked.png")
    turn = (baked - real_time + 180.0) % 360.0 - 180.0
    print(f"SKY TURN rotation {rotation} real-time {real_time:.1f} baked {baked:.1f} turn {turn:.1f}")
    assert abs(turn) < 20.0, f"baked sky light is turned {turn:.1f} degrees from the real-time sky light"
