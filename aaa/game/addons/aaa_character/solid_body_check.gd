extends SceneTree
## Moves the arms of two equal bodies in and out of them, one with `AaaSolidBody`'s script and one with the engine's
## `LimbCollisionSolver3D`: godot --headless --path . -s res://addons/aaa_character/solid_body_check.gd -- <body folder>
## Prints "BUILD SOLID <json>": how far apart (mm) their hands and elbows ever are, how deep each got, how deep the pose is,
## how far apart what they say of that pose ever is before they work on it, and how far a hand is
## from a pose that touches nothing, right after `settle()`. And "BUILD BESIDE <json>": what becomes of upper arms that hang.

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
	print("BUILD BESIDE ", JSON.stringify(await _beside(OS.get_cmdline_user_args()[0])))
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


## Hanging arms that go to and fro beside the chest. How deep (mm) the lower half of an upper arm is in it as the pose has it
## and as it is left, how far (degrees) an arm swings out at most and how much that changes with one degree of the pose, and
## how far the arms of poses that touch nothing are moved. "sleeve": the most swing with room for a sleeve, "off": without
## any swing, "whole": how deep they are after a frame of everything that works on a skeleton.
func _beside(folder: String) -> Dictionary:
	var body := AaaBody.from(folder)
	root.add_child(body)
	body.fixed_level = 1
	body.set_process(false)
	var rig := body.skeleton
	var solid := body.solid_body
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	solid._find(rig)
	var out := {"pose_deep": 0.0, "deep": 0.0, "swing": 0.0, "step": 0.0, "sleeve": 0.0, "off": 0.0, "free": 0.0}
	var last := 0.0
	for degree in range(-60, 61):
		_hang(rig, 8.0, degree)
		out.pose_deep = maxf(out.pose_deep, _beside_deep(body))
		for way: String in ["swing", "sleeve", "off"]:
			_hang(rig, 8.0, degree)
			solid.sleeve = 0.01 if way == "sleeve" else 0.0
			solid.swing = 0.0 if way == "off" else 1.0
			var by := _swung(body)
			out[way] = maxf(out[way], by)
			if way == "swing":
				out.step = maxf(out.step, absf(by - last)) if degree > -60 else 0.0
				last = by
				out.deep = maxf(out.deep, _beside_deep(body))
	solid.swing = 1.0
	solid.sleeve = 0.0
	for away: float in [30.0, 60.0, 90.0, 150.0]:
		_hang(rig, away, 0.0)
		out.free = maxf(out.free, _swung(body))
	_hang(rig, 8.0, 0.0)
	rig.skeleton_updated.connect(func() -> void: out.whole = _beside_deep(body))
	rig.advance(1.0 / 60.0)
	await process_frame
	# The same poses through everything that a body does with a pose, as it is drawn, without and with the swing.
	for way: String in ["chain_off", "chain"]:
		out[way] = 0.0
		var see := func() -> void: out[way] = maxf(out[way], _beside_deep(body))
		rig.skeleton_updated.connect(see)
		solid.swing = 1.0 if way == "chain" else 0.0
		for degree in range(-60, 61):
			_hang(rig, 8.0, degree)
			rig.advance(1.0 / 60.0)
			await process_frame
		rig.skeleton_updated.disconnect(see)
	out.fade = await _fades(body)
	out.late = _late(body)
	body.free()
	return out


## How far (degrees) the left arm is swung out frame by frame while somebody goes to the last level and comes back.
func _fades(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var turned: Array[float] = []
	var plain: Array[Vector3] = []
	var see := func() -> void: turned.append(rad_to_deg(plain[-1].angle_to(_way(rig, "Left"))))
	rig.skeleton_updated.connect(see)
	var count: int = body.info.levels.body.size() if body.info.has("levels") else 1
	for level: int in [1, count, 1]:
		body.fixed_level = level
		for frame in 60:
			body._process(1.0 / 60.0)
			_hang(rig, 8.0, 0.0)
			plain.append(_way(rig, "Left"))
			rig.advance(1.0 / 60.0)
			await process_frame
	rig.skeleton_updated.disconnect(see)
	var step := 0.0
	for i in range(10, turned.size()):
		step = maxf(step, absf(turned[i] - turned[i - 1]))
	return {"near": turned[59], "far": turned[119], "back": turned[179], "step": step, "levels": count}


## Somebody walks, and their arms swing in and out, at a level at which not every frame is worked out in full. How far (mm, and pixels where that level is nearest) a hand
## ever is from where it would be if it were.
func _late(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var hands := [rig.find_bone("LeftHand"), rig.find_bone("RightHand")]
	var exact := AaaSolidBody.new()
	exact.tubes = body.solid_body.tubes
	exact.forearm = body.solid_body.forearm
	exact._find(rig)
	body.fixed_level = mini(3, body._levels.size())
	for i in 30:
		body._process(1.0 / 60.0)
	body.solid_body.settle()
	var late := 0.0
	var moved := 0.0
	for frame in 240:
		var at := []
		for solid: AaaSolidBody in [null, exact, body.solid_body]:
			Crowd.stride(rig, frame / 60.0 * 5.5)
			if frame >= 120:  # as uneven as in a recorded walk
				_hang(rig, 9.0 + 9.0 * sin(frame * 0.21), 12.0 * sin(frame * 0.13))
			if solid != null:
				solid._swing(rig)
			at.append(hands.map(func(hand: int) -> Vector3: return rig.get_bone_global_pose(hand).origin))
		for i in 2:
			moved = maxf(moved, at[0][i].distance_to(at[1][i]))
			var off: float = at[1][i].distance_to(at[2][i])
			late = maxf(late, off)
	# Their body gets another shape, at any of the frames until the next time that it is worked out.
	var other := 0.0
	for frame in 90:
		for solid: AaaSolidBody in [exact, body.solid_body]:
			if frame % 10 == 9:
				solid.strengths = {"weight_up": 1.0 if frame % 20 == 9 else 0.0}
				solid._find(rig)  # as it does before the next pose
		var at := []
		for solid: AaaSolidBody in [exact, body.solid_body]:
			Crowd.stride(rig, frame / 60.0 * 5.5)
			solid._swing(rig)
			at.append(hands.map(func(hand: int) -> Vector3: return rig.get_bone_global_pose(hand).origin))
		if frame % 10 == 9:
			for i in 2:
				other = maxf(other, at[0][i].distance_to(at[1][i]))
	body.solid_body.strengths = {}
	exact.free()
	return {
		"other": other * 1000.0, "every": body.solid_body.swing_every, "moved": moved * 1000.0, "mm": late * 1000.0,
		"pixels": late * body.pixels / float(body._levels[body.fixed_level - 1].about.off),
	}


## How far (degrees) the left arm swings out of the chest.
func _swung(body: AaaBody) -> float:
	var before := _way(body.skeleton, "Left")
	body.solid_body._swing(body.skeleton)
	return rad_to_deg(before.angle_to(_way(body.skeleton, "Left")))


## Arms so many degrees away from straight down, and ahead.
func _hang(rig: Skeleton3D, away: float, ahead: float) -> void:
	for side: String in ["Left", "Right"]:
		var arm := rig.find_bone(side + "UpperArm")
		var rest := rig.get_bone_global_rest(arm)
		var along := (rig.get_bone_global_rest(rig.find_bone(side + "LowerArm")).origin - rest.origin).normalized()
		var to := Vector3.DOWN.rotated(Vector3.BACK, deg_to_rad(away if side == "Left" else -away)).rotated(Vector3.LEFT, deg_to_rad(ahead))
		var above := rig.get_bone_global_pose(rig.get_bone_parent(arm)).basis.get_rotation_quaternion()
		rig.set_bone_pose_rotation(arm, above.inverse() * Quaternion(along, to) * rest.basis.get_rotation_quaternion())


func _way(rig: Skeleton3D, side: String) -> Vector3:
	return rig.get_bone_global_pose(rig.find_bone(side + "LowerArm")).origin - rig.get_bone_global_pose(rig.find_bone(side + "UpperArm")).origin


func _beside_deep(body: AaaBody) -> float:
	var out := 0.0
	var rig := body.skeleton
	for solid in body.solid_body._solids:
		if body.solid_body._trunk.any(func(part: AaaSolidBody.Trunk) -> bool: return part.bone == solid.bone):
			var back := rig.get_bone_global_pose(solid.bone).affine_inverse()
			for side: String in ["Left", "Right"]:
				var shoulder := rig.get_bone_global_pose(rig.find_bone(side + "UpperArm")).origin
				for i in 6:
					var point := shoulder + _way(rig, side) * (0.5 + 0.09 * i)
					out = maxf(out, body.solid_body._depth(solid, back * point, body.solid_body.forearm[0]))
	return out * 1000.0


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
