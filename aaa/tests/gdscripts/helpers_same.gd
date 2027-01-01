extends SceneTree
## Two equal bodies in the same poses, one moved by `AaaPelvis` or `AaaForearms` and one by the plain version of it that it
## must agree with: godot --headless --path . -s res://helpers_same.gd -- <body folder>
## Prints "BUILD HELPERS <json>": for each helper and kind of pose how many there were, how many turns of a bone the plain
## version changed, and the most degrees and millimetres that a bone ever differs.

const PLAIN := {"pelvis": preload("res://pelvis_reference.gd"), "forearms": preload("res://forearms_reference.gd")}
const POSES := 300  # of each kind

var _bodies: Array[AaaBody] = []
var _rigs: Array[Skeleton3D] = []
var _held: Array[Array] = [[], []]
var _random := RandomNumberGenerator.new()
var _report := {}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	OS.low_processor_usage_mode_sleep_usec = 0
	RenderingServer.render_loop_enabled = false
	_random.seed = 7
	for name: String in PLAIN:
		for i in 2:
			var body := AaaBody.from(OS.get_cmdline_user_args()[0])
			root.add_child(body)
			body.set_process(false)
			var rig := body.skeleton
			for child in rig.get_children():
				if child is SkeletonModifier3D:
					child.active = false
			var helper: SkeletonModifier3D = body.get(name)
			if i == 0:
				helper = PLAIN[name].new()
				rig.add_child(helper)
			helper.active = true
			rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
			rig.skeleton_updated.connect(_see.bind(i))
			_bodies.append(body)
			_rigs.append(rig)
		await _poses(name + " small", 30.0)
		await _poses(name + " large", 180.0)
		# What is known of a bone must be looked up again when its rest changes, in the same frame: by a slider, and by hand.
		await _poses(name + " sliders", 60.0, true)
		for bone in _rigs[0].get_bone_count():
			var by := Basis(Quaternion(_way(), deg_to_rad(20.0)))
			for rig in _rigs:
				var rest := rig.get_bone_rest(bone)
				rig.set_bone_rest(bone, Transform3D(rest.basis * by, rest.origin))
		await _poses(name + " new rests", 60.0)
		for body in _bodies:
			body.free()
		_bodies.clear()
		_rigs.clear()
	print("BUILD HELPERS ", JSON.stringify(_report))
	quit()


func _poses(kind: String, size: float, sliders := false) -> void:
	var found := {"poses": 0, "changed": 0, "off": 0.0, "where": "", "mm": 0.0}
	_report[kind] = found
	for pose in POSES:
		if sliders and pose % 10 == 5:
			var tall := _random.randf_range(-1.0, 1.0)
			for body in _bodies:
				body.sliders.set_sliders({"height": tall, "weight": -tall})
		for bone in _rigs[0].get_bone_count():
			var turn := Quaternion(_way(), deg_to_rad(_random.randf() * size)) * (1.0 if _random.randf() < 0.5 else -1.0)
			for rig in _rigs:
				rig.set_bone_pose(bone, rig.get_bone_rest(bone))
				rig.set_bone_pose_rotation(bone, rig.get_bone_rest(bone).basis.get_rotation_quaternion() * turn)
		for rig in _rigs:
			rig.advance(1.0 / 60.0)
		await process_frame
		found.poses += 1
		for bone in _rigs[0].get_bone_count():
			var off := _between(_held[0][bone].basis.get_rotation_quaternion(), _held[1][bone].basis.get_rotation_quaternion())
			if off > found.off:
				found.off = snappedf(off, 0.00001)
				found.where = _rigs[0].get_bone_name(bone)
			found.mm = maxf(found.mm, snappedf(1000.0 * _held[0][bone].origin.distance_to(_held[1][bone].origin), 0.00001))
			found.changed += int(_between(_held[0][bone].basis.get_rotation_quaternion(), _rigs[0].get_bone_pose_rotation(bone)) > 0.1)


func _way() -> Vector3:
	return Vector3(_random.randfn(), _random.randfn(), _random.randfn()).normalized()


## Degrees between two rotations. Not from their dot product: near 1 its rounding alone looks like 0.09 degrees.
static func _between(one: Quaternion, other: Quaternion) -> float:
	return rad_to_deg(4.0 * asin(minf(minf((one - other).length(), (one + other).length()) * 0.5, 1.0)))


func _see(which: int) -> void:
	_held[which] = range(_rigs[which].get_bone_count()).map(_rigs[which].get_bone_pose)
