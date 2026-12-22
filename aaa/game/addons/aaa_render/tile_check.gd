extends SceneTree
## Renders the worn-tile test wall for tests/test_tilewear.py to measure:
##
##     godot --path game --script res://addons/aaa_render/tile_check.gd -- <out dir> <res:// tile set prefix>
##
## (Needs a renderer.) An unshaded wall, 6 x 6 m, seen straight on by an orthographic camera at SIZE x SIZE pixels:
## green glaze, red mortar and clay, no dirt, so a pixel's colour says what is there. Frames: whole (tile_damage 0),
## some, much (more damage), wet (a wear volume whose left half has full run-off), dirty (that volume with grime,
## streaks and no missing tiles) dusty (the same without the volume) and
## film (dirty without streaks); close up, 0.6 m tall: normal (the normal as colour), relief (1 at the face, 0 at 10 mm
## deep) and leaning (albedo seen from 60 degrees to the right, for the depth of holes) beside straight. Prints "BUILD TILE {json}" with the file names.

const SIZE := 512
const EXTENT := 6.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: tile_check.gd -- <out dir> <tile set prefix>")
		quit(1)
		return
	quit(await _render(args[0], args[1]))


## A volume of 1 m voxels over twice the wall: run-off on the left half only, no corners, rust or sky.
func _half_wet() -> ImageTexture3D:
	var width := int(2.0 * EXTENT)
	var slice := Image.create_empty(width, 1, false, Image.FORMAT_RGBA8)
	for x in width:
		slice.set_pixel(x, 0, Color(0.25, 1.0 if x * 2 < width else 0.0, 0.0, 0.0))
	var slices: Array[Image] = [slice, slice]
	var volume := ImageTexture3D.new()
	volume.create(Image.FORMAT_RGBA8, width, 1, 2, false, slices)
	return volume


func _render(out_dir: String, tiles: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var shader := Shader.new()
	shader.code = """shader_type spatial;
render_mode unshaded;
#include "res://addons/aaa_render/shaders/tile_surface.gdshaderinc"
varying vec3 world_pos;
void vertex() { world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
uniform int show = 0;
uniform vec3 to_eye = vec3(0.0, 0.0, 1.0);
void fragment() {
	TileSurface tile = tile_surface(world_pos, vec3(0.0, 0.0, 1.0), normalize(to_eye));
	ALBEDO = tile.albedo;
	if (show == 1) {
		ALBEDO = tile.normal * 0.5 + 0.5;
	} else if (show == 2) {
		ALBEDO = vec3(1.0 + tile.relief / 0.01);
	}
}
"""
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"tile_shape_layers", load(tiles + "_shape.png"))
	material.set_shader_parameter(&"tile_look_layers", load(tiles + "_look.png"))
	material.set_shader_parameter(&"tile_grime_map", load(tiles + "_grime.png"))
	for name: StringName in [&"tile_color_a", &"tile_color_b", &"grout_color"]:
		material.set_shader_parameter(name, Color(0.0, 0.8, 0.0))
	for name: StringName in [&"tile_body_color", &"tile_bed_color"]:
		material.set_shader_parameter(name, Color(0.8, 0.0, 0.0))
	material.set_shader_parameter(&"tile_settlement", 0.0)
	material.set_shader_parameter(&"wear_origin", Vector3(-EXTENT, -EXTENT, -1.0))
	material.set_shader_parameter(&"wear_extent", Vector3(2.0 * EXTENT, 2.0 * EXTENT, 2.0))
	material.set_shader_parameter(&"wear_volume", _half_wet())

	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	var wall := MeshInstance3D.new()
	wall.mesh = QuadMesh.new()
	(wall.mesh as QuadMesh).size = Vector2(EXTENT, EXTENT)
	wall.material_override = material
	viewport.add_child(wall)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = EXTENT
	camera.position = Vector3(0.0, 0.0, 5.0)
	viewport.add_child(camera)
	root.add_child(viewport)

	# name: [tile_damage, grime and streaks, wear_strength]
	var frames := {
		"whole": [0.0, 0.0, 0.0], "some": [0.1, 0.0, 0.0], "much": [0.4, 0.0, 0.0],
		"wet": [0.1, 0.0, 1.0], "dirty": [0.0, 0.7, 1.0], "dusty": [0.0, 0.7, 0.0], "film": [0.0, 0.7, 1.0],
		"normal": [0.4, 0.0, 0.0, 1], "relief": [0.4, 0.0, 0.0, 2], "straight": [0.4, 0.0, 0.0, 0], "leaning": [0.4, 0.0, 0.0, 0],
	}
	var files: Array[String] = []
	for frame: String in frames:
		var values: Array = frames[frame]
		material.set_shader_parameter(&"tile_damage", values[0])
		material.set_shader_parameter(&"grime", values[1])
		material.set_shader_parameter(&"tile_streaks", 1.0 if float(values[1]) > 0.0 and frame != "film" else 0.0)
		var close := values.size() > 3
		camera.size = 0.6 if close else EXTENT
		material.set_shader_parameter(&"show", values[3] if close else 0)
		material.set_shader_parameter(&"to_eye", Vector3(1.73, 0.0, 1.0) if frame == "leaning" else Vector3(0.0, 0.0, 1.0))
		material.set_shader_parameter(&"tile_tilt", 0.0)
		material.set_shader_parameter(&"wear_strength", values[2])
		for i in 3:
			await process_frame
		await RenderingServer.frame_post_draw
		viewport.get_texture().get_image().save_png(out_dir.path_join(frame + ".png"))
		files.append(frame + ".png")
	print("BUILD TILE %s" % JSON.stringify({"files": files}))
	return 0
