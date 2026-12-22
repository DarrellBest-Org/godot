extends SceneTree
## Verifies Voronoi fracture geometry and AaaFractureBody physics headless, printing one JSON line:
##
##     godot --headless --path game --script res://addons/aaa_destruction/fracture_check.gd

const VoronoiFracture := preload("res://addons/aaa_destruction/voronoi_fracture.gd")
const FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")

const WALL_SIZE := Vector3(4.0, 3.0, 0.3)
const WALL_DENSITY := 2400.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var report := {}
	_check_wall(report)
	_check_inputs_and_degenerates(report)
	_check_clustered(report)
	await _check_physics(report)
	await _check_hold_and_expiry(report)
	await _check_live_cap(report)
	await _check_reparent(report)
	await _check_rotated_body(report)
	FractureBody.clear_live_bodies()
	await process_frame
	print("BUILD FRACTURE " + JSON.stringify(report))
	quit(0)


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
	held_wall.prepare_in_thread = false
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
	wall.prepare_in_thread = false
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
	wall.prepare_in_thread = threaded
	wall.small_piece_size = 0.0
	wall.position = at
	parent.add_child(wall)
	return wall
