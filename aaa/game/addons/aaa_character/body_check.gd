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
		var body := AaaBody.from(folder, true)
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
		RenderingServer.render_loop_enabled = false  # measuring needs no picture
		report.joints = await _joints(body)
		report.collarbones = await _collarbones(body)
		report.upper_back = await _upper_back(body)
		report.pelvis = await _pelvis(body)
		report.limits = await _limits(body)
		report.reach = await _reach(body)
		report.fist = await _fist(body)
		report.forearms = await _forearms(body)
		report.pushed = await _pushed(body)
		report.led = await _led(body)
		report.cut = await _cut(body)
		report.apart = _apart(body)
		var ring := body.neck_ring()
		var none := PackedVector3Array()
		var moved := Transform3D(Basis.IDENTITY, Vector3(0.0, 0.0, 0.003)) * ring
		report.necks = [ring.size(), AaaBody.neck_fault(ring, ring), AaaBody.neck_fault(moved, ring), AaaBody.neck_fault(ring.slice(1), ring), AaaBody.neck_fault(none, ring), AaaBody.neck_fault(ring, none)]
		report.level = _spread(body.skeleton)
		RenderingServer.render_loop_enabled = true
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
	body.collarbones.active = false  # it turns the arms in the shoulders
	body.solid_body.active = false
	body.pelvis.active = false
	body.joint_limits.active = false  # some shapes lie beyond what a joint does, for the way there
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
	body.collarbones.active = true
	body.solid_body.active = true
	body.pelvis.active = true
	body.joint_limits.active = true
	return out


## Raises the thighs, or rolls the pelvis itself with one raised ("own"): how far (degrees) the pelvis then rolls back, how
## far chest and thighs are from where the pose has them, and how far (metres) the hip joints move.
func _pelvis(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	var bones := ["Hips", "Chest", "LeftUpperLeg", "RightUpperLeg"].map(func(n: String) -> int: return rig.find_bone(n))
	for pose: Array in [["stand", 0.0, 0.0, 0.0], ["one", 40.0, 0.0, 0.0], ["one", 80.0, 0.0, 0.0], ["both", 90.0, 90.0, 0.0], ["behind", -20.0, 0.0, 0.0], ["own", 80.0, 0.0, 20.0]]:
		for turn: Array in [[bones[0], pose[3]], [rig.find_bone("Spine"), -pose[3]], [bones[2], pose[1] - pose[3]], [bones[3], pose[2] - pose[3]]]:
			var above := rig.get_bone_global_rest(rig.get_bone_parent(turn[0])).basis.get_rotation_quaternion() if rig.get_bone_parent(turn[0]) >= 0 else Quaternion.IDENTITY
			rig.set_bone_pose_rotation(turn[0], above.inverse() * Quaternion(Vector3.LEFT, deg_to_rad(turn[1])) * rig.get_bone_global_rest(turn[0]).basis.get_rotation_quaternion())
		var posed := bones.map(func(b: int) -> Transform3D: return rig.get_bone_global_pose(b))
		var seen := []
		var look := func() -> void:
			seen.assign(bones.map(func(b: int) -> Transform3D: return rig.get_bone_global_pose(b)))
		rig.skeleton_updated.connect(look)
		for i in 2:
			await process_frame
		rig.skeleton_updated.disconnect(look)
		var off := []
		for k in 4:
			off.append(rad_to_deg(posed[k].basis.get_rotation_quaternion().angle_to(seen[k].basis.get_rotation_quaternion())))
		var moved := maxf(posed[2].origin.distance_to(seen[2].origin), posed[3].origin.distance_to(seen[3].origin))
		out["%s %d" % [pose[0], int(pose[1])]] = [snappedf(off[0], 0.1), snappedf(maxf(off[1], maxf(off[2], off[3])), 0.01), snappedf(moved, 0.0001)]
		rig.reset_bone_poses()
	return out


## Closes both hands: where the thumb's tip lies along the middle finger's segment between the knuckles (0 to 1), and how
## far (metres) it and that segment, and the fingertips' and the palm's bones, are apart.
func _fist(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	for side: String in ["Left", "Right"]:
		AaaFist.close(rig, side)
		var at := {}
		var look := func() -> void:
			for bone: String in ["Hand", "ThumbDistal", "MiddleIntermediate", "MiddleDistal"]:
				at[bone] = rig.get_bone_global_pose(rig.find_bone(side + bone))
		rig.skeleton_updated.connect(look)
		for i in 2:
			await process_frame
		rig.skeleton_updated.disconnect(look)
		var tip: Vector3 = at.ThumbDistal * Vector3(0.0, 0.024, 0.0)
		var from: Vector3 = at.MiddleIntermediate.origin
		var to: Vector3 = at.MiddleDistal.origin
		var finger: Vector3 = at.Hand.affine_inverse() * (at.MiddleDistal * Vector3(0.0, 0.02, 0.0))
		var share := (tip - from).dot(to - from) / (to - from).length_squared()
		out[side] = [snappedf(share, 0.01), snappedf(tip.distance_to(from.lerp(to, share)), 0.0001), snappedf(finger.z, 0.0001)]
		rig.reset_bone_poses()
	return out


## Bends a joint as far as no one can, and as far as people do: how far (degrees) it then is from how it was built.
func _limits(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	body.solid_body.active = false
	for pose: Array in [["Hand", 45.0], ["Hand", 90.0], ["Hand", -100.0], ["LowerArm", 80.0], ["LowerArm", 170.0], ["LowerLeg", 130.0], ["LowerLeg", 175.0], ["LowerLeg", -30.0], ["Foot", 45.0], ["Foot", 90.0], ["Foot", -40.0], ["MiddleProximal", 50.0], ["MiddleProximal", 120.0], ["MiddleIntermediate", 120.0], ["MiddleDistal", 100.0]]:
		for side: String in ["Left", "Right"]:
			var bone := rig.find_bone(side + pose[0])
			var rest := rig.get_bone_rest(bone).basis.get_rotation_quaternion()
			var axis: Vector3 = body.joint_limits.axes.get(side + pose[0], AaaJointLimits.JOINTS.get(pose[0], [Vector3.RIGHT])[0])
			rig.set_bone_pose_rotation(bone, rest * Quaternion(Vector3(axis.x, 0.0, axis.z).normalized(), deg_to_rad(pose[1])))
			var seen := {}
			var look := func() -> void:
				seen.angle = rad_to_deg(rest.angle_to(rig.get_bone_pose_rotation(bone)))
			rig.skeleton_updated.connect(look)
			for i in 2:
				await process_frame
			rig.skeleton_updated.disconnect(look)
			out["%s %d %s" % [pose[0], int(pose[1]), side]] = snappedf(seen.angle, 0.1)
			rig.reset_bone_poses()
	body.solid_body.active = true
	return out


## Turns joints that move every way further than people can, around axes of the skeleton at rest (`null` is along the
## bone): how far (degrees) they turn, all bones of a row together. The right side gets the mirror image.
func _reach(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	body.solid_body.active = false
	body.collarbones.active = false
	body.pelvis.active = false
	for pose: Array in [
		["leg_front", ["UpperLeg"], Vector3.LEFT, 90.0], ["leg_too_far_front", ["UpperLeg"], Vector3.LEFT, 170.0], ["leg_back", ["UpperLeg"], Vector3.RIGHT, 80.0],
		["leg_out", ["UpperLeg"], Vector3.BACK, 100.0], ["leg_in", ["UpperLeg"], Vector3.FORWARD, 90.0], ["leg_turned", ["UpperLeg"], null, 120.0],
		["arm_front", ["UpperArm"], Vector3.DOWN, 90.0], ["arm_up", ["UpperArm"], Vector3.BACK, 130.0], ["arm_back", ["UpperArm"], Vector3.UP, 100.0], ["arm_behind", ["UpperArm"], Vector3(1.0, 1.0, 0.0), 85.0], ["arm_turned", ["UpperArm"], null, 170.0], ["arm_turned_out", ["UpperArm"], null, -170.0],
		["toes_up", ["Toes"], Vector3.LEFT, 120.0], ["toes_down", ["Toes"], Vector3.RIGHT, 90.0],
		["trunk_little", ["Spine", "Chest", "UpperChest"], Vector3.RIGHT, 20.0], ["trunk_front", ["Spine", "Chest", "UpperChest"], Vector3.RIGHT, 50.0], ["trunk_back", ["Spine", "Chest", "UpperChest"], Vector3.LEFT, 30.0], ["trunk_side", ["Spine", "Chest", "UpperChest"], Vector3.BACK, 30.0], ["trunk_turned", ["Spine", "Chest", "UpperChest"], null, 40.0],
		["neck_front", ["Neck", "Head"], Vector3.RIGHT, 70.0], ["neck_back", ["Neck", "Head"], Vector3.LEFT, 70.0], ["neck_side", ["Neck", "Head"], Vector3.BACK, 60.0], ["neck_turned", ["Neck", "Head"], null, 80.0],
	]:
		for side: String in ["Left", "Right"] if (pose[1] as Array).size() == 1 else [""]:
			var bones := (pose[1] as Array).map(func(n: String) -> int: return rig.find_bone(side + n))
			for bone: int in bones:
				var over := rig.get_bone_global_rest(bone).basis.get_rotation_quaternion()
				var axis: Vector3 = over.inverse() * (pose[2] as Vector3) if pose[2] != null else Vector3.UP
				if pose[2] != null and side == "Right":
					axis = over.inverse() * ((pose[2] as Vector3) * Vector3(1.0, -1.0, -1.0))
				var by := deg_to_rad(pose[3]) * (-1.0 if pose[2] == null and side == "Right" else 1.0)
				rig.set_bone_pose_rotation(bone, rig.get_bone_rest(bone).basis.get_rotation_quaternion() * Quaternion(axis.normalized(), by))
			var seen := {}
			var look := func() -> void:
				seen.angle = 0.0
				for bone: int in bones:
					seen.angle += rad_to_deg(rig.get_bone_rest(bone).basis.get_rotation_quaternion().angle_to(rig.get_bone_pose_rotation(bone)))
			rig.skeleton_updated.connect(look)
			for i in 2:
				await process_frame
			rig.skeleton_updated.disconnect(look)
			out[(pose[0] + " " + side).strip_edges()] = snappedf(seen.angle, 0.1)
			rig.reset_bone_poses()
	body.solid_body.active = true
	body.collarbones.active = true
	body.pelvis.active = true
	return out


## Turns the left hand, and then the left forearm, 80 degrees along the arm: how far (degrees) the forearm's skin turns with
## it from the elbow to the wrist, and how far the hand is from where the pose has it, in degrees and in metres.
func _forearms(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	var names := ["LeftLowerArm", "LeftLowerArmTwist1", "LeftLowerArmTwist2", "LeftLowerArmTwist3", "LeftHand"]
	body.solid_body.active = false
	for bone: String in ["LeftHand", "LeftLowerArm"]:
		var at := rig.find_bone(bone)
		var along := rig.get_bone_global_rest(rig.find_bone("LeftLowerArm")).basis.y.normalized()
		var above := rig.get_bone_global_rest(rig.get_bone_parent(at)).basis.get_rotation_quaternion()
		rig.set_bone_pose_rotation(at, above.inverse() * Quaternion(along, deg_to_rad(80.0)) * rig.get_bone_global_rest(at).basis.get_rotation_quaternion())
		var there := rig.get_bone_global_pose(rig.find_bone("LeftHand"))
		var posed := there.basis.get_rotation_quaternion()
		var seen := {}
		var look := func() -> void:
			seen.turns = names.map(func(n: String) -> float:
				var i := rig.find_bone(n)
				return snappedf(rad_to_deg(rig.get_bone_global_pose(i).basis.get_rotation_quaternion().angle_to(rig.get_bone_global_rest(i).basis.get_rotation_quaternion())), 0.1))
			seen.off = rad_to_deg(rig.get_bone_global_pose(rig.find_bone("LeftHand")).basis.get_rotation_quaternion().angle_to(posed))
			seen.beside = rig.get_bone_global_pose(rig.find_bone("LeftHand")).origin.distance_to(there.origin)
		rig.skeleton_updated.connect(look)
		for i in 2:
			await process_frame
		rig.skeleton_updated.disconnect(look)
		out[bone] = {"turns": seen.turns, "off": snappedf(seen.off, 0.01), "beside": snappedf(seen.beside, 0.00001)}
		rig.reset_bone_poses()
	body.solid_body.active = true
	return out


## How deep (metres) an arm is in the body as a pose has it and after `AaaSolidBody`, as built and heavier, and how far the
## hand of an arm that is clear of the body moves.
func _pushed(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	var hand := rig.find_bone("LeftHand")
	body.collarbones.active = false
	var usual := body.solid_body.quickest
	body.solid_body.quickest = 0.0
	for pose: Array in [["clear", 0.0, 0.0, 0.0], ["belly", -45.0, -100.0, 0.0], ["heavy belly", -45.0, -100.0, 1.0], ["thigh", -50.0, 0.0, 0.0]]:
		body.sliders.set_sliders({"weight": pose[3]})
		for turn: Array in [["LeftUpperArm", Vector3.BACK, pose[1]], ["LeftLowerArm", Vector3.UP, pose[2]], ["LeftUpperLeg", Vector3.LEFT, 80.0 if pose[0] == "thigh" else 0.0]]:
			var at := rig.find_bone(turn[0])
			var above := rig.get_bone_global_rest(rig.get_bone_parent(at)).basis.get_rotation_quaternion()
			rig.set_bone_pose_rotation(at, above.inverse() * Quaternion(turn[1], deg_to_rad(turn[2])) * rig.get_bone_global_rest(at).basis.get_rotation_quaternion())
		var before := [body.solid_body.deepest(0), rig.get_bone_global_pose(hand).origin]
		var seen := {}
		var look := func() -> void:
			seen.deep = body.solid_body.deepest(0)
			seen.hand = rig.get_bone_global_pose(hand).origin
		rig.skeleton_updated.connect(look)
		for i in 2:
			await process_frame
		rig.skeleton_updated.disconnect(look)
		out[pose[0]] = [snappedf(before[0], 0.0001), snappedf(seen.deep, 0.0001), snappedf(before[1].distance_to(seen.hand), 0.0001)]
		rig.reset_bone_poses()
	body.sliders.set_sliders({"weight": 0.0})
	body.solid_body.quickest = usual
	body.collarbones.active = true
	return out


## A thigh rises through the hand beside it and sinks again, in the suit. With the memory of `AaaSolidBody` and without: how
## deep the arm gets, and the most that the hand's speed changes from one frame to the next (metres, metres a second).
func _led(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	var arm := rig.find_bone("LeftUpperArm")
	var leg := rig.find_bone("LeftUpperLeg")
	var hand := rig.find_bone("LeftHand")
	var usual := body.solid_body.quickest
	var mode := rig.modifier_callback_mode_process
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	body.collarbones.active = false
	for way: String in ["with", "without"]:
		body.solid_body.settle()
		body.solid_body.quickest = usual if way == "with" else 0.0
		var seen := {"deep": 0.0, "at": []}
		var look := func() -> void:
			seen.deep = maxf(seen.deep, body.solid_body.deepest(0))
			seen.last = rig.get_bone_global_pose(hand).origin
		rig.skeleton_updated.connect(look)
		for frame in 121:
			var up := 80.0 * (0.5 - 0.5 * cos(TAU * frame / 120.0))
			for turn: Array in [[arm, Vector3.BACK, -50.0], [leg, Vector3.LEFT, up]]:
				var above := rig.get_bone_global_rest(rig.get_bone_parent(turn[0])).basis.get_rotation_quaternion()
				rig.set_bone_pose_rotation(turn[0], above.inverse() * Quaternion(turn[1], deg_to_rad(turn[2])) * rig.get_bone_global_rest(turn[0]).basis.get_rotation_quaternion())
			rig.advance(1.0 / 60.0)
			await process_frame
			seen.at.append(seen.last)
		rig.skeleton_updated.disconnect(look)
		var most := 0.0
		for i in range(2, seen.at.size()):
			most = maxf(most, (seen.at[i] - 2.0 * seen.at[i - 1] + seen.at[i - 2]).length() * 60.0)
		out[way] = [snappedf(seen.deep, 0.0001), snappedf(most, 0.001)]
		rig.reset_bone_poses()
	rig.modifier_callback_mode_process = mode
	body.solid_body.quickest = usual
	body.solid_body.settle()
	body.collarbones.active = true
	return out


## The arms are somewhere else from one frame to the next, as when an animation starts: how far (metres) a hand that is clear
## of the body gets from where the animation has it in the frames after that. The upper arm hangs in the chest there and swings
## out: with that, how far the hand gets from where it comes to rest.
func _cut(body: AaaBody) -> float:
	var rig := body.skeleton
	var hand := rig.find_bone("LeftHand")
	var arm := rig.find_bone("LeftUpperArm")
	var above := rig.get_bone_global_rest(rig.get_bone_parent(arm)).basis.get_rotation_quaternion()
	var mode := rig.modifier_callback_mode_process
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	body.collarbones.active = false
	body.solid_body.settle()
	var seen := {}
	var look := func() -> void: seen.hand = rig.get_bone_global_pose(hand).origin
	rig.skeleton_updated.connect(look)
	var most := 0.0
	for tried: Array in [[0.0, 28.0], [1.0, 22.0], [1.0, 25.0], [1.0, 28.0], [1.0, 31.0], [1.0, 34.0]]:  # the swing, and how far down the arm comes
		body.solid_body.swing = tried[0]
		body.solid_body.settle()
		var hands: Array[Vector3] = []
		for frame in 14:
			rig.reset_bone_poses()
			if frame > 3:
				rig.set_bone_pose_rotation(arm, above.inverse() * Quaternion(Vector3.BACK, deg_to_rad(-tried[1])) * rig.get_bone_global_rest(arm).basis.get_rotation_quaternion())
			var wanted := rig.get_bone_global_pose(hand).origin
			rig.advance(1.0 / 30.0)
			await process_frame
			hands.append(seen.hand)
			if tried[0] == 0.0:
				most = maxf(most, wanted.distance_to(seen.hand))
		for frame in range(4, 14):
			most = maxf(most, hands[frame].distance_to(hands[13]))
	body.solid_body.swing = 1.0
	rig.skeleton_updated.disconnect(look)
	rig.reset_bone_poses()
	rig.modifier_callback_mode_process = mode
	body.solid_body.settle()
	body.collarbones.active = true
	return snappedf(most, 0.0001)


## How far (metres) the cloth of each leg of the suit stays from the middle, below 0 if it crosses it.
func _apart(body: AaaBody) -> float:
	var least := 1.0
	for mesh: MeshInstance3D in AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D"):
		var arrays := mesh.mesh.surface_get_arrays(0)
		var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var each: int = arrays[Mesh.ARRAY_BONES].size() / points.size()
		for i in points.size() * each:
			if arrays[Mesh.ARRAY_WEIGHTS][i] < 0.6:
				continue
			var bone: int = arrays[Mesh.ARRAY_BONES][i]
			var name := String(mesh.skin.get_bind_name(bone))
			if name == "":
				name = body.skeleton.get_bone_name(mesh.skin.get_bind_bone(bone))
			if name.ends_with("UpperLeg"):
				least = minf(least, points[i / each].x * (1.0 if name.begins_with("Left") else -1.0))
	return snappedf(least, 0.0001)


## Holds both arms so many degrees from hanging down, and says how far (degrees) each collarbone went up and back, and
## how far the arm then is from where the pose points it.
func _collarbones(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	body.solid_body.active = false
	var straighten := body.collarbones.straighten
	body.collarbones.straighten = 0.0  # `_upper_back` looks at that
	for pose: Array in [["side", 10.0], ["side", 60.0], ["side", 90.0], ["side", 120.0], ["side", 150.0], ["front", 90.0], ["front", 150.0], ["little", 120.0], ["own", 120.0]]:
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
				seen.joint = rig.get_bone_global_pose(arm).origin - rig.get_bone_global_rest(arm).origin
			rig.skeleton_updated.connect(look)
			for i in 2:
				await process_frame
			rig.skeleton_updated.disconnect(look)
			var was := parent * Vector3.UP
			var line: Vector3 = seen.line
			var up := rad_to_deg(asin(line.y) - asin(was.y))
			var back := rad_to_deg(atan2(-line.z, line.x * outward) - atan2(-was.z, was.x * outward))
			out["%s %d %s" % [pose[0], int(pose[1]), side]] = [snappedf(up, 0.1), snappedf(back, 0.1), snappedf(rad_to_deg(seen.arm.angle_to(aim)), 0.01), snappedf(seen.joint.x * outward, 0.0001), snappedf(seen.joint.y, 0.0001)]
		rig.reset_bone_poses()
	body.collarbones.straighten = straighten
	body.solid_body.active = true
	return out


## Raises no arm, one or both: how far (degrees) the upper back leans back then, how far the head turns, how far the arms are
## from where the pose points them, and how far (metres) a point on the front of the chest rises. "own" is an animation that
## straightens the back itself, by 20 degrees.
func _upper_back(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var out := {}
	body.solid_body.active = false
	var chest := rig.get_bone_parent(rig.find_bone("LeftShoulder"))
	var head := rig.find_bone("Head")
	var front := Vector3(0.0, rig.get_bone_global_rest(chest).origin.y, rig.get_bone_global_rest(chest).origin.z + 0.12)
	for pose: Array in [["none", 10.0, 10.0], ["one", 150.0, 10.0], ["both", 150.0, 150.0], ["own", 150.0, 150.0]]:
		if pose[0] == "own":
			for bone: int in [rig.find_bone("Chest"), chest]:
				var level := rig.get_bone_global_rest(bone).basis.get_rotation_quaternion()
				rig.set_bone_pose_rotation(bone, rig.get_bone_rest(bone).basis.get_rotation_quaternion() * level.inverse() * Quaternion(Vector3.LEFT, deg_to_rad(10.0)) * level)
		var aims := []
		for i in 2:
			var arm := rig.find_bone(["LeftUpperArm", "RightUpperArm"][i])
			var aim := Vector3.DOWN.rotated(Vector3.BACK if i == 0 else Vector3.FORWARD, deg_to_rad(pose[1 + i]))
			var above := rig.get_bone_global_pose(rig.get_bone_parent(arm)).basis.get_rotation_quaternion()
			var built := rig.get_bone_global_rest(arm).basis.get_rotation_quaternion()
			rig.set_bone_pose_rotation(arm, above.inverse() * Quaternion(built * Vector3.UP, aim) * built)
			aims.append(aim)
		var posed := [rig.get_bone_global_pose(chest), rig.get_bone_global_pose(head)]
		var seen := {}
		var look := func() -> void:
			seen.chest = rig.get_bone_global_pose(chest)
			seen.head = rig.get_bone_global_pose(head)
			seen.arms = [rig.get_bone_global_pose(rig.find_bone("LeftUpperArm")).basis.y, rig.get_bone_global_pose(rig.find_bone("RightUpperArm")).basis.y]
		rig.skeleton_updated.connect(look)
		for i in 2:
			await process_frame
		rig.skeleton_updated.disconnect(look)
		var lean := (seen.chest.basis.get_rotation_quaternion() * posed[0].basis.get_rotation_quaternion().inverse()) as Quaternion
		var on_it: Vector3 = rig.get_bone_global_rest(chest).affine_inverse() * front
		out[pose[0]] = [snappedf(-rad_to_deg(lean.get_euler().x), 0.1),
			snappedf(rad_to_deg(seen.head.basis.get_rotation_quaternion().angle_to(posed[1].basis.get_rotation_quaternion())), 0.01),
			snappedf(rad_to_deg(maxf(seen.arms[0].angle_to(aims[0]), seen.arms[1].angle_to(aims[1]))), 0.01),
			snappedf((seen.chest * on_it).y - (posed[0] * on_it).y, 0.0001)]
		rig.reset_bone_poses()
	body.solid_body.active = true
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
