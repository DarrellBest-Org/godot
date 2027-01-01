class_name AaaForearms
extends SkeletonModifier3D
## Shares out the turn of a hand along the forearm, as the two bones in it do: none at the elbow, all of it at the wrist.
## Without it the skin wrings itself out at one of the two. The hand stays where the pose has it. For skeletons with twist
## bones (`LeftLowerArmTwist1` and on, as `build_body.py` makes them), before `PoseDriver3D`.

## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false

var _arms: Array[Arm] = []
var _of: Skeleton3D


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	if rig != _of:
		_find(rig)
	for arm in _arms:
		_share(rig, arm)


## Looks everything up that does not change from frame to frame, again when the rest pose does.
func _find(rig: Skeleton3D) -> void:
	if is_instance_valid(_of) and _of.rest_updated.is_connected(_forget):
		_of.rest_updated.disconnect(_forget)
	_of = rig
	if not rig.rest_updated.is_connected(_forget):
		rig.rest_updated.connect(_forget)
	_arms.clear()
	for name: String in ["Left", "Right"]:
		var arm := Arm.new()
		arm.fore = rig.find_bone(name + "LowerArm")
		arm.hand = rig.find_bone(name + "Hand")
		while rig.find_bone("%sLowerArmTwist%d" % [name, arm.twists.size() + 1]) >= 0:
			arm.twists.append(rig.find_bone("%sLowerArmTwist%d" % [name, arm.twists.size() + 1]))
			arm.rests.append(rig.get_bone_rest(arm.twists[-1]).basis.get_rotation_quaternion())
		if arm.fore >= 0 and arm.hand >= 0 and not arm.twists.is_empty():
			arm.fore_back = rig.get_bone_rest(arm.fore).basis.get_rotation_quaternion().inverse()
			arm.hand_back = rig.get_bone_rest(arm.hand).basis.get_rotation_quaternion().inverse()
			_arms.append(arm)


func _forget() -> void:
	_of = null


func _share(rig: Skeleton3D, arm: Arm) -> void:
	var pose := rig.get_bone_pose_rotation(arm.fore)
	var hand := rig.get_bone_pose_rotation(arm.hand)
	var axis := rig.get_bone_pose_position(arm.hand).normalized()  # to the wrist, which is a little beside the bone's Y
	# What the forearm turns along itself goes to the hand, so that the elbow only bends.
	var own := _along(arm.fore_back * pose, axis)
	if absf(own) > 1e-5:
		rig.set_bone_pose_rotation(arm.fore, pose * Quaternion(axis, -own))
		rig.set_bone_pose_rotation(arm.hand, Quaternion(axis, own) * hand)
	var turn := (own + _along(hand * arm.hand_back, axis)) / arm.twists.size()
	for i in arm.twists.size():
		rig.set_bone_pose_rotation(arm.twists[i], Quaternion(axis, turn * (i + 1.0)) * arm.rests[i])


## How far a rotation turns around an axis, from -PI to PI.
static func _along(turn: Quaternion, axis: Vector3) -> float:
	return wrapf(2.0 * atan2(Vector3(turn.x, turn.y, turn.z).dot(axis), turn.w), -PI, PI)


## The bones of one arm, and how they are turned at rest: of forearm and hand the way back from there.
class Arm:
	var fore: int
	var hand: int
	var twists := PackedInt32Array()
	var rests: Array[Quaternion] = []
	var fore_back: Quaternion
	var hand_back: Quaternion
