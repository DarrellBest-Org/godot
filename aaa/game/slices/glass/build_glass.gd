extends SceneTree
## Writes glass.tscn: the glass and water materials in front of a checkered wall, with views for the harness. Panes of
## growing thickness, panes of growing roughness, print behind clear and frosted glass, two coloured panes one behind
## the other, bottles, an old dirty window against a bright sky, and a tiled basin of water.
##
##     aaa build res://slices/glass/build_glass.gd
##     aaa build res://slices/glass/build_glass.gd -- res://slices/glass/before.tscn before   (the old glass.tres and
##                                                                                             water.tres everywhere)

const HERE := "res://slices/glass"
## Name, field of view, camera position, what it looks at.
const VIEWS := [
	["view_1_all", 50.0, Vector3(0.0, 1.5, 4.2), Vector3(0.0, 0.75, -0.6)],
	["view_2_thickness", 34.0, Vector3(-1.6, 1.05, 2.4), Vector3(-1.6, 0.8, -0.6)],
	["view_3_frosted", 34.0, Vector3(0.25, 1.05, 2.4), Vector3(0.25, 0.8, -0.6)],
	["view_4_overlap", 34.0, Vector3(1.55, 1.05, 2.0), Vector3(1.55, 0.75, -0.6)],
	["view_5_window", 40.0, Vector3(3.6, 1.2, 1.5), Vector3(3.6, 1.15, -1.0)],
	["view_6_water", 45.0, Vector3(0.0, 1.35, 3.1), Vector3(0.0, 0.0, 1.35)],
]
const THICK := [0.004, 0.03, 0.08, 0.16]
const ROUGH := [0.1, 0.25, 0.4, 0.6]

var _before := false
var _root := Node3D.new()


func _initialize() -> void:
	var args := OS.get_cmdline_user_args()
	var path: String = args[0] if args.size() > 0 else HERE + "/glass.tscn"
	_before = "before" in args
	_root.name = "Glass"
	_light()
	_room()
	for i in 4:
		_pane("Thick%d" % i, Vector3(-2.35 + 0.5 * i, 0.72, -0.35), Vector2(0.4, 1.0), 28.0,
				_glass("glass_window", {"thickness": THICK[i], "dust": 0.0}), THICK[i])
	for i in 4:
		_pane("Rough%d" % i, Vector3(-0.5 + 0.5 * i, 0.72, -0.35), Vector2(0.44, 1.0), 0.0,
				_glass("glass_frosted", {"roughness": ROUGH[i]}), 0.006)
	_pane("Green", Vector3(1.45, 0.62, -0.45), Vector2(0.5, 0.8), 12.0, _glass("glass_bottle", {}), 0.03)
	var amber := {"absorption_color": Color(0.95, 0.62, 0.2), "thickness": 0.02}
	_pane("Amber", Vector3(1.68, 0.72, -0.1), Vector2(0.5, 0.8), -10.0, _glass("glass_bottle", amber), 0.02)
	_bottle("Bottle0", Vector3(1.15, 0.2, 0.05), _glass("glass_bottle", {"thickness": 0.02, "waviness": 0.004}))
	_bottle("Bottle1", Vector3(2.15, 0.2, 0.05), _glass("glass_frosted", {"roughness": 0.3, "thickness": 0.01}))
	_window()
	_water()
	if not _before:
		var sorter := AaaGlassSorter.new()
		sorter.name = "GlassSorter"
		_add(sorter)
	for view: Array in VIEWS:
		var camera := Camera3D.new()
		camera.name = view[0]
		camera.fov = view[1]
		camera.near = 0.05
		camera.far = 200.0
		camera.look_at_from_position(view[2], view[3])
		camera.add_to_group(&"aaa_view", true)
		camera.current = view == VIEWS[0]
		_add(camera)
	var scene := PackedScene.new()
	var failed := scene.pack(_root)
	if failed == OK:
		failed = ResourceSaver.save(scene, path)
	_root.free()
	print("BUILD GLASS_SLICE %s" % ("ok" if failed == OK else error_string(failed)))
	quit(0 if failed == OK else 1)


func _light() -> void:
	var sky_material := ProceduralSkyMaterial.new()
	sky_material.sky_top_color = Color(0.32, 0.5, 0.8)
	sky_material.sky_horizon_color = Color(0.86, 0.9, 0.95)
	sky_material.sky_energy_multiplier = 1.6
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = sky_material
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	environment.ambient_light_energy = 0.7
	var world := WorldEnvironment.new()
	world.name = "World"
	world.environment = environment
	_add(world)
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.light_energy = 1.6
	sun.light_color = Color(1.0, 0.95, 0.86)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 20.0
	sun.look_at_from_position(Vector3(-3.0, 5.0, 4.0), Vector3.ZERO)
	_add(sun)


func _checkers(square: float, light: Color, dark: Color) -> ShaderMaterial:
	var shader := Shader.new()
	shader.code = """shader_type spatial;
uniform float square = 0.1;
uniform vec3 light : source_color;
uniform vec3 dark : source_color;
varying vec3 at;
varying vec3 facing;
void vertex() {
	at = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	facing = abs(NORMAL);
}
void fragment() {
	vec2 p = (facing.y > 0.5 ? at.xz : (facing.x > 0.5 ? at.zy : at.xy)) / square;
	vec2 id = floor(p);
	vec2 soft = clamp((0.5 - abs(fract(p) - 0.5)) / max(fwidth(p), vec2(1e-4)), 0.0, 1.0);
	float even = 1.0 - 2.0 * mod(id.x + id.y, 2.0);
	vec3 hue = 0.75 + 0.25 * cos(vec3(0.0, 2.1, 4.2) + id.x * 0.45);
	ALBEDO = mix(dark, light * hue, 0.5 + 0.5 * even * min(soft.x, soft.y));
	ROUGHNESS = 0.7;
}
"""
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"square", square)
	material.set_shader_parameter(&"light", light)
	material.set_shader_parameter(&"dark", dark)
	return material


func _room() -> void:
	var paint := StandardMaterial3D.new()
	paint.albedo_color = Color(0.45, 0.43, 0.4)
	_box("Wall", Vector3(0.0, 1.0, -1.05), Vector3(5.4, 2.2, 0.1), _checkers(0.1, Color(0.9, 0.86, 0.8), Color(0.12, 0.14, 0.2)))
	_box("Shelf", Vector3(0.0, 0.1, -0.4), Vector3(5.4, 0.2, 1.2), paint)
	# Printed letters: cut out, not blended, or they would be missing from the screen copy the glass reads.
	for i in 3:
		var label := Label3D.new()
		label.name = "Print%d" % i
		label.text = ["E F P", "T O Z L", "P E C F D"][i]
		label.font_size = [150, 110, 80][i]
		label.pixel_size = 0.0014
		label.outline_size = 0
		label.modulate = Color(0.03, 0.03, 0.03)
		label.alpha_cut = Label3D.ALPHA_CUT_DISCARD
		label.position = Vector3(0.25, 1.12 - 0.22 * i, -0.93)
		_add(label)
	_box("Card", Vector3(0.25, 0.88, -0.97), Vector3(1.5, 0.8, 0.05), _plain(Color(0.92, 0.9, 0.85)))


func _window() -> void:
	var wood := _plain(Color(0.24, 0.15, 0.09))
	for side: float in [-1.0, 1.0]:
		_box("Jamb%d" % int(side), Vector3(3.6 + 0.52 * side, 1.15, -0.8), Vector3(0.06, 1.46, 0.1), wood)
		_box("Rail%d" % int(side), Vector3(3.6, 1.15 + 0.7 * side, -0.8), Vector3(0.98, 0.06, 0.1), wood)
	_box("Muntin", Vector3(3.6, 1.15, -0.8), Vector3(0.03, 1.34, 0.05), wood)
	_box("Tower", Vector3(4.6, 1.0, -14.0), Vector3(3.0, 6.0, 3.0), _checkers(0.8, Color(0.6, 0.5, 0.42), Color(0.1, 0.1, 0.12)))
	_box("Ground", Vector3(3.6, -0.6, -20.0), Vector3(60.0, 0.1, 36.0), _plain(Color(0.2, 0.24, 0.14)))
	_pane("DirtyLeft", Vector3(3.35, 1.15, -0.8), Vector2(0.47, 1.34), 0.0, _glass("glass_dirty", {"grime_seed": 2.0, "cracks": 1.0}), 0.004)
	_pane("DirtyRight", Vector3(3.85, 1.15, -0.8), Vector2(0.47, 1.34), 0.0, _glass("glass_window", {}), 0.004)


func _water() -> void:
	var tiles := _checkers(0.1, Color(0.85, 0.92, 0.92), Color(0.2, 0.42, 0.5))
	_box("Floor", Vector3(0.0, -0.35, 1.4), Vector3(3.0, 0.1, 1.6), tiles)
	_box("Step", Vector3(-1.0, -0.2, 1.4), Vector3(1.0, 0.2, 1.6), tiles)
	for side: float in [-1.0, 1.0]:
		_box("End%d" % int(side), Vector3(1.55 * side, -0.12, 1.4), Vector3(0.1, 0.56, 1.8), tiles)
		_box("Side%d" % int(side), Vector3(0.0, -0.12, 1.4 + 0.85 * side), Vector3(3.0, 0.56, 0.1), tiles)
	_box("Post", Vector3(0.6, 0.0, 1.5), Vector3(0.06, 0.7, 0.06), _plain(Color(0.7, 0.12, 0.08)))
	var surface := PlaneMesh.new()
	surface.size = Vector2(3.0, 1.6)
	var water := MeshInstance3D.new()
	water.name = "Water"
	water.mesh = surface
	water.material_override = load("res://materials/water.tres" if _before else "res://materials/water_clear.tres")
	water.position = Vector3(0.0, 0.1, 1.4)
	_add(water)


func _plain(colour: Color) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = colour
	material.roughness = 0.8
	return material


func _glass(base: String, changes: Dictionary) -> Material:
	if _before:
		return load("res://materials/glass.tres")
	var material: ShaderMaterial = load("res://materials/%s.tres" % base)
	if changes.is_empty():
		return material
	material = material.duplicate()
	for key: String in changes:
		material.set_shader_parameter(key, changes[key])
	return material


func _pane(pane_name: String, at: Vector3, size: Vector2, yaw: float, material: Material, thick: float) -> void:
	var pane := _box(pane_name, at, Vector3(size.x, size.y, thick), material)
	pane.rotation_degrees.y = yaw


func _bottle(bottle_name: String, at: Vector3, material: Material) -> void:
	var profile := CylinderMesh.new()
	profile.top_radius = 0.07
	profile.bottom_radius = 0.07
	profile.height = 0.36
	profile.radial_segments = 48
	var bottle := MeshInstance3D.new()
	bottle.name = bottle_name
	bottle.mesh = profile
	bottle.material_override = material
	bottle.position = at + Vector3(0.0, 0.18, 0.0)
	_add(bottle)


func _box(box_name: String, at: Vector3, size: Vector3, material: Material) -> MeshInstance3D:
	var mesh := BoxMesh.new()
	mesh.size = size
	var box := MeshInstance3D.new()
	box.name = box_name
	box.mesh = mesh
	box.material_override = material
	box.position = at
	_add(box)
	return box


func _add(child: Node) -> void:
	_root.add_child(child)
	child.owner = _root
