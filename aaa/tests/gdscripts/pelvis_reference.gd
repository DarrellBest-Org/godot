## The plain version of this helper, from before it looked rests up once: what helpers_same.gd compares it with. When the
## add-on's changes what it does, change it here too.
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


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	if rig != _of or _bones[0] < 0:
		_of = rig
		_bones = PackedInt32Array(["Hips", "Spine", "Chest", "LeftUpperLeg", "RightUpperLeg"].map(rig.find_bone))
	var hips := _bones[0]
	var spine := _bones[1]
	var chest := _bones[2]
	var legs: Array[int] = [_bones[3], _bones[4]]
	if hips < 0 or spine < 0 or legs[0] < 0 or legs[1] < 0 or rig.get_bone_parent(spine) != hips:
		return
	var upper := chest if chest >= 0 and rig.get_bone_parent(chest) == spine else spine
	var trunk := _turned(rig, upper)  # what the trunk has turned from how it was built
	var up := [0.0, 0.0]
	for k in 2:
		var thigh := trunk.inverse() * _turned(rig, legs[k]) * Vector3.DOWN
		# Straight to the side is not to the front: only what lies in the plane of a step counts.
		up[k] = maxf(atan2(thigh.z, -thigh.y), 0.0) * smoothstep(0.0, 0.5, Vector2(thigh.y, thigh.z).length())
	var pelvis := trunk.inverse() * _turned(rig, hips)
	var own := -2.0 * atan2(pelvis.x, pelvis.w)
	var roll := minf(share * maxf(up[0], up[1]), deg_to_rad(most)) - maxf(wrapf(own, -PI, PI), 0.0)
	if roll <= 1e-5:
		return
	var kept := {}
	for bone: int in [upper, legs[0], legs[1]]:
		kept[bone] = rig.get_bone_global_pose(bone)
	var turn := Quaternion(trunk * Vector3.RIGHT, -roll)
	var middle: Vector3 = (kept[legs[0]].origin + kept[legs[1]].origin) / 2.0  # it turns on the heads of the thigh bones
	var was := rig.get_bone_global_pose(hips)
	var back := rig.get_bone_global_pose(spine).basis.get_rotation_quaternion()
	_put(rig, hips, turn * was.basis.get_rotation_quaternion())
	var parent := rig.get_bone_parent(hips)
	var origin := middle + turn * (was.origin - middle)
	rig.set_bone_pose_position(hips, (rig.get_bone_global_pose(parent).affine_inverse() * origin) if parent >= 0 else origin)
	if upper != spine:  # the lower back rounds over more than one joint
		_put(rig, spine, Quaternion.IDENTITY.slerp(turn, 0.5) * back)
	for bone: int in kept:
		_put(rig, bone, kept[bone].basis.get_rotation_quaternion())


static func _turned(rig: Skeleton3D, bone: int) -> Quaternion:
	return (rig.get_bone_global_pose(bone).basis.get_rotation_quaternion() * rig.get_bone_global_rest(bone).basis.get_rotation_quaternion().inverse()).normalized()


## Gives a bone a direction in the skeleton's space.
static func _put(rig: Skeleton3D, bone: int, way: Quaternion) -> void:
	var parent := rig.get_bone_parent(bone)
	var above := rig.get_bone_global_pose(parent).basis.get_rotation_quaternion() if parent >= 0 else Quaternion.IDENTITY
	rig.set_bone_pose_rotation(bone, (above.inverse() * way).normalized())
