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
var _unswung: Array[Quaternion] = [Quaternion.IDENTITY, Quaternion.IDENTITY]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	RenderingServer.render_loop_enabled = false
	var report := {"engine": ClassDB.class_exists("LimbCollisionSolver3D")}
	for every: int in [1, 2] if report.engine else []:
		report["every_%d" % every] = await _compare(OS.get_cmdline_user_args()[0], every)
	print("BUILD SOLID ", JSON.stringify(report))
	var beside := await _beside(OS.get_cmdline_user_args()[0])
	beside["equal_depth"] = _equal_depth()
	print("BUILD BESIDE ", JSON.stringify(beside))
	quit()


## Two artificial, disjoint trunk samples have different push directions and exactly equal cap-limited
## positive depths. The offset is constructed from the same BESIDE sample coordinate used by _needed().
func _equal_depth() -> Dictionary:
	var rig := Skeleton3D.new()
	root.add_child(rig)
	for label: String in ["Above", "Upper", "Lower"]:
		rig.add_bone(label)
	rig.set_bone_parent(1, 0)
	rig.set_bone_parent(2, 1)
	rig.set_bone_rest(2, Transform3D(Basis.IDENTITY, Vector3.UP))
	rig.reset_bone_poses()
	var solid := AaaSolidBody.new()
	var arm := AaaSolidBody.Hanging.new(1, 2, 0)
	var from := rig.get_bone_global_pose(1).origin
	var along := rig.get_bone_global_pose(2).origin - from
	for k in 2:
		var part := AaaSolidBody.Trunk.new({
			"bone": 0, "low": -0.04, "high": 0.04, "ends": false,
			"most": 0.25, "far": PackedFloat32Array([0.25, 0.25, 0.25, 0.25]),
			"rim": PackedFloat32Array([0.25]), "rows": 2, "columns": 2,
		})
		var place := from + along * AaaSolidBody.BESIDE[k]
		var offset := Vector3(0.125, 0.0, 0.0) if k == 0 else Vector3(0.0, 0.0, 0.125)
		part.back = Transform3D(Basis.IDENTITY, offset - place)
		part.turn = Basis.IDENTITY
		solid._trunk.append(part)
	var worst := 0.0
	var winners := []
	var moving := false
	for margin: float in [0.0, -0.00001, 0.00001]:
		solid._trunk[0].cap = AaaSolidBody.BESIDE[0] * 0.0625 / AaaSolidBody.CAP
		solid._trunk[1].cap = AaaSolidBody.BESIDE[1] * (0.0625 + margin) / AaaSolidBody.CAP
		arm.first = 0
		arm.then = 0
		var canonical := solid._needed(rig, arm, 0.0)
		moving = moving or 1.0 - absf(canonical.dot(Quaternion.IDENTITY)) > 1e-5
		for first in 4:
			for then in 4:
				arm.first = first
				arm.then = then
				var turned := solid._needed(rig, arm, 0.0)
				worst = maxf(worst, 1.0 - absf(turned.dot(canonical)))
				winners.append(arm.first)
	solid.free()
	rig.free()
	return {"moving": moving, "worst": worst, "winners": winners}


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
	out.alone = _alone(body)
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


## Whether an arm swings as far as its pose alone asks for, whatever came before: after arms that touch the trunk again or leave
## it, a trunk that moves under arms that do not, a place of contact that goes along the arm and from bone to bone, a pose
## that jumps, another level, a swing that fades and a body that gets another shape. For each of those: how far (mm) a hand ever
## is from where `_longhand` has it, how far the swing moves one at most, how often a contact began or ended, and how often it
## changed its place. For this body and for the heaviest and lightest, tallest and shortest that its sliders make of it.
func _alone(body: AaaBody) -> Dictionary:
	var rig := body.skeleton
	var solid := body.solid_body
	var hands := [rig.find_bone("LeftHand"), rig.find_bone("RightHand")]
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var out := {}
	var shapes: Array[Dictionary] = [{}]
	for weight: String in ["weight_up", "weight_down"]:
		for height: String in ["height_up", "height_down"]:
			shapes.append({weight: 1.0, height: 1.0})
	for what: String in ["contact", "trunk", "along", "jumps", "levels", "fades", "shapes"]:
		var found := {"mm": 0.0, "moved": 0.0, "touches": 0, "places": 0}
		for shape in shapes if what != "shapes" else [{}]:
			solid.strengths = shape
			solid._find(rig)
			solid.settle()
			var last: Array[int] = []
			for frame in 180:
				var t := frame / 60.0
				rig.reset_bone_poses()
				var away := 9.0 + 9.0 * sin(frame * 0.21)
				var ahead := 12.0 * sin(frame * 0.13)
				match what:
					"contact":
						away = 16.0 + 16.0 * sin(frame * 0.37)
					"along":
						away = 6.0
						ahead = 50.0 * sin(frame * 0.11)
					"jumps":
						if frame % 5 == 0:
							rng.seed = frame / 5
						else:
							rng.seed = frame / 5 + 1000 * (frame % 5 / 3)
						away = rng.randf_range(0.0, 30.0)
						ahead = rng.randf_range(-50.0, 50.0)
					"levels":
						if frame % 7 == 0:
							body.show_level(1 + frame / 7 % body._levels.size())
					"fades":
						solid.swing = absf(sin(frame * 0.09))
					"shapes":
						if frame % 10 == 9:
							solid.strengths = shapes[frame / 10 % shapes.size()]
							solid._find(rig)  # as it does before the next pose
				if what == "trunk":
					away = 10.0
					ahead = 0.0
				_hang(rig, away, ahead)
				if what == "trunk":  # after the arms: they hold on to the collarbones, and nothing in the arms turns
					Crowd.turn(rig, "Spine", Vector3.BACK, 20.0 * sin(t * 9.0), Vector3.UP, 25.0 * sin(t * 7.0))
					Crowd.turn(rig, "UpperChest", Vector3.BACK, -25.0 * sin(t * 9.0), Vector3.RIGHT, 20.0 * sin(t * 11.0))
				var before := hands.map(func(hand: int) -> Vector3: return rig.get_bone_global_pose(hand).origin)
				var pose := [rig.get_bone_pose_rotation(solid._arms[0].bones[0]), rig.get_bone_pose_rotation(solid._arms[1].bones[0])]
				var place: Array[int] = []
				var should := []
				for arm in 2:
					place.append(_longhand(rig, solid, arm, pose))
				for arm in 2:
					rig.set_bone_pose_rotation(solid._arms[arm].bones[0], pose[arm])
				should = hands.map(func(hand: int) -> Vector3: return rig.get_bone_global_pose(hand).origin)
				for arm in 2:
					rig.set_bone_pose_rotation(solid._arms[arm].bones[0], _unswung[arm])
				solid._mind_cuts(rig, 1.0 / 60.0)
				solid._swing(rig)
				for arm in 2:
					var now := rig.get_bone_global_pose(hands[arm]).origin
					found.mm = maxf(found.mm, 1000.0 * now.distance_to(should[arm]))
					found.moved = maxf(found.moved, 1000.0 * now.distance_to(before[arm]))
					if not last.is_empty() and last[arm] != place[arm]:
						found["touches" if last[arm] < 0 or place[arm] < 0 else "places"] += 1
				last = place
			solid.swing = 1.0
		out[what] = found
	body.show_level(1)
	solid.strengths = {}
	rig.reset_bone_poses()
	return out


## The swing of one arm worked out at length, from nothing but the pose: every place along the arm against the first bone
## of the trunk beside it, with nothing left out and nothing remembered. Puts the turned arm in `pose`, and returns where it
## is deepest: 4 times the bone plus the place, -1 if it touches nothing.
func _longhand(rig: Skeleton3D, solid: AaaSolidBody, arm: int, pose: Array) -> int:
	var bones: Array = solid._arms[arm].bones
	_unswung[arm] = pose[arm]
	var from := rig.get_bone_global_pose(bones[0]).origin
	var along := rig.get_bone_global_pose(bones[1]).origin - from
	var way := along
	var thick: float = solid.forearm[0] + solid.sleeve + solid.gap
	var where := -1
	for i in 2:
		var deepest := 0.0
		var push := Vector3.ZERO
		for k in 4:
			var at: float = AaaSolidBody.BESIDE[k]
			for p in solid._trunk.size():
				var part := solid._trunk[p]
				var bone := rig.get_bone_global_pose(part.bone)
				var point := bone.affine_inverse() * (from + way * at)
				if point.y < part.low or point.y > part.high:
					continue
				var flat := Vector3(point.x, 0.0, point.z)
				var row := (point.y - part.low) / (part.high - part.low) * (part.rows - 1)
				var column := fposmod(atan2(point.x, point.z) / TAU, 1.0) * part.columns
				var deep := AaaSolidBody._at(part.far, row, column, part.rows, part.columns) + thick - flat.length()
				deep = minf(deep, (part.cap - point.y) * AaaSolidBody.CAP) / at
				if deep > deepest:
					deepest = deep
					push = bone.basis.orthonormalized() * (flat.normalized() * deep)
					if i == 0:
						where = 4 * p + k
				break
		way = (way + push).normalized() * along.length()
	var angle := along.angle_to(way)
	if angle >= 1e-4:
		var turn := Quaternion(along.cross(way).normalized(), solid.swing * angle / pow(1.0 + pow(angle / AaaSolidBody.SWING, 4.0), 0.25))
		var above := rig.get_bone_global_pose(rig.get_bone_parent(bones[0])).basis.get_rotation_quaternion()
		pose[arm] = above.inverse() * turn * above * pose[arm]
	return where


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
