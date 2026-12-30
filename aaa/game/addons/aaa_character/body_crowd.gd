extends SceneTree
## How many bodies made by build_body.py fit into a frame, and how far a picture jumps where one changes its level:
## godot --path . -s res://addons/aaa_character/body_crowd.gd -- <pictures folder> <json> <body folder>...
## `aaa body-bench` runs it. The json: counts (of people), seconds (for each measurement), size (of the picture), jumps.
## Prints "BUILD CROWD <json>" for each measurement, and "BUILD JUMP <json>" for each change of level.

const WAYS := {
	"full": "the full body for everybody; Godot's own levels of detail thin its triangles out, not its points",
	"finest": "level 1 for everybody",
	"levels": "each its own level, by size on the screen",
	"levels, all helpers": "the same, but joint limits, solid body and the others work for everybody",
}
const NEAR := 1.6  # metres to the first row of people
const APART := 1.1

var _camera := Camera3D.new()
var _people: Array[AaaBody] = []
var _time := 0.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var given := OS.get_cmdline_user_args()
	var how: Dictionary = JSON.parse_string(given[1])
	var folders := given.slice(2)
	root.size = Vector2i(how.size[0], how.size[1])
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	_stage()
	if how.jumps:
		for folder in folders:
			await _jumps(given[0], folder)
	_camera.position = Vector3(0.0, 1.55, 0.0)
	_camera.rotation = Vector3(deg_to_rad(-4.0), 0.0, 0.0)
	RenderingServer.viewport_set_measure_render_time(root.get_viewport_rid(), true)
	for way: String in WAYS:
		for count: float in how.counts:
			await _crowd(given[0], folders, way, int(count), how.seconds)
	quit()


func _crowd(pictures: String, folders: PackedStringArray, way: String, count: int, seconds: float) -> void:
	for i in count:
		var body := AaaBody.from(folders[i % folders.size()], way == "full")
		if body == null:
			return quit(1)
		root.add_child(body)
		body.wear("suit")
		body.fixed_level = 1 if way == "finest" else 0
		body.far_helpers = way == "levels, all helpers"
		body.position = _place(i)
		body.rotation.y = 0.7 * i
		_people.append(body)
	_time = 0.0
	await _walk(0.7)
	var viewport := root.get_viewport_rid()
	var frames := PackedFloat32Array()
	var gpu := PackedFloat32Array()
	var drawing := PackedFloat32Array()
	var began := Time.get_ticks_usec()
	var last := began
	while last - began < seconds * 1e6 or frames.size() < 5:
		await process_frame
		_step()
		var now := Time.get_ticks_usec()
		frames.append((now - last) / 1000.0)
		last = now
		drawing.append(RenderingServer.viewport_get_measured_render_time_cpu(viewport) + RenderingServer.get_frame_setup_time_cpu())
	var triangles := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
	# Without drawing: what the poses, the helpers and the rest of the scripts take.
	RenderingServer.render_loop_enabled = false
	var alone := PackedFloat32Array()
	for i in 60:
		await process_frame
		_step()
		var now := Time.get_ticks_usec()
		alone.append((now - last) / 1000.0)
		last = now
	RenderingServer.render_loop_enabled = true
	await process_frame
	# The graphics card slows down when it waits for the scripts, and then all looks slow on it. So it is timed without the
	# helpers: people still move, and it has the same to draw.
	for body in _people:
		for helper: SkeletonModifier3D in [body.joint_limits, body.pelvis, body.collarbones, body.solid_body, body.forearms]:
			helper.active = false
	var light := PackedFloat32Array()
	await _walk(0.3)
	began = Time.get_ticks_usec()
	last = began
	while last - began < seconds * 1e6 or light.size() < 5:
		await process_frame
		_step()
		var now := Time.get_ticks_usec()
		light.append((now - last) / 1000.0)
		last = now
		gpu.append(RenderingServer.viewport_get_measured_render_time_gpu(viewport))
	var levels := {}
	var vertices := 0  # that follow the bones and shapes in each frame
	for body in _people:
		for mesh: MeshInstance3D in AaaWardrobe.all_in(body, "MeshInstance3D"):
			for surface in mesh.mesh.get_surface_count():
				vertices += mesh.mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX].size()
		levels[body.level] = levels.get(body.level, 0) + 1
	var report := {
		"way": way, "people": count, "frames": frames.size(), "gpu": RenderingServer.get_video_adapter_name(),
		"frame_ms": _middle(frames), "frame_ms_p95": _middle(frames, 0.95), "gpu_ms": _middle(gpu),
		"frame_ms_no_helpers": _middle(light),
		"render_cpu_ms": _middle(drawing), "poses_ms": _middle(alone.slice(5)),
		"triangles": triangles, "vertices": vertices,
		"video_memory_mb": snappedf(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED) / 1048576.0, 0.1),
		"levels": levels, "size": [root.size.x, root.size.y],
	}
	print("BUILD CROWD ", JSON.stringify(report))
	root.get_texture().get_image().save_png(pictures.path_join("crowd_%s_%d.png" % [way.replace(", ", "_").replace(" ", "_"), count]))
	for body in _people:
		body.free()
	_people.clear()
	await process_frame


## Rows that get wider with the distance, so that all are in the picture.
func _place(number: int) -> Vector3:
	var row := 0
	while true:
		var away := NEAR + row * APART
		var wide := maxi(1, int(away * 1.3 / APART))
		if number < wide:
			return Vector3((number - 0.5 * (wide - 1)) * APART, 0.0, -away)
		number -= wide
		row += 1
	return Vector3.ZERO


func _walk(seconds: float) -> void:
	var until := Time.get_ticks_usec() + seconds * 1e6
	var frames := 0
	while Time.get_ticks_usec() < until or frames < 5:
		await process_frame
		_step()
		frames += 1


## Everybody swings arms and legs, each in their own time: every bone below moves, and all that hangs on it.
func _step() -> void:
	_time += 1.0 / 60.0
	for i in _people.size():
		stride(_people[i].skeleton, _time * 5.5 + i * 1.7)


static func stride(rig: Skeleton3D, phase: float) -> void:
	for side: String in ["Left", "Right"]:
		var swing := sin(phase + (0.0 if side == "Left" else PI))
		turn(rig, side + "UpperLeg", Vector3.RIGHT, -26.0 * swing - 4.0)
		turn(rig, side + "LowerLeg", Vector3.RIGHT, 8.0 + 26.0 * (1.0 + sin(phase + (0.0 if side == "Left" else PI) + 1.9)))
		turn(rig, side + "UpperArm", Vector3.FORWARD, 38.0 if side == "Left" else -38.0, Vector3.RIGHT, 22.0 * swing)
		turn(rig, side + "LowerArm", Vector3.UP, -28.0 if side == "Left" else 28.0)


## Turns a bone from its rest around axes of the skeleton.
static func turn(rig: Skeleton3D, bone: String, axis: Vector3, degrees: float, then := Vector3.RIGHT, more := 0.0) -> void:
	var at := rig.find_bone(bone)
	var above := rig.get_bone_global_rest(rig.get_bone_parent(at)).basis.get_rotation_quaternion()
	var by := Quaternion(then, deg_to_rad(more)) * Quaternion(axis, deg_to_rad(degrees))
	rig.set_bone_pose_rotation(at, above.inverse() * by * above * rig.get_bone_rest(at).basis.get_rotation_quaternion())


## The pictures just before and after each change of level, with the camera where it happens, and as many centimetres
## farther away without one to compare with.
func _jumps(pictures: String, folder: String) -> void:
	var body := AaaBody.from(folder)
	root.add_child(body)
	body.wear("suit")
	stride(body.skeleton, 1.2)
	body.rotation.y = 0.5
	body.far_helpers = true  # they let go bit by bit after a change, not with it
	for i in range(1, body.info.levels.body.size()):
		var near := 0.3
		var far := 200.0
		for step in 40:  # where the lighter one is good enough
			_camera.position = Vector3(0.0, 1.0, 0.5 * (near + far))
			var fine: bool = float(body.info.levels.body[i].off) * body.pixels_per_metre(_camera) <= body.pixels / AaaBody.STAY
			near = near if fine else 0.5 * (near + far)
			far = 0.5 * (near + far) if fine else far
		var shots: Array[String] = []
		for shot: Array in [[i, 0.0], [i, 0.01], [i + 1, 0.01], [i + 1, 0.02]]:
			body.fixed_level = shot[0]
			_camera.position.z = far + shot[1]
			for frame in 4:
				await process_frame
			shots.append(pictures.path_join("jump_%s_%d_%d.png" % [folder.get_file(), i, shots.size()]))
			root.get_texture().get_image().save_png(shots[-1])
		print("BUILD JUMP ", JSON.stringify({"body": folder.get_file(), "from": i, "to": i + 1, "metres": snappedf(far, 0.01), "box": _box(), "pictures": shots}))
	body.free()


## The part of the picture that a person fills: left, top, right, bottom.
func _box() -> Array:
	var low := _camera.unproject_position(Vector3(-0.8, -0.05, 0.0))
	var high := _camera.unproject_position(Vector3(0.8, 2.0, 0.0))
	return [maxi(0, int(low.x)), maxi(0, int(high.y)), mini(root.size.x, int(high.x)), mini(root.size.y, int(low.y))]


static func _middle(values: PackedFloat32Array, at := 0.5) -> float:
	var sorted := values.duplicate()
	sorted.sort()
	return snappedf(sorted[int(at * (sorted.size() - 1))], 0.001)


func _stage() -> void:
	root.add_child(_camera)
	_camera.fov = 50.0
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-40.0, 35.0, 0.0)
	sun.shadow_enabled = true
	root.add_child(sun)
	var floor_ := MeshInstance3D.new()
	floor_.mesh = PlaneMesh.new()
	(floor_.mesh as PlaneMesh).size = Vector2(120.0, 120.0)
	root.add_child(floor_)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.45, 0.5, 0.56)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.6, 0.65, 0.72)
	world.environment.ambient_light_energy = 0.6
	root.add_child(world)
	AaaSkinScatter.fit_lights(root)
