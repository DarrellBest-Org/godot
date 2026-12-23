extends SceneTree
## Headless verification harness for `addons/aaa_blockout/` (`tests/test_blockout.py`):
##
##     godot --headless --path game --script res://addons/aaa_blockout/blockout_check.gd -- <work_dir>
##
## Prints one JSON line: `BUILD BLOCKOUT {json}` including `cpu_ms` (worst single push/pull tick on a >=200-face
## room) and `memory_bytes`.

const BlockoutMesh := preload("res://addons/aaa_blockout/blockout_mesh.gd")
const BlockoutNode := preload("res://addons/aaa_blockout/blockout_node.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	var work_dir := args[0] if args.size() >= 1 else OS.get_user_data_dir()
	DirAccess.make_dir_recursive_absolute(work_dir)

	var perf := _check_perf_200_faces()
	var ops := _check_operations()
	var undo := _check_undo_redo()
	var baked := _check_bake(work_dir)
	var edge := await _check_edge_cases()

	var report := {
		"cpu_ms": perf["cpu_ms"],
		"memory_bytes": perf["memory_bytes"],
		"perf": perf,
		"operations": ops,
		"undo_redo": undo,
		"bake": baked,
		"edge_cases": edge,
	}
	print("BUILD BLOCKOUT " + JSON.stringify(report))
	await process_frame
	quit(0)


func _check_operations() -> Dictionary:
	# 1. Room: 6 x 3 x 5 m interior, wall 0.25, floor 0.2, ceiling 0.2 -> analytical volume = 31.55 m^3.
	var house := BlockoutMesh.new()
	var ok_room := house.add_room(Vector3.ZERO, Vector3(6.0, 3.0, 5.0), 0.25, 0.2, 0.2, true)
	var m_room := house.validate_manifold()

	# 2. Push and pull North exterior wall face (z = -0.25, area = 6.5 * 3.0 = 19.5 m^2).
	var north_idx := house.pick_face(Vector3(3.0, 1.5, -2.0), Vector3.BACK)
	var ok_push := house.push_pull_face(north_idx, 0.5)
	var m_push := house.validate_manifold()
	var north_idx2 := house.pick_face(Vector3(3.0, 1.5, -2.0), Vector3.BACK)
	var ok_pull := house.push_pull_face(north_idx2, -0.25)
	var m_pull := house.validate_manifold()

	# 3. Second room adjacent at x = 6.5 (Room 1 east wall x=[6.0,6.25], Room 2 west wall x=[6.25,6.5]).
	var ok_room2 := house.add_room(Vector3(6.5, 0.0, 0.0), Vector3(5.0, 3.0, 5.0), 0.25, 0.2, 0.2, true)
	var m_two_rooms := house.validate_manifold()

	# 4. Door cut through BOTH touching walls between Room 1 and Room 2.
	var ok_door_touch := house.cut_door(Vector3(6.25, 0.0, 2.5), 1.2, 2.2, 0.8, Vector3.RIGHT)
	var m_door_touch := house.validate_manifold()
	var house_tris := house.build_collision_faces()
	var door_touch_clear := _ray_hit_count(house_tris, Vector3(3.0, 1.1, 2.5), Vector3.RIGHT, 6.0)
	var door_touch_lintel := _ray_hit_count(house_tris, Vector3(3.0, 2.6, 2.5), Vector3.RIGHT, 6.0)
	var door_touch_jamb := _ray_hit_count(house_tris, Vector3(3.0, 1.1, 0.8), Vector3.RIGHT, 6.0)

	# 5. Door cut through TWO SEPARATED parallel walls (0.20 m air cavity between them).
	var twin := BlockoutMesh.new()
	twin.add_box(Vector3(0.0, 0.0, 0.0), Vector3(0.25, 3.0, 4.0), BlockoutMesh.TAG_WALL)
	twin.add_box(Vector3(0.45, 0.0, 0.0), Vector3(0.70, 3.0, 4.0), BlockoutMesh.TAG_WALL)
	var twin_before_hits := _ray_hit_count(twin.build_collision_faces(), Vector3(-1.0, 1.1, 2.0), Vector3.RIGHT, 3.0)
	var ok_door_gap := twin.cut_door(Vector3(0.35, 0.0, 2.0), 1.0, 2.2, 1.2, Vector3.RIGHT)
	var m_door_gap := twin.validate_manifold()
	var twin_tris := twin.build_collision_faces()
	var twin_after_door := _ray_hit_count(twin_tris, Vector3(-1.0, 1.1, 2.0), Vector3.RIGHT, 3.0)
	var twin_after_lintel := _ray_hit_count(twin_tris, Vector3(-1.0, 2.6, 2.0), Vector3.RIGHT, 3.0)
	var twin_after_side := _ray_hit_count(twin_tris, Vector3(-1.0, 1.1, 0.5), Vector3.RIGHT, 3.0)

	# 6. Window cut on Room 1 South wall (z in [5.0, 5.25]).
	var ok_win := house.cut_window(Vector3(3.0, 0.0, 5.125), 1.4, 1.2, 0.9, 0.6, Vector3.BACK)
	var m_win := house.validate_manifold()
	var house_tris_w := house.build_collision_faces()
	var win_clear := _ray_hit_count(house_tris_w, Vector3(3.0, 1.5, 4.0), Vector3.BACK, 2.5)
	var win_sill := _ray_hit_count(house_tris_w, Vector3(3.0, 0.4, 4.0), Vector3.BACK, 2.5)
	var win_header := _ray_hit_count(house_tris_w, Vector3(3.0, 2.6, 4.0), Vector3.BACK, 2.5)

	# 7. Stairs: isolated exact volume & step heights, then placed inside house.
	var stairs_only := BlockoutMesh.new()
	var ok_stairs_iso := stairs_only.add_stairs(Vector3.ZERO, 1.4, 2.5, 3.0, 10, Vector3.BACK)
	var m_stairs_iso := stairs_only.validate_manifold()
	var stairs_tris := stairs_only.build_collision_faces()
	var step_heights: Array[float] = []
	for si in 10:
		var z_mid := (float(si) + 0.5) * 0.3
		step_heights.append(_ray_first_y(stairs_tris, Vector3(0.0, 5.0, z_mid)))
	var ok_stairs_house := house.add_stairs(Vector3(1.5, 0.0, 0.5), 1.4, 2.5, 3.0, 10, Vector3.BACK)
	var m_stairs_house := house.validate_manifold()

	# 8. Ramp: isolated exact volume & slope heights, then placed at exterior entrance.
	var ramp_only := BlockoutMesh.new()
	var ok_ramp_iso := ramp_only.add_ramp(Vector3.ZERO, 1.6, 1.2, 3.6, Vector3.BACK)
	var m_ramp_iso := ramp_only.validate_manifold()
	var ramp_tris := ramp_only.build_collision_faces()
	var ramp_heights: Array[float] = [
		_ray_first_y(ramp_tris, Vector3(0.0, 5.0, 0.9)),
		_ray_first_y(ramp_tris, Vector3(0.0, 5.0, 1.8)),
		_ray_first_y(ramp_tris, Vector3(0.0, 5.0, 2.7)),
	]
	var ok_entry := house.cut_door(Vector3(9.0, 0.0, 5.125), 1.2, 2.2, 0.6, Vector3.BACK)
	var ok_ramp_house := house.add_ramp(Vector3(9.0, -0.2, 7.25), 1.6, 0.2, 2.0, Vector3.FORWARD)
	var m_final_house := house.validate_manifold()

	return {
		"room": {"ok": ok_room, "manifold": m_room},
		"push": {"ok": ok_push, "picked": north_idx, "manifold": m_push},
		"pull": {"ok": ok_pull, "picked": north_idx2, "manifold": m_pull},
		"two_rooms": {"ok": ok_room2, "manifold": m_two_rooms},
		"door_touching_walls": {
			"ok": ok_door_touch, "manifold": m_door_touch,
			"clear_hits": door_touch_clear, "lintel_hits": door_touch_lintel, "jamb_hits": door_touch_jamb,
		},
		"door_separated_walls": {
			"ok": ok_door_gap, "manifold": m_door_gap,
			"before_hits": twin_before_hits, "after_door_hits": twin_after_door,
			"after_lintel_hits": twin_after_lintel, "after_side_hits": twin_after_side,
		},
		"window": {
			"ok": ok_win, "manifold": m_win,
			"clear_hits": win_clear, "sill_hits": win_sill, "header_hits": win_header,
		},
		"stairs_isolated": {"ok": ok_stairs_iso, "manifold": m_stairs_iso, "step_heights": step_heights},
		"stairs_house": {"ok": ok_stairs_house, "manifold": m_stairs_house},
		"ramp_isolated": {"ok": ok_ramp_iso, "manifold": m_ramp_iso, "heights": ramp_heights},
		"final_house": {"ok_entry": ok_entry, "ok_ramp": ok_ramp_house, "manifold": m_final_house},
	}


func _check_undo_redo() -> Dictionary:
	var m := BlockoutMesh.new()
	var bytes_hist: Array[PackedByteArray] = [m.serialize_bytes()]
	var sha_hist: Array[String] = [m.sha256()]
	var mesh_hist: Array[String] = [_array_mesh_digest(m.build_array_mesh(false))]

	var steps: Array[Callable] = [
		func(x: AaaBlockoutMesh) -> bool: return x.add_room(Vector3.ZERO, Vector3(6.0, 3.0, 5.0)),
		func(x: AaaBlockoutMesh) -> bool: return x.push_pull_face(x.pick_face(Vector3(3.0, 1.5, -2.0), Vector3.BACK), 0.4),
		func(x: AaaBlockoutMesh) -> bool: return x.push_pull_face(x.pick_face(Vector3(3.0, 1.5, -2.0), Vector3.BACK), -0.2),
		func(x: AaaBlockoutMesh) -> bool: return x.cut_door(Vector3(3.0, 0.0, 5.125), 1.1, 2.2, 0.8, Vector3.BACK),
		func(x: AaaBlockoutMesh) -> bool: return x.cut_window(Vector3(0.0, 0.0, 2.5), 1.4, 1.2, 0.9, 0.8, Vector3.RIGHT),
		func(x: AaaBlockoutMesh) -> bool: return x.add_stairs(Vector3(1.5, 0.0, 0.5), 1.2, 2.4, 3.0, 8, Vector3.BACK),
	]
	var all_applied := true
	for op in steps:
		m.push_undo_snapshot()
		var applied := bool(op.call(m))
		all_applied = all_applied and applied
		bytes_hist.append(m.serialize_bytes())
		sha_hist.append(m.sha256())
		mesh_hist.append(_array_mesh_digest(m.build_array_mesh(false)))

	var undo_exact := true
	var undo_mesh_exact := true
	for idx in range(steps.size() - 1, -1, -1):
		if not m.undo():
			undo_exact = false
			break
		if m.serialize_bytes() != bytes_hist[idx] or m.sha256() != sha_hist[idx]:
			undo_exact = false
		if _array_mesh_digest(m.build_array_mesh(false)) != mesh_hist[idx]:
			undo_mesh_exact = false

	var redo_exact := true
	var redo_mesh_exact := true
	for idx in range(1, steps.size() + 1):
		if not m.redo():
			redo_exact = false
			break
		if m.serialize_bytes() != bytes_hist[idx] or m.sha256() != sha_hist[idx]:
			redo_exact = false
		if _array_mesh_digest(m.build_array_mesh(false)) != mesh_hist[idx]:
			redo_mesh_exact = false

	# Second independent mesh runs the exact same steps: must match bit-for-bit.
	var m2 := BlockoutMesh.new()
	for op in steps:
		op.call(m2)
	var deterministic := m2.serialize_bytes() == bytes_hist[steps.size()] and m2.sha256() == sha_hist[steps.size()]

	return {
		"all_applied": all_applied,
		"undo_exact": undo_exact,
		"undo_mesh_exact": undo_mesh_exact,
		"redo_exact": redo_exact,
		"redo_mesh_exact": redo_mesh_exact,
		"deterministic": deterministic,
		"final_sha": sha_hist[steps.size()],
		"final_bytes": bytes_hist[steps.size()].size(),
	}


func _check_bake(work_dir: String) -> Dictionary:
	var scene_root := Node3D.new()
	scene_root.name = "House"

	var main_block := BlockoutNode.new()
	main_block.name = "MainRooms"
	var bm := main_block.get_blockout_mesh()
	bm.add_room(Vector3.ZERO, Vector3(6.0, 3.0, 5.0), 0.25, 0.2, 0.2, true)
	bm.add_room(Vector3(6.5, 0.0, 0.0), Vector3(5.0, 3.0, 5.0), 0.25, 0.2, 0.2, true)
	bm.cut_door(Vector3(6.25, 0.0, 2.5), 1.2, 2.2, 0.8, Vector3.RIGHT)
	bm.cut_window(Vector3(3.0, 0.0, 5.125), 1.4, 1.2, 0.9, 0.6, Vector3.BACK)
	bm.add_stairs(Vector3(1.5, 0.0, 0.5), 1.4, 2.5, 3.0, 10, Vector3.BACK)
	main_block.sync_from_mesh()
	scene_root.add_child(main_block)

	var porch := BlockoutNode.new()
	porch.name = "PorchRamp"
	porch.position = Vector3(9.0, -0.2, 7.25)
	porch.get_blockout_mesh().add_ramp(Vector3.ZERO, 1.6, 0.2, 2.0, Vector3.FORWARD)
	porch.sync_from_mesh()
	scene_root.add_child(porch)

	var res := BlockoutNode.bake_scene_blockouts(scene_root, 0.1)
	var mesh_nodes: Array[Node] = scene_root.find_children("*", "MeshInstance3D", true, false)
	var remaining_blockouts: Array[Node] = []
	for child in scene_root.find_children("*", "", true, false):
		if child is AaaBlockout or child.is_in_group(&"aaa_blockout"):
			remaining_blockouts.append(child)

	var baked_mi := mesh_nodes[0] as MeshInstance3D if mesh_nodes.size() == 1 else null
	var baked_arr := baked_mi.mesh as ArrayMesh if baked_mi != null else null
	var uv2_info := BlockoutMesh.validate_uv2(baked_arr) if baked_arr != null else {"ok": false}
	var gi_static := baked_mi != null and baked_mi.gi_mode == GeometryInstance3D.GI_MODE_STATIC
	var has_collision := false
	var col_tris := 0
	if baked_mi != null:
		var body := baked_mi.get_node_or_null(^"Collision") as StaticBody3D
		var cs := body.get_node_or_null(^"Shape") as CollisionShape3D if body != null else null
		if cs != null and cs.shape is ConcavePolygonShape3D:
			has_collision = true
			@warning_ignore("integer_division")
			col_tris = (cs.shape as ConcavePolygonShape3D).get_faces().size() / 3

	# Save to PackedScene and reload to confirm baked mesh, UV2 and collision persist cleanly.
	var packed := PackedScene.new()
	var pack_err := packed.pack(scene_root)
	var tscn_path := work_dir.path_join("baked_house.tscn")
	var save_err := ResourceSaver.save(packed, tscn_path) if pack_err == OK else pack_err
	var reload_ok := false
	var reload_tris := 0
	var addon_dep_count := 0
	if save_err == OK:
		var raw_text := FileAccess.get_file_as_string(tscn_path)
		if "addons/aaa_blockout" in raw_text:
			addon_dep_count += 1
		for dep in ResourceLoader.get_dependencies(tscn_path):
			if "aaa_blockout" in dep:
				addon_dep_count += 1
		var reloaded := ResourceLoader.load(tscn_path, "", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
		if reloaded != null:
			var inst := reloaded.instantiate()
			var rmi := inst.find_children("*", "MeshInstance3D", true, false)
			if rmi.size() == 1 and (rmi[0] as MeshInstance3D).mesh is ArrayMesh:
				var rmesh := (rmi[0] as MeshInstance3D).mesh as ArrayMesh
				var ruv2 := BlockoutMesh.validate_uv2(rmesh)
				var rcs := rmi[0].get_node_or_null(^"Collision/Shape") as CollisionShape3D
				if ruv2["ok"] and rcs != null and rcs.shape is ConcavePolygonShape3D:
					@warning_ignore("integer_division")
					reload_tris = (rcs.shape as ConcavePolygonShape3D).get_faces().size() / 3
					reload_ok = reload_tris == col_tris
			inst.free()

	scene_root.free()
	return {
		"result": res,
		"mesh_node_count": mesh_nodes.size(),
		"remaining_blockout_count": remaining_blockouts.size(),
		"surface_count": baked_arr.get_surface_count() if baked_arr != null else 0,
		"gi_static": gi_static,
		"has_collision": has_collision,
		"collision_triangles": col_tris,
		"uv2": uv2_info,
		"pack_ok": pack_err == OK,
		"save_ok": save_err == OK,
		"reload_ok": reload_ok,
		"reload_tris": reload_tris,
		"addon_dep_count": addon_dep_count,
	}


func _check_perf_200_faces() -> Dictionary:
	var mem_before := OS.get_static_memory_usage()
	var m := BlockoutMesh.new()
	# 8x4 wall segments across 4 walls -> 256 inner/outer wall faces + floor/ceiling = 268 exposed faces (>= 200).
	m.add_room(Vector3.ZERO, Vector3(8.0, 3.2, 6.0), 0.25, 0.2, 0.2, true, Vector2i(8, 4))
	var initial_manifold := m.validate_manifold()
	var f_count := m.face_count()
	var target_ray_origin := Vector3(3.5, 1.2, -2.0)

	# Warm up JIT/allocations before measuring single worst tick.
	for _w in 2:
		var idx_w := m.pick_face(target_ray_origin, Vector3.BACK)
		m.push_pull_face(idx_w, 0.15)
		m.build_array_mesh(false)
		var idx_w2 := m.pick_face(target_ray_origin, Vector3.BACK)
		m.push_pull_face(idx_w2, -0.15)
		m.build_array_mesh(false)

	var samples: Array[float] = []
	var worst_ms := 0.0
	for step in 20:
		var dist := 0.15 if (step % 2) == 0 else -0.15
		var idx := m.pick_face(target_ray_origin, Vector3.BACK)
		var t0 := Time.get_ticks_usec()
		var ok := m.push_pull_face(idx, dist)
		var built := m.build_array_mesh(false)
		var dt := float(Time.get_ticks_usec() - t0) / 1000.0
		if not ok or built.get_surface_count() == 0:
			worst_ms = 9999.0
		samples.append(dt)
		worst_ms = maxf(worst_ms, dt)

	var mem_after := OS.get_static_memory_usage()
	var sorted := samples.duplicate()
	sorted.sort()
	@warning_ignore("integer_division")
	var median_ms := sorted[sorted.size() / 2]
	var final_manifold := m.validate_manifold()

	return {
		"face_count": f_count,
		"cpu_ms": worst_ms,
		"median_ms": median_ms,
		"samples_ms": samples,
		"memory_bytes": maxi(0, mem_after - mem_before),
		"initial_manifold": initial_manifold["manifold"] and initial_manifold["outward"],
		"final_manifold": final_manifold["manifold"] and final_manifold["outward"],
	}


func _check_edge_cases() -> Dictionary:
	# 1. NaN, Inf, zero, negative, over-pull, out-of-range face, corrupt bytes -> all refused cleanly, zero mutation.
	var m := BlockoutMesh.new()
	m.add_box(Vector3.ZERO, Vector3(2.0, 2.0, 2.0))
	var sha0 := m.sha256()
	var refused := {
		"nan_box": not m.add_box(Vector3(NAN, 0.0, 0.0), Vector3.ONE),
		"inf_box": not m.add_box(Vector3.ZERO, Vector3(INF, 1.0, 1.0)),
		"zero_box": not m.add_box(Vector3.ZERO, Vector3(0.0, 1.0, 1.0)),
		"nan_room": not m.add_room(Vector3(NAN, 0.0, 0.0), Vector3(4.0, 3.0, 4.0)),
		"neg_room": not m.add_room(Vector3.ZERO, Vector3(-4.0, 3.0, 4.0)),
		"nan_push": not m.push_pull_face(0, NAN),
		"inf_push": not m.push_pull_face(0, INF),
		"bad_face_neg": not m.push_pull_face(-1, 0.5),
		"bad_face_oob": not m.push_pull_face(99999, 0.5),
		"over_pull": not m.push_pull_face(0, -5.0),
		"nan_door": not m.cut_door(Vector3(NAN, 0.0, 0.0), 1.0, 2.0, 0.5, Vector3.BACK),
		"zero_dir_door": not m.cut_door(Vector3.ONE, 1.0, 2.0, 0.5, Vector3.UP),
		"nan_window": not m.cut_window(Vector3.ONE, NAN, 1.0, 0.9, 0.5, Vector3.BACK),
		"neg_sill_window": not m.cut_window(Vector3.ONE, 1.0, 1.0, -0.5, 0.5, Vector3.BACK),
		"zero_steps_stairs": not m.add_stairs(Vector3.ZERO, 1.0, 2.0, 3.0, 0, Vector3.BACK),
		"nan_ramp": not m.add_ramp(Vector3.ZERO, 1.0, INF, 3.0, Vector3.BACK),
		"empty_bytes": not m.deserialize_bytes(PackedByteArray()),
		"bad_magic": not m.deserialize_bytes("NOPE0123456789".to_ascii_buffer()),
		"truncated_bytes": not m.deserialize_bytes(m.serialize_bytes().slice(0, 16)),
	}
	var untouched := m.sha256() == sha0

	# 2. Idle zero-cost + tree re-entry + debug wireframe + two independent instances at once.
	var holder := Node3D.new()
	root.add_child(holder)

	var a := BlockoutNode.new()
	a.name = "RoomA"
	a.get_blockout_mesh().add_room(Vector3.ZERO, Vector3(4.0, 3.0, 4.0))
	a.sync_from_mesh()

	var b := BlockoutNode.new()
	b.name = "RoomB"
	b.position = Vector3(10.0, 0.0, 0.0)
	b.get_blockout_mesh().add_room(Vector3.ZERO, Vector3(3.0, 3.0, 3.0))
	b.sync_from_mesh()

	holder.add_child(a)
	holder.add_child(b)
	await process_frame

	var b_sha_before := b.get_blockout_mesh().sha256()
	var idle_processing_off := (not a.is_processing()) and (not a.is_physics_processing())
	var rebuilds_before_idle := a.get_rebuild_count()
	for _f in 20:
		await process_frame
	var idle_rebuilds := a.get_rebuild_count() - rebuilds_before_idle

	# Debug view on/off: builds lines on demand, still zero _process during 10 idle frames.
	a.debug_view = true
	var wire_node: MeshInstance3D = null
	for child in a.get_children(true):
		if child.name == &"_BlockoutDebugWire" and child is MeshInstance3D:
			wire_node = child as MeshInstance3D
			break
	var wire_ok := wire_node != null and wire_node.visible and wire_node.mesh != null and wire_node.mesh.get_surface_count() == 1
	var wire_verts := 0
	if wire_ok:
		var warr := (wire_node.mesh as ArrayMesh).surface_get_arrays(0)
		wire_verts = (warr[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var debug_idle_before := a.get_rebuild_count()
	for _f in 10:
		await process_frame
	var debug_idle_rebuilds := a.get_rebuild_count() - debug_idle_before
	var debug_processing_off := (not a.is_processing()) and (not a.is_physics_processing())
	a.debug_view = false
	var wire_hidden := wire_node == null or not wire_node.visible

	# Mutate A while B exists -> B stays byte-identical.
	a.get_blockout_mesh().cut_door(Vector3(2.0, 0.0, 4.125), 1.0, 2.1, 0.8, Vector3.BACK)
	a.sync_from_mesh()
	var b_isolated := b.get_blockout_mesh().sha256() == b_sha_before

	# Remove A from tree and re-enter: exact bytes preserved, single preview child, no error.
	var a_sha_before := a.get_blockout_mesh().sha256()
	holder.remove_child(a)
	await process_frame
	holder.add_child(a)
	await process_frame
	var reenter_ok := a.get_blockout_mesh().sha256() == a_sha_before
	var internal_previews := 0
	for child in a.get_children(true):
		if child.name == &"_BlockoutPreview":
			internal_previews += 1

	# Export strip check: strips unbaked AaaBlockout nodes, preserves baked MeshInstance3D, skips addon paths.
	var strip_root := Node3D.new()
	var unbaked := BlockoutNode.new()
	unbaked.get_blockout_mesh().add_box(Vector3.ZERO, Vector3.ONE)
	unbaked.sync_from_mesh()
	var baked_keep := unbaked.bake_to_node("BakedKeep")
	strip_root.add_child(unbaked)
	strip_root.add_child(baked_keep)
	var stripped := BlockoutNode.strip_blockouts_from_scene(strip_root)
	var keep_present := strip_root.get_node_or_null(^"BakedKeep") != null
	var skip_addon := BlockoutNode.should_skip_export_path("res://addons/aaa_blockout/plugin.gd")
	var keep_game := not BlockoutNode.should_skip_export_path("res://slices/pool/pool.tscn")
	strip_root.free()

	holder.queue_free()
	await process_frame

	return {
		"refused": refused,
		"untouched": untouched,
		"idle_processing_off": idle_processing_off,
		"idle_rebuilds": idle_rebuilds,
		"debug_wire_ok": wire_ok,
		"debug_wire_verts": wire_verts,
		"debug_idle_rebuilds": debug_idle_rebuilds,
		"debug_processing_off": debug_processing_off,
		"wire_hidden": wire_hidden,
		"two_instances_isolated": b_isolated,
		"reenter_ok": reenter_ok,
		"internal_previews": internal_previews,
		"export_stripped_count": stripped,
		"export_kept_baked": keep_present,
		"export_skips_addon_path": skip_addon,
		"export_keeps_game_path": keep_game,
	}


static func _array_mesh_digest(mesh: ArrayMesh) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	if mesh != null and mesh.get_surface_count() > 0:
		var arr := mesh.surface_get_arrays(0)
		ctx.update((arr[Mesh.ARRAY_VERTEX] as PackedVector3Array).to_byte_array())
		ctx.update((arr[Mesh.ARRAY_NORMAL] as PackedVector3Array).to_byte_array())
		ctx.update((arr[Mesh.ARRAY_TEX_UV] as PackedVector2Array).to_byte_array())
		ctx.update((arr[Mesh.ARRAY_INDEX] as PackedInt32Array).to_byte_array())
	return ctx.finish().hex_encode()


## Independent Möller–Trumbore ray-triangle hit count along segment `[origin, origin + dir * max_dist]`.
static func _ray_hit_count(tris: PackedVector3Array, origin: Vector3, dir: Vector3, max_dist: float) -> int:
	var d := dir.normalized()
	var hits := 0
	@warning_ignore("integer_division")
	var n := tris.size() / 3
	for ti in n:
		var t := _ray_triangle(origin, d, tris[ti * 3], tris[ti * 3 + 1], tris[ti * 3 + 2])
		if t >= 0.0 and t <= max_dist:
			hits += 1
	return hits


## Highest Y surface hit by a downward ray from `origin`.
static func _ray_first_y(tris: PackedVector3Array, origin: Vector3) -> float:
	var best_t := INF
	@warning_ignore("integer_division")
	var n := tris.size() / 3
	for ti in n:
		var t := _ray_triangle(origin, Vector3.DOWN, tris[ti * 3], tris[ti * 3 + 1], tris[ti * 3 + 2])
		if t >= 0.0 and t < best_t:
			best_t = t
	return origin.y - best_t if best_t < INF else -INF


static func _ray_triangle(origin: Vector3, dir: Vector3, v0: Vector3, v1: Vector3, v2: Vector3) -> float:
	var e1 := v1 - v0
	var e2 := v2 - v0
	var h := dir.cross(e2)
	var a := e1.dot(h)
	if absf(a) < 1e-8:
		return -1.0
	var f := 1.0 / a
	var s := origin - v0
	var u := f * s.dot(h)
	if u < -1e-6 or u > 1.0 + 1e-6:
		return -1.0
	var q := s.cross(e1)
	var v := f * dir.dot(q)
	if v < -1e-6 or u + v > 1.0 + 1e-6:
		return -1.0
	var t := f * e2.dot(q)
	return t if t > 1e-6 else -1.0
