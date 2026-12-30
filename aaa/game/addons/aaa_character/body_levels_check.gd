extends SceneTree
## Compares the lighter versions of a body with the full one:
## godot --path . -s res://addons/aaa_character/body_levels_check.gd -- <pictures folder or -> <body folder>...
## Prints "BUILD LEVELS <json>" for each.

const POSES := {"rest": {}, "bent": {"LeftUpperLeg": [Vector3.RIGHT, -80.0], "LeftLowerLeg": [Vector3.RIGHT, 100.0], "RightLowerArm": [Vector3.UP, 100.0], "RightUpperArm": [Vector3.FORWARD, 60.0]}}

var _camera := Camera3D.new()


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
		var report := {"name": folder.get_file(), "full": full.level, "levels": [], "at": {}}
		for one: AaaBody in [full, body]:
			root.add_child(one)
			one.wear("suit")
			one.sliders.set_sliders({"weight": 0.6, "height": -0.4})
		for i in body.info.levels.body.size():
			body.fixed_level = i + 1
			await create_timer(2.0 * AaaBody.FADE).timeout
			report.levels.append(_told(body))
			report.levels[-1].helpers = body.solid_body.active
			report.levels[-1].every = body.solid_body.every
		body.fixed_level = 0
		for size: float in [0.4, 1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 16.0, 8.0, 4.0, 2.0, 1.0]:  # metres, away and back
			_camera.position = Vector3(0.0, 0.9, size)
			await _frames(2)
			report.at["%s%.1f" % ["back " if report.at.has("32.0") else "", size]] = body.level
		report.steady = _steady(body)
		_camera.position = Vector3(0.0, 0.9, 1.0)
		await create_timer(2.0 * AaaBody.FADE).timeout
		report.awake = body.solid_body.active and body.solid_body.influence == 1.0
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
