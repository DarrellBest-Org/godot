extends SceneTree
## Renders parallax occlusion mapping (shaders/pom_surface.gdshaderinc) next to the truth for tests/test_displacement.py:
##
##     godot --path game --script res://addons/aaa_render/pom_check.gd -- <out dir>
##
## (Needs a renderer.) The truth is a grid of about 2 million triangles whose vertices are moved down by the same height
## function (the same shader code), lit by Godot's own light() and shadowed by the sun's shadow map: nothing of the
## march, its lighting or its shadow is in it. The surface is a floor of setts, 40 mm deep, with a red box half sunk in it.
##
## Frames: <view>_<mode>.png, views "head_on", "slant" (45 degrees), "grazing" (15 degrees above the floor), "tilted"
## (the floor and camera leaning 30 degrees, so the surface leans against its projection plane); modes "truth",
## "normal" (max steps 0: normal mapping only), "pom", "nofade" (pom without the grazing fade). grazing_steps_N: the cost knob.
## "plain" and "builtin": flat, lit by the include's light() and by Godot's, which must agree.
## "pit_a", "pit_b", "pit_normal_*": a pit with a glowing dot at its bottom from two camera places, "trench_*": a groove
## lit across it at 45 degrees. "drift_<mode>_N", "drift_low_<mode>_N", "drift_fading_<mode>_N": a slow camera drift.
## Prints "BUILD POM {json}": the files and where the dot and the point above it should be on screen.

const SIZE := Vector2i(512, 512)
const DEPTH := 0.04
const DRIFT_FRAMES := 10
const MODES := ["truth", "normal", "pom"]
## Height field, albedo and glow shared by both shaders. pattern: 0 setts, 1 a pit, 2 a trench along x.
const FIELD := """shader_type spatial;
#include "res://materials/shaders/surface_common.gdshaderinc"
uniform int pattern = 0;
// Distance in meters from the joint of a running bond of setts, and the sett's cell.
vec3 sett(vec2 uv) {
	const vec2 size = vec2(0.16, 0.11);
	float row = floor(uv.y / size.y);
	uv.x += 0.5 * size.x * mod(row, 2.0);
	vec2 cell = floor(uv / size);
	vec2 inside = 0.5 * size - abs(uv - (cell + 0.5) * size);
	return vec3(min(inside.x, inside.y), cell);
}
float field(vec2 uv, float footprint) {
	if (pattern == 1) {
		return smoothstep(0.099, 0.101, length(uv));
	}
	if (pattern == 2) {
		return smoothstep(0.049, 0.051, abs(uv.y));
	}
	vec3 s = sett(uv);
	float crown = sqrt(clamp((s.x - 0.006) / 0.022, 0.0, 1.0) * (2.0 - clamp((s.x - 0.006) / 0.022, 0.0, 1.0)));
	return 0.12 * value_noise2(uv * 60.0) + crown * (0.72 + 0.16 * hash21(s.yz));
}
vec3 colour(vec2 uv) {
	if (pattern != 0) {
		return vec3(0.5);
	}
	vec3 s = sett(uv);
	vec3 stone = mix(vec3(0.42, 0.36, 0.3), vec3(0.22, 0.25, 0.3), hash21(s.zy + 7.0)) * (0.7 + 0.6 * fbm2(uv * 45.0, 3));
	return mix(vec3(0.09, 0.075, 0.055), stone, smoothstep(0.005, 0.009, s.x));
}
vec3 glow(vec2 uv) {
	return pattern == 1 && length(uv) < 0.02 ? vec3(0.0, 1.0, 0.0) : vec3(0.0);
}
#define POM_HEIGHT(uv, footprint) field(uv, footprint)
"""
const POM := """#include "res://addons/aaa_render/shaders/pom_surface.gdshaderinc"
void fragment() {
	PomFrame frame = pom_box_frame(pom_world_position, normalize(pom_world_normal), normalize(mat3(INV_VIEW_MATRIX) * VIEW));
	if (IN_SHADOW_PASS) {
		DEPTH = pom_depth_value((VIEW_MATRIX * vec4(pom_floor(frame), 1.0)).xyz, PROJECTION_MATRIX);
	} else {
		PomHit hit = pom_surface(frame, length(VERTEX));
		pom_lit_hit = vec4(hit.uv, hit.height, hit.depth_m);
		pom_lit_footprint = hit.footprint;
		vec3 at = (VIEW_MATRIX * vec4(hit.position, 1.0)).xyz;
		DEPTH = pom_depth_value(at, PROJECTION_MATRIX);
		LIGHT_VERTEX = at;
		NORMAL = normalize(mat3(VIEW_MATRIX) * pom_height_normal(frame, hit.uv, pom_depth_m, hit.footprint, 0.001));
		ALBEDO = colour(hit.uv);
		EMISSION = glow(hit.uv);
		ROUGHNESS = 0.8;
	}
}
"""
const TRUTH := """#include "res://addons/aaa_render/shaders/pom.gdshaderinc"
uniform float pom_depth_m = 0.04;
uniform bool displaced = true;
varying vec3 flat_position;
varying vec3 flat_normal;
void vertex() {
	vec3 at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	flat_position = at;
	flat_normal = normalize(MODEL_NORMAL_MATRIX * NORMAL);
	if (displaced) {
		vec3 u_axis;
		vec3 v_axis;
		pom_box_axes(flat_normal, u_axis, v_axis);
		float height = clamp(field(vec2(dot(at, u_axis), dot(at, v_axis)), 0.0), 0.0, 1.0);
		VERTEX -= NORMAL * (1.0 - height) * pom_depth_m;  // the grid is only turned and moved, never scaled
	}
}
void fragment() {
	PomFrame frame = pom_box_frame(flat_position, normalize(flat_normal), normalize(mat3(INV_VIEW_MATRIX) * VIEW));
	NORMAL = normalize(mat3(VIEW_MATRIX) * pom_height_normal(frame, frame.uv, pom_depth_m, frame.footprint, 0.001));
	ALBEDO = colour(frame.uv);
	EMISSION = glow(frame.uv);
	ROUGHNESS = 0.8;
}
"""

var _out: String
var _files: Array[String] = []
var _viewport: SubViewport
var _camera: Camera3D
var _sun: DirectionalLight3D
var _ground: Node3D
var _box: MeshInstance3D
var _surfaces := {}
var _pom: ShaderMaterial
var _truth: ShaderMaterial


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: pom_check.gd -- <out dir>")
		quit(1)
		return
	_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	_build()
	var report := {"size": [SIZE.x, SIZE.y], "depth_m": DEPTH}
	await _views()
	await _steps()
	await _drift()
	report["pit"] = await _pit()
	report["trench"] = await _trench()
	report["files"] = _files
	print("BUILD POM " + JSON.stringify(report))
	quit(0)


func _material(code: String) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = Shader.new()
	material.shader.code = FIELD + code
	material.set_shader_parameter(&"pom_depth_m", DEPTH)
	return material


func _build() -> void:
	_viewport = SubViewport.new()
	_viewport.size = SIZE
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_viewport.own_world_3d = true
	root.add_child(_viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color.WHITE
	environment.ambient_light_energy = 0.35
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	_viewport.add_child(world)
	_sun = DirectionalLight3D.new()
	_sun.light_energy = 2.0
	_sun.shadow_enabled = true
	_sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	_sun.directional_shadow_max_distance = 6.0
	_sun.shadow_bias = 0.01
	_sun.shadow_normal_bias = 0.3
	_viewport.add_child(_sun)
	_camera = Camera3D.new()
	_camera.near = 0.05
	_camera.far = 20.0
	_viewport.add_child(_camera)
	_ground = Node3D.new()
	_viewport.add_child(_ground)
	_pom = _material(POM)
	_truth = _material(TRUTH)
	_surfaces["truth"] = _grid(Vector2(2.4, 5.6), 0.0033, _truth)
	_surfaces["pom"] = _grid(Vector2(2.4, 5.6), 5.6, _pom)
	_box = MeshInstance3D.new()
	_box.mesh = BoxMesh.new()
	(_box.mesh as BoxMesh).size = Vector3(0.12, 0.12, 0.12)
	var red := StandardMaterial3D.new()
	red.albedo_color = Color(0.8, 0.02, 0.02)
	_box.material_override = red
	_box.position = Vector3(0.13, 0.03, 0.09)  # 30 mm of it below the mesh: the setts hide some, the joints show some
	_box.rotation_degrees = Vector3(0.0, 25.0, 0.0)
	_ground.add_child(_box)


## A flat grid reaching 1.2 m towards the camera and the rest away from it.
func _grid(size: Vector2, step: float, material: ShaderMaterial) -> MeshInstance3D:
	var columns := maxi(int(size.x / step), 1)
	var rows := maxi(int(size.y / step), 1)
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var indices := PackedInt32Array()
	vertices.resize((columns + 1) * (rows + 1))
	normals.resize(vertices.size())
	normals.fill(Vector3.UP)
	indices.resize(columns * rows * 6)
	for z in rows + 1:
		for x in columns + 1:
			vertices[z * (columns + 1) + x] = Vector3(size.x * (float(x) / columns - 0.5), 0.0, 1.2 - size.y * float(z) / rows)
	var at := 0
	for z in rows:
		for x in columns:
			var corner := z * (columns + 1) + x
			for offset: int in [0, columns + 1, 1, 1, columns + 1, columns + 2]:
				indices[at] = corner + offset
				at += 1
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.extra_cull_margin = 0.1
	_ground.add_child(instance)
	return instance


## The camera `distance` from the ground's origin, `elevation` degrees above the ground.
func _look(elevation: float, distance: float, fov: float) -> void:
	var angle := deg_to_rad(elevation)
	var local := Vector3(0.0, sin(angle), cos(angle)) * distance
	var up := Vector3(0.0, cos(angle), -sin(angle))
	_camera.projection = Camera3D.PROJECTION_PERSPECTIVE
	_camera.fov = fov
	_camera.look_at_from_position(_ground.transform * local, _ground.position, _ground.basis * up)


## The sun `elevation` degrees above the ground, coming from the left and behind the view.
func _shine(elevation: float, azimuth: float) -> void:
	var angle := deg_to_rad(elevation)
	var side := deg_to_rad(azimuth)
	var from := Vector3(cos(angle) * sin(side), sin(angle), cos(angle) * cos(side))
	_sun.look_at_from_position(_ground.basis * from, Vector3.ZERO, _ground.basis * Vector3(0.1, 0.0, 1.0).normalized())


func _show(mode: String) -> void:
	_surfaces["truth"].visible = mode in ["truth", "builtin"]
	_surfaces["pom"].visible = mode not in ["truth", "builtin"]
	_truth.set_shader_parameter(&"displaced", mode != "builtin")
	_pom.set_shader_parameter(&"pom_max_steps", 0 if mode in ["normal", "plain"] else 32)
	_pom.set_shader_parameter(&"pom_graze_flat", -1.0 if mode == "nofade" else 0.02)
	_pom.set_shader_parameter(&"pom_graze_full", 0.0 if mode == "nofade" else 0.07)


func _save(file: String) -> void:
	for i in 3:
		await RenderingServer.frame_post_draw
	_viewport.get_texture().get_image().save_png(_out.path_join(file + ".png"))
	_files.append(file + ".png")


func _views() -> void:
	# name: [camera elevation, distance, fov, lean of the ground]
	var views := {
		"head_on": [90.0, 1.2, 30.0, 0.0], "slant": [45.0, 1.3, 30.0, 0.0], "grazing": [15.0, 2.0, 14.0, 0.0],
		"tilted": [50.0, 1.3, 30.0, 30.0],
	}
	for view: String in views:
		var numbers: Array = views[view]
		_ground.rotation_degrees = Vector3(0.0, 0.0, numbers[3])
		_look(numbers[0], numbers[1], numbers[2])
		_shine(40.0, -60.0)
		for mode: String in MODES + (["nofade"] if view == "grazing" else []) + (["plain", "builtin"] if view == "slant" else []):
			_show(mode)
			_sun.shadow_enabled = mode not in ["plain", "builtin"]  # only the light() formula is compared
			await _save("%s_%s" % [view, mode])
	_sun.shadow_enabled = true
	_ground.rotation = Vector3.ZERO


func _steps() -> void:
	_look(15.0, 2.0, 14.0)
	_shine(40.0, -60.0)
	_show("nofade")
	for steps: int in [2, 4, 8, 16, 32, 64, 128]:
		_pom.set_shader_parameter(&"pom_max_steps", steps)
		_pom.set_shader_parameter(&"pom_feature_m", 0.001)
		await _save("grazing_steps_%d" % steps)
	_pom.set_shader_parameter(&"pom_feature_m", 0.004)


## A walk past, 3 mm sideways and 2 mm forward a frame, seen at 25 degrees above the floor, at 7 and at 3, where the
## grazing fade has flattened about half of the relief.
func _drift() -> void:
	for walk: Array in [["", 25.0, 1.6, 25.0], ["low_", 7.0, 2.0, 8.0], ["fading_", 3.0, 3.0, 2.0]]:
		for mode: String in MODES + ["nofade"]:
			_show(mode)
			for i in DRIFT_FRAMES:
				_look(walk[1], walk[2], walk[3])
				_camera.position += Vector3(0.003, 0.0, -0.002) * i
				await _save("drift_%s%s_%d" % [walk[0], mode, i])


## A dot 40 mm down seen from two places 0.3 m apart: screen positions of the dot and of the mesh point above it.
func _pit() -> Dictionary:
	_box.visible = false
	_sun.visible = false
	_pom.set_shader_parameter(&"pattern", 1)
	_truth.set_shader_parameter(&"pattern", 1)
	var expected := {}
	for place: Array in [["a", -0.15], ["b", 0.15]]:
		_camera.fov = 20.0
		_camera.look_at_from_position(Vector3(place[1], 1.0, 0.25), Vector3(place[1], 0.0, 0.0), Vector3.UP)
		for mode: String in MODES:
			_show(mode)
			await _save("pit_%s_%s" % [mode, place[0]])
		var bottom := _camera.unproject_position(Vector3(0.0, -DEPTH, 0.0))
		var top := _camera.unproject_position(Vector3.ZERO)
		expected[place[0]] = {"bottom": [bottom.x, bottom.y], "top": [top.x, top.y]}
	return expected


## A groove 0.1 m wide and 40 mm deep along x, straight from above; the sun at 45 degrees from +z (the picture's bottom),
## so the wall on that side shades the first 40 mm of the floor. Without self-shadow (pom_shadow_steps 0) too.
func _trench() -> Dictionary:
	_pom.set_shader_parameter(&"pattern", 2)
	_truth.set_shader_parameter(&"pattern", 2)
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 0.2
	_camera.look_at_from_position(Vector3(0.0, 1.0, 0.0), Vector3.ZERO, Vector3(0.0, 0.0, -1.0))
	_sun.visible = true
	_shine(45.0, 0.0)
	for mode: String in MODES:
		_show(mode)
		await _save("trench_" + mode)
	_pom.set_shader_parameter(&"pom_shadow_steps", 0)
	await _save("trench_unshadowed")
	return {"pixels_per_m": SIZE.y / 0.2, "half_width_m": 0.05, "shadow_m": DEPTH}
