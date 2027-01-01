extends SceneTree
## Writes down where the engine has the skin of a body and what it wears, in many poses, so that `blender/character/pierced.py` can say
## whether one goes through the other. It takes the meshes as they are drawn: bones, blend shapes, helpers and all.
##
##   godot --headless --path <project> --script res://addons/aaa_character/through_check.gd -- <body folder> <worn> <out folder>

## Name, what the left and right arm turn forward and then up to the side from how they hang, in degrees.
const POSES := [["hangs", 0, 0], ["level", 0, 90], ["halfway", 0, 45], ["up", 0, 150], ["front", 90, 0], ["front_up", 150, 0], ["oblique", 50, 60], ["behind", -35, 10]]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 3:
		push_error("usage: through_check.gd -- <body folder> <worn> <out folder>")
		return quit(1)
	var body := AaaBody.from(args[0])
	root.add_child(body)
	body.set_process(false)
	body.fixed_level = 1
	body.wear("suit")
	body.wear(args[1], &"top")
	body.show_level(1)
	var rig := body.skeleton
	var worn: MeshInstance3D = AaaWardrobe.all_in(body.wardrobe.worn(&"top"), "MeshInstance3D")[0]
	var suit: MeshInstance3D = AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D")[0]
	var both := {"worn": worn, "skin": body.skin, "suit": suit}
	# Whole, also where clothes hide it, and then which of its triangles are still drawn.
	_save(args[2].path_join("worn"), worn.mesh)
	_save(args[2].path_join("skin"), body._levels[0].mesh)
	_save(args[2].path_join("suit"), body._whole.get(suit, suit.mesh))
	for what: String in ["skin", "suit"]:
		var faces := PackedInt32Array()
		var before := 0
		for surface in both[what].mesh.get_surface_count():
			var arrays: Array = both[what].mesh.surface_get_arrays(surface)
			for index: int in arrays[Mesh.ARRAY_INDEX]:
				faces.append(index + before)
			before += arrays[Mesh.ARRAY_VERTEX].size()
		FileAccess.open(args[2].path_join(what + ".drawn"), FileAccess.WRITE).store_buffer(faces.to_byte_array())
	var poses := {}
	var now := {}
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	rig.skeleton_updated.connect(func() -> void:  # the helpers have been at it; afterwards their work is taken back
		for what: String in both:
			now[what] = _posed(both[what], rig))
	for pose: Array in POSES:
		for frame in 30:  # held for half a second, until the helpers have come to rest
			for side: String in ["Left", "Right"]:
				_point(rig, side, pose[1], pose[2])
			rig.advance(1.0 / 60.0)
			await process_frame
		poses[pose[0]] = now.duplicate()
	FileAccess.open(args[2].path_join("poses.json"), FileAccess.WRITE).store_string(JSON.stringify(poses))
	print("BUILD THROUGH ", JSON.stringify(poses.keys()))
	quit(0)


## The shortest way from how an arm is built. Arms of people who reach out hardly turn about themselves more than that:
## 4 to 12 degrees in the recorded movements of tests/data/motion_matching, where arms go up to 70 degrees forward.
func _point(rig: Skeleton3D, side: String, ahead: float, aside: float) -> void:
	var arm := rig.find_bone(side + "UpperArm")
	var rest := rig.get_bone_global_rest(arm)
	var along := (rig.get_bone_global_rest(rig.find_bone(side + "LowerArm")).origin - rest.origin).normalized()
	var out := deg_to_rad(aside if side == "Left" else -aside)
	var to := Vector3.DOWN.rotated(Vector3.BACK, out).rotated(Vector3.LEFT, deg_to_rad(ahead))
	var above := rig.get_bone_global_rest(rig.get_bone_parent(arm)).basis.get_rotation_quaternion()
	rig.set_bone_pose_rotation(arm, above.inverse() * Quaternion(along, to) * rest.basis.get_rotation_quaternion())


## What the engine skins a mesh with in the pose of now: a matrix for each bind (rows of 4), and how much of each blend shape.
func _posed(mesh: MeshInstance3D, rig: Skeleton3D) -> Dictionary:
	var bones := []
	for i in mesh.skin.get_bind_count():
		var name := mesh.skin.get_bind_name(i)
		var bone := rig.find_bone(name) if not name.is_empty() else mesh.skin.get_bind_bone(i)
		var now := rig.get_bone_global_pose(bone) * mesh.skin.get_bind_pose(i)
		for row in 3:
			bones.append([now.basis.x[row], now.basis.y[row], now.basis.z[row], now.origin[row]])
	return {"bones": bones, "shapes": range(mesh.get_blend_shape_count()).map(mesh.get_blend_shape_value)}


func _save(path: String, mesh: Mesh) -> void:
	var points := PackedVector3Array()
	var faces := PackedInt32Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var moves: Array[PackedVector3Array] = []
	moves.resize(mesh.get_blend_shape_count())
	for surface in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(surface)
		for index: int in arrays[Mesh.ARRAY_INDEX]:
			faces.append(index + points.size())
		points.append_array(arrays[Mesh.ARRAY_VERTEX])
		bones.append_array(PackedInt32Array(arrays[Mesh.ARRAY_BONES]))
		weights.append_array(PackedFloat32Array(arrays[Mesh.ARRAY_WEIGHTS]))
		var shapes := mesh.surface_get_blend_shape_arrays(surface)
		for i in moves.size():
			moves[i].append_array(shapes[i][Mesh.ARRAY_VERTEX])
	for part: Array in [["points", points], ["faces", faces], ["bones", bones], ["weights", weights]]:
		FileAccess.open("%s.%s" % [path, part[0]], FileAccess.WRITE).store_buffer(part[1].to_byte_array())
	var file := FileAccess.open(path + ".moves", FileAccess.WRITE)
	for one in moves:
		file.store_buffer(one.to_byte_array())
	FileAccess.open(path + ".mode", FileAccess.WRITE).store_string(str(mesh.blend_shape_mode))
