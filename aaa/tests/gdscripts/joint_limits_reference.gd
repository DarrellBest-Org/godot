## AaaJointLimits as it was before it learned to skip joints that are far from their limits and to look rests up once:
## what joint_limits_same.gd compares it with. When a limit changes in the add-on, change it here too.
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

## The axes on this body, by the bones' names.
var axes := {}
## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	for joint: String in JOINTS:
		for side: String in ["Left", "Right"]:
			var bone := rig.find_bone(side + joint)
			if bone >= 0:
				_hold(rig, bone, JOINTS[joint], axes.get(side + joint, JOINTS[joint][0]), side == "Right", joint in ["LowerArm", "LowerLeg"])
	for finger: String in ["Index", "Middle", "Ring", "Little"]:
		for joint: String in FINGERS:
			for side: String in ["Left", "Right"]:
				var bone := rig.find_bone(side + finger + joint)
				if bone >= 0:
					_hold(rig, bone, FINGERS[joint], FINGERS[joint][0], side == "Right", true)
	for row: String in ROWS:
		_share(rig, ROWS[row])
	for side: String in ["Left", "Right"]:
		var right := side == "Right"
		for joint: String in THUMB:
			var bone := rig.find_bone(side + joint)
			if bone >= 0:
				_hold(rig, bone, THUMB[joint], THUMB[joint][0], right, false)
		var toes := rig.find_bone(side + "Toes")
		if toes >= 0:
			_hold(rig, toes, TOES, rig.get_bone_global_rest(toes).basis.get_rotation_quaternion().inverse() * (TOES[0] as Vector3), right, false)
		var thigh := rig.find_bone(side + "UpperLeg")
		if thigh >= 0:
			_hold_hip(rig, thigh, -1.0 if right else 1.0)
		var arm := rig.find_bone(side + "UpperArm")
		if arm >= 0:
			_hold_shoulder(rig, arm, -1.0 if right else 1.0)


## A bone's turn from rest, taken apart: how far it turned along itself (radians, last), and before that around which
## axis of the skeleton at rest it swung.
static func _apart(rig: Skeleton3D, bone: int) -> Array:
	var turn := (rig.get_bone_rest(bone).basis.get_rotation_quaternion().inverse() * rig.get_bone_pose_rotation(bone)).normalized()
	var twist := Quaternion(0.0, turn.y, 0.0, turn.w)
	twist = twist.normalized() if twist.length_squared() > 1e-8 else Quaternion.IDENTITY
	if twist.w < 0.0:
		twist = -twist
	var swing := turn * twist.inverse()
	if swing.w < 0.0:
		swing = -swing
	var bent := swing.get_axis() * swing.get_angle() if swing.get_angle() > 1e-5 else Vector3.ZERO
	return [rig.get_bone_global_rest(bone).basis.get_rotation_quaternion() * bent, 2.0 * atan2(twist.y, twist.w)]


static func _together(rig: Skeleton3D, bone: int, bent: Vector3, twist: float) -> void:
	bent = rig.get_bone_global_rest(bone).basis.get_rotation_quaternion().inverse() * bent
	var angle := bent.length()
	var swing := Quaternion(bent / angle, angle) if angle > 1e-5 else Quaternion.IDENTITY
	var rest := rig.get_bone_rest(bone).basis.get_rotation_quaternion()
	rig.set_bone_pose_rotation(bone, (rest * swing * Quaternion(Vector3.UP, twist)).normalized())


func _hold_hip(rig: Skeleton3D, bone: int, side: float) -> void:
	var apart := _apart(rig, bone)
	var bent: Vector3 = apart[0]
	var down := rig.get_bone_global_rest(bone).basis.y.normalized()
	var built := Vector2(atan2(down.z, -down.y), atan2(side * down.x, -down.y))  # legs are built apart
	var front := _within(built.x - bent.x, HIP[0], HIP[1], 0.1) - built.x
	var spread := SPREAD * clampf(-bent.x / (PI / 2.0), 0.0, 1.0)
	var out := _within(built.y + side * bent.z, HIP[3] + spread, HIP[2], 0.1) - built.y
	var twist := side * _within(side * float(apart[1]), HIP[4], HIP[5], 0.1)
	if absf(front + bent.x) + absf(side * out - bent.z) + absf(twist - float(apart[1])) > 1e-5:
		_together(rig, bone, Vector3(-front, bent.y, side * out), twist)


func _hold_shoulder(rig: Skeleton3D, bone: int, side: float) -> void:
	var apart := _apart(rig, bone)
	var twist := side * _within(side * float(apart[1]), SHOULDER[0], SHOULDER[1], 0.1)
	var bent: Vector3 = apart[0]
	var swing := Quaternion(bent.normalized(), bent.length()) if bent.length() > 1e-5 else Quaternion.IDENTITY
	var way := swing * rig.get_bone_global_rest(bone).basis.y.normalized()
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
	_together(rig, bone, bent, twist)


## Bones in a row that together go too far all give way by the same part.
func _share(rig: Skeleton3D, row: Array) -> void:
	var bones := (row[0] as Array).map(func(name: String) -> int: return rig.find_bone(name)).filter(func(bone: int) -> bool: return bone >= 0)
	var parts := bones.map(func(bone: int) -> Array: return _apart(rig, bone))
	var bent := Vector3.ZERO
	var twist := 0.0
	for part: Array in parts:
		bent += part[0]
		twist += part[1]
	var much := Vector3(_part(bent.x, row[1], row[2]), 1.0, _part(bent.z, row[3], row[3]))
	var turned := _part(twist, row[4], row[4])
	if much.is_equal_approx(Vector3.ONE) and is_equal_approx(turned, 1.0):
		return
	for i in bones.size():
		_together(rig, bones[i], (parts[i][0] as Vector3) * much, float(parts[i][1]) * turned)


static func _part(angle: float, most: float, least: float) -> float:
	return _within(angle, most, least, 0.1) / angle if absf(angle) > 1e-5 else 1.0


func _hold(rig: Skeleton3D, bone: int, joint: Array, axis: Vector3, mirrored: bool, straight: bool) -> void:
	var rest := rig.get_bone_rest(bone).basis.get_rotation_quaternion()
	var turn := (rest.inverse() * rig.get_bone_pose_rotation(bone)).normalized()
	# The bone turns along itself, and then bends around its own axis: a turned hand still bends towards its palm.
	var twist := Quaternion(0.0, turn.y, 0.0, turn.w)
	if twist.length_squared() < 1e-8:
		return
	twist = twist.normalized()
	var swing := twist.inverse() * turn
	if swing.w < 0.0:
		swing = -swing
	axis = Vector3(axis.x, 0.0, axis.z).normalized()
	var across := axis.cross(Vector3.UP) if mirrored else Vector3.UP.cross(axis)
	var bent := swing.get_axis() * swing.get_angle() if swing.get_angle() > 1e-5 else Vector3.ZERO
	var built := 0.0
	if straight:
		var before := rest.inverse() * rig.get_bone_rest(bone).origin.normalized()  # along the bone above it
		built = before.signed_angle_to(Vector3.UP, axis)
	var one := bent.dot(axis)
	var other := bent.dot(across)
	var one_held := _within(one + built, joint[1], joint[2], joint[5]) - built
	var other_held := _within(other, joint[3], joint[4], 0.1)
	if absf(one_held - one) + absf(other_held - other) < 1e-5:
		return
	var held := axis * one_held + across * other_held
	var angle := held.length()
	var now := Quaternion(held / angle, angle) if angle > 1e-5 else Quaternion.IDENTITY
	rig.set_bone_pose_rotation(bone, (rest * twist * now).normalized())


## An angle (radians) held under a limit (degrees) on its side of zero.
static func _within(angle: float, most: float, least: float, soft: float) -> float:
	var limit := deg_to_rad(most if angle > 0.0 else least)
	var free := limit * (1.0 - soft)
	var over := absf(angle) - free
	return angle if over <= 0.0 else signf(angle) * (free + (limit - free) * (1.0 - exp(-over / (limit - free))))
