class_name AaaJointLimits
extends SkeletonModifier3D
## Keeps wrists, elbows, fingers, knees and ankles within what the joints of people allow. Poses and animations made on other
## skeletons often fold them further, and skin cannot look right in a pose that no one can take. A joint gives way softly:
## the last degrees to the limit are used up slowly. For Godot's humanoid bone names, first of all modifiers.
##
## Degrees. Elbow, knee and ankle: averages of healthy adults aged 20 to 44 (Soucie et al. 2011, CDC,
## doi:10.1111/j.1365-2516.2010.02399.x), and more where body weight adds to it: a deep squat closes the knee further, and
## a running foot bends up by over 40 with its arch. Wrist: 70 to 85 down and 60 to 75 up (Neumann, Kinesiology of the
## Musculoskeletal System); daily life needs no more than 54 and 60 (Ryu et al. 1991, doi:10.1016/0363-5023(91)90006-W).
## None of them touches what recorded people do: walks, runs, turns and crouches come through as they are.
##
## Elbow, knee and fingers count from a straight limb, however the skeleton was built; hand and foot from how they were built.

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

## The axes on this body, by the bones' names.
var axes := {}


func _process_modification_with_delta(_delta: float) -> void:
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
