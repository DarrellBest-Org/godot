extends SceneTree
## Verifies Voronoi fracture geometry and AaaFractureBody physics headless, printing one JSON line:
##
##     godot --headless --path game --script res://addons/aaa_destruction/fracture_check.gd

const VoronoiFracture := preload("res://addons/aaa_destruction/voronoi_fracture.gd")
const FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")
const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")

const WALL_SIZE := Vector3(4.0, 3.0, 0.3)
const WALL_DENSITY := 2400.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var report := {}
	# Run headless timing first so pass 0 is genuinely the first break in the process (all defaults on).
	await _check_timing_headless(report)
	_check_wall(report)
	_check_displaced_relief(report)
	_check_inputs_and_degenerates(report)
	_check_clustered(report)
	await _check_physics(report)
	await _check_hold_and_expiry(report)
	await _check_live_cap(report)
	await _check_reparent(report)
	await _check_rotated_body(report)
	await _check_settling_and_heap(report)
	await _check_settled_cap_and_support_wake(report)
	await _check_prepared_rubble_matches(report)
	await _check_unfinished_rubble_freed(report)
	await _check_lazy_and_memory_100_walls(report)
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	await process_frame
	print("BUILD FRACTURE " + JSON.stringify(report))
	quit(0)


## Measures cutting and full default-on lazy breaks (40 and 120 chunks, first and later pass) headless for 4 s each.
func _check_timing_headless(report: Dictionary) -> void:
	var timing := {}
	for n in [40, 120]:
		for rel in [{}, {"amplitude": 0.024, "step": 0.065}]:
			var t := Time.get_ticks_usec()
			VoronoiFracture.fracture(WALL_SIZE, n, 7, {}, rel)
			timing["cut_%d_%s_ms" % [n, "relief" if not (rel as Dictionary).is_empty() else "flat"]] = (
					Time.get_ticks_usec() - t) / 1000.0
	var arena := Node3D.new()
	var fl := StaticBody3D.new()
	var cs := CollisionShape3D.new()
	cs.shape = WorldBoundaryShape3D.new()
	fl.add_child(cs)
	arena.add_child(fl)
	root.add_child(arena)
	for pass_i in 2:
		for n in [40, 120]:
			var w := FractureBody.new()
			w.size = WALL_SIZE
			w.chunk_count = n
			w.rng_seed = 7 + pass_i
			w.position = Vector3(0.0, 1.51, 0.0)
			arena.add_child(w)
			for _i in 20:
				await process_frame
			var frames: Array[float] = []
			var idle := 0.0
			for _i in 10:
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
			var foot := w.get_node_or_null(^"FootRubble")
			var foot_drawn := int(foot.get("stats").get("drawn", 0)) if foot != null else 0
			timing["p%d_n%d" % [pass_i, n]] = {
				"call_ms": call_ms, "pieces_after_ms": broke, "idle_max": idle,
				"worst": sorted.slice(0, 5), "median": sorted[sorted.size() / 2],
				"frames": frames.size(), "broken": w.is_broken, "foot_drawn": foot_drawn,
			}
			w.queue_free()
			FractureBody.clear_live_bodies()
			FractureBody.clear_settled_bodies()
			await process_frame
	arena.queue_free()
	await process_frame
	report["timing_headless"] = timing


func _check_wall(report: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var chunks := VoronoiFracture.fracture(WALL_SIZE, 200, 7)
	report["fracture_200_ms"] = (Time.get_ticks_usec() - t0) / 1000.0
	report["digest_a"] = VoronoiFracture.chunks_digest(chunks)
	report["digest_b"] = VoronoiFracture.chunks_digest(VoronoiFracture.fracture(WALL_SIZE, 200, 7))
	report["digest_other"] = VoronoiFracture.chunks_digest(VoronoiFracture.fracture(WALL_SIZE, 200, 8))
	report["wall"] = _inspect_chunks(chunks, WALL_SIZE)
	report["sampling"] = _sample_partition(chunks, WALL_SIZE, 2000, 999)


func _check_inputs_and_degenerates(report: Dictionary) -> void:
	var box_mesh := BoxMesh.new()
	box_mesh.size = WALL_SIZE
	for pair in [["planes_input", VoronoiFracture.box_planes(WALL_SIZE)], ["mesh_input", box_mesh]]:
		var geo := _inspect_chunks(VoronoiFracture.fracture(pair[1], 32, 11), WALL_SIZE)
		report[pair[0]] = {"chunks": geo["chunk_count"], "volume_sum": geo["volume_sum"],
				"non_manifold_edges": geo["non_manifold_edges"]}
	# 2 cm cube given as planes, broken into 20 chunks: checks scale-tied tolerances on small solids.
	var tiny := Vector3.ONE * 0.02
	var tiny_geo := _inspect_chunks(VoronoiFracture.fracture(VoronoiFracture.box_planes(tiny), 20, 13), tiny)
	report["tiny_cube"] = {
		"chunks": tiny_geo["chunk_count"], "volume_sum": tiny_geo["volume_sum"],
		"non_manifold_edges": tiny_geo["non_manifold_edges"], "flipped_normals": tiny_geo["flipped_normals"],
		"max_concavity": tiny_geo["max_concavity"],
	}
	# Regular 2x2x2 lattice in a 1 m cube plus near-coplanar jitter and a duplicate seed.
	var lattice := PackedVector3Array()
	for sx in [-0.25, 0.25]:
		for sy in [-0.25, 0.25]:
			for sz in [-0.25, 0.25]:
				lattice.append(Vector3(sx, sy, sz))
	lattice[7] += Vector3(1e-6, -1e-6, 0.5e-6)
	lattice.append(lattice[0])
	var dgeo := _inspect_chunks(VoronoiFracture.fracture(Vector3.ONE, lattice, 1), Vector3.ONE)
	report["degenerate"] = {"chunks": dgeo["chunk_count"], "volume_sum": dgeo["volume_sum"],
			"non_manifold_edges": dgeo["non_manifold_edges"], "max_concavity": dgeo["max_concavity"],
			"flipped_normals": dgeo["flipped_normals"]}


func _check_clustered(report: Dictionary) -> void:
	var impact := Vector3(0.0, 0.0, 0.15)
	var chunks := VoronoiFracture.fracture(WALL_SIZE, 200, 7, {"point": impact, "radius": 0.7, "share": 0.65})
	var geo := _inspect_chunks(chunks, WALL_SIZE)
	var near_sum := 0.0
	var near_n := 0
	var far_sum := 0.0
	var far_n := 0
	for c in chunks:
		var d := (c["center_of_mass"] as Vector3).distance_to(impact)
		if d < 0.7:
			near_sum += float(c["volume"])
			near_n += 1
		elif d > 1.2:
			far_sum += float(c["volume"])
			far_n += 1
	report["clustered"] = {
		"chunks": geo["chunk_count"], "volume_sum": geo["volume_sum"], "non_manifold_edges": geo["non_manifold_edges"],
		"near_count": near_n, "far_count": far_n,
		"near_mean_volume": near_sum / maxf(near_n, 1), "far_mean_volume": far_sum / maxf(far_n, 1),
	}


func _check_physics(report: Dictionary) -> void:
	var arena := _make_arena()
	var wall := _make_wall(arena, WALL_SIZE, 60, 7, true, Vector3(0.0, WALL_SIZE.y * 0.5 + 0.01, 0.0))
	var sig := {"fired": 0, "count": 0}
	wall.broken.connect(func(_pt: Vector3, cnt: int) -> void:
		sig["fired"] += 1
		sig["count"] = cnt)
	while not wall.is_prepared():
		await process_frame
	var intact_before := wall.get_node_or_null(^"Intact") != null
	# 8,640 kg concrete wall (~144 kg per chunk): 500 N*s gives ~3.5 m/s at the impact point.
	var spawned := wall.break_at(Vector3(0.0, WALL_SIZE.y * 0.5, WALL_SIZE.z * 0.5 + 0.15), 500.0)
	var intact_after := wall.get_node_or_null(^"Intact") != null
	var bodies := wall.live_chunks().duplicate()
	var starts: Array[Vector3] = []
	for b in bodies:
		starts.append(b.global_position)
	for _frame in 120:
		await physics_frame
	var moved := 0
	var max_disp := 0.0
	var total_mass := 0.0
	var lowest_y := INF
	var nan_count := 0
	for i in bodies.size():
		var b: RigidBody3D = bodies[i]
		if not b.global_position.is_finite() or not b.linear_velocity.is_finite() or not b.global_basis.is_finite():
			nan_count += 1
			continue
		var disp := b.global_position.distance_to(starts[i])
		moved += int(disp > 0.05)
		max_disp = maxf(max_disp, disp)
		total_mass += b.mass
		lowest_y = minf(lowest_y, b.global_position.y)
	report["physics"] = {
		"intact_before": intact_before, "intact_after": intact_after, "spawned": spawned,
		"live_after": wall.live_chunks().size(), "signal": sig, "moved": moved, "max_displacement": max_disp,
		"total_mass": total_mass, "lowest_y": lowest_y, "nan_count": nan_count,
	}
	arena.queue_free()
	await process_frame


func _check_hold_and_expiry(report: Dictionary) -> void:
	var arena := _make_arena()
	var held_wall := FractureBody.new()
	held_wall.size = WALL_SIZE
	held_wall.chunk_count = 80
	held_wall.rng_seed = 3
	held_wall.density = WALL_DENSITY
	held_wall.cluster_point = Vector3.ZERO
	held_wall.cluster_radius = 1.0
	held_wall.cluster_share = 0.65
	held_wall.prepare_on_ready = true
	held_wall.prepare_in_thread = false
	held_wall.spawn_foot_rubble = false
	held_wall.small_piece_size = 0.0
	held_wall.hold_radius = 1.2
	held_wall.position = Vector3(0.0, WALL_SIZE.y * 0.5 + 0.01, 0.0)
	arena.add_child(held_wall)
	held_wall.break_at(Vector3(0.0, WALL_SIZE.y * 0.5, 0.5), 350.0)
	var bodies := held_wall.live_chunks().duplicate()
	var starts: Array[Vector3] = []
	var frozen: Array[bool] = []
	for b in bodies:
		starts.append(b.global_position)
		frozen.append(b.freeze)
	var expiry_wall := _make_wall(arena, Vector3(2.0, 2.0, 0.3), 30, 5, false, Vector3(8.0, 1.05, 0.0))
	expiry_wall.small_piece_size = 0.7
	expiry_wall.small_piece_lifetime = 0.25
	var exp_spawned := expiry_wall.break_at(Vector3(8.0, 1.0, 0.25), 120.0)
	for _frame in 30:
		await physics_frame
	var fixed_count := 0
	var fixed_max_move := 0.0
	var loose_count := 0
	var loose_moved := 0
	var loose_max_move := 0.0
	var loose_max_speed := 0.0
	for i in bodies.size():
		var b: RigidBody3D = bodies[i]
		var disp := b.global_position.distance_to(starts[i])
		if frozen[i]:
			fixed_count += 1
			fixed_max_move = maxf(fixed_max_move, disp)
		else:
			loose_count += 1
			loose_max_move = maxf(loose_max_move, disp)
			loose_max_speed = maxf(loose_max_speed, b.linear_velocity.length())
			if disp > 0.02:
				loose_moved += 1
	report["hold_radius"] = {
		"fixed_count": fixed_count, "fixed_max_move": fixed_max_move, "loose_count": loose_count,
		"loose_moved": loose_moved, "loose_max_move": loose_max_move, "loose_max_speed": loose_max_speed,
	}
	report["small_expiry"] = {"spawned": exp_spawned, "remaining": expiry_wall.live_chunks().size()}
	arena.queue_free()
	await process_frame


## Checks global live-body cap across two walls AND proves held pieces never count against or get retired by the cap.
func _check_live_cap(report: Dictionary) -> void:
	var prev_cap := FractureBody.max_live_bodies
	FractureBody.clear_live_bodies()
	FractureBody.max_live_bodies = 50
	var arena := _make_arena()
	var a := _make_wall(arena, Vector3(2.0, 2.0, 0.3), 40, 1, false, Vector3(-3.0, 1.05, 0.0))
	var b := _make_wall(arena, Vector3(2.0, 2.0, 0.3), 40, 2, false, Vector3(3.0, 1.05, 0.0))
	a.break_at(a.position + Vector3(0.0, 0.0, 0.2), 100.0)
	var after_first := FractureBody.live_body_count()
	b.break_at(b.position + Vector3(0.0, 0.0, 0.2), 100.0)
	report["live_cap"] = {
		"cap": 50, "after_first": after_first, "after_second": FractureBody.live_body_count(),
		"tree_bodies": a.live_chunks().size() + b.live_chunks().size(),
		"first_wall_remaining": a.live_chunks().size(), "second_wall_remaining": b.live_chunks().size(),
	}
	arena.queue_free()
	await process_frame
	# Held pieces > cap: cap = 8, wall has 40 chunks with hold_radius = 1.0 (~28 held > 8, ~12 loose > 8).
	FractureBody.clear_live_bodies()
	FractureBody.max_live_bodies = 8
	var held_arena := _make_arena()
	var wall := _make_wall(held_arena, WALL_SIZE, 40, 3, false, Vector3(0.0, WALL_SIZE.y * 0.5 + 0.01, 0.0))
	wall.hold_radius = 1.0
	var hit := Vector3(0.0, WALL_SIZE.y * 0.5, WALL_SIZE.z * 0.5 + 0.15)
	var ref_chunks := VoronoiFracture.fracture(WALL_SIZE, 40, 3)
	var expected_held := 0
	for c in ref_chunks:
		if (wall.global_transform * (c["center_of_mass"] as Vector3)).distance_to(hit) > 1.0:
			expected_held += 1
	wall.break_at(hit, 300.0)
	var kept_held := 0
	var kept_loose := 0
	for body in wall.live_chunks():
		if body.freeze:
			kept_held += 1
		else:
			kept_loose += 1
	report["held_vs_cap"] = {
		"cap": 8, "expected_held": expected_held, "kept_held": kept_held,
		"kept_loose": kept_loose, "live_body_count": FractureBody.live_body_count(),
	}
	held_arena.queue_free()
	await process_frame
	FractureBody.max_live_bodies = prev_cap


## Reparenting a broken wall (exiting and re-entering the tree) preserves live-body cap tracking and small-piece expiry.
func _check_reparent(report: Dictionary) -> void:
	var prev_cap := FractureBody.max_live_bodies
	FractureBody.clear_live_bodies()
	FractureBody.max_live_bodies = 256
	var arena := _make_arena()
	var holder_a := Node3D.new()
	var holder_b := Node3D.new()
	arena.add_child(holder_a)
	arena.add_child(holder_b)
	var wall := _make_wall(holder_a, Vector3(2.0, 2.0, 0.3), 30, 5, false, Vector3(0.0, 1.05, 0.0))
	wall.small_piece_size = 0.7
	wall.small_piece_lifetime = 0.3
	wall.break_at(Vector3(0.0, 1.0, 0.25), 100.0)
	var before_detach := FractureBody.live_body_count()
	holder_a.remove_child(wall)
	var while_detached := FractureBody.live_body_count()
	holder_b.add_child(wall)
	var after_reattach := FractureBody.live_body_count()
	for _frame in 30:  # 0.5 s > 0.3 s lifetime: small pieces on the reparented wall must still expire
		await physics_frame
	var after_expiry := wall.live_chunks().size()
	# Cap check after reparenting: lower cap and break a second wall so reparented chunks are evicted cleanly.
	var wall_cap := _make_wall(holder_a, Vector3(2.0, 2.0, 0.3), 20, 9, false, Vector3(-4.0, 1.05, 0.0))
	wall_cap.break_at(Vector3(-4.0, 1.0, 0.25), 80.0)
	holder_a.remove_child(wall_cap)
	FractureBody.max_live_bodies = 12
	holder_b.add_child(wall_cap)
	var capped_live := FractureBody.live_body_count()
	var wall_cap_chunks := wall_cap.live_chunks().size()
	report["reparent"] = {
		"before_detach": before_detach, "while_detached": while_detached, "after_reattach": after_reattach,
		"after_expiry": after_expiry, "capped_live": capped_live, "wall_cap_chunks": wall_cap_chunks,
	}
	arena.queue_free()
	await process_frame
	FractureBody.max_live_bodies = prev_cap


## Rotated and moved AaaFractureBody: chunks match the intact box's world corners and impulses point away in world space.
func _check_rotated_body(report: Dictionary) -> void:
	var arena := _make_arena()
	var wall := FractureBody.new()
	wall.size = Vector3(3.0, 2.0, 0.3)
	wall.chunk_count = 30
	wall.rng_seed = 4
	wall.density = WALL_DENSITY
	wall.prepare_on_ready = true
	wall.prepare_in_thread = false
	wall.spawn_foot_rubble = false
	wall.small_piece_size = 0.0
	wall.position = Vector3(4.0, 3.0, -2.0)
	wall.rotation = Vector3(0.25, 0.9, -0.15)
	arena.add_child(wall)
	var h := wall.size * 0.5
	var expected_aabb := AABB()
	var first_corner := true
	for sx in [-h.x, h.x]:
		for sy in [-h.y, h.y]:
			for sz in [-h.z, h.z]:
				var corner := wall.global_transform * Vector3(sx, sy, sz)
				expected_aabb = expected_aabb.expand(corner) if not first_corner else AABB(corner, Vector3.ZERO)
				first_corner = false
	var hit_world := wall.global_transform * Vector3(0.0, 0.0, h.z + 0.2)
	wall.break_at(hit_world, 600.0)
	var bodies := wall.live_chunks().duplicate()
	var chunks_aabb := AABB()
	var first_v := true
	var expected_momentum := Vector3.ZERO
	var expected_dirs: Array[Vector3] = []
	for body: RigidBody3D in bodies:
		var mi := body.get_child(0) as MeshInstance3D
		for s in mi.mesh.get_surface_count():
			var verts: PackedVector3Array = mi.mesh.surface_get_arrays(s)[Mesh.ARRAY_VERTEX]
			for v in verts:
				var wp := body.global_transform * v
				chunks_aabb = chunks_aabb.expand(wp) if not first_v else AABB(wp, Vector3.ZERO)
				first_v = false
		var offset := body.global_position - hit_world
		var dist := offset.length()
		var dir := offset / dist if dist > 1e-4 else Vector3.UP
		var scaled := dist / maxf(wall.impulse_falloff, 0.01)
		expected_momentum += dir * (600.0 / (1.0 + scaled * scaled))
		expected_dirs.append(dir)
	var bounds_err := maxf(chunks_aabb.position.distance_to(expected_aabb.position),
			chunks_aabb.end.distance_to(expected_aabb.end))
	# Zero gravity during the 2-frame check to measure the pure world-space blast impulse via linear momentum.
	for body: RigidBody3D in bodies:
		body.gravity_scale = 0.0
	for _frame in 2:
		await physics_frame
	var actual_momentum := Vector3.ZERO
	var dot_sum := 0.0
	for i in bodies.size():
		var body: RigidBody3D = bodies[i]
		var vel := body.linear_velocity
		actual_momentum += vel * body.mass
		if vel.length() > 1e-4:
			dot_sum += vel.normalized().dot(expected_dirs[i])
	var mom_dot := actual_momentum.normalized().dot(expected_momentum.normalized())
	var mom_rel_err := absf(actual_momentum.length() - expected_momentum.length()) / maxf(expected_momentum.length(), 1e-6)
	report["rotated"] = {
		"bounds_err": bounds_err,
		"momentum_dot": mom_dot,
		"momentum_rel_err": mom_rel_err,
		"mean_dir_dot": dot_sum / maxf(bodies.size(), 1),
	}
	arena.queue_free()
	await process_frame


## Independent geometry audit directly from raw vertices, triangles, normals, UVs, and surface tags.
func _inspect_chunks(chunks: Array[Dictionary], box_size: Vector3) -> Dictionary:
	var scale := maxf(box_size.length(), 1e-6)
	var weld_eps_sq := minf(scale * 1e-6, 1e-6) ** 2
	var area_eps := maxf((scale * 1e-6) ** 2, 1e-18)
	var vol_sum := 0.0
	var vol_err := 0.0
	var non_manifold := 0
	var degen_tris := 0
	var max_concavity := 0.0
	var flipped := 0
	var min_dot := 1.0
	var outer_area := 0.0
	var inner_area := 0.0
	var uv_err := 0.0
	var h := box_size * 0.5
	for c in chunks:
		var verts: PackedVector3Array = c["vertices"]
		var tris: PackedInt32Array = c["triangles"]
		var norms: PackedVector3Array = c["normals"]
		var uvs: PackedVector2Array = c["uvs"]
		var surfs: PackedInt32Array = c["triangle_surfaces"]
		var com: Vector3 = c["center_of_mass"]
		var welded := PackedVector3Array()
		var remap := PackedInt32Array()
		remap.resize(verts.size())
		for vi in verts.size():
			var found := -1
			for wi in welded.size():
				if welded[wi].distance_squared_to(verts[vi]) <= weld_eps_sq:
					found = wi
					break
			if found == -1:
				found = welded.size()
				welded.append(verts[vi])
			remap[vi] = found
		var edges: Dictionary[Vector2i, int] = {}
		var half: Dictionary[Vector2i, int] = {}
		var mesh_vol := 0.0
		@warning_ignore("integer_division")
		for t in tris.size() / 3:
			var i0 := tris[t * 3]
			var i1 := tris[t * 3 + 1]
			var i2 := tris[t * 3 + 2]
			var a := verts[i0]
			var b := verts[i1]
			var cc := verts[i2]
			var cross := (cc - a).cross(b - a)
			var twice := cross.length()
			if twice <= area_eps:
				degen_tris += 1
			else:
				var gn := cross / twice
				flipped += int(gn.dot(a - com) <= 0.0)
				for idx in [i0, i1, i2]:
					var d := gn.dot(norms[idx])
					min_dot = minf(min_dot, d)
					flipped += int(d < 0.99)
				for w in welded:
					max_concavity = maxf(max_concavity, gn.dot(w - a))
			if surfs[t] == VoronoiFracture.SURFACE_OUTER:
				outer_area += twice * 0.5
				if absf(a.z - h.z) < scale * 1e-4 and absf(b.z - h.z) < scale * 1e-4 and absf(cc.z - h.z) < scale * 1e-4:
					for idx in [i0, i1, i2]:
						uv_err = maxf(uv_err, uvs[idx].distance_to(Vector2(verts[idx].x + h.x, h.y - verts[idx].y)))
			else:
				inner_area += twice * 0.5
			mesh_vol += (a - com).dot(cross) / 6.0
			var wa := remap[i0]
			var wb := remap[i1]
			var wc := remap[i2]
			if wa == wb or wb == wc or wc == wa:
				degen_tris += 1
				continue
			for pair in [[wa, wb], [wb, wc], [wc, wa]]:
				var ue := Vector2i(mini(pair[0], pair[1]), maxi(pair[0], pair[1]))
				edges[ue] = edges.get(ue, 0) + 1
				var he := Vector2i(pair[0], pair[1])
				half[he] = half.get(he, 0) + 1
		for e: Vector2i in edges:
			non_manifold += int(edges[e] != 2)
		for he: Vector2i in half:
			non_manifold += int(half[he] != 1 or half.get(Vector2i(he.y, he.x), 0) != 1)
		vol_sum += mesh_vol
		vol_err = maxf(vol_err, absf(mesh_vol - float(c["volume"])))
	return {
		"chunk_count": chunks.size(), "volume_sum": vol_sum, "reported_volume_max_err": vol_err,
		"non_manifold_edges": non_manifold, "degenerate_triangles": degen_tris,
		"max_concavity": max_concavity, "flipped_normals": flipped, "min_normal_dot": min_dot,
		"outer_area": outer_area, "inner_area": inner_area, "front_uv_max_err": uv_err,
	}


func _sample_partition(chunks: Array[Dictionary], box_size: Vector3, samples: int, rng_seed: int) -> Dictionary:
	var all_planes: Array[Array] = []
	var boxes: Array[AABB] = []
	for c in chunks:
		var verts: PackedVector3Array = c["vertices"]
		var tris: PackedInt32Array = c["triangles"]
		var pls: Array[Plane] = []
		@warning_ignore("integer_division")
		for t in tris.size() / 3:
			var a := verts[tris[t * 3]]
			var cross := (verts[tris[t * 3 + 2]] - a).cross(verts[tris[t * 3 + 1]] - a)
			if cross.length_squared() > 1e-14:
				var n := cross.normalized()
				pls.append(Plane(n, n.dot(a)))
		all_planes.append(pls)
		boxes.append(c["bounds"] as AABB)
	var rng := RandomNumberGenerator.new()
	rng.seed = rng_seed
	var h := box_size * 0.5 - Vector3.ONE * 1e-3
	var strict_overlap := 0
	var uncovered := 0
	var exact_one := 0
	var eps := 1e-4
	for _i in samples:
		var p := Vector3(rng.randf_range(-h.x, h.x), rng.randf_range(-h.y, h.y), rng.randf_range(-h.z, h.z))
		var inside_strict := 0
		var inside_eps := 0
		for ci in chunks.size():
			if not boxes[ci].grow(eps).has_point(p):
				continue
			var worst := -INF
			for pl: Plane in all_planes[ci]:
				worst = maxf(worst, pl.distance_to(p))
				if worst > eps:
					break
			if worst <= eps:
				inside_eps += 1
				inside_strict += int(worst < -eps)
		strict_overlap += int(inside_strict > 1)
		uncovered += int(inside_eps == 0)
		exact_one += int(inside_eps == 1)
	return {"samples": samples, "strict_overlap": strict_overlap, "uncovered": uncovered, "exact_one": exact_one}


func _make_arena() -> Node3D:
	var arena := Node3D.new()
	var floor_body := StaticBody3D.new()
	floor_body.position = Vector3(0.0, -0.5, 0.0)
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(60.0, 1.0, 60.0)
	col.shape = box
	floor_body.add_child(col)
	arena.add_child(floor_body)
	root.add_child(arena)
	return arena


func _make_wall(parent: Node3D, box: Vector3, count: int, seed_val: int, threaded: bool, at: Vector3) -> FractureBody:
	var wall := FractureBody.new()
	wall.size = box
	wall.chunk_count = count
	wall.rng_seed = seed_val
	wall.density = WALL_DENSITY
	wall.prepare_on_ready = true
	wall.prepare_in_thread = threaded
	wall.spawn_foot_rubble = false
	wall.small_piece_size = 0.0
	wall.position = at
	parent.add_child(wall)
	return wall


## Displaced cut-face relief: closed manifold meshes, zero displacement on outer wall faces, real relief inside,
## simple convex hulls, controlled triangle count, and matching cut surfaces across every neighbour pair within 0.1 mm.
func _check_displaced_relief(report: Dictionary) -> void:
	var relief := {"amplitude": 0.024, "step": 0.065}
	var chunks := VoronoiFracture.fracture(WALL_SIZE, 120, 7, {}, relief, true)
	var serial_chunks := VoronoiFracture.fracture(WALL_SIZE, 120, 7, {}, relief, false)
	var parallel_digest := VoronoiFracture.chunks_digest(chunks)
	var serial_digest := VoronoiFracture.chunks_digest(serial_chunks)
	var plain := VoronoiFracture.fracture(WALL_SIZE, 120, 7)
	var h := WALL_SIZE * 0.5
	var outer_planes := VoronoiFracture.box_planes(WALL_SIZE)
	var vol_sum := 0.0
	var non_manifold := 0
	var degen := 0
	var total_tris := 0
	var max_chunk_tris := 0
	var max_hull_pts := 0
	var max_outer_disp := 0.0
	var max_inner_disp := 0.0
	var inner_disp_sum := 0.0
	var inner_v_count := 0
	var weld_eps_sq := (WALL_SIZE.length() * 1e-6) ** 2
	var area_eps := (WALL_SIZE.length() * 1e-6) ** 2
	# Spatial hash of every inner triangle by 2 cm quantized centroid for exact neighbour verification.
	var tri_grid: Dictionary[Vector3i, Array] = {}
	var all_inner: Array = []

	for ci in chunks.size():
		var c := chunks[ci]
		var verts: PackedVector3Array = c["vertices"]
		var tris: PackedInt32Array = c["triangles"]
		var surfs: PackedInt32Array = c["triangle_surfaces"]
		var com: Vector3 = c["center_of_mass"]
		var hull: PackedVector3Array = c["hull_points"]
		max_hull_pts = maxi(max_hull_pts, hull.size())
		@warning_ignore("integer_division")
		var ntris := tris.size() / 3
		total_tris += ntris
		max_chunk_tris = maxi(max_chunk_tris, ntris)
		# Collect undisplaced inner planes of chunk ci to measure real perpendicular relief independently.
		var p_planes: Array[Plane] = []
		if ci < plain.size():
			var pv: PackedVector3Array = plain[ci]["vertices"]
			var pt: PackedInt32Array = plain[ci]["triangles"]
			var ps: PackedInt32Array = plain[ci]["triangle_surfaces"]
			for t in ps.size():
				if ps[t] == VoronoiFracture.SURFACE_INNER:
					var a := pv[pt[t * 3]]
					var cr := (pv[pt[t * 3 + 2]] - a).cross(pv[pt[t * 3 + 1]] - a)
					if cr.length_squared() > 1e-14:
						var n := cr.normalized()
						p_planes.append(Plane(n, n.dot(a)))
		var welded := PackedVector3Array()
		var remap := PackedInt32Array()
		remap.resize(verts.size())
		var weld_grid: Dictionary[Vector3i, PackedInt32Array] = {}
		for vi in verts.size():
			var p := verts[vi]
			var cell := Vector3i(roundi(p.x * 500.0), roundi(p.y * 500.0), roundi(p.z * 500.0))
			var found := -1
			for dx in range(-1, 2):
				for dy in range(-1, 2):
					for dz in range(-1, 2):
						var bucket: PackedInt32Array = weld_grid.get(cell + Vector3i(dx, dy, dz), PackedInt32Array())
						for wi in bucket:
							if welded[wi].distance_squared_to(p) <= weld_eps_sq:
								found = wi
								break
						if found != -1:
							break
					if found != -1:
						break
				if found != -1:
					break
			if found == -1:
				found = welded.size()
				welded.append(p)
				var arr: PackedInt32Array = weld_grid.get(cell, PackedInt32Array())
				arr.append(found)
				weld_grid[cell] = arr
			remap[vi] = found
		var half: Dictionary[Vector2i, int] = {}
		var mesh_vol := 0.0
		for t in ntris:
			var i0 := tris[t * 3]
			var i1 := tris[t * 3 + 1]
			var i2 := tris[t * 3 + 2]
			var a := verts[i0]
			var b := verts[i1]
			var cc := verts[i2]
			var cross := (cc - a).cross(b - a)
			if cross.length() <= area_eps:
				degen += 1
			mesh_vol += (a - com).dot(cross) / 6.0
			var wa := remap[i0]
			var wb := remap[i1]
			var wc := remap[i2]
			if wa == wb or wb == wc or wc == wa:
				degen += 1
			else:
				for pair in [[wa, wb], [wb, wc], [wc, wa]]:
					var he := Vector2i(pair[0], pair[1])
					half[he] = half.get(he, 0) + 1
			if surfs[t] == VoronoiFracture.SURFACE_OUTER:
				for p in [a, b, cc]:
					var d_out := INF
					for pl in outer_planes:
						d_out = minf(d_out, absf(pl.distance_to(p)))
					max_outer_disp = maxf(max_outer_disp, d_out)
					max_outer_disp = maxf(max_outer_disp, maxf(absf(p.x) - h.x, maxf(absf(p.y) - h.y, absf(p.z) - h.z)))
			else:
				var entry := [ci, a, b, cc]
				all_inner.append(entry)
				var mid := (a + b + cc) / 3.0
				var gk := Vector3i(floori(mid.x * 50.0), floori(mid.y * 50.0), floori(mid.z * 50.0))
				if not tri_grid.has(gk):
					tri_grid[gk] = []
				(tri_grid[gk] as Array).append(entry)
				for p in [a, b, cc]:
					var best_d := INF
					for pl in p_planes:
						best_d = minf(best_d, absf(pl.distance_to(p)))
					if best_d < INF:
						max_inner_disp = maxf(max_inner_disp, best_d)
						inner_disp_sum += best_d
						inner_v_count += 1
		for he: Vector2i in half:
			non_manifold += int(half[he] != 1 or half.get(Vector2i(he.y, he.x), 0) != 1)
		vol_sum += mesh_vol

	# Verify every inner triangle matches an opposite-winding twin on a neighbouring chunk within 0.1 mm.
	var max_gap := 0.0
	var unmatched := 0
	for entry: Array in all_inner:
		var ci: int = entry[0]
		var a: Vector3 = entry[1]
		var b: Vector3 = entry[2]
		var cc: Vector3 = entry[3]
		var mid := (a + b + cc) / 3.0
		var gk := Vector3i(floori(mid.x * 50.0), floori(mid.y * 50.0), floori(mid.z * 50.0))
		var best := INF
		for dx in range(-1, 2):
			for dy in range(-1, 2):
				for dz in range(-1, 2):
					var bucket: Array = tri_grid.get(gk + Vector3i(dx, dy, dz), [])
					for cand: Array in bucket:
						if int(cand[0]) == ci:
							continue
						var d: Vector3 = cand[1]
						var e: Vector3 = cand[2]
						var f: Vector3 = cand[3]
						var err0 := maxf(a.distance_to(f), maxf(b.distance_to(e), cc.distance_to(d)))
						var err1 := maxf(a.distance_to(e), maxf(b.distance_to(d), cc.distance_to(f)))
						var err2 := maxf(a.distance_to(d), maxf(b.distance_to(f), cc.distance_to(e)))
						best = minf(best, minf(err0, minf(err1, err2)))
						if best < 1e-6:
							break
					if best < 1e-6:
						break
				if best < 1e-6:
					break
			if best < 1e-6:
				break
		if best > 1e-4:
			unmatched += 1
		max_gap = maxf(max_gap, best)

	report["relief"] = {
		"chunks": chunks.size(), "volume_sum": vol_sum,
		"parallel_digest": parallel_digest, "serial_digest": serial_digest,
		"non_manifold_edges": non_manifold, "degenerate_triangles": degen,
		"max_outer_disp_m": max_outer_disp, "max_inner_disp_m": max_inner_disp,
		"mean_inner_disp_m": inner_disp_sum / maxf(inner_v_count, 1),
		"inner_triangles_checked": all_inner.size(), "unmatched_inner_triangles": unmatched,
		"max_neighbour_gap_m": max_gap,
		"total_triangles": total_tris, "mean_triangles_per_chunk": float(total_tris) / maxf(chunks.size(), 1),
		"max_triangles_per_chunk": max_chunk_tris, "max_hull_points": max_hull_pts,
	}


## Verifies settling/freezing, headless GPUParticles suppression, foot rubble creation, and resting on a RubbleField.
func _check_settling_and_heap(report: Dictionary) -> void:
	FractureBody.clear_live_bodies()
	var arena := _make_arena()
	var wall := FractureBody.new()
	wall.size = WALL_SIZE
	wall.chunk_count = 40
	wall.rng_seed = 7
	wall.density = WALL_DENSITY
	wall.prepare_on_ready = true
	wall.prepare_in_thread = false
	wall.spawn_foot_rubble = true
	wall.enable_dust = true
	wall.settle_time = 0.45
	wall.small_piece_size = 0.0
	wall.position = Vector3(0.0, WALL_SIZE.y * 0.5 + 0.01, 0.0)
	arena.add_child(wall)
	wall.break_at(Vector3(0.0, WALL_SIZE.y * 0.5, -0.5), 220.0)
	for _frame in 210:  # 3.5 s at 60 Hz
		await physics_frame
		await process_frame
	var settled := wall.settled_count()
	var settled_max_speed := 0.0
	for body in wall.live_chunks():
		if body.get_meta(&"aaa_settled", false):
			settled_max_speed = maxf(settled_max_speed, body.linear_velocity.length())
	var gpu_particles := wall.find_children("*", "GPUParticles3D", true, false).size()
	var foot := wall.get_node_or_null(^"FootRubble")
	var foot_drawn := int(foot.get("stats").get("drawn", 0)) if foot != null else 0
	var foot_concrete := int(foot.get("stats").get("kinds", {}).get("concrete", 0)) if foot != null else 0
	report["settling"] = {
		"chunks": wall.live_chunks().size(), "settled": settled, "settled_max_speed": settled_max_speed,
		"live_after_settle": FractureBody.live_body_count(),
		"dust_bursts": wall.dust_burst_count, "landing_puffs": wall.landing_puff_count,
		"gpu_particles_headless": gpu_particles,
		"foot_rubble_present": foot != null, "foot_rubble_drawn": foot_drawn, "foot_rubble_concrete": foot_concrete,
	}
	arena.queue_free()
	await process_frame

	# Rubble heap resting: test BOTH a colliding heap and a height-only heap (collision_min_height > peak_height).
	var heap_results := {}
	for mode in [["with_collision", 0.1], ["height_only", 10.0]]:
		FractureBody.clear_live_bodies()
		var h_arena := _make_arena()
		var heap := RubbleField.new()
		heap.name = "Heap"
		heap.footprint = Vector2(5.0, 4.0)
		heap.peak_height = 0.85
		heap.fragment_count = 200
		heap.collision_min_height = float(mode[1])
		heap.position = Vector3(0.0, 0.0, 0.0)
		h_arena.add_child(heap)
		var drop := FractureBody.new()
		drop.size = Vector3(1.6, 1.0, 0.25)
		drop.chunk_count = 16
		drop.rng_seed = 9
		drop.density = WALL_DENSITY
		drop.prepare_on_ready = true
		drop.prepare_in_thread = false
		drop.spawn_foot_rubble = false
		drop.small_piece_size = 0.0
		drop.settle_time = 0.4
		drop.rubble_heap = ^"../Heap"
		drop.position = Vector3(0.0, 1.7, 0.0)
		h_arena.add_child(drop)
		drop.break_at(Vector3(0.0, 1.7, -0.3), 30.0)
		for _f in 180:  # 3.0 s
			await physics_frame
		var on_heap := 0
		var settled_on_heap := 0
		var max_sink := 0.0
		var mean_y := 0.0
		for body in drop.live_chunks():
			var local := heap.global_transform.affine_inverse() * body.global_position
			var surf_h := float(heap.surface_at(local.x, local.z))
			if surf_h > 0.25:
				on_heap += 1
				settled_on_heap += int(body.get_meta(&"aaa_settled", false))
				mean_y += body.global_position.y
				var col := body.get_child(1) as CollisionShape3D
				var pts := (col.shape as ConvexPolygonShape3D).points
				var low_y := INF
				var surf_at_low := surf_h
				for p in pts:
					var wp := body.global_transform * p
					if wp.y < low_y:
						low_y = wp.y
						var lp := heap.global_transform.affine_inverse() * wp
						surf_at_low = float(heap.surface_at(lp.x, lp.z))
				max_sink = maxf(max_sink, surf_at_low - low_y)
		heap_results[mode[0]] = {
			"on_heap": on_heap, "settled_on_heap": settled_on_heap,
			"mean_y": mean_y / maxf(on_heap, 1), "max_sink_m": max_sink,
		}
		h_arena.queue_free()
		await process_frame
	report["rubble_heap"] = heap_results


## Verifies the exported global settled-body cap (oldest retired first, held pieces untouched) and transitive wake of
## settled chunks whose support expires or is retired beneath them.
func _check_settled_cap_and_support_wake(report: Dictionary) -> void:
	var prev_settled_cap := FractureBody.max_settled_bodies
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	var arena := _make_arena()

	# 1. Global settled cap via exported `settled_body_cap`, retiring oldest settled pieces across walls first.
	var wall_a := _make_wall(arena, Vector3(2.0, 1.5, 0.3), 20, 21, false, Vector3(-4.0, 0.8, 0.0))
	wall_a.settled_body_cap = 14
	wall_a.settle_time = 0.35
	wall_a.break_at(Vector3(-4.0, 0.8, -0.4), 160.0)
	var steps_a := 0
	while FractureBody.live_body_count() > 0 and steps_a < 480:
		await physics_frame
		steps_a += 1
	var after_a_global := FractureBody.settled_body_count()
	var after_a_wall := wall_a.settled_count()

	var wall_b := _make_wall(arena, Vector3(2.0, 1.5, 0.3), 10, 22, false, Vector3(4.0, 0.8, 0.0))
	wall_b.settle_time = 0.35
	wall_b.break_at(Vector3(4.0, 0.8, -0.4), 160.0)
	# Held wall whose pieces stay frozen outside hold_radius must never be retired by the settled cap.
	var wall_held := _make_wall(arena, Vector3(2.0, 1.5, 0.3), 20, 23, false, Vector3(0.0, 0.8, -6.0))
	wall_held.hold_radius = 0.2
	wall_held.break_at(Vector3(0.0, 0.8, 50.0), 0.0)
	var held_before := wall_held.held_count()
	var steps_b := 0
	while FractureBody.live_body_count() > 0 and steps_b < 480:
		await physics_frame
		steps_b += 1
	report["settled_cap"] = {
		"cap": 14, "after_a_global": after_a_global, "after_a_wall": after_a_wall,
		"after_b_global": FractureBody.settled_body_count(),
		"after_b_wall_a": wall_a.settled_count(), "after_b_wall_b": wall_b.settled_count(),
		"held_before": held_before, "held_after": wall_held.held_count(),
	}
	arena.queue_free()
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	FractureBody.max_settled_bodies = prev_settled_cap
	await process_frame

	# 2. Support-removal wake: a settled block resting on an expiring small block wakes and falls when support expires.
	var wake_results := {}
	for mode in ["expiry", "cap"]:
		FractureBody.clear_live_bodies()
		FractureBody.clear_settled_bodies()
		FractureBody.max_settled_bodies = prev_settled_cap
		var w_arena := _make_arena()
		var bottom := FractureBody.new()
		bottom.size = Vector3(1.0, 0.45, 1.0)
		bottom.chunk_count = 2
		bottom.rng_seed = 31
		bottom.cut_relief = 0.0
		bottom.prepare_on_ready = true
		bottom.prepare_in_thread = false
		bottom.spawn_foot_rubble = false
		bottom.settle_time = 0.25
		bottom.small_piece_size = 2.0 if mode == "expiry" else 0.0
		bottom.small_piece_lifetime = 1.6
		bottom.position = Vector3(0.0, 0.23, 0.0)
		w_arena.add_child(bottom)
		bottom.break_at(Vector3(0.0, 0.23, 0.0), 0.0)
		for _f in 35:  # 0.58 s: bottom settles on the floor first
			await physics_frame
		var top := FractureBody.new()
		top.size = Vector3(0.55, 0.30, 0.55)
		top.chunk_count = 2
		top.rng_seed = 32
		top.cut_relief = 0.0
		top.prepare_on_ready = true
		top.prepare_in_thread = false
		top.spawn_foot_rubble = false
		top.settle_time = 0.25
		top.small_piece_size = 0.0
		top.position = Vector3(0.0, 0.62, 0.0)
		w_arena.add_child(top)
		top.break_at(Vector3(0.0, 0.62, 0.0), 0.0)
		for _f in 42:  # total ~1.28 s < 1.6 s expiry: top settles frozen on top of bottom
			await physics_frame
		var top_bodies := top.live_chunks().duplicate()
		var settled_before := top.settled_count()
		var y_before := 0.0
		for b in top_bodies:
			y_before += b.global_position.y
		y_before /= maxf(top_bodies.size(), 1)
		if mode == "expiry":
			for _f in 30:  # past 1.6 s lifetime so bottom expires and retires
				await physics_frame
		else:
			# Lower settled cap to 2 so the two oldest settled chunks (bottom) are retired beneath top.
			top.settled_body_cap = 2
		var bottom_left := bottom.live_chunks().size()
		var woke_count := 0
		for b in top_bodies:
			if is_instance_valid(b) and not b.freeze:
				woke_count += 1
		for _f in 100:  # let woken top pieces fall onto the floor and re-settle
			await physics_frame
		var y_after := 0.0
		for b in top_bodies:
			if is_instance_valid(b):
				y_after += b.global_position.y
		y_after /= maxf(top_bodies.size(), 1)
		wake_results[mode] = {
			"settled_before": settled_before, "y_before": y_before, "bottom_left": bottom_left,
			"woke_count": woke_count, "y_after": y_after, "drop_m": y_before - y_after,
			"resettled": top.settled_count(),
		}
		w_arena.queue_free()
		await process_frame
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	FractureBody.max_settled_bodies = prev_settled_cap
	report["support_wake"] = wake_results


## Measures 100 walls lazy (default) vs eager (`prepare_on_ready = true`): static memory before/after, untouched
## walls holding zero pieces, immediate crack decal reaction, spread-out multi-frame building, and longest break frame.
func _check_lazy_and_memory_100_walls(report: Dictionary) -> void:
	const WALL_COUNT := 100
	FractureBody.clear_live_bodies()
	for _i in 3:
		await process_frame
	var mem_base := OS.get_static_memory_usage()
	var lazy_arena := _make_arena()
	var lazy_walls: Array[FractureBody] = []
	for i in WALL_COUNT:
		var w := FractureBody.new()
		w.size = WALL_SIZE
		w.chunk_count = 40
		w.rng_seed = i + 1
		w.density = WALL_DENSITY
		w.spawn_foot_rubble = false
		w.small_piece_size = 0.0
		w.position = Vector3((i % 10) * 6.0, WALL_SIZE.y * 0.5 + 0.01, floorf(float(i) / 10.0) * 6.0)
		lazy_arena.add_child(w)
		lazy_walls.append(w)
	for _i in 4:
		await process_frame
	var mem_lazy := OS.get_static_memory_usage()
	var untouched_prepared := 0
	var untouched_live := 0
	var untouched_intact := 0
	for w in lazy_walls:
		untouched_prepared += w.prepared_chunk_count()
		untouched_live += w.live_chunks().size()
		untouched_intact += int(w.get_node_or_null(^"Intact") != null)

	# Trigger lazy first-hit break on wall 0 and measure immediate reaction, spread-out build frames, and longest frame.
	var target := lazy_walls[0]
	var broken_sig := {"fired": 0, "count": 0}
	target.broken.connect(func(_pt: Vector3, cnt: int) -> void:
		broken_sig["fired"] += 1
		broken_sig["count"] = cnt)
	var t_call := Time.get_ticks_usec()
	var immediate_return := target.break_at(target.global_position + Vector3(0.0, 0.0, 0.35), 260.0)
	var max_frame_ms := (Time.get_ticks_usec() - t_call) / 1000.0
	var immediate_preparing := target.is_preparing()
	var immediate_broken := target.is_broken
	var immediate_decal := target.get_node_or_null(^"Intact/CrackDecal") != null
	var immediate_reactions := target.reaction_count
	var frames_to_break := 0
	while not target.is_broken and frames_to_break < 300:
		var tf := Time.get_ticks_usec()
		await process_frame
		max_frame_ms = maxf(max_frame_ms, (Time.get_ticks_usec() - tf) / 1000.0)
		frames_to_break += 1
	var other_99_prepared := 0
	for i in range(1, WALL_COUNT):
		other_99_prepared += lazy_walls[i].prepared_chunk_count()
	var target_build_frames := target.build_frames
	var target_tris := target.triangle_count()
	lazy_arena.queue_free()
	FractureBody.clear_live_bodies()
	for _i in 4:
		await process_frame

	# Eager baseline (step 1 behaviour: prepare_on_ready = true on all 100 walls).
	var mem_eager_base := OS.get_static_memory_usage()
	var eager_arena := _make_arena()
	var eager_walls: Array[FractureBody] = []
	for i in WALL_COUNT:
		var w := FractureBody.new()
		w.size = WALL_SIZE
		w.chunk_count = 40
		w.rng_seed = i + 1
		w.density = WALL_DENSITY
		w.prepare_on_ready = true
		w.prepare_in_thread = true
		w.spawn_foot_rubble = false
		w.small_piece_size = 0.0
		w.position = Vector3((i % 10) * 6.0, WALL_SIZE.y * 0.5 + 0.01, floorf(float(i) / 10.0) * 6.0)
		eager_arena.add_child(w)
		eager_walls.append(w)
	for w in eager_walls:
		w.wait_until_prepared()
	await process_frame
	var mem_eager := OS.get_static_memory_usage()
	var eager_prepared_total := 0
	for w in eager_walls:
		eager_prepared_total += w.prepared_chunk_count()
	var instant_spawned := eager_walls[0].break_at(eager_walls[0].global_position + Vector3(0.0, 0.0, 0.35), 260.0)
	var instant_broken := eager_walls[0].is_broken
	eager_arena.queue_free()
	FractureBody.clear_live_bodies()
	for _i in 3:
		await process_frame

	report["memory_100_walls"] = {
		"wall_count": WALL_COUNT,
		"mem_eager_delta_mb": maxf(0.0, float(mem_eager - mem_eager_base)) / (1024.0 * 1024.0),
		"mem_lazy_delta_mb": maxf(0.0, float(mem_lazy - mem_base)) / (1024.0 * 1024.0),
		"untouched_prepared_total": untouched_prepared, "untouched_live_total": untouched_live,
		"untouched_intact_count": untouched_intact,
		"immediate_return": immediate_return, "immediate_preparing": immediate_preparing,
		"immediate_broken": immediate_broken, "immediate_decal": immediate_decal,
		"immediate_reactions": immediate_reactions,
		"frames_to_break": frames_to_break, "build_frames": target_build_frames,
		"max_break_frame_ms": max_frame_ms, "broken_signal": broken_sig,
		"other_99_prepared_after_break": other_99_prepared,
		"broken_wall_triangles": target_tris,
		"eager_prepared_total": eager_prepared_total,
		"instant_spawned": instant_spawned, "instant_broken": instant_broken,
	}


## A pile built from `prepare_offline_data()` is the pile `generate()` builds: same fragments, contacts and collision.
func _check_prepared_rubble_matches(report: Dictionary) -> void:
	var piles: Array[Dictionary] = []
	for shape in 2:
		var pair: Array[Dictionary] = []
		for deferred: bool in [false, true]:
			var field := RubbleField.new()
			field.seed = 41 + shape
			field.footprint = Vector2(3.0, 2.0)
			field.peak_height = 0.17 if shape == 0 else 0.6
			field.fragment_count = 900
			field.spill = 0.3
			field.far_range = 0.0
			field.skip_covered = true
			field.banked = shape == 1
			field.collision_min_height = 0.08
			if deferred:
				field.set_meta(&"aaa_defer_generate", true)
			root.add_child(field)
			if deferred:
				var data := field.prepare_offline_data()
				var state := {}
				while not field.apply_prepared_step(data, state):
					pass
			var stats: Dictionary = field.stats.duplicate()
			stats.erase("seconds")
			stats["surface"] = snappedf(field.surface_at(0.4, -0.2), 1e-6)
			stats["children"] = field.get_child_count()
			pair.append(stats)
			field.queue_free()
		piles.append({"generated": pair[0], "prepared": pair[1]})
	await process_frame
	report["prepared_rubble"] = piles


## A pile freed while its collision is still being built (its wall was removed) leaves no nodes behind.
func _check_unfinished_rubble_freed(report: Dictionary) -> void:
	var orphans := Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)
	var field := RubbleField.new()
	field.seed = 41
	field.footprint = Vector2(3.0, 2.0)
	field.peak_height = 0.6
	field.fragment_count = 900
	field.set_meta(&"aaa_defer_generate", true)
	root.add_child(field)
	var data := field.prepare_offline_data()
	var state := {}
	while int(state.get("hull_cursor", 0)) == 0 and not field.apply_prepared_step(data, state):
		pass
	var shapes_built := int(state["hull_cursor"])
	field.queue_free()
	await process_frame
	report["unfinished_rubble"] = {
		"shapes_built": shapes_built,
		"nodes_left": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT) - orphans),
	}
