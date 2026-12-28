class_name AaaSolidBody
extends SkeletonModifier3D
## Keeps the arms out of the trunk, the head and the legs, where an animation made for somebody else, or two that are mixed,
## would push them in. It moves elbow and wrist as little as it takes; the hand keeps its direction. An arm that touches
## nothing is left exactly as it is. `AaaBody` has one, from the outline that `build_body.py` measured (`tubes`, `forearm`).
## Before `AaaForearms` and `PoseDriver3D`.

const ROUNDS := 6
const HAND := {  # points of the hand and how thick it is around them (metres)
	"MiddleProximal": 0.014, "IndexDistal": 0.008, "MiddleDistal": 0.008, "LittleDistal": 0.007, "ThumbDistal": 0.009,
}
const CAP := 2.0  # where a tube ends, one metre from its end lets a point be this many metres deep

## For each bone the tube of skin around it: `low` and `high` along the bone, whether it `ends` there, and `far`, how far
## out the skin is.
var tubes := {}:
	set(value):
		tubes = value
		_of = null
## How thick the forearm is from elbow to wrist (metres).
var forearm := PackedFloat32Array([0.045, 0.045, 0.038, 0.03, 0.027])
## What the body wears (metres). Skin may press into skin a little, so 0 is right for bare arms on thin cloth.
@export_range(-0.02, 0.05, 0.001, "suffix:m") var gap := 0.0
## How fast (metres a second) the way that it moves an arm may change. A hand that an animation leads right through a leg
## comes out on the other side: without a limit it would be there from one frame to the next. 0 for none.
@export_range(0.0, 10.0, 0.1, "suffix:m/s") var quickest := 1.5
## How much of each of the sliders' shapes the body has, as `AaaBodySliders.strengths()` says it: its tubes know the shapes.
var strengths := {}:
	set(value):
		strengths = value
		_of = null

var _of: Skeleton3D
var _solids: Array[Dictionary] = []
var _arms: Array[Dictionary] = []


func _find(rig: Skeleton3D) -> void:
	_of = rig
	_solids.clear()
	_arms.clear()
	for bone: String in tubes:
		var at := rig.find_bone(bone)
		if at < 0:
			continue
		var tube: Dictionary = tubes[bone]
		var far := PackedFloat32Array()
		var most := 0.0
		for row: Array in tube.far:
			far.append_array(PackedFloat32Array(row))
		var high := float(tube.high)
		for shape: String in tube.get("shapes", {}):
			var much: float = strengths.get(shape, 0.0)
			if much > 0.0:
				var change: Dictionary = tube.shapes[shape]
				high += much * change.longer
				for i in far.size():
					far[i] = maxf(far[i] + much * change.far[i / tube.far[0].size()][i % tube.far[0].size()], 0.0)
		for value in far:
			most = maxf(most, value)
		_solids.append({
			"bone": at, "low": float(tube.low), "high": high, "ends": bool(tube.ends),
			"far": far, "rows": tube.far.size(), "columns": tube.far[0].size(), "most": most,
		})
	for side: String in ["Left", "Right"]:
		var bones := ["UpperArm", "LowerArm", "Hand"].map(func(n: String) -> int: return rig.find_bone(side + n))
		if bones.min() < 0:
			continue
		var points := {}
		for point: String in HAND:
			if rig.find_bone(side + point) >= 0:
				points[rig.find_bone(side + point)] = HAND[point]
		_arms.append({"bones": bones, "hand": points})


func _process_modification_with_delta(delta: float) -> void:
	var rig := get_skeleton()
	if rig == null or tubes.is_empty():
		return
	if rig != _of:
		_find(rig)
	for solid in _solids:
		var pose := rig.get_bone_global_pose(solid.bone)
		solid.pose = pose
		solid.back = pose.affine_inverse()
	for arm in _arms:
		_clear(rig, arm, delta)


func _clear(rig: Skeleton3D, arm: Dictionary, delta: float) -> void:
	var upper := rig.get_bone_global_pose(arm.bones[0])
	var lower := rig.get_bone_global_pose(arm.bones[1])
	var hand := rig.get_bone_global_pose(arm.bones[2])
	var shoulder := upper.origin
	var elbow := lower.origin
	var wrist := hand.origin
	var long := [shoulder.distance_to(elbow), elbow.distance_to(wrist)]
	var hand_points: Array[Vector3] = []
	for bone: int in arm.hand:
		hand_points.append(rig.get_bone_global_pose(bone).origin - wrist)
	var touched := false
	for i in ROUNDS:
		var moved := false
		for t in forearm.size():
			var at := t / (forearm.size() - 1.0)
			var push := _out(elbow.lerp(wrist, at), forearm[t] + gap)
			if push != Vector3.ZERO:
				moved = true
				var share := (1.0 - at) * (1.0 - at) + at * at
				elbow += push * (1.0 - at) / share
				wrist += push * at / share
		for k in hand_points.size():
			var push := _out(wrist + hand_points[k], arm.hand.values()[k] + gap)
			if push != Vector3.ZERO:
				moved = true
				wrist += push
		if not moved:
			break
		touched = true
		# Bones keep their lengths.
		var reach := shoulder.distance_to(wrist)
		if reach > 0.999 * (long[0] + long[1]):
			wrist = shoulder + (wrist - shoulder) * 0.999 * (long[0] + long[1]) / reach
		for k in 3:
			elbow = wrist + (elbow - wrist).normalized() * long[1]
			elbow = shoulder + (elbow - shoulder).normalized() * long[0]
		wrist = elbow + (wrist - elbow).normalized() * long[1]
	var by := [elbow - lower.origin, wrist - hand.origin]
	if quickest > 0.0 and arm.has("by"):
		for k in 2:
			by[k] = (arm.by[k] as Vector3).move_toward(by[k], quickest * delta)
	arm.by = by
	if not touched and by[0].is_zero_approx() and by[1].is_zero_approx():
		return
	elbow = shoulder + (lower.origin + by[0] - shoulder).normalized() * long[0]
	wrist = elbow + (hand.origin + by[1] - elbow).normalized() * long[1]
	var up := rig.get_bone_global_pose(rig.get_bone_parent(arm.bones[0])).basis.get_rotation_quaternion()
	var first := Quaternion((lower.origin - shoulder).normalized(), (elbow - shoulder).normalized()) * upper.basis.get_rotation_quaternion()
	var second := Quaternion((hand.origin - lower.origin).normalized(), (wrist - elbow).normalized()) * lower.basis.get_rotation_quaternion()
	rig.set_bone_pose_rotation(arm.bones[0], up.inverse() * first)
	rig.set_bone_pose_rotation(arm.bones[1], first.inverse() * second)
	rig.set_bone_pose_rotation(arm.bones[2], second.inverse() * hand.basis.get_rotation_quaternion())


## The way out of the body for a ball at a point of the skeleton's space, or zero.
func _out(point: Vector3, thick: float) -> Vector3:
	var out := Vector3.ZERO
	for solid in _solids:
		var at: Vector3 = solid.back * (point + out)
		var deep := _depth(solid, at, thick)
		if deep > 0.0:
			var away := Vector3(at.x, 0.0, at.z)
			away = away.normalized() if away.length_squared() > 1e-8 else Vector3.BACK
			out += (solid.pose as Transform3D).basis.orthonormalized() * away * deep
	return out


func _depth(solid: Dictionary, at: Vector3, thick: float) -> float:
	var away := Vector2(at.x, at.z).length()
	if at.y < solid.low or at.y > solid.high or away > solid.most + thick:
		return 0.0
	var row: float = (at.y - solid.low) / (solid.high - solid.low) * (solid.rows - 1)
	var n: int = solid.columns
	var column := fposmod(atan2(at.x, at.z) / TAU, 1.0) * n
	var r := mini(int(row), int(solid.rows) - 2)
	var c := int(column) % n
	var d := (c + 1) % n
	var far: PackedFloat32Array = solid.far
	var skin := lerpf(
		lerpf(far[r * n + c], far[r * n + d], column - floorf(column)),
		lerpf(far[(r + 1) * n + c], far[(r + 1) * n + d], column - floorf(column)), row - r
	)
	var deep: float = skin + thick - away
	return minf(deep, (solid.high - at.y) * CAP) if solid.ends else deep


## How deep (metres) the deepest point of an arm is in the body, as this sees it. 0 is the left arm, 1 the right.
func deepest(which: int) -> float:
	var rig := get_skeleton()
	if rig != _of:
		_find(rig)
	for solid in _solids:
		solid.back = rig.get_bone_global_pose(solid.bone).affine_inverse()
	var arm := _arms[which]
	var points := []
	var elbow := rig.get_bone_global_pose(arm.bones[1]).origin
	var wrist := rig.get_bone_global_pose(arm.bones[2]).origin
	for t in forearm.size():
		points.append([elbow.lerp(wrist, t / (forearm.size() - 1.0)), forearm[t]])
	for bone: int in arm.hand:
		points.append([rig.get_bone_global_pose(bone).origin, arm.hand[bone]])
	var most := 0.0
	for solid in _solids:
		for point: Array in points:
			most = maxf(most, _depth(solid, solid.back * point[0], point[1] + gap))
	return most
