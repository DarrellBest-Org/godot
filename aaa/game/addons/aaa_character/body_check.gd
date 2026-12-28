extends SceneTree
## Loads bodies made by build_body.py, measures and draws them:
## godot --path . -s res://addons/aaa_character/body_check.gd -- <pictures folder> <body folder>[,<head folder>]... [--only=<pattern>]
## Prints "BUILD BODY <json>" for each. With --only it draws just the pictures whose names match, such as "*_neck_*".

const VIEWS := {"front": 0.0, "side": -90.0, "back": 180.0, "turned": -35.0}

var _camera: Camera3D
var _only := "*"
var _whole: Mesh  # the skin before any of it is hidden
var _surfaces: Array[Array] = []  # its points, and those of each of its shapes


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var arguments := OS.get_cmdline_user_args()
	_stage()
	for argument in arguments.slice(1):
		if argument.begins_with("--only="):
			_only = argument.trim_prefix("--only=")
	for argument in arguments.slice(1):
		if argument.begins_with("--"):
			continue
		var folder := argument.get_slice(",", 0)
		if not FileAccess.file_exists(folder.path_join("body.json")):
			printerr("no body in ", folder)
			return quit(1)
		var body := AaaBody.from(folder)
		root.add_child(body)
		_whole = body.skin.mesh
		_surfaces.clear()
		for surface in _whole.get_surface_count():
			var shapes := _whole.surface_get_blend_shape_arrays(surface).map(func(shape: Array) -> PackedVector3Array: return shape[Mesh.ARRAY_VERTEX])
			_surfaces.append([_whole.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX], shapes])
		var dressed := body.wear("suit")
		var name := folder.get_file()
		if "," in argument:
			body.put_on_head(argument.get_slice(",", 1))
			name += "_head"
		var report := {"name": name, "dressed": dressed, "head": body.head != null, "bones": _bones(body), "vertices": 0, "sizes": {}, "ring": _ring(body), "collar": _collar(body), "hidden": _hidden(body)}
		for surface in _whole.get_surface_count():
			report.vertices += _whole.surface_get_array_len(surface)
		for slider: String in body.info.sliders:
			for value: float in [-1.0, 1.0]:
				body.sliders.set_sliders({slider: value})
				var key := "%s %+d" % [slider, int(value)]
				report.sizes[key] = _size(body)
				if slider in ["height", "weight", "muscle"]:
					await _shoot(body, arguments[0].path_join("%s_%s_%s.png" % [name, slider, "up" if value > 0.0 else "down"]), "front")
			body.sliders.set_sliders({slider: 0.0})
		report.sizes.built = _size(body)
		for view: String in VIEWS:
			await _shoot(body, arguments[0].path_join("%s_%s.png" % [name, view]), view)
		await _close(body, arguments[0].path_join(name), "rest")
		report.joints = await _joints(body)
		report.collarbones = await _collarbones(body)
		report.level = _spread(body.skeleton)
		await _shoot(body, arguments[0].path_join("%s_spread.png" % name), "front")
		_bend(body.skeleton)
		await _shoot(body, arguments[0].path_join("%s_bent.png" % name), "turned")
		await _shoot(body, arguments[0].path_join("%s_bent_side.png" % name), "side")
		body.skeleton.reset_bone_poses()
		for turn: Array in [["Neck", Vector3.UP, 20.0], ["Neck", Vector3.RIGHT, 10.0], ["Head", Vector3.UP, 30.0], ["Head", Vector3.RIGHT, 10.0]]:
			_turn(body.skeleton, turn)
		await _close(body, arguments[0].path_join(name), "turned")
		print("BUILD BODY ", JSON.stringify(report))
		body.free()
	quit()


## The names of Godot's humanoid profile that the skeleton lacks, and the greatest angle (degrees) between a bone's axes
## and the profile's.
func _bones(body: AaaBody) -> Dictionary:
	var profile := SkeletonProfileHumanoid.new()
	var out := {"lacks": [], "off": {}}
	for i in profile.bone_size:
		var name := profile.get_bone_name(i)
		var at := body.skeleton.find_bone(name)
		if at < 0:
			out.lacks.append(name)
			continue
		var goal := Basis.IDENTITY
		var bone := i
		while bone >= 0:
			goal = profile.get_reference_pose(bone).basis * goal
			bone = profile.find_bone(profile.get_bone_parent(bone))
		var off := rad_to_deg((body.skeleton.get_bone_global_rest(at).basis.inverse() * goal).get_rotation_quaternion().get_angle())
		out.off[name] = snappedf(off, 0.1)
	return out


## Bends every joint to each pose that it has a shape for: the least that this shape then shows on the skin and on what is
## worn, and the most that any shape still shows after that. Empty in an engine without `PoseDriver3D`.
func _joints(body: AaaBody) -> Dictionary:
	if body.joints.is_empty():
		return {}
	var driven: Array[MeshInstance3D] = [body.skin]
	driven.append_array(AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D"))
	var out := {"drivers": body.joints.size(), "meshes": driven.size(), "poses": 0, "least": 1.0, "left": 0.0}
	var shapes := []
	RenderingServer.render_loop_enabled = false  # nothing here needs a picture
	body.collarbones.active = false  # it turns the arms in the shoulders
	for bone: String in body.info.bends:
		for pose: Dictionary in body.info.bends[bone]:
			var r: Array = pose.rotation
			body.skeleton.set_bone_pose_rotation(body.skeleton.find_bone(bone), Quaternion(r[0], r[1], r[2], r[3]).normalized())
			for i in 2:
				await process_frame
			for mesh in driven:
				out.least = minf(out.least, mesh.get_blend_shape_value(mesh.find_blend_shape_by_name(pose.shape)))
			out.poses += 1
			shapes.append(pose.shape)
		body.skeleton.reset_bone_poses()
	for i in 2:
		await process_frame
	for mesh in driven:
		for shape: String in shapes:
			out.left = maxf(out.left, mesh.get_blend_shape_value(mesh.find_blend_shape_by_name(shape)))
	RenderingServer.render_loop_enabled = true
	body.collarbones.active = true
	return out


## Raises both arms, so many degrees from hanging down, and says how far (degrees) each collarbone went up and back, and
## how far the arm then is from where the pose points it.
func _collarbones(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	for pose: Array in [["side", 60.0], ["side", 90.0], ["side", 120.0], ["side", 150.0], ["front", 90.0], ["front", 150.0], ["little", 120.0], ["own", 120.0]]:
		for side: String in ["Left", "Right"]:
			var bone := rig.find_bone(side + "Shoulder")
			var arm := rig.find_bone(side + "UpperArm")
			var outward := 1.0 if side == "Left" else -1.0
			if pose[0] in ["little", "own"]:  # an animation that lifts the collarbone itself, by 3 or 11 degrees
				rig.set_bone_pose_rotation(bone, rig.get_bone_rest(bone).basis.get_rotation_quaternion() * Quaternion(Vector3.RIGHT, 0.2 if pose[0] == "own" else 0.05))
			var aim := Vector3(0, -1, 0).rotated(Vector3.LEFT if pose[0] == "front" else Vector3.BACK * outward, deg_to_rad(pose[1]))
			var parent := rig.get_bone_global_pose(bone).basis.get_rotation_quaternion()
			var built := rig.get_bone_global_rest(arm).basis.get_rotation_quaternion()
			rig.set_bone_pose_rotation(arm, parent.inverse() * Quaternion(built * Vector3.UP, aim) * built)
			var seen := {}
			var look := func() -> void:
				seen.line = rig.get_bone_global_pose(bone).basis.get_rotation_quaternion() * Vector3.UP
				seen.arm = rig.get_bone_global_pose(arm).basis.get_rotation_quaternion() * Vector3.UP
			rig.skeleton_updated.connect(look)
			for i in 2:
				await process_frame
			rig.skeleton_updated.disconnect(look)
			var was := parent * Vector3.UP
			var line: Vector3 = seen.line
			var up := rad_to_deg(asin(line.y) - asin(was.y))
			var back := rad_to_deg(atan2(-line.z, line.x * outward) - atan2(-was.z, was.x * outward))
			out["%s %d %s" % [pose[0], int(pose[1]), side]] = [snappedf(up, 0.1), snappedf(back, 0.1), snappedf(rad_to_deg(seen.arm.angle_to(aim)), 0.01)]
		rig.reset_bone_poses()
	return out


## The skin's edge under the head, where its two surfaces meet: how many vertices, and the least that the neck's bone
## holds any of them. A head's own edge follows that bone alone.
func _ring(body: AaaBody) -> Array:
	var above := {}
	for point: Vector3 in _whole.surface_get_arrays(1)[Mesh.ARRAY_VERTEX]:
		above[point.snappedf(0.00001)] = true
	var arrays := _whole.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var bones: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
	var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
	var each := bones.size() / points.size()
	var found := 0
	var least := 1.0
	for i in points.size():
		if not above.has(points[i].snappedf(0.00001)):
			continue
		found += 1
		var held := 0.0
		for k in range(i * each, (i + 1) * each):
			var name := String(body.skin.skin.get_bind_name(bones[k]))
			if name == "":
				name = body.skeleton.get_bone_name(body.skin.skin.get_bind_bone(bones[k]))
			if name == "Neck":
				held += weights[k]
		least = minf(least, held)
	return [found, snappedf(least, 0.0001)]


## How many vertices of the skin the suit hides, and the middle of them.
func _hidden(body: AaaBody) -> Array:
	var covered := body.covered_by("suit")
	var points: PackedVector3Array = _surfaces[0][0]
	var middle := Vector3.ZERO
	for i in points.size():
		middle += points[i] * covered[i]
	middle /= maxi(covered.count(1), 1)
	return [covered.count(1), snappedf(middle.x, 0.0001), snappedf(middle.y, 0.0001), snappedf(middle.z, 0.0001)]


## How far (metres) the suit's highest point is above the neck's joint.
func _collar(body: AaaBody) -> float:
	var high := -INF
	for mesh: MeshInstance3D in AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D"):
		for point: Vector3 in mesh.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
			high = maxf(high, point.y)
	return snappedf(high - body.skeleton.get_bone_global_rest(body.skeleton.find_bone("Neck")).origin.y, 0.0001)


## Height, and the lowest point, of the body as it is shown at rest.
func _size(body: AaaBody) -> Array:
	var low := INF
	var high := -INF
	for surface: Array in _surfaces:
		var points: PackedVector3Array = surface[0]
		var shown := points.duplicate()
		for shape: int in surface[1].size():
			var weight := body.skin.get_blend_shape_value(shape)
			if weight != 0.0:
				var other: PackedVector3Array = surface[1][shape]
				for i in points.size():
					shown[i] += (other[i] - points[i]) * weight
		for point in shown:
			low = minf(low, point.y)
			high = maxf(high, point.y)
	return [snappedf(high - low, 0.0001), snappedf(low, 0.0001)]


## The pose of Godot's humanoid profile, which animations for it start from. Returns how far (degrees) the arms are from
## level and straight, and the legs from upright.
func _spread(rig: Skeleton3D) -> Array:
	var profile := SkeletonProfileHumanoid.new()
	for i in profile.bone_size:
		var bone := rig.find_bone(profile.get_bone_name(i))
		if bone >= 0:
			rig.set_bone_pose_rotation(bone, profile.get_reference_pose(i).basis.get_rotation_quaternion())
	var out := []
	for limb: Array in [["LeftUpperArm", "LeftHand", Vector3.RIGHT], ["RightUpperArm", "RightHand", Vector3.LEFT], ["LeftUpperLeg", "LeftFoot", Vector3.DOWN]]:
		var from := rig.get_bone_global_pose(rig.find_bone(limb[0])).origin
		var to := rig.get_bone_global_pose(rig.find_bone(limb[1])).origin
		out.append(snappedf(rad_to_deg((to - from).angle_to(limb[2])), 0.01))
	return out


## From there a step up with one arm bent: hips, knees, elbows, shoulders, spine and neck.
func _bend(rig: Skeleton3D) -> void:
	for entry: Array in [
		["Spine", Vector3.UP, 12.0], ["LeftUpperLeg", Vector3.RIGHT, -85.0], ["LeftLowerLeg", Vector3.RIGHT, 95.0],
		["RightUpperLeg", Vector3.RIGHT, 8.0], ["RightLowerLeg", Vector3.RIGHT, 10.0], ["LeftUpperArm", Vector3.BACK, -20.0],
		["LeftLowerArm", Vector3.UP, -100.0], ["RightUpperArm", Vector3.BACK, 65.0], ["RightLowerArm", Vector3.UP, 40.0],
		["Neck", Vector3.UP, 15.0], ["Head", Vector3.UP, 20.0],
	]:  # fmt: skip
		_turn(rig, entry)


## Turns a bone, given with an axis of the skeleton and degrees.
func _turn(rig: Skeleton3D, by: Array) -> void:
	var bone := rig.find_bone(by[0])
	var above := rig.get_bone_global_pose(rig.get_bone_parent(bone)).basis
	var now := rig.get_bone_global_pose(bone).basis
	rig.set_bone_pose_rotation(bone, (above.inverse() * Basis(by[1], deg_to_rad(by[2])) * now).get_rotation_quaternion())


## The neck from near by.
func _close(body: AaaBody, path: String, pose: String) -> void:
	var far := _camera.position
	var neck := body.skeleton.get_bone_global_rest(body.skeleton.find_bone("Head")).origin
	_camera.position = Vector3(0.0, neck.y, 1.1)
	for view: String in ["front", "side", "back"]:
		await _shoot(body, "%s_neck_%s_%s.png" % [path, pose, view], view)
	_camera.position = far


func _stage() -> void:
	root.size = Vector2i(560, 900)
	root.msaa_3d = Viewport.MSAA_4X
	_camera = Camera3D.new()
	_camera.fov = 24.0
	_camera.position = Vector3(0.0, 0.95, 5.0)
	root.add_child(_camera)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.32, 0.34, 0.37)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.5, 0.55, 0.65)
	world.environment.ambient_light_energy = 0.6
	world.compositor = Compositor.new()
	world.compositor.compositor_effects = [AaaSkinScatter.new()]
	root.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-35.0, 40.0, 0.0)
	sun.shadow_enabled = true
	root.add_child(sun)


func _shoot(body: AaaBody, path: String, view: String) -> void:
	if not path.get_file().match(_only):
		return
	body.rotation_degrees.y = VIEWS[view]
	for i in 3:
		await process_frame
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(path)
