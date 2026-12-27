extends SceneTree
## Dresses a body made in code and prints how far everything is from where it belongs, for tests/test_wardrobe.py:
##
##     godot --path game --script res://addons/aaa_character/wardrobe_check.gd [-- <folder for pictures, or "refuse">]
##
## The body has the bones hips, chest and head. The coat is modelled on a rig of its own with other bones before them,
## turned and moved inside its scene, with a tail that the body has no bone for. Prints "BUILD WARDROBE {json}". With "refuse" it only asks for things that can't be done, which print errors.

const RINGS := 24
const SIDES := 32
const BEND := 0.5

var report := {}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var body_rig := _rig([["hips", "", 0.2], ["chest", "hips", 0.6], ["head", "chest", 0.6]])
	body_rig.position = Vector3(0.4, 0.0, -0.3)
	body_rig.rotation.y = 0.7
	root.add_child(body_rig)
	var body := _tube(body_rig, 0.3, 0.0, 1.8, Color(0.85, 0.6, 0.48))
	var hidden := PackedByteArray()
	for v: Vector3 in body.mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
		hidden.append(1 if v.y > 0.5 and v.y < 1.1 else 0)
	var wardrobe := AaaWardrobe.new()
	wardrobe.skeleton = body_rig
	wardrobe.body = body
	root.add_child(wardrobe)
	var skin := body.mesh
	if OS.get_cmdline_user_args().has("refuse"):
		_refuse(wardrobe)
		return
	body.set_blend_shape_value(0, 0.4)
	var material := body.get_surface_override_material(0)

	# What the coat should look like: the same coat on its own rig, bent the same and put where the body is.
	var alone := _coat()
	root.add_child(alone)
	var alone_rig: Skeleton3D = alone.find_child("Skeleton3D", true, false)
	_bend(alone_rig)
	var coat := _coat()
	var before := _state(coat)
	report["wore"] = wardrobe.wear(&"coat", coat, [hidden])
	_bend(body_rig)
	body_rig.set_bone_pose_rotation(body_rig.find_bone("tail"), alone_rig.get_bone_pose_rotation(alone_rig.find_bone("tail")))
	await _frames(3)
	report["bones"] = Array(range(body_rig.get_bone_count())).map(func(i: int) -> String: return body_rig.get_bone_name(i))
	report["coat_off_by"] = _apart(_drawn(coat, body_rig), _drawn(alone, alone_rig))
	report["coat_moved"] = _apart(_drawn(coat, body_rig), _at_rest(coat, alone_rig))
	var pin: Node3D = coat.find_child("Pin", true, false)
	var pin_alone: Node3D = alone.find_child("Pin", true, false)
	report["pin_off_by"] = _place(pin, body_rig).origin.distance_to(_place(pin_alone, alone_rig).origin)
	report["triangles"] = [_triangles(skin), _triangles(body.mesh)]
	report["triangles_wanted"] = _kept(skin, hidden)
	report["shares"] = body.mesh.get_class() == "TrimmedMesh"
	report["kept_shape_and_material"] = is_equal_approx(body.get_blend_shape_value(0), 0.4) and body.get_surface_override_material(0) == material

	# A hat without bones, modelled in place above the head, follows the head.
	var hat := MeshInstance3D.new()
	hat.mesh = SphereMesh.new()
	hat.scale = Vector3.ONE * 0.5
	hat.position = Vector3(0.0, 1.85, 0.0)
	hat.material_override = _paint(Color(0.2, 0.25, 0.3))
	var hat_at := hat.transform
	report["wore_hat"] = wardrobe.wear(&"hat", hat, [], &"head")
	await _frames(3)
	var head := body_rig.find_bone("head")
	var hat_wanted := body_rig.get_bone_global_pose(head) * body_rig.get_bone_global_rest(head).affine_inverse() * hat_at
	report["hat_off_by"] = _place(hat, body_rig).origin.distance_to(hat_wanted.origin)
	report["hat_moved"] = hat_wanted.origin.distance_to(hat_at.origin)

	var folder := "" if OS.get_cmdline_user_args().is_empty() else OS.get_cmdline_user_args()[0]
	if folder != "":
		alone.visible = false
		await _pictures(folder, wardrobe, body, body_rig, skin)

	# Two parts hide more than one, and taking one off shows its skin again.
	var low := PackedByteArray()
	for v: Vector3 in skin.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]:
		low.append(1 if v.y <= 0.55 else 0)
	report["wore_boots"] = wardrobe.wear(&"boots", Node3D.new(), [low])
	var union := low.duplicate()
	for i in union.size():
		union[i] |= hidden[i]
	report["both"] = [_triangles(body.mesh), _kept(skin, union)]
	var back := wardrobe.take_off(&"coat")
	report["coat_back"] = back == coat and back.get_parent() == null and _state(coat) == before
	report["boots_only"] = [_triangles(body.mesh), _kept(skin, low)]
	report["swapped"] = wardrobe.wear(&"boots", Node3D.new())
	report["bare"] = body.mesh == skin
	report["slots"] = wardrobe.slots().map(func(slot: StringName) -> String: return str(slot))
	# Worn again after it was taken off. Its bone is still there.
	var count := body_rig.get_bone_count()
	report["again"] = wardrobe.wear(&"coat", coat, [hidden]) and body_rig.get_bone_count() == count
	await _frames(3)
	report["again_off_by"] = _apart(_drawn(coat, body_rig), _drawn(alone, alone_rig))

	# The same part in another slot leaves the first, and one that the game freed itself is no trouble.
	report["moved_slot"] = wardrobe.wear(&"cloak", coat, [hidden]) and wardrobe.worn(&"coat") == null
	await _frames(3)
	report["moved_slot_off_by"] = _apart(_drawn(coat, body_rig), _drawn(alone, alone_rig))
	coat.free()
	var trimmed := body.mesh
	report["freed"] = wardrobe.worn(&"cloak") == null and wardrobe.take_off(&"cloak") == null and trimmed != skin and body.mesh == skin
	hat = MeshInstance3D.new()
	report["unhidden_part_leaves_skin"] = wardrobe.wear(&"boots", Node3D.new(), [low])
	trimmed = body.mesh
	report["unhidden_part_leaves_skin"] = wardrobe.wear(&"hat", hat, [], &"head") and body.mesh == trimmed
	print("BUILD WARDROBE %s" % JSON.stringify(report))
	quit()


func _refuse(wardrobe: AaaWardrobe) -> void:
	var bad_name := _coat()
	var bad_index := _coat()
	var named: MeshInstance3D = bad_name.get_node("Armature/Skeleton3D").get_child(0)
	var indexed: MeshInstance3D = bad_index.get_node("Armature/Skeleton3D").get_child(0)
	named.skin.set_bind_name(0, "wing")
	indexed.skin.set_bind_name(0, &"")
	indexed.skin.set_bind_bone(0, 99)
	var parts := [Node3D.new(), Node3D.new(), _coat(), _stray(), bad_name, bad_index]
	var short: Array[PackedByteArray] = [PackedByteArray([1])]
	var bones := wardrobe.skeleton.get_bone_count()
	report["refused"] = [
		wardrobe.wear(&"x", parts[0], short), wardrobe.wear(&"x", parts[1], [], &"wing"),
		wardrobe.wear(&"x", parts[2], [], &"head"), wardrobe.wear(&"x", parts[3]),
		wardrobe.wear(&"bad_name", bad_name), wardrobe.wear(&"bad_index", bad_index)]
	report["unchanged"] = wardrobe.slots().is_empty() and wardrobe.take_off(&"x") == null and wardrobe.skeleton.get_bone_count() == bones
	for part: Node in parts:
		report["unchanged"] = report["unchanged"] and part.get_parent() == null
		part.free()
	var kept := Node3D.new()
	wardrobe.wear(&"occupied", kept)
	var broken := _coat()
	var pin: BoneAttachment3D = broken.get_node("Armature/Skeleton3D").get_child(1)
	pin.bone_name = &"absent"
	report["attachment_refused"] = not wardrobe.wear(&"occupied", broken)
	report["unsupported_refused"] = true
	if not ClassDB.class_exists(&"TrimmedMesh"):
		var box := BoxMesh.new()
		wardrobe.body.mesh = box
		var mask := PackedByteArray()
		mask.resize(box.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size())
		var extra := Node3D.new()
		report["unsupported_refused"] = not wardrobe.wear(&"occupied", extra, [mask])
		if extra.get_parent() == null:
			extra.free()
	report["occupied_kept"] = wardrobe.worn(&"occupied") == kept and not kept.is_queued_for_deletion() and wardrobe.skeleton.get_bone_count() == bones
	if broken.get_parent() == null:
		broken.free()
	wardrobe.take_off(&"occupied").free()
	print("BUILD WARDROBE %s" % JSON.stringify(report))
	quit()


func _frames(count: int) -> void:
	for i in count:
		await process_frame


func _rig(bones: Array) -> Skeleton3D:
	var rig := Skeleton3D.new()
	rig.name = "Skeleton3D"
	for bone: Array in bones:
		var at := rig.add_bone(bone[0])
		if bone[1] != "":
			rig.set_bone_parent(at, rig.find_bone(bone[1]))
		rig.set_bone_rest(at, Transform3D(Basis(), Vector3(0.0, bone[2], 0.0)))
	rig.reset_bone_poses()
	return rig


func _bend(rig: Skeleton3D) -> void:
	rig.set_bone_pose_rotation(rig.find_bone("chest"), Quaternion(Vector3.BACK, BEND))
	if rig.find_bone("tail") >= 0:
		rig.set_bone_pose_rotation(rig.find_bone("tail"), Quaternion(Vector3.RIGHT, 0.6))


## A part as an artist would export it: its rig is not at its origin, and has a bone before those of the body.
func _coat() -> Node3D:
	var coat := Node3D.new()
	coat.name = "Coat"
	coat.position = Vector3(3.0, 0.0, 0.0)
	var armature := Node3D.new()
	armature.name = "Armature"
	armature.transform = Transform3D(Basis(Vector3.UP, 1.1), Vector3(0.0, 0.5, 2.0))
	coat.add_child(armature)
	var rig := _rig([["root", "", 0.0], ["hips", "root", 0.2], ["chest", "hips", 0.6], ["tail", "hips", 0.1]])
	armature.add_child(rig)
	_tube(rig, 0.36, 0.45, 1.15, Color(0.55, 0.12, 0.1))
	var hold := BoneAttachment3D.new()
	rig.add_child(hold)
	hold.bone_name = "chest"
	var pin := MeshInstance3D.new()
	pin.name = "Pin"
	pin.mesh = BoxMesh.new()
	pin.mesh.size = Vector3.ONE * 0.1
	pin.position = Vector3(0.0, 0.1, 0.38)
	pin.material_override = _paint(Color(0.9, 0.75, 0.2))
	hold.add_child(pin)
	return coat


## A mesh that names a bone nobody has.
func _stray() -> MeshInstance3D:
	var stray := MeshInstance3D.new()
	stray.skin = Skin.new()
	stray.skin.add_named_bind("wing", Transform3D())
	return stray


func _paint(colour: Color) -> StandardMaterial3D:
	var paint := StandardMaterial3D.new()
	paint.albedo_color = colour
	paint.cull_mode = BaseMaterial3D.CULL_DISABLED
	return paint


## A tube around the rig, each ring held by the two nearest bones; the back of a rig with a tail follows that.
func _tube(rig: Skeleton3D, radius: float, from: float, to: float, colour: Color, tailed := true) -> MeshInstance3D:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	var points := PackedVector3Array()
	var normals := PackedVector3Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var indices := PackedInt32Array()
	var hips := rig.find_bone("hips")
	var chest := rig.find_bone("chest")
	var tail := rig.find_bone("tail") if tailed else -1
	for r in RINGS:
		for s in SIDES:
			var y := lerpf(from, to, r / (RINGS - 1.0))
			var way := Vector3(cos(TAU * s / SIDES), 0.0, sin(TAU * s / SIDES))
			points.append(way * radius + Vector3.UP * y)
			normals.append(way)
			var up := smoothstep(0.65, 0.95, y)
			var hang := 1.0 - up if tail >= 0 and way.z < -0.5 else 0.0
			bones.append_array([hips, chest, maxi(tail, 0), 0])
			weights.append_array([1.0 - up - hang, up, hang, 0.0])
			if r > 0:
				var next := (s + 1) % SIDES
				var row := r * SIDES
				indices.append_array([row + s, row + s - SIDES, row + next, row + next, row + s - SIDES, row + next - SIDES])
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	arrays[Mesh.ARRAY_INDEX] = indices
	var shape := []
	shape.resize(Mesh.ARRAY_MAX)
	shape[Mesh.ARRAY_VERTEX] = points
	shape[Mesh.ARRAY_NORMAL] = normals
	var mesh := ArrayMesh.new()
	mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_NORMALIZED
	mesh.add_blend_shape("same")
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [shape], {0.01: indices.slice(0, indices.size() / 2)})
	var instance := MeshInstance3D.new()
	instance.name = "Tube"
	instance.mesh = mesh
	instance.set_surface_override_material(0, _paint(colour))
	rig.add_child(instance)
	instance.skeleton = NodePath("..")
	instance.skin = rig.create_skin_from_rest_transforms()
	return instance


func _state(part: Node3D) -> Array:
	var out := [part.transform]
	for node in part.find_children("*", "Node3D", true, false):
		if node is MeshInstance3D:
			out.append_array([node.transform, node.skin, node.skeleton])
		elif node is BoneAttachment3D:
			out.append_array([node.bone_name, node.use_external_skeleton])
	return out


func _place(node: Node3D, rig: Skeleton3D) -> Transform3D:
	return rig.global_transform.affine_inverse() * node.global_transform


## The coat's vertices as the renderer draws them, seen from the rig.
func _drawn(part: Node3D, rig: Skeleton3D) -> PackedVector3Array:
	var tube: MeshInstance3D = part.find_child("Tube", true, false)
	return _place(tube, rig) * PackedVector3Array(tube.bake_mesh_from_current_skeleton_pose().surface_get_arrays(0)[Mesh.ARRAY_VERTEX])


func _at_rest(part: Node3D, _rig: Skeleton3D) -> PackedVector3Array:
	return (part.find_child("Tube", true, false) as MeshInstance3D).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]


func _apart(a: PackedVector3Array, b: PackedVector3Array) -> float:
	var most := 0.0 if a.size() == b.size() and not a.is_empty() else INF
	for i in mini(a.size(), b.size()):
		most = maxf(most, a[i].distance_to(b[i]))
	return most


func _triangles(mesh: Mesh) -> Array:
	var out := [mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX].size() / 3]
	for level: Dictionary in RenderingServer.mesh_get_surface(mesh.get_rid(), 0).get("lods", []):
		out.append(level.index_data.size() / 6)
	return out


func _kept(mesh: Mesh, hidden: PackedByteArray) -> Array:
	var all: PackedInt32Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_INDEX]
	var out := []
	for indices: PackedInt32Array in [all, all.slice(0, all.size() / 2)]:
		var count := 0
		for t in range(0, indices.size(), 3):
			count += 0 if hidden[indices[t]] and hidden[indices[t + 1]] and hidden[indices[t + 2]] else 1
		out.append(count)
	return out


func _pictures(folder: String, wardrobe: AaaWardrobe, body: MeshInstance3D, rig: Skeleton3D, skin: Mesh) -> void:
	_stage(rig, 3.4)
	var coat := wardrobe.worn(&"coat")
	var hat := wardrobe.worn(&"hat")
	for shot: Array in [["bare", false, skin], ["dressed", true, body.mesh], ["hidden", false, body.mesh]]:
		coat.visible = shot[1]
		hat.visible = shot[1]
		body.mesh = shot[2]
		await _picture(folder.path_join("%s.png" % shot[0]))
	coat.visible = true
	hat.visible = true


func _stage(rig: Skeleton3D, distance: float) -> void:
	root.size = Vector2i(480, 640)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.3, 0.33, 0.37)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.6, 0.62, 0.7)
	root.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.7, 0.9, 0.0)
	root.add_child(sun)
	var camera := Camera3D.new()
	camera.fov = 40.0
	root.add_child(camera)
	var centre := rig.global_position + Vector3.UP * 1.0
	camera.look_at_from_position(centre + Vector3(1.4, 0.7, distance), centre)


func _picture(path: String) -> void:
	await _frames(4)
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(path)
