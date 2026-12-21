extends SceneTree
## Measures how much a mesh's automatic LODs pop (G1): the model alone under a sun, the camera dollying straight
## away from it, one picture a frame, twice: at the viewport's LOD threshold, then with LODs off (threshold 0,
## full detail all the way). `aaa lod-pop` scores both runs' POP; the difference is what the LOD swaps add.
##
##     godot --path game --script res://addons/aaa_render/lod_pop.gd -- <res://model.glb|.tscn|.tres> <dir> <threshold>
##
## Prints "BUILD LODPOP {json}": per run, the frames, the camera distance and the triangles drawn each frame
## (Godot picks a LOD per frame; a change in the count is a switch, so the switch frames are known exactly).
## shortcut: a swap between two LODs with the same triangle count is not seen; if a model pops with no switch
## found, compare the frames by eye.

## The dolly: from where the bounding sphere fills the frame height to 24 radii, over FRAMES frames.
const FRAMES := 120
const NEAR_RADII := 1.8
const FAR_RADII := 24.0
const SIZE := Vector2i(640, 360)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 3:
		push_error("usage: lod_pop.gd -- <model> <dir> <threshold>")
		quit(1)
		return
	var model := _instance(args[0])
	if model == null:
		push_error("lod_pop: cannot load %s as a scene or a mesh" % args[0])
		quit(1)
		return
	var viewport := _viewport(model)
	var bounds := _bounds(model)
	var center := bounds.get_center()
	var radius := bounds.size.length() * 0.5
	if radius <= 0.0:
		push_error("lod_pop: %s draws nothing (no visual instance with a size)" % args[0])
		quit(1)
		return
	# Shadows all the way out, so the shadow's own cut-off is not a pop in the measurement.
	var sun := viewport.find_children("*", "DirectionalLight3D", true, false)[0] as DirectionalLight3D
	sun.directional_shadow_max_distance = radius * FAR_RADII * 2.0
	var camera := viewport.get_camera_3d()
	camera.fov = 2.0 * rad_to_deg(asin(1.0 / NEAR_RADII))  # the bounding sphere just fills the height at the start
	camera.near = radius * 0.05
	camera.far = radius * FAR_RADII * 2.0
	var runs := []  # a list in run order (the threshold, then 0): JSON.stringify sorts a dictionary's keys
	for threshold: float in [float(args[2]), 0.0]:
		viewport.mesh_lod_threshold = threshold
		var folder := args[1].path_join("threshold_%s" % str(threshold).replace(".", "_"))
		DirAccess.make_dir_recursive_absolute(folder)
		var frames: Array[String] = []
		var distances: Array[float] = []
		var triangles: Array[int] = []
		var direction := Vector3(0.6, 0.3, 1.0).normalized()
		for i in FRAMES + 20:
			var t := clampf(float(i - 20) / float(FRAMES - 1), 0.0, 1.0)  # 20 still frames first: shaders, shadows
			# Geometric steps: the model's size on screen falls evenly per frame (a constant-speed dolly would
			# crawl at the far end, where the coarse LODs switch).
			var away := radius * NEAR_RADII * pow(FAR_RADII / NEAR_RADII, t)
			camera.look_at_from_position(center + direction * away, center)
			await RenderingServer.frame_post_draw
			if i < 20:
				continue
			var path := folder.path_join("frame_%04d.png" % (i - 20))
			viewport.get_texture().get_image().save_png(path)
			frames.append(path)
			distances.append(away / radius)
			triangles.append(viewport.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE,
					Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME))
		runs.append({"threshold": threshold, "frames": frames, "distance_radii": distances, "triangles": triangles})
	print("BUILD LODPOP " + JSON.stringify({"radius": radius, "runs": runs, "threshold": float(args[2])}))
	quit(0)


func _instance(path: String) -> Node3D:
	var resource := load(path)
	if resource is PackedScene:
		return (resource as PackedScene).instantiate() as Node3D
	if resource is Mesh:
		var instance := MeshInstance3D.new()
		instance.mesh = resource
		return instance
	return null


func _bounds(node: Node3D) -> AABB:
	var box := AABB()
	var first := true
	var parts: Array[Node] = node.find_children("*", "VisualInstance3D", true, false)
	if node is VisualInstance3D:
		parts.append(node)
	for part: VisualInstance3D in parts:
		var piece := part.global_transform * part.get_aabb()
		box = piece if first else box.merge(piece)
		first = false
	return box


## The model alone in its own world: a flat grey sky, ambient fill and a shadow-casting sun, so a LOD's changed
## shading and its changed shadow both show.
func _viewport(subject: Node3D) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.35, 0.38, 0.42)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.45, 0.5, 0.6)
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 40.0, 0.0)
	sun.light_energy = 1.2
	sun.shadow_enabled = true
	viewport.add_child(sun)
	viewport.add_child(subject)
	var camera := Camera3D.new()
	viewport.add_child(camera)
	camera.current = true
	return viewport
