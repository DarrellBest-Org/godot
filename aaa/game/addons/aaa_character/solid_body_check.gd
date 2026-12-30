extends SceneTree
## Moves the arms of two equal bodies in and out of them, one with `AaaSolidBody`'s script and one with the engine's
## `LimbCollisionSolver3D`: godot --headless --path . -s res://addons/aaa_character/solid_body_check.gd -- <body folder>
## Prints "BUILD SOLID <json>": how far apart (mm) their hands and elbows ever are, how deep each got, and how deep the pose is.

const Crowd := preload("res://addons/aaa_character/body_crowd.gd")
const SEEN: Array[String] = ["LeftLowerArm", "RightLowerArm", "LeftHand", "RightHand", "LeftIndexDistal", "RightIndexDistal"]
const FRAMES := 900
const REST := 3  # frames until both had one that they worked out themselves

var _at: Array[Dictionary] = [{}, {}]
var _deep: Array[float] = [0.0, 0.0]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	RenderingServer.render_loop_enabled = false
	var report := {"engine": ClassDB.class_exists("LimbCollisionSolver3D")}
	for every: int in [1, 2] if report.engine else []:
		report["every_%d" % every] = await _compare(OS.get_cmdline_user_args()[0], every)
	print("BUILD SOLID ", JSON.stringify(report))
	quit()


func _compare(folder: String, every: int) -> Dictionary:
	var bodies: Array[AaaBody] = []
	for i in 2:
		var body := AaaBody.from(folder)
		root.add_child(body)
		body.fixed_level = 1
		body.set_process(false)  # or it sets `every`
		body.solid_body.in_engine = i == 1
		body.skeleton.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
		body.skeleton.skeleton_updated.connect(_see.bind(i, body))
		bodies.append(body)
	_deep = [0.0, 0.0]
	var most := 0.0
	var sum := 0.0
	var pose := 0.0
	for frame in FRAMES:
		for body in bodies:
			_pose(body.skeleton, frame / 60.0)
			pose = maxf(pose, maxf(body.solid_body.deepest(0), body.solid_body.deepest(1)))
			body.skeleton.advance(1.0 / 60.0)
		await process_frame
		for body in bodies:
			body.solid_body.every = every  # only after the first frame, so that both skip the same ones
		if frame < REST:
			continue
		for bone in SEEN:
			var off: float = (_at[0][bone] as Vector3).distance_to(_at[1][bone]) * 1000.0
			most = maxf(most, off)
			sum += off
	for body in bodies:
		body.free()
	return {"most": most, "mean": sum / ((FRAMES - REST) * SEEN.size()), "script_deep": _deep[0] * 1000.0, "engine_deep": _deep[1] * 1000.0, "pose_deep": pose * 1000.0}


func _see(which: int, body: AaaBody) -> void:
	for bone in SEEN:
		_at[which][bone] = body.skeleton.get_bone_global_pose(body.skeleton.find_bone(bone)).origin
	for arm in 2:
		_deep[which] = maxf(_deep[which], body.solid_body.deepest(arm))


func _pose(rig: Skeleton3D, time: float) -> void:
	Crowd.stride(rig, time * 5.5)
	Crowd.turn(rig, "LeftUpperLeg", Vector3.RIGHT, -60.0 + 55.0 * sin(time * 1.1))
	for side: String in ["Left", "Right"]:
		var k := 1.0 if side == "Left" else -1.0
		Crowd.turn(rig, side + "UpperArm", Vector3.FORWARD, k * (45.0 + 25.0 * sin(time * 1.3)), Vector3.RIGHT, -30.0 + 45.0 * sin(time * 0.9 + k))
		Crowd.turn(rig, side + "LowerArm", Vector3.UP, -k * (55.0 + 50.0 * sin(time * 0.7 + 1.0)))
