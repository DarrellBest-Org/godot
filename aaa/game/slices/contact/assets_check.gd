extends SceneTree
## Contact shadows on real assets: a railing, a fence, a ladder, a metal rack, a crate, chairs and plants (Poly Haven
## scans from assets/polyhaven; the railing and fence are thin boxes), under the same low sun as ContactScene. One case
## per process, because the engine's setting changes the frame in ways that depend on what ran before:
##
##     godot --path game --script res://slices/contact/assets_check.gd -- <out png> '<case json>'
##
## Case keys: engine (bool), length (0 to 2), thickness, blur, effect (AaaContactShadows properties), tight (bool),
## reference (bool: a 16384 shadow map, next to no bias), msaa (0 to 3, a Viewport.MSAA; else the project's, which is
## 2x: llvmpipe leaves the depth empty then and the effect does nothing), count (print WORK: the effect's work, see
## AaaContactShadows.count_work; slow, so not when timing). Prints GPU_MS, the mean GPU time of frames 3 to 5 (real on a
## GPU, meaningless on llvmpipe). Needs a renderer. Do not leave an override.cfg with the contact_shadow setting in the
## project: the case sets the project setting itself, and an override would turn the engine's on in every case.

const SIZE := Vector2i(960, 540)
const ASSETS := "res://assets/polyhaven/"
const SUN_AT := Vector3(-0.8, 0.52, -0.6)

## [folder, file, position, yaw degrees, scale]
const SCANS: Array = [
	["wooden_ladder", "wooden_ladder_1k.gltf", Vector3(-2.3, 0.0, -0.4), 20.0, 1.0],
	["worn_metal_rack", "worn_metal_rack_1k.gltf", Vector3(-0.6, 0.0, -0.9), 0.0, 1.0],
	["wooden_crate_01", "wooden_crate_01_1k.gltf", Vector3(1.0, 0.0, -0.3), 15.0, 1.0],
	["SchoolChair_01", "SchoolChair_01_1k.gltf", Vector3(2.0, 0.0, 0.2), -30.0, 1.0],
	["SchoolChair_01", "SchoolChair_01_1k.gltf", Vector3(2.6, 0.0, -0.5), 80.0, 1.0],
	["shrub_04", "shrub_04_1k.gltf", Vector3(-3.4, 0.0, 0.6), 0.0, 1.0],
	["fern_02", "fern_02_1k.gltf", Vector3(0.3, 0.0, 0.5), 0.0, 1.0],
	["fern_02", "fern_02_1k.gltf", Vector3(-1.3, 0.0, 0.7), 140.0, 1.0],
	["weed_plant_02", "weed_plant_02_1k.gltf", Vector3(3.3, 0.0, 0.5), 0.0, 1.0],
	["dry_branches_medium_01", "dry_branches_medium_01_1k.gltf", Vector3(0.2, 0.0, -1.6), 40.0, 1.0],
	["metal_trash_can", "metal_trash_can_1k.gltf", Vector3(4.0, 0.0, -0.8), 0.0, 1.0],
]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var case: Dictionary = JSON.parse_string(args[1]) if args.size() > 1 else {}
	root.size = SIZE
	if case.has("msaa"):
		root.msaa_3d = int(case["msaa"]) as Viewport.MSAA
	if case.has("effect") and root.msaa_3d == Viewport.MSAA_2X and "llvmpipe" in RenderingServer.get_video_adapter_name():
		push_warning("assets_check: llvmpipe leaves the depth empty under 2x MSAA, so the effect does nothing; use msaa 0 or 2")
	ProjectSettings.set_setting("rendering/lights_and_shadows/contact_shadow/enabled", case.get("engine", false))
	if case.get("engine", false):
		ProjectSettings.set_setting("rendering/lights_and_shadows/contact_shadow/shadow_length", int(case.get("length", 2)))
		ProjectSettings.set_setting("rendering/lights_and_shadows/contact_shadow/surface_thickness", float(case.get("thickness", 0.01)))
	var world := Node3D.new()
	root.add_child(world)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.3, 0.4, 0.5)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.75, 0.87, 1.0)
	environment.ambient_light_energy = 0.35
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var holder := WorldEnvironment.new()
	holder.environment = environment
	world.add_child(holder)

	var sun := DirectionalLight3D.new()
	sun.basis = Basis.looking_at(-SUN_AT.normalized())
	sun.light_color = Color(1.0, 0.9, 0.78)
	sun.light_energy = 2.2
	sun.light_angular_distance = 0.8
	sun.shadow_enabled = true
	sun.shadow_bias = 0.04
	sun.shadow_normal_bias = 1.2
	sun.shadow_blur = 1.2
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun.directional_shadow_max_distance = 45.0
	var atlas := 4096
	if case.get("reference", false):
		atlas = 16384
		sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
		sun.directional_shadow_max_distance = 20.0
		sun.shadow_bias = 0.02
		sun.shadow_normal_bias = 1.0
		sun.shadow_blur = 0.5
		sun.light_angular_distance = 0.0
	if case.get("engine", false):
		sun.set("shadow_contact_shadows_allow", true)
		if case.has("blur"):
			sun.set("shadow_contact_shadows_blur", float(case["blur"]))
	RenderingServer.directional_shadow_atlas_set_size(atlas, atlas <= 8192)
	if case.get("tight", false):
		AaaShadowTuning.tighten(sun)
	world.add_child(sun)

	var floor_mesh := BoxMesh.new()
	floor_mesh.size = Vector3(30.0, 0.2, 30.0)
	_put(world, floor_mesh, Vector3(0.0, -0.1, 0.0), Color(0.55, 0.52, 0.48))
	_railing(world, Vector3(-4.2, 0.0, -2.2), 9, 0.9)
	_fence(world, Vector3(-4.0, 0.0, -3.4), 22, 1.5)
	for scan: Array in SCANS:
		var path: String = ASSETS + scan[0] + "/" + scan[1]
		var packed := load(path) as PackedScene
		if packed == null:
			push_error("assets_check: %s did not load" % path)
			continue
		var node := packed.instantiate() as Node3D
		node.position = scan[2]
		node.rotation_degrees.y = scan[3]
		node.scale = Vector3.ONE * float(scan[4])
		world.add_child(node)

	var camera := Camera3D.new()
	camera.fov = 52.0
	world.add_child(camera)
	camera.look_at_from_position(Vector3(0.3, 1.5, 5.6), Vector3(0.0, 0.5, -0.8))
	camera.current = true
	var contact: AaaContactShadows = null
	if case.has("effect"):
		contact = AaaContactShadows.new()
		contact.count_work = case.get("count", false)
		contact.follow(sun)
		contact.fill_from(environment)
		for property: String in case["effect"]:
			contact.set(property, case["effect"][property])
		var compositor := Compositor.new()
		compositor.compositor_effects = [contact]
		camera.compositor = compositor
	RenderingServer.viewport_set_measure_render_time(root.get_viewport_rid(), true)
	var gpu := 0.0
	var counted := 0
	for i in 8:
		await RenderingServer.frame_post_draw
		if i >= 3 and i < 6:
			gpu += RenderingServer.viewport_get_measured_render_time_gpu(root.get_viewport_rid())
			counted += 1
	print("GPU_MS %.3f" % (gpu / counted))
	if contact != null and contact.count_work:
		print("WORK " + JSON.stringify(contact.work))
	root.get_texture().get_image().save_png(args[0])
	quit(0)


func _put(parent: Node3D, mesh: Mesh, at: Vector3, color: Color) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.position = at
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.roughness = 0.8
	node.material_override = material
	parent.add_child(node)
	return node


## Posts 8 cm square and 0.9 m tall, a top rail and a mid rail 4 cm thick: a stair railing.
func _railing(world: Node3D, from: Vector3, posts: int, height: float) -> void:
	var color := Color(0.25, 0.27, 0.3)
	for i in posts:
		var post := BoxMesh.new()
		post.size = Vector3(0.08, height, 0.08)
		_put(world, post, from + Vector3(i * 0.9, height * 0.5, 0.0), color)
	for level: float in [height, height * 0.5]:
		var rail := BoxMesh.new()
		rail.size = Vector3((posts - 1) * 0.9, 0.04, 0.04)
		_put(world, rail, from + Vector3((posts - 1) * 0.45, level, 0.0), color)


## A fence of 2 cm pickets 10 cm apart with two rails: thin casters that shadow maps lose at a distance.
func _fence(world: Node3D, from: Vector3, pickets: int, height: float) -> void:
	var color := Color(0.62, 0.5, 0.36)
	for i in pickets:
		var picket := BoxMesh.new()
		picket.size = Vector3(0.02, height, 0.015)
		_put(world, picket, from + Vector3(i * 0.1, height * 0.5, 0.0), color)
	for level: float in [0.25, height - 0.2]:
		var rail := BoxMesh.new()
		rail.size = Vector3(pickets * 0.1, 0.05, 0.03)
		_put(world, rail, from + Vector3(pickets * 0.05, level, -0.03), color)
