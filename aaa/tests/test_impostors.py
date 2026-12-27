"""Octahedral impostors (`aaa impostor`, impostors.py, impostor.gdshader): the baked quad must look like the
model it stands for, from directions between the baked frames."""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import numpy as np
import pytest

from aaa_platform import impostors
from aaa_platform.config import Settings
from aaa_platform.service import Platform

FOLDER = "res://_impostor_test"


def test_bleed_fills_clear_pixels_from_the_nearest_covered_one() -> None:
    rgb = np.zeros((4, 4, 3), np.uint8)
    rgb[0, 0] = (200, 10, 10)
    rgb[3, 3] = (10, 10, 200)
    covered = np.zeros((4, 4), bool)
    covered[0, 0] = covered[3, 3] = True
    out = impostors.bleed(rgb, covered)
    assert tuple(out[0, 1]) == (200, 10, 10) and tuple(out[3, 2]) == (10, 10, 200)
    assert tuple(out[0, 0]) == (200, 10, 10), "covered pixels keep their colour"
    assert not impostors.bleed(rgb, np.zeros((4, 4), bool)).any()


@pytest.mark.godot
@pytest.mark.render
def test_an_impostor_looks_like_its_model_between_frames(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["model", f"{FOLDER}/model.tscn"])
        baked = platform.impostor(f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor", frames=12, frame_size=128)
        assert baked["frames"] == 12 and 0.05 < baked["coverage_min"] <= baked["coverage_max"] < 0.5
        assert (folder / "model_impostor.tscn").is_file() and (folder / "model_impostor_albedo.png.import").is_file()
        # Albedo VRAM-compressed, normal + depth lossless (impostors.IMPORT).
        assert "compress/mode=2" in (folder / "model_impostor_albedo.png.import").read_text(encoding="utf-8")
        assert "compress/mode=0" in (folder / "model_impostor_normal.png.import").read_text(encoding="utf-8")
        platform.import_assets()
        lines = platform.build(
            "res://addons/aaa_render/impostor_check.gd",
            ["compare", f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor.tscn", str(tmp_path / "views")],
            rendered=True,
        )["lines"]
        views = json.loads(next(line for line in lines if line.startswith("BUILD IMPOSTORCHECK "))[20:])["views"]
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    assert len(views) == 9 and sum(view["orthographic"] for view in views) == 2
    print("iou, colour:", [(round(view["iou"], 3), round(view["colour_difference"], 3)) for view in views])
    for view in views:
        # Measured on an RTX 3080 (2026-12-20), far views: IoU 0.96-0.98, colour 0.004-0.035. Without the depth
        # (parallax) step: IoU from 0.87. With a frame drawn upside down: IoU 0.39-0.50, colour 0.17-0.25. With
        # back-face normals flipped twice (the alpha card's back lit as its front): colour up to 0.074.
        # Orthographic, the model 20 radii off-centre (a directional shadow cascade), with the view direction taken
        # from the camera's position as first written: IoU 0.51-0.60; along the camera's axis: 0.97.
        # With the sun's shadows on (2026-12-21, PR 15 review): lit on the flat quad, colour up to 0.066 (straight
        # shadow wedges where the camera's quad and the shadow quad cross); lit at the frames' surface it passes.
        assert view["iou"] >= 0.92, view
        assert view["colour_difference"] <= 0.06, view


@pytest.mark.godot
@pytest.mark.render
def test_a_leafy_impostor_is_as_bright_as_its_tree(settings: Settings, tmp_path: Path) -> None:
    """A canopy of leaf cards under a sun behind the camera, beside it, against it and high up. The engine's light on
    the averaged normals (impostor.gdshader) was too bright from the sun's side and black from the other, and past the
    sun's shadow distance, where impostors stand, the canopy had no shade of its own at all."""
    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["canopy", f"{FOLDER}/tree.tscn"])
        baked = platform.impostor(f"{FOLDER}/tree.tscn", f"{FOLDER}/tree_impostor", frames=12, frame_size=256)
        assert baked["roughness"] == pytest.approx(0.9, abs=0.01), "the leaves' and the trunk's own"
        platform.import_assets()
        lines = platform.build(
            "res://addons/aaa_render/impostor_check.gd",
            ["light", f"{FOLDER}/tree.tscn", f"{FOLDER}/tree_impostor.tscn", str(tmp_path / "light")],
            rendered=True,
        )["lines"]
        views = json.loads(next(line for line in lines if line.startswith("BUILD IMPOSTORLIGHT "))[20:])["views"]
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    shaded = {(view["yaw"], view["sun"]): view for view in views if view["shadows"]}
    past = {(view["yaw"], view["sun"]): view for view in views if "stops_past_shadows" in view}
    assert len(shaded) == len(past) == 8
    print("stops:", {key: round(view["stops"], 2) for key, view in shaded.items()})
    print("past the shadows:", {key: round(view["stops_past_shadows"], 2) for key, view in past.items()})
    for key, view in shaded.items():
        # The spec's target is 0.5. Measured on llvmpipe (2026-12-22): shaded -0.33 to -0.06, past the shadows -0.19 to
        # +0.15; with impostor.gdshader -0.53 to +0.20 and -0.43 to +0.95.
        assert abs(view["stops"]) <= 0.4, view
        assert abs(past[key]["stops_past_shadows"]) <= 0.4, past[key]
    for yaw in (20.0, 205.0):  # sunlit leaves against shaded ones, with no shadow map to make the shade
        key = (yaw, "behind_camera")
        assert past[key]["impostor"]["contrast"] >= 0.7 * shaded[key]["model"]["contrast"], past[key]


@pytest.mark.godot
@pytest.mark.render
def test_a_shadermaterial_card_bakes_its_colour_and_cut_out(settings: Settings) -> None:
    """A model whose card is drawn by a ShaderMaterial (wind foliage) has no BaseMaterial3D fields to read. The baker
    takes the albedo and normal textures and the cut-off from the shader's parameters (usual names), so the normal
    and depth passes keep the card's cut-out. This model's colour and cut-out also survive the old plain draw; the
    test pins the new path (`shader_surfaces`) and that the result stays red and cut out."""
    from PIL import Image

    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["shader-model", f"{FOLDER}/card.tscn"])
        baked = platform.impostor(f"{FOLDER}/card.tscn", f"{FOLDER}/card_impostor", frames=4, frame_size=64)
        albedo = np.asarray(Image.open(folder / "card_impostor_albedo.png").convert("RGBA")).astype(float)
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    assert baked["shader_surfaces"] == 1
    covered = albedo[..., 3] > 127
    assert covered.any() and not covered.all(), "the clear corners of the card are cut out"
    r, g, b = (albedo[..., i][covered].mean() for i in range(3))
    assert r > 180 and g < 70 and b < 70, f"the disc is red, not white: {(r, g, b)}"


# A card drawn by a shader. The scene is written by hand: Godot's own saver also writes out each parameter the shader
# gives a default, and the point is a material that leaves them alone.
SHADER_CARD = """[gd_scene format=3]

[sub_resource type="Shader" id="shader"]
code = "%s"

[sub_resource type="ShaderMaterial" id="material"]
shader = SubResource("shader")

[sub_resource type="QuadMesh" id="quad"]
material = SubResource("material")

[sub_resource type="GDScript" id="script"]
script/source = "extends MeshInstance3D
# A texture for the shader: opaque in the middle half, clear (alpha 0) outside it. A sampler's default is not saved
# in a scene, so it is set as the scene loads.
func _ready() -> void:
	var image := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			var inside := x >= 16 and x < 48 and y >= 16 and y < 48
			image.set_pixel(x, y, Color(1.0, 1.0, 1.0, 1.0 if inside else 0.0))
	var material := (mesh as QuadMesh).material as ShaderMaterial
	material.%s(&\\"albedo_texture\\", ImageTexture.create_from_image(image))
"

[node name="Card" type="MeshInstance3D"]
mesh = SubResource("quad")
script = SubResource("script")
"""


def bake_shader_card(settings: Settings, code: str, setter: str) -> np.ndarray:
    """Bakes a 1 x 1 card drawn by `code`, its texture set by `setter`; the RGBA frame that looks straight at it."""
    from PIL import Image

    folder = settings.inside_project(FOLDER)
    folder.mkdir(parents=True)
    try:
        (folder / "cut.gdshaderinc").write_text("if (c.a < 0.5) { discard; }\n", encoding="utf-8")
        text = SHADER_CARD % (code.replace('"', '\\"'), setter)
        (folder / "card.tscn").write_text(text, encoding="utf-8")
        baked = Platform(settings).impostor(f"{FOLDER}/card.tscn", f"{FOLDER}/card_impostor", frames=4, frame_size=64)
        assert baked["shader_surfaces"] == 1
        atlas = np.asarray(Image.open(folder / "card_impostor_albedo.png").convert("RGBA")).astype(float)
        return atlas[:64, 192:]  # column 3, row 0 of 4 x 4: from +Z
    finally:
        shutil.rmtree(folder, ignore_errors=True)


@pytest.mark.godot
@pytest.mark.render
def test_a_shaders_own_default_texture_and_colour_are_baked(settings: Settings) -> None:
    """ShaderMaterial.get_shader_parameter returns null for a parameter the material leaves at the shader's default:
    the baker read neither the texture nor the colour, so this green card with a cut-out baked white and square."""
    code = """shader_type spatial;
render_mode cull_disabled;
uniform sampler2D albedo_texture : source_color;
uniform vec4 tint : source_color = vec4(0.1, 0.8, 0.1, 1.0);
void fragment() {
	vec4 c = texture(albedo_texture, UV) * tint;
	ALBEDO = c.rgb;
	ALPHA = c.a;
	ALPHA_SCISSOR_THRESHOLD = 0.5;
}
"""
    front = bake_shader_card(settings, code, "shader.set_default_texture_parameter")
    r, g, b = (front[..., i][front[..., 3] > 127].mean() for i in range(3))
    assert g > 180 and r < 120 and b < 120, f"the shader's default colour is green: {(r, g, b)}"
    # The card fills half the frame (its bounding circle touches the edges); the texture keeps a quarter of it.
    assert (front[..., 3] > 127).mean() == pytest.approx(0.125, abs=0.02)


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("cuts", ["no", "itself", "in an include"])
def test_alpha_only_cuts_out_a_shader_that_cuts(settings: Settings, cuts: str) -> None:
    """An opaque shader may pack data (here roughness) in its texture's alpha. The baker cut every textured shader
    surface at 0.5, which punched holes in it; now only one whose code writes ALPHA or discards is cut."""
    line = "ROUGHNESS = c.a;" if cuts == "no" else "if (c.a < 0.5) { discard; }"
    if cuts == "in an include":
        line = f'#include "{FOLDER}/cut.gdshaderinc"\n'
    code = f"""shader_type spatial;
render_mode cull_disabled;
uniform sampler2D albedo_texture : source_color;
void fragment() {{
	vec4 c = texture(albedo_texture, UV);
	ALBEDO = c.rgb;
	// An opaque card: no ALPHA = c.a; and no discard;
	{line}
}}
"""
    front = bake_shader_card(settings, code, "set_shader_parameter")
    assert (front[..., 3] > 127).mean() == pytest.approx(0.5 if cuts == "no" else 0.125, abs=0.03)


@pytest.mark.godot
@pytest.mark.render
def test_the_swap_to_the_impostor_pops_where_godot_swaps_and_stays_under_the_budget(settings: Settings) -> None:
    # The test model hands over to its impostor at 12 radii (the impostor's visibility range, 10 % margin, the
    # model's parts as its visibility children) while the camera dollies from 0.8 to 1.2 times that, the bounding
    # sphere filling the frame height at the swap (the worst case).
    platform = Platform(settings)
    folder = settings.inside_project(FOLDER)
    try:
        platform.build("res://addons/aaa_render/impostor_check.gd", ["model", f"{FOLDER}/model.tscn"])
        platform.impostor(f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor", frames=12, frame_size=128)
        platform.import_assets()
        runs = {
            fade: platform.impostor_swap(
                f"{FOLDER}/model.tscn", f"{FOLDER}/model_impostor.tscn", fade, out=f"{FOLDER}/swap_{fade}"
            )
            for fade in ("off", "self", "dependencies")
        }
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    for fade, run in runs.items():
        print("POP", fade, run["pop"], run["worst_pair"], run["swap_window"])
    hard = runs["off"]
    # The hard swap's worst pair is the swap itself: from the first frame at distance + margin (the margin is
    # hysteresis moving out) to the next, where the impostor shows (observed one frame after the crossing).
    swap = hard["swap_window"][0]
    assert hard["worst_pair"] == [swap, swap + 1], hard
    assert hard["pop"] <= 0.02, hard
    for fade in ("self", "dependencies"):  # crossfades: their worst pair falls inside their window
        first, last = runs[fade]["swap_window"]
        assert first - 1 <= runs[fade]["worst_pair"][0] <= last, runs[fade]


# A card whose big texture is one green texel in four on black, with the mipmaps an import makes: seen from as far as
# the baker's camera, a leaf card on a black background.
SPECKLED_CARD = """[gd_scene format=3]

[sub_resource type="QuadMesh" id="quad"]

[sub_resource type="GDScript" id="script"]
script/source = "extends MeshInstance3D
func _ready() -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var image := Image.create_empty(1024, 1024, false, Image.FORMAT_RGBA8)
	image.fill(Color.BLACK)
	for y in 1024:
		for x in 1024:
			if rng.randf() < 0.25:
				image.set_pixel(x, y, Color(0.4, 0.8, 0.2))
	image.generate_mipmaps()
	var texture := ImageTexture.create_from_image(image)
	if %s:
		var shader := Shader.new()
		shader.code = \\"shader_type spatial; uniform sampler2D albedo_texture : source_color;\\"
		shader.code += \\"void fragment() { ALBEDO = texture(albedo_texture, UV).rgb; }\\"
		var made := ShaderMaterial.new()
		made.shader = shader
		made.set_shader_parameter(&\\"albedo_texture\\", texture)
		(mesh as QuadMesh).material = made
	else:
		var plain := StandardMaterial3D.new()
		plain.albedo_texture = texture
		(mesh as QuadMesh).material = plain
"

[node name="Card" type="MeshInstance3D"]
mesh = SubResource("quad")
script = SubResource("script")
"""


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("shader", ["false", "true"])
def test_leaves_on_black_bake_as_bright_as_they_are(settings: Settings, shader: str) -> None:
    """The jacaranda's leaf cards are opaque, black between the leaflets. The baker read its texture's mipmaps, and
    averaged its supersamples, as sRGB bytes: both make a mix of green and black darker than its light is."""
    from PIL import Image

    folder = settings.inside_project(FOLDER)
    folder.mkdir(parents=True)
    try:
        (folder / "card.tscn").write_text(SPECKLED_CARD % shader, encoding="utf-8")
        Platform(settings).impostor(f"{FOLDER}/card.tscn", f"{FOLDER}/card_impostor", frames=4, frame_size=64)
        assert not (folder / "card_impostor_albedo.raw").exists()
        atlas = np.asarray(Image.open(folder / "card_impostor_albedo.png").convert("RGBA")).astype(float) / 255
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    front = atlas[:64, 192:]  # column 3, row 0 of 4 x 4: from +Z
    green = front[..., 1][front[..., 3] > 0.99]
    light = float((((green + 0.055) / 1.055) ** 2.4).mean())
    true = 0.25 * ((0.8 + 0.055) / 1.055) ** 2.4
    stops = float(np.log2(light / true))
    print("stops:", round(stops, 2))
    assert abs(stops) < 0.15, stops


def test_a_half_covered_texel_keeps_its_colour() -> None:
    linear = np.zeros((1, 2, 4), np.float16)
    linear[0, 0] = (0.25, 0.125, 0.0, 0.5)  # linear 0.5, 0.25, 0 over half the texel
    colour, alpha = impostors._albedo(linear)
    assert tuple(colour[0, 0]) == (188, 137, 0) and alpha[0, 0] == 128
    assert not colour[0, 1].any() and alpha[0, 1] == 0


TWO_CARDS = """[gd_scene format=3]

[sub_resource type="QuadMesh" id="quad"]
add_uv2 = true

[sub_resource type="StandardMaterial3D" id="wood"]
albedo_color = Color(0.4, 0.3, 0.2, 1)

[sub_resource type="StandardMaterial3D" id="leaves"]
resource_name = "leaves"
transparency = 2
albedo_color = Color(0.2, 0.5, 0.1, 1)
cull_mode = 2

[node name="Plant" type="Node3D"]

[node name="Wood" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, -0.6, 0, 0)
mesh = SubResource("quad")
surface_material_override/0 = SubResource("wood")

[node name="Leaves" type="MeshInstance3D" parent="."]
transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0.6, 0, 0)
mesh = SubResource("quad")
surface_material_override/0 = SubResource("leaves")
"""


@pytest.mark.godot
@pytest.mark.render
def test_the_leaf_mask_marks_the_leaves_and_not_the_wood(settings: Settings) -> None:
    from PIL import Image

    folder = settings.inside_project(FOLDER)
    folder.mkdir(parents=True)
    try:
        (folder / "plant.tscn").write_text(TWO_CARDS, encoding="utf-8")
        report = Platform(settings).impostor(f"{FOLDER}/plant.tscn", f"{FOLDER}/plant_far", 4, 64, shade_density=4.5)
        picture = np.asarray(Image.open(folder / "plant_far_leaf.png").convert("RGB")).astype(float) / 255
        scene = (folder / "plant_far.tscn").read_text(encoding="utf-8")
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    assert report["leaves"] and "leaf_atlas" in scene
    assert "shader_parameter/self_shadow_density = 4.5\n" in scene
    mask, hidden = picture[..., 0], picture[..., 1]
    front = mask[:32, 96:]  # half size; column 3, row 0 of 4 x 4: from +Z, wood on the left, leaves on the right
    assert front[16, 10] < 0.05 and front[16, 21] > 0.95, (front[16, 10], front[16, 21])
    across = hidden[16, 96 + 18 : 96 + 25]
    assert across[0] + 0.3 < across[-1], "how much sky is hidden comes from the second UVs' x"
