class_name AaaDrawnPoses
extends RefCounted
## The bones of a skeleton as they are drawn. A `Skeleton3D` gives its bones back to the animation once its modifiers have
## run and the skin is drawn, so whoever asks it later in the frame does not see what `AaaSolidBody`, `AaaCollarbones` and
## the others did.

var _skeleton: Skeleton3D
var _poses: Array[Transform3D] = []


func _init(skeleton: Skeleton3D) -> void:
	_skeleton = skeleton
	_skeleton.skeleton_updated.connect(_keep)


func _keep() -> void:
	_poses.resize(_skeleton.get_bone_count())
	for bone in _poses.size():
		_poses[bone] = _skeleton.get_bone_global_pose(bone)


## Where a bone was last drawn, in the skeleton's space.
func pose(bone: int) -> Transform3D:
	return _poses[bone] if bone < _poses.size() else _skeleton.get_bone_global_pose(bone)
