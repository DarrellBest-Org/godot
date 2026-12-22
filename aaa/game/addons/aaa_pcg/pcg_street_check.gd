extends SceneTree
## Renders before (`before.png`) and after (`after.png`) 1280 x 720 eye-height shots of a 60 m neglected street
## dressed by `AaaPcgGraph`: weathered lamp posts, metal bins and trash bags along both kerbs (CurveSource),
## ferns, nettles, weeds and grass on both verges (PoissonSource + PolygonFilter + NoiseFilter patches), and
## small masonry rubble hugging both walls (PoissonSource + DistanceFilter to walls + NoiseFilter). Prints one
## `BUILD PCG_STREET {json}` line:
##
##     godot --path game --script res://addons/aaa_pcg/pcg_street_check.gd -- <out dir>

const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")
const PcgGraph := preload("res://addons/aaa_pcg/pcg_graph.gd")
const PoissonSource := preload("res://addons/aaa_pcg/nodes/poisson_source.gd")
const CurveSource := preload("res://addons/aaa_pcg/nodes/curve_source.gd")
const NoiseFilter := preload("res://addons/aaa_pcg/nodes/noise_filter.gd")
const PolygonFilter := preload("res://addons/aaa_pcg/nodes/polygon_filter.gd")
const DistanceFilter := preload("res://addons/aaa_pcg/nodes/distance_filter.gd")
const DensityFilter := preload("res://addons/aaa_pcg/nodes/density_filter.gd")
const TransformNode := preload("res://addons/aaa_pcg/nodes/transform_node.gd")
const MergeNode := preload("res://addons/aaa_pcg/nodes/merge.gd")
const SelfPrune := preload("res://addons/aaa_pcg/nodes/self_prune.gd")
const MultiMeshOutput := preload("res://addons/aaa_pcg/nodes/multimesh_output.gd")
const SceneOutput := preload("res://addons/aaa_pcg/nodes/scene_output.gd")
const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")

const SIZE := Vector2i(1280, 720)
const PLANT_SHADER := "res://addons/aaa_foliage/shaders/plant.gdshader"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: pcg_street_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


func _render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	viewport.msaa_3d = Viewport.MSAA_4X
	var scene := _build_street()
	viewport.add_child(scene)
	var camera := Camera3D.new()
	camera.fov = 54.0
	camera.near = 0.1
	camera.far = 160.0
	camera.look_at_from_position(Vector3(-2.3, 1.62, -2.2), Vector3(0.7, 1.35, -30.0), Vector3.UP)
	viewport.add_child(camera)
	root.add_child(viewport)
	await _save(viewport, out_dir, "before.png")

	var graph := _build_graph()
	var region := Rect2(-7.55, -60.0, 15.1, 60.0)
	var ground := PcgGround.from_callable(_street_height, func(_x: float, _z: float) -> Vector3: return Vector3.UP)
	var res := graph.evaluate(region, ground)
	if not res.ok:
		push_error("pcg_street_check: graph failed: %s" % res.error)
		viewport.free()
		return 1
	var dressed := Node3D.new()
	dressed.name = "Dressed"
	scene.add_child(dressed)
	res.spawn(dressed)
	await _save(viewport, out_dir, "after.png")

	var summary := _measure(res)
	summary["files"] = ["before.png", "after.png"]
	summary["size"] = [SIZE.x, SIZE.y]
	print("BUILD PCG_STREET " + JSON.stringify(summary))
	viewport.free()
	return 0


static func _street_height(x: float, _z: float) -> float:
	var ax := absf(x)
	if ax < 3.5:
		return 0.0  # roadway
	if ax < 5.7:
		return 0.15  # kerb & sidewalk
	return 0.14  # dirt verge


func _build_street() -> Node3D:
	var world := Node3D.new()
	var env := Environment.new()
	var sky := Sky.new()
	var psky := PhysicalSkyMaterial.new()
	psky.rayleigh_coefficient = 2.0
	psky.turbidity = 4.5
	psky.mie_coefficient = 0.006
	psky.ground_color = Color(0.28, 0.25, 0.22)
	psky.energy_multiplier = 1.15
	sky.sky_material = psky
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_sky_contribution = 0.9
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	env.tonemap_exposure = 0.95
	env.fog_enabled = true
	env.fog_light_color = Color(0.76, 0.80, 0.86)
	env.fog_density = 0.0028
	var we := WorldEnvironment.new()
	we.environment = env
	world.add_child(we)

	var sun := DirectionalLight3D.new()
	sun.light_color = Color(1.0, 0.93, 0.82)
	sun.light_energy = 3.2
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun.directional_shadow_max_distance = 85.0
	sun.rotation_degrees = Vector3(-22.0, 56.0, 0.0)
	world.add_child(sun)

	var road_mat := (load("res://materials/concrete.tres") as ShaderMaterial).duplicate() as ShaderMaterial
	road_mat.set_shader_parameter(&"tint", Color(0.25, 0.26, 0.28, 1.0))
	road_mat.set_shader_parameter(&"brightness", 0.52)
	road_mat.set_shader_parameter(&"stain", 0.5)
	road_mat.set_shader_parameter(&"wetness", 0.22)
	var walk_mat := load("res://materials/concrete.tres") as Material
	var kerb_mat := load("res://materials/stone.tres") as Material
	var verge_mat := (load("res://materials/concrete.tres") as ShaderMaterial).duplicate() as ShaderMaterial
	verge_mat.set_shader_parameter(&"albedo_map", load("res://assets/polyhaven/brown_mud_dry/brown_mud_dry_diff_2k.jpg"))
	verge_mat.set_shader_parameter(&"normal_map", load("res://assets/polyhaven/brown_mud_dry/brown_mud_dry_nor_gl_2k.jpg"))
	verge_mat.set_shader_parameter(&"arm_map", load("res://assets/polyhaven/brown_mud_dry/brown_mud_dry_arm_2k.jpg"))
	verge_mat.set_shader_parameter(&"tint", Color(0.86, 0.82, 0.74, 1.0))
	verge_mat.set_shader_parameter(&"brightness", 0.82)
	verge_mat.set_shader_parameter(&"wetness", 0.1)
	var plaster_mat := load("res://materials/plaster.tres") as Material
	var line_mat := StandardMaterial3D.new()
	line_mat.albedo_color = Color(0.58, 0.56, 0.49)
	line_mat.roughness = 0.92

	# 60 m street: road (7 m), kerbs (0.2 m), sidewalks (2 m), verges (2 m) and bounding walls at x = +/-7.7 m.
	_add_box(world, Vector3(7.0, 0.2, 64.0), Vector3(0.0, -0.1, -30.0), road_mat)
	for side: float in [-1.0, 1.0]:
		_add_box(world, Vector3(0.2, 0.25, 64.0), Vector3(side * 3.6, 0.025, -30.0), kerb_mat)
		_add_box(world, Vector3(2.0, 0.25, 64.0), Vector3(side * 4.7, 0.025, -30.0), walk_mat)
		_add_box(world, Vector3(2.2, 0.24, 64.0), Vector3(side * 6.8, 0.02, -30.0), verge_mat)
		var wall_mat := plaster_mat if side < 0.0 else kerb_mat
		_add_box(world, Vector3(0.4, 4.2, 64.0), Vector3(side * 7.9, 2.1, -30.0), wall_mat)
		_add_box(world, Vector3(0.52, 0.14, 64.0), Vector3(side * 7.88, 4.27, -30.0), kerb_mat)
		for z_step in range(-4, -60, -10):
			_add_box(world, Vector3(0.22, 4.2, 0.55), Vector3(side * 7.64, 2.1, float(z_step)), kerb_mat)
	for z_dash in range(-2, -60, -6):
		_add_box(world, Vector3(0.14, 0.008, 2.6), Vector3(0.0, 0.004, float(z_dash)), line_mat)
	return world


static func _add_box(parent: Node3D, size: Vector3, pos: Vector3, mat: Material) -> void:
	var inst := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	inst.mesh = box
	inst.position = pos
	inst.material_override = mat
	parent.add_child(inst)


func _build_graph() -> PcgGraph:
	var centre_fwd := PackedVector3Array([Vector3(0.0, 0.0, -5.0), Vector3(0.0, 0.0, -57.0)])
	var centre_rev := PackedVector3Array([Vector3(0.0, 0.0, -55.0), Vector3(0.0, 0.0, -3.0)])
	var walls: Array[PackedVector3Array] = [
		PackedVector3Array([Vector3(-7.7, 0.0, -1.0), Vector3(-7.7, 0.0, -59.0)]),
		PackedVector3Array([Vector3(7.7, 0.0, -1.0), Vector3(7.7, 0.0, -59.0)]),
	]
	var verges: Array[PackedVector2Array] = [
		PackedVector2Array([Vector2(-7.55, -1.0), Vector2(-5.72, -1.0), Vector2(-5.72, -59.0), Vector2(-7.55, -59.0)]),
		PackedVector2Array([Vector2(5.72, -1.0), Vector2(7.55, -1.0), Vector2(7.55, -59.0), Vector2(5.72, -59.0)]),
	]
	var verge_edges: Array[PackedVector2Array] = [
		PackedVector2Array([Vector2(-7.55, -1.0), Vector2(-5.52, -1.0), Vector2(-5.52, -59.0), Vector2(-7.55, -59.0)]),
		PackedVector2Array([Vector2(5.52, -1.0), Vector2(7.55, -1.0), Vector2(7.55, -59.0), Vector2(5.52, -59.0)]),
	]

	var lamp_scene := _pack_lamp_post()
	var bin_rust := _pack_trash_can("metal_trash_can_rust", 0.5)
	var bin_clean := _pack_trash_can("metal_trash_can", -0.5)
	var trashbag := load("res://assets/polyhaven/trashbag/trashbag_1k.gltf") as PackedScene
	var fern_meshes := _scene_meshes("res://assets/polyhaven/fern_02/fern_02_1k.gltf")
	var nettle_meshes := _scene_meshes("res://assets/polyhaven/nettle_plant/nettle_plant_1k.gltf", "*LOD0*")
	var weed_meshes := _scene_meshes("res://assets/polyhaven/weed_plant_02/weed_plant_02_1k.gltf")
	var grass_meshes := _scene_meshes("res://assets/polyhaven/grass_bermuda_01/grass_bermuda_01_1k.gltf", "*_medium_*,*_small_*")
	var nettle_mat := _plant_material(
		"res://assets/polyhaven/nettle_plant/textures/nettle_plant_diff_1k.jpg",
		"res://assets/polyhaven/nettle_plant/nettle_plant_alpha_1k.jpg",
		"res://assets/polyhaven/nettle_plant/textures/nettle_plant_nor_gl_1k.jpg",
	)
	var weed_mat := _plant_material(
		"res://assets/polyhaven/weed_plant_02/textures/weed_plant_02_diff_1k.jpg",
		"res://assets/polyhaven/weed_plant_02/weed_plant_02_alpha_1k.jpg",
		"res://assets/polyhaven/weed_plant_02/textures/weed_plant_02_nor_gl_1k.jpg",
	)
	var grass_mat := _plant_material(
		"res://assets/polyhaven/grass_bermuda_01/textures/grass_bermuda_01_diff_1k.jpg",
		"res://assets/polyhaven/grass_bermuda_01/grass_bermuda_01_alpha_1k.jpg",
		"res://assets/polyhaven/grass_bermuda_01/textures/grass_bermuda_01_nor_gl_1k.jpg",
	)
	var rubble_mat := (load("res://materials/concrete.tres") as ShaderMaterial).duplicate() as ShaderMaterial
	rubble_mat.set_shader_parameter(&"tint", Color(0.68, 0.65, 0.60, 1.0))
	rubble_mat.set_shader_parameter(&"brightness", 0.78)
	var rock_meshes := _lod0_meshes([
		"res://assets/polyhaven/moon_rock_01/moon_rock_01_1k.gltf",
		"res://assets/polyhaven/moon_rock_02/moon_rock_02_1k.gltf",
		"res://assets/polyhaven/moon_rock_04/moon_rock_04_1k.gltf",
	])
	var frag_meshes := _rubble_fragments(rubble_mat)

	var g := PcgGraph.new()
	g.graph_seed = 23
	var nodes: Array[Resource] = [
		# 1. Weathered lamp posts, metal bins and stray trash bags along both kerbs (CurveSource).
		_node(CurveSource, &"lamps_l", {"polyline": centre_fwd, "spacing": 14.0, "offset": 3.92,
			"side": CurveSource.Side.LEFT, "priority": 12.0, "radius": 0.45}),
		_node(CurveSource, &"lamps_r", {"polyline": centre_rev, "spacing": 14.0, "offset": 3.92,
			"side": CurveSource.Side.LEFT, "priority": 12.0, "radius": 0.45}),
		_node(MergeNode, &"lamps_all", {"inputs": [&"lamps_l", &"lamps_r"] as Array[StringName]}),
		_node(TransformNode, &"lamps_tr", {"input": &"lamps_all", "yaw_range": Vector2(-5, 5), "scale_range": Vector2(0.96, 1.04)}),
		_node(SceneOutput, &"lamps_out", {"input": &"lamps_tr", "scenes": [lamp_scene] as Array[Resource]}),
		_node(CurveSource, &"bins_raw", {"polyline": centre_fwd, "spacing": 8.5, "offset": 4.15,
			"side": CurveSource.Side.BOTH, "priority": 10.0, "radius": 0.55}),
		_node(DensityFilter, &"bins_keep", {"input": &"bins_raw", "density": 0.75}),
		_node(DistanceFilter, &"bins_clear", {"input": &"bins_keep", "other": &"lamps_all", "min_distance": 1.2}),
		_node(TransformNode, &"bins_tr", {"input": &"bins_clear", "yaw_range": Vector2(-45, 45), "scale_range": Vector2(0.95, 1.08)}),
		_node(SceneOutput, &"bins_out", {"input": &"bins_tr",
			"scenes": [bin_rust, bin_clean] as Array[Resource], "weights": PackedFloat32Array([3.0, 1.0])}),
		_node(CurveSource, &"bags_raw", {"polyline": centre_fwd, "spacing": 7.0, "offset": 4.4,
			"side": CurveSource.Side.BOTH, "priority": 8.0, "radius": 0.4}),
		_node(DensityFilter, &"bags_keep", {"input": &"bags_raw", "density": 0.48}),
		_node(DistanceFilter, &"bags_clear", {"input": &"bags_keep", "other": &"bins_clear", "min_distance": 0.65}),
		_node(TransformNode, &"bags_tr", {"input": &"bags_clear", "yaw_range": Vector2(0, 360), "scale_range": Vector2(0.9, 1.3)}),
		_node(SceneOutput, &"bags_out", {"input": &"bags_tr", "scenes": [trashbag] as Array[Resource]}),
		# 2. Ferns, tall nettles, weeds and grass on both verges (PoissonSource + PolygonFilter + NoiseFilter patches).
		_node(PoissonSource, &"ferns_raw", {"min_distance": 0.58, "priority": 6.0, "radius": 0.25}),
		_node(PolygonFilter, &"ferns_verge", {"input": &"ferns_raw", "polygons": verges, "keep_inside": true}),
		_node(NoiseFilter, &"ferns_patch", {"input": &"ferns_verge", "frequency": 0.13, "octaves": 3, "threshold": -0.14}),
		_node(TransformNode, &"ferns_tr", {"input": &"ferns_patch", "yaw_range": Vector2(0, 360), "scale_range": Vector2(1.0, 2.05)}),
		_node(SelfPrune, &"ferns_prune", {"input": &"ferns_tr", "radius": 0.22}),
		_node(MultiMeshOutput, &"ferns_out", {"input": &"ferns_prune", "meshes": fern_meshes}),
		_node(PoissonSource, &"nettles_raw", {"min_distance": 0.46, "priority": 5.0, "radius": 0.18}),
		_node(PolygonFilter, &"nettles_verge", {"input": &"nettles_raw", "polygons": verges, "keep_inside": true}),
		_node(NoiseFilter, &"nettles_patch", {"input": &"nettles_verge", "frequency": 0.16, "octaves": 3, "threshold": -0.1}),
		_node(TransformNode, &"nettles_tr", {"input": &"nettles_patch", "yaw_range": Vector2(0, 360), "scale_range": Vector2(1.9, 3.8)}),
		_node(MultiMeshOutput, &"nettles_out", {"input": &"nettles_tr", "meshes": nettle_meshes, "material_override": nettle_mat}),
		_node(PoissonSource, &"weeds_raw", {"min_distance": 0.30, "priority": 4.0, "radius": 0.12}),
		_node(PolygonFilter, &"weeds_verge", {"input": &"weeds_raw", "polygons": verge_edges, "keep_inside": true}),
		_node(NoiseFilter, &"weeds_patch", {"input": &"weeds_verge", "frequency": 0.17, "octaves": 3, "threshold": -0.08}),
		_node(TransformNode, &"weeds_tr", {"input": &"weeds_patch", "yaw_range": Vector2(0, 360), "scale_range": Vector2(2.0, 4.0)}),
		_node(MultiMeshOutput, &"weeds_out", {"input": &"weeds_tr", "meshes": weed_meshes, "material_override": weed_mat}),
		_node(PoissonSource, &"grass_raw", {"min_distance": 0.25, "priority": 3.0, "radius": 0.1}),
		_node(PolygonFilter, &"grass_verge", {"input": &"grass_raw", "polygons": verge_edges, "keep_inside": true}),
		_node(NoiseFilter, &"grass_patch", {"input": &"grass_verge", "frequency": 0.19, "octaves": 3, "threshold": -0.05}),
		_node(TransformNode, &"grass_tr", {"input": &"grass_patch", "yaw_range": Vector2(0, 360), "scale_range": Vector2(2.2, 4.2)}),
		_node(MultiMeshOutput, &"grass_out", {"input": &"grass_tr", "meshes": grass_meshes, "material_override": grass_mat}),
		# 3. Small weathered masonry rubble hugging both walls (PoissonSource + DistanceFilter + NoiseFilter).
		_node(PoissonSource, &"rocks_raw", {"min_distance": 0.34, "priority": 5.0, "radius": 0.12}),
		_node(DistanceFilter, &"rocks_wall", {"input": &"rocks_raw", "polylines": walls, "min_distance": 0.16, "max_distance": 1.2}),
		_node(NoiseFilter, &"rocks_patch", {"input": &"rocks_wall", "frequency": 0.15, "octaves": 3, "threshold": -0.06}),
		_node(TransformNode, &"rocks_tr", {"input": &"rocks_patch", "yaw_range": Vector2(0, 360), "scale_range": Vector2(0.45, 1.15)}),
		_node(MultiMeshOutput, &"rubble_rocks_out", {"input": &"rocks_tr", "meshes": rock_meshes, "material_override": rubble_mat}),
		_node(PoissonSource, &"frags_raw", {"min_distance": 0.26, "priority": 4.0, "radius": 0.1}),
		_node(DistanceFilter, &"frags_wall", {"input": &"frags_raw", "polylines": walls, "min_distance": 0.15, "max_distance": 1.1}),
		_node(NoiseFilter, &"frags_patch", {"input": &"frags_wall", "frequency": 0.16, "octaves": 3, "threshold": -0.04}),
		_node(TransformNode, &"frags_tr", {"input": &"frags_patch", "yaw_range": Vector2(0, 360),
			"scale_range": Vector2(0.10, 0.28), "offset": Vector3(0.0, 0.035, 0.0)}),
		_node(MultiMeshOutput, &"rubble_frags_out", {"input": &"frags_tr", "meshes": frag_meshes}),
	]
	g.nodes = nodes
	return g


static func _node(script: GDScript, label: StringName, props: Dictionary = {}) -> Resource:
	var n: Resource = script.new()
	n.set(&"node_name", label)
	for k in props:
		n.set(k, props[k])
	return n


## Builds a 4.8 m weathered iron street lamp post (arm overhanging local +X toward the roadway) using project metal.
static func _pack_lamp_post() -> PackedScene:
	var metal := load("res://materials/metal_painted.tres") as Material
	var glass := StandardMaterial3D.new()
	glass.albedo_color = Color(0.85, 0.84, 0.78)
	glass.roughness = 0.25
	var post := Node3D.new()
	post.name = "LampPost"
	var base := MeshInstance3D.new()
	var base_cyl := CylinderMesh.new()
	base_cyl.top_radius = 0.09
	base_cyl.bottom_radius = 0.13
	base_cyl.height = 0.75
	base.mesh = base_cyl
	base.position = Vector3(0.0, 0.375, 0.0)
	base.material_override = metal
	var shaft := MeshInstance3D.new()
	var shaft_cyl := CylinderMesh.new()
	shaft_cyl.top_radius = 0.045
	shaft_cyl.bottom_radius = 0.075
	shaft_cyl.height = 4.2
	shaft.mesh = shaft_cyl
	shaft.position = Vector3(0.0, 2.7, 0.0)
	shaft.material_override = metal
	var arm := MeshInstance3D.new()
	var arm_cyl := CylinderMesh.new()
	arm_cyl.top_radius = 0.03
	arm_cyl.bottom_radius = 0.038
	arm_cyl.height = 1.25
	arm.mesh = arm_cyl
	arm.position = Vector3(0.56, 4.78, 0.0)
	arm.rotation_degrees = Vector3(0.0, 0.0, -78.0)
	arm.material_override = metal
	var head := MeshInstance3D.new()
	var head_box := BoxMesh.new()
	head_box.size = Vector3(0.46, 0.14, 0.24)
	head.mesh = head_box
	head.position = Vector3(1.16, 4.86, 0.0)
	head.material_override = metal
	var lens := MeshInstance3D.new()
	var lens_box := BoxMesh.new()
	lens_box.size = Vector3(0.36, 0.06, 0.18)
	lens.mesh = lens_box
	lens.position = Vector3(1.16, 4.77, 0.0)
	lens.material_override = glass
	for part in [base, shaft, arm, head, lens]:
		post.add_child(part)
		part.owner = post
	var packed := PackedScene.new()
	packed.pack(post)
	post.free()
	return packed


## Extracts one of the two side-by-side bins from `metal_trash_can_1k.gltf` and re-centres it on the origin.
static func _pack_trash_can(prefix: String, shift_x: float) -> PackedScene:
	var raw := (load("res://assets/polyhaven/metal_trash_can/metal_trash_can_1k.gltf") as PackedScene).instantiate()
	var root_node := Node3D.new()
	root_node.name = prefix
	for child in raw.get_children():
		var cname := String(child.name)
		var is_rust := cname.begins_with("metal_trash_can_rust")
		var want_rust := prefix == "metal_trash_can_rust"
		if is_rust != want_rust:
			continue
		var dup := child.duplicate() as Node3D
		dup.position.x += shift_x
		root_node.add_child(dup)
		dup.owner = root_node
	raw.free()
	var packed := PackedScene.new()
	packed.pack(root_node)
	root_node.free()
	return packed


static func _scene_meshes(path: String, pattern: String = "*") -> Array[Resource]:
	var scene := (load(path) as PackedScene).instantiate()
	var out: Array[Resource] = []
	for node in scene.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if mi.mesh == null:
			continue
		for pat in pattern.split(","):
			if String(mi.name).match(pat.strip_edges()):
				out.append(mi.mesh)
				break
	scene.free()
	return out


static func _lod0_meshes(paths: Array[String]) -> Array[Resource]:
	var out: Array[Resource] = []
	for path in paths:
		var found := _scene_meshes(path, "*LOD0*")
		if not found.is_empty():
			out.append(found[0])
	return out


static func _rubble_fragments(mat: Material) -> Array[Resource]:
	var rng := RandomNumberGenerator.new()
	rng.seed = 3
	var out: Array[Resource] = []
	for m in RubbleField._fragment_meshes(rng):
		var copy := m.duplicate() as Mesh
		if copy.get_surface_count() > 0:
			copy.surface_set_material(0, mat)
		out.append(copy)
	return out


static func _plant_material(albedo: String, alpha: String, normal: String) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	mat.shader = load(PLANT_SHADER)
	mat.set_shader_parameter(&"albedo_texture", load(albedo))
	mat.set_shader_parameter(&"alpha_texture", load(alpha))
	mat.set_shader_parameter(&"normal_texture", load(normal))
	mat.set_shader_parameter(&"roughness", 0.68)
	mat.set_shader_parameter(&"saturation", 0.78)
	return mat


static func _measure(res: PcgGraph.Result) -> Dictionary:
	var counts := {}
	var sides := {}
	var abs_x_ranges := {}
	var min_abs_x := INF
	var on_road_middle := 0
	for k in res.outputs:
		var batch: Dictionary = res.outputs[k]
		var ids: PackedInt64Array = batch["ids"]
		var xforms: PackedFloat32Array = batch["transforms"]
		var left := 0
		var right := 0
		var lo := INF
		var hi := 0.0
		for i in ids.size():
			var x := xforms[i * 12 + 3]
			var ax := absf(x)
			min_abs_x = minf(min_abs_x, ax)
			lo = minf(lo, ax)
			hi = maxf(hi, ax)
			if ax < 3.4:
				on_road_middle += 1
			if x < 0.0:
				left += 1
			else:
				right += 1
		counts[String(k)] = ids.size()
		sides[String(k)] = [left, right]
		abs_x_ranges[String(k)] = [lo, hi] if ids.size() > 0 else []
	return {
		"inexact": res.inexact,
		"counts": counts,
		"sides": sides,
		"abs_x_ranges": abs_x_ranges,
		"min_abs_x": min_abs_x,
		"on_road_middle": on_road_middle,
	}


func _save(viewport: SubViewport, out_dir: String, filename: String) -> void:
	for _i in 4:
		await process_frame
	await RenderingServer.frame_post_draw
	viewport.get_texture().get_image().save_png(out_dir.path_join(filename))
