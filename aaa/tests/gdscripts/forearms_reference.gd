## The plain version of this helper, from before it looked rests up once: what helpers_same.gd compares it with. When the
## add-on's changes what it does, change it here too.
extends SkeletonModifier3D
## Shares out the turn of a hand along the forearm, as the two bones in it do: none at the elbow, all of it at the wrist.
## Without it the skin wrings itself out at one of the two. The hand stays where the pose has it. For skeletons with twist
## bones (`LeftLowerArmTwist1` and on, as `build_body.py` makes them), before `PoseDriver3D`.

## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false

var _bones := {}  # for each side: the forearm, the hand and the twist bones
var _of: Skeleton3D


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	if rig != _of:
		_find(rig)
	for side: String in _bones:
		_share(rig, _bones[side])


func _find(rig: Skeleton3D) -> void:
	_of = rig
	_bones.clear()
	for side: String in ["Left", "Right"]:
		var found := PackedInt32Array([rig.find_bone(side + "LowerArm"), rig.find_bone(side + "Hand")])
		while rig.find_bone("%sLowerArmTwist%d" % [side, found.size() - 1]) >= 0:
			found.append(rig.find_bone("%sLowerArmTwist%d" % [side, found.size() - 1]))
		if found[0] >= 0 and found[1] >= 0 and found.size() > 2:
			_bones[side] = found


func _share(rig: Skeleton3D, bones: PackedInt32Array) -> void:
	var rest := rig.get_bone_rest(bones[0]).basis.get_rotation_quaternion()
	var pose := rig.get_bone_pose_rotation(bones[0])
	var hand := rig.get_bone_pose_rotation(bones[1])
	var hand_rest := rig.get_bone_rest(bones[1]).basis.get_rotation_quaternion()
	var axis := rig.get_bone_pose_position(bones[1]).normalized()  # to the wrist, which is a little beside the bone's Y
	# What the forearm turns along itself goes to the hand, so that the elbow only bends.
	var own := _along(rest.inverse() * pose, axis)
	if absf(own) > 1e-5:
		rig.set_bone_pose_rotation(bones[0], pose * Quaternion(axis, -own))
		rig.set_bone_pose_rotation(bones[1], Quaternion(axis, own) * hand)
	var turn := own + _along(hand * hand_rest.inverse(), axis)
	for i in range(2, bones.size()):
		var part := Quaternion(axis, turn * (i - 1.0) / (bones.size() - 2.0))
		rig.set_bone_pose_rotation(bones[i], part * rig.get_bone_rest(bones[i]).basis.get_rotation_quaternion())


## How far a rotation turns around an axis, from -PI to PI.
static func _along(turn: Quaternion, axis: Vector3) -> float:
	return wrapf(2.0 * atan2(Vector3(turn.x, turn.y, turn.z).dot(axis), turn.w), -PI, PI)
