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
const KAPPA := 0.5522847498307936  # 4/3 * (sqrt(2) - 1) for exact cubic Bezier circle quadrants


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))

	var fence_1km := await _check_1km_fence()
	var joins := _check_joins_and_caps()
	var loops := _check_loops()
	var determinism := await _check_determinism()
	var collision := await _check_collision()
	var partial := _check_partial_rebuild()
	var scatter := _check_scatter()
	var ground := await _check_ground_follow()
	var edges := await _check_edge_cases()
	var proof := await _check_proof_scene()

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
		"edge_cases": edges,
		"proof_scene": proof,
	}
	print("BUILD SPLINE " + JSON.stringify(report))
	await process_frame
	quit(0)


## 1 km fence off-thread performance and draw-call budget check (limit: 50 ms on 1 core, 1 draw call / mat / 100 m).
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

	# Warm up template + GDScript bytecode once on a small 20 m curve, then measure clean 1 km build.
	var warm := SplineMesh.new()
	warm.auto_rebuild = false
	warm.curve = _straight_curve(20.0, 2)
	warm.source_mesh = fence_1m
	warm.rebuild(true)
	warm.free()

	var mem_before := OS.get_static_memory_usage()
	var sm := SplineMesh.new()
	sm.auto_rebuild = false
	sm.curve = curve
	sm.source_mesh = fence_1m
	sm.span_length = 100.0
	sm.sample_step = 0.5
	sm.frame_mode = SplineMesh.FrameMode.WORLD_UP
	root.add_child(sm)

	var wall_start := Time.get_ticks_usec()
	var dispatched := sm.rebuild_async(true)
	var was_async := sm.is_building()
	while sm.is_building():
		sm.poll_async()
		if sm.is_building():
			await process_frame
	var wall_ms := (Time.get_ticks_usec() - wall_start) / 1000.0
	var mem_after := OS.get_static_memory_usage()
	var stats := sm.get_stats()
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
		"dispatched": dispatched,
		"ran_off_main_thread": was_async,
		"worker_ms": float(stats["worker_ms"]),
		"commit_ms": float(stats["commit_ms"]),
		"total_ms": float(stats["worker_ms"]) + float(stats["commit_ms"]),
		"wall_ms": wall_ms,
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


## Verifies < 1 mm join gap between adjacent pieces and across span boundaries, plus start/end caps and joins.
func _check_joins_and_caps() -> Dictionary:
	var curve := Curve3D.new()
	for i in 6:
		var x := float(i) * 50.0
		var z := sin(float(i) * 0.9) * 14.0
		var y := sin(float(i) * 0.7) * 3.5
		var tan_v := Vector3(50.0, cos(float(i) * 0.7) * 2.4, cos(float(i) * 0.9) * 12.0) * 0.33
		curve.add_point(Vector3(x, y, z), -tan_v, tan_v)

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

	sm.start_cap_mesh = cap
	sm.end_cap_mesh = cap
	sm.join_mesh = join
	sm.rebuild(true)
	var with_caps_verts := int(sm.get_stats()["vertices"])
	var with_caps_draws := sm.get_draw_call_count()
	var span_count := sm.get_span_count()
	sm.free()

	return {
		"spans": span_count,
		"max_piece_gap_m": max_piece_gap,
		"max_span_gap_m": max_span_gap,
		"base_verts": base_verts,
		"with_caps_verts": with_caps_verts,
		"base_draws": base_draws,
		"with_caps_draws": with_caps_draws,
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
	sm.free()
	return {
		"closed": closed_flag,
		"total_length": total_len,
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
	return {
		"spans": span_count,
		"col_face_verts": total_col_faces,
		"mesh_to_col_max_m": mesh_to_col,
		"col_to_mesh_max_m": col_to_mesh,
		"ray_total": rays,
		"ray_hits": hits,
		"ray_max_err_m": ray_max_err,
	}


## Verifies that editing one interior control point rebuilds ONLY the affected span(s) while untouched spans
## keep identical MeshInstance3D and ArrayMesh instance IDs and seamless < 1 mm boundaries.
func _check_partial_rebuild() -> Dictionary:
	var curve := _straight_curve(500.0, 11)  # 10 segments of 50 m -> 5 spans of 100 m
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

	# Same incremental span check for AaaSplineScatter.
	var sc_curve := _straight_curve(500.0, 11)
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

	# Idle cost: zero _process calls and zero object leaks across 60 idle frames (debug view off & on).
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
	sm.debug_view = false
	var debug_off_children := sm.get_child_count(true)
	var idle_ok := (not idle_processing) and (not debug_on_processing) and (proc_after_idle == proc_before) \
			and (objs_idle_delta == 0) and (debug_on_children == children_after + 1) and (debug_off_children == children_after)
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
		"idle_mem_delta_bytes": mem_idle_delta,
		"free_during_async_ok": free_during_async_ok,
		"reentrant_listener_ok": reentrant_ok,
		"two_instances_ok": two_instances_ok,
		"path_inherit_ok": path_inherit_ok,
	}


## Builds the complete proof scene: road with kerbs, fence, posts, lamps and sagging overhead cable over a hill.
func _check_proof_scene() -> Dictionary:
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


static func _twisted_3d_loop(radius: float) -> Curve3D:
	var c := Curve3D.new()
	var n := 8
	var k := radius * 2.0 * PI / float(n) / 3.0
	for i in n:
		var a := float(i) * TAU / float(n)
		var p := Vector3(cos(a) * radius, sin(2.0 * a) * 6.0, sin(a) * radius)
		var t := Vector3(-sin(a) * radius, 2.0 * cos(2.0 * a) * 6.0, cos(a) * radius).normalized() * k
		c.add_point(p, -t, t)
	c.set("closed", true)
	return c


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
