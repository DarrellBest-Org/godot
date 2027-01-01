extends SceneTree
## Compares the lighter versions of a body with the full one:
## godot --path . -s res://addons/aaa_character/body_levels_check.gd -- <pictures folder or -> <body folder>...
## Prints "BUILD LEVELS <json>" for each.

const POSES := {"rest": {}, "bent": {"LeftUpperLeg": [Vector3.RIGHT, -80.0], "LeftLowerLeg": [Vector3.RIGHT, 100.0], "RightLowerArm": [Vector3.UP, 100.0], "RightUpperArm": [Vector3.FORWARD, 60.0]}}

const LEFT_OUT := "right_knee_45"
const Arms := preload("res://addons/aaa_character/solid_body_check.gd")

var _camera := Camera3D.new()
var _deep := 0.0
var _layered: Array[String] = []  # what went wrong when hair was laid on a suit under something else
var _left_out := {}  # what the lightest suit lacked as it was built, and what then


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var out := OS.get_cmdline_user_args()
	_stage()
	root.size = Vector2i(1000, 1000)
	RenderingServer.render_loop_enabled = false  # until there is something to draw
	for folder in out.slice(1):
		var full := AaaBody.from(folder, true)
		var body := AaaBody.from(folder)
		var report := {"name": folder.get_file(), "engine": ClassDB.class_exists("LimbCollisionSolver3D"), "full": full.level, "levels": [], "at": {}}
		for one: AaaBody in [full, body]:
			root.add_child(one)
			one.wear("suit")
			one.sliders.set_sliders({"weight": 0.6, "height": -0.4})
		for i in body.info.levels.body.size():
			body.fixed_level = i + 1
			await create_timer(2.0 * AaaBody.FADE).timeout
			report.levels.append(_told(body))
			report.levels[-1].helpers = not body.solid_body.resting
			report.levels[-1].every = body.solid_body.every
			report.levels[-1].joints = not body.joint_limits.resting
			report.levels[-1].deep = await _arms(body)
		body.fixed_level = 0
		report.walk = await _walk(body)
		body.fixed_level = 0
		for size: float in [0.4, 1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 16.0, 8.0, 4.0, 2.0, 1.0]:  # metres, away and back
			_camera.position = Vector3(0.0, 0.9, size)
			await _frames(2)
			report.at["%s%.1f" % ["back " if report.at.has("32.0") else "", size]] = body.level
		report.steady = _steady(body)
		_camera.position = Vector3(0.0, 0.9, 1.0)
		await create_timer(2.0 * AaaBody.FADE).timeout
		report.awake = not body.solid_body.resting and body.solid_body.influence == 1.0
		report.kept = await _kept(body)
		report.finest = await _finest(body)
		report.under = await _under(body)
		report.layered = _layered
		report.left_out = _left_out
		body.fixed_level = 0
		body.wardrobe.take_off(&"suit").free()
		full.wardrobe.take_off(&"suit").free()
		await _frames(2)
		report.bare = _told(body)
		if out[0] != "-":
			for one: AaaBody in [full, body]:
				one.wear("suit")
			RenderingServer.render_loop_enabled = true
			await _pictures(out[0], full, body)
			RenderingServer.render_loop_enabled = false
		print("BUILD LEVELS ", JSON.stringify(report))
		full.free()
		body.free()
	quit()


## What hair is laid on at each level, and what of the body that changed for good. A lighter body is no use for it, and
## nobody may see that there was another for a moment.
func _finest(body: AaaBody) -> Array[String]:
	var wrong: Array[String] = []
	var worn: MeshInstance3D = AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D")[0]
	body.fixed_level = 1
	await _frames(3)
	var wanted := [_vertices(body.skin.mesh), _vertices(worn.mesh)]
	for number in range(1, body.info.levels.body.size() + 1):
		body.fixed_level = number
		await _frames(3)
		var before := [_vertices(body.skin.mesh), _vertices(worn.mesh), _strengths(body.skin), _strengths(worn)]
		body._show_finest(true)
		if [_vertices(body.skin.mesh), _vertices(worn.mesh)] != wanted:
			wrong.append("not the finest at level %d" % number)
		for shape: String in before[2]:
			if _strengths(body.skin)[shape] != before[2][shape]:
				wrong.append("%s at level %d" % [shape, number])
		body._show_finest(false)
		if [_vertices(body.skin.mesh), _vertices(worn.mesh), _strengths(body.skin), _strengths(worn)] != before or body.level != number:
			wrong.append("not back at level %d" % number)
	if _strengths(body.skin).values().max() == 0.0:
		wrong.append("nothing was bent")
	return wrong


static func _strengths(mesh: MeshInstance3D) -> Dictionary:
	var out := {}
	for property in mesh.get_property_list():
		if property.name.begins_with("blend_shapes/"):
			out[property.name] = mesh.get(property.name)
	return out


## What share of the suit's triangles is drawn at each level, there and back, when something worn over it covers its upper
## half, and how much once that is off.
func _under(body: AaaBody) -> Array[float]:
	var suit: MeshInstance3D = AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D")[0]
	var arrays := (body._worn_meshes[&"suit"][0] as Mesh).surface_get_arrays(0)
	var high := []
	for v in arrays[Mesh.ARRAY_VERTEX].size():
		if arrays[Mesh.ARRAY_VERTEX][v].y > 1.0:
			var number: Vector2 = arrays[Mesh.ARRAY_TEX_UV2][v]
			high.append(roundi(number.x * 256.0) + roundi(number.y * 256.0) * 256)
	body.info.covered_parts = {"over": {"suit": high}}
	body.wardrobe.wear(&"top", Node3D.new())
	body._parts[&"top"] = "over"
	body.call("_hide_under")
	var out: Array[float] = []
	var count: int = body.info.levels.body.size()
	var finest := []
	_layered.clear()
	for number: int in range(1, count + 1) + range(count, 0, -1) + [-1]:
		if number < 0:
			body.wardrobe.take_off(&"top").free()
		else:
			body.fixed_level = number
		await _frames(3)
		if number > 0:
			Arms.pose(body.skeleton, 0.4 * out.size())
			await _frames(1)
			var before := [_vertices(body.skin.mesh), _triangles(suit.mesh), _strengths(body.skin), _strengths(suit)]
			finest = [before[0], before[1]] if out.is_empty() else finest
			body._show_finest(true)
			if [_vertices(body.skin.mesh), _triangles(suit.mesh)] != finest:
				_layered.append("not the finest at level %d" % number)
			for shape: String in before[2]:
				if _strengths(body.skin)[shape] != before[2][shape]:
					_layered.append("%s at level %d" % [shape, number])
			body._show_finest(false)
			if [_vertices(body.skin.mesh), _triangles(suit.mesh), _strengths(body.skin), _strengths(suit)] != before or body.level != number:
				_layered.append("not back at level %d" % number)
		out.append(snappedf(_triangles(suit.mesh) / float(_triangles(body._worn_meshes[&"suit"][absi(number) - 1])), 0.001))
	body.skeleton.reset_bone_poses()
	return out


## How deep (mm) an animation that leads the arms through the legs and the trunk gets them there.
func _arms(body: AaaBody) -> float:
	_deep = 0.0
	var rig := body.skeleton
	var see := func() -> void: _deep = maxf(_deep, maxf(body.solid_body.deepest(0), body.solid_body.deepest(1)))
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	for frame in 300:
		Arms.pose(rig, frame / 30.0)
		if frame == 3:
			rig.skeleton_updated.connect(see)
		rig.advance(1.0 / 30.0)
		await process_frame
	rig.skeleton_updated.disconnect(see)
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_IDLE
	rig.reset_bone_poses()
	body.solid_body.settle()
	return _deep * 1000.0


## The same while the camera goes away and comes back, stays where the last level begins and ends, and cuts from near to
## far, on a small and on a 4K screen. Returns for each part how deep the arms were (mm), that in pixels, and which levels
## were shown.
func _walk(body: AaaBody) -> Dictionary:
	var out := {}
	var rig := body.skeleton
	var now := {}
	var see := func() -> void: now.deep = maxf(body.solid_body.deepest(0), body.solid_body.deepest(1))
	var size := root.size
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_MANUAL
	rig.skeleton_updated.connect(see)
	for screen: Vector2i in [Vector2i(1000, 1000), Vector2i(3840, 2160)]:
		root.size = screen
		_camera.position = Vector3(0.0, 0.9, 1.0)
		var edge: float = body.pixels_per_metre(_camera) * float(body.info.levels.body[-1].off) / body.pixels
		for way: String in ["out", "back", "edge", "cuts"]:
			var deepest := 0.0
			var pixels := 0.0
			var levels := {}
			for frame in 240:
				var share := frame / 239.0
				var away := edge * lerpf(0.5, 20.0, share * share)
				match way:
					"back":
						away = edge * lerpf(20.0, 0.5, sqrt(share))
					"edge":
						away = edge * (1.0 + 0.25 * sin(frame * 0.4))
					"cuts":
						away = edge * (0.3 if frame % 40 < 20 else 3.0)
				_camera.position = Vector3(0.0, 0.9, away)
				Arms.pose(rig, frame / 30.0)
				await process_frame
				rig.advance(1.0 / 30.0)
				await process_frame
				levels[body.level] = true
				if frame > 3:
					deepest = maxf(deepest, now.deep)
					pixels = maxf(pixels, now.deep * body.pixels_per_metre(_camera))
			out["%s %d" % [way, screen.y]] = {"deep": deepest * 1000.0, "pixels": pixels, "levels": levels.keys()}
	root.size = size
	rig.skeleton_updated.disconnect(see)
	rig.modifier_callback_mode_process = Skeleton3D.MODIFIER_CALLBACK_MODE_PROCESS_IDLE
	rig.reset_bone_poses()
	body.solid_body.settle()
	return out


## Walks through all levels and back with sliders, bent joints and a change of clothes at once, after a game has turned some
## modifiers off and others down. Returns what did not stay as the game or the pose had it.
func _kept(body: AaaBody) -> Array[String]:
	var wrong: Array[String] = []
	var helpers: Array[SkeletonModifier3D] = [body.joint_limits, body.pelvis, body.collarbones, body.solid_body, body.forearms]
	var last: int = body._levels.size()
	var wait := 2.0 * AaaBody.FADE
	body.sliders.set_sliders({"weight": 0.6, "height": -0.4})
	for turn: Array in [["LeftLowerLeg", 60.0], ["RightLowerLeg", 60.0]]:
		var at := body.skeleton.find_bone(turn[0])
		body.skeleton.set_bone_pose_rotation(at, body.skeleton.get_bone_rest(at).basis.get_rotation_quaternion() * Quaternion(Vector3.RIGHT, deg_to_rad(turn[1])))
	body.fixed_level = 1
	await create_timer(wait).timeout
	# What the game wants: some off, some at a part of their strength.
	helpers[0].influence = 0.4
	helpers[1].active = false
	helpers[1].influence = 0.7
	helpers[3].influence = 0.25
	var off: SkeletonModifier3D = null
	for driver in body.joints:
		if driver.name == "LeftLowerLegShapes":
			off = driver
			driver.active = false
		elif driver.name == "RightLowerLegShapes":
			driver.influence = 0.5
	var wanted := helpers.map(func(one: SkeletonModifier3D) -> Array: return [one.active, one.influence])
	var joints := body.joints.map(func(one: SkeletonModifier3D) -> Array: return [one.active, one.influence])
	await _frames(3)
	var bent := _bent(body)
	if off != null and (bent.is_empty() or bent.values().max() <= 0.1):
		wrong.append("no joint shows a shape, so this tells nothing")
	var numbers := range(2, last + 1) + range(last - 1, 0, -1)
	var omitted := []
	for i in numbers.size():
		body.fixed_level = numbers[i]
		if numbers[i] == last - 1:  # new clothes on the way out and on the way back
			body.wardrobe.take_off(&"suit").free()
			body.wear("suit")
			omitted = _without_a_knee(body)
			if LEFT_OUT not in omitted:
				wrong.append("the suit had no %s to leave out" % LEFT_OUT)
		await create_timer(wait).timeout
		var where := "level %d, step %d: " % [numbers[i], i]
		for j in helpers.size():
			if [helpers[j].active, helpers[j].influence] != wanted[j]:
				wrong.append("%s%s has %s, not %s" % [where, helpers[j].name, [helpers[j].active, helpers[j].influence], wanted[j]])
		for j in body.joints.size():
			if [body.joints[j].active, body.joints[j].influence] != joints[j]:
				wrong.append("%s%s has %s, not %s" % [where, body.joints[j].name, [body.joints[j].active, body.joints[j].influence], joints[j]])
		var now := _bent(body)
		for shape: String in bent:
			if numbers[i] == last and shape.trim_prefix("suit ") in omitted:
				if now.has(shape):
					wrong.append("%s%s is there, so this tells nothing" % [where, shape])
				continue
			if absf(now.get(shape, -1.0) - bent[shape]) > 0.001:
				wrong.append("%s%s shows %.3f, not %.3f" % [where, shape, now.get(shape, -1.0), bent[shape]])
		var told := _told(body)
		if absf(told.weight - 0.6) > 0.001 or absf(told.get("suit_weight", 0.0) - 0.6) > 0.001:
			wrong.append(where + "the weight is lost")
	# Near again, the shape that was missing far away has to follow the knee, not only have its old strength.
	var knee := body.skeleton.find_bone("RightLowerLeg")
	var before := _bent(body)
	body.skeleton.set_bone_pose_rotation(knee, body.skeleton.get_bone_rest(knee).basis.get_rotation_quaternion() * Quaternion(Vector3.RIGHT, deg_to_rad(45.0)))
	await _frames(3)
	var follows := _bent(body)
	for shape: String in follows:
		if shape == "suit " + LEFT_OUT and absf(follows[shape] - before.get(shape, 0.0)) < 0.1:
			wrong.append("%s does not follow the knee: %.3f, then %.3f" % [shape, before.get(shape, 0.0), follows[shape]])
		if shape.begins_with("suit ") and absf(follows[shape] - follows["skin " + shape.trim_prefix("suit ")]) > 0.001:
			wrong.append("%s is %.3f, but not on the skin" % [shape, follows[shape]])
	# A game that changes its mind while they let go, while they rest, and while they come back.
	body.fixed_level = last
	await _frames(2)
	helpers[2].influence = 0.6
	helpers[4].active = false
	await create_timer(wait).timeout
	helpers[0].influence = 0.9
	helpers[3].active = false
	body.fixed_level = 1
	await _frames(2)
	helpers[1].influence = 0.3
	await create_timer(wait).timeout
	var after: Array[Array] = [[true, 0.9], [false, 0.3], [true, 0.6], [false, 0.25], [false, 1.0]]
	for j in helpers.size():
		if helpers[j].active != after[j][0] or absf(helpers[j].influence - after[j][1]) > 0.001:
			wrong.append("changed on the way: %s has %s, not %s" % [helpers[j].name, [helpers[j].active, helpers[j].influence], after[j]])
	for one: SkeletonModifier3D in helpers + body.joints:
		one.active = true
		one.influence = 1.0
	body.skeleton.reset_bone_poses()
	return wrong


## The lightest suit without the first shape of the right knee, as `build_body.py` leaves out what moves too little on it.
## Returns all that the finest suit has and this one now lacks, or nothing if the finest lacks that shape.
func _without_a_knee(body: AaaBody) -> Array[String]:
	var meshes: Array = body._worn_meshes.get(&"suit", [])
	var omitted: Array[String] = []
	if meshes.is_empty():
		return omitted
	var full: ArrayMesh = meshes[-1]
	if LEFT_OUT not in _shapes(meshes[0]):
		return omitted
	var lacked := _shapes(meshes[0]).filter(func(shape: String) -> bool: return shape not in _shapes(full))
	var fewer := ArrayMesh.new()
	fewer.blend_shape_mode = full.blend_shape_mode
	var kept := []
	for i in full.get_blend_shape_count():
		if full.get_blend_shape_name(i) != StringName(LEFT_OUT):
			kept.append(i)
			fewer.add_blend_shape(full.get_blend_shape_name(i))
	for i in full.get_surface_count():
		var all := full.surface_get_blend_shape_arrays(i)
		var some: Array[Array] = []
		for at: int in kept:
			some.append(all[at])
		fewer.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, full.surface_get_arrays(i), some)
	for mesh: MeshInstance3D in AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D"):
		if mesh.mesh == full:
			mesh.mesh = fewer
	meshes[-1] = fewer
	body.wardrobe.put_on.emit(&"suit", body.wardrobe.worn(&"suit"))  # as if it came like that
	for shape in _shapes(meshes[0]):
		if shape not in _shapes(fewer):
			omitted.append(shape)
	_left_out = {"built": lacked, "now": omitted}
	return omitted


func _shapes(mesh: ArrayMesh) -> Array:
	return range(mesh.get_blend_shape_count()).map(func(i: int) -> String: return mesh.get_blend_shape_name(i))


## How strong the shapes of the knees are, on the skin and on the suit.
func _bent(body: AaaBody) -> Dictionary:
	var out := {}
	var meshes := {"skin": body.skin, "suit": AaaWardrobe.all_in(body.wardrobe.worn(&"suit"), "MeshInstance3D")[0]}
	for driver in body.joints:
		if driver.name in [&"LeftLowerLegShapes", &"RightLowerLegShapes"]:
			for i: int in driver.call("get_pose_count"):
				var shape: StringName = driver.call("get_pose_blend_shape", i)
				for of: String in meshes:
					var at: int = meshes[of].find_blend_shape_by_name(shape)
					if at >= 0:
						out["%s %s" % [of, shape]] = meshes[of].get_blend_shape_value(at)
	return out


## What the skin and the suit are at this moment.
func _told(body: AaaBody) -> Dictionary:
	var suit := body.wardrobe.worn(&"suit")
	var out := {"level": body.level, "vertices": _vertices(body.skin.mesh), "triangles": _triangles(body.skin.mesh)}
	out.weight = body.skin.get_blend_shape_value(body.skin.find_blend_shape_by_name("weight_up"))
	if suit != null:
		var cloth: MeshInstance3D = AaaWardrobe.all_in(suit, "MeshInstance3D")[0]
		out.suit = _vertices(cloth.mesh)
		out.suit_weight = cloth.get_blend_shape_value(cloth.find_blend_shape_by_name("weight_up"))
	return out


func _vertices(mesh: Mesh) -> int:
	var out := 0
	for surface in mesh.get_surface_count():
		out += mesh.surface_get_arrays(surface)[Mesh.ARRAY_VERTEX].size()
	return out


func _triangles(mesh: Mesh) -> int:
	var out := 0
	for surface in mesh.get_surface_count():
		out += mesh.surface_get_arrays(surface)[Mesh.ARRAY_INDEX].size() / 3
	return out


## Whether somebody who stands just where two levels meet keeps the one that they have.
func _steady(body: AaaBody) -> bool:
	for i in range(1, body._levels.size()):
		var at := body.pixels / float(body._levels[i].about.off)
		for level in [i, i + 1]:
			body.show_level(level)
			if body.level_at(at) != level:
				return false
	return true


func _pictures(folder: String, full: AaaBody, body: AaaBody) -> void:
	for pose: String in POSES:
		for one: AaaBody in [full, body]:
			one.sliders.set_sliders({"weight": 0.0, "height": 0.0})
			one.skeleton.reset_bone_poses()
			for bone: String in POSES[pose]:
				var at := one.skeleton.find_bone(bone)
				var turn: Array = POSES[pose][bone]
				var before := one.skeleton.get_bone_global_rest(one.skeleton.get_bone_parent(at)).basis.get_rotation_quaternion()
				var by := before.inverse() * Quaternion(turn[0], deg_to_rad(turn[1])) * before
				one.skeleton.set_bone_pose_rotation(at, by * one.skeleton.get_bone_rest(at).basis.get_rotation_quaternion())
		for i in range(0, body._levels.size() + 1):
			full.visible = i == 0
			body.visible = i > 0
			body.fixed_level = maxi(i, 1)
			_camera.position = Vector3(-1.4, 1.1, 2.4)
			_camera.look_at(Vector3(0.0, 0.88, 0.0))
			await _frames(12)
			root.get_texture().get_image().save_png(folder.path_join("%s_%s_%d.png" % [full._folder.get_file(), pose, i]))


func _stage() -> void:
	root.add_child(_camera)
	_camera.fov = 40.0
	_camera.near = 0.02
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-35.0, -50.0, 0.0)
	sun.light_energy = 1.6
	sun.shadow_enabled = true
	root.add_child(sun)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.32, 0.34, 0.37)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.5, 0.55, 0.62)
	world.environment.ambient_light_energy = 0.6
	root.add_child(world)
	AaaSkinScatter.fit_lights(root)


func _frames(count: int) -> void:
	for i in count:
		await process_frame
