extends SceneTree
## Renders the room damage functions on a lit test wall:
##
##     godot --path game --script res://addons/aaa_render/room_damage_check.gd -- <out dir>
##
## (Needs a renderer.) look_*: a 3.6 x 2.4 m scanned plaster wall under a lamp from one side, for people to look at.
## data_*: the same functions unshaded and straight on, for tests/test_room_damage.py: red is coverage, green the
## depth (0 to 120 mm), blue the ambient occlusion. Prints "BUILD ROOM {json}" with the file names.

const LOOK := Vector2i(960, 640)
const DATA := Vector2i(576, 384)
const WALL := Vector2(3.6, 2.4)
const SCAN := "res://assets/polyhaven/painted_plaster_wall/painted_plaster_wall_%s_2k.jpg"
const TILES := "res://materials/tiles/worn"
const SHADER := """shader_type spatial;
%s
#include "res://addons/aaa_render/shaders/broken_drywall.gdshaderinc"
#include "res://addons/aaa_render/shaders/worn_tile.gdshaderinc"
#include "res://addons/aaa_render/shaders/torn_floor.gdshaderinc"
#include "res://addons/aaa_render/shaders/wall_marks.gdshaderinc"
uniform sampler2D scan : source_color, filter_linear_mipmap_anisotropic;
uniform sampler2DArray tile_shape : filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2DArray tile_look : filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D tile_grime : filter_linear_mipmap_anisotropic, repeat_enable;
uniform float wear = 0.8;
uniform float seed = 1.0;
// 0 drywall, 1 lath, 2 vinyl, 3 carpet, 4 wall marks (cracks and damp both at wear), 10 and up worn_tile_look(kind - 10)
uniform int kind = 0;
uniform vec3 data_eye = vec3(0.0, 0.0, 1.0);
RoomDamage damage(vec2 uv, vec2 dx, vec2 dy, vec3 eye) {
	if (kind >= 10) {
		return worn_tile(tile_shape, tile_look, tile_grime, worn_tile_look(kind - 10), uv, dx, dy, kind == 14 ? 0.0 : 1.0,
				wear, seed, eye);
	}
	if (kind == 4) { // on the caller's own surface
		return RoomDamage(vec3(0.0), vec2(0.0), 1.0, 1.0, 0.0, 0.0);
	}
	if (kind >= 2) {
		return torn_floor(uv, max(length(dx), length(dy)), wear, seed, eye, kind == 3);
	}
	return broken_drywall(uv, max(length(dx), length(dy)), wear, seed, eye, kind == 1);
}
void fragment() {
	vec2 uv = UV * vec2(3.6, -2.4) + vec2(0.0, 2.4);
	vec3 out_of = normalize(NORMAL);
	vec3 along = normalize(TANGENT);
	vec3 up = normalize(BINORMAL);
	vec3 eye = vec3(dot(VIEW, along), dot(VIEW, up), dot(VIEW, out_of));
	%s
}
"""
const DRAW_LOOK := """RoomDamage d = damage(uv, dFdx(uv), dFdy(uv), eye);
	vec3 own = texture(scan, uv * 0.5).rgb * vec3(0.80, 0.77, 0.66);
	if (kind == 2) { // a printed vinyl
		vec2 square = floor(uv / 0.15);
		own *= mix(vec3(0.62, 0.52, 0.36), vec3(0.24, 0.27, 0.20), mod(square.x + square.y, 2.0));
	} else if (kind == 3) {
		own = vec3(0.13, 0.085, 0.055) * mix(0.6, 1.3, room_noise(uv * 380.0)) * mix(0.7, 1.2, room_fbm(uv * 2.0));
	}
	float own_roughness = kind == 2 ? 0.35 : 0.8;
	if (kind == 4) {
		wall_marks_apply(wall_marks(uv, max(length(dFdx(uv)), length(dFdy(uv))), wear, wear, 0.0, seed), 1.0, own, own_roughness);
	}
	ALBEDO = mix(own, d.albedo, d.coverage) * d.ao;
	ROUGHNESS = mix(own_roughness, d.roughness, d.coverage);
	AO = d.ao;
	vec2 bend = d.normal;
	NORMAL = normalize(along * bend.x + up * bend.y + out_of * sqrt(max(1.0 - dot(bend, bend), 0.05)));"""
const DRAW_DATA := """RoomDamage d = damage(uv, dFdx(uv), dFdy(uv), normalize(data_eye));
	ALBEDO = vec3(d.coverage, -d.height / 0.12, d.ao);
	if (kind == 4) {
		// red cracks, green damp, blue rim; run-off on the left half when data_eye leans
		WallMarks m = wall_marks(uv, max(length(dFdx(uv)), length(dFdy(uv))), wear, wear, uv.x < 1.8 ? data_eye.x : 0.0, seed);
		ALBEDO = vec3(m.crack, m.damp, m.rim);
	}"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: room_damage_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


func _material(modes: String, body: String) -> ShaderMaterial:
	var shader := Shader.new()
	shader.code = SHADER % [modes, body]
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"scan", load(SCAN % "diff"))
	material.set_shader_parameter(&"tile_shape", load(TILES + "_shape.png"))
	material.set_shader_parameter(&"tile_look", load(TILES + "_look.png"))
	material.set_shader_parameter(&"tile_grime", load(TILES + "_grime.png"))
	return material


func _view(size: Vector2i, material: ShaderMaterial, camera: Camera3D) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = size
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	var wall := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = WALL
	wall.mesh = quad
	wall.material_override = material
	viewport.add_child(wall)
	viewport.add_child(camera)
	root.add_child(viewport)
	return viewport


func _render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var look := _material("", DRAW_LOOK)
	var eye := Camera3D.new()
	eye.fov = 50.0
	var lit := _view(LOOK, look, eye)
	var lamp := OmniLight3D.new()
	lamp.position = Vector3(-1.5, 1.0, 1.6)
	lamp.omni_range = 9.0
	lamp.light_energy = 3.0
	lit.add_child(lamp)
	var air := WorldEnvironment.new()
	air.environment = Environment.new()
	air.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	air.environment.ambient_light_color = Color(0.55, 0.62, 0.72)
	air.environment.ambient_light_energy = 0.35
	air.environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	lit.add_child(air)

	var data := _material("render_mode unshaded;", DRAW_DATA)
	var flat_eye := Camera3D.new()
	flat_eye.projection = Camera3D.PROJECTION_ORTHOGONAL
	flat_eye.size = WALL.y
	flat_eye.position = Vector3(0.0, 0.0, 3.0)
	var plain := _view(DATA, data, flat_eye)

	# name: [kind, wear, seed, camera, what it looks at]
	var looks := {
		"look_drywall": [0, 0.85, 1.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_drywall_side": [0, 0.85, 1.0, Vector3(1.6, 0.1, 1.5), Vector3(0.1, 0.0, 0.0)],
		"look_lath": [1, 0.85, 1.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_lath_side": [1, 0.85, 1.0, Vector3(1.6, 0.1, 1.5), Vector3(0.1, 0.0, 0.0)],
		"look_vinyl": [2, 0.85, 5.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_vinyl_close": [2, 0.85, 5.0, Vector3(0.3, -1.3, 1.3), Vector3(0.0, 0.0, 0.0)],
		"look_carpet": [3, 0.85, 5.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_carpet_close": [3, 0.85, 5.0, Vector3(0.3, -1.3, 1.3), Vector3(0.0, 0.0, 0.0)],
		"look_marks": [4, 0.6, 2.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_marks_close": [4, 0.6, 2.0, Vector3(0.6, -0.3, 1.1), Vector3(0.1, 0.0, 0.0)],
		"look_tile_bath": [10, 0.7, 2.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_tile_bath_close": [10, 0.7, 2.0, Vector3(0.9, 0.2, 0.7), Vector3(0.2, 0.0, 0.0)],
		"look_tile_kitchen": [11, 0.4, 4.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_tile_green": [12, 1.0, 5.0, Vector3(0.0, 0.0, 2.7), Vector3.ZERO],
		"look_mosaic": [13, 0.7, 6.0, Vector3(0.6, 0.1, 1.1), Vector3(0.1, 0.0, 0.0)],
		"look_tile_floor": [14, 0.7, 7.0, Vector3(0.9, 0.2, 1.8), Vector3(0.1, 0.0, 0.0)],
	}
	# name: [kind, wear, direction to the camera]
	var datas := {
		"data_sound": [0, 0.1, Vector3(0.0, 0.0, 1.0)],
		"data_worn": [0, 0.5, Vector3(0.0, 0.0, 1.0)],
		"data_broken": [0, 1.0, Vector3(0.0, 0.0, 1.0)],
		"data_leaning": [0, 1.0, Vector3(1.0, 0.0, 1.0)],
		"data_lath": [1, 1.0, Vector3(0.0, 0.0, 1.0)],
		"data_vinyl": [2, 0.9, Vector3(0.0, 0.0, 1.0)],
		"data_carpet": [3, 0.9, Vector3(0.0, 0.0, 1.0)],
		"data_floor_sound": [2, 0.1, Vector3(0.0, 0.0, 1.0)],
		"data_marks_none": [4, 0.0, Vector3(0.0, 0.0, 1.0)],
		"data_marks_some": [4, 0.4, Vector3(0.0, 0.0, 1.0)],
		"data_marks_more": [4, 0.8, Vector3(0.0, 0.0, 1.0)],
		"data_marks_run": [4, 0.4, Vector3(1.0, 0.0, 1.0)],
		"data_tile_sound": [10, 0.0, Vector3(0.0, 0.0, 1.0)],
		"data_tile_worn": [10, 0.5, Vector3(0.0, 0.0, 1.0)],
		"data_tile_broken": [10, 1.0, Vector3(0.0, 0.0, 1.0)],
	}
	var files: Array[String] = []
	for name: String in looks:
		var values: Array = looks[name]
		look.set_shader_parameter(&"kind", values[0])
		look.set_shader_parameter(&"wear", values[1])
		look.set_shader_parameter(&"seed", values[2])
		eye.look_at_from_position(values[3], values[4])
		files.append(await _save(lit, out_dir, name))
	for name: String in datas:
		var values: Array = datas[name]
		data.set_shader_parameter(&"kind", values[0])
		data.set_shader_parameter(&"wear", values[1])
		data.set_shader_parameter(&"data_eye", values[2])
		files.append(await _save(plain, out_dir, name))
	print("BUILD ROOM %s" % JSON.stringify({"files": files}))
	return 0


func _save(viewport: SubViewport, out_dir: String, name: String) -> String:
	for i in 3:
		await process_frame
	await RenderingServer.frame_post_draw
	viewport.get_texture().get_image().save_png(out_dir.path_join(name + ".png"))
	return name + ".png"
