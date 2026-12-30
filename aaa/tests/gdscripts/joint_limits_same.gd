extends SceneTree
## Two equal bodies in the same poses, one held by `AaaJointLimits` and one by the plain version of it that it must agree
## with: godot --headless --path . -s res://joint_limits_same.gd -- <body folder>
## Prints "BUILD LIMITS <json>": for each kind of pose how many there were, how many turns of a joint the plain version
## held, and the most degrees that a joint ever differs.

const Reference := preload("res://joint_limits_reference.gd")
const SIZES: Array[float] = [10.0, 30.0, 60.0, 180.0]
const POSES := 400  # of each size
const STEP := 0.5  # degrees, from no turn to half a turn

var _bodies: Array[AaaBody] = []
var _rigs: Array[Skeleton3D] = []
var _helpers: Array[SkeletonModifier3D] = []
var _held: Array[Array] = [[], []]
var _random := RandomNumberGenerator.new()
var _report := {}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	OS.low_processor_usage_mode_sleep_usec = 0
	RenderingServer.render_loop_enabled = false
	_random.seed = 7
	for i in 2:
		var body := AaaBody.from(OS.get_cmdline_user_args()[0])
		root.add_child(body)
		body.set_process(false)
		var rig := body.skeleton
		for child in rig.get_children():
			if child is SkeletonModifier3D:
				child.active = false
		var helper: SkeletonModifier3D = body.joint_limits
		if i == 0:
			helper = Reference.new()
			helper.axes = body.joint_limits.axes
			rig.add_child(helper)
		helper.active = true
		rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
		rig.skeleton_updated.connect(_see.bind(i))
		_bodies.append(body)
		_rigs.append(rig)
		_helpers.append(helper)
	for size in SIZES:
		await _any("random_%d" % int(size), size, POSES)
	await _sweep("sweep")
	# What is known of a joint must be looked up again when its rest changes, in the same frame, ...
	for bone in _rigs[0].get_bone_count():
		var name := _rigs[0].get_bone_name(bone)
		if ["Arm", "Leg", "Hand", "Foot", "Spine", "Neck", "Index"].any(func(part: String) -> bool: return part in name):
			var by := Quaternion(_way(), deg_to_rad(20.0))
			for rig in _rigs:
				var rest := rig.get_bone_rest(bone)
				rig.set_bone_rest(bone, Transform3D(rest.basis * Basis(by), rest.origin))
	await _any("new_rests", 90.0, POSES / 4)
	await _sweep("new_rests_sweep")
	# ... and when it gets other axes.
	var axes := {}
	for name: String in _helpers[0].axes:
		axes[name] = (_helpers[0].axes[name] as Vector3).rotated(Vector3.UP, 0.6)
	for helper in _helpers:
		helper.axes = axes
	await _any("new_axes", 90.0, POSES / 4)
	print("BUILD LIMITS ", JSON.stringify(_report))
	quit()


## Every bone turned by up to `size` degrees around any axis. The body's sliders change now and then, and its rests with
## them.
func _any(kind: String, size: float, count: int) -> void:
	for pose in count:
		if kind.begins_with("random") and pose % 40 == 20:
			var tall := _random.randf_range(-1.0, 1.0)
			for body in _bodies:
				body.sliders.set_sliders({"height": tall, "weight": -tall})
		var turns: Array[Quaternion] = []
		for bone in _rigs[0].get_bone_count():
			turns.append(Quaternion(_way(), deg_to_rad(_random.randf() * size)) * _sign())
		await _compare(kind, turns)


## Every bone turned by the same angle around the same axis, in small steps, so that each joint passes just by every
## limit that it has on that side: around each axis of the bone, and between them.
func _sweep(kind: String) -> void:
	for axis: Vector3 in [Vector3.RIGHT, Vector3.UP, Vector3.BACK, Vector3(1, 0, 1), Vector3(1, 1, 1)]:
		for way: float in [1.0, -1.0]:
			for step in int(180.0 / STEP) + 1:
				var turns: Array[Quaternion] = []
				for bone in _rigs[0].get_bone_count():
					turns.append(Quaternion(axis.normalized() * way, deg_to_rad(step * STEP)) * _sign())
				await _compare(kind, turns)


## The same turn can be written in two ways, q and -q.
func _sign() -> float:
	return 1.0 if _random.randf() < 0.5 else -1.0


func _way() -> Vector3:
	return Vector3(_random.randfn(), _random.randfn(), _random.randfn()).normalized()


func _compare(kind: String, turns: Array[Quaternion]) -> void:
	for rig in _rigs:
		for bone in turns.size():
			rig.set_bone_pose_rotation(bone, rig.get_bone_rest(bone).basis.get_rotation_quaternion() * turns[bone])
	for rig in _rigs:
		rig.advance(1.0 / 60.0)
	await process_frame
	if not _report.has(kind):
		_report[kind] = {"poses": 0, "held": 0, "off": 0.0, "where": ""}
	var found: Dictionary = _report[kind]
	found.poses += 1
	for bone in turns.size():
		var off := _between(_held[0][bone], _held[1][bone])
		if off > found.off:
			found.off = snappedf(off, 0.00001)
			found.where = _rigs[0].get_bone_name(bone)
		if _between(_held[0][bone], _rigs[0].get_bone_pose_rotation(bone)) > 0.1:
			found.held += 1


## Degrees between two rotations. Not from their dot product: near 1 its rounding alone looks like 0.09 degrees.
static func _between(one: Quaternion, other: Quaternion) -> float:
	return rad_to_deg(4.0 * asin(minf(minf((one - other).length(), (one + other).length()) * 0.5, 1.0)))


func _see(which: int) -> void:
	_held[which] = range(_rigs[which].get_bone_count()).map(_rigs[which].get_bone_pose_rotation)
