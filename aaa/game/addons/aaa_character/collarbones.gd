class_name AaaCollarbones
extends SkeletonModifier3D
## Lifts the collarbones and draws them back as the arms rise, and lets them down as the arms hang, as in people, for
## poses that only turn the upper arms. The arms keep pointing where the pose points them, and what a pose moves the
## collarbones itself counts. Works on Godot's humanoid bone names, before `PoseDriver3D`.
##
## The angles are averages measured in people: 6 degrees up and 16 back with the arm at 120 (pins in the bones, Ludewig et
## al. 2009, doi:10.2106/JBJS.G.01483), about 10 up over the whole way, where the shoulder blade has turned by 50 (McClure et al.
## 2001, doi:10.1067/mse.2001.112954). The blade has no bone of its own here. What it does to the arm is that the joint, which
## hangs under the end of the collarbone, swings outwards and up: without that, raised arms pull the shoulders in to the neck.
##
## The upper back straightens with them and carries the chest up: by 11 to 13 degrees with both arms all the way up (Edmondston et
## al. 2012, X-rays and photographs), two thirds of it in its lower half.

const TOP := 150.0  # degrees between arm and trunk at which the collarbone has gone all the way

@export_range(0.0, 45.0, 0.1, "degrees") var lift := 10.0
@export_range(0.0, 45.0, 0.1, "degrees") var back := 15.0
## How far they go down from where the body was built, by when the arms hang straight down.
@export_range(0.0, 20.0, 0.1, "degrees") var drop := 3.0
## Halfway up, an arm raised to the side draws the collarbone back further than one raised to the front: half of the
## difference.
@export_range(0.0, 20.0, 0.1, "degrees") var side_and_front := 7.5
## How far the shoulder blade turns up under the end of the collarbone.
@export_range(0.0, 60.0, 0.1, "degrees") var blade := 50.0
## How far under that end the arm's joint is.
@export_range(0.0, 0.1, 0.001, "suffix:m") var below := 0.035
## How far the upper back straightens with both arms up; with one, half as far. The head stays level.
@export_range(0.0, 30.0, 0.1, "degrees") var straighten := 11.0
## Set by `AaaBody` for somebody far away: it does nothing then, and `active` and `influence` stay as they were set.
var resting := false

var _of: Skeleton3D  # whose bones these are: for each side the collarbone and the upper arm
var _bones := PackedInt32Array()
var _back := PackedInt32Array()  # the two bones of the upper back, or one, and the neck


func _process_modification_with_delta(_delta: float) -> void:
	if resting:
		return
	var rig := get_skeleton()
	if rig == null:
		return
	if rig != _of or _bones[0] < 0:
		_of = rig
		_bones = PackedInt32Array(["LeftShoulder", "LeftUpperArm", "RightShoulder", "RightUpperArm"].map(rig.find_bone))
		_back = PackedInt32Array(["Chest", "UpperChest", "Neck"].map(rig.find_bone))
	_straighten(rig)
	for i in 2:
		var collarbone := _bones[2 * i]
		var arm := _bones[2 * i + 1]
		if collarbone >= 0 and arm >= 0 and rig.get_bone_parent(arm) == collarbone:
			_move(rig, collarbone, arm)


## Turns the upper back, and the arms and the neck against it, so that they point where they did.
func _straighten(rig: Skeleton3D) -> void:
	var holds := rig.get_bone_parent(_bones[0]) if _bones[0] >= 0 else -1
	if straighten == 0.0 or holds < 0 or _back[0] < 0 or not holds in [_back[0], _back[1]]:
		return
	var above := rig.get_bone_global_rest(holds).basis.get_rotation_quaternion()
	var way := 0.0
	for i in 2:
		if _bones[2 * i] >= 0 and _bones[2 * i + 1] >= 0:
			var turned := rig.get_bone_pose_rotation(_bones[2 * i]) * rig.get_bone_pose_rotation(_bones[2 * i + 1])
			var built := rig.get_bone_global_rest(_bones[2 * i + 1]).basis.get_rotation_quaternion() * Vector3.UP
			var from := rad_to_deg(Vector3.DOWN.angle_to(built))
			way += 0.5 * clampf((rad_to_deg(Vector3.DOWN.angle_to(above * turned * Vector3.UP)) - from) / (TOP - from), 0.0, 1.0)
	if way == 0.0:
		return
	var whole := Quaternion.IDENTITY  # what the two do together, in the space of the one that holds the arms
	for i in (1 if holds == _back[0] else 2):
		var bone := _back[i]
		var level := rig.get_bone_global_rest(bone).basis.get_rotation_quaternion()
		var now := rig.get_bone_pose_rotation(bone)
		var own := level * rig.get_bone_rest(bone).basis.get_rotation_quaternion().inverse() * now * level.inverse()
		var share := 1.0 if holds == _back[0] else [0.65, 0.35][i] as float
		# As with the collarbones, what the pose does itself counts.
		var by := maxf(deg_to_rad(straighten * share * way) - maxf(-own.get_euler().x, 0.0), 0.0)
		var turn := level.inverse() * Quaternion(Vector3.RIGHT, -by) * level
		rig.set_bone_pose_rotation(bone, now * turn)
		var next := rig.get_bone_pose_rotation(_back[1]) if i == 0 and holds != _back[0] else Quaternion.IDENTITY
		whole = next.inverse() * turn * next if i == 0 else whole * turn
	var against := whole.inverse()
	if _back[2] >= 0 and rig.get_bone_parent(_back[2]) == holds:
		rig.set_bone_pose_rotation(_back[2], against * rig.get_bone_pose_rotation(_back[2]))
	for i in 2:
		if _bones[2 * i] >= 0 and _bones[2 * i + 1] >= 0:
			var collarbone := rig.get_bone_pose_rotation(_bones[2 * i])
			var arm := rig.get_bone_pose_rotation(_bones[2 * i + 1])
			rig.set_bone_pose_rotation(_bones[2 * i + 1], collarbone.inverse() * against * collarbone * arm)


func _move(rig: Skeleton3D, collarbone: int, arm: int) -> void:
	var now := rig.get_bone_pose_rotation(collarbone)
	var rest := rig.get_bone_rest(collarbone).basis.get_rotation_quaternion()
	# Everything in the space of the bone that holds the collarbone, with its own directions at rest.
	var chest := rig.get_bone_parent(collarbone)
	var level := rig.get_bone_global_rest(chest).basis.get_rotation_quaternion() if chest >= 0 else Quaternion.IDENTITY
	var arm_now := now * rig.get_bone_pose_rotation(arm)
	var built := level * rest * rig.get_bone_rest(arm).basis.get_rotation_quaternion() * Vector3.UP
	var points := level * arm_now * Vector3.UP  # along the arm
	var from := rad_to_deg(Vector3.DOWN.angle_to(built))
	var way := clampf((rad_to_deg(Vector3.DOWN.angle_to(points)) - from) / (TOP - from), 0.0, 1.0)
	var fall := clampf(1.0 - rad_to_deg(Vector3.DOWN.angle_to(points)) / maxf(from, 1.0), 0.0, 1.0)
	if way == 0.0 and fall == 0.0:
		return
	var flat := Vector2(points.x, points.z)
	var forward := clampf(points.z / maxf(flat.length(), 0.001), 0.0, 1.0) * smoothstep(0.0, 0.3, flat.length())
	# What the pose does not do itself: it never adds to a collarbone that is there already, and it cannot jump.
	var at_rest := level * rest * Vector3.UP
	var line := level * now * Vector3.UP  # along the collarbone
	var outward := signf(at_rest.x)
	var own_up := asin(clampf(line.y, -1.0, 1.0)) - asin(clampf(at_rest.y, -1.0, 1.0))
	var own_back := atan2(-line.z, line.x * outward) - atan2(-at_rest.z, at_rest.x * outward)
	var up_by := maxf(deg_to_rad(lift * way) - maxf(own_up, 0.0), 0.0)
	var back_by := deg_to_rad(back * way + side_and_front * (1.0 - 2.0 * forward) * sin(PI * way))
	back_by = maxf(back_by - maxf(own_back, 0.0), 0.0)
	up_by -= maxf(deg_to_rad(drop * fall) - maxf(-own_up, 0.0), 0.0)
	var turn := Quaternion(Vector3.UP, outward * back_by) * Quaternion(Vector3.BACK, outward * up_by)
	var moved := level.inverse() * turn * level * now
	rig.set_bone_pose_rotation(collarbone, moved)
	rig.set_bone_pose_rotation(arm, moved.inverse() * arm_now)
	var by := deg_to_rad(blade * way)
	var swung := turn * Vector3(outward * sin(by), 1.0 - cos(by), 0.0) * below
	rig.set_bone_pose_position(arm, rig.get_bone_pose_position(arm) + (level * moved).inverse() * swung)
