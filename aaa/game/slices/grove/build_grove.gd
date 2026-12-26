extends SceneTree
## Writes grove.tscn: the grown trees (`aaa grow-tree`) in open dry grass under a clear sky, one of each kind up front,
## the small street-size ones to either side, and a mixed stand behind them that hands over to its distance versions, with views for the harness.
##
##     aaa build res://slices/grove/build_grove.gd

const HERE := "res://slices/grove"
const TREES := "res://foliage/trees/"
const KINDS := [
	"white_alder", "coast_live_oak", "western_sycamore", "fremont_cottonwood", "toyon", "western_redbud",
	"blue_elderberry", "hollyleaf_cherry", "california_black_walnut",
]
const PLACES := {
	"white_alder": Vector3(0.0, 0.0, 0.0), "coast_live_oak": Vector3(-16.0, 0.0, 1.0),
	"western_sycamore": Vector3(14.0, 0.0, -2.0), "fremont_cottonwood": Vector3(38.0, 0.0, -2.0),
	"toyon": Vector3(-52.0, 0.0, 6.0), "western_redbud": Vector3(-43.0, 0.0, 6.0),
	"blue_elderberry": Vector3(-33.5, 0.0, 6.0),
	"hollyleaf_cherry": Vector3(50.0, 0.0, 6.0), "california_black_walnut": Vector3(60.0, 0.0, 5.0),
}
## Name, field of view, camera position, what it looks at.
const VIEWS := [
	["view_1_grove", 48.0, Vector3(-1.0, 1.7, 34.0), Vector3(-1.0, 6.2, 0.0)],
	["view_2_oak", 50.0, Vector3(-14.0, 1.7, 22.0), Vector3(-16.0, 4.8, 1.0)],
	["view_3_sycamore", 50.0, Vector3(10.0, 1.7, 21.0), Vector3(14.0, 7.0, -2.0)],
	["view_4_alder", 50.0, Vector3(3.0, 1.7, 20.0), Vector3(0.0, 6.6, 0.0)],
	["view_5_under_the_oak", 65.0, Vector3(-11.5, 1.65, 6.0), Vector3(-16.5, 2.6, 0.5)],
	["view_6_bark", 45.0, Vector3(11.6, 1.65, 2.4), Vector3(13.8, 2.3, -2.0)],
	["view_7_cottonwood", 50.0, Vector3(34.0, 1.7, 22.0), Vector3(38.0, 7.0, -2.0)],
	["view_8_small_trees", 50.0, Vector3(-43.0, 1.7, 25.0), Vector3(-43.0, 3.2, 6.0)],
	["view_9_cherry_and_walnut", 50.0, Vector3(54.5, 1.7, 23.0), Vector3(55.5, 3.8, 6.0)],
]

var _root := Node3D.new()


func _initialize() -> void:
	_root.name = "Grove"
	_light()
	_ground()
	for kind: String in KINDS:
		var one := _stand(kind.to_pascal_case(), [kind], Vector2.ZERO, 1)
		one.position = PLACES[kind]
		one.scale_range = Vector2.ONE
		one.max_lean = 0.0
	var behind := _stand("Behind", KINDS, Vector2(210.0, 90.0), 34)
	behind.position = Vector3(0.0, 0.0, -78.0)
	behind.spacing = 12.0
	for view: Array in VIEWS:
		var camera := Camera3D.new()
		camera.name = view[0]
		camera.fov = view[1]
		camera.near = 0.1
		camera.far = 1000.0
		camera.look_at_from_position(view[2], view[3])
		camera.add_to_group(&"aaa_view", true)
		camera.current = view == VIEWS[0]
		_add(camera)
	var scene := PackedScene.new()
	var failed := scene.pack(_root)
	if failed == OK:
		failed = ResourceSaver.save(scene, HERE + "/grove.tscn")
	_root.free()
	print("BUILD GROVE %s" % ("ok" if failed == OK else error_string(failed)))
	quit(0 if failed == OK else 1)


func _light() -> void:
	var environment := Environment.new()
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	environment.tonemap_exposure = 2.6
	environment.ssao_enabled = true
	environment.ssao_radius = 1.2
	var world := WorldEnvironment.new()
	world.name = "World"
	world.environment = environment
	_add(world)
	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.shadow_enabled = true
	sun.light_angular_distance = 0.53
	sun.directional_shadow_max_distance = 220.0
	_add(sun)
	var sky := AaaSky.new()
	sky.name = "Sky"
	sky.sun_elevation = 42.0
	sky.sun_bearing = 128.0
	sky.cloud_cover = 0.2
	sky.cloud_resolution = 1024
	sky.clouds_move = false
	sky.visibility_km = 40.0
	_add(sky)
	sky.world = world
	sky.sun_light = sun


func _ground() -> void:
	var soil := "res://assets/polyhaven/brown_mud_dry/brown_mud_dry_"
	var noise := NoiseTexture2D.new()
	noise.seamless = true
	noise.generate_mipmaps = true
	noise.noise = FastNoiseLite.new()
	var material := ShaderMaterial.new()
	material.shader = load(HERE + "/dry_ground.gdshader")
	material.set_shader_parameter(&"soil_albedo", load(soil + "diff_2k.jpg"))
	material.set_shader_parameter(&"soil_normal", load(soil + "nor_gl_2k.jpg"))
	material.set_shader_parameter(&"patches", noise)
	var plane := PlaneMesh.new()
	plane.size = Vector2(800.0, 800.0)
	plane.material = material
	var ground := MeshInstance3D.new()
	ground.name = "Ground"
	ground.mesh = plane
	_add(ground)
	var grass := GroveGrass.new()
	grass.name = "Grass"
	_add(grass)


func _stand(stand_name: String, kinds: Array, region: Vector2, count: int) -> AaaTreeStand:
	var stand := AaaTreeStand.new()
	stand.name = stand_name
	var near: Array[PackedScene] = []
	var far: Array[PackedScene] = []
	for kind: String in kinds:
		near.append(load(TREES + kind + ".glb"))
		far.append(load(TREES + kind + "_far.tscn"))
	stand.models = near
	stand.far_models = far
	stand.region = region
	stand.count = count
	stand.tint_a = Color.WHITE
	stand.tint_b = Color(1.0, 0.95, 0.82)
	_add(stand)
	return stand


func _add(node: Node) -> void:
	_root.add_child(node)
	node.owner = _root
