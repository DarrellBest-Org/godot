extends SceneTree
## Plays recorded poses on a person and writes down where every guide of the hair and the skin were in each frame, for
## hair_count.py to count the guide points that are inside head, neck or trunk:
##
##     godot --path game --script res://addons/aaa_character/hair_count.gd -- <body> <head> <poses> <out> [<garment>:<slot> ...]
##
## <poses> holds the length of its header, the header {"fps", "bones", "frames"} as JSON, and for each frame as 32 bit
## numbers where the body stands, where its hips are, and the turn of each bone. The time between frames is given, not
## measured, and each frame is drawn: a run gives the same bytes again.

const AT_FIRST := 15  # frames in the first pose, for the hair to settle

var _body: AaaBody


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 4:
		push_error("usage: hair_count.gd -- <body> <head> <poses> <out> [<garment>:<slot> ...]")
		quit(1)
		return
	var poses := FileAccess.open(args[2], FileAccess.READ)
	var about: Dictionary = JSON.parse_string(poses.get_buffer(poses.get_32()).get_string_from_utf8())
	var per: int = 6 + 4 * about.bones.size()
	AaaHair.at_once = true
	var camera := Camera3D.new()
	root.add_child(camera)
	_body = AaaBody.from(args[0])
	root.add_child(_body)
	_body.fixed_level = 1
	for garment in args.slice(4):
		_body.wear(garment.get_slice(":", 0), StringName(garment.get_slice(":", 1)))
	_body.put_on_head(args[1], 1.0)
	_body.head.alive = 0.0
	var motion := _body.hair_motion
	for i in 2000:
		await process_frame
		if motion._found and motion._gpu.has("laid"):
			break
	_body.set_process(false)
	motion.at_once = true
	motion.set_process(false)
	motion.settle()
	var out := FileAccess.open(args[3], FileAccess.WRITE)
	var meshes: Array[MeshInstance3D] = [_body.skin, _body.head.find_child("Skin", true, false)]
	var first := poses.get_position()
	for i in range(-AT_FIRST, int(about.frames)):
		poses.seek(first + maxi(i, 0) * per * 4)
		_pose(about.bones, poses.get_buffer(per * 4).to_float32_array())
		motion._delta = 1.0 / float(about.fps)
		camera.position = _body.position + Vector3(0.0, 1.5, 3.0)
		await RenderingServer.frame_post_draw
		if i == 0:
			_begin(out, motion, meshes, int(about.frames))
		if i >= 0:
			_frame(out, motion, meshes)
	print("BUILD HAIR COUNT ", JSON.stringify({"frames": about.frames, "guides": motion._gpu.guides, "points": motion._gpu.points}))
	quit(0)


func _pose(bones: Array, row: PackedFloat32Array) -> void:
	_body.position = Vector3(row[0], row[1], row[2])
	var rig := _body.skeleton
	rig.set_bone_pose_position(rig.find_bone("Hips"), Vector3(row[3], row[4], row[5]))
	for i in bones.size():
		rig.set_bone_pose_rotation(rig.find_bone(bones[i]), Quaternion(row[6 + 4 * i], row[7 + 4 * i], row[8 + 4 * i], row[9 + 4 * i]))


## The skin as it is built. Of the body without its own head, which another covers; with what clothes cover.
func _begin(out: FileAccess, motion: AaaHairMotion, meshes: Array[MeshInstance3D], frames: int) -> void:
	var parts := []
	var data: Array[PackedByteArray] = [RenderingServer.get_rendering_device().buffer_get_data(motion._gpu.laid)]
	for at in meshes.size():
		var whole: Mesh = _body._levels[0].mesh if at == 0 else meshes[at].mesh
		for surface in 1 if at == 0 else whole.get_surface_count():
			var arrays := whole.surface_get_arrays(surface)
			var places: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var bones := PackedInt32Array()
			var weights := PackedFloat32Array()
			if at == 0:
				bones = PackedInt32Array(Array(arrays[Mesh.ARRAY_BONES]))
				weights = PackedFloat32Array(arrays[Mesh.ARRAY_WEIGHTS])
			else:  # the head, and the part of it that goes with the neck
				for v in places.size():
					var share := AaaHead.share_of_neck(_body.head.neck_rig(), arrays, v)
					bones.append_array([0, 1])
					weights.append_array([1.0 - share, share])
			var shapes := PackedVector3Array()
			var count: int = whole.get_blend_shape_count() if at == 0 else 0
			for shape: Array in whole.surface_get_blend_shape_arrays(surface) if at == 0 else []:
				shapes.append_array(shape[Mesh.ARRAY_VERTEX])
			parts.append({"mesh": at, "vertices": places.size(), "triangles": arrays[Mesh.ARRAY_INDEX].size() / 3, "each": bones.size() / places.size(), "shapes": count})
			data.append_array([places.to_byte_array(), (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).to_byte_array(), bones.to_byte_array(), weights.to_byte_array(), shapes.to_byte_array()])
	var relative := (_body._levels[0].mesh as ArrayMesh).blend_shape_mode == Mesh.BLEND_SHAPE_MODE_RELATIVE
	var about := {"guides": motion._gpu.guides, "points": motion._gpu.points, "frames": frames, "binds": _body.skin.skin.get_bind_count(), "shapes": _body.skin.get_blend_shape_count(), "relative": relative, "parts": parts}
	var header := JSON.stringify(about).to_utf8_buffer()
	out.store_32(header.size())
	out.store_buffer(header)
	for some in data:
		out.store_buffer(some)


## Where the hair begins, how it is turned, the bones and shapes as they are drawn, and the guides.
func _frame(out: FileAccess, motion: AaaHairMotion, meshes: Array[MeshInstance3D]) -> void:
	var row := PackedFloat32Array()
	var put := func(to: Transform3D) -> void:
		for v: Vector3 in [to.basis.x, to.basis.y, to.basis.z, to.origin]:
			row.append_array([v.x, v.y, v.z])
	var hair: Node3D = motion.get_parent()
	put.call(hair.global_transform.orthonormalized())
	var skin := meshes[0].skin
	for i in skin.get_bind_count():
		var bone := _body.skeleton.find_bone(skin.get_bind_name(i)) if skin.get_bind_name(i) != &"" else skin.get_bind_bone(i)
		put.call(_body.skeleton.global_transform * motion._drawn.pose(bone) * skin.get_bind_pose(i))
	var head := _body.head
	put.call(meshes[1].global_transform)
	put.call(head.global_transform * head.neck_movement * head.global_transform.affine_inverse() * meshes[1].global_transform)
	for i in meshes[0].get_blend_shape_count():
		row.append(meshes[0].get_blend_shape_value(i))
	out.store_buffer(row.to_byte_array())
	out.store_buffer(RenderingServer.get_rendering_device().buffer_get_data(motion._gpu.places))
