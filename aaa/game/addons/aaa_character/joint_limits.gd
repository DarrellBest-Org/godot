class_name AaaJointLimits
extends SkeletonModifier3D
## Keeps every joint, from the neck to the toes, within what the joints of people allow. Poses and animations made on other
## skeletons often fold them further, and skin cannot look right in a pose that no one can take. A joint gives way softly:
## the last degrees to the limit are used up slowly. For Godot's humanoid bone names, first of all modifiers.
##
## Degrees. Elbow, knee and ankle: averages of healthy adults aged 20 to 44 (Soucie et al. 2011, CDC,
## doi:10.1111/j.1365-2516.2010.02399.x), and more where body weight adds to it: a deep squat closes the knee further, and
## a running foot bends up by over 40 with its arch. Wrist: 70 to 85 down and 60 to 75 up (Neumann, Kinesiology of the
## Musculoskeletal System); daily life needs no more than 54 and 60 (Ryu et al. 1991, doi:10.1016/0363-5023(91)90006-W).
## None of them touches what recorded people do: walks, runs, turns and crouches come through as they are. The other
## joints have their sources below.
##
## Elbow, knee and fingers count from a straight limb, however the skeleton was built; the rest from how they were built.

## For each bone the axis that it bends around, in its own frame; the most one way and the other around it; the same
## across it; and over which part of a limit, before it, the joint slows down. The axes are those of Godot's humanoid;
## `axes` has better ones.
const JOINTS := {
	"Hand": [Vector3.RIGHT, 72.0, 68.0, 48.0, 48.0, 0.3],
	"LowerArm": [Vector3.RIGHT, 147.0, 5.0, 180.0, 180.0, 0.1],
	"LowerLeg": [Vector3.RIGHT, 160.0, 5.0, 180.0, 180.0, 0.1],
	"Foot": [Vector3.LEFT, 60.0, 52.0, 180.0, 180.0, 0.1],
}

## The same for the joints of the fingers (not the thumb), from the hand out. The last one goes 0.7 of the way of the one
## before it (measured in PMC2483967: one tendon bends both), so 70 degrees. A hand is built relaxed: a fist that is
## animated on top of that would lead the fingertips out through the back of the hand. In a closed fist they still sink
## into the palm.
const FINGERS := {
	"Proximal": [Vector3.RIGHT, 90.0, 45.0, 30.0, 30.0, 0.1],
	"Intermediate": [Vector3.RIGHT, 100.0, 10.0, 180.0, 180.0, 0.1],
	"Distal": [Vector3.RIGHT, 70.0, 20.0, 180.0, 180.0, 0.1],
}

## The thumb: its joint at the wrist turns every way, the other two bend like a finger's (PMC3653006, average and twice
## the spread).
const THUMB := {
	"ThumbMetacarpal": [Vector3.RIGHT, 45.0, 45.0, 45.0, 45.0, 0.1],
	"ThumbProximal": [Vector3.RIGHT, 71.0, 17.0, 20.0, 20.0, 0.1],
	"ThumbDistal": [Vector3.RIGHT, 93.0, 30.0, 180.0, 180.0, 0.1],
}

## Toes, up (55 +- 11 degrees, PMID 16915976), down and sideways (our estimates).
const TOES := [Vector3.LEFT, 77.0, 45.0, 30.0, 30.0, 0.1]

## A thigh, from hanging straight down: up to the front and back (doi:10.1111/j.1365-2516.2010.02399.x), in and out,
## turned in and turned out (PMC2942800, average and twice the spread). Raised to the front it goes further out, by up
## to `SPREAD`.
const HIP := [130.0, 36.0, 38.0, 54.0, 55.0, 55.0]
const SPREAD := 30.0

## An upper arm, turned in and turned out (PMC3785041, average and twice the spread), and how far behind the body it
## goes: hanging, level and straight up (the usual 60 degrees, and our estimates).
const SHOULDER := [115.0, 95.0]
const BEHIND := [60.0, 40.0, 20.0]

## Rows of bones that share a limit: forwards, backwards, to a side, and turned. The trunk is the lower back (PMID
## 20065869) and the chest (PMC10904216) together, the neck is from PMID 11853078 and 31102997.
const ROWS := {
	"trunk": [["Spine", "Chest", "UpperChest"], 85.0, 35.0, 40.0, 50.0],
	"neck": [["Neck", "Head"], 75.0, 80.0, 60.0, 88.0],
}

## The axes on this body, by the bones' names. Set all at once.
var axes := {}:
	set(value):
		axes = value
		_of = null
## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false

var _of: Skeleton3D  # whose joints these are
var _hinges: Array[Joint] = []
var _hinge_bones := PackedInt32Array()  # what is read of each of them in every frame, side by side: that takes half as long
var _hinge_rests: Array[Quaternion] = []
var _hinge_free := PackedFloat32Array()
var _hips: Array[Joint] = []
var _shoulders: Array[Joint] = []
var _rows: Array[Row] = []


## What there is to know about a joint before anybody moves it. Angles in radians.
class Joint:
	var bone: int
	var rest: Quaternion
	var level: Quaternion  # its rest in the skeleton's space
	var side: float  # 1 for the left, -1 for the right
	var axis: Vector3
	var across: Vector3
	var built := 0.0  # how far it is bent at rest
	var apart := 0.0  # legs only: how far to the side they are built
	var limits: Array  # as in the tables, in degrees
	var free := 2.0  # with a rotation this near its rest (as a dot product), it is far from every limit

	## Nothing is near a limit until the bone has turned this far.
	func set_free(angle: float) -> void:
		free = cos(angle * 0.5) if angle > 0.0 else 2.0


## Bones that share limits.
class Row:
	var joints: Array[Joint] = []
	var limits: Array
	var free: float


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	if rig != _of:
		_find(rig)
	for i in _hinge_bones.size():
		var pose := rig.get_bone_pose_rotation(_hinge_bones[i])
		if absf(_hinge_rests[i].dot(pose)) < _hinge_free[i]:
			_hold(rig, _hinges[i], pose)
	for row in _rows:
		_share(rig, row)
	for joint in _hips:
		if absf(joint.rest.dot(rig.get_bone_pose_rotation(joint.bone))) < joint.free:
			_hold_hip(rig, joint)
	for joint in _shoulders:
		if absf(joint.rest.dot(rig.get_bone_pose_rotation(joint.bone))) < joint.free:
			_hold_shoulder(rig, joint)


func _find(rig: Skeleton3D) -> void:
	if is_instance_valid(_of) and _of.rest_updated.is_connected(_forget):
		_of.rest_updated.disconnect(_forget)
	_of = rig
	if not rig.rest_updated.is_connected(_forget):
		rig.rest_updated.connect(_forget)
	_hinges.clear()
	_hinge_bones.clear()
	_hinge_rests.clear()
	_hinge_free.clear()
	_hips.clear()
	_shoulders.clear()
	_rows.clear()
	for side: String in ["Left", "Right"]:
		for name: String in JOINTS:
			_add_hinge(rig, side + name, JOINTS[name], axes.get(side + name, JOINTS[name][0]), name in ["LowerArm", "LowerLeg"])
		for finger: String in ["Index", "Middle", "Ring", "Little"]:
			for name: String in FINGERS:
				_add_hinge(rig, side + finger + name, FINGERS[name], FINGERS[name][0], true)
		for name: String in THUMB:
			_add_hinge(rig, side + name, THUMB[name], THUMB[name][0], false)
		var toes := rig.find_bone(side + "Toes")
		if toes >= 0:
			_add_hinge(rig, side + "Toes", TOES, rig.get_bone_global_rest(toes).basis.get_rotation_quaternion().inverse() * (TOES[0] as Vector3), false)
		var thigh := _joint(rig, side + "UpperLeg", HIP)
		if thigh != null:
			var down := rig.get_bone_global_rest(thigh.bone).basis.y.normalized()
			thigh.built = atan2(down.z, -down.y)
			thigh.apart = atan2(thigh.side * down.x, -down.y)
			thigh.set_free(minf(_room(thigh.built, HIP[0], HIP[1], 0.1), minf(_room(thigh.apart, HIP[3], HIP[2], 0.1), _room(0.0, HIP[4], HIP[5], 0.1))))
			_hips.append(thigh)
		var arm := _joint(rig, side + "UpperArm", SHOULDER)
		if arm != null:
			var behind := asin(clampf(-(arm.level * Vector3.UP).z, -1.0, 1.0))
			arm.set_free(minf(deg_to_rad(BEHIND.min()) * 0.9 - behind, _room(0.0, SHOULDER[0], SHOULDER[1], 0.1)))
			_shoulders.append(arm)
	for name: String in ROWS:
		var row := Row.new()
		row.limits = ROWS[name]
		for bone: String in row.limits[0]:
			var joint := _joint(rig, bone, row.limits)
			if joint != null:
				row.joints.append(joint)
		row.free = deg_to_rad(row.limits.slice(1).min()) * 0.9
		_rows.append(row)


func _forget() -> void:
	_of = null


func _joint(rig: Skeleton3D, name: String, limits: Array) -> Joint:
	var bone := rig.find_bone(name)
	if bone < 0:
		return null
	var out := Joint.new()
	out.bone = bone
	out.rest = rig.get_bone_rest(bone).basis.get_rotation_quaternion()
	out.level = rig.get_bone_global_rest(bone).basis.get_rotation_quaternion()
	out.side = -1.0 if name.begins_with("Right") else 1.0
	out.limits = limits
	return out


func _add_hinge(rig: Skeleton3D, name: String, limits: Array, axis: Vector3, straight: bool) -> void:
	var joint := _joint(rig, name, limits)
	if joint == null:
		return
	joint.axis = Vector3(axis.x, 0.0, axis.z).normalized()
	joint.across = joint.axis.cross(Vector3.UP) if joint.side < 0.0 else Vector3.UP.cross(joint.axis)
	if straight:
		var before := joint.rest.inverse() * rig.get_bone_rest(joint.bone).origin.normalized()  # along the bone above it
		joint.built = before.signed_angle_to(Vector3.UP, joint.axis)
	joint.set_free(minf(_room(joint.built, limits[1], limits[2], limits[5]), _room(0.0, limits[3], limits[4], 0.1)))
	_hinges.append(joint)
	_hinge_bones.append(joint.bone)
	_hinge_rests.append(joint.rest)
	_hinge_free.append(joint.free)


## How far (radians) an angle can change either way before `_within` holds it.
static func _room(angle: float, most: float, least: float, soft: float) -> float:
	return minf(deg_to_rad(most) * (1.0 - soft) - angle, deg_to_rad(least) * (1.0 - soft) + angle)


## A bone's turn from rest, taken apart: how far it turned along itself (radians, last), and before that around which
## axis of the skeleton at rest it swung.
static func _apart(rig: Skeleton3D, joint: Joint) -> Array:
	var turn := (joint.rest.inverse() * rig.get_bone_pose_rotation(joint.bone)).normalized()
	var twist := Quaternion(0.0, turn.y, 0.0, turn.w)
	twist = twist.normalized() if twist.length_squared() > 1e-8 else Quaternion.IDENTITY
	if twist.w < 0.0:
		twist = -twist
	var swing := turn * twist.inverse()
	if swing.w < 0.0:
		swing = -swing
	var bent := swing.get_axis() * swing.get_angle() if swing.get_angle() > 1e-5 else Vector3.ZERO
	return [joint.level * bent, 2.0 * atan2(twist.y, twist.w)]


static func _together(rig: Skeleton3D, joint: Joint, bent: Vector3, twist: float) -> void:
	bent = joint.level.inverse() * bent
	var angle := bent.length()
	var swing := Quaternion(bent / angle, angle) if angle > 1e-5 else Quaternion.IDENTITY
	rig.set_bone_pose_rotation(joint.bone, (joint.rest * swing * Quaternion(Vector3.UP, twist)).normalized())


func _hold_hip(rig: Skeleton3D, joint: Joint) -> void:
	var side := joint.side
	var apart := _apart(rig, joint)
	var bent: Vector3 = apart[0]
	var front := _within(joint.built - bent.x, HIP[0], HIP[1], 0.1) - joint.built
	var spread := SPREAD * clampf(-bent.x / (PI / 2.0), 0.0, 1.0)
	var out := _within(joint.apart + side * bent.z, HIP[3] + spread, HIP[2], 0.1) - joint.apart
	var twist := side * _within(side * float(apart[1]), HIP[4], HIP[5], 0.1)
	if absf(front + bent.x) + absf(side * out - bent.z) + absf(twist - float(apart[1])) > 1e-5:
		_together(rig, joint, Vector3(-front, bent.y, side * out), twist)


func _hold_shoulder(rig: Skeleton3D, joint: Joint) -> void:
	var side := joint.side
	var apart := _apart(rig, joint)
	var twist := side * _within(side * float(apart[1]), SHOULDER[0], SHOULDER[1], 0.1)
	var bent: Vector3 = apart[0]
	var swing := Quaternion(bent.normalized(), bent.length()) if bent.length() > 1e-5 else Quaternion.IDENTITY
	var way := swing * (joint.level * Vector3.UP)
	var behind := asin(clampf(-way.z, -1.0, 1.0))
	var most: float = lerpf(BEHIND[1], BEHIND[2] if way.y > 0.0 else BEHIND[0], absf(way.y) / maxf(Vector2(way.x, way.y).length(), 1e-5))
	var held := _within(behind, most, 180.0, 0.1)
	if behind - held > 1e-5:
		var flat := Vector3(way.x, way.y, 0.0)
		flat = flat.normalized() if flat.length() > 1e-4 else Vector3.DOWN
		swing = Quaternion(way, flat * cos(held) + Vector3.FORWARD * sin(held)) * swing
		if swing.w < 0.0:
			swing = -swing
		bent = swing.get_axis() * swing.get_angle()
	elif absf(twist - float(apart[1])) < 1e-5:
		return
	_together(rig, joint, bent, twist)


## Bones in a row that together go too far all give way by the same part.
func _share(rig: Skeleton3D, row: Row) -> void:
	var all := 0.0
	for joint in row.joints:
		all += 2.0 * acos(minf(absf(joint.rest.dot(rig.get_bone_pose_rotation(joint.bone))), 1.0))
	if all < row.free:
		return
	var limits := row.limits
	var parts := row.joints.map(func(joint: Joint) -> Array: return _apart(rig, joint))
	var bent := Vector3.ZERO
	var twist := 0.0
	for part: Array in parts:
		bent += part[0]
		twist += part[1]
	var much := Vector3(_part(bent.x, limits[1], limits[2]), 1.0, _part(bent.z, limits[3], limits[3]))
	var turned := _part(twist, limits[4], limits[4])
	if much.is_equal_approx(Vector3.ONE) and is_equal_approx(turned, 1.0):
		return
	for i in row.joints.size():
		_together(rig, row.joints[i], (parts[i][0] as Vector3) * much, float(parts[i][1]) * turned)


static func _part(angle: float, most: float, least: float) -> float:
	return _within(angle, most, least, 0.1) / angle if absf(angle) > 1e-5 else 1.0


func _hold(rig: Skeleton3D, joint: Joint, pose: Quaternion) -> void:
	var turn := (joint.rest.inverse() * pose).normalized()
	# The bone turns along itself, and then bends around its own axis: a turned hand still bends towards its palm.
	var twist := Quaternion(0.0, turn.y, 0.0, turn.w)
	if twist.length_squared() < 1e-8:
		return
	twist = twist.normalized()
	var swing := twist.inverse() * turn
	if swing.w < 0.0:
		swing = -swing
	var bent := swing.get_axis() * swing.get_angle() if swing.get_angle() > 1e-5 else Vector3.ZERO
	var one := bent.dot(joint.axis)
	var other := bent.dot(joint.across)
	var limits := joint.limits
	var one_held := _within(one + joint.built, limits[1], limits[2], limits[5]) - joint.built
	var other_held := _within(other, limits[3], limits[4], 0.1)
	if absf(one_held - one) + absf(other_held - other) < 1e-5:
		return
	var held := joint.axis * one_held + joint.across * other_held
	var angle := held.length()
	var now := Quaternion(held / angle, angle) if angle > 1e-5 else Quaternion.IDENTITY
	rig.set_bone_pose_rotation(joint.bone, (joint.rest * twist * now).normalized())


## An angle (radians) held under a limit (degrees) on its side of zero.
static func _within(angle: float, most: float, least: float, soft: float) -> float:
	var limit := deg_to_rad(most if angle > 0.0 else least)
	var free := limit * (1.0 - soft)
	var over := absf(angle) - free
	return angle if over <= 0.0 else signf(angle) * (free + (limit - free) * (1.0 - exp(-over / (limit - free))))
