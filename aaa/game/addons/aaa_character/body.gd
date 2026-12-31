class_name AaaBody
extends Node3D
## A whole body made by `blender/character/build_body.py`, ready to be dressed and shaped.

const CLOTH := 0.008  # metres that arms stay off the body with a sewn garment between them
const SLEEVE := 0.01  # and how far a loose sleeve hangs from the upper arm
const STAY := 1.1  # how much larger or smaller somebody must get before the last change of level is undone
const FADE := 0.25  # seconds in which `solid_body` and the others let go of somebody far away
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
## Which of its versions the body shows: 1 is the finest, 0 the full one that they were made from.
var level: int:
	get:
		return _level if _levels.size() > 1 or _file(0) != "body" else 0
## 0 picks the level by how large the body is on the screen. Any other number keeps that one.
var fixed_level := 0
## How far (pixels) the outline of a lighter version may be from that of the full one. Less keeps finer ones for longer.
var pixels := 1.0
## Whether `solid_body`, `joint_limits` and the others work as well for somebody far away as nearby. Otherwise
## they rest at the last level, but not `solid_body`: an arm can be 27 cm deep without it, which shows at any distance. Only
## in an engine without `LimbCollisionSolver3D`, where it takes twenty times as long, does it rest there too, and have every
## other frame at the level before.
var far_helpers := false

var _levels: Array[Dictionary] = []  # for each version of the skin: about (from body.json), mesh, numbers
var _level := 1
var _help := {}  # how much each of the modifiers does: less while it lets go
var _own := {}  # how strong each of them was set to be, by others, before it let go
var _faded := {}  # and what this made of it last
var _worn_meshes := {}  # for each slot of its own clothes: the mesh for each level
var _parts := {}  # what it wears of its own clothes, by slot
var _whole := {}  # the meshes of those that are partly hidden, as they came
var _cut := {}  # and for each of these meshes: which vertices were hidden last, and what is left of it
var _folder := ""


## Loads the body in a folder, or returns null. It has the lighter versions that `build_body.py` made. With [param full] it
## has only the full one that these were made from, for a picture or to measure.
static func from(folder: String, full := false) -> AaaBody:
	var about: Variant = JSON.parse_string(FileAccess.get_file_as_string(folder.path_join("body.json")))
	var versions: Array = [{"file": "body", "off": 0.0}]
	if about is Dictionary and not full:
		versions = about.get("levels", {}).get("body", versions)
	var model := _model(folder.path_join(versions[0].file + ".glb"))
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
	for version: Dictionary in versions:
		var mesh := out.skin.mesh if out._levels.is_empty() else _mesh_of(folder.path_join(version.file + ".glb"))
		if mesh == null:
			push_error("AaaBody: no %s in %s" % [version.file, folder])
			break
		# Its vertices, numbered as build_body.py counted them on the full one.
		out._levels.append({"about": version, "mesh": mesh, "numbers": mesh.surface_get_arrays(0)[Mesh.ARRAY_TEX_UV2]})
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
		out.solid_body.sleeve = 0.0 if out.cloth_motion.is_empty() else SLEEVE
		if out._parts.erase(slot):
			out._worn_meshes.erase(slot)
			for mesh: MeshInstance3D in AaaWardrobe.all_in(part, "MeshInstance3D"):
				out._show_all(mesh)
			out._hide_under()
			out._forget()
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
	var axes := {}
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
			axes[bone] = (-turn if turn.w < 0.0 else turn).get_axis()
		for pose: Dictionary in bends[bone]:
			var r: Array = pose.rotation
			driver.call("add_pose", Quaternion(r[0], r[1], r[2], r[3]).normalized(), StringName(pose.shape))
		joints.append(driver)
	joint_limits.axes = axes
	wardrobe.put_on.connect(func(_slot: StringName, _part: Node3D) -> void: _drive())
	wardrobe.taken_off.connect(func(_slot: StringName, _part: Node3D) -> void: _drive())
	_drive()


func _drive() -> void:
	# A lighter version may be without some shapes that are small on it. What counts is what the finest one has.
	var finest := {skin.mesh: _levels[0].mesh}
	for slot: StringName in _worn_meshes:
		for mesh: Mesh in _worn_meshes[slot]:
			finest[mesh] = _worn_meshes[slot][0]
	var shapes := {}
	for mesh: MeshInstance3D in skeleton.find_children("*", "MeshInstance3D", true, false):
		var whole: Mesh = _whole.get(mesh, mesh.mesh)
		var full := finest.get(whole, whole) as ArrayMesh
		if full != null and not mesh.is_queued_for_deletion():
			shapes[mesh] = range(full.get_blend_shape_count()).map(func(i: int) -> StringName: return full.get_blend_shape_name(i))
	for driver in joints:
		var meshes: Array[NodePath] = []
		for mesh: MeshInstance3D in shapes:
			if driver.call("get_pose_blend_shape", 0) in shapes[mesh]:
				meshes.append(driver.get_path_to(mesh))
		driver.set("meshes", meshes)


## Puts on a part that was built with the body, such as "suit". Returns whether it worked.
func wear(part: String, slot := &"suit") -> bool:
	var model := _model(_folder.path_join(part + ".glb"))
	if model == null:
		push_error("AaaBody: no %s in %s" % [part, _folder])
		return false
	var meshes: Array[Mesh] = []
	var known := {part: (AaaWardrobe.all_in(model, "MeshInstance3D")[0] as MeshInstance3D).mesh}
	for version: Dictionary in info.get("levels", {}).get(part, []) if _file(0) != "body" else []:
		if not known.has(version.file):
			known[version.file] = _mesh_of(_folder.path_join(version.file + ".glb"))
		meshes.append(known[version.file])
	if null in meshes:
		meshes.clear()
	if not meshes.is_empty():
		(AaaWardrobe.all_in(model, "MeshInstance3D")[0] as MeshInstance3D).mesh = meshes[_level - 1]
	if wardrobe.wear(slot, model, [covered_by(part), PackedByteArray()]):
		_parts[slot] = part
		if not meshes.is_empty():
			_worn_meshes[slot] = meshes
			_drive()
		solid_body.worn = _parts.values()
		_hide_under()
		if info.get("sewn", {}).has(part):
			_sewn(model, part)
			_move_cloth(model, part, slot)
		_lay_cloth_on()
		return true
	model.free()
	return false


## The cloth of a part that sew.py made, as its pattern's `look` has it. Its colour is `albedo_tint` of the material on the part's mesh.
func _sewn(model: Node3D, part: String) -> void:
	var cloth := ShaderMaterial.new()
	cloth.shader = load("res://addons/aaa_character/shaders/cloth.gdshader")
	var given := {
		"use_uv": true, "weave_normal": load("res://addons/aaa_character/textures/knit_normal.png"),
		"weave_height": load("res://addons/aaa_character/textures/knit_height.png"),
		"stitches": _map(_folder.path_join(part + "_stitches.png")), "stitches_size": info.sewn[part],
	}
	var look: Dictionary = info.get("looks", {}).get(part, {})
	for key: String in look:
		var value: Variant = look[key]
		given[key] = Color(value[0], value[1], value[2], value[3] if value.size() > 3 else 1.0) if value is Array else value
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
	motion.finest = _show_finest
	var how: Dictionary = info.get("moves", {}).get(part, {})
	for key: String in how:
		motion.set(key, how[key])
	solid_body.gap = maxf(solid_body.gap, CLOTH)
	solid_body.sleeve = SLEEVE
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
	return _picked(_levels[_level - 1].numbers, info.covered.get(part, []))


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
				var known: Array = _cut.get(mesh.mesh, [])
				if known.is_empty() or known[0] != wanted:  # a level that comes and goes must not cost this each time
					known = [wanted, AaaWardrobe.trim(mesh.mesh, [_picked(numbers, wanted)])]
					_cut[mesh.mesh] = known
				_whole[mesh] = mesh.mesh
				mesh.mesh = known[1]


## Lets go of what is left of meshes that it no longer wears: put on again from a file, a part comes with new ones.
func _forget() -> void:
	var worn := {}
	for slot: StringName in _parts:
		for mesh: Mesh in _worn_meshes.get(slot, []):
			worn[mesh] = true
		for shown: MeshInstance3D in AaaWardrobe.all_in(wardrobe.worn(slot), "MeshInstance3D"):
			worn[_whole.get(shown, shown.mesh)] = true
	for mesh: Mesh in _cut.keys():
		if not worn.has(mesh):
			_cut.erase(mesh)


func _show_all(mesh: MeshInstance3D) -> void:
	if _whole.has(mesh):
		mesh.mesh = _whole[mesh]
		_whole.erase(mesh)


## Puts a head on that build_head.py made with this body's `neck.json`, from its folder in the project. Returns whether it
## worked. `hair_density` 1 builds every hair, for close-ups (see AaaHair.density).
func put_on_head(folder: String, hair_density := AaaHair.USUAL) -> bool:
	var new := AaaHead.new()
	new.hair_density = hair_density
	new.folder = folder
	if new.mount == Transform3D.IDENTITY and not new.rebuild():
		new.free()
		return false
	new.transform = AaaBodySliders.built_rest(skeleton, skeleton.find_bone("Head")) * new.mount
	if not wardrobe.wear(&"head", new, _without_head(), &"Head"):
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
		hair_motion.finest = _show_finest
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


func _without_head() -> Array[PackedByteArray]:
	var hidden := PackedByteArray()
	hidden.resize((_levels[_level - 1].mesh as ArrayMesh).surface_get_array_len(1))
	hidden.fill(1)
	return [PackedByteArray(), hidden]


func _process(delta: float) -> void:
	if fixed_level > 0:
		show_level(fixed_level)
	elif _levels.size() > 1 and is_inside_tree():
		var camera := get_viewport().get_camera_3d()
		if camera != null:
			show_level(level_at(pixels_per_metre(camera)))
	var slow := not solid_body.in_engine and not far_helpers
	solid_body.every = 2 if slow and _levels.size() > 2 and _level >= _levels.size() - 1 else 1
	# What nobody can see from there is not worked out. An arm in a leg is seen from anywhere.
	var last := _levels.size() > 1 and _level == _levels.size() and not far_helpers
	for helper: SkeletonModifier3D in [joint_limits, pelvis, collarbones, forearms]:
		_let_work(helper, not last, delta)
	_let_work(solid_body, not last or not slow, delta)
	solid_body.swing = move_toward(solid_body.swing, 0.0 if last else 1.0, delta / FADE)


## Lets one of the modifiers rest or work. It lets go slowly, or an arm would jump.
func _let_work(helper: SkeletonModifier3D, works: bool, delta: float) -> void:
	var before: float = _help.get(helper, 1.0)
	var wanted := 1.0 if works else 0.0
	if before == wanted:
		return
	var help := move_toward(before, wanted, delta / FADE)
	_help[helper] = help
	# `active` and `influence` belong to whoever set them. Only on the way is `influence` less than that.
	if before == 0.0 or before == 1.0 or helper.influence != _faded[helper]:
		_own[helper] = helper.influence
	helper.set("resting", help == 0.0)
	helper.influence = _own[helper] * (help if help > 0.0 else 1.0)
	_faded[helper] = helper.influence
	if helper == solid_body and works and help < 0.5:
		solid_body.settle()  # what it remembers is from before


## How many pixels one metre of the body has on the camera's screen, where it is nearest.
func pixels_per_metre(camera: Camera3D) -> float:
	var tall: float = info.get("measured", {}).get("stature", 1.7)
	var on := skeleton.global_transform
	var size := on.basis.get_scale().y
	var middle := on * (Vector3.UP * tall * 0.5)
	var high := camera.get_viewport().get_visible_rect().size.y
	if camera.projection == Camera3D.PROJECTION_ORTHOGONAL:
		return size * high / camera.size
	var reach := 0.5 * tall * size
	var up := clampf(camera.global_position.y - middle.y, -reach, reach)
	var away := camera.global_position.distance_to(middle + Vector3.UP * up)
	var tilt := camera.get_camera_projection().y.y  # 1 / tan of half the angle that it sees
	return size * high * 0.5 * tilt / maxf(away, 0.05)


## The lightest version whose outline is no more than `pixels` off when a metre is this many pixels.
func level_at(per_metre: float) -> int:
	var out := 1
	for i in range(1, _levels.size()):
		# A little more is asked for a change than for staying.
		var most := pixels * (STAY if i < _level else 1.0 / STAY)
		if float(_levels[i].about.off) * per_metre > most:
			break
		out = i + 1
	return out


## Shows one of the versions now, 1 the finest.
func show_level(number: int) -> void:
	number = clampi(number, 1, _levels.size())
	if number == _level:
		return
	_level = number
	var driving := joints.filter(func(driver: SkeletonModifier3D) -> bool: return driver.active)
	for driver: SkeletonModifier3D in driving:  # They must let go of the old meshes' shapes before those have other numbers.
		driver.active = false
	_swap_meshes()
	for driver: SkeletonModifier3D in driving:
		driver.active = true


## What goes over the body's meshes for hair or cloth to slide on needs the finest ones, from however far away it does so: up close
## it would lie on corners. For that moment only, so the joints' shapes stay as they are.
func _show_finest(on: bool) -> void:
	var shown := _level
	if shown == 1 or _levels.size() < 2:
		return
	if on:
		_level = 1
		_swap_meshes()
		_level = shown
	else:
		_swap_meshes()


## Gives the skin and the clothes the meshes of the level.
func _swap_meshes() -> void:
	var hides := {&"head": _without_head()}
	for slot: StringName in _parts:
		hides[slot] = [covered_by(_parts[slot]), PackedByteArray()] as Array[PackedByteArray]
	_keep_shapes(skin, func() -> void: wardrobe.change_body(_levels[_level - 1].mesh, hides))
	for slot: StringName in _worn_meshes:
		var part := wardrobe.worn(slot)
		if part != null:
			var worn: MeshInstance3D = AaaWardrobe.all_in(part, "MeshInstance3D")[0]
			_whole.erase(worn)
			_keep_shapes(worn, func() -> void: worn.mesh = _worn_meshes[slot][_level - 1])
	_hide_under()


## A mesh instance knows how strong its shapes are by their numbers, which differ from mesh to mesh.
func _keep_shapes(of: MeshInstance3D, change: Callable) -> void:
	var before := {}
	var finest: ArrayMesh = _levels[0].mesh  # has the shapes of all the others
	for i in finest.get_blend_shape_count():
		var shape := finest.get_blend_shape_name(i)
		var at := of.find_blend_shape_by_name(shape)
		if at >= 0:
			before[shape] = of.get_blend_shape_value(at)
	change.call()
	for i in finest.get_blend_shape_count():
		var shape := finest.get_blend_shape_name(i)
		var at := of.find_blend_shape_by_name(shape)
		if at >= 0:
			of.set_blend_shape_value(at, before.get(shape, 0.0))


func _file(index: int) -> String:
	return _levels[index].about.file if index < _levels.size() else "body"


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


static func _mesh_of(path: String) -> Mesh:
	var model := _model(path)
	if model == null:
		return null
	var out: Mesh = (AaaWardrobe.all_in(model, "MeshInstance3D")[0] as MeshInstance3D).mesh
	model.free()
	return out


## An imported scene in a project, or a file anywhere else.
static func _model(path: String) -> Node3D:
	if path.begins_with("res://") and ResourceLoader.exists(path):
		return (load(path) as PackedScene).instantiate()
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	if document.append_from_file(path, state) != OK:
		return null
	return document.generate_scene(state)
