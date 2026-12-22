extends SceneTree
## Renders the test wall for tests/test_wall_damage.py to measure:
##
##     godot --path game --script res://addons/aaa_render/wall_damage_check.gd -- <out dir>
##
## (Needs a renderer.) An unshaded white wall, 4 x 4 m, seen straight on at SIZE x SIZE pixels. Frames: clean, cracked,
## cracked_more, damp, damp_run (run-off on the left half only), other_wall (cracked, one wall further back) and far
## (cracked, the camera covering 16 m), then plaster (all of it on a scanned plaster, for people to look at).
## Prints "BUILD WALL {json}" with the file names.

const SIZE := 768
const EXTENT := 4.0
const SCAN := "res://assets/polyhaven/painted_plaster_wall/painted_plaster_wall_diff_2k.jpg"
const SHADER := """shader_type spatial;
render_mode unshaded;
#include "res://addons/aaa_render/shaders/wall_damage.gdshaderinc"
varying vec3 world_pos;
uniform sampler2D scan : source_color, hint_default_white, filter_linear_mipmap;
uniform float run_off_left = 0.0;
uniform bool plain = true;
void vertex() { world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() {
	Wear w = Wear(0.0, 0.0, world_pos.x < 0.0 ? run_off_left : 0.0, 0.0, 0.0, 1.0);
	WallDamage d = wall_damage(world_pos, vec3(0.0, 0.0, 1.0), w);
	vec3 albedo = plain ? vec3(1.0) : texture(scan, world_pos.xy * 0.5).rgb;
	float roughness = 0.8;
	wall_damage_apply(d, 1.0, albedo, roughness);
	ALBEDO = albedo;
}
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: wall_damage_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


func _render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var shader := Shader.new()
	shader.code = SHADER
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"scan", load(SCAN))

	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	var wall := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(4.0 * EXTENT, 4.0 * EXTENT)
	wall.mesh = quad
	wall.material_override = material
	viewport.add_child(wall)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.position = Vector3(0.0, 0.0, 5.0)
	viewport.add_child(camera)
	root.add_child(viewport)

	# name: [crack_amount, damp_amount, run-off on the left, meters seen, wall depth, plain]
	var frames := {
		"clean": [0.0, 0.0, 0.0, EXTENT, 0.0, true],
		"cracked": [0.5, 0.0, 0.0, EXTENT, 0.0, true],
		"cracked_more": [0.9, 0.0, 0.0, EXTENT, 0.0, true],
		"damp": [0.0, 0.5, 0.0, EXTENT, 0.0, true],
		"damp_run": [0.0, 0.5, 1.0, EXTENT, 0.0, true],
		"other_wall": [0.5, 0.0, 0.0, EXTENT, -1.2, true],
		"far": [0.5, 0.0, 0.0, 4.0 * EXTENT, 0.0, true],
		"plaster": [0.6, 0.6, 0.0, EXTENT, 0.0, false],
	}
	var files: Array[String] = []
	for frame: String in frames:
		var values: Array = frames[frame]
		material.set_shader_parameter(&"crack_amount", values[0])
		material.set_shader_parameter(&"damp_amount", values[1])
		material.set_shader_parameter(&"run_off_left", values[2])
		camera.size = values[3]
		wall.position.z = values[4]
		material.set_shader_parameter(&"plain", values[5])
		for i in 3:
			await process_frame
		await RenderingServer.frame_post_draw
		viewport.get_texture().get_image().save_png(out_dir.path_join(frame + ".png"))
		files.append(frame + ".png")
	print("BUILD WALL %s" % JSON.stringify({"files": files}))
	return 0
