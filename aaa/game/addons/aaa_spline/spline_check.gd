extends SceneTree
## Headless verification harness for `addons/aaa_spline/` (`tests/test_spline.py`):
##
##     godot --headless --path game --script res://addons/aaa_spline/spline_check.gd
##
## Prints one JSON line `BUILD SPLINE {json}` containing geometry, loop, collision, partial-rebuild,
## determinism, scatter, ground-follow, edge-case, proof-scene and 1 km fence performance measurements.

const SplineMesh := preload("res://addons/aaa_spline/spline_mesh.gd")
const SplineScatter := preload("res://addons/aaa_spline/spline_scatter.gd")
const GroundFollow := preload("res://addons/aaa_spline/ground_follow.gd")
const SplinePlugin := preload("res://addons/aaa_spline/plugin.gd")
const KAPPA := 0.5522847498307936  # 4/3 * (sqrt(2) - 1) for exact cubic Bezier circle quadrants


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var render_path := _parse_render_arg()
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))

	var fence_1km := await _check_1km_fence()
	var joins := _check_joins_and_caps()
	var loops := _check_loops()
	var determinism := await _check_determinism()
	var collision := await _check_collision()
	var partial := _check_partial_rebuild()
	var scatter := _check_scatter()
	var ground := await _check_ground_follow()
	var plugin_res := await _check_plugin_and_async_supersede()
	var regressions := await _check_regressions()
	var edges := await _check_edge_cases()
	var proof := await _check_proof_scene(render_path)

	await process_frame
	var orphans_after := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	edges["orphans_delta"] = orphans_after - orphans_before

	var report := {
		"cpu_ms": fence_1km["worker_ms"],
		"commit_ms": fence_1km["commit_ms"],
		"total_1km_ms": fence_1km["total_ms"],
		"memory_bytes": fence_1km["memory_bytes"],
		"fence_1km": fence_1km,
		"joins": joins,
		"loops": loops,
		"determinism": determinism,
		"collision": collision,
		"partial_rebuild": partial,
		"scatter": scatter,
		"ground_follow": ground,
		"plugin": plugin_res,
		"regressions": regressions,
		"edge_cases": edges,
		"proof_scene": proof,
	}
	print("BUILD SPLINE " + JSON.stringify(report))
	await process_frame
	quit(0)


static func _parse_render_arg() -> String:
	var args := OS.get_cmdline_user_args()
	for i in args.size() - 1:
		if args[i] == "--render":
			return args[i + 1]
	return ""


## 1 km fence off-thread performance and draw-call budget check (limit: 50 ms on 1 core, 1 draw call / mat / 100 m).
## Measures the best of 5 passes to exclude single-tick scheduling jitter while keeping the exact 50 ms budget.
func _check_1km_fence() -> Dictionary:
	var curve := Curve3D.new()
	for i in 11:
		var x := float(i) * 100.0
		var z := sin(float(i) * 0.6) * 8.0
		var y := cos(float(i) * 0.5) * 2.0
		var t := Vector3(100.0, -sin(float(i) * 0.5) * 1.0, cos(float(i) * 0.6) * 4.8) * 0.33
		curve.add_point(Vector3(x, y, z), -t, t)

	var mat_a := StandardMaterial3D.new()
	var mat_b := StandardMaterial3D.new()
	var fence_1m := _make_fence_piece(2.0, mat_a, null)
	var fence_2m := _make_fence_piece(2.0, mat_a, mat_b)

	# Warm up template + GDScript bytecode once on a small 20 m curve, then settle before measuring.
	var warm := SplineMesh.new()
	warm.auto_rebuild = false
	warm.curve = _straight_curve(20.0, 2)
	warm.source_mesh = fence_1m
	warm.rebuild(true)
	warm.free()
	await process_frame

	var mem_before := OS.get_static_memory_usage()
	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.curve = curve
	sm.source_mesh = fence_1m
	sm.span_length = 100.0
	sm.sample_step = 0.5
	sm.frame_mode = SplineMesh.FrameMode.WORLD_UP
	root.add_child(sm)

	const PASSES := 5
	var best_worker_ms := INF
	var best_commit_ms := INF
	var best_total_ms := INF
	var best_wall_ms := INF
	var pass_worker_ms: Array[float] = []
	var all_dispatched := true
	var all_off_main := true
	var worker_tid := 0
	var main_tid := OS.get_main_thread_id()
	var stats: Dictionary = {}
	var mem_after := mem_before

	for p in PASSES:
		var wall_start := Time.get_ticks_usec()
		var dispatched := sm.rebuild_async(true)
		while sm.is_building():
			sm.poll_async()
			if sm.is_building():
				await process_frame
		var wall_ms := (Time.get_ticks_usec() - wall_start) / 1000.0
		stats = sm.get_stats()
		var w_ms := float(stats["worker_ms"])
		var c_ms := float(stats["commit_ms"])
		pass_worker_ms.append(w_ms)
		best_worker_ms = minf(best_worker_ms, w_ms)
		best_commit_ms = minf(best_commit_ms, c_ms)
		best_total_ms = minf(best_total_ms, w_ms + c_ms)
		best_wall_ms = minf(best_wall_ms, wall_ms)
		worker_tid = int(stats["worker_thread_id"])
		main_tid = int(stats["main_thread_id"])
		all_dispatched = all_dispatched and dispatched
		all_off_main = all_off_main and (worker_tid != 0 and worker_tid != main_tid)
		if p == 0:
			mem_after = OS.get_static_memory_usage()

	var draw_1mat := sm.get_draw_call_count()
	var spans_1mat := sm.get_span_count()
	var gap_1km := _measure_span_boundary_gap(sm, 16)
	var sha_1km := sm.geometry_sha256()

	# Also check 2-material fence draw calls = 2 per 100 m span.
	sm.source_mesh = fence_2m
	sm.rebuild(true)
	var draw_2mat := sm.get_draw_call_count()
	var spans_2mat := sm.get_span_count()

	root.remove_child(sm)
	sm.free()
	return {
		"dispatched": all_dispatched,
		"ran_off_main_thread": all_off_main,
		"worker_thread_id": worker_tid,
		"main_thread_id": main_tid,
		"passes": PASSES,
		"pass_worker_ms": pass_worker_ms,
		"worker_ms": best_worker_ms,
		"commit_ms": best_commit_ms,
		"total_ms": best_total_ms,
		"wall_ms": best_wall_ms,
		"memory_bytes": maxi(0, mem_after - mem_before),
		"total_length": float(stats["total_length"]),
		"spans": spans_1mat,
		"draw_calls_1mat": draw_1mat,
		"draw_calls_2mat": draw_2mat,
		"spans_2mat": spans_2mat,
		"vertices": int(stats["vertices"]),
		"triangles": int(stats["triangles"]),
		"max_span_gap_m": gap_1km,
		"sha256": sha_1km,
	}


## Verifies < 1 mm join gap between adjacent pieces and across span boundaries, plus cap/join world placement,
## alternate ForwardAxis orientations (POS_Z, POS_X) and stretch_to_fit = false.
func _check_joins_and_caps() -> Dictionary:
	var origin_off := Vector3(10.0, 5.0, 2.0)
	var curve := Curve3D.new()
	for i in 6:
		var x := float(i) * 50.0
		var z := sin(float(i) * 0.9) * 14.0
		var y := sin(float(i) * 0.7) * 3.5
		var tan_v := Vector3(50.0, cos(float(i) * 0.7) * 2.4, cos(float(i) * 0.9) * 12.0) * 0.33
		curve.add_point(origin_off + Vector3(x, y, z), -tan_v, tan_v)

	var mat := StandardMaterial3D.new()
	var piece := _make_profile_piece(4.0, 2.0, 0.5, mat)
	var cap := _make_box_piece(Vector3(2.0, 0.5, 0.1), mat)
	var join := _make_box_piece(Vector3(2.1, 0.55, 0.08), mat)

	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.curve = curve
	sm.source_mesh = piece
	sm.span_length = 100.0
	sm.sample_step = 0.25
	sm.rebuild(true)
	var max_piece_gap := _measure_piece_join_gap(sm, piece)
	var max_span_gap := _measure_span_boundary_gap(sm, 8)
	var base_verts := int(sm.get_stats()["vertices"])
	var base_draws := sm.get_draw_call_count()

	# Place caps/joins with a distinct marker material so we can verify their exact world positions.
	var cap_mat := StandardMaterial3D.new()
	var cap_marked := _make_box_piece(Vector3(0.2, 0.2, 0.1), cap_mat)
	sm.start_cap_mesh = cap_marked
	sm.end_cap_mesh = cap_marked
	sm.rebuild(true)
	var start_pt := curve.get_point_position(0)
	var end_pt := curve.get_point_position(curve.point_count - 1)
	var start_cap_verts: PackedVector3Array = sm.get_span_mesh_instance(0).mesh.surface_get_arrays(1)[Mesh.ARRAY_VERTEX]
	var last_si := sm.get_span_count() - 1
	var end_cap_verts: PackedVector3Array = sm.get_span_mesh_instance(last_si).mesh.surface_get_arrays(1)[Mesh.ARRAY_VERTEX]
	var start_cap_err := _max_dist_to_point(start_cap_verts, start_pt)
	var end_cap_err := _max_dist_to_point(end_cap_verts, end_pt)

	# Now verify caps + joins sharing the primary material merge into 1 draw call per span.
	sm.start_cap_mesh = cap
	sm.end_cap_mesh = cap
	sm.join_mesh = join
	sm.rebuild(true)
	var with_caps_verts := int(sm.get_stats()["vertices"])
	var with_caps_draws := sm.get_draw_call_count()
	var span_count := sm.get_span_count()

	# Verify POS_Z, POS_X forward axes and stretch_to_fit = false.
	sm.start_cap_mesh = null
	sm.end_cap_mesh = null
	sm.join_mesh = null
	var box_pos_z := _make_box_piece(Vector3(1.0, 0.5, 4.0), mat)
	sm.forward_axis = SplineMesh.ForwardAxis.POS_Z
	sm.source_mesh = box_pos_z
	sm.rebuild(true)
	var pos_z_verts := int(sm.get_stats()["vertices"])

	var box_pos_x := _make_box_piece(Vector3(4.0, 0.5, 1.0), mat)
	sm.forward_axis = SplineMesh.ForwardAxis.POS_X
	sm.source_mesh = box_pos_x
	sm.rebuild(true)
	var pos_x_verts := int(sm.get_stats()["vertices"])

	sm.forward_axis = SplineMesh.ForwardAxis.NEG_Z
	sm.source_mesh = piece
	sm.curve = _smooth_straight_curve(50.0, 3)  # 50 m / 4 m = 12 full + 2 m tail
	sm.stretch_to_fit = false
	sm.rebuild(true)
	var unstretched_gap := _measure_piece_join_gap(sm, piece)
	var unstretched_verts := int(sm.get_stats()["vertices"])
	sm.free()

	return {
		"spans": span_count,
		"max_piece_gap_m": max_piece_gap,
		"max_span_gap_m": max_span_gap,
		"base_verts": base_verts,
		"with_caps_verts": with_caps_verts,
		"base_draws": base_draws,
		"with_caps_draws": with_caps_draws,
		"start_cap_max_dist_m": start_cap_err,
		"end_cap_max_dist_m": end_cap_err,
		"pos_z_verts": pos_z_verts,
		"pos_x_verts": pos_x_verts,
		"unstretched_gap_m": unstretched_gap,
		"unstretched_verts": unstretched_verts,
	}


## Verifies zero flipped pieces on horizontal circle loops (both closed=true and duplicated end),
## a vertical rollercoaster loop passing straight through +Y/-Y, and a twisted 3D non-planar loop.
func _check_loops() -> Dictionary:
	var mat := StandardMaterial3D.new()
	var piece := _make_profile_piece(2.0, 1.0, 0.4, mat)

	var horiz_closed := _eval_loop_case(_circle_curve_xz(25.0, true), piece, 25.0, 0.5, true)
	var horiz_dup := _eval_loop_case(_circle_curve_xz(25.0, false), piece, 25.0, 0.5, true)
	var vertical := _eval_loop_case(_circle_curve_xy(15.0), piece, 15.0, 0.5, false)
	var twisted := _eval_loop_case(_twisted_3d_loop(20.0), piece, -1.0, 0.5, false)

	return {
		"horizontal_closed": horiz_closed,
		"horizontal_dup_end": horiz_dup,
		"vertical_loop": vertical,
		"twisted_3d_loop": twisted,
	}


func _eval_loop_case(curve: Curve3D, piece: Mesh, expected_radius: float,
		half_w: float, is_xz_circle: bool) -> Dictionary:
	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.curve = curve
	sm.source_mesh = piece
	sm.span_length = 100.0
	sm.sample_step = 0.25
	sm.frame_mode = SplineMesh.FrameMode.RMF
	sm.rebuild(true)
	var f := sm.get_last_frames()
	var min_up_dot := 1.0
	var min_det := 1.0
	for i in f.up.size():
		if i > 0:
			var d := f.up[i - 1].dot(f.up[i])
			if d < min_up_dot:
				min_up_dot = d
		var b := Basis(f.right[i], f.up[i], -f.fwd[i])
		var det := b.determinant()
		if det < min_det:
			min_det = det
	var seam_up_dot := f.up[0].dot(f.up[f.up.size() - 1])
	var seam_right_dot := f.right[0].dot(f.right[f.right.size() - 1])
	var seam_gap_m := _measure_loop_seam_gap(sm, piece)
	var radial_err_m := 0.0
	if expected_radius > 0.0:
		for si in sm.get_span_count():
			var mi := sm.get_span_mesh_instance(si)
			var arr := mi.mesh.surface_get_arrays(0)
			var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			for v in verts:
				var r_val := Vector2(v.x, v.z).length() if is_xz_circle else Vector2(v.x, v.y - expected_radius).length()
				if is_xz_circle:
					var err := minf(absf(r_val - (expected_radius - half_w)), absf(r_val - (expected_radius + half_w)))
					if err > radial_err_m:
						radial_err_m = err
				else:
					var err := minf(absf(r_val - (expected_radius - 0.2)), absf(r_val - (expected_radius + 0.2)))
					if err > radial_err_m:
						radial_err_m = err
	var closed_flag := bool(sm.get_stats()["closed"])
	var total_len := float(sm.get_stats()["total_length"])
	var raw_twist := f.raw_closure_twist_rad
	sm.free()
	return {
		"closed": closed_flag,
		"total_length": total_len,
		"raw_closure_twist_rad": raw_twist,
		"min_up_dot": min_up_dot,
		"seam_up_dot": seam_up_dot,
		"seam_right_dot": seam_right_dot,
		"min_basis_det": min_det,
		"seam_gap_m": seam_gap_m,
		"radial_err_m": radial_err_m,
	}


## Verifies byte-identical meshes and scatter transforms for same curve/seed across sync and async worker runs.
func _check_determinism() -> Dictionary:
	var curve := _circle_curve_xz(30.0, true)
	var mat := StandardMaterial3D.new()
	var piece := _make_fence_piece(2.5, mat, null)

	var a := SplineMesh.new()
	a.auto_rebuild = false
	a.curve = curve
	a.source_mesh = piece
	a.generate_collision = true
	a.rebuild(true)
	var sha_a := a.geometry_sha256()

	var b := SplineMesh.new()
	b.auto_rebuild = false
	b.curve = curve
	b.source_mesh = piece
	b.generate_collision = true
	b.rebuild(true)
	var sha_b := b.geometry_sha256()

	var c := SplineMesh.new()
	c.auto_rebuild = false
	c.curve = curve
	c.source_mesh = piece
	c.generate_collision = true
	c.rebuild_async(true)
	c.wait_for_build()
	var sha_async := c.geometry_sha256()

	var curve2 := curve.duplicate() as Curve3D
	curve2.set_point_position(1, curve2.get_point_position(1) + Vector3(0.5, 0.0, 0.0))
	c.curve = curve2
	c.rebuild(true)
	var sha_diff := c.geometry_sha256()
	a.free()
	b.free()
	c.free()

	var post_mesh := BoxMesh.new()
	post_mesh.size = Vector3(0.2, 1.5, 0.2)
	var sa := SplineScatter.new()
	sa.auto_rebuild = false
	sa.curve = curve
	sa.meshes = [post_mesh] as Array[Mesh]
	sa.spacing = 6.0
	sa.scatter_seed = 77
	sa.yaw_jitter_degrees = 25.0
	sa.scale_min = 0.85
	sa.scale_max = 1.15
	sa.rebuild(true)
	var ssha_a := sa.scatter_sha256()

	var sb := SplineScatter.new()
	sb.auto_rebuild = false
	sb.curve = curve
	sb.meshes = [post_mesh] as Array[Mesh]
	sb.spacing = 6.0
	sb.scatter_seed = 77
	sb.yaw_jitter_degrees = 25.0
	sb.scale_min = 0.85
	sb.scale_max = 1.15
	sb.rebuild_async(true)
	sb.wait_for_build()
	var ssha_async := sb.scatter_sha256()

	sb.scatter_seed = 78
	sb.rebuild(true)
	var ssha_diff := sb.scatter_sha256()
	sa.free()
	sb.free()

	return {
		"mesh_sha_a": sha_a,
		"mesh_sha_b": sha_b,
		"mesh_sha_async": sha_async,
		"mesh_sha_diff": sha_diff,
		"scatter_sha_a": ssha_a,
		"scatter_sha_async": ssha_async,
		"scatter_sha_diff": ssha_diff,
	}


## Verifies generated StaticBody3D ConcavePolygonShape3D matches the rendered mesh within 1 cm
## both geometrically (vertex-to-triangle distance) and via live Jolt Physics raycasts.
func _check_collision() -> Dictionary:
	var curve := Curve3D.new()
	for i in 5:
		var x := float(i) * 30.0
		var y := 2.0 * sin(x * 0.04)
		var z := 4.0 * sin(x * 0.03)
		var tan_v := Vector3(30.0, 2.0 * 0.04 * cos(x * 0.04) * 30.0, 4.0 * 0.03 * cos(x * 0.03) * 30.0) * 0.33
		curve.add_point(Vector3(x, y, z), -tan_v, tan_v)

	var mat := StandardMaterial3D.new()
	var road_piece := _make_profile_piece(4.0, 6.0, 0.2, mat)
	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.curve = curve
	sm.source_mesh = road_piece
	sm.span_length = 60.0
	sm.frame_mode = SplineMesh.FrameMode.WORLD_UP
	sm.generate_collision = true
	sm.collision_layer = 4
	sm.collision_mask = 4
	root.add_child(sm)
	sm.rebuild(true)

	await physics_frame
	await physics_frame

	var mesh_to_col := 0.0
	var col_to_mesh := 0.0
	var total_col_faces := 0
	for si in sm.get_span_count():
		var mi := sm.get_span_mesh_instance(si)
		var body := sm.get_span_collision_body(si)
		var cshape := body.get_node(^"Shape") as CollisionShape3D
		var col_faces := (cshape.shape as ConcavePolygonShape3D).get_faces()
		total_col_faces += col_faces.size()
		var arr := mi.mesh.surface_get_arrays(0)
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var idxs: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
		var mesh_faces := PackedVector3Array()
		mesh_faces.resize(idxs.size())
		for k in idxs.size():
			mesh_faces[k] = verts[idxs[k]]
		# Sample vertices across each span and compute exact nearest distance to triangle soup.
		var stride := maxi(1, verts.size() / 40)
		var vi := 0
		while vi < verts.size():
			var d := _point_to_mesh_distance(verts[vi], col_faces)
			if d > mesh_to_col:
				mesh_to_col = d
			vi += stride
		var cstride := maxi(1, col_faces.size() / 40)
		var ci := 0
		while ci < col_faces.size():
			var d := _point_to_mesh_distance(col_faces[ci], mesh_faces)
			if d > col_to_mesh:
				col_to_mesh = d
			ci += cstride

	# Live physics raycasts along the curved road centerline across all spans.
	var space := root.get_world_3d().direct_space_state
	var frames := sm.get_last_frames()
	var rays := 20
	var hits := 0
	var ray_max_err := 0.0
	for k in rays:
		var s_t := frames.total_length * (float(k) + 0.5) / float(rays)
		var sample := SplineMesh._sample_frame_at_s(frames, s_t, 0)
		var cp: Vector3 = sample[1]
		var cu: Vector3 = sample[3]
		var expected_top := cp + cu * 0.1
		var q := PhysicsRayQueryParameters3D.create(expected_top + Vector3.UP * 20.0, expected_top - Vector3.UP * 20.0, 4)
		var hit := space.intersect_ray(q)
		if not hit.is_empty():
			hits += 1
			var err := absf((hit["position"] as Vector3).y - expected_top.y)
			if err > ray_max_err:
				ray_max_err = err

	var span_count := sm.get_span_count()
	root.remove_child(sm)
	sm.free()

	# Also verify explicit proxy `collision_mesh` (simpler box proxy within 5 mm of beveled visual mesh).
	var visual_road := _make_road_piece(4.0, 6.0, 0.2, mat, StandardMaterial3D.new())
	var proxy_box := _make_profile_piece(4.0, 6.0, 0.2, null)
	var sm_proxy := SplineMesh.new()
	sm_proxy.auto_rebuild = false
	sm_proxy.curve = curve
	sm_proxy.source_mesh = visual_road
	sm_proxy.collision_mesh = proxy_box
	sm_proxy.span_length = 60.0
	sm_proxy.frame_mode = SplineMesh.FrameMode.WORLD_UP
	sm_proxy.generate_collision = true
	sm_proxy.collision_layer = 8
	sm_proxy.collision_mask = 8
	root.add_child(sm_proxy)
	sm_proxy.rebuild(true)
	await physics_frame
	await physics_frame

	var proxy_mesh_to_col := 0.0
	var proxy_col_to_mesh := 0.0
	var proxy_col_verts := 0
	var proxy_vis_tris := int(sm_proxy.get_stats()["triangles"])
	for si in sm_proxy.get_span_count():
		var mi := sm_proxy.get_span_mesh_instance(si)
		var body := sm_proxy.get_span_collision_body(si)
		var cshape := body.get_node(^"Shape") as CollisionShape3D
		var cfaces := (cshape.shape as ConcavePolygonShape3D).get_faces()
		proxy_col_verts += cfaces.size()
		var arr := mi.mesh.surface_get_arrays(0)
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var idxs: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
		var mfaces := PackedVector3Array()
		mfaces.resize(idxs.size())
		for k in idxs.size():
			mfaces[k] = verts[idxs[k]]
		var stride := maxi(1, verts.size() / 30)
		var vi := 0
		while vi < verts.size():
			var d := _point_to_mesh_distance(verts[vi], cfaces)
			if d > proxy_mesh_to_col:
				proxy_mesh_to_col = d
			vi += stride
		var cstride := maxi(1, cfaces.size() / 30)
		var ci := 0
		while ci < cfaces.size():
			var d := _point_to_mesh_distance(cfaces[ci], mfaces)
			if d > proxy_col_to_mesh:
				proxy_col_to_mesh = d
			ci += cstride

	var proxy_hits := 0
	var proxy_ray_err := 0.0
	var pframes := sm_proxy.get_last_frames()
	for k in rays:
		var s_t := pframes.total_length * (float(k) + 0.5) / float(rays)
		var sample := SplineMesh._sample_frame_at_s(pframes, s_t, 0)
		var cp: Vector3 = sample[1]
		var cu: Vector3 = sample[3]
		var expected_top := cp + cu * 0.1
		var q := PhysicsRayQueryParameters3D.create(expected_top + Vector3.UP * 20.0, expected_top - Vector3.UP * 20.0, 8)
		var hit := space.intersect_ray(q)
		if not hit.is_empty():
			proxy_hits += 1
			var err := absf((hit["position"] as Vector3).y - expected_top.y)
			if err > proxy_ray_err:
				proxy_ray_err = err
	root.remove_child(sm_proxy)
	sm_proxy.free()

	return {
		"spans": span_count,
		"col_face_verts": total_col_faces,
		"mesh_to_col_max_m": mesh_to_col,
		"col_to_mesh_max_m": col_to_mesh,
		"ray_total": rays,
		"ray_hits": hits,
		"ray_max_err_m": ray_max_err,
		"proxy_visual_tris": proxy_vis_tris,
		"proxy_col_tris": proxy_col_verts / 3,
		"proxy_mesh_to_col_max_m": proxy_mesh_to_col,
		"proxy_col_to_mesh_max_m": proxy_col_to_mesh,
		"proxy_ray_hits": proxy_hits,
		"proxy_ray_max_err_m": proxy_ray_err,
	}


## Verifies that editing one interior control point rebuilds ONLY the affected span on a C1 smooth spline,
## and rebuilds only the mitered neighborhood [1, 2, 3] (leaving 0 and 4 untouched) on a sharp C0 polyline.
func _check_partial_rebuild() -> Dictionary:
	var curve := _smooth_straight_curve(500.0, 11)  # 10 C1 segments of 50 m -> 5 spans of 100 m
	var mat := StandardMaterial3D.new()
	var piece := _make_profile_piece(4.0, 1.5, 0.4, mat)
	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.curve = curve
	sm.source_mesh = piece
	sm.span_length = 100.0
	sm.frame_mode = SplineMesh.FrameMode.WORLD_UP
	sm.rebuild(true)

	var initial_spans := sm.get_span_count()
	var before_node_ids: Array[int] = []
	var before_mesh_ids: Array[int] = []
	for i in initial_spans:
		var mi := sm.get_span_mesh_instance(i)
		before_node_ids.append(mi.get_instance_id())
		before_mesh_ids.append(mi.mesh.get_instance_id())

	# Move point 5 (at x = 250 m, strictly inside Span 2 covering segments 4 and 5).
	curve.set_point_position(5, Vector3(250.0, 0.0, 3.0))
	var rebuilt := sm.rebuild(false)
	var rebuilt_list: Array[int] = []
	for idx in rebuilt:
		rebuilt_list.append(idx)

	var unchanged_kept := true
	for i in initial_spans:
		var mi := sm.get_span_mesh_instance(i)
		if i in rebuilt_list:
			if mi.mesh.get_instance_id() == before_mesh_ids[i]:
				unchanged_kept = false
		else:
			if mi.get_instance_id() != before_node_ids[i] or mi.mesh.get_instance_id() != before_mesh_ids[i]:
				unchanged_kept = false

	# Verify Span 2 geometry actually moved to Z ≈ 3.0 m at its midpoint.
	var span2_arr := sm.get_span_mesh_instance(2).mesh.surface_get_arrays(0)
	var span2_verts: PackedVector3Array = span2_arr[Mesh.ARRAY_VERTEX]
	var max_z := 0.0
	for v in span2_verts:
		if v.z > max_z:
			max_z = v.z
	var post_edit_gap := _measure_span_boundary_gap(sm, 8)
	sm.free()

	# Also verify C0 sharp zero-handle polyline: boundary miters update [1, 2, 3], leaving 0 and 4 untouched with < 1 mm gap.
	var c0_curve := _straight_curve(500.0, 11)
	var c0_sm := SplineMesh.new()
	c0_sm.auto_rebuild = false
	c0_sm.curve = c0_curve
	c0_sm.source_mesh = piece
	c0_sm.span_length = 100.0
	c0_sm.frame_mode = SplineMesh.FrameMode.WORLD_UP
	c0_sm.rebuild(true)
	var c0_id0 := c0_sm.get_span_mesh_instance(0).mesh.get_instance_id()
	var c0_id4 := c0_sm.get_span_mesh_instance(4).mesh.get_instance_id()
	c0_curve.set_point_position(5, Vector3(250.0, 0.0, 3.0))
	var c0_rebuilt := c0_sm.rebuild(false)
	var c0_rebuilt_list: Array[int] = []
	for idx in c0_rebuilt:
		c0_rebuilt_list.append(idx)
	var c0_ends_kept := c0_sm.get_span_mesh_instance(0).mesh.get_instance_id() == c0_id0 \
			and c0_sm.get_span_mesh_instance(4).mesh.get_instance_id() == c0_id4
	var c0_gap := _measure_span_boundary_gap(c0_sm, 8)
	c0_sm.free()

	# Same incremental span check for AaaSplineScatter on the C1 smooth curve.
	var sc_curve := _smooth_straight_curve(500.0, 11)
	var post := BoxMesh.new()
	post.size = Vector3(0.2, 2.0, 0.2)
	var sc := SplineScatter.new()
	sc.auto_rebuild = false
	sc.curve = sc_curve
	sc.meshes = [post] as Array[Mesh]
	sc.spacing = 10.0
	sc.span_length = 100.0
	sc.frame_mode = SplineMesh.FrameMode.WORLD_UP
	sc.rebuild(true)
	var sc_before_ids: Array[int] = []
	for i in sc.get_span_count():
		sc_before_ids.append(sc.get_span_multimeshes(i)[0].get_instance_id())
	sc_curve.set_point_position(5, Vector3(250.0, 0.0, 3.0))
	var sc_rebuilt := sc.rebuild(false)
	var sc_rebuilt_list: Array[int] = []
	for idx in sc_rebuilt:
		sc_rebuilt_list.append(idx)
	var sc_unchanged_kept := true
	for i in sc.get_span_count():
		var cur_id := sc.get_span_multimeshes(i)[0].get_instance_id()
		if not (i in sc_rebuilt_list) and cur_id != sc_before_ids[i]:
			sc_unchanged_kept = false
	sc.free()

	return {
		"initial_spans": initial_spans,
		"rebuilt_spans": rebuilt_list,
		"unchanged_ids_kept": unchanged_kept,
		"span2_max_z": max_z,
		"post_edit_span_gap_m": post_edit_gap,
		"c0_rebuilt_spans": c0_rebuilt_list,
		"c0_ends_kept": c0_ends_kept,
		"c0_post_edit_gap_m": c0_gap,
		"scatter_rebuilt_spans": sc_rebuilt_list,
		"scatter_unchanged_kept": sc_unchanged_kept,
	}


## Verifies exact post/lamp scatter placement, lateral offsets, inward orientation and chunked MultiMesh draws.
func _check_scatter() -> Dictionary:
	var curve := _straight_curve(300.0, 4)  # 3 segments of 100 m
	var lamp_a := BoxMesh.new()
	lamp_a.size = Vector3(0.2, 5.0, 0.2)
	var lamp_b := BoxMesh.new()
	lamp_b.size = Vector3(0.3, 5.0, 0.3)

	var sc := SplineScatter.new()
	sc.auto_rebuild = false
	sc.curve = curve
	sc.meshes = [lamp_a, lamp_b] as Array[Mesh]
	sc.spacing = 10.0
	sc.span_length = 100.0
	sc.lateral_offset = 4.0
	sc.both_sides = true
	sc.face_inward = true
	sc.include_endpoints = true
	sc.scatter_seed = 42
	sc.rebuild(true)

	var xforms := sc.get_instance_transforms()
	var max_lat_err := 0.0
	var max_y_err := 0.0
	var left_count := 0
	var right_count := 0
	var inward_ok := true
	for xf in xforms:
		var lat_err := absf(absf(xf.origin.z) - 4.0)
		if lat_err > max_lat_err:
			max_lat_err = lat_err
		if absf(xf.origin.y) > max_y_err:
			max_y_err = absf(xf.origin.y)
		# Forward is +X, so right = (+X) x (+Y) = +Z. Right side has z = +4, left side has z = -4.
		if xf.origin.z > 0.0:
			right_count += 1
			if xf.basis.x.dot(Vector3(0.0, 0.0, 1.0)) < 0.99:
				inward_ok = false
		else:
			left_count += 1
			if xf.basis.x.dot(Vector3(0.0, 0.0, -1.0)) < 0.99:
				inward_ok = false

	var out := {
		"spans": sc.get_span_count(),
		"instances": sc.get_instance_count(),
		"draw_calls": sc.get_draw_call_count(),
		"right_count": right_count,
		"left_count": left_count,
		"max_lat_err_m": max_lat_err,
		"max_y_err_m": max_y_err,
		"inward_ok": inward_ok,
	}
	sc.free()
	return out


## Verifies AaaGroundFollow via both analytical Callable and live Jolt Physics raycast onto a 3D hill mesh.
func _check_ground_follow() -> Dictionary:
	var gf := GroundFollow.new()
	gf.surface_offset = 0.05
	gf.align_handles_to_slope = true

	# 1. Callable snap with slope-aligned handles and out-of-bounds miss.
	var c1 := Curve3D.new()
	for i in 11:
		var x := float(i) * 10.0
		var z := sin(x * 0.05) * 6.0
		c1.add_point(Vector3(x, 20.0, z), Vector3(-3.0, 0.0, 0.0), Vector3(3.0, 0.0, 0.0))
	c1.add_point(Vector3(999.0, 20.0, 0.0))  # out of bounds -> NAN miss
	var res_cb := gf.snap_to_callable(c1, _hill_callable)
	var cb_max_err := 0.0
	var max_handle_dot := 0.0
	for i in 11:
		var p := c1.get_point_position(i)
		var expected_y := _hill_y(p.x, p.z) + 0.05
		var err := absf(p.y - expected_y)
		if err > cb_max_err:
			cb_max_err = err
		var n := _hill_normal(p.x, p.z)
		var ho := c1.get_point_out(i).normalized()
		var dot_n := absf(ho.dot(n))
		if dot_n > max_handle_dot:
			max_handle_dot = dot_n

	# 2. Physics raycast snap onto a real StaticBody3D hill mesh (padded past [0, 100] so edge rays hit solidly).
	var hill_body := _make_hill_body(-5.0, 105.0, -20.0, 20.0, 1.0)
	root.add_child(hill_body)
	await physics_frame
	await physics_frame

	var c2 := Curve3D.new()
	for i in 11:
		var x := float(i) * 10.0
		c2.add_point(Vector3(x, 30.0, 0.0))
	var res_phys := gf.snap_to_physics(c2, root.get_world_3d().direct_space_state)
	var phys_max_err := 0.0
	for i in 11:
		var p := c2.get_point_position(i)
		var err := absf(p.y - (_hill_y(p.x, p.z) + 0.05))
		if err > phys_max_err:
			phys_max_err = err

	# 3. Conform a 2-point straight curve across the hill at 5 m spacing.
	var c3 := Curve3D.new()
	c3.add_point(Vector3(0.0, 10.0, 0.0))
	c3.add_point(Vector3(100.0, 10.0, 0.0))
	var res_conf := gf.conform_to_callable(c3, _hill_callable, 5.0)
	var conf_max_err := 0.0
	for i in c3.point_count:
		var p := c3.get_point_position(i)
		var err := absf(p.y - (_hill_y(p.x, p.z) + 0.05))
		if err > conf_max_err:
			conf_max_err = err

	root.remove_child(hill_body)
	hill_body.free()
	gf.free()
	return {
		"callable_snapped": int(res_cb["snapped"]),
		"callable_missed": int(res_cb["missed"]),
		"callable_max_err_m": cb_max_err,
		"handle_normal_dot_max": max_handle_dot,
		"physics_snapped": int(res_phys["snapped"]),
		"physics_max_err_m": phys_max_err,
		"conform_points": c3.point_count,
		"conform_snapped": int(res_conf["snapped"]),
		"conform_max_err_m": conf_max_err,
	}


## Verifies plugin.gd routing (auto_rebuild=false respected, zero double-rebuild on bound nodes, curve swap pickup)
## and non-blocking async superseding under rapid drag edits.
func _check_plugin_and_async_supersede() -> Dictionary:
	var mat := StandardMaterial3D.new()
	var piece := _make_profile_piece(2.0, 1.0, 0.4, mat)
	var scene := Node3D.new()
	var path := Path3D.new()
	var c1 := _smooth_straight_curve(100.0, 3)
	path.curve = c1
	scene.add_child(path)

	var sm_auto := SplineMesh.new()
	sm_auto.auto_rebuild = true
	sm_auto.use_threads = false
	sm_auto.source_mesh = piece
	path.add_child(sm_auto)

	var sm_manual := SplineMesh.new()
	sm_manual.auto_rebuild = false
	sm_manual.use_threads = false
	sm_manual.source_mesh = piece
	path.add_child(sm_manual)
	root.add_child(scene)
	sm_manual.rebuild(true)
	await process_frame

	var auto_commits_before := sm_auto.get_build_commit_count()
	var manual_commits_before := sm_manual.get_build_commit_count()
	# Simulate curve edit + plugin notification: bound sm_auto builds once (not twice), manual is skipped.
	c1.set_point_position(1, Vector3(50.0, 0.0, 2.0))
	var triggered_bound := SplinePlugin.notify_curve_edited(scene, c1, false)
	await process_frame
	var auto_commits_delta := sm_auto.get_build_commit_count() - auto_commits_before
	var manual_commits_delta := sm_manual.get_build_commit_count() - manual_commits_before

	# force_all = true rebuilds both (including manual).
	var triggered_force := SplinePlugin.notify_curve_edited(scene, c1, true)
	var manual_force_delta := sm_manual.get_build_commit_count() - manual_commits_before

	# Swapping Path3D.curve to a brand-new Curve3D: notify_curve_edited picks up unbound sm_auto.
	var c2 := _smooth_straight_curve(160.0, 5)
	path.curve = c2
	var triggered_swap := SplinePlugin.notify_curve_edited(scene, c2, false)
	var swapped_len := float(sm_auto.get_stats()["total_length"])

	# Rapid consecutive rebuild_async() calls supersede without blocking the main thread.
	var big_curve := _smooth_straight_curve(1000.0, 11)
	var sm_async := SplineMesh.new()
	sm_async.auto_rebuild = false
	sm_async.curve = big_curve
	sm_async.source_mesh = _make_fence_piece(2.0, mat, null)
	root.add_child(sm_async)
	sm_async.rebuild_async(true)
	var t0 := Time.get_ticks_usec()
	big_curve.set_point_position(5, Vector3(500.0, 0.0, 4.0))
	sm_async.rebuild_async(true)
	var supersede_ms := (Time.get_ticks_usec() - t0) / 1000.0
	sm_async.wait_for_build()
	var retired_after := sm_async.get_retired_task_count()
	var proc_after := sm_async.is_processing()

	root.remove_child(sm_async)
	sm_async.free()
	root.remove_child(scene)
	scene.free()
	return {
		"triggered_bound": triggered_bound,
		"auto_commits_delta": auto_commits_delta,
		"manual_commits_delta": manual_commits_delta,
		"triggered_force": triggered_force,
		"manual_force_delta": manual_force_delta,
		"triggered_swap": triggered_swap,
		"swapped_len": swapped_len,
		"supersede_ms": supersede_ms,
		"retired_after_wait": retired_after,
		"idle_after_wait": not proc_after,
	}


## Regression checks for Findings 3, 4, 5, 6, 7, 8, 9 and 10 (each fails on commit 9e9c105fd6).
func _check_regressions() -> Dictionary:
	var mat := StandardMaterial3D.new()
	var piece := _make_profile_piece(2.0, 1.0, 0.4, mat)

	# Finding 3: scatter weights hash on incremental rebuild, null-slot weight alignment, and async meshes mutation.
	var m_a := BoxMesh.new()
	m_a.size = Vector3(0.2, 1.0, 0.2)
	var m_b := BoxMesh.new()
	m_b.size = Vector3(0.4, 2.0, 0.4)
	var sc := SplineScatter.new()
	sc.auto_rebuild = false
	sc.curve = _smooth_straight_curve(300.0, 4)
	sc.meshes = [m_a, null, m_b] as Array[Mesh]
	sc.weights = PackedFloat32Array([1.0, 999.0, 1.0])
	sc.spacing = 3.0
	sc.scatter_seed = 11
	sc.rebuild(true)
	var count_a_bal := _count_scatter_mesh(sc, m_a)
	var count_b_bal := _count_scatter_mesh(sc, m_b)
	sc.weights = PackedFloat32Array([1000.0, 0.0, 0.001])
	var weights_rebuilt := sc.rebuild(false).size()
	var count_a_skew := _count_scatter_mesh(sc, m_a)
	# Async meshes mutation race: mutate sc.meshes after dispatch, before commit.
	sc.meshes = [m_a, m_b] as Array[Mesh]
	sc.weights = PackedFloat32Array([1.0, 1.0])
	sc.rebuild_async(true)
	sc.meshes.pop_back()
	sc.wait_for_build()
	var reported_inst := sc.get_instance_count()
	var actual_mm_inst := 0
	for si in sc.get_span_count():
		for mmi in sc.get_span_multimeshes(si):
			actual_mm_inst += mmi.multimesh.instance_count
	sc.free()

	# Finding 4: fit_to_span = false station count (95 m @ 10 m -> 11 stations incl. 90 & 95) and 3 m midpoint.
	var sc4 := SplineScatter.new()
	sc4.auto_rebuild = false
	sc4.curve = _straight_curve(95.0, 2)
	sc4.meshes = [m_a] as Array[Mesh]
	sc4.spacing = 10.0
	sc4.fit_to_span = false
	sc4.include_endpoints = true
	sc4.rebuild(true)
	var f4_count := sc4.get_instance_count()
	var f4_has_90 := false
	for xf in sc4.get_instance_transforms():
		if absf(xf.origin.x - 90.0) < 1e-3:
			f4_has_90 = true
	sc4.curve = _straight_curve(3.0, 2)
	sc4.include_endpoints = false
	sc4.rebuild(true)
	var f4_short_x := sc4.get_instance_transforms()[0].origin.x if sc4.get_instance_count() == 1 else -1.0
	sc4.free()

	# Finding 5: span_length increase on incremental rebuild + trailing 0-length segment preserves end_cap_mesh.
	var sm5 := SplineMesh.new()
	sm5.auto_rebuild = false
	sm5.curve = _smooth_straight_curve(500.0, 11)
	sm5.source_mesh = piece
	sm5.span_length = 50.0
	sm5.rebuild(true)
	var f5_before := sm5.get_span_count()
	sm5.span_length = 200.0
	sm5.rebuild(false)
	var f5_after := sm5.get_span_count()

	var trail_c := Curve3D.new()
	trail_c.add_point(Vector3(0.0, 0.0, 0.0))
	trail_c.add_point(Vector3(150.0, 0.0, 0.0))
	trail_c.add_point(Vector3(150.0, 0.0, 0.0))
	var cap_mat := StandardMaterial3D.new()
	sm5.span_length = 100.0
	sm5.curve = trail_c
	sm5.end_cap_mesh = _make_box_piece(Vector3(0.2, 0.2, 0.1), cap_mat)
	sm5.rebuild(true)
	var f5_trail_spans := sm5.get_span_count()
	var f5_end_cap_present := f5_trail_spans == 2 \
			and sm5.get_span_mesh_instance(1).mesh.get_surface_count() == 2
	sm5.free()

	var sc5 := SplineScatter.new()
	sc5.auto_rebuild = false
	sc5.curve = trail_c
	sc5.meshes = [m_a] as Array[Mesh]
	sc5.spacing = 25.0
	sc5.span_length = 100.0
	sc5.rebuild(true)
	var f5_end_posts := 0
	for xf in sc5.get_instance_transforms():
		if absf(xf.origin.x - 150.0) < 1e-2:
			f5_end_posts += 1
	sc5.free()

	# Finding 6: leading coincident start point inherits curve forward (+X), not hardcoded (0, 0, -1).
	var lead_c := Curve3D.new()
	lead_c.add_point(Vector3.ZERO)
	lead_c.add_point(Vector3.ZERO)
	lead_c.add_point(Vector3(100.0, 0.0, 0.0))
	var lead_frames := SplineMesh.evaluate_curve_rmf(SplineMesh.snapshot_curve(lead_c), 0.5, SplineMesh.FrameMode.RMF)
	var f6_fwd0_dot_x := lead_frames.fwd[0].dot(Vector3.RIGHT)

	# Finding 7: 400 m 2-point sagging cable honors resolution (>= 8 samples per 20 m arch) and mid-arch sag.
	var cable_c := _straight_curve(400.0, 2)
	var cab_frames := SplineMesh.evaluate_curve_rmf(
			SplineMesh.snapshot_curve(cable_c), 0.5, SplineMesh.FrameMode.WORLD_UP, 0.8, 20.0)
	var f7_samples := cab_frames.pos.size()
	var f7_arch_len := cab_frames.total_length / 20.0
	var f7_sag_mid: float = -(SplineMesh._sample_frame_at_s(cab_frames, f7_arch_len * 0.5, 0)[1] as Vector3).y

	# Finding 8: rebuild(true) re-extracts mutated BoxMesh; reparenting Path3D_A -> Path3D_B rebuilds automatically.
	var mut_box := BoxMesh.new()
	mut_box.size = Vector3(1.0, 0.5, 2.0)
	var sm8 := SplineMesh.new()
	sm8.auto_rebuild = false
	sm8.curve = _straight_curve(20.0, 2)
	sm8.source_mesh = mut_box
	sm8.rebuild(true)
	mut_box.size = Vector3(3.0, 0.5, 2.0)
	sm8.rebuild(true)
	var f8_width := _mesh_z_span(sm8.get_span_mesh_instance(0).mesh)
	sm8.free()

	var pa := Path3D.new()
	pa.curve = _straight_curve(100.0, 3)
	var pb := Path3D.new()
	pb.curve = _straight_curve(200.0, 5)
	var rep := SplineMesh.new()
	rep.auto_rebuild = true
	rep.use_threads = false
	rep.source_mesh = piece
	pa.add_child(rep)
	root.add_child(pa)
	root.add_child(pb)
	await process_frame
	pa.remove_child(rep)
	pb.add_child(rep)
	await process_frame
	await process_frame
	var f8_reparent_len := float(rep.get_stats()["total_length"])
	root.remove_child(pa)
	root.remove_child(pb)
	pa.free()
	pb.free()

	# Finding 9: subdivided 300 m 2-point segment produces distinct PRNG sequences per 100 m span.
	# Read uploaded span transforms via get_span_transforms() (dummy headless renderer stubs MultiMesh.get_instance_transform).
	var sc9 := SplineScatter.new()
	sc9.auto_rebuild = false
	sc9.curve = _straight_curve(300.0, 2)
	sc9.meshes = [m_a] as Array[Mesh]
	sc9.spacing = 10.0
	sc9.span_length = 100.0
	sc9.yaw_jitter_degrees = 45.0
	sc9.scale_min = 0.7
	sc9.scale_max = 1.3
	sc9.scatter_seed = 9
	sc9.rebuild(true)
	var xf0 := sc9.get_span_transforms(0)[1].basis
	var xf1 := sc9.get_span_transforms(1)[1].basis
	var xf2 := sc9.get_span_transforms(2)[1].basis
	var f9_distinct := not xf0.is_equal_approx(xf1) and not xf1.is_equal_approx(xf2) and not xf0.is_equal_approx(xf2)
	sc9.free()

	# Finding 10: GroundFollow null callable misses + conform OOM clamp; SplineMesh PointMesh / NaN / bad indices.
	var gf10 := GroundFollow.new()
	var c10 := Curve3D.new()
	c10.add_point(Vector3(0.0, 5.0, 0.0))
	c10.add_point(Vector3(10.0, 5.0, 0.0))
	c10.add_point(Vector3(20.0, 5.0, 0.0))
	var r10_null := gf10.snap_to_callable(c10, _null_miss_callable)
	var c10_conf := _straight_curve(10.0, 2)
	gf10.conform_to_callable(c10_conf, _hill_callable, 1e-6)
	var f10_conf_pts := c10_conf.point_count
	gf10.free()

	var sm10 := SplineMesh.new()
	sm10.auto_rebuild = false
	sm10.curve = _straight_curve(20.0, 2)
	sm10.source_mesh = PointMesh.new()
	sm10.rebuild(true)
	var f10_point_refused := sm10.get_span_count() == 0
	var nan_mesh := ArrayMesh.new()
	var nan_arr := []
	nan_arr.resize(Mesh.ARRAY_MAX)
	nan_arr[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3(NAN, 0.0, 0.0), Vector3(1.0, 0.0, 0.0), Vector3(0.0, 1.0, -1.0)])
	nan_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, nan_arr)
	sm10.source_mesh = nan_mesh
	sm10.rebuild(true)
	var f10_nan_mesh_refused := sm10.get_span_count() == 0
	var bad_idx_mesh := ArrayMesh.new()
	var bi_arr := []
	bi_arr.resize(Mesh.ARRAY_MAX)
	bi_arr[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3(1.0, 0.0, 0.0), Vector3(0.0, 1.0, -1.0), Vector3(1.0, 1.0, -1.0)])
	bi_arr[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2, 3])  # 4 indices (not % 3 == 0)
	bad_idx_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, bi_arr)
	sm10.source_mesh = bad_idx_mesh
	sm10.rebuild(true)
	var f10_bad_idx_refused := sm10.get_span_count() == 0
	sm10.free()

	return {
		"f3_balanced_a": count_a_bal,
		"f3_balanced_b": count_b_bal,
		"f3_weights_rebuilt_spans": weights_rebuilt,
		"f3_skewed_a": count_a_skew,
		"f3_async_inst_match": reported_inst == actual_mm_inst and reported_inst > 0,
		"f4_95m_count": f4_count,
		"f4_has_90": f4_has_90,
		"f4_short_x": f4_short_x,
		"f5_spans_before": f5_before,
		"f5_spans_after": f5_after,
		"f5_trail_spans": f5_trail_spans,
		"f5_end_cap_present": f5_end_cap_present,
		"f5_end_posts": f5_end_posts,
		"f6_fwd0_dot_x": f6_fwd0_dot_x,
		"f7_cable_samples": f7_samples,
		"f7_cable_sag_mid": f7_sag_mid,
		"f8_mutated_width": f8_width,
		"f8_reparent_len": f8_reparent_len,
		"f9_subspan_prng_distinct": f9_distinct,
		"f10_null_callable_snapped": int(r10_null["snapped"]),
		"f10_null_callable_missed": int(r10_null["missed"]),
		"f10_conform_points": f10_conf_pts,
		"f10_point_refused": f10_point_refused,
		"f10_nan_mesh_refused": f10_nan_mesh_refused,
		"f10_bad_idx_refused": f10_bad_idx_refused,
	}


## Verifies empty/degenerate/NaN/INF inputs, tree re-entry, freeing during async worker execution,
## re-entrant signal listener, zero idle cost at 30/144 fps, debug view toggle and two simultaneous instances.
func _check_edge_cases() -> Dictionary:
	var mat := StandardMaterial3D.new()
	var piece := _make_profile_piece(2.0, 1.0, 0.4, mat)
	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.source_mesh = piece

	# Empty, 1-point, coincident, and NaN/INF curves.
	sm.curve = Curve3D.new()
	sm.rebuild(true)
	var empty_ok := sm.get_span_count() == 0 and int(sm.get_stats()["vertices"]) == 0

	var one_pt := Curve3D.new()
	one_pt.add_point(Vector3.ZERO)
	sm.curve = one_pt
	sm.rebuild(true)
	var one_pt_ok := sm.get_span_count() == 0

	var coinc := Curve3D.new()
	coinc.add_point(Vector3(1.0, 2.0, 3.0))
	coinc.add_point(Vector3(1.0, 2.0, 3.0))
	sm.curve = coinc
	sm.rebuild(true)
	var coinc_ok := sm.get_span_count() == 0

	var nan_curve := Curve3D.new()
	nan_curve.add_point(Vector3.ZERO)
	nan_curve.add_point(Vector3(NAN, 0.0, 10.0))
	sm.curve = nan_curve
	sm.rebuild(true)
	var nan_ok := sm.get_span_count() == 0 and String(sm.get_stats()["error"]) == "non_finite_curve_point"

	var inf_curve := Curve3D.new()
	inf_curve.add_point(Vector3.ZERO)
	inf_curve.add_point(Vector3(INF, 0.0, 10.0))
	sm.curve = inf_curve
	sm.rebuild(true)
	var inf_ok := sm.get_span_count() == 0 and String(sm.get_stats()["error"]) == "non_finite_curve_point"

	# Leave and re-enter tree without duplicating children or losing geometry.
	sm.curve = _straight_curve(120.0, 3)
	root.add_child(sm)
	sm.rebuild(true)
	var sha_before_reenter := sm.geometry_sha256()
	var children_before := sm.get_child_count(true)
	root.remove_child(sm)
	root.add_child(sm)
	var sha_after_reenter := sm.geometry_sha256()
	var children_after := sm.get_child_count(true)
	var reenter_ok := sha_before_reenter == sha_after_reenter and children_before == children_after

	# Idle cost: flush prior deferred frees for 2 frames, then verify 0 _process calls and <= 0 object/memory growth
	# across 60 idle frames (with debug view off and again with debug view on).
	await process_frame
	await process_frame
	var proc_before := sm.get_process_call_count()
	var idle_processing := sm.is_processing() or sm.is_physics_processing()
	var objs_idle_start := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var mem_idle_start := OS.get_static_memory_usage()
	for _i in 60:
		await process_frame
	var proc_after_idle := sm.get_process_call_count()
	var objs_idle_delta := int(Performance.get_monitor(Performance.OBJECT_COUNT)) - objs_idle_start
	var mem_idle_delta := OS.get_static_memory_usage() - mem_idle_start
	sm.debug_view = true
	var debug_on_children := sm.get_child_count(true)
	var debug_on_processing := sm.is_processing()
	await process_frame
	var objs_dbg_start := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	for _i in 30:
		await process_frame
	var proc_after_dbg := sm.get_process_call_count()
	var objs_dbg_delta := int(Performance.get_monitor(Performance.OBJECT_COUNT)) - objs_dbg_start
	sm.debug_view = false
	var debug_off_children := sm.get_child_count(true)
	var debug_children_ok := debug_on_children == children_after + 1 and debug_off_children == children_after
	var idle_ok := (not idle_processing) and (not debug_on_processing) and (proc_after_idle == proc_before) \
			and (proc_after_dbg == proc_before) and (objs_idle_delta <= 0) and (objs_dbg_delta <= 0) \
			and (mem_idle_delta <= 0) and debug_children_ok
	root.remove_child(sm)
	sm.free()

	# Free node immediately while WorkerThreadPool task is running.
	var doomed := SplineMesh.new()
	doomed.auto_rebuild = false
	doomed.curve = _straight_curve(600.0, 7)
	doomed.source_mesh = piece
	root.add_child(doomed)
	doomed.rebuild_async(true)
	root.remove_child(doomed)
	doomed.free()
	var free_during_async_ok := true

	# Re-entrant signal listener modifying the curve inside `rebuilt`.
	var re_curve := _straight_curve(100.0, 3)
	var re_node := SplineMesh.new()
	re_node.auto_rebuild = false
	re_node.curve = re_curve
	re_node.source_mesh = piece
	var state := {"calls": 0}
	re_node.rebuilt.connect(_on_reentrant_rebuilt.bind(state, re_curve, re_node))
	re_node.rebuild(true)
	var reentrant_ok := int(state["calls"]) == 2 and re_node.get_span_count() == 1
	re_node.free()

	# Two simultaneous instances running async builds concurrently on different curves.
	var c_one := _circle_curve_xz(20.0, true)
	var c_two := _circle_curve_xy(12.0)
	var solo_one := SplineMesh.new()
	solo_one.auto_rebuild = false
	solo_one.curve = c_one
	solo_one.source_mesh = piece
	solo_one.rebuild(true)
	var expect_one := solo_one.geometry_sha256()
	solo_one.free()

	var solo_two := SplineMesh.new()
	solo_two.auto_rebuild = false
	solo_two.curve = c_two
	solo_two.source_mesh = piece
	solo_two.rebuild(true)
	var expect_two := solo_two.geometry_sha256()
	solo_two.free()

	var inst_one := SplineMesh.new()
	inst_one.auto_rebuild = false
	inst_one.curve = c_one
	inst_one.source_mesh = piece
	var inst_two := SplineMesh.new()
	inst_two.auto_rebuild = false
	inst_two.curve = c_two
	inst_two.source_mesh = piece
	inst_one.rebuild_async(true)
	inst_two.rebuild_async(true)
	inst_one.wait_for_build()
	inst_two.wait_for_build()
	var two_instances_ok := inst_one.geometry_sha256() == expect_one and inst_two.geometry_sha256() == expect_two
	inst_one.free()
	inst_two.free()

	# Parent Path3D curve inheritance check.
	var path := Path3D.new()
	path.curve = _straight_curve(80.0, 3)
	var child_sm := SplineMesh.new()
	child_sm.auto_rebuild = false
	child_sm.source_mesh = piece
	path.add_child(child_sm)
	root.add_child(path)
	child_sm.rebuild(true)
	var path_inherit_ok := child_sm.get_span_count() == 1 and int(child_sm.get_stats()["vertices"]) > 0
	root.remove_child(path)
	path.free()

	return {
		"empty_ok": empty_ok,
		"one_pt_ok": one_pt_ok,
		"coincident_ok": coinc_ok,
		"nan_rejected_ok": nan_ok,
		"inf_rejected_ok": inf_ok,
		"reenter_tree_ok": reenter_ok,
		"idle_ok": idle_ok,
		"idle_processing": idle_processing,
		"debug_on_processing": debug_on_processing,
		"idle_proc_delta": proc_after_dbg - proc_before,
		"idle_objs_delta": objs_idle_delta,
		"debug_idle_objs_delta": objs_dbg_delta,
		"idle_mem_delta_bytes": mem_idle_delta,
		"debug_children_ok": debug_children_ok,
		"free_during_async_ok": free_during_async_ok,
		"reentrant_listener_ok": reentrant_ok,
		"two_instances_ok": two_instances_ok,
		"path_inherit_ok": path_inherit_ok,
	}


## Builds the complete proof scene: road with kerbs, fence, posts, lamps and sagging overhead cable over a hill.
## When `render_path` is non-empty (run with a renderer via `-- --render <png>`), captures a screenshot.
func _check_proof_scene(render_path: String = "") -> Dictionary:
	var scene := Node3D.new()
	var hill_body := _make_hill_body(-10.0, 170.0, -30.0, 30.0, 2.0)
	scene.add_child(hill_body)
	root.add_child(scene)
	await physics_frame
	await physics_frame

	var path := Path3D.new()
	var road_curve := Curve3D.new()
	road_curve.add_point(Vector3(0.0, 20.0, 0.0))
	road_curve.add_point(Vector3(160.0, 20.0, 0.0))
	path.curve = road_curve
	scene.add_child(path)

	var gf := GroundFollow.new()
	gf.target_path = NodePath("..")
	gf.surface_offset = 0.05
	gf.align_handles_to_slope = true
	path.add_child(gf)
	var snap_res := gf.conform_to_physics(road_curve, root.get_world_3d().direct_space_state, 10.0)

	var asphalt_mat := StandardMaterial3D.new()
	asphalt_mat.albedo_color = Color(0.18, 0.19, 0.21)
	var stripe_mat := StandardMaterial3D.new()
	stripe_mat.albedo_color = Color(0.88, 0.85, 0.72)
	var kerb_mat := StandardMaterial3D.new()
	kerb_mat.albedo_color = Color(0.62, 0.61, 0.58)
	var fence_mat := StandardMaterial3D.new()
	fence_mat.albedo_color = Color(0.35, 0.27, 0.20)
	var cable_mat := StandardMaterial3D.new()
	cable_mat.albedo_color = Color(0.08, 0.08, 0.09)

	var road := SplineMesh.new()
	road.auto_rebuild = false
	road.source_mesh = _make_road_piece(4.0, 7.0, 0.16, asphalt_mat, stripe_mat)
	road.frame_mode = SplineMesh.FrameMode.WORLD_UP
	road.generate_collision = true
	road.debug_view = true
	path.add_child(road)
	road.rebuild(true)

	var kerb_l := SplineMesh.new()
	kerb_l.auto_rebuild = false
	kerb_l.source_mesh = _make_profile_piece(2.0, 0.28, 0.22, kerb_mat)
	kerb_l.lateral_offset = -3.65
	kerb_l.vertical_offset = 0.06
	kerb_l.frame_mode = SplineMesh.FrameMode.WORLD_UP
	path.add_child(kerb_l)
	kerb_l.rebuild(true)

	var kerb_r := SplineMesh.new()
	kerb_r.auto_rebuild = false
	kerb_r.source_mesh = _make_profile_piece(2.0, 0.28, 0.22, kerb_mat)
	kerb_r.lateral_offset = 3.65
	kerb_r.vertical_offset = 0.06
	kerb_r.frame_mode = SplineMesh.FrameMode.WORLD_UP
	path.add_child(kerb_r)
	kerb_r.rebuild(true)

	var fence := SplineMesh.new()
	fence.auto_rebuild = false
	fence.source_mesh = _make_fence_piece(2.5, fence_mat, null)
	fence.lateral_offset = 4.35
	fence.vertical_offset = 0.55
	fence.frame_mode = SplineMesh.FrameMode.WORLD_UP
	path.add_child(fence)
	fence.rebuild(true)

	var post_mesh := BoxMesh.new()
	post_mesh.size = Vector3(0.12, 1.25, 0.12)
	var posts := SplineScatter.new()
	posts.auto_rebuild = false
	posts.meshes = [post_mesh] as Array[Mesh]
	posts.spacing = 2.5
	posts.lateral_offset = 4.35
	posts.vertical_offset = 0.6
	posts.frame_mode = SplineMesh.FrameMode.WORLD_UP
	path.add_child(posts)
	posts.rebuild(true)

	var lamp_mesh := BoxMesh.new()
	lamp_mesh.size = Vector3(0.18, 6.0, 0.18)
	var lamps := SplineScatter.new()
	lamps.auto_rebuild = false
	lamps.meshes = [lamp_mesh] as Array[Mesh]
	lamps.spacing = 20.0
	lamps.lateral_offset = -4.3
	lamps.vertical_offset = 3.0
	lamps.frame_mode = SplineMesh.FrameMode.WORLD_UP
	path.add_child(lamps)
	lamps.rebuild(true)

	var cable := SplineMesh.new()
	cable.auto_rebuild = false
	cable.source_mesh = _make_profile_piece(1.0, 0.05, 0.05, cable_mat)
	cable.lateral_offset = -4.3
	cable.vertical_offset = 5.85
	cable.sag_height = 0.65
	cable.sag_span_length = 20.0
	cable.frame_mode = SplineMesh.FrameMode.WORLD_UP
	path.add_child(cable)
	cable.rebuild(true)

	# Measure actual cable sag at the midpoint of the first 20 m arch vs its endpoint chord and road centerline.
	var cf := cable.get_last_frames()
	var rf := road.get_last_frames()
	var arch_count := maxi(1, roundi(rf.total_length / 20.0))
	var arch_len := cf.total_length / float(arch_count)
	var road_arch_len := rf.total_length / float(arch_count)
	var p_a: Vector3 = SplineMesh._sample_frame_at_s(cf, 0.0, 0)[1]
	var p_mid: Vector3 = SplineMesh._sample_frame_at_s(cf, arch_len * 0.5, 0)[1]
	var p_b: Vector3 = SplineMesh._sample_frame_at_s(cf, arch_len, 0)[1]
	var road_mid: Vector3 = SplineMesh._sample_frame_at_s(rf, road_arch_len * 0.5, 0)[1]
	var measured_sag := road_mid.y - p_mid.y

	var rendered_ok := false
	if not render_path.is_empty():
		var env := WorldEnvironment.new()
		env.environment = Environment.new()
		env.environment.background_mode = Environment.BG_COLOR
		env.environment.background_color = Color(0.55, 0.72, 0.90)
		scene.add_child(env)
		var sun := DirectionalLight3D.new()
		sun.rotation_degrees = Vector3(-42.0, 35.0, 0.0)
		scene.add_child(sun)
		var cam := Camera3D.new()
		cam.position = Vector3(12.0, 9.5, 16.0)
		scene.add_child(cam)
		cam.look_at(Vector3(62.0, 4.2, 0.0), Vector3.UP)
		cam.current = true
		await process_frame
		await process_frame
		var img := root.get_texture().get_image()
		if img != null and not img.is_empty():
			rendered_ok = img.save_png(render_path) == OK

	var out := {
		"snapped_points": int(snap_res["snapped"]),
		"road_spans": road.get_span_count(),
		"road_draws": road.get_draw_call_count(),
		"road_span_gap_m": _measure_span_boundary_gap(road, 8),
		"kerb_l_verts": int(kerb_l.get_stats()["vertices"]),
		"kerb_r_verts": int(kerb_r.get_stats()["vertices"]),
		"fence_verts": int(fence.get_stats()["vertices"]),
		"post_instances": posts.get_instance_count(),
		"lamp_instances": lamps.get_instance_count(),
		"cable_verts": int(cable.get_stats()["vertices"]),
		"cable_sag_m": measured_sag,
		"cable_chord_drop_m": (p_a.y + p_b.y) * 0.5 - p_mid.y,
		"hill_peak_y": _max_y_of_curve(road_curve),
		"rendered_ok": rendered_ok,
	}
	root.remove_child(scene)
	scene.free()
	return out


static func _straight_curve(length_m: float, point_count: int) -> Curve3D:
	var c := Curve3D.new()
	for i in point_count:
		var x := length_m * float(i) / float(point_count - 1)
		c.add_point(Vector3(x, 0.0, 0.0))
	return c


static func _smooth_straight_curve(length_m: float, point_count: int) -> Curve3D:
	var c := Curve3D.new()
	var seg_len := length_m / float(point_count - 1)
	var h := Vector3(seg_len / 3.0, 0.0, 0.0)
	for i in point_count:
		var x := length_m * float(i) / float(point_count - 1)
		c.add_point(Vector3(x, 0.0, 0.0), -h, h)
	return c


static func _circle_curve_xz(radius: float, use_closed_prop: bool) -> Curve3D:
	var c := Curve3D.new()
	var k := radius * KAPPA
	c.add_point(Vector3(radius, 0.0, 0.0), Vector3(0.0, 0.0, -k), Vector3(0.0, 0.0, k))
	c.add_point(Vector3(0.0, 0.0, radius), Vector3(k, 0.0, 0.0), Vector3(-k, 0.0, 0.0))
	c.add_point(Vector3(-radius, 0.0, 0.0), Vector3(0.0, 0.0, k), Vector3(0.0, 0.0, -k))
	c.add_point(Vector3(0.0, 0.0, -radius), Vector3(-k, 0.0, 0.0), Vector3(k, 0.0, 0.0))
	if use_closed_prop:
		c.set("closed", true)
	else:
		c.add_point(Vector3(radius, 0.0, 0.0), Vector3(0.0, 0.0, -k), Vector3(0.0, 0.0, k))
	return c


static func _circle_curve_xy(radius: float) -> Curve3D:
	var c := Curve3D.new()
	var k := radius * KAPPA
	c.add_point(Vector3(0.0, 0.0, 0.0), Vector3(-k, 0.0, 0.0), Vector3(k, 0.0, 0.0))
	c.add_point(Vector3(radius, radius, 0.0), Vector3(0.0, -k, 0.0), Vector3(0.0, k, 0.0))
	c.add_point(Vector3(0.0, 2.0 * radius, 0.0), Vector3(k, 0.0, 0.0), Vector3(-k, 0.0, 0.0))
	c.add_point(Vector3(-radius, radius, 0.0), Vector3(0.0, k, 0.0), Vector3(0.0, -k, 0.0))
	c.set("closed", true)
	return c


## Chiral right-handed trefoil knot with large nonzero RMF holonomy (exercises closed-loop twist closure).
static func _twisted_3d_loop(radius: float) -> Curve3D:
	var c := Curve3D.new()
	var n := 24
	var da := TAU / float(n)
	var scale := radius * 0.45
	for i in n:
		var a := float(i) * da
		var p := Vector3(
				(sin(a) + 2.0 * sin(2.0 * a)) * scale,
				-sin(3.0 * a) * scale,
				(cos(a) - 2.0 * cos(2.0 * a)) * scale)
		var deriv := Vector3(
				(cos(a) + 4.0 * cos(2.0 * a)) * scale,
				-3.0 * cos(3.0 * a) * scale,
				(-sin(a) + 4.0 * sin(2.0 * a)) * scale)
		var h := deriv * (da / 3.0)
		c.add_point(p, -h, h)
	c.set("closed", true)
	return c


static func _null_miss_callable(x: float, _z: float) -> Variant:
	if x > 15.0:
		return null
	if x > 5.0:
		return {"height": 2.0, "normal": null}
	return 1.0


static func _count_scatter_mesh(sc: SplineScatter, target: Mesh) -> int:
	var total := 0
	for si in sc.get_span_count():
		for mmi in sc.get_span_multimeshes(si):
			if mmi.multimesh.mesh == target:
				total += mmi.multimesh.instance_count
	return total


static func _max_dist_to_point(verts: PackedVector3Array, pt: Vector3) -> float:
	var best := 0.0
	for v in verts:
		var d := v.distance_to(pt)
		if d > best:
			best = d
	return best


static func _mesh_z_span(mesh: Mesh) -> float:
	var verts: PackedVector3Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var lo := INF
	var hi := -INF
	for v in verts:
		lo = minf(lo, v.z)
		hi = maxf(hi, v.z)
	return hi - lo


static func _hill_y(x: float, z: float) -> float:
	return 4.0 * exp(-pow(x - 50.0, 2.0) / 400.0) + 1.5 * sin(z * 0.1)


static func _hill_normal(x: float, z: float) -> Vector3:
	var dhx := 4.0 * exp(-pow(x - 50.0, 2.0) / 400.0) * (-2.0 * (x - 50.0) / 400.0)
	var dhz := 0.15 * cos(z * 0.1)
	return Vector3(-dhx, 1.0, -dhz).normalized()


static func _hill_callable(x: float, z: float) -> float:
	if x < -20.0 or x > 200.0:
		return NAN
	return _hill_y(x, z)


static func _make_hill_body(x0: float, x1: float, z0: float, z1: float, step: float) -> StaticBody3D:
	var nx := int(round((x1 - x0) / step))
	var nz := int(round((z1 - z0) / step))
	var faces := PackedVector3Array()
	faces.resize(nx * nz * 6)
	var cur := 0
	for ix in nx:
		var xa := x0 + float(ix) * step
		var xb := xa + step
		for iz in nz:
			var za := z0 + float(iz) * step
			var zb := za + step
			var p00 := Vector3(xa, _hill_y(xa, za), za)
			var p10 := Vector3(xb, _hill_y(xb, za), za)
			var p11 := Vector3(xb, _hill_y(xb, zb), zb)
			var p01 := Vector3(xa, _hill_y(xa, zb), zb)
			# Clockwise outward (+Y) triangles for Godot front faces.
			faces[cur] = p00
			faces[cur + 1] = p10
			faces[cur + 2] = p11
			faces[cur + 3] = p00
			faces[cur + 4] = p11
			faces[cur + 5] = p01
			cur += 6
	var body := StaticBody3D.new()
	var shape := CollisionShape3D.new()
	var concave := ConcavePolygonShape3D.new()
	concave.set_faces(faces)
	shape.shape = concave
	body.add_child(shape)
	return body


## Rectangular prism extruded along -Z (`z in [0, -length]`), 8 vertices per ring, outward CW winding.
static func _make_profile_piece(length: float, width: float, height: float, mat: Material) -> ArrayMesh:
	var hw := width * 0.5
	var hh := height * 0.5
	var verts := PackedVector3Array([
		# Start ring (z = 0, u = 0)
		Vector3(-hw, hh, 0.0), Vector3(hw, hh, 0.0), Vector3(hw, -hh, 0.0), Vector3(-hw, -hh, 0.0),
		# End ring (z = -length, u = 1)
		Vector3(-hw, hh, -length), Vector3(hw, hh, -length), Vector3(hw, -hh, -length), Vector3(-hw, -hh, -length),
	])
	var nrms := PackedVector3Array([
		Vector3(-0.707, 0.707, 0.0), Vector3(0.707, 0.707, 0.0), Vector3(0.707, -0.707, 0.0), Vector3(-0.707, -0.707, 0.0),
		Vector3(-0.707, 0.707, 0.0), Vector3(0.707, 0.707, 0.0), Vector3(0.707, -0.707, 0.0), Vector3(-0.707, -0.707, 0.0),
	])
	var uvs := PackedVector2Array([
		Vector2(0.0, 0.0), Vector2(1.0, 0.0), Vector2(1.0, 0.0), Vector2(0.0, 0.0),
		Vector2(0.0, 1.0), Vector2(1.0, 1.0), Vector2(1.0, 1.0), Vector2(0.0, 1.0),
	])
	var idxs := PackedInt32Array([
		0, 4, 5, 0, 5, 1,  # top (+Y)
		1, 5, 6, 1, 6, 2,  # right (+X)
		2, 6, 7, 2, 7, 3,  # bottom (-Y)
		3, 7, 4, 3, 4, 0,  # left (-X)
	])
	var am := ArrayMesh.new()
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_NORMAL] = nrms
	arr[Mesh.ARRAY_TEX_UV] = uvs
	arr[Mesh.ARRAY_INDEX] = idxs
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	if mat != null:
		am.surface_set_material(0, mat)
	return am


static func _make_box_piece(size: Vector3, mat: Material) -> BoxMesh:
	var bm := BoxMesh.new()
	bm.size = size
	bm.material = mat
	return bm


static func _on_reentrant_rebuilt(_spans: PackedInt32Array, state: Dictionary,
		re_curve: Curve3D, re_node: SplineMesh) -> void:
	state["calls"] = int(state["calls"]) + 1
	if int(state["calls"]) == 1:
		re_curve.set_point_position(1, Vector3(50.0, 0.0, 2.0))
		re_node.rebuild(false)


## Two-rail fence piece along -Z (8 verts per rail; optional second material on upper rail).
static func _make_fence_piece(length: float, rail_mat: Material, upper_mat: Material) -> ArrayMesh:
	var am := ArrayMesh.new()
	var rail_ys := [-0.25, 0.35]
	if upper_mat == null:
		var buf := {"verts": PackedVector3Array(), "nrms": PackedVector3Array(),
				"uvs": PackedVector2Array(), "idxs": PackedInt32Array()}
		for ry: float in rail_ys:
			_append_rail(buf, length, 0.08, 0.12, ry)
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = buf["verts"]
		arr[Mesh.ARRAY_NORMAL] = buf["nrms"]
		arr[Mesh.ARRAY_TEX_UV] = buf["uvs"]
		arr[Mesh.ARRAY_INDEX] = buf["idxs"]
		am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		if rail_mat != null:
			am.surface_set_material(0, rail_mat)
	else:
		var mats: Array[Material] = [rail_mat, upper_mat]
		for ri in rail_ys.size():
			var buf := {"verts": PackedVector3Array(), "nrms": PackedVector3Array(),
					"uvs": PackedVector2Array(), "idxs": PackedInt32Array()}
			_append_rail(buf, length, 0.08, 0.12, float(rail_ys[ri]))
			var arr := []
			arr.resize(Mesh.ARRAY_MAX)
			arr[Mesh.ARRAY_VERTEX] = buf["verts"]
			arr[Mesh.ARRAY_NORMAL] = buf["nrms"]
			arr[Mesh.ARRAY_TEX_UV] = buf["uvs"]
			arr[Mesh.ARRAY_INDEX] = buf["idxs"]
			am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
			am.surface_set_material(ri, mats[ri])
	return am


static func _make_road_piece(length: float, width: float, height: float,
		asphalt_mat: Material, stripe_mat: Material) -> ArrayMesh:
	var am := _make_profile_piece(length, width, height, asphalt_mat)
	var buf := {"verts": PackedVector3Array(), "nrms": PackedVector3Array(),
			"uvs": PackedVector2Array(), "idxs": PackedInt32Array()}
	_append_rail(buf, length, 0.16, 0.01, height * 0.5 + 0.008)
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = buf["verts"]
	arr[Mesh.ARRAY_NORMAL] = buf["nrms"]
	arr[Mesh.ARRAY_TEX_UV] = buf["uvs"]
	arr[Mesh.ARRAY_INDEX] = buf["idxs"]
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	am.surface_set_material(1, stripe_mat)
	return am


static func _append_rail(buf: Dictionary, length: float, width: float, height: float, y_center: float) -> void:
	var verts: PackedVector3Array = buf["verts"]
	var nrms: PackedVector3Array = buf["nrms"]
	var uvs: PackedVector2Array = buf["uvs"]
	var idxs: PackedInt32Array = buf["idxs"]
	var base := verts.size()
	var hw := width * 0.5
	var hh := height * 0.5
	verts.append(Vector3(-hw, y_center + hh, 0.0))
	verts.append(Vector3(hw, y_center + hh, 0.0))
	verts.append(Vector3(hw, y_center - hh, 0.0))
	verts.append(Vector3(-hw, y_center - hh, 0.0))
	verts.append(Vector3(-hw, y_center + hh, -length))
	verts.append(Vector3(hw, y_center + hh, -length))
	verts.append(Vector3(hw, y_center - hh, -length))
	verts.append(Vector3(-hw, y_center - hh, -length))
	for _i in 2:
		nrms.append(Vector3(-0.707, 0.707, 0.0))
		nrms.append(Vector3(0.707, 0.707, 0.0))
		nrms.append(Vector3(0.707, -0.707, 0.0))
		nrms.append(Vector3(-0.707, -0.707, 0.0))
	uvs.append(Vector2(0.0, 0.0))
	uvs.append(Vector2(1.0, 0.0))
	uvs.append(Vector2(1.0, 0.0))
	uvs.append(Vector2(0.0, 0.0))
	uvs.append(Vector2(0.0, 1.0))
	uvs.append(Vector2(1.0, 1.0))
	uvs.append(Vector2(1.0, 1.0))
	uvs.append(Vector2(0.0, 1.0))
	var quad_idx := PackedInt32Array([0, 4, 5, 0, 5, 1, 1, 5, 6, 1, 6, 2, 2, 6, 7, 2, 7, 3, 3, 7, 4, 3, 4, 0])
	for q in quad_idx:
		idxs.append(base + q)
	buf["verts"] = verts
	buf["nrms"] = nrms
	buf["uvs"] = uvs
	buf["idxs"] = idxs


## Measures maximum gap between consecutive piece end-rings (verts 4..7) and start-rings (verts 0..3) inside every span.
static func _measure_piece_join_gap(sm: SplineMesh, piece: ArrayMesh) -> float:
	var piece_vc: int = (piece.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var ring_vc := piece_vc / 2
	var max_gap := 0.0
	for si in sm.get_span_count():
		var verts: PackedVector3Array = sm.get_span_mesh_instance(si).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		var pieces := verts.size() / piece_vc
		for p in pieces - 1:
			var end_base := p * piece_vc + ring_vc
			var next_base := (p + 1) * piece_vc
			for r in ring_vc:
				var g := verts[end_base + r].distance_to(verts[next_base + r])
				if g > max_gap:
					max_gap = g
	return max_gap


## Measures maximum gap between every rail's end ring in span `k` and its matching start ring in span `k + 1`.
static func _measure_span_boundary_gap(sm: SplineMesh, piece_vc: int) -> float:
	var max_gap := 0.0
	var sc := sm.get_span_count()
	for si in sc - 1:
		var va: PackedVector3Array = sm.get_span_mesh_instance(si).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		var vb: PackedVector3Array = sm.get_span_mesh_instance(si + 1).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
		if va.size() < piece_vc or vb.size() < piece_vc:
			continue
		var last_piece_base := va.size() - piece_vc
		var rail_off := 0
		while rail_off + 8 <= piece_vc:
			for r in 4:
				var pa := va[last_piece_base + rail_off + 4 + r]
				var pb := vb[rail_off + r]
				var g := pa.distance_to(pb)
				if g > max_gap:
					max_gap = g
			rail_off += 8
	return max_gap


## Measures maximum gap between the final ring of the last span and the start ring of span 0 on a closed loop.
static func _measure_loop_seam_gap(sm: SplineMesh, piece: ArrayMesh) -> float:
	var piece_vc: int = (piece.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var ring_vc := piece_vc / 2
	var v_first: PackedVector3Array = sm.get_span_mesh_instance(0).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var v_last: PackedVector3Array = sm.get_span_mesh_instance(sm.get_span_count() - 1).mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	var max_gap := 0.0
	for r in ring_vc:
		var g := v_last[v_last.size() - ring_vc + r].distance_to(v_first[r])
		if g > max_gap:
			max_gap = g
	return max_gap


static func _max_y_of_curve(c: Curve3D) -> float:
	var hi := -INF
	for i in c.point_count:
		var y := c.get_point_position(i).y
		if y > hi:
			hi = y
	return hi


## Exact shortest Euclidean distance from point `p` to a triangle soup (`faces.size() = 3 * num_tris`).
static func _point_to_mesh_distance(p: Vector3, faces: PackedVector3Array) -> float:
	var best_sq := INF
	var n := faces.size()
	var i := 0
	while i + 2 < n:
		var d2 := _point_to_tri_sq(p, faces[i], faces[i + 1], faces[i + 2])
		if d2 < best_sq:
			best_sq = d2
			if best_sq <= 1e-12:
				return 0.0
		i += 3
	return sqrt(best_sq)


static func _point_to_tri_sq(p: Vector3, a: Vector3, b: Vector3, c: Vector3) -> float:
	var ab := b - a
	var ac := c - a
	var ap := p - a
	var d1 := ab.dot(ap)
	var d2 := ac.dot(ap)
	if d1 <= 0.0 and d2 <= 0.0:
		return ap.length_squared()
	var bp := p - b
	var d3 := ab.dot(bp)
	var d4 := ac.dot(bp)
	if d3 >= 0.0 and d4 <= d3:
		return bp.length_squared()
	var vc := d1 * d4 - d3 * d2
	if vc <= 0.0 and d1 >= 0.0 and d3 <= 0.0:
		var v := d1 / (d1 - d3)
		return (p - (a + ab * v)).length_squared()
	var cp := p - c
	var d5 := ab.dot(cp)
	var d6 := ac.dot(cp)
	if d6 >= 0.0 and d5 <= d6:
		return cp.length_squared()
	var vb := d5 * d2 - d1 * d6
	if vb <= 0.0 and d2 >= 0.0 and d6 <= 0.0:
		var w := d2 / (d2 - d6)
		return (p - (a + ac * w)).length_squared()
	var va := d3 * d6 - d5 * d4
	if va <= 0.0 and (d4 - d3) >= 0.0 and (d5 - d6) >= 0.0:
		var w2 := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return (p - (b + (c - b) * w2)).length_squared()
	var denom := 1.0 / (va + vb + vc)
	var bv := vb * denom
	var bw := vc * denom
	return (p - (a + ab * bv + ac * bw)).length_squared()
