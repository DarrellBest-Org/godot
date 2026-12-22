extends SceneTree
## Writes shimmer.tscn, the small floor that measures moire and shimmer (`aaa stability --scene
## res://slices/shimmer/shimmer.tscn`): the pool's deck tile running 80 m to the horizon, a wet patch of it in the
## sun's glare and a field of the pool's thin litter, under the pool's sun and sky. No bake, no fog, no exposure
## metering: only the floor and the debris can change from frame to frame.
##
##     aaa build res://slices/shimmer/build_shimmer.gd

const OUT := "res://slices/shimmer/shimmer.tscn"
const FLOOR := Vector2(60.0, 80.0)
const EYE := 1.65
const SKY_HDRI := "res://assets/polyhaven/je_gray_02/je_gray_02_4k.hdr"
## The photo's sun: u across the panorama (as in build_pool.gd) and degrees above the horizon.
const SKY_SUN_U := 0.5996
const SUN_ELEVATION := 21.4
## Degrees right of straight ahead (-Z): in front of the viewer, so the wet tile glitters.
const SUN_BEARING := 12.0
## Name, position, what it looks at.
const VIEWS := [
	["view_1_floor", Vector3(14.0, EYE, 0.0), Vector3(13.6, 0.0, -4.0)],
	["view_2_debris", Vector3(-6.0, EYE, 0.0), Vector3(-6.0, 0.0, -3.4)],
	["view_3_wet", Vector3(2.5, EYE, 0.0), Vector3(2.8, 0.0, -4.0)],
]

var _root: Node3D


func _initialize() -> void:
	_root = Node3D.new()
	_root.name = "Shimmer"
	_root.set_script(load("res://slices/shimmer/shimmer.gd"))
	_floor("Floor", Vector3(0.0, 0.0, -FLOOR.y * 0.5 + 5.0), FLOOR, load("res://materials/tile_floor.tres"))
	# The same tile under standing water and damp nearly everywhere, 4 mm up so that it hides the dry one.
	var wet: ShaderMaterial = load("res://materials/tile_floor.tres").duplicate()
	wet.resource_name = "tile_floor_wet"
	wet.set_shader_parameter(&"wetness", 1.0)
	wet.set_shader_parameter(&"grime", 0.2)
	_floor("WetPatch", Vector3(3.4, 0.004, -7.0), Vector2(6.0, 10.0), wet)
	_debris()
	_light()
	for view: Array in VIEWS:
		var camera := Camera3D.new()
		camera.name = view[0]
		camera.fov = 68.0
		camera.near = 0.05
		camera.far = 200.0
		camera.transform = Transform3D(Basis.looking_at(view[2] - view[1]), view[1])
		_add(_root, camera)
		camera.add_to_group(&"aaa_view", true)
	(_root.get_node(^"view_1_floor") as Camera3D).current = true
	var packed := PackedScene.new()
	var error := packed.pack(_root)
	if error == OK:
		error = ResourceSaver.save(packed, OUT)
	print("BUILD %s %s" % ["OK" if error == OK else "FAIL", OUT])
	_root.free()
	quit(0 if error == OK else 1)


func _floor(node_name: String, at: Vector3, size: Vector2, material: Material) -> void:
	var plane := PlaneMesh.new()
	plane.size = size
	plane.material = material
	var node := MeshInstance3D.new()
	node.name = node_name
	node.mesh = plane
	node.position = at
	_add(_root, node)


## Thin litter as the pool's deck has it (build_pool.gd `_rubble`): crumbs, plaster and tile chips of 1 to 10 cm.
func _debris() -> void:
	var field: Node3D = load("res://addons/aaa_rubble/rubble_field.gd").new()
	field.name = "Debris"
	field.position = Vector3(-6.0, 0.0, -8.0)
	field.set(&"footprint", Vector2(11.0, 13.0))
	field.set(&"peak_height", 0.01)
	field.set(&"rectangular", true)
	field.set(&"fragment_count", 22000)
	field.set(&"seed", 11)
	field.set(&"size_min", 0.01)
	field.set(&"size_max", 0.1)
	field.set(&"size_exponent", 2.0)
	field.set(&"small_size", 0.025)
	field.set(&"large_size", 0.06)
	field.set(&"cell_size", 8.0)
	field.set(&"kind_shares", PackedFloat32Array([0.4, 0.3, 0.25, 0.05]))
	field.set(&"dust_bed", false)
	var scans: Array[PackedScene] = []
	for rock: String in ["moon_rock_01", "moon_rock_02", "moon_rock_04"]:
		scans.append(load("res://assets/polyhaven/%s/%s_1k.gltf" % [rock, rock]))
	field.set(&"scan_scenes", scans)
	var kit := ShaderMaterial.new()
	kit.shader = load("res://addons/aaa_rubble/rubble_kit.gdshader")
	kit.set_shader_parameter(&"grain_normal", load("res://assets/polyhaven/concrete_debris/concrete_debris_nor_gl_2k.jpg"))
	kit.set_shader_parameter(&"use_grain_normal", true)
	field.set(&"material", kit)
	_add(_root, field)


## The pool's sky and sun (build_pool.gd `_build_lighting`) without the bake, the fog and the metering.
func _light() -> void:
	var bearing := deg_to_rad(SUN_BEARING)
	var elevation := deg_to_rad(SUN_ELEVATION)
	var to_sun := Vector3(sin(bearing) * cos(elevation), sin(elevation), -cos(bearing) * cos(elevation))
	var panorama := PanoramaSkyMaterial.new()
	panorama.panorama = load(SKY_HDRI)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = panorama
	environment.sky.radiance_size = Sky.RADIANCE_SIZE_256
	environment.sky_rotation = Vector3(0.0, fposmod(SKY_SUN_U * TAU - bearing, TAU), 0.0)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.ambient_light_energy = 0.8
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	environment.tonemap_exposure = 1.0  # outdoors: the pool's 4 is for a dim hall
	environment.tonemap_white = 8.0
	environment.adjustment_enabled = true
	environment.adjustment_contrast = 1.2
	environment.ssao_enabled = true
	environment.ssao_radius = 0.6
	environment.ssao_intensity = 2.0
	environment.glow_enabled = true
	environment.glow_intensity = 0.15
	environment.glow_bloom = 0.0
	environment.glow_hdr_threshold = 1.2
	var world := WorldEnvironment.new()
	world.name = "WorldEnvironment"
	world.environment = environment
	_add(_root, world)
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.transform = Transform3D(Basis.looking_at(-to_sun), to_sun * 40.0)
	sun.light_color = Color(1.0, 0.84, 0.66)
	sun.light_energy = 2.0
	sun.light_angular_distance = 0.8
	sun.shadow_enabled = true
	sun.shadow_bias = 0.04
	sun.shadow_normal_bias = 1.2
	sun.shadow_blur = 1.2
	sun.directional_shadow_max_distance = 45.0
	_add(_root, sun)


func _add(parent: Node, node: Node) -> void:
	parent.add_child(node)
	node.owner = _root
