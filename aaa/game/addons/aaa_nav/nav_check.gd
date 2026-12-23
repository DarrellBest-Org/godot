extends SceneTree
## Headless verification harness for `addons/aaa_nav/` (`tests/test_nav.py`, feature G15):
##
##     godot --headless --path game --script res://addons/aaa_nav/nav_check.gd
##
## Prints one JSON line "BUILD NAV {json}".

const NavTiles := preload("res://addons/aaa_nav/nav_tiles.gd")
const FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")

const ARENA_HALF := 24.0
const TILE_SIZE := 16.0
const AGENT_START := Vector3(-14.0, 0.0, 0.0)
const AGENT_GOAL := Vector3(14.0, 0.0, 0.0)
const TARGET_TOLERANCE := 0.75


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var merge_unit := _check_merge_unit()
	var arena := await _check_arena_lifecycle()
	var mid_bake := await _check_free_mid_bake()
	var determinism := await _check_determinism()
	var report := {
		"cpu_ms": maxf(
			maxf(float(arena["break_main_ms"]), float(arena["block_main_ms"])),
			float(arena["merge50_main_ms"]),
		),
		"tile_ms": maxf(
			maxf(float(arena["break_tile_ms"]), float(arena["block_tile_ms"])),
			float(arena["merge50_tile_ms"]),
		),
		"memory_bytes": int(arena["memory_bytes"]),
		"merge_unit": merge_unit,
		"arena": arena,
		"free_mid_bake": mid_bake,
		"determinism": determinism,
	}
	print("BUILD NAV " + JSON.stringify(report))
	await process_frame
	quit(0)


func _check_merge_unit() -> Dictionary:
	# 50 overlapping boxes in one cluster must merge into 1 exact union AABB.
	var one_cluster: Array[AABB] = []
	for i in 50:
		var x := -5.0 + float(i) * 0.15
		var z := -2.0 + float(i % 7) * 0.25
		one_cluster.append(AABB(Vector3(x, 0.0, z), Vector3(0.8, 1.5, 0.8)))
	var merged_one := NavTiles.merge_dirty_boxes(one_cluster, 0.0)
	var expected_one := one_cluster[0]
	for b in one_cluster:
		expected_one = expected_one.merge(b)

	# 50 boxes split into two well-separated clusters (30 + 20) must merge into exact 2 union AABBs.
	var two_clusters: Array[AABB] = []
	var exp_a := AABB(Vector3(-18.0, 0.0, -18.0), Vector3(0.9, 1.0, 0.9))
	var exp_b := AABB(Vector3(14.0, 0.0, 14.0), Vector3(0.9, 1.0, 0.9))
	for i in 30:
		var b := AABB(Vector3(-18.0 + float(i) * 0.12, 0.0, -18.0 + float(i % 5) * 0.2), Vector3(0.9, 1.0, 0.9))
		two_clusters.append(b)
		exp_a = exp_a.merge(b)
	for i in 20:
		var b := AABB(Vector3(14.0 + float(i) * 0.12, 0.0, 14.0 + float(i % 4) * 0.2), Vector3(0.9, 1.0, 0.9))
		two_clusters.append(b)
		exp_b = exp_b.merge(b)
	var merged_two := NavTiles.merge_dirty_boxes(two_clusters, 0.0)
	var two_bounds_ok := merged_two.size() == 2 and (
		(merged_two[0].is_equal_approx(exp_a) and merged_two[1].is_equal_approx(exp_b))
		or (merged_two[0].is_equal_approx(exp_b) and merged_two[1].is_equal_approx(exp_a))
	)
	return {
		"one_cluster_count": merged_one.size(),
		"one_cluster_exact": merged_one.size() == 1 and merged_one[0].is_equal_approx(expected_one),
		"two_clusters_count": merged_two.size(),
		"two_clusters_exact": two_bounds_ok,
	}


func _check_arena_lifecycle() -> Dictionary:
	var world := _make_arena(true)
	root.add_child(world)
	await process_frame

	var mem_before := OS.get_static_memory_usage()
	var tiles: NavTiles = NavTiles.new()
	tiles.name = "NavTiles"
	tiles.tile_size = TILE_SIZE
	tiles.grid_origin = Vector3(-ARENA_HALF, 0.0, -ARENA_HALF)
	tiles.vertical_min = -4.0
	tiles.vertical_max = 12.0
	world.add_child(tiles)
	var cells := tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))

	var idle_initial := (
		not tiles.is_processing()
		and not tiles.is_physics_processing()
		and tiles.is_idle()
		and tiles.debug_node_count() == 0
	)
	var watched_count := tiles.watched_fracture_count()

	var world_map := world.get_world_3d().navigation_map
	tiles.bake_all(false)
	await _wait_nav_sync(world_map, NavigationServer3D.map_get_iteration_id(world_map))

	var agent_host := Node3D.new()
	agent_host.name = "AgentHost"
	agent_host.position = AGENT_START
	var agent := NavigationAgent3D.new()
	agent.target_desired_distance = TARGET_TOLERANCE
	agent.path_desired_distance = 0.5
	agent_host.add_child(agent)
	world.add_child(agent_host)
	agent.target_position = AGENT_GOAL
	await physics_frame
	await process_frame

	var reachable_before := agent.is_target_reachable()
	var final_before := agent.get_final_position()
	var ids_initial := _snapshot_mesh_ids(tiles)
	var counts_initial := _snapshot_rebuild_counts(tiles)
	var all_tiles_baked := true
	for cell: Vector2i in cells:
		var nm := tiles.tile_mesh(cell)
		if nm == null or nm.get_polygon_count() == 0:
			all_tiles_baked = false

	# 1. Break the AaaFractureBody wall in the centre tile (1, 1); AaaNavTiles listens to `broken`.
	tiles.reset_perf_stats()
	var iter_before_break := NavigationServer3D.map_get_iteration_id(world_map)
	var wall := world.get_node(^"BreakableWall")
	var wall_spawned := int(wall.call(&"break_at", Vector3(0.0, 1.5, 0.0), 120.0))
	var break_wait_frames := await _wait_tiles_idle(tiles)
	var break_stats := tiles.stats()
	var idle_after_break := not tiles.is_processing() and tiles.is_idle()

	await _wait_nav_sync(world_map, iter_before_break)
	var reachable_after_break := agent.is_target_reachable()
	var path_after_break := agent.get_current_navigation_path()
	var final_after_break := agent.get_final_position()
	var map_path_after_break := NavigationServer3D.map_get_path(world_map, AGENT_START, AGENT_GOAL, true)
	var crossing_z := _path_crossing_z(path_after_break, 0.0)
	var changed_after_break := _changed_cells(tiles, ids_initial)
	var untouched_after_break := _untouched_same_mesh_count(tiles, ids_initial, counts_initial)

	# 2. Drop a steep rubble blocker into the hole and mark_dirty(aabb); path must disappear again.
	tiles.reset_perf_stats()
	var iter_before_block := NavigationServer3D.map_get_iteration_id(world_map)
	var blocker := _make_static_box("HoleBlocker", Vector3(2.0, 2.2, 5.6), Vector3(0.0, 1.1, 0.0))
	world.add_child(blocker)
	tiles.mark_dirty(AABB(Vector3(-1.0, 0.0, -2.8), Vector3(2.0, 2.2, 5.6)))
	var block_wait_frames := await _wait_tiles_idle(tiles)
	var block_stats := tiles.stats()
	var idle_after_block := not tiles.is_processing() and tiles.is_idle()

	await _wait_nav_sync(world_map, iter_before_block)
	var reachable_after_block := agent.is_target_reachable()
	var final_after_block := agent.get_final_position()
	var changed_after_block := _changed_cells(tiles, ids_initial)
	var untouched_after_block := _untouched_same_mesh_count(tiles, ids_initial, counts_initial)
	var center_rebuilds_after_block := tiles.tile_rebuild_count(Vector2i(1, 1))

	# 3. 50 dirty boxes in one frame merge into 2 clusters touching only tiles (0, 0) and (2, 2).
	tiles.reset_perf_stats()
	var ids_before_50 := _snapshot_mesh_ids(tiles)
	var counts_before_50 := _snapshot_rebuild_counts(tiles)
	for i in 30:
		var b := AABB(Vector3(-18.0 + float(i) * 0.12, 0.0, -18.0 + float(i % 5) * 0.2), Vector3(0.8, 1.0, 0.8))
		tiles.mark_dirty(b)
	for i in 20:
		var b := AABB(Vector3(14.0 + float(i) * 0.12, 0.0, 14.0 + float(i % 4) * 0.2), Vector3(0.8, 1.0, 0.8))
		tiles.mark_dirty(b)
	var merge50_wait_frames := await _wait_tiles_idle(tiles)
	var merge50_stats := tiles.stats()
	var idle_after_50 := not tiles.is_processing() and tiles.is_idle()
	var changed_after_50 := _changed_cells(tiles, ids_before_50)
	var untouched_after_50 := _untouched_same_mesh_count(tiles, ids_before_50, counts_before_50)

	# 4. Debug overlay and top-down orthographic camera check.
	tiles.debug_enabled = true
	tiles.set_debug_path(path_after_break, true)
	var debug_nodes_on := tiles.debug_node_count()
	var top_cam := tiles.make_top_view_camera()
	var top_cam_ok := (
		top_cam.projection == Camera3D.PROJECTION_ORTHOGONAL
		and is_equal_approx(top_cam.rotation_degrees.x, -90.0)
		and top_cam.size >= 48.0
	)
	top_cam.free()
	tiles.debug_enabled = false
	await process_frame
	var debug_nodes_off := tiles.debug_node_count()

	var mem_bytes := maxi(OS.get_static_memory_usage() - mem_before, 0)

	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	root.remove_child(world)
	world.queue_free()
	await process_frame
	await process_frame

	return {
		"tile_count": cells.size(),
		"watched_fracture_count": watched_count,
		"all_tiles_baked": all_tiles_baked,
		"idle_initial": idle_initial,
		"reachable_before": reachable_before,
		"final_x_before": final_before.x,
		"wall_spawned": wall_spawned,
		"break_wait_frames": break_wait_frames,
		"break_tile_ms": float(break_stats["max_bake_ms"]),
		"break_main_ms": float(break_stats["max_frame_ms"]),
		"idle_after_break": idle_after_break,
		"reachable_after_break": reachable_after_break,
		"final_x_after_break": final_after_break.x,
		"path_points_after_break": path_after_break.size(),
		"map_path_end_x_after_break": map_path_after_break[map_path_after_break.size() - 1].x if not map_path_after_break.is_empty() else -999.0,
		"crossing_z": crossing_z,
		"changed_after_break": changed_after_break,
		"untouched_after_break": untouched_after_break,
		"block_wait_frames": block_wait_frames,
		"block_tile_ms": float(block_stats["max_bake_ms"]),
		"block_main_ms": float(block_stats["max_frame_ms"]),
		"idle_after_block": idle_after_block,
		"reachable_after_block": reachable_after_block,
		"final_x_after_block": final_after_block.x,
		"changed_after_block": changed_after_block,
		"untouched_after_block": untouched_after_block,
		"center_rebuilds_after_block": center_rebuilds_after_block,
		"merge50_wait_frames": merge50_wait_frames,
		"merge50_raw_boxes": int(merge50_stats["last_flush_raw_boxes"]),
		"merge50_merged_boxes": int(merge50_stats["last_flush_merged_boxes"]),
		"merge50_tile_ms": float(merge50_stats["max_bake_ms"]),
		"merge50_main_ms": float(merge50_stats["max_frame_ms"]),
		"merge50_changed_cells": changed_after_50,
		"merge50_untouched": untouched_after_50,
		"idle_after_50": idle_after_50,
		"debug_nodes_on": debug_nodes_on,
		"debug_nodes_off": debug_nodes_off,
		"top_cam_ok": top_cam_ok,
		"memory_bytes": mem_bytes,
	}


func _check_free_mid_bake() -> Dictionary:
	await process_frame
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var mem_before := OS.get_static_memory_usage()
	var world := _make_arena(false)
	root.add_child(world)
	await process_frame

	var rounds := 6
	var seen_in_flight := 0
	for r in rounds:
		var tiles: NavTiles = NavTiles.new()
		tiles.tile_size = TILE_SIZE
		tiles.grid_origin = Vector3(-ARENA_HALF, 0.0, -ARENA_HALF)
		tiles.max_concurrent_bakes = 4
		tiles.frame_budget_ms = 16.0
		world.add_child(tiles)
		tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
		tiles.bake_all(true)
		await process_frame
		if tiles.in_flight_count() > 0:
			seen_in_flight += 1
		if r % 2 == 0:
			tiles.queue_free()
		else:
			world.remove_child(tiles)
			tiles.free()
		for _f in 8:
			await process_frame

	root.remove_child(world)
	world.queue_free()
	for _f in 4:
		await process_frame
	var orphans_after := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var mem_delta := maxi(OS.get_static_memory_usage() - mem_before, 0)
	return {
		"rounds": rounds,
		"seen_in_flight": seen_in_flight,
		"orphans_delta": orphans_after - orphans_before,
		"mem_delta_bytes": mem_delta,
	}


func _check_determinism() -> Dictionary:
	var hash_a := await _bake_single_tile_hash()
	var hash_b := await _bake_single_tile_hash()
	return {"hash_a": hash_a, "hash_b": hash_b, "equal": hash_a == hash_b and not hash_a.is_empty()}


func _bake_single_tile_hash() -> String:
	var world := _make_arena(false)
	root.add_child(world)
	await process_frame
	var tiles: NavTiles = NavTiles.new()
	tiles.tile_size = TILE_SIZE
	tiles.grid_origin = Vector3(-ARENA_HALF, 0.0, -ARENA_HALF)
	world.add_child(tiles)
	tiles.ensure_tile(Vector2i(1, 1))
	tiles.bake_all(false)
	var nm := tiles.tile_mesh(Vector2i(1, 1))
	var digest := _hash_navmesh(nm)
	root.remove_child(world)
	world.queue_free()
	await process_frame
	return digest


static func _hash_navmesh(nm: NavigationMesh) -> String:
	if nm == null or nm.get_polygon_count() == 0:
		return ""
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	var verts := nm.get_vertices()
	var lines: PackedStringArray = []
	for p in nm.get_polygon_count():
		var poly := nm.get_polygon(p)
		var pts: PackedStringArray = []
		for idx in poly:
			var v := verts[idx]
			pts.append("%d,%d,%d" % [roundi(v.x * 1000.0), roundi(v.y * 1000.0), roundi(v.z * 1000.0)])
		lines.append(";".join(pts))
	lines.sort()
	ctx.update("\n".join(lines).to_utf8_buffer())
	return ctx.finish().hex_encode()


func _make_arena(with_breakable_wall: bool) -> Node3D:
	var world := Node3D.new()
	world.name = "NavArena"
	world.add_child(_make_static_box("Floor", Vector3(48.0, 1.0, 48.0), Vector3(0.0, -0.5, 0.0)))
	world.add_child(_make_static_box("NorthFlank", Vector3(0.5, 3.0, 21.5), Vector3(0.0, 1.5, -13.25)))
	world.add_child(_make_static_box("SouthFlank", Vector3(0.5, 3.0, 21.5), Vector3(0.0, 1.5, 13.25)))
	if with_breakable_wall:
		var wall: Node3D = FractureBody.new()
		wall.name = "BreakableWall"
		wall.position = Vector3(0.0, 1.5, 0.0)
		wall.set(&"size", Vector3(0.5, 3.0, 5.0))
		wall.set(&"chunk_count", 16)
		wall.set(&"rng_seed", 42)
		wall.set(&"cut_relief", 0.0)
		wall.set(&"hold_radius", 0.0)
		wall.set(&"prepare_in_thread", false)
		wall.set(&"prepare_on_ready", true)
		wall.set(&"enable_dust", false)
		wall.set(&"spawn_foot_rubble", false)
		world.add_child(wall)
	return world


static func _make_static_box(node_name: String, sz: Vector3, pos: Vector3) -> StaticBody3D:
	var body := StaticBody3D.new()
	body.name = node_name
	body.position = pos
	var col := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = sz
	col.shape = box
	body.add_child(col)
	return body


func _wait_tiles_idle(tiles: NavTiles, max_frames: int = 300) -> int:
	var frames := 0
	while not tiles.is_idle() and frames < max_frames:
		await process_frame
		frames += 1
	return frames


func _wait_nav_sync(world_map: RID, prev_iter: int, max_frames: int = 60) -> void:
	# Wait at least 2 physics ticks so queued NavigationServer3D region updates and async map iterations flush.
	await physics_frame
	await physics_frame
	var waited := 2
	while NavigationServer3D.map_get_iteration_id(world_map) <= prev_iter and waited < max_frames:
		await physics_frame
		waited += 1


static func _snapshot_mesh_ids(tiles: NavTiles) -> Dictionary[Vector2i, int]:
	var out: Dictionary[Vector2i, int] = {}
	for cell: Vector2i in tiles.tile_cells():
		var nm := tiles.tile_mesh(cell)
		out[cell] = nm.get_instance_id() if nm != null else 0
	return out


static func _snapshot_rebuild_counts(tiles: NavTiles) -> Dictionary[Vector2i, int]:
	var out: Dictionary[Vector2i, int] = {}
	for cell: Vector2i in tiles.tile_cells():
		out[cell] = tiles.tile_rebuild_count(cell)
	return out


static func _changed_cells(tiles: NavTiles, before: Dictionary[Vector2i, int]) -> Array[String]:
	var out: Array[String] = []
	for cell: Vector2i in tiles.tile_cells():
		var nm := tiles.tile_mesh(cell)
		var id := nm.get_instance_id() if nm != null else 0
		if id != before.get(cell, -1):
			out.append("%d,%d" % [cell.x, cell.y])
	return out


static func _untouched_same_mesh_count(
	tiles: NavTiles, before_ids: Dictionary[Vector2i, int], before_counts: Dictionary[Vector2i, int]
) -> int:
	var count := 0
	for cell: Vector2i in tiles.tile_cells():
		var nm := tiles.tile_mesh(cell)
		var id := nm.get_instance_id() if nm != null else 0
		if id == before_ids.get(cell, -1) and tiles.tile_rebuild_count(cell) == before_counts.get(cell, -1):
			count += 1
	return count


static func _path_crossing_z(path: PackedVector3Array, x_plane: float) -> float:
	for i in range(path.size() - 1):
		var a := path[i]
		var b := path[i + 1]
		if (a.x <= x_plane and b.x >= x_plane) or (a.x >= x_plane and b.x <= x_plane):
			var dx := b.x - a.x
			var t := 0.5 if absf(dx) < 1e-6 else clampf((x_plane - a.x) / dx, 0.0, 1.0)
			return lerpf(a.z, b.z, t)
	return 999.0
