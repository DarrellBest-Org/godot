extends SceneTree
## Renders a 4 x 3 x 0.3 m concrete wall breaking into relieved Voronoi chunks with concrete dust, crumbs, wall-foot
## rubble from `aaa_rubble`, and settling, for tests/test_fracture.py:
##
##     godot --path game --script res://addons/aaa_destruction/fracture_render_check.gd -- <out dir>
##
## (Needs a renderer; prints "BUILD FRACTURE_RENDER {json}".) Saves 1280 x 720 frames (and copies them to the folder
## named by AAA_KEEP_PICTURES when set):
## - intact.png: unbroken StaticBody3D concrete wall on a dark weathered concrete floor under sun and blue sky;
## - held.png: the same wall drawn from its fractured chunks held frozen in place (verifies zero gap before break);
## - hit.png: ~0.3 s after break_at(), rough chunks blasted forward through a pale concrete dust and crumb burst;
## - settled.png: ~3.5 s after break_at(), dust thinned out, settled frozen chunks lying in matching concrete rubble;
## - edge.png: ~1.0 m close-up of a sunlit broken wall edge showing 3D relief, chipped rim, and exposed aggregate.

const FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")
const FractureFx := preload("res://addons/aaa_destruction/fracture_fx.gd")

const FRAME_SIZE := Vector2i(1280, 720)
const WALL_SIZE := Vector3(4.0, 3.0, 0.3)
const CONCRETE_COLOR := Color(0.60, 0.59, 0.56)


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
	var keep_dir := OS.get_environment("AAA_KEEP_PICTURES")
	if not keep_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(keep_dir)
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

	var floor_mat := _floor_material()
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

	var camera := Camera3D.new()
	camera.fov = 52.0
	camera.far = 80.0
	root.add_child(camera)
	camera.look_at_from_position(Vector3(0.0, 1.6, 7.0), Vector3(0.0, 1.4, 0.0))

	# Prewarm shaders, textures, fragment meshes, decals, and GPUParticles3D pipelines before the first break.
	var children_before_prewarm := root.get_child_count()
	var t_pre := Time.get_ticks_usec()
	await FractureBody.prewarm(root)
	var prewarm_ms := (Time.get_ticks_usec() - t_pre) / 1000.0
	var prewarm_leaked := root.get_child_count() - children_before_prewarm

	# Honest rendered timing (all defaults on, first and later break, 40 and 120 pieces, 4 s after break_at).
	var timing_rendered := await _measure_rendered_timing()

	camera.look_at_from_position(Vector3(0.85, 1.65, 5.2), Vector3(0.0, 1.4, 0.0))

	var wall := FractureBody.new()
	wall.size = WALL_SIZE
	wall.chunk_count = 120
	wall.rng_seed = 7
	wall.density = 2400.0
	wall.concrete_color = CONCRETE_COLOR
	wall.outer_material = FractureFx.outer_concrete_material(Color(0.54, 0.53, 0.50), 0.0, 0.0)
	wall.inner_material = FractureFx.inner_concrete_material(CONCRETE_COLOR, 0.0, 0.0)
	wall.cut_relief = 0.024
	wall.cut_subdivide_step = 0.065
	wall.cluster_point = Vector3(0.0, 0.05, 0.0)
	wall.cluster_radius = 1.0
	wall.cluster_share = 0.65
	wall.prepare_on_ready = true
	wall.prepare_in_thread = false
	wall.enable_dust = true
	wall.spawn_foot_rubble = true
	wall.settle_time = 0.7
	wall.small_piece_size = 0.0
	wall.position = Vector3(0.0, WALL_SIZE.y * 0.5 + 0.005, 0.0)
	root.add_child(wall)

	await _shoot(out_dir, keep_dir, "intact.png", 6)

	# Swap to fractured pieces frozen in place (0 loose chunks => no dust, no foot rubble, zero visible gap).
	wall.hold_radius = 100.0
	wall.break_at(Vector3(0.0, 1.55, 1000.0), 0.0)
	await _shoot(out_dir, keep_dir, "held.png", 4)

	# Release the blast zone (~1.2 m radius on the wall plane) from 0.65 m behind the wall so chunks clear the hole.
	wall.hold_radius = 1.35
	var released := wall.break_at(Vector3(0.0, 1.55, -0.65), 280.0)
	var held_remaining := wall.held_count()
	for _frame in 16:  # ~0.27 s at 60 Hz: chunks mid-air bursting through pale concrete dust and flying crumbs
		await physics_frame
	await _shoot(out_dir, keep_dir, "hit.png", 1)
	for _frame in 194:  # total 3.5 s at 60 Hz: dust thins out, chunks settle and freeze on foot rubble
		await physics_frame
	await _shoot(out_dir, keep_dir, "settled.png", 1)

	# Project stats from the main wide camera before moving to the 1 m broken-edge close-up.
	var wall_rect := _project_rect(camera, [Vector3(-1.85, 0.15, 0.15), Vector3(1.85, 2.85, 0.15)])
	var hole_sky_rect := _project_rect(camera, [Vector3(-0.45, 1.85, 0.0), Vector3(0.45, 2.35, 0.0)])
	var sky_ref_rect := _project_rect(camera, [Vector3(-1.5, 3.25, 0.0), Vector3(1.5, 3.65, 0.0)])
	var floor_rect := _project_rect(camera, [
		Vector3(-2.2, 0.0, 0.4), Vector3(2.2, 0.0, 0.4),
		Vector3(-2.2, 0.0, 3.0), Vector3(2.2, 0.0, 3.0),
	])

	# Frame a sunlit broken edge on the right rim of the breach at ~1.0 m so the sun rakes across the broken concrete.
	var edge_target := _pick_sunlit_edge(wall)
	var edge_cam_pos := edge_target + Vector3(-0.62, 0.06, 0.78)
	camera.fov = 44.0
	camera.look_at_from_position(edge_cam_pos, edge_target)
	await _shoot(out_dir, keep_dir, "edge.png", 4)
	var edge_rect := _project_rect(camera, [
		edge_target + Vector3(-0.18, -0.25, -0.15),
		edge_target + Vector3(0.22, 0.25, 0.15),
	])

	var floor_pieces := 0
	for b in wall.live_chunks():
		if not b.get_meta(&"aaa_held", false) and b.global_position.y > -0.05 \
				and b.global_position.y < 0.75 and b.global_position.z > 0.2:
			floor_pieces += 1
	var foot := wall.get_node_or_null(^"FootRubble")
	var foot_drawn := int(foot.get("stats").get("drawn", 0)) if foot != null else 0
	var stats := {
		"size": [FRAME_SIZE.x, FRAME_SIZE.y],
		"prewarm_ms": prewarm_ms,
		"prewarm_leaked": prewarm_leaked,
		"timing_rendered": timing_rendered,
		"released": released,
		"held": held_remaining,
		"settled": wall.settled_count(),
		"floor_pieces": floor_pieces,
		"total_triangles": wall.triangle_count(),
		"dust_bursts": wall.dust_burst_count,
		"landing_puffs": wall.landing_puff_count,
		"foot_rubble_drawn": foot_drawn,
		"edge_target": [edge_target.x, edge_target.y, edge_target.z],
		"edge_distance_m": edge_cam_pos.distance_to(edge_target),
		"wall_rect": wall_rect,
		"hole_sky_rect": hole_sky_rect,
		"sky_ref_rect": sky_ref_rect,
		"floor_rect": floor_rect,
		"edge_rect": edge_rect,
	}
	wall.queue_free()
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	await process_frame
	print("BUILD FRACTURE_RENDER " + JSON.stringify(stats))
	quit(0)


## Measures rendered break timing with all defaults on (first and later break, 40 and 120 pieces, 4 s each).
func _measure_rendered_timing() -> Dictionary:
	var out := {}
	for pass_i in 2:
		for n in [40, 120]:
			var w := FractureBody.new()
			w.size = WALL_SIZE
			w.chunk_count = n
			w.rng_seed = 7 + pass_i
			w.position = Vector3(0.0, 1.51, 0.0)
			root.add_child(w)
			for _i in 10:
				await process_frame
			var frames: Array[float] = []
			var idle := 0.0
			for _i in 8:
				var q := Time.get_ticks_usec()
				await process_frame
				idle = maxf(idle, (Time.get_ticks_usec() - q) / 1000.0)
			var t0 := Time.get_ticks_usec()
			w.break_at(Vector3(0.0, 1.5, 0.35), 260.0)
			var call_ms := (Time.get_ticks_usec() - t0) / 1000.0
			var broke := -1.0
			while Time.get_ticks_usec() - t0 < 4000000:
				var q := Time.get_ticks_usec()
				await process_frame
				frames.append((Time.get_ticks_usec() - q) / 1000.0)
				if broke < 0.0 and w.is_broken:
					broke = (Time.get_ticks_usec() - t0) / 1000.0
			var sorted := frames.duplicate()
			sorted.sort()
			sorted.reverse()
			# A software renderer draws few frames in 4 s, and the foot rubble is applied over many: wait for it, untimed.
			var give_up := Time.get_ticks_msec() + 60000
			while w.get(&"_foot_rubble") == null and Time.get_ticks_msec() < give_up:
				await process_frame
			var foot := w.get_node_or_null(^"FootRubble")
			var foot_drawn := int(foot.get("stats").get("drawn", 0)) if foot != null else 0
			out["p%d_n%d" % [pass_i, n]] = {
				"call_ms": call_ms, "pieces_after_ms": broke, "idle_max": idle,
				"worst": sorted.slice(0, 5), "median": sorted[sorted.size() / 2],
				"frames": frames.size(), "broken": w.is_broken, "foot_drawn": foot_drawn,
			}
			w.queue_free()
			FractureBody.clear_live_bodies()
			FractureBody.clear_settled_bodies()
			await process_frame
	return out


## Picks a held chunk along the right-hand rim of the breach (x > 0.45, y near mid-wall) whose broken face catches
## the raking sun from upper-left-front. Returns the world point on its breach-facing edge.
func _pick_sunlit_edge(wall: FractureBody) -> Vector3:
	var best_pt := Vector3(0.95, 1.55, 0.0)
	var best_score := INF
	var aim := Vector3(0.95, 1.55, 0.0)
	for body in wall.live_chunks():
		if not body.get_meta(&"aaa_held", false):
			continue
		var p := body.global_position
		if p.x < 0.45 or p.y < 0.85 or p.y > 2.25:
			continue
		# Prefer the held chunk on the right side closest to the breach center so its left cut face is exposed.
		var mi := body.get_child(0) as MeshInstance3D
		if mi == null or mi.mesh == null or mi.mesh.get_surface_count() < 2:
			continue
		var inner_verts: PackedVector3Array = mi.mesh.surface_get_arrays(1)[Mesh.ARRAY_VERTEX]
		var left_pt := p
		var min_x := INF
		for v in inner_verts:
			var wp := body.global_transform * v
			if wp.x < min_x:
				min_x = wp.x
				left_pt = wp
		var score := Vector2(left_pt.x - aim.x, (left_pt.y - aim.y) * 1.4).length()
		if score < best_score:
			best_score = score
			best_pt = Vector3(left_pt.x + 0.04, clampf(p.y, 1.15, 1.95), 0.0)
	return best_pt


func _floor_material() -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.21, 0.21, 0.22)
	mat.roughness = 0.93
	var img := Image.create_empty(256, 256, false, Image.FORMAT_RGB8)
	var noise := FastNoiseLite.new()
	noise.seed = 77
	noise.frequency = 0.045
	noise.fractal_octaves = 4
	for y in 256:
		for x in 256:
			var v := clampf(0.90 + 0.18 * noise.get_noise_2d(x, y), 0.72, 1.0)
			img.set_pixel(x, y, Color(v, v, v))
	img.generate_mipmaps()
	mat.albedo_texture = ImageTexture.create_from_image(img)
	mat.uv1_triplanar = true
	mat.uv1_world_triplanar = true
	mat.uv1_scale = Vector3.ONE * 0.25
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


func _shoot(out_dir: String, keep_dir: String, filename: String, settle_frames: int) -> void:
	for _i in settle_frames:
		await process_frame
	await RenderingServer.frame_post_draw
	var img := root.get_texture().get_image()
	img.save_png(out_dir.path_join(filename))
	if not keep_dir.is_empty() and keep_dir != out_dir:
		img.save_png(keep_dir.path_join(filename))
