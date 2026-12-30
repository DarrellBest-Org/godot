extends SceneTree
## Headless verification harness for `addons/aaa_blockout/` (`tests/test_blockout.py`):
##
##     godot --headless --path game --script res://addons/aaa_blockout/blockout_check.gd -- <work_dir>
##
## Prints one JSON line: `BUILD BLOCKOUT {json}` including `cpu_ms` (worst single push/pull tick on a >=200-face
## room) and `memory_bytes`.

const BlockoutMesh := preload("res://addons/aaa_blockout/blockout_mesh.gd")
const BlockoutNode := preload("res://addons/aaa_blockout/blockout_node.gd")
const PLUGIN_PATH := "res://addons/aaa_blockout/plugin.gd"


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
	var edge := await _check_edge_cases(work_dir)

	var report := {
		"cpu_ms": perf["cpu_ms"],
		"memory_bytes": perf["memory_bytes"],
		"perf": perf,
		"operations": ops,
		"undo_redo": undo,
		"bake": baked,
		"persistence": _check_bake_persistence(),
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

	# 2. Push and pull North exterior wall face (z = -0.25, area = 6.5 * 3.0 = 19.5 m^2) with cell-ref tracking.
	var north_idx := house.pick_face(Vector3(3.0, 1.5, -2.0), Vector3.BACK)
	var north_ref := house.get_face_cell_ref(north_idx)
	var ok_push := house.push_pull_face(north_idx, 0.5)
	var m_push := house.validate_manifold()
	var tracked_idx := house.find_exposed_face_for_cell(north_ref.x, north_ref.y, Vector3.FORWARD)
	var ok_pull := house.push_pull_face(tracked_idx, -0.25)
	var m_pull := house.validate_manifold()

	# 2b. Pull interior North wall & interior Floor of a fresh room: corners & wall supports must stay attached.
	var int_room := BlockoutMesh.new()
	int_room.add_room(Vector3.ZERO, Vector3(6.0, 3.0, 5.0), 0.25, 0.2, 0.2, true)
	var int_wall_idx := int_room.pick_face(Vector3(3.0, 1.5, 2.0), Vector3.FORWARD)
	var ok_int_wall_pull := int_room.push_pull_face(int_wall_idx, -0.1)
	var m_int_wall_pull := int_room.validate_manifold()
	var corner_tris := int_room.build_collision_faces()
	var corner_ray_hits := _ray_hit_count(corner_tris, Vector3(-1.0, 1.5, -0.05), Vector3.RIGHT, 2.0)

	var int_floor_idx := int_room.pick_face(Vector3(3.0, 1.5, 2.5), Vector3.DOWN)
	var ok_int_floor_pull := int_room.push_pull_face(int_floor_idx, -0.1)
	var m_int_floor_pull := int_room.validate_manifold()
	var floor_tris := int_room.build_collision_faces()
	var rim_ray_hits := _ray_hit_count(floor_tris, Vector3(-1.0, -0.05, 2.5), Vector3.RIGHT, 2.0)

	var int_wall_push_room := BlockoutMesh.new()
	int_wall_push_room.add_room(Vector3.ZERO, Vector3(6.0, 3.0, 5.0), 0.25, 0.2, 0.2, true)
	var int_push_idx := int_wall_push_room.pick_face(Vector3(3.0, 1.5, 2.0), Vector3.FORWARD)
	var ok_int_wall_push := int_wall_push_room.push_pull_face(int_push_idx, 0.2)
	var m_int_wall_push := int_wall_push_room.validate_manifold()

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

	# 8. Ramp: isolated exact volume & slope heights, non-perpendicular push/pull on sloped face, then entrance ramp.
	var ramp_only := BlockoutMesh.new()
	var ok_ramp_iso := ramp_only.add_ramp(Vector3.ZERO, 1.6, 1.2, 3.6, Vector3.BACK)
	var m_ramp_iso := ramp_only.validate_manifold()
	var ramp_tris := ramp_only.build_collision_faces()
	var ramp_heights: Array[float] = [
		_ray_first_y(ramp_tris, Vector3(0.0, 5.0, 0.9)),
		_ray_first_y(ramp_tris, Vector3(0.0, 5.0, 1.8)),
		_ray_first_y(ramp_tris, Vector3(0.0, 5.0, 2.7)),
	]
	var slope_idx := ramp_only.pick_face(Vector3(0.0, 5.0, 1.8), Vector3.DOWN)
	var ok_slope_push := ramp_only.push_pull_face(slope_idx, 0.2)
	var m_slope_push := ramp_only.validate_manifold()
	var slope_idx2 := ramp_only.pick_face(Vector3(0.0, 5.0, 1.8), Vector3.DOWN)
	var ok_slope_pull := ramp_only.push_pull_face(slope_idx2, -0.1)
	var m_slope_pull := ramp_only.validate_manifold()

	# 9. Angled/rotated geometry: 30-deg door cut + 45-deg rotated touching merge + mirrored merge + self-merge.
	var rot_dir := Vector3(sin(deg_to_rad(30.0)), 0.0, cos(deg_to_rad(30.0))).normalized()
	var angled := BlockoutMesh.new()
	var rot_wall := BlockoutMesh.new()
	rot_wall.add_box(Vector3(-2.0, 0.0, -0.15), Vector3(2.0, 3.0, 0.15), BlockoutMesh.TAG_WALL)
	angled.merge_from(rot_wall, Transform3D(Basis(Vector3.UP, deg_to_rad(30.0)), Vector3.ZERO))
	var ok_angled_door := angled.cut_door(Vector3.ZERO, 1.0, 2.1, 0.8, rot_dir)
	var m_angled_door := angled.validate_manifold()
	var angled_clear := _ray_hit_count(angled.build_collision_faces(), -rot_dir * 2.0 + Vector3(0.0, 1.0, 0.0), rot_dir, 4.0)

	var rot_pair := BlockoutMesh.new()
	var unit_a := BlockoutMesh.new()
	unit_a.add_box(Vector3(0.0, 0.0, 0.0), Vector3(1.0, 1.0, 1.0))
	var unit_b := BlockoutMesh.new()
	unit_b.add_box(Vector3(1.0, 0.0, 0.0), Vector3(2.0, 1.0, 1.0))
	var xf45 := Transform3D(Basis(Vector3.UP, deg_to_rad(45.0)), Vector3.ZERO)
	rot_pair.merge_from(unit_a, xf45)
	rot_pair.merge_from(unit_b, xf45)
	var m_rot_pair := rot_pair.validate_manifold()

	var mirrored := BlockoutMesh.new()
	mirrored.merge_from(unit_a, Transform3D(Basis.from_scale(Vector3(-1.0, 1.0, 1.0)), Vector3.ZERO))
	var m_mirrored := mirrored.validate_manifold()

	var self_m := BlockoutMesh.new()
	self_m.add_box(Vector3.ZERO, Vector3(1.0, 1.0, 1.0))
	var ok_self_merge := self_m.merge_from(self_m, Transform3D(Basis.IDENTITY, Vector3(3.0, 0.0, 0.0)))
	var m_self_merge := self_m.validate_manifold()

	var ok_entry := house.cut_door(Vector3(9.0, 0.0, 5.125), 1.2, 2.2, 0.6, Vector3.BACK)
	var ok_ramp_house := house.add_ramp(Vector3(9.0, -0.2, 7.25), 1.6, 0.2, 2.0, Vector3.FORWARD)
	var m_final_house := house.validate_manifold()

	return {
		"room": {"ok": ok_room, "manifold": m_room},
		"push": {"ok": ok_push, "picked": north_idx, "manifold": m_push},
		"pull": {"ok": ok_pull, "tracked": tracked_idx, "manifold": m_pull},
		"interior_wall_pull": {"ok": ok_int_wall_pull, "manifold": m_int_wall_pull, "corner_ray_hits": corner_ray_hits},
		"interior_floor_pull": {"ok": ok_int_floor_pull, "manifold": m_int_floor_pull, "rim_ray_hits": rim_ray_hits},
		"interior_wall_push": {"ok": ok_int_wall_push, "manifold": m_int_wall_push},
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
		"ramp_slope_push": {"ok": ok_slope_push, "manifold": m_slope_push},
		"ramp_slope_pull": {"ok": ok_slope_pull, "manifold": m_slope_pull},
		"angled_door": {"ok": ok_angled_door, "manifold": m_angled_door, "clear_hits": angled_clear},
		"rotated_touch_merge": {"manifold": m_rot_pair},
		"mirrored_merge": {"manifold": m_mirrored},
		"self_merge": {"ok": ok_self_merge, "manifold": m_self_merge},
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

	# Exercise AaaBlockout.apply_bytes (the UndoRedo entry point used by plugin.gd) + _selected_face reset.
	var node := BlockoutNode.new()
	node.apply_bytes(bytes_hist[steps.size()])
	node.set_selected_face(3)
	var apply_undo_ok := node.apply_bytes(bytes_hist[1])
	var cleared_sel := node.get_selected_face() == -1
	var apply_sha_match := node.get_blockout_mesh().sha256() == sha_hist[1]
	node.apply_bytes(bytes_hist[steps.size()])
	var apply_redo_match := node.get_blockout_mesh().sha256() == sha_hist[steps.size()]
	node.free()

	return {
		"all_applied": all_applied,
		"undo_exact": undo_exact,
		"undo_mesh_exact": undo_mesh_exact,
		"redo_exact": redo_exact,
		"redo_mesh_exact": redo_mesh_exact,
		"deterministic": deterministic,
		"apply_bytes_ok": apply_undo_ok and cleared_sel and apply_sha_match and apply_redo_match,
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

	# Non-blockout child parented under a translated AaaBlockout must survive bake at its combined world transform.
	var porch := BlockoutNode.new()
	porch.name = "PorchRamp"
	porch.position = Vector3(9.0, -0.2, 7.25)
	porch.get_blockout_mesh().add_ramp(Vector3.ZERO, 1.6, 0.2, 2.0, Vector3.FORWARD)
	porch.sync_from_mesh()
	var lamp_marker := Marker3D.new()
	lamp_marker.name = "PorchLamp"
	lamp_marker.position = Vector3(1.0, 2.2, -0.25)
	porch.add_child(lamp_marker)
	scene_root.add_child(porch)

	# Instanced non-editable sub-scene containing its own AaaBlockout: must NOT be duplicated into BakedBlockout.
	var sub_root := Node3D.new()
	sub_root.name = "SubProp"
	var sub_blk := BlockoutNode.new()
	sub_blk.name = "SubBox"
	sub_blk.get_blockout_mesh().add_box(Vector3(20.0, 0.0, 0.0), Vector3(21.0, 1.0, 1.0))
	sub_blk.sync_from_mesh()
	sub_root.add_child(sub_blk)
	sub_blk.owner = sub_root
	var sub_packed := PackedScene.new()
	sub_packed.pack(sub_root)
	sub_root.free()
	var sub_tscn := work_dir.path_join("sub_prop.tscn")
	ResourceSaver.save(sub_packed, sub_tscn)
	var sub_inst := (ResourceLoader.load(sub_tscn, "", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene).instantiate()
	scene_root.add_child(sub_inst)
	sub_inst.owner = scene_root

	var res := BlockoutNode.bake_scene_blockouts(scene_root, 0.1)
	var kept_lamp := scene_root.get_node_or_null(^"PorchLamp") as Marker3D
	var lamp_preserved := kept_lamp != null and kept_lamp.position.distance_to(Vector3(10.0, 2.0, 7.0)) < 1e-4
	var sub_untouched := scene_root.get_node_or_null(^"SubProp/SubBox") != null
	# Remove sub-scene before checking the single baked mesh and packing baked_house.tscn.
	scene_root.remove_child(sub_inst)
	sub_inst.free()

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

	# Verify validate_uv2 genuinely catches overlapping UV2 charts.
	var overlap_mesh := ArrayMesh.new()
	var oarr: Array = []
	oarr.resize(Mesh.ARRAY_MAX)
	oarr[Mesh.ARRAY_VERTEX] = PackedVector3Array([
		Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0),
		Vector3(0, 0, 1), Vector3(1, 0, 1), Vector3(0, 1, 1),
	])
	oarr[Mesh.ARRAY_TEX_UV2] = PackedVector2Array([
		Vector2(0.1, 0.1), Vector2(0.5, 0.1), Vector2(0.1, 0.5),
		Vector2(0.2, 0.2), Vector2(0.6, 0.2), Vector2(0.2, 0.6),
	])
	oarr[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2, 3, 4, 5])
	overlap_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, oarr)
	overlap_mesh.lightmap_size_hint = Vector2i(64, 64)
	var overlap_check := BlockoutMesh.validate_uv2(overlap_mesh)

	# Verify baking when scene_root itself is AaaBlockout fails cleanly with zero orphan node leak.
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var root_blk := BlockoutNode.new()
	root_blk.get_blockout_mesh().add_box(Vector3.ZERO, Vector3.ONE)
	root_blk.sync_from_mesh()
	var root_bake_res := BlockoutNode.bake_scene_blockouts(root_blk, 0.1)
	root_blk.free()
	var root_bake_orphan_delta := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)) - orphans_before

	# Save to PackedScene and reload to confirm baked mesh, UV2, collision, and zero addon dependencies persist.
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
		"lamp_preserved": lamp_preserved,
		"sub_scene_untouched": sub_untouched,
		"root_bake_refused": not bool(root_bake_res.get("ok", true)),
		"root_bake_orphan_delta": root_bake_orphan_delta,
		"uv2_overlap_caught": (not bool(overlap_check["ok"])) and int(overlap_check["overlaps"]) > 0,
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

	# Warm up allocations before timing.
	for _w in 2:
		var idx_w := m.pick_face(target_ray_origin, Vector3.BACK)
		m.push_pull_face(idx_w, 0.15)
		m.build_array_mesh(false)
		var idx_w2 := m.pick_face(target_ray_origin, Vector3.BACK)
		m.push_pull_face(idx_w2, -0.15)
		m.build_array_mesh(false)

	# Keep all 50 ticks so a slow pass cannot disappear from the reported maximum.
	var pass_worst: Array[float] = []
	var pass_median: Array[float] = []
	var all_samples: Array[float] = []
	var worst_undo_ms := 0.0
	for _pass in 5:
		var samples: Array[float] = []
		var p_worst := 0.0
		var p_undo := 0.0
		for step in 10:
			var dist := 0.15 if (step % 2) == 0 else -0.15
			var idx := m.pick_face(target_ray_origin, Vector3.BACK)
			var t0 := Time.get_ticks_usec()
			var ok := m.push_pull_face(idx, dist)
			var built := m.build_array_mesh(false)
			var dt := float(Time.get_ticks_usec() - t0) / 1000.0
			var snap := m.serialize_bytes()
			var dt_undo := float(Time.get_ticks_usec() - t0) / 1000.0
			if not ok or built.get_surface_count() == 0 or snap.is_empty():
				dt = 9999.0
				dt_undo = 9999.0
			samples.append(dt)
			p_worst = maxf(p_worst, dt)
			p_undo = maxf(p_undo, dt_undo)
		all_samples.append_array(samples)
		pass_worst.append(p_worst)
		pass_median.append(_median_ms(samples))
		worst_undo_ms = maxf(worst_undo_ms, p_undo)

	var mem_after := OS.get_static_memory_usage()
	var final_manifold := m.validate_manifold()

	# Verify the incremental push/pull cache produces a bit-for-bit identical ArrayMesh to a full fresh rebuild.
	var fresh := BlockoutMesh.new()
	var fresh_ok := fresh.deserialize_bytes(m.serialize_bytes())
	var incremental_matches_fresh := fresh_ok and (
			_array_mesh_digest(m.build_array_mesh(false)) == _array_mesh_digest(fresh.build_array_mesh(false)))

	return {
		"face_count": f_count,
		"cpu_ms": pass_worst.max(),
		"median_ms": _median_ms(all_samples),
		"worst_with_snapshot_ms": worst_undo_ms,
		"pass_worst_ms": pass_worst,
		"pass_median_ms": pass_median,
		"samples_ms": all_samples,
		"memory_bytes": maxi(0, mem_after - mem_before),
		"initial_manifold": initial_manifold["manifold"] and initial_manifold["outward"],
		"final_manifold": final_manifold["manifold"] and final_manifold["outward"],
		"incremental_matches_fresh": incremental_matches_fresh,
	}


# Both the ten-tick pass and the full sample contain an even number of measurements.
func _median_ms(samples: Array[float]) -> float:
	var ordered := samples.duplicate()
	ordered.sort()
	var half := ordered.size() >> 1
	return (ordered[half - 1] + ordered[half]) * 0.5


func _check_edge_cases(_work_dir: String) -> Dictionary:
	# 1. NaN, Inf, zero, negative, sub-MIN_VOL, over-pull, out-of-range face, crafted corrupt/overflow bytes.
	var m := BlockoutMesh.new()
	m.add_box(Vector3.ZERO, Vector3(2.0, 2.0, 2.0))
	var sha0 := m.sha256()
	var refused := {
		"nan_box": not m.add_box(Vector3(NAN, 0.0, 0.0), Vector3.ONE),
		"inf_box": not m.add_box(Vector3.ZERO, Vector3(INF, 1.0, 1.0)),
		"zero_box": not m.add_box(Vector3.ZERO, Vector3(0.0, 1.0, 1.0)),
		"sub_vol_box": not m.add_box(Vector3.ZERO, Vector3(0.02, 0.02, 0.02)),
		"sub_vol_ramp": not m.add_ramp(Vector3.ZERO, 0.02, 0.02, 0.05, Vector3.BACK),
		"sub_vol_stairs": not m.add_stairs(Vector3.ZERO, 0.02, 0.04, 0.04, 2, Vector3.BACK),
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
		"overflow_normal_bytes": not m.deserialize_bytes(_craft_bad_aaab(Vector3.ONE, Vector3(1e20, 0.0, 0.0), false)),
		"extreme_coord_bytes": not m.deserialize_bytes(_craft_bad_aaab(Vector3(1e30, 0.0, 0.0), Vector3.UP, false)),
		"dup_face_idx_bytes": not m.deserialize_bytes(_craft_bad_aaab(Vector3.ONE, Vector3.UP, true)),
	}
	var untouched := m.sha256() == sha0

	# 2. Idle zero-cost + face-selection wireframe hide on deselect + debug wireframe + two independent instances.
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

	# Selecting then deselecting a face while debug_view == false must show then hide _BlockoutDebugWire.
	a.set_selected_face(0)
	var wire_node := _find_internal_wire(a)
	var sel_shows_wire := wire_node != null and wire_node.visible and wire_node.mesh != null
	a.set_selected_face(-1)
	var deselect_hides_wire := wire_node != null and (not wire_node.visible) and wire_node.mesh == null

	# Debug view on/off: builds lines on demand, still zero _process during 10 idle frames.
	a.debug_view = true
	wire_node = _find_internal_wire(a)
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

	# Export customization checks (clean -> null, child blockout -> stripped & non-blockout child kept, root -> Node3D).
	var clean_scene := Node3D.new()
	clean_scene.name = "Clean"
	var clean_ret := BlockoutNode.customize_scene_for_export(clean_scene)
	var clean_returns_null := clean_ret == null
	clean_scene.free()

	var strip_root := Node3D.new()
	var unbaked := BlockoutNode.new()
	unbaked.position = Vector3(2.0, 0.0, 0.0)
	unbaked.get_blockout_mesh().add_box(Vector3.ZERO, Vector3.ONE)
	unbaked.sync_from_mesh()
	var kept_child := Marker3D.new()
	kept_child.name = "KeepProp"
	kept_child.position = Vector3(0.5, 1.0, 0.0)
	unbaked.add_child(kept_child)
	var baked_keep := unbaked.bake_to_node("BakedKeep")
	strip_root.add_child(unbaked)
	strip_root.add_child(baked_keep)
	var strip_ret := BlockoutNode.customize_scene_for_export(strip_root)
	var keep_present := strip_root.get_node_or_null(^"BakedKeep") != null
	var child_prop := strip_root.get_node_or_null(^"KeepProp") as Marker3D
	var prop_promoted := child_prop != null and child_prop.position.distance_to(Vector3(2.5, 1.0, 0.0)) < 1e-4
	var strip_removed_blk := strip_root.find_children("*", "AaaBlockout", true, false).is_empty()
	strip_root.free()

	var root_blk := BlockoutNode.new()
	root_blk.name = "RootBlk"
	root_blk.position = Vector3(1.0, 2.0, 3.0)
	var root_child := Marker3D.new()
	root_child.name = "RootKeep"
	root_blk.add_child(root_child)
	var inner := BlockoutNode.new()
	inner.position = Vector3(3, 0, 0)
	root_blk.add_child(inner)
	inner.owner = root_blk
	var prop := Marker3D.new()
	prop.name = "KeepProp"
	prop.position = Vector3(1, 2, 0)
	inner.add_child(prop)
	prop.owner = root_blk
	var root_ret := BlockoutNode.customize_scene_for_export(root_blk)
	var nested_export := false
	var packed_export := PackedScene.new()
	if root_ret and packed_export.pack(root_ret) == OK:
		var copy := packed_export.instantiate() as Node3D
		var keep := copy.get_node_or_null(^"KeepProp") as Marker3D
		nested_export = keep != null and (copy.transform * keep.position).is_equal_approx(Vector3(5, 4, 3))
		copy.free()
	var root_replaced_ok := (root_ret != null and root_ret is Node3D and not (root_ret is AaaBlockout)
			and root_ret.name == &"RootBlk" and root_ret.get_node_or_null(^"RootKeep") != null)
	if root_ret != null:
		root_ret.free()

	var skip_addon := BlockoutNode.should_skip_export_path("res://addons/aaa_blockout/plugin.gd")
	var keep_game := not BlockoutNode.should_skip_export_path("res://slices/pool/pool.tscn")

	# Load plugin.gd and verify its static viewport opening & facing helpers on an off-grid thin wall.
	var plugin_script := ResourceLoader.load(PLUGIN_PATH) as GDScript
	var plugin_loaded := plugin_script != null and plugin_script.can_instantiate()
	var plugin_door_cuts_thin_wall := false
	var plugin_cardinal_ok := false
	if plugin_loaded:
		var thin := BlockoutMesh.new()
		thin.add_box(Vector3(0.10, 0.0, 0.0), Vector3(0.35, 3.0, 4.0), BlockoutMesh.TAG_WALL)
		var open_center: Vector3 = plugin_script.call(
				&"compute_wall_opening_center", Vector3(0.35, 1.2, 2.03), 0.0, Vector3.RIGHT, 0.25, 0.25)
		var cut_ok := thin.cut_door(open_center, 1.0, 2.1, 0.25, Vector3.RIGHT)
		var thin_hits := _ray_hit_count(thin.build_collision_faces(), Vector3(-0.5, 1.0, 2.0), Vector3.RIGHT, 1.5)
		plugin_door_cuts_thin_wall = cut_ok and thin_hits == 0 and thin.validate_manifold()["manifold"]
		var c_r: Vector3 = plugin_script.call(&"cardinal_direction", Vector3(0.8, 0.2, 0.3))
		var c_f: Vector3 = plugin_script.call(&"cardinal_direction", Vector3(0.1, 0.0, -0.9))
		plugin_cardinal_ok = c_r == Vector3.RIGHT and c_f == Vector3.FORWARD

	# Verify validate_mesh_manifold rejects a detached inverted shell hiding next to a larger valid box, while
	# accepting a valid enclosed hollow cavity (sealed room).
	var outer_box := BlockoutMesh.new()
	outer_box.add_box(Vector3.ZERO, Vector3(2.0, 2.0, 2.0))
	var detached_box := BlockoutMesh.new()
	detached_box.add_box(Vector3(5.0, 0.0, 0.0), Vector3(6.0, 1.0, 1.0))
	var arr_o := outer_box.build_array_mesh(false).surface_get_arrays(0)
	var arr_d := detached_box.build_array_mesh(false).surface_get_arrays(0)
	var comb_v := (arr_o[Mesh.ARRAY_VERTEX] as PackedVector3Array).duplicate()
	var comb_n := (arr_o[Mesh.ARRAY_NORMAL] as PackedVector3Array).duplicate()
	var comb_u := (arr_o[Mesh.ARRAY_TEX_UV] as PackedVector2Array).duplicate()
	var comb_i := (arr_o[Mesh.ARRAY_INDEX] as PackedInt32Array).duplicate()
	var base_d := comb_v.size()
	var dv: PackedVector3Array = arr_d[Mesh.ARRAY_VERTEX]
	var dn: PackedVector3Array = arr_d[Mesh.ARRAY_NORMAL]
	var du: PackedVector2Array = arr_d[Mesh.ARRAY_TEX_UV]
	var di: PackedInt32Array = arr_d[Mesh.ARRAY_INDEX]
	comb_v.append_array(dv)
	for ni in dn.size():
		comb_n.append(-dn[ni])
	comb_u.append_array(du)
	@warning_ignore("integer_division")
	var d_tris := di.size() / 3
	for ti in d_tris:
		comb_i.append(base_d + di[ti * 3])
		comb_i.append(base_d + di[ti * 3 + 2])
		comb_i.append(base_d + di[ti * 3 + 1])
	var inv_check := BlockoutMesh.validate_mesh_manifold(comb_v, comb_n, comb_u, comb_i, 12)
	var inverted_detached_rejected := bool(inv_check["closed"]) and (not bool(inv_check["outward"]))

	holder.queue_free()
	await process_frame

	return {
		"refused": refused,
		"untouched": untouched,
		"idle_processing_off": idle_processing_off,
		"idle_rebuilds": idle_rebuilds,
		"sel_shows_wire": sel_shows_wire,
		"deselect_hides_wire": deselect_hides_wire,
		"debug_wire_ok": wire_ok,
		"debug_wire_verts": wire_verts,
		"debug_idle_rebuilds": debug_idle_rebuilds,
		"debug_processing_off": debug_processing_off,
		"wire_hidden": wire_hidden,
		"two_instances_isolated": b_isolated,
		"reenter_ok": reenter_ok,
		"internal_previews": internal_previews,
		"export_clean_returns_null": clean_returns_null,
		"export_strip_modified": strip_ret == strip_root and strip_removed_blk,
		"export_kept_baked": keep_present,
		"export_promoted_child": prop_promoted,
		"export_root_replaced": root_replaced_ok,
		"export_skips_addon_path": skip_addon,
		"export_keeps_game_path": keep_game,
		"nested_export": nested_export,
		"plugin_loaded": plugin_loaded,
		"plugin_door_cuts_thin_wall": plugin_door_cuts_thin_wall,
		"plugin_cardinal_ok": plugin_cardinal_ok,
		"inverted_detached_rejected": inverted_detached_rejected,
	}


static func _find_internal_wire(node: Node) -> MeshInstance3D:
	for child in node.get_children(true):
		if child.name == &"_BlockoutDebugWire" and child is MeshInstance3D:
			return child as MeshInstance3D
	return null


static func _craft_bad_aaab(v0: Vector3, normal: Vector3, dup_idx: bool) -> PackedByteArray:
	var peer := StreamPeerBuffer.new()
	peer.big_endian = false
	peer.put_data("AAAB".to_ascii_buffer())
	peer.put_u32(1)
	peer.put_u32(1)
	var verts: Array[Vector3] = [v0, Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1)]
	peer.put_u32(4)
	for p in verts:
		peer.put_float(p.x)
		peer.put_float(p.y)
		peer.put_float(p.z)
	peer.put_u32(4)
	var faces := [[0, 1, 2], [0, 2, 3], [0, 3, 1], [1, 3, 2]]
	for fi in 4:
		peer.put_u32(0)
		peer.put_float(normal.x)
		peer.put_float(normal.y)
		peer.put_float(normal.z)
		peer.put_float(0.0)
		peer.put_u32(3)
		var f: Array = faces[fi]
		peer.put_u32(0 if dup_idx else int(f[0]))
		peer.put_u32(0 if dup_idx else int(f[1]))
		peer.put_u32(0 if dup_idx else int(f[2]))
	return peer.data_array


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


## Independent Möller–Trumbore distinct surface crossing count along segment `[origin, origin + dir * max_dist]`.
## Deduplicates hit distances within `1e-4 m` so a ray grazing a shared diagonal of a triangulated quad counts once.
static func _ray_hit_count(tris: PackedVector3Array, origin: Vector3, dir: Vector3, max_dist: float) -> int:
	var d := dir.normalized()
	var hit_ts: Array[float] = []
	@warning_ignore("integer_division")
	var n := tris.size() / 3
	for ti in n:
		var t := _ray_triangle(origin, d, tris[ti * 3], tris[ti * 3 + 1], tris[ti * 3 + 2])
		if t >= 0.0 and t <= max_dist:
			hit_ts.append(t)
	hit_ts.sort()
	var hits := 0
	var last_t := -1.0
	for hi in hit_ts.size():
		var ht := float(hit_ts[hi])
		if hits == 0 or ht - last_t > 1e-4:
			hits += 1
			last_t = ht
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


func _saved_markers(scene: Node, path: NodePath) -> bool:
	var packed := PackedScene.new()
	if packed.pack(scene) != OK:
		return false
	var copy := packed.instantiate()
	var ok := copy.get_node_or_null(path) is Marker3D
	copy.free()
	return ok


func _check_bake_persistence() -> Dictionary:
	var scene := Node3D.new()
	scene.name = "Persistence"
	root.add_child(scene)
	var source := BlockoutNode.new()
	source.name = "Room"
	source.get_blockout_mesh().add_box(Vector3.ZERO, Vector3.ONE)
	source.sync_from_mesh()
	scene.add_child(source)
	source.owner = scene
	var marker := Marker3D.new()
	marker.name = "Marker"
	source.add_child(marker)
	marker.owner = scene
	var sub := Marker3D.new()
	sub.name = "Tip"
	marker.add_child(sub)
	sub.owner = scene

	var result := {}
	var plugin := ResourceLoader.load(PLUGIN_PATH) as GDScript
	var baked := source.bake_to_node("Room")
	var path := ^"Room/Marker/Tip"
	if plugin.has_method(&"swap_bake_nodes"):
		plugin.call(&"swap_bake_nodes", scene, source, baked, scene)
		result["do"] = _saved_markers(scene, path)
		plugin.call(&"swap_bake_nodes", scene, baked, source, scene)
		result["undo"] = _saved_markers(scene, path)
		plugin.call(&"swap_bake_nodes", scene, source, baked, scene)
		result["redo"] = _saved_markers(scene, path)
		plugin.call(&"swap_bake_nodes", scene, baked, source, scene)
	baked.free()
	var inner := BlockoutNode.new()
	inner.name = "Inner"
	inner.position = Vector3(3.0, 0.0, 0.0)
	inner.get_blockout_mesh().add_box(Vector3.ZERO, Vector3.ONE)
	inner.sync_from_mesh()
	source.add_child(inner)
	inner.owner = scene
	var prop := Marker3D.new()
	prop.name = "Prop"
	inner.add_child(prop)
	prop.owner = scene
	var picked := BlockoutNode.bake_scene_blockouts(scene, 0.1, "Room")
	result["nested_target"] = not picked["ok"] and _saved_markers(scene, ^"Room/Inner/Prop")
	if not picked["ok"]:
		var all := BlockoutNode.bake_scene_blockouts(scene)
		result["nested_all"] = not all["ok"] and _saved_markers(scene, ^"Room/Inner/Prop")
		if not all["ok"]:
			inner.free()
			var flat := BlockoutNode.bake_scene_blockouts(scene)
			result["flat"] = flat["ok"] and _saved_markers(scene, ^"Marker/Tip")
	scene.free()
	return result
