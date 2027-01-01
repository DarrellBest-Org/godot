class_name AaaPelvis
extends SkeletonModifier3D
## Rolls the pelvis along with a raised thigh and lets the lower back round to make up for it, as in people, for poses
## that only turn the legs. Buttock and thigh then move as one: the leg is not hinged onto a pelvis that stands still. Legs
## and chest keep the direction that the pose gives them, and what a pose rolls the pelvis itself counts. Works on Godot's
## humanoid bone names, before `PoseDriver3D`.
##
## Measured in people: from the first degree to the last the pelvis does 18% of raising one leg while standing (Murray et
## al. 2002), and between 13% and 35% over all studies, more with a straight knee (review: Bohannon and Bass 2017,
## PMC5702843).

@export_range(0.0, 0.5, 0.01) var share := 0.18
## The most that it rolls (degrees).
@export_range(0.0, 45.0, 0.1, "degrees") var most := 25.0
## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false

var _of: Skeleton3D  # whose bones these are: hips, spine, chest and thighs
var _bones := PackedInt32Array()
var _built: Array[Quaternion] = []  # back from how each of them is turned at rest


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	if rig != _of or _bones[0] < 0:
		_find(rig)
	var hips := _bones[0]
	var spine := _bones[1]
	var chest := _bones[2]
	var left := _bones[3]
	var right := _bones[4]
	if hips < 0 or spine < 0 or left < 0 or right < 0 or rig.get_bone_parent(spine) != hips:
		return
	var upper := chest if chest >= 0 and rig.get_bone_parent(chest) == spine else spine
	var trunk := _turned(rig, upper, _built[1] if upper == spine else _built[2])  # what the trunk has turned from how it was built
	var from_trunk := trunk.inverse()
	var up := 0.0
	for k: int in [3, 4]:
		var thigh := from_trunk * _turned(rig, _bones[k], _built[k]) * Vector3.DOWN
		# Straight to the side is not to the front: only what lies in the plane of a step counts.
		up = maxf(up, atan2(thigh.z, -thigh.y) * smoothstep(0.0, 0.5, Vector2(thigh.y, thigh.z).length()))
	var pelvis := from_trunk * _turned(rig, hips, _built[0])
	var own := -2.0 * atan2(pelvis.x, pelvis.w)
	var roll := minf(share * up, deg_to_rad(most)) - maxf(wrapf(own, -PI, PI), 0.0)
	if roll <= 1e-5:
		return
	var upper_was := rig.get_bone_global_pose(upper).basis.get_rotation_quaternion()
	var left_was := rig.get_bone_global_pose(left)
	var right_was := rig.get_bone_global_pose(right)
	var turn := Quaternion(trunk * Vector3.RIGHT, -roll)
	var middle := (left_was.origin + right_was.origin) / 2.0  # it turns on the heads of the thigh bones
	var was := rig.get_bone_global_pose(hips)
	var back := rig.get_bone_global_pose(spine).basis.get_rotation_quaternion()
	var parent := rig.get_bone_parent(hips)
	var above := rig.get_bone_global_pose(parent) if parent >= 0 else Transform3D.IDENTITY
	var hips_now := turn * was.basis.get_rotation_quaternion()
	rig.set_bone_pose_rotation(hips, (above.basis.get_rotation_quaternion().inverse() * hips_now).normalized())
	rig.set_bone_pose_position(hips, above.affine_inverse() * (middle + turn * (was.origin - middle)))
	var from_hips := hips_now.inverse()
	if upper != spine:  # the lower back rounds over more than one joint
		var spine_now := Quaternion.IDENTITY.slerp(turn, 0.5) * back
		rig.set_bone_pose_rotation(spine, (from_hips * spine_now).normalized())
		rig.set_bone_pose_rotation(upper, (spine_now.inverse() * upper_was).normalized())
	else:
		rig.set_bone_pose_rotation(upper, (from_hips * upper_was).normalized())
	_put(rig, left, left_was.basis.get_rotation_quaternion(), hips, from_hips)
	_put(rig, right, right_was.basis.get_rotation_quaternion(), hips, from_hips)


## Looks everything up that does not change from frame to frame, again when the rest pose does.
func _find(rig: Skeleton3D) -> void:
	if is_instance_valid(_of) and _of.rest_updated.is_connected(_forget):
		_of.rest_updated.disconnect(_forget)
	_of = rig
	if not rig.rest_updated.is_connected(_forget):
		rig.rest_updated.connect(_forget)
	_bones = PackedInt32Array(["Hips", "Spine", "Chest", "LeftUpperLeg", "RightUpperLeg"].map(rig.find_bone))
	_built.clear()
	for bone in _bones:
		_built.append(rig.get_bone_global_rest(bone).basis.get_rotation_quaternion().inverse() if bone >= 0 else Quaternion.IDENTITY)


func _forget() -> void:
	_of = null


static func _turned(rig: Skeleton3D, bone: int, built: Quaternion) -> Quaternion:
	return (rig.get_bone_global_pose(bone).basis.get_rotation_quaternion() * built).normalized()


## Gives a thigh a direction in the skeleton's space.
static func _put(rig: Skeleton3D, bone: int, way: Quaternion, hips: int, from_hips: Quaternion) -> void:
	var parent := rig.get_bone_parent(bone)
	var back := from_hips if parent == hips else rig.get_bone_global_pose(parent).basis.get_rotation_quaternion().inverse()
	rig.set_bone_pose_rotation(bone, (back * way).normalized())
