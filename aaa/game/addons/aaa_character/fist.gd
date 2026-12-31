class_name AaaFist
## Closes a hand to a fist as people do: the fingers curl until their tips rest on the palm, and the thumb lies across
## index and middle finger, between their first and second knuckles. For Godot's humanoid bone names, on the hands of
## `build_body.py`: the turns were worked out on a woman's and a man's so that finger and palm touch and do not cross.

## Degrees around the bones' own X axis, from how the hand is built, from the palm out.
const FINGERS := {
	"Index": [72.0, 71.0, 28.0],
	"Middle": [74.0, 77.0, 40.0],
	"Ring": [60.0, 81.0, 43.0],
	"Little": [54.0, 77.0, 41.0],
}
const THUMB := [Vector3(20.6, -34.2, 33.8), Vector3(6.2, 0.0, 0.0), Vector3(47.3, 0.0, 0.0)]  # axis times degrees


## `side` is "Left" or "Right", `much` goes from 0 for the hand as it was built to 1 for a fist.
static func close(rig: Skeleton3D, side: String, much := 1.0) -> void:
	for finger: String in FINGERS:
		for k in 3:
			_turn(rig, side + finger + ["Proximal", "Intermediate", "Distal"][k], Vector3(FINGERS[finger][k], 0.0, 0.0), much)
	for k in 3:
		var turn: Vector3 = THUMB[k]
		if side == "Right":  # the other hand's mirror image
			turn = Vector3(turn.x, -turn.y, -turn.z)
		_turn(rig, side + ["ThumbMetacarpal", "ThumbProximal", "ThumbDistal"][k], turn, much)


static func _turn(rig: Skeleton3D, name: String, turn: Vector3, much: float) -> void:
	var bone := rig.find_bone(name)
	if bone >= 0:
		var rest := rig.get_bone_rest(bone).basis.get_rotation_quaternion()
		rig.set_bone_pose_rotation(bone, rest * Quaternion(turn.normalized(), deg_to_rad(turn.length()) * much))
