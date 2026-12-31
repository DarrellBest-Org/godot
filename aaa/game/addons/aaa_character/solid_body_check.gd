extends SceneTree
## Moves the arms of two equal bodies in and out of them, one with `AaaSolidBody`'s script and one with the engine's
## `LimbCollisionSolver3D`: godot --headless --path . -s res://addons/aaa_character/solid_body_check.gd -- <body folder>
## Prints "BUILD SOLID <json>": how far apart (mm) their hands and elbows ever are, how deep each got, how deep the pose is,
## how far apart what they say of that pose ever is before they work on it, and how far a hand is
## from a pose that touches nothing, right after `settle()`.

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
	var in_pose := 0.0
	var asked := _asked(bodies)
	for frame in FRAMES:
		for body in bodies:
			pose(body.skeleton, frame / 60.0)
		for body in bodies:
			in_pose = maxf(in_pose, maxf(body.solid_body.deepest(0), body.solid_body.deepest(1)))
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
	var deep := _deep.duplicate()
	var left := await _settled(bodies)
	for body in bodies:
		body.free()
	return {"after_settle": left * 1000.0, "most": most, "mean": sum / ((FRAMES - REST) * SEEN.size()), "script_deep": deep[0] * 1000.0, "engine_deep": deep[1] * 1000.0, "pose_deep": in_pose * 1000.0, "asked": asked * 1000.0}


## The wrists all around the lower half of the thighs while the knees bend, which makes the thighs thicker there: nothing is
## solved between two poses.
func _asked(bodies: Array[AaaBody]) -> float:
	var out := 0.0
	for knee: float in [0.0, 60.0, 130.0, 30.0]:
		for along: float in [0.2, 0.28, 0.36, 0.42]:  # metres from the hip
			for around in 12:
				for body in bodies:
					var rig := body.skeleton
					for side: String in ["Left", "Right"]:
						Crowd.turn(rig, side + "LowerLeg", Vector3.RIGHT, knee)
						var thigh := rig.get_bone_global_pose(rig.find_bone(side + "UpperLeg"))
						var away := Vector3.BACK.rotated(Vector3.UP, TAU * around / 12.0)
						for bone: Array in [["LowerArm", 0.4], ["Hand", 0.08]]:
							var turned := Basis(Quaternion(Vector3.UP, -away))
							rig.set_bone_global_pose(rig.find_bone(side + bone[0]), thigh * Transform3D(turned, Vector3.UP * along + away * bone[1]))
				for arm in 2:
					out = maxf(out, absf(bodies[0].solid_body.deepest(arm) - bodies[1].solid_body.deepest(arm)))
	for body in bodies:
		body.skeleton.reset_bone_poses()
	return out


## The arms jump from inside the body to where they touch nothing, in whichever of the skipped frames that happens.
func _settled(bodies: Array[AaaBody]) -> float:
	var out := 0.0
	for step in 5:
		for frame in 8 + step:
			for body in bodies:
				pose(body.skeleton, 0.0)
				Crowd.turn(body.skeleton, "LeftUpperArm", Vector3.FORWARD, 75.0)
				Crowd.turn(body.skeleton, "LeftLowerArm", Vector3.UP, -100.0)
				body.skeleton.advance(1.0 / 60.0)
			await process_frame
		var hands: Array[Vector3] = []
		for body in bodies:
			body.skeleton.reset_bone_poses()
			hands.append(body.skeleton.get_bone_global_pose(body.skeleton.find_bone("LeftHand")).origin)
			body.solid_body.settle()
			body.skeleton.advance(1.0 / 60.0)
		await process_frame
		for i in 2:
			out = maxf(out, hands[i].distance_to(_at[i]["LeftHand"]))
	return out


func _see(which: int, body: AaaBody) -> void:
	for bone in SEEN:
		_at[which][bone] = body.skeleton.get_bone_global_pose(body.skeleton.find_bone(bone)).origin
	for arm in 2:
		_deep[which] = maxf(_deep[which], body.solid_body.deepest(arm))


static func pose(rig: Skeleton3D, time: float) -> void:
	Crowd.stride(rig, time * 5.5)
	Crowd.turn(rig, "LeftUpperLeg", Vector3.RIGHT, -60.0 + 55.0 * sin(time * 1.1))
	for side: String in ["Left", "Right"]:
		var k := 1.0 if side == "Left" else -1.0
		Crowd.turn(rig, side + "UpperArm", Vector3.FORWARD, k * (45.0 + 25.0 * sin(time * 1.3)), Vector3.RIGHT, -30.0 + 45.0 * sin(time * 0.9 + k))
		Crowd.turn(rig, side + "LowerArm", Vector3.UP, -k * (55.0 + 50.0 * sin(time * 0.7 + 1.0)))
