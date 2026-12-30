class_name AaaBody
extends Node3D
## A whole body made by `blender/character/build_body.py`, ready to be dressed and shaped.

const CLOTH := 0.008  # metres that arms stay off the body with a sewn garment between them
const PORE_TILES := 78.0  # times that the small tile of pores repeats over the body's maps

var skeleton: Skeleton3D
## Two surfaces: the skin up to the ring around the neck, and above it the plain head that it was made with.
var skin: MeshInstance3D
var wardrobe: AaaWardrobe
var sliders: AaaBodySliders
## Moves the shoulders along with raised arms. `active = false` turns it off.
var collarbones: AaaCollarbones
## Keeps wrists, elbows, knees and ankles within what people can do. `active = false` turns it off.
var joint_limits: AaaJointLimits
## Rolls the pelvis along with raised legs. `active = false` turns it off.
var pelvis: AaaPelvis
## Keeps the arms out of the body. `active = false` turns it off.
var solid_body: AaaSolidBody
## Shares out the turn of the hands along the forearms.
var forearms: AaaForearms
## A `PoseDriver3D` for each joint that keeps its shape when it bends. Empty in an engine without that class.
var joints: Array[SkeletonModifier3D] = []
## All that `body.json` says: what the body measures, its sliders, the ring for a head.
var info := {}
## One that build_head.py made for this body's neck, or null for the plain one.
var head: AaaHead
## Makes the head's hair swing. Null for hair too short for it, and for grooms without guides.
var hair_motion: AaaHairMotion
## Makes the clothes that sew.py made swing, by slot.
var cloth_motion := {}

var _parts := {}  # what it wears of its own clothes, by slot
var _whole := {}  # the meshes of those that are partly hidden, as they came
var _folder := ""
var _numbers: PackedVector2Array  # of the skin's vertices, as build_body.py counted them


## Loads the body in a folder, or returns null.
static func from(folder: String) -> AaaBody:
	var about: Variant = JSON.parse_string(FileAccess.get_file_as_string(folder.path_join("body.json")))
	var model := _model(folder.path_join("body.glb"))
	if model == null or not about is Dictionary:
		push_error("AaaBody: no body in %s" % folder)
		if model != null:
			model.free()
		return null
	var out := AaaBody.new()
	out.info = about
	out._folder = folder
	out.add_child(model)
	out.skin = AaaWardrobe.all_in(model, "MeshInstance3D")[0]
	out.skeleton = AaaWardrobe.all_in(model, "Skeleton3D")[0]
	out.wardrobe = AaaWardrobe.new()
	out.wardrobe.skeleton = out.skeleton
	out.wardrobe.body = out.skin
	out._numbers = out.skin.mesh.surface_get_arrays(0)[Mesh.ARRAY_TEX_UV2]
	out.sliders = AaaBodySliders.new()
	out.sliders.skeleton = out.skeleton
	out.sliders.sliders = about.sliders
	out.sliders.bone_moves = about.bone_moves
	out.sliders.wardrobe = out.wardrobe
	var maps := {
		"albedo_texture": _map(folder.path_join("body_albedo.jpg")),
		"normal_texture": _map(folder.path_join("body_normal.png")),
		"surface_texture": _map(folder.path_join("body_surface.jpg")),
		"pore_normal": _map(folder.path_join("pore_normal.png")),
	}
	for surface in out.skin.mesh.get_surface_count():
		var material := ShaderMaterial.new()
		material.shader = preload("shaders/skin.gdshader")
		for map: String in maps:
			material.set_shader_parameter(map, maps[map])
		material.set_shader_parameter("use_surface_texture", true)
		material.set_shader_parameter("pore_strength", 1.0)
		material.set_shader_parameter("transmission", 1.2)  # as on faces
		material.set_shader_parameter("pore_tiling", PORE_TILES)
		out.skin.set_surface_override_material(surface, material)
	out.add_child(out.wardrobe)
	out.add_child(out.sliders)
	out.joint_limits = AaaJointLimits.new()
	out.joint_limits.name = "JointLimits"
	out.skeleton.add_child(out.joint_limits)  # each works on what the ones before it leave, the joints last
	out.pelvis = AaaPelvis.new()
	out.pelvis.name = "Pelvis"
	out.skeleton.add_child(out.pelvis)
	out.collarbones = AaaCollarbones.new()
	out.collarbones.name = "Collarbones"
	out.skeleton.add_child(out.collarbones)
	out.solid_body = AaaSolidBody.new()
	out.solid_body.name = "SolidBody"
	out.solid_body.tubes = about.get("tubes", {})
	out.solid_body.forearm = PackedFloat32Array(about.get("forearm", out.solid_body.forearm))
	out.solid_body.hands = about.get("hands", [[], []])
	out.skeleton.add_child(out.solid_body)
	out.wardrobe.taken_off.connect(func(slot: StringName, part: Node3D) -> void:
		out.cloth_motion.erase(slot)
		if out._parts.erase(slot):
			for mesh: MeshInstance3D in AaaWardrobe.all_in(part, "MeshInstance3D"):
				out._show_all(mesh)
			out._hide_under()
			out.solid_body.worn = out._parts.values()
			out._lay_cloth_on())
	out.sliders.changed.connect(func() -> void:
		out.solid_body.strengths = out.sliders.strengths()
		out._lay_cloth_on()
		out._lay_hair_on())
	out.wardrobe.put_on.connect(func(_slot: StringName, _part: Node3D) -> void: out._lay_hair_on())
	out.wardrobe.taken_off.connect(func(_slot: StringName, _part: Node3D) -> void: out._lay_hair_on())
	out.forearms = AaaForearms.new()
	out.forearms.name = "Forearms"
	out.skeleton.add_child(out.forearms)
	out._add_joints(about.get("bends", {}))
	return out


## The skin and all that is worn follow the joints with the shapes that they have for it.
func _add_joints(bends: Dictionary) -> void:
	if not ClassDB.class_exists(&"PoseDriver3D"):
		return
	for bone: String in bends:
		var driver: SkeletonModifier3D = ClassDB.instantiate(&"PoseDriver3D")
		driver.name = bone + "Shapes"
		skeleton.add_child(driver)
		driver.set("bone_name", bone)
		driver.set("falloff", 0.5)
		if not bends[bone].is_empty():
			var first: Array = bends[bone][0].rotation
			var built := skeleton.get_bone_rest(skeleton.find_bone(bone)).basis.get_rotation_quaternion()
			var turn := (built.inverse() * Quaternion(first[0], first[1], first[2], first[3])).normalized()
			joint_limits.axes[bone] = (-turn if turn.w < 0.0 else turn).get_axis()
		for pose: Dictionary in bends[bone]:
			var r: Array = pose.rotation
			driver.call("add_pose", Quaternion(r[0], r[1], r[2], r[3]).normalized(), StringName(pose.shape))
		joints.append(driver)
	wardrobe.put_on.connect(func(_slot: StringName, _part: Node3D) -> void: _drive())
	wardrobe.taken_off.connect(func(_slot: StringName, _part: Node3D) -> void: _drive())
	_drive()


func _drive() -> void:
	for driver in joints:
		var meshes: Array[NodePath] = []
		for mesh: MeshInstance3D in skeleton.find_children("*", "MeshInstance3D", true, false):
			if not mesh.is_queued_for_deletion() and mesh.find_blend_shape_by_name(driver.call("get_pose_blend_shape", 0)) >= 0:
				meshes.append(driver.get_path_to(mesh))
		driver.set("meshes", meshes)


## Puts on a part that was built with the body, such as "suit". Returns whether it worked.
func wear(part: String, slot := &"suit") -> bool:
	var model := _model(_folder.path_join(part + ".glb"))
	if model == null:
		push_error("AaaBody: no %s in %s" % [part, _folder])
		return false
	if wardrobe.wear(slot, model, [covered_by(part), PackedByteArray()]):
		_parts[slot] = part
		solid_body.worn = _parts.values()
		_hide_under()
		if info.get("sewn", {}).has(part):
			_sewn(model, part)
			_move_cloth(model, part, slot)
		_lay_cloth_on()
		return true
	model.free()
	return false


## The cloth of a part that sew.py made. Its colour is `albedo_tint` of the material on the part's mesh.
func _sewn(model: Node3D, part: String) -> void:
	var cloth := ShaderMaterial.new()
	cloth.shader = load("res://addons/aaa_character/shaders/cloth.gdshader")
	var given := {
		"use_uv": true, "weave_normal": load("res://addons/aaa_character/textures/knit_normal.png"),
		"weave_height": load("res://addons/aaa_character/textures/knit_height.png"),
		"stitches": _map(_folder.path_join(part + "_stitches.png")), "stitches_size": info.sewn[part],
	}
	for key: String in given:
		cloth.set_shader_parameter(key, given[key])
	for mesh: MeshInstance3D in AaaWardrobe.all_in(model, "MeshInstance3D"):
		for i in mesh.mesh.get_surface_count():
			mesh.set_surface_override_material(i, cloth)


func _move_cloth(model: Node3D, part: String, slot: StringName) -> void:
	var motion := AaaClothMotion.new()
	motion.name = "Motion"
	motion.net = _folder.path_join(part + ".net")
	motion.skeleton = skeleton
	motion.balls = _hands()
	solid_body.gap = maxf(solid_body.gap, CLOTH)
	cloth_motion[slot] = motion
	AaaWardrobe.all_in(model, "MeshInstance3D")[0].add_child(motion)


## Balls that fill hands and arms, for clothes to give way to.
func _hands() -> Array:
	var out := []
	for k in 2:
		for ball: Array in solid_body.hands[k]:
			if skeleton.find_bone(ball[0]) >= 0:
				out.append([skeleton.find_bone(ball[0]), Vector3(ball[1], ball[2], ball[3]), float(ball[4])])
		var side: String = ["Left", "Right"][k]
		var lower := skeleton.find_bone(side + "LowerArm")
		var hand := skeleton.find_bone(side + "Hand")
		if lower < 0 or hand < 0:
			continue
		var wrist := (skeleton.get_bone_global_rest(lower).affine_inverse() * skeleton.get_bone_global_rest(hand)).origin
		var wide := solid_body.forearm
		for i in 9:
			var at := i / 8.0 * (wide.size() - 1.0)
			var low := mini(int(at), wide.size() - 2)
			out.append([lower, wrist * (i / 8.0), lerpf(wide[low], wide[low + 1], at - low)])
		var upper := skeleton.find_bone(side + "UpperArm")
		if upper >= 0:  # not its top, which is part of the shoulder
			var elbow := (skeleton.get_bone_global_rest(upper).affine_inverse() * skeleton.get_bone_global_rest(lower)).origin
			for i in 6:
				out.append([upper, elbow * (0.4 + 0.1 * i), wide[0]])
	return out


## What each of the moving clothes lies on: the skin and what was put on before it.
func _lay_cloth_on() -> void:
	for slot: StringName in cloth_motion:
		var under: Array[MeshInstance3D] = [skin]
		for other: StringName in _parts:
			if other == slot:
				break
			for mesh: MeshInstance3D in AaaWardrobe.all_in(wardrobe.worn(other), "MeshInstance3D"):
				under.append(mesh)
		cloth_motion[slot].body = under
		cloth_motion[slot].refresh()


## Which vertices of the skin (not of the head) a part covers: 1 for each that it does.
func covered_by(part: String) -> PackedByteArray:
	return _picked(_numbers, info.covered.get(part, []))


static func _picked(numbers: PackedVector2Array, wanted: Array) -> PackedByteArray:
	var listed := {}
	for number: float in wanted:
		listed[int(number)] = true
	var out := PackedByteArray()
	for number in numbers:
		out.append(1 if listed.has(roundi(number.x * 256.0) + roundi(number.y * 256.0) * 256) else 0)
	return out


## Leaves out of each of its clothes what others worn over it cover, or a shirt under a shirt shows where an arm presses
## them together.
func _hide_under() -> void:
	for slot: StringName in _parts:
		var wanted := []
		for over: String in _parts.values():
			wanted.append_array(info.get("covered_parts", {}).get(over, {}).get(_parts[slot], []))
		for mesh: MeshInstance3D in AaaWardrobe.all_in(wardrobe.worn(slot), "MeshInstance3D"):
			_show_all(mesh)
			if wanted.is_empty() or mesh.mesh.get_surface_count() != 1:
				continue
			var numbers: Variant = mesh.mesh.surface_get_arrays(0)[Mesh.ARRAY_TEX_UV2]
			if numbers != null:
				_whole[mesh] = mesh.mesh
				mesh.mesh = AaaWardrobe.trim(mesh.mesh, [_picked(numbers, wanted)])


func _show_all(mesh: MeshInstance3D) -> void:
	if _whole.has(mesh):
		mesh.mesh = _whole[mesh]
		_whole.erase(mesh)


## Puts a head on that build_head.py made with this body's `neck.json`, from its folder in the project. Returns whether it
## worked.
func put_on_head(folder: String) -> bool:
	var new := AaaHead.new()
	new.folder = folder
	if new.mount == Transform3D.IDENTITY and not new.rebuild():
		new.free()
		return false
	var hidden := PackedByteArray()
	hidden.resize(skin.mesh.surface_get_array_len(1) if skin.mesh is ArrayMesh else skin.mesh.surface_get_arrays(1)[0].size())
	hidden.fill(1)
	new.transform = AaaBodySliders.built_rest(skeleton, skeleton.find_bone("Head")) * new.mount
	if not wardrobe.wear(&"head", new, [PackedByteArray(), hidden], &"Head"):
		new.free()
		return false
	head = new
	if not skeleton.skeleton_updated.is_connected(_bend_neck):
		skeleton.skeleton_updated.connect(_bend_neck)
	_move_hair()
	return true


func _move_hair() -> void:
	hair_motion = null
	for hair: AaaHair in head.find_children("Scalp", "AaaHair", true, false):
		if not FileAccess.file_exists(hair.groom.get_basename() + ".guides"):
			continue
		hair_motion = AaaHairMotion.new()
		hair_motion.name = "Motion"
		hair_motion.skeleton = skeleton
		hair_motion.head = head
		_lay_hair_on()
		hair.add_child(hair_motion)


## What the hair slides over: skin, clothes, and the head's own skin.
func _lay_hair_on() -> void:
	if not is_instance_valid(hair_motion):
		return
	hair_motion.body = [skin]
	for slot: StringName in wardrobe.slots():
		for mesh: MeshInstance3D in AaaWardrobe.all_in(wardrobe.worn(slot), "MeshInstance3D"):
			if not mesh is AaaHair and (slot != &"head" or head.is_skin(mesh)):
				hair_motion.body.append(mesh)
	hair_motion.refresh()


func _bend_neck() -> void:
	if not is_instance_valid(head) or wardrobe.worn(&"head") != head:
		return
	var neck_bone := skeleton.find_bone("Neck")
	var head_bone := skeleton.find_bone("Head")
	head.follow_neck(
		skeleton.get_bone_global_pose(neck_bone), skeleton.get_bone_global_pose(head_bone),
		skeleton.get_bone_global_rest(neck_bone), skeleton.get_bone_global_rest(head_bone)
	)


static func _map(path: String) -> Texture2D:
	if path.begins_with("res://") and ResourceLoader.exists(path):
		return load(path)
	var image := Image.load_from_file(path)
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)


## An imported scene in a project, or a file anywhere else.
static func _model(path: String) -> Node3D:
	if path.begins_with("res://") and ResourceLoader.exists(path):
		return (load(path) as PackedScene).instantiate()
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	if document.append_from_file(path, state) != OK:
		return null
	return document.generate_scene(state)
