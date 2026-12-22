extends SceneTree
## Assembles the water test slice and saves it as `water_test.tscn`:
##
##     godot --headless --path game --script res://slices/water_test/build_water_test.gd
##
## A tiled tank, 6 x 4 m, in a roofless plastered room: treads from 0.1 to 1.8 m under the water along X, a timber post,
## a steel handrail, a stone block and a ball standing in or floating on it, and the sun through a window opening.
##
## Space: the deck is Y = 0, the water Y = -0.12, X the tank's length, the window wall on -Z.

const OUT := "res://slices/water_test/water_test.tscn"
const WATER_Y := -0.12
const HALF := Vector2(3.0, 2.0)
const ROOM := Vector2(4.4, 3.2)
const WALL := 3.4
## Tread depths below the surface, from the -X end; the last runs to the +X end.
const DEPTHS: Array[float] = [0.1, 0.35, 0.65, 1.0, 1.4, 1.8]
const TREAD := 0.55
const BELOW := 20  # the visual layer the mirror leaves out on a stock Godot
const SUN_ELEVATION := 40.0
const SUN_AZIMUTH := 24.0
const TILE := preload("res://slices/water_test/tank_tile.gdshader")

var _root: Node3D
var _lit: Array[ShaderMaterial] = []


func _initialize() -> void:
	_root = Node3D.new()
	_root.name = "WaterTest"
	_root.set_script(load("res://slices/water_test/water_test.gd"))
	_build_tank()
	_build_room()
	_build_things()
	_build_light()
	_build_water()
	_build_views()
	var packed := PackedScene.new()
	var error := packed.pack(_root)
	if error == OK:
		error = ResourceSaver.save(packed, OUT)
	print("BUILD %s %s" % ["OK" if error == OK else "FAIL", OUT])
	_root.free()
	quit(0 if error == OK else 1)


func _add(parent: Node, child: Node) -> void:
	parent.add_child(child, true)
	child.owner = _root


func _group(group_name: String) -> Node3D:
	var node := Node3D.new()
	node.name = group_name
	_add(_root, node)
	return node


func _material(parameters: Dictionary) -> ShaderMaterial:
	var material := ShaderMaterial.new()
	material.shader = TILE
	for parameter: String in parameters:
		material.set_shader_parameter(parameter, parameters[parameter])
	_lit.append(material)
	return material


## A box from corner to corner.
func _box(parent: Node3D, low: Vector3, high: Vector3, material: Material, layer := 1) -> void:
	var mesh := BoxMesh.new()
	mesh.size = high - low
	var instance := MeshInstance3D.new()
	instance.name = "Box"
	instance.mesh = mesh
	instance.material_override = material
	instance.position = (low + high) * 0.5
	instance.layers = 1 << (layer - 1)
	if high.y - low.y < 0.05:  # the coping: its 12 mm shadow is finer than the shadow map
		instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_add(parent, instance)


func _build_tank() -> void:
	var tank := _group("Tank")
	var tile := _material({})
	# Treads: each a block down to the tank's underside.
	var x := -HALF.x
	for i in DEPTHS.size():
		var end := HALF.x if i == DEPTHS.size() - 1 else x + TREAD
		_box(tank, Vector3(x, WATER_Y - 2.0, -HALF.y), Vector3(end, WATER_Y - DEPTHS[i], HALF.y), tile, BELOW)
		x = end
	# Walls, split at the water: the mirror camera looks up from below it.
	for side: Array in [
		[Vector2(-HALF.x - 0.2, -HALF.y - 0.2), Vector2(HALF.x + 0.2, -HALF.y)],
		[Vector2(-HALF.x - 0.2, HALF.y), Vector2(HALF.x + 0.2, HALF.y + 0.2)],
		[Vector2(-HALF.x - 0.2, -HALF.y), Vector2(-HALF.x, HALF.y)],
		[Vector2(HALF.x, -HALF.y), Vector2(HALF.x + 0.2, HALF.y)],
	]:
		var a: Vector2 = side[0]
		var b: Vector2 = side[1]
		_box(tank, Vector3(a.x, WATER_Y - 2.0, a.y), Vector3(b.x, WATER_Y, b.y), tile, BELOW)
		_box(tank, Vector3(a.x, WATER_Y, a.y), Vector3(b.x, 0.0, b.y), tile)


func _build_room() -> void:
	var room := _group("Room")
	var deck := _material({
		"color_a": Color(0.56, 0.52, 0.46), "color_b": Color(0.45, 0.42, 0.38), "accent_share": 0.5, "tile_size": 0.3,
		"glaze_roughness": 0.42, "grout_color": Color(0.34, 0.32, 0.29), "grime": 0.7,
	})
	var plaster := load("res://materials/plaster.tres") as Material
	var stone := _material({"color_a": Color(0.66, 0.64, 0.6), "tile_size": 0.0, "glaze_roughness": 0.55, "grime": 0.6})
	var inner := HALF + Vector2(0.2, 0.2)
	_box(room, Vector3(-ROOM.x, -0.1, -ROOM.y), Vector3(ROOM.x, 0.0, -inner.y), deck)
	_box(room, Vector3(-ROOM.x, -0.1, inner.y), Vector3(ROOM.x, 0.0, ROOM.y), deck)
	_box(room, Vector3(-ROOM.x, -0.1, -inner.y), Vector3(-inner.x, 0.0, inner.y), deck)
	_box(room, Vector3(inner.x, -0.1, -inner.y), Vector3(ROOM.x, 0.0, inner.y), deck)
	# Stone coping, a little proud of the deck and reaching over the water.
	_box(room, Vector3(-inner.x - 0.1, -0.02, -inner.y - 0.1), Vector3(inner.x + 0.1, 0.012, -HALF.y + 0.02), stone)
	_box(room, Vector3(-inner.x - 0.1, -0.02, HALF.y - 0.02), Vector3(inner.x + 0.1, 0.012, inner.y + 0.1), stone)
	_box(room, Vector3(-inner.x - 0.1, -0.02, -HALF.y + 0.02), Vector3(-HALF.x + 0.02, 0.012, HALF.y - 0.02), stone)
	_box(room, Vector3(HALF.x - 0.02, -0.02, -HALF.y + 0.02), Vector3(inner.x + 0.1, 0.012, HALF.y - 0.02), stone)
	# The window wall: an opening 2.6 m wide from 0.7 to 2.9 m, with a mullion and a transom.
	var z := -ROOM.y
	_box(room, Vector3(-ROOM.x, 0.0, z - 0.3), Vector3(-1.5, WALL, z), plaster)
	_box(room, Vector3(1.1, 0.0, z - 0.3), Vector3(ROOM.x, WALL, z), plaster)
	_box(room, Vector3(-1.5, 0.0, z - 0.3), Vector3(1.1, 0.7, z), plaster)
	_box(room, Vector3(-1.5, 2.9, z - 0.3), Vector3(1.1, WALL, z), plaster)
	_box(room, Vector3(-0.23, 0.7, z - 0.18), Vector3(-0.17, 2.9, z - 0.12), stone)
	_box(room, Vector3(-1.5, 2.05, z - 0.18), Vector3(1.1, 2.1, z - 0.12), stone)
	_box(room, Vector3(-ROOM.x - 0.3, 0.0, z - 0.3), Vector3(-ROOM.x, WALL, ROOM.y), plaster)
	_box(room, Vector3(ROOM.x, 0.0, z - 0.3), Vector3(ROOM.x + 0.3, WALL, ROOM.y), plaster)


## One mesh drawn as two halves, above and below the water.
func _pierce(parent: Node3D, node_name: String, mesh: Mesh, at: Transform3D, parameters: Dictionary) -> void:
	for side: int in [1, -1]:
		var instance := MeshInstance3D.new()
		instance.name = node_name + ("Above" if side > 0 else "Below")
		instance.mesh = mesh
		var own := parameters.duplicate()
		own["keep_side"] = side
		own["cut_y"] = WATER_Y
		own["tile_size"] = 0.0
		instance.material_override = _material(own)
		instance.transform = at
		instance.layers = 1 if side > 0 else 1 << (BELOW - 1)
		_add(parent, instance)


func _build_things() -> void:
	var things := _group("Things")
	var post := CylinderMesh.new()
	post.top_radius = 0.075
	post.bottom_radius = 0.08
	post.height = 2.7
	_pierce(things, "Post", post, Transform3D(Basis(Vector3.FORWARD, 0.05), Vector3(1.0, WATER_Y - 0.5, 0.25)),
			{"color_a": Color(0.42, 0.31, 0.2), "grain": 1.0, "glaze_roughness": 0.8, "grime": 0.5, "wet_height": 0.09})
	var rail := CylinderMesh.new()
	rail.top_radius = 0.021
	rail.bottom_radius = 0.021
	rail.height = 1.7
	for z: float in [-1.15, -0.65]:
		_pierce(things, "Rail", rail, Transform3D(Basis(Vector3.BACK, 0.5), Vector3(-1.75, 0.15, z)),
				{"color_a": Color(0.72, 0.73, 0.74), "glaze_roughness": 0.22, "grime": 0.2, "wet_height": 0.02})
	var block := BoxMesh.new()
	block.size = Vector3(0.6, 0.75, 0.45)
	_pierce(things, "Block", block, Transform3D(Basis(Vector3.UP, 0.5), Vector3(-1.6, WATER_Y - 0.2, 0.95)),
			{"color_a": Color(0.6, 0.57, 0.52), "glaze_roughness": 0.8, "grime": 0.9, "wet_height": 0.07})
	var ball := SphereMesh.new()
	ball.radius = 0.13
	ball.height = 0.26
	_pierce(things, "Ball", ball, Transform3D(Basis.IDENTITY, Vector3(0.15, WATER_Y + 0.075, 1.0)),
			{"color_a": Color(0.75, 0.1, 0.06), "glaze_roughness": 0.3, "grime": 0.3, "wet_height": 0.012})


func _build_light() -> void:
	var lighting := _group("Lighting")
	var sky_material := ShaderMaterial.new()
	sky_material.shader = load("res://slices/water_test/water_sky.gdshader") as Shader
	var sky := Sky.new()
	sky.sky_material = sky_material
	sky.radiance_size = Sky.RADIANCE_SIZE_256
	sky.process_mode = Sky.PROCESS_MODE_QUALITY
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = sky
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.ambient_light_energy = 0.8  # the walls hide about half the sky, and light them back
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	environment.tonemap_exposure = 1.25
	environment.tonemap_white = 8.0
	environment.ssao_enabled = true
	environment.ssao_radius = 0.8
	environment.ssao_intensity = 2.0
	environment.glow_enabled = true
	environment.glow_intensity = 0.35
	environment.glow_hdr_threshold = 1.5
	var world := WorldEnvironment.new()
	world.name = "WorldEnvironment"
	world.environment = environment
	_add(lighting, world)

	var elevation := deg_to_rad(SUN_ELEVATION)
	var azimuth := deg_to_rad(SUN_AZIMUTH)
	var to_sun := Vector3(-sin(azimuth) * cos(elevation), sin(elevation), -cos(azimuth) * cos(elevation))
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.transform = Transform3D(Basis.looking_at(-to_sun), to_sun * 20.0)
	sun.light_color = Color(1.0, 0.93, 0.82)
	sun.light_energy = 3.2
	sun.light_angular_distance = 0.53
	sun.shadow_enabled = true
	sun.shadow_bias = 0.03
	sun.shadow_normal_bias = 1.0
	sun.shadow_blur = 0.6
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	sun.directional_shadow_max_distance = 16.0
	_add(lighting, sun)


func _build_water() -> void:
	var water := AaaWaterSurface.new()
	water.name = "Water"
	water.position = Vector3(0.0, WATER_Y, 0.0)
	water.size = HALF * 2.0
	water.preset = AaaWaterSurface.Preset.CLEAR_POOL
	water.receiver_layer = BELOW
	water.caustic_depths = PackedFloat32Array(DEPTHS)
	water.caustic_receivers = _lit
	water.reflection_distance = 3.0
	_add(_root, water)
	water.sun = _root.get_node(^"Lighting/Sun") as DirectionalLight3D


func _build_views() -> void:
	var views := _group("Views")
	_view(views, "view_1_overview", Vector3(3.9, 1.75, 2.9), Vector3(-0.9, -0.5, -0.5))
	_view(views, "view_2_low", Vector3(3.6, 0.3, 1.7), Vector3(-1.5, -0.05, -0.8))
	_view(views, "view_3_steps", Vector3(-3.3, 1.6, 2.6), Vector3(-0.4, -0.7, 0.0))
	_view(views, "view_4_waterline", Vector3(1.75, 0.35, 1.0), Vector3(0.75, -0.2, 0.15))
	_view(views, "view_5_window", Vector3(0.7, 1.5, 3.1), Vector3(-0.4, 0.1, -3.2))


func _view(parent: Node3D, view_name: String, from: Vector3, target: Vector3) -> void:
	var camera := Camera3D.new()
	camera.name = view_name
	camera.fov = 55.0
	camera.near = 0.05
	camera.far = 100.0
	camera.position = from
	camera.basis = Basis.looking_at(target - from)
	camera.add_to_group(&"aaa_view", true)
	_add(parent, camera)
