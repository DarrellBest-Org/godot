extends SceneTree
## Writes displacement.tscn: a cobbled street against a brick wall with a gravel strip, all flat quads with the displaced
## materials, some props standing in them and a low sun.
##
##     aaa build res://slices/displacement/build_displacement.gd

const HERE := "res://slices/displacement"
## Name, field of view, position, what it looks at.
const VIEWS := [
	["view_1_street", 50.0, Vector3(1.6, 1.6, 3.2), Vector3(-0.6, 0.2, -0.8)],
	["view_2_cobbles", 40.0, Vector3(0.6, 0.7, 1.7), Vector3(0.0, 0.0, 0.6)],
	["view_3_brick", 40.0, Vector3(-1.5, 1.1, -0.7), Vector3(-0.6, 0.9, -2.0)],
	["view_4_gravel", 40.0, Vector3(2.6, 0.6, 1.5), Vector3(3.1, 0.0, 0.6)],
]


func _initialize() -> void:
	var scene_root := Node3D.new()
	scene_root.name = "Displacement"
	var street := _quad(scene_root, "Street", Vector2(8.0, 8.0), "cobble_street")
	street.position = Vector3(-2.0, 0.0, 2.0)
	var gravel := _quad(scene_root, "Gravel", Vector2(6.0, 8.0), "gravel_ground")
	gravel.position = Vector3(5.0, 0.0, 2.0)
	var wall := _quad(scene_root, "Wall", Vector2(14.0, 4.0), "brick_wall")
	wall.rotation_degrees.x = 90.0
	wall.position = Vector3(1.0, 1.96, -2.0)

	var ball := MeshInstance3D.new()
	ball.name = "Ball"
	ball.mesh = SphereMesh.new()
	(ball.mesh as SphereMesh).radius = 0.11
	(ball.mesh as SphereMesh).height = 0.22
	ball.position = Vector3(0.1, 0.1, 0.7)
	_add(scene_root, ball)
	var kerb := MeshInstance3D.new()
	kerb.name = "Kerb"
	kerb.mesh = BoxMesh.new()
	(kerb.mesh as BoxMesh).size = Vector3(0.15, 0.3, 8.0)
	kerb.position = Vector3(2.0, -0.05, 2.0)
	_add(scene_root, kerb)
	for prop: MeshInstance3D in [ball, kerb]:
		var plain := StandardMaterial3D.new()
		plain.albedo_color = Color(0.45, 0.43, 0.4)
		plain.roughness = 0.9
		prop.material_override = plain

	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = ProceduralSkyMaterial.new()
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.ambient_light_energy = 0.8
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	environment.ssao_enabled = true
	environment.ssao_radius = 0.1
	var world := WorldEnvironment.new()
	world.name = "World"
	world.environment = environment
	_add(scene_root, world)
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.light_energy = 2.2
	sun.light_color = Color(1.0, 0.93, 0.82)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 20.0
	sun.look_at_from_position(Vector3(-1.0, 0.85, 1.1), Vector3.ZERO)
	_add(scene_root, sun)

	for view: Array in VIEWS:
		var camera := Camera3D.new()
		camera.name = view[0]
		camera.fov = view[1]
		camera.look_at_from_position(view[2], view[3])
		camera.add_to_group(&"aaa_view", true)
		camera.current = view == VIEWS[0]
		_add(scene_root, camera)

	var scene := PackedScene.new()
	var failed := scene.pack(scene_root)
	if failed == OK:
		failed = ResourceSaver.save(scene, HERE + "/displacement.tscn")
	scene_root.free()
	print("BUILD DISPLACEMENT %s" % ("ok" if failed == OK else error_string(failed)))
	quit(0 if failed == OK else 1)


func _quad(parent: Node, quad_name: String, size: Vector2, material: String) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.name = quad_name
	instance.mesh = PlaneMesh.new()
	(instance.mesh as PlaneMesh).size = size
	instance.material_override = load("res://materials/%s.tres" % material)
	_add(parent, instance)
	return instance


func _add(parent: Node, child: Node) -> void:
	parent.add_child(child)
	child.owner = parent
