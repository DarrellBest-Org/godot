extends SceneTree
## Renders a 4 x 3 x 0.3 m concrete wall breaking into clustered Voronoi chunks, for tests/test_fracture.py:
##
##     godot --path game --script res://addons/aaa_destruction/fracture_render_check.gd -- <out dir>
##
## (Needs a renderer; prints "BUILD FRACTURE_RENDER {json}".) Saves 1280 x 720 frames:
## - intact.png: unbroken StaticBody3D wall on a dark concrete floor under a shadowed sun and blue sky;
## - held.png: the same wall drawn from its fractured chunks held frozen in place (checks visual continuity);
## - hit.png: ~0.3 s after break_at() with hold_radius 1.2 m, chunks blasted forward mid-air;
## - settled.png: ~3.0 s after break_at(), blue sky through the hole and raw-concrete debris lying on the floor.

const FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")

const FRAME_SIZE := Vector2i(1280, 720)
const WALL_SIZE := Vector3(4.0, 3.0, 0.3)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: fracture_render_check.gd -- <out dir>")
		quit(1)
		return
	var out_dir := args[0]
	DirAccess.make_dir_recursive_absolute(out_dir)
	root.size = FRAME_SIZE

	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.18, 0.45, 0.90)
	sky_mat.sky_horizon_color = Color(0.55, 0.76, 0.96)
	sky_mat.ground_bottom_color = Color(0.24, 0.23, 0.22)
	sky_mat.ground_horizon_color = Color(0.45, 0.44, 0.42)
	var sky := Sky.new()
	sky.sky_material = sky_mat
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_SKY
	world.environment.sky = sky
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	world.environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	root.add_child(world)

	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.light_energy = 1.8
	sun.directional_shadow_max_distance = 40.0
	root.add_child(sun)
	sun.look_at_from_position(Vector3(-6.0, 9.0, 7.0), Vector3(0.0, 1.4, 0.0))

	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.22, 0.22, 0.23)
	floor_mat.roughness = 0.92
	var floor_body := StaticBody3D.new()
	floor_body.position = Vector3(0.0, -0.5, 0.0)
	var fcol := CollisionShape3D.new()
	var fshape := BoxShape3D.new()
	fshape.size = Vector3(60.0, 1.0, 60.0)
	fcol.shape = fshape
	floor_body.add_child(fcol)
	var fmesh := MeshInstance3D.new()
	var fbox := BoxMesh.new()
	fbox.size = Vector3(60.0, 1.0, 60.0)
	fbox.material = floor_mat
	fmesh.mesh = fbox
	floor_body.add_child(fmesh)
	root.add_child(floor_body)

	var outer_mat := _concrete_material(Color(0.42, 0.41, 0.39), 0.88, true)
	var inner_mat := _concrete_material(Color(0.80, 0.78, 0.74), 0.96, false)

	var wall := FractureBody.new()
	wall.size = WALL_SIZE
	wall.chunk_count = 120
	wall.rng_seed = 7
	wall.density = 2400.0
	wall.outer_material = outer_mat
	wall.inner_material = inner_mat
	wall.cluster_point = Vector3(0.0, 0.05, 0.0)
	wall.cluster_radius = 1.0
	wall.cluster_share = 0.65
	wall.prepare_in_thread = false
	wall.small_piece_size = 0.0
	wall.position = Vector3(0.0, WALL_SIZE.y * 0.5 + 0.005, 0.0)
	root.add_child(wall)

	var camera := Camera3D.new()
	camera.fov = 52.0
	camera.far = 80.0
	root.add_child(camera)
	camera.look_at_from_position(Vector3(0.85, 1.65, 5.2), Vector3(0.0, 1.4, 0.0))

	await _shoot(out_dir.path_join("intact.png"), 6)

	# Swap to fractured pieces frozen in place so tests can compare intact vs held-fractured continuity.
	wall.hold_radius = 100.0
	wall.break_at(Vector3(0.0, 1.55, 1000.0), 0.0)
	await _shoot(out_dir.path_join("held.png"), 4)

	# Release the blast zone (~1.2 m radius on the wall plane) from 0.65 m behind the wall so chunks clear the hole.
	wall.hold_radius = 1.35
	var released := wall.break_at(Vector3(0.0, 1.55, -0.65), 220.0)
	var held_remaining := 0
	for b in wall.live_chunks():
		held_remaining += int(b.freeze)
	for _frame in 18:  # 0.3 s at 60 Hz
		await physics_frame
	await _shoot(out_dir.path_join("hit.png"), 1)
	for _frame in 162:  # total 3.0 s at 60 Hz
		await physics_frame
	await _shoot(out_dir.path_join("settled.png"), 1)

	var floor_pieces := 0
	for b in wall.live_chunks():
		if not b.freeze and b.global_position.y > -0.05 and b.global_position.y < 0.7 and b.global_position.z > 0.2:
			floor_pieces += 1
	var stats := {
		"size": [FRAME_SIZE.x, FRAME_SIZE.y],
		"released": released,
		"held": held_remaining,
		"floor_pieces": floor_pieces,
		"wall_rect": _project_rect(camera, [Vector3(-1.85, 0.15, 0.15), Vector3(1.85, 2.85, 0.15)]),
		"hole_sky_rect": _project_rect(camera, [Vector3(-0.45, 1.85, 0.0), Vector3(0.45, 2.35, 0.0)]),
		"sky_ref_rect": _project_rect(camera, [Vector3(-1.5, 3.25, 0.0), Vector3(1.5, 3.65, 0.0)]),
		"floor_rect": _project_rect(camera, [
			Vector3(-2.2, 0.0, 0.4), Vector3(2.2, 0.0, 0.4),
			Vector3(-2.2, 0.0, 3.0), Vector3(2.2, 0.0, 3.0),
		]),
	}
	wall.queue_free()
	FractureBody.clear_live_bodies()
	await process_frame
	print("BUILD FRACTURE_RENDER " + JSON.stringify(stats))
	quit(0)


func _concrete_material(albedo: Color, roughness: float, with_grain: bool) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = albedo
	mat.roughness = roughness
	if with_grain:
		var img := Image.create_empty(128, 128, false, Image.FORMAT_RGB8)
		var noise := FastNoiseLite.new()
		noise.seed = 42
		noise.frequency = 0.08
		noise.fractal_octaves = 3
		for y in 128:
			for x in 128:
				var v := clampf(0.92 + 0.14 * noise.get_noise_2d(x, y), 0.75, 1.0)
				img.set_pixel(x, y, Color(v, v, v))
		img.generate_mipmaps()
		mat.albedo_texture = ImageTexture.create_from_image(img)
	return mat


func _project_rect(camera: Camera3D, points: Array[Vector3]) -> Array[int]:
	var x0 := FRAME_SIZE.x
	var y0 := FRAME_SIZE.y
	var x1 := 0
	var y1 := 0
	for p in points:
		var s := camera.unproject_position(p)
		x0 = mini(x0, clampi(int(floorf(s.x)), 0, FRAME_SIZE.x - 1))
		y0 = mini(y0, clampi(int(floorf(s.y)), 0, FRAME_SIZE.y - 1))
		x1 = maxi(x1, clampi(int(ceilf(s.x)), 0, FRAME_SIZE.x - 1))
		y1 = maxi(y1, clampi(int(ceilf(s.y)), 0, FRAME_SIZE.y - 1))
	return [x0, y0, x1, y1]


func _shoot(path: String, settle_frames: int) -> void:
	for _i in settle_frames:
		await process_frame
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(path)
