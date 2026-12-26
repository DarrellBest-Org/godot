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
	var hull_unit := _check_convex_hull_unit()
	var region_diag := await _check_open_and_wall_gone_regions()
	var arena := await _check_arena_lifecycle()
	var held := await _check_held_chunks()
	var cluttered := await _check_cluttered_world()
	var edge_cases := await _check_lifecycle_and_safety_edges()
	var mid_bake := await _check_free_mid_bake()
	var determinism := await _check_determinism()
	var report := {
		"cpu_ms": maxf(float(arena["merge50_main_ms"]), float(cluttered["main_ms"])),
		"tile_ms": maxf(float(arena["merge50_tile_ms"]), float(cluttered["tile_ms"])),
		"memory_bytes": int(arena["memory_bytes"]),
		"merge_unit": merge_unit,
		"hull_unit": hull_unit,
		"region_diag": region_diag,
		"arena": arena,
		"held_chunks": held,
		"cluttered": cluttered,
		"edge_cases": edge_cases,
		"free_mid_bake": mid_bake,
		"determinism": determinism,
	}
	print("BUILD NAV " + JSON.stringify(report))
	await process_frame
	quit(0)


func _check_merge_unit() -> Dictionary:
	var one_cluster: Array[AABB] = []
	for i in 50:
		one_cluster.append(AABB(Vector3(-5.0 + float(i) * 0.15, 0.0, -2.0 + float(i % 7) * 0.25), Vector3(0.8, 1.5, 0.8)))
	var merged_one := NavTiles.merge_dirty_boxes(one_cluster, 0.0)
	var expected_one := one_cluster[0]
	for b in one_cluster:
		expected_one = expected_one.merge(b)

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
	var two_ok := merged_two.size() == 2 and (
		(merged_two[0].is_equal_approx(exp_a) and merged_two[1].is_equal_approx(exp_b))
		or (merged_two[0].is_equal_approx(exp_b) and merged_two[1].is_equal_approx(exp_a))
	)
	return {
		"one_cluster_count": merged_one.size(),
		"one_cluster_exact": merged_one.size() == 1 and merged_one[0].is_equal_approx(expected_one),
		"two_clusters_count": merged_two.size(),
		"two_clusters_exact": two_ok,
	}


func _check_convex_hull_unit() -> Dictionary:
	# Unit cube [0,1]^3 -> 12 triangles, signed volume = 1.0 (Godot CW outward normals).
	var cube_pts := PackedVector3Array([
		Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(1, 1, 0),
		Vector3(0, 0, 1), Vector3(1, 0, 1), Vector3(0, 1, 1), Vector3(1, 1, 1),
	])
	var cube_faces := NavTiles.convex_hull_faces(cube_pts)
	# Slanted diagonal wedge (half of unit cube: y >= z) -> 8 triangles, volume = 0.5 (not AABB volume 1.0).
	var wedge_pts := PackedVector3Array([
		Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(1, 1, 0),
		Vector3(0, 1, 1), Vector3(1, 1, 1),
	])
	var wedge_faces := NavTiles.convex_hull_faces(wedge_pts)
	# Thin 6-sided wall-chunk prism (x in [-0.25, 0.25], regular-ish hexagon in YZ, area = 1.5, vol = 0.75).
	var prism_pts := PackedVector3Array([
		Vector3(-0.25, 0.0, -0.5), Vector3(-0.25, 0.0, 0.5), Vector3(-0.25, 0.5, 1.0),
		Vector3(-0.25, 1.0, 0.5), Vector3(-0.25, 1.0, -0.5), Vector3(-0.25, 0.5, -1.0),
		Vector3(0.25, 0.0, -0.5), Vector3(0.25, 0.0, 0.5), Vector3(0.25, 0.5, 1.0),
		Vector3(0.25, 1.0, 0.5), Vector3(0.25, 1.0, -0.5), Vector3(0.25, 0.5, -1.0),
	])
	var prism_faces := NavTiles.convex_hull_faces(prism_pts)
	@warning_ignore("integer_division")
	var cube_tris := cube_faces.size() / 3
	@warning_ignore("integer_division")
	var wedge_tris := wedge_faces.size() / 3
	@warning_ignore("integer_division")
	var prism_tris := prism_faces.size() / 3
	return {
		"cube_tris": cube_tris,
		"cube_volume": _signed_mesh_volume_cw(cube_faces),
		"wedge_tris": wedge_tris,
		"wedge_volume": _signed_mesh_volume_cw(wedge_faces),
		"prism_tris": prism_tris,
		"prism_volume": _signed_mesh_volume_cw(prism_faces),
	}


static func _signed_mesh_volume_cw(faces: PackedVector3Array) -> float:
	var vol6 := 0.0
	var i := 0
	while i + 2 < faces.size():
		var a := faces[i]
		var b := faces[i + 1]
		var c := faces[i + 2]
		# Godot CW outward normal is (c - a) x (b - a), so signed volume = sum(a . (c x b)) / 6.
		vol6 += a.dot(c.cross(b))
		i += 3
	return vol6 / 6.0


func _check_arena_lifecycle() -> Dictionary:
	var world := _make_arena(true, 5.0, 0.0)
	root.add_child(world)
	await process_frame

	var mem_before := OS.get_static_memory_usage()
	var tiles := _make_tiles(world)
	var cells := tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
	var idle_initial := not tiles.is_processing() and not tiles.is_physics_processing() and tiles.is_idle() and tiles.debug_node_count() == 0
	var watched_count := tiles.watched_fracture_count()

	var world_map := world.get_world_3d().navigation_map
	var init_region_iters := _snapshot_region_iters(tiles)
	tiles.bake_all(false)
	await _wait_regions_and_map_sync(world_map, init_region_iters)

	var agent_host := Node3D.new()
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

	# 1. Break wall in centre tile (1, 1); AaaNavTiles listens to `broken`.
	tiles.reset_perf_stats()
	var center_iters_before_break := _snapshot_region_iters_for(tiles, [Vector2i(1, 1)])
	var wall := world.get_node(^"BreakableWall")
	var wall_spawned := int(wall.call(&"break_at", Vector3(0.0, 1.5, 0.0), 120.0))
	var break_wait_frames := await _wait_tiles_idle(tiles)
	var break_stats := tiles.stats()
	var idle_after_break := not tiles.is_processing() and tiles.is_idle()

	await _wait_regions_and_map_sync(world_map, center_iters_before_break)
	var reachable_after_break := agent.is_target_reachable()
	var path_after_break := agent.get_current_navigation_path()
	var final_after_break := agent.get_final_position()
	var map_path_after_break := NavigationServer3D.map_get_path(world_map, AGENT_START, AGENT_GOAL, true)
	var crossing_z := _path_crossing_z(path_after_break, 0.0)
	var changed_after_break := _changed_cells(tiles, ids_initial)
	var untouched_after_break := _untouched_same_mesh_count(tiles, ids_initial, counts_initial)

	# 2. Block the hole again and mark_dirty(aabb); path disappears while untouched tiles keep their meshes.
	tiles.reset_perf_stats()
	var center_iters_before_block := _snapshot_region_iters_for(tiles, [Vector2i(1, 1)])
	world.add_child(_make_static_box("HoleBlocker", Vector3(2.0, 2.2, 5.6), Vector3(0.0, 1.1, 0.0)))
	tiles.mark_dirty(AABB(Vector3(-1.0, 0.0, -2.8), Vector3(2.0, 2.2, 5.6)))
	var block_wait_frames := await _wait_tiles_idle(tiles)
	var block_stats := tiles.stats()
	var idle_after_block := not tiles.is_processing() and tiles.is_idle()

	await _wait_regions_and_map_sync(world_map, center_iters_before_block)
	var reachable_after_block := agent.is_target_reachable()
	var final_after_block := agent.get_final_position()
	var changed_after_block := _changed_cells(tiles, ids_initial)
	var untouched_after_block := _untouched_same_mesh_count(tiles, ids_initial, counts_initial)
	var center_rebuilds_after_block := tiles.tile_rebuild_count(Vector2i(1, 1))

	# 3. 50 dirty boxes in one frame merge into 2 clusters touching only tiles (0, 0) and (2, 2); best of 3 passes.
	tiles.reset_perf_stats()
	var ids_before_50 := _snapshot_mesh_ids(tiles)
	var counts_before_50 := _snapshot_rebuild_counts(tiles)
	for i in 30:
		tiles.mark_dirty(AABB(Vector3(-18.0 + float(i) * 0.12, 0.0, -18.0 + float(i % 5) * 0.2), Vector3(0.8, 1.0, 0.8)))
	for i in 20:
		tiles.mark_dirty(AABB(Vector3(14.0 + float(i) * 0.12, 0.0, 14.0 + float(i % 4) * 0.2), Vector3(0.8, 1.0, 0.8)))
	var merge50_wait_frames := await _wait_tiles_idle(tiles)
	var merge50_stats := tiles.stats()
	var idle_after_50 := not tiles.is_processing() and tiles.is_idle()
	var changed_after_50 := _changed_cells(tiles, ids_before_50)
	var untouched_after_50 := _untouched_same_mesh_count(tiles, ids_before_50, counts_before_50)
	var merge50_best_tile_ms := float(merge50_stats["max_bake_ms"])
	var merge50_best_main_ms := float(merge50_stats["max_frame_ms"])
	for _pass in 2:
		tiles.reset_perf_stats()
		for i in 30:
			tiles.mark_dirty(AABB(Vector3(-18.0 + float(i) * 0.12, 0.0, -18.0 + float(i % 5) * 0.2), Vector3(0.8, 1.0, 0.8)))
		for i in 20:
			tiles.mark_dirty(AABB(Vector3(14.0 + float(i) * 0.12, 0.0, 14.0 + float(i % 4) * 0.2), Vector3(0.8, 1.0, 0.8)))
		await _wait_tiles_idle(tiles)
		var pass_st := tiles.stats()
		merge50_best_tile_ms = minf(merge50_best_tile_ms, float(pass_st["max_bake_ms"]))
		merge50_best_main_ms = minf(merge50_best_main_ms, float(pass_st["max_frame_ms"]))

	# 4. Debug overlay + orthographic top-view camera.
	tiles.debug_enabled = true
	tiles.set_debug_path(path_after_break, true)
	var debug_nodes_on := tiles.debug_node_count()
	var top_cam := tiles.make_top_view_camera()
	var top_cam_ok := top_cam.projection == Camera3D.PROJECTION_ORTHOGONAL and is_equal_approx(top_cam.rotation_degrees.x, -90.0) and top_cam.size >= 48.0
	top_cam.free()
	tiles.debug_enabled = false
	await process_frame
	var debug_nodes_off := tiles.debug_node_count()

	var mem_bytes := maxi(OS.get_static_memory_usage() - mem_before, 0)
	await _cleanup_world(world)
	return {
		"tile_count": cells.size(), "watched_fracture_count": watched_count, "all_tiles_baked": all_tiles_baked,
		"idle_initial": idle_initial, "reachable_before": reachable_before, "final_x_before": final_before.x,
		"wall_spawned": wall_spawned, "break_wait_frames": break_wait_frames,
		"break_tile_ms": float(break_stats["max_bake_ms"]), "break_main_ms": float(break_stats["max_frame_ms"]),
		"idle_after_break": idle_after_break, "reachable_after_break": reachable_after_break,
		"final_x_after_break": final_after_break.x, "path_points_after_break": path_after_break.size(),
		"map_path_end_x_after_break": map_path_after_break[map_path_after_break.size() - 1].x if not map_path_after_break.is_empty() else -999.0,
		"crossing_z": crossing_z, "changed_after_break": changed_after_break, "untouched_after_break": untouched_after_break,
		"block_wait_frames": block_wait_frames, "block_tile_ms": float(block_stats["max_bake_ms"]),
		"block_main_ms": float(block_stats["max_frame_ms"]), "idle_after_block": idle_after_block,
		"reachable_after_block": reachable_after_block, "final_x_after_block": final_after_block.x,
		"changed_after_block": changed_after_block, "untouched_after_block": untouched_after_block,
		"center_rebuilds_after_block": center_rebuilds_after_block, "merge50_wait_frames": merge50_wait_frames,
		"merge50_raw_boxes": int(merge50_stats["last_flush_raw_boxes"]),
		"merge50_merged_boxes": int(merge50_stats["last_flush_merged_boxes"]),
		"merge50_tile_ms": merge50_best_tile_ms, "merge50_main_ms": merge50_best_main_ms,
		"merge50_changed_cells": changed_after_50, "merge50_untouched": untouched_after_50,
		"idle_after_50": idle_after_50, "debug_nodes_on": debug_nodes_on, "debug_nodes_off": debug_nodes_off,
		"top_cam_ok": top_cam_ok, "memory_bytes": mem_bytes,
	}


## Bakes the same 48 m x 48 m arena without any wall and with the wall broken away, printing all regions,
## their polygon counts/extents, and their inter-region edge connections.
func _check_open_and_wall_gone_regions() -> Dictionary:
	var no_wall := await _diagnose_arena_regions("no_wall", false, false, 12.0)
	var wall_gone := await _diagnose_arena_regions("wall_gone", true, true, 12.0)
	return {"no_wall": no_wall, "wall_gone": wall_gone}


func _diagnose_arena_regions(label: String, with_flanks: bool, with_breakable_wall: bool, wall_width: float) -> Dictionary:
	var world := _make_arena(with_breakable_wall, wall_width, 0.0, with_flanks)
	root.add_child(world)
	await process_frame
	var tiles := _make_tiles(world)
	tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
	var world_map := world.get_world_3d().navigation_map
	var init_iters := _snapshot_region_iters(tiles)
	tiles.bake_all(false)
	await _wait_regions_and_map_sync(world_map, init_iters)
	if with_breakable_wall:
		var center_iters := _snapshot_region_iters_for(tiles, [Vector2i(1, 1)])
		var wall := world.get_node(^"BreakableWall")
		wall.call(&"break_at", Vector3(0.0, 1.0, 0.0), 120.0)
		await _wait_tiles_idle(tiles)
		await _wait_regions_and_map_sync(world_map, center_iters)
	var reg_info := _inspect_regions(tiles, world_map)
	var path := NavigationServer3D.map_get_path(world_map, AGENT_START, AGENT_GOAL, true)
	var flank_path := NavigationServer3D.map_get_path(world_map, Vector3(-4.0, 0.0, 4.8), Vector3(4.0, 0.0, 4.8), true)
	var out := {
		"label": label,
		"path_end_x": path[path.size() - 1].x if not path.is_empty() else -999.0,
		"path_points": path.size(),
		"flank_end_x": flank_path[flank_path.size() - 1].x if not flank_path.is_empty() else -999.0,
		"map_edge_connections": NavigationServer3D.get_process_info(NavigationServer3D.INFO_EDGE_CONNECTION_COUNT),
		"map_edge_free": NavigationServer3D.get_process_info(NavigationServer3D.INFO_EDGE_FREE_COUNT),
		"map_polygons": NavigationServer3D.get_process_info(NavigationServer3D.INFO_POLYGON_COUNT),
		"all_same_map": bool(reg_info["all_same_map"]),
		"all_edge_connections": bool(reg_info["all_edge_connections"]),
		"all_non_empty": bool(reg_info["all_non_empty"]),
		"center": reg_info["center"],
		"regions": reg_info["regions"],
	}
	print("BUILD NAV_REGIONS " + label + " " + JSON.stringify(out))
	await _cleanup_world(world)
	return out


## Tests partial fracture (`hold_radius > 0`): hole opens while frozen held RigidBody3D flanks still block pathing.
## Impact at doorway height y=1.0 m with hold_radius=3.2 m and impact clustering guarantees physical opening > 1.75 m
## (2 * 0.50 m agent radius + 2 * 0.25 m voxel rounding + 0.25 m corridor) while leaving solid ~2.8 m held flanks.
func _check_held_chunks() -> Dictionary:
	var world := _make_arena(true, 12.0, 3.2)
	root.add_child(world)
	await process_frame
	var tiles := _make_tiles(world)
	tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
	var world_map := world.get_world_3d().navigation_map
	var init_iters := _snapshot_region_iters(tiles)
	tiles.bake_all(false)
	await _wait_regions_and_map_sync(world_map, init_iters)

	var center_reg := tiles.tile_region(Vector2i(1, 1))
	var center_iter_before := NavigationServer3D.region_get_iteration_id(center_reg.get_rid()) if center_reg != null else 0
	var map_iter_before := NavigationServer3D.map_get_iteration_id(world_map)
	var center_iters := _snapshot_region_iters_for(tiles, [Vector2i(1, 1)])
	var wall := world.get_node(^"BreakableWall")
	wall.call(&"break_at", Vector3(0.0, 1.0, 0.0), 120.0)
	var held_count := int(wall.call(&"held_count"))
	var hole_bounds := _measure_held_hole_width(wall, 1.75)
	await _wait_tiles_idle(tiles)
	await _wait_regions_and_map_sync(world_map, center_iters)
	var center_iter_after := NavigationServer3D.region_get_iteration_id(center_reg.get_rid()) if center_reg != null else 0
	var map_iter_after := NavigationServer3D.map_get_iteration_id(world_map)

	var reg_info := _inspect_regions(tiles, world_map)
	var hole_path := NavigationServer3D.map_get_path(world_map, AGENT_START, AGENT_GOAL, true)
	var flank_path := NavigationServer3D.map_get_path(world_map, Vector3(-4.0, 0.0, 4.8), Vector3(4.0, 0.0, 4.8), true)
	var hole_end_x: float = hole_path[hole_path.size() - 1].x if not hole_path.is_empty() else -999.0
	var flank_end_x: float = flank_path[flank_path.size() - 1].x if not flank_path.is_empty() else -999.0
	var hole_crossing_z := _path_crossing_z(hole_path, 0.0)
	var flank_crossing_z := _path_crossing_z(flank_path, 0.0)
	var parsed_bodies := int(tiles.stats()["last_parsed_bodies"])
	var center_rebuilds := tiles.tile_rebuild_count(Vector2i(1, 1))
	var out := {
		"held_count": held_count,
		"parsed_bodies": parsed_bodies,
		"center_rebuilds": center_rebuilds,
		"center_iter_before": center_iter_before,
		"center_iter_after": center_iter_after,
		"map_iter_before": map_iter_before,
		"map_iter_after": map_iter_after,
		"held_max_z_neg": float(hole_bounds["max_z_neg"]),
		"held_min_z_pos": float(hole_bounds["min_z_pos"]),
		"physical_hole_width_m": float(hole_bounds["width_m"]),
		"hole_end_x": hole_end_x,
		"hole_crossing_z": hole_crossing_z,
		"flank_end_x": flank_end_x,
		"flank_crossing_z": flank_crossing_z,
		"center_region": reg_info["center"],
	}
	print("BUILD NAV_REGIONS held_chunks " + JSON.stringify({"summary": out, "regions": reg_info["regions"]}))
	await _cleanup_world(world)
	return out


## Measures the exact physical Z opening between held chunks at agent height (`y <= max_y`).
static func _measure_held_hole_width(wall: Node, max_y: float) -> Dictionary:
	var max_z_neg := -6.0
	var min_z_pos := 6.0
	var chunks: Variant = wall.call(&"live_chunks")
	if chunks is Array:
		for body_v: Variant in (chunks as Array):
			if not (body_v is RigidBody3D):
				continue
			var body := body_v as RigidBody3D
			if not body.freeze:
				continue
			var com_z := body.global_position.z
			var hull_v: Variant = body.get_meta(&"aaa_hull", PackedVector3Array())
			if not (hull_v is PackedVector3Array):
				continue
			var xf := body.global_transform
			for p: Vector3 in (hull_v as PackedVector3Array):
				var wp := xf * p
				if wp.y > max_y:
					continue
				if com_z < 0.0:
					max_z_neg = maxf(max_z_neg, wp.z)
				else:
					min_z_pos = minf(min_z_pos, wp.z)
	return {"max_z_neg": max_z_neg, "min_z_pos": min_z_pos, "width_m": min_z_pos - max_z_neg}


## Tests O(colliders in tile) spatial query: 400 static bodies in outer tiles must not be parsed when centre tile rebuilds.
func _check_cluttered_world() -> Dictionary:
	var world := _make_arena(false, 5.0, 0.0)
	var clutter_count := 0
	for ix in 20:
		for iz in 20:
			var px := -22.5 + float(ix) * 2.35
			var pz := -22.5 + float(iz) * 2.35
			if absf(px) <= 10.5 and absf(pz) <= 10.5:
				# Shift clutter out of centre tile (1, 1) and its 1 m border so all 400 stay outside it.
				px = -21.0 + float(ix % 4) * 2.2 if px < 0.0 else 13.0 + float(ix % 4) * 2.2
			world.add_child(_make_static_box("Crate_%d" % clutter_count, Vector3(0.6, 1.2, 0.6), Vector3(px, 0.6, pz)))
			clutter_count += 1
	root.add_child(world)
	await process_frame
	var tiles := _make_tiles(world)
	tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
	tiles.bake_all(false)
	await physics_frame

	var best_tile_ms := INF
	var best_main_ms := INF
	var parsed_bodies := 0
	for _pass in 5:
		tiles.reset_perf_stats()
		tiles.mark_dirty(AABB(Vector3(-1.0, 0.0, -1.0), Vector3(2.0, 2.0, 2.0)))
		await _wait_tiles_idle(tiles)
		var st := tiles.stats()
		parsed_bodies = int(st["last_parsed_bodies"])
		best_tile_ms = minf(best_tile_ms, float(st["max_bake_ms"]))
		best_main_ms = minf(best_main_ms, float(st["max_frame_ms"]))
	await _cleanup_world(world)
	return {
		"world_static_bodies": clutter_count + 3,
		"parsed_bodies": parsed_bodies,
		"tile_ms": best_tile_ms,
		"main_ms": best_main_ms,
	}


## Regression checks for review Faults 1, 2, 4, 5, 6, and `ensure_tile` fracture auto-watch.
func _check_lifecycle_and_safety_edges() -> Dictionary:
	var world := _make_arena(true, 5.0, 0.0)
	root.add_child(world)
	await process_frame

	# Fault 5: non-finite and oversized bounds rejected without hanging or allocating.
	var tiles := _make_tiles(world)
	var nan_cells := tiles.setup_grid(AABB(Vector3(NAN, 0.0, 0.0), Vector3(16.0, 4.0, 16.0)))
	var inf_cells := tiles.setup_grid(AABB(Vector3(-INF, 0.0, 0.0), Vector3(16.0, 4.0, 16.0)))
	var huge_cells := tiles.setup_grid(AABB(Vector3(-1e7, 0.0, -1e7), Vector3(2e7, 10.0, 2e7)))

	# Fault 6a + Fault 1 (`ensure_tile` auto-watch): setup_grid with debug_enabled=true builds once; no busy-spin.
	tiles.debug_enabled = true
	tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
	var debug_with_preenabled := tiles.debug_node_count()
	tiles.debug_enabled = false
	tiles.max_concurrent_bakes = 1
	tiles.bake_all(true)
	await _wait_in_flight(tiles)
	var busy_spin_in_flight := tiles.in_flight_count()
	var busy_spin_queued := int(tiles.stats()["queued_tiles"])
	var busy_spin_processing := tiles.is_processing()

	# Fault 1: exit + re-enter tree mid-bake must clear in_flight_gen (no tile wedge on mid-bake tile (0,0))
	# and re-attach fracture watchers on `_enter_tree()`.
	world.remove_child(tiles)
	world.add_child(tiles)
	for _f in 6:
		await process_frame
	var watched_after_reenter := tiles.watched_fracture_count()
	var before_tile0 := tiles.tile_rebuild_count(Vector2i(0, 0))
	tiles.mark_dirty(AABB(Vector3(-16.0, 0.0, -16.0), Vector3(1.0, 1.0, 1.0)))
	var wall := world.get_node(^"BreakableWall")
	wall.call(&"break_at", Vector3(0.0, 1.5, 0.0), 120.0)
	await _wait_tiles_idle(tiles)
	var tile0_unwedged := tiles.tile_rebuild_count(Vector2i(0, 0)) == before_tile0 + 1
	var center_rebuilt_after_reenter := tiles.tile_rebuild_count(Vector2i(1, 1)) >= 1 and not tiles.is_processing()

	# Fault 2: bake_all(false) while async bakes are in flight must not be overwritten by stale async results.
	tiles.max_concurrent_bakes = 4
	tiles.frame_budget_ms = 16.0
	tiles.bake_all(true)
	await _wait_in_flight(tiles)
	var had_in_flight_before_sync := tiles.in_flight_count() > 0 or int(tiles.stats()["queued_tiles"]) > 0
	tiles.bake_all(false)
	tiles.frame_budget_ms = 0.35
	var ids_after_sync := _snapshot_mesh_ids(tiles)
	var counts_after_sync := _snapshot_rebuild_counts(tiles)
	for _f in 12:
		await process_frame
	var stale_overwrites := _changed_cells(tiles, ids_after_sync).size()
	var sync_counts_kept := _untouched_same_mesh_count(tiles, ids_after_sync, counts_after_sync)
	var sync_idle_ok := tiles.is_idle() and not tiles.is_processing()

	# Fault 5 (mark_dirty): NAN/INF ignored; huge finite AABB clamps to existing 9 tiles cleanly.
	tiles.mark_dirty(AABB(Vector3(NAN, 0.0, 0.0), Vector3(1.0, 1.0, 1.0)))
	tiles.mark_dirty(AABB(Vector3(INF, 0.0, 0.0), Vector3(1.0, 1.0, 1.0)))
	var invalid_dirty_ignored := tiles.is_idle()
	tiles.reset_perf_stats()
	tiles.mark_dirty(AABB(Vector3(-1e6, 0.0, -1e6), Vector3(2e6, 10.0, 2e6)))
	await _wait_in_flight(tiles)
	var huge_flush_ms := float(tiles.stats()["max_frame_ms"])
	var huge_tile_count := tiles.tile_cells().size()
	await _wait_tiles_idle(tiles)

	# Fault 4: freeing an in-flight tile's NavigationRegion3D must still drain remaining queue and emit queue_drained.
	var drained: Array[int] = [0]
	tiles.queue_drained.connect(func() -> void: drained[0] += 1)
	tiles.max_concurrent_bakes = 1
	var c0 := Vector2i(0, 0)
	var c1 := Vector2i(1, 1)
	var c2 := Vector2i(2, 2)
	var before_c1 := tiles.tile_rebuild_count(c1)
	var before_c2 := tiles.tile_rebuild_count(c2)
	tiles.mark_dirty(AABB(Vector3(-16.0, 0.0, -16.0), Vector3(1.0, 1.0, 1.0)))
	tiles.mark_dirty(AABB(Vector3(0.0, 0.0, 0.0), Vector3(1.0, 1.0, 1.0)))
	tiles.mark_dirty(AABB(Vector3(16.0, 0.0, 16.0), Vector3(1.0, 1.0, 1.0)))
	await _wait_in_flight(tiles)
	var reg0 := tiles.tile_region(c0)
	if reg0 != null:
		tiles.remove_child(reg0)
		reg0.free()
	await _wait_tiles_idle(tiles)
	var region_freed_ok: bool = (
		drained[0] == 1
		and tiles.tile_region(c0) == null
		and tiles.tile_rebuild_count(c1) == before_c1 + 1
		and tiles.tile_rebuild_count(c2) == before_c2 + 1
		and tiles.is_idle()
		and not tiles.is_processing()
	)

	await _cleanup_world(world)
	return {
		"nan_rejected": nan_cells.is_empty(),
		"inf_rejected": inf_cells.is_empty(),
		"huge_rejected": huge_cells.is_empty(),
		"debug_with_preenabled": debug_with_preenabled,
		"busy_spin_in_flight": busy_spin_in_flight,
		"busy_spin_queued": busy_spin_queued,
		"busy_spin_processing": busy_spin_processing,
		"watched_after_reenter": watched_after_reenter,
		"tile0_unwedged": tile0_unwedged,
		"center_rebuilt_after_reenter": center_rebuilt_after_reenter,
		"had_in_flight_before_sync": had_in_flight_before_sync,
		"stale_overwrites": stale_overwrites,
		"sync_counts_kept": sync_counts_kept,
		"sync_idle_ok": sync_idle_ok,
		"invalid_dirty_ignored": invalid_dirty_ignored,
		"huge_flush_ms": huge_flush_ms,
		"huge_tile_count": huge_tile_count,
		"region_freed_ok": region_freed_ok,
	}


func _check_free_mid_bake() -> Dictionary:
	await process_frame
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	var mem_before := OS.get_static_memory_usage()
	var world := _make_arena(false, 5.0, 0.0)
	root.add_child(world)
	await process_frame

	var rounds := 6
	var seen_in_flight := 0
	for r in rounds:
		var tiles := _make_tiles(world)
		tiles.max_concurrent_bakes = 4
		tiles.frame_budget_ms = 16.0
		tiles.setup_grid(AABB(Vector3(-ARENA_HALF, -1.0, -ARENA_HALF), Vector3(48.0, 6.0, 48.0)))
		tiles.bake_all(true)
		await _wait_in_flight(tiles)
		if tiles.in_flight_count() > 0:
			seen_in_flight += 1
		if r % 2 == 0:
			tiles.queue_free()
		else:
			world.remove_child(tiles)
			tiles.free()
		for _f in 8:
			await process_frame

	await _cleanup_world(world)
	for _f in 2:
		await process_frame
	return {
		"rounds": rounds,
		"seen_in_flight": seen_in_flight,
		"orphans_delta": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)) - orphans_before,
		"mem_delta_bytes": maxi(OS.get_static_memory_usage() - mem_before, 0),
	}


func _check_determinism() -> Dictionary:
	var hash_a := await _bake_single_tile_hash()
	var hash_b := await _bake_single_tile_hash()
	return {"hash_a": hash_a, "hash_b": hash_b, "equal": hash_a == hash_b and not hash_a.is_empty()}


func _bake_single_tile_hash() -> String:
	var world := _make_arena(false, 5.0, 0.0)
	root.add_child(world)
	await process_frame
	var tiles := _make_tiles(world)
	tiles.ensure_tile(Vector2i(1, 1))
	tiles.bake_all(false)
	var digest := _hash_navmesh(tiles.tile_mesh(Vector2i(1, 1)))
	await _cleanup_world(world)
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


func _make_tiles(world: Node3D) -> NavTiles:
	var tiles: NavTiles = NavTiles.new()
	tiles.name = "NavTiles"
	tiles.tile_size = TILE_SIZE
	tiles.grid_origin = Vector3(-ARENA_HALF, 0.0, -ARENA_HALF)
	tiles.vertical_min = -4.0
	tiles.vertical_max = 12.0
	world.add_child(tiles)
	return tiles


func _make_arena(with_breakable_wall: bool, wall_width: float, hold_radius_m: float, with_flanks: bool = true) -> Node3D:
	var world := Node3D.new()
	world.name = "NavArena"
	world.add_child(_make_static_box("Floor", Vector3(48.0, 1.0, 48.0), Vector3(0.0, -0.5, 0.0)))
	if with_flanks:
		var half_w := wall_width * 0.5
		var flank_len := ARENA_HALF - half_w
		world.add_child(_make_static_box("NorthFlank", Vector3(0.5, 3.0, flank_len), Vector3(0.0, 1.5, -(half_w + flank_len * 0.5))))
		world.add_child(_make_static_box("SouthFlank", Vector3(0.5, 3.0, flank_len), Vector3(0.0, 1.5, half_w + flank_len * 0.5)))
	if with_breakable_wall:
		var wall: Node3D = FractureBody.new()
		wall.name = "BreakableWall"
		wall.position = Vector3(0.0, 1.5, 0.0)
		wall.set(&"size", Vector3(0.5, 3.0, wall_width))
		wall.set(&"chunk_count", 48 if hold_radius_m > 0.0 else 16)
		wall.set(&"rng_seed", 42)
		wall.set(&"cut_relief", 0.0)
		wall.set(&"hold_radius", hold_radius_m)
		if hold_radius_m > 0.0:
			wall.set(&"cluster_point", Vector3(0.0, -0.5, 0.0))
			wall.set(&"cluster_radius", hold_radius_m)
			wall.set(&"cluster_share", 0.6)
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


func _cleanup_world(world: Node3D) -> void:
	var world_map: RID = world.get_world_3d().navigation_map if world.is_inside_tree() else RID()
	FractureBody.clear_live_bodies()
	FractureBody.clear_settled_bodies()
	if world.get_parent() == root:
		root.remove_child(world)
	world.queue_free()
	await process_frame
	if world_map.is_valid():
		await _wait_map_quiet(world_map)
	else:
		await physics_frame
		await process_frame


func _wait_tiles_idle(tiles: NavTiles, max_frames: int = 300) -> int:
	var frames := 0
	while not tiles.is_idle() and frames < max_frames:
		await process_frame
		frames += 1
	return frames


func _wait_in_flight(tiles: NavTiles, max_frames: int = 16) -> int:
	var frames := 0
	while tiles.in_flight_count() == 0 and not tiles.is_idle() and frames < max_frames:
		await process_frame
		frames += 1
	return frames


static func _snapshot_region_iters(tiles: NavTiles) -> Dictionary[RID, int]:
	return _snapshot_region_iters_for(tiles, tiles.tile_cells())


static func _snapshot_region_iters_for(tiles: NavTiles, cells: Array[Vector2i]) -> Dictionary[RID, int]:
	var out: Dictionary[RID, int] = {}
	for cell: Vector2i in cells:
		var reg := tiles.tile_region(cell)
		if reg != null:
			var rid := reg.get_rid()
			out[rid] = NavigationServer3D.region_get_iteration_id(rid)
	return out


## Waits for Godot's two-stage async navigation pipeline: first every updated region publishes a newer
## `region_get_iteration_id`, then `world_map` publishes a newer `map_get_iteration_id` and settles quiet.
func _wait_regions_and_map_sync(world_map: RID, prev_region_iters: Dictionary[RID, int], max_frames: int = 120) -> int:
	var waited := 0
	var map_iter_before_flip := NavigationServer3D.map_get_iteration_id(world_map)
	while waited < max_frames:
		var all_updated := true
		for rid: RID in prev_region_iters.keys():
			if NavigationServer3D.region_get_iteration_id(rid) <= prev_region_iters[rid]:
				all_updated = false
				break
		if all_updated:
			break
		map_iter_before_flip = NavigationServer3D.map_get_iteration_id(world_map)
		await physics_frame
		waited += 1
	if waited > 0:
		while NavigationServer3D.map_get_iteration_id(world_map) <= map_iter_before_flip and waited < max_frames:
			await physics_frame
			waited += 1
	waited += await _wait_map_quiet(world_map, maxi(max_frames - waited, 4))
	return waited


func _wait_map_quiet(world_map: RID, max_frames: int = 60) -> int:
	await physics_frame
	await physics_frame
	var waited := 2
	var last_iter := NavigationServer3D.map_get_iteration_id(world_map)
	var quiet := 0
	while quiet < 2 and waited < max_frames:
		await physics_frame
		waited += 1
		var cur_iter := NavigationServer3D.map_get_iteration_id(world_map)
		if cur_iter == last_iter:
			quiet += 1
		else:
			last_iter = cur_iter
			quiet = 0
	return waited


static func _inspect_regions(tiles: NavTiles, world_map: RID) -> Dictionary:
	var regions: Array[Dictionary] = []
	var center: Dictionary = {}
	var all_same_map := true
	var all_edge_connections := true
	var all_non_empty := true
	for cell: Vector2i in tiles.tile_cells():
		var reg := tiles.tile_region(cell)
		var nm := tiles.tile_mesh(cell)
		var rid: RID = reg.get_rid() if reg != null else RID()
		var same_map := rid.is_valid() and NavigationServer3D.region_get_map(rid) == world_map
		var edge_on := rid.is_valid() and NavigationServer3D.region_get_use_edge_connections(rid)
		var poly_count := nm.get_polygon_count() if nm != null else 0
		var min_x := INF
		var max_x := -INF
		var min_z := INF
		var max_z := -INF
		if nm != null:
			for v: Vector3 in nm.get_vertices():
				min_x = minf(min_x, v.x)
				max_x = maxf(max_x, v.x)
				min_z = minf(min_z, v.z)
				max_z = maxf(max_z, v.z)
		var conn_count := NavigationServer3D.region_get_connections_count(rid) if rid.is_valid() else 0
		var conns: Array[Array] = []
		for ci in conn_count:
			var s := NavigationServer3D.region_get_connection_pathway_start(rid, ci)
			var e := NavigationServer3D.region_get_connection_pathway_end(rid, ci)
			conns.append([
				[snappedf(s.x, 0.01), snappedf(s.z, 0.01)],
				[snappedf(e.x, 0.01), snappedf(e.z, 0.01)],
			])
		var info := {
			"cell": "%d,%d" % [cell.x, cell.y],
			"same_map": same_map,
			"use_edge_connections": edge_on,
			"rebuild_count": tiles.tile_rebuild_count(cell),
			"region_iter": NavigationServer3D.region_get_iteration_id(rid) if rid.is_valid() else 0,
			"polys": poly_count,
			"min_x": snappedf(min_x, 0.01) if is_finite(min_x) else -999.0,
			"max_x": snappedf(max_x, 0.01) if is_finite(max_x) else -999.0,
			"min_z": snappedf(min_z, 0.01) if is_finite(min_z) else -999.0,
			"max_z": snappedf(max_z, 0.01) if is_finite(max_z) else -999.0,
			"connections_count": conn_count,
			"connections": conns,
		}
		regions.append(info)
		if cell == Vector2i(1, 1):
			center = info
		if not same_map:
			all_same_map = false
		if not edge_on:
			all_edge_connections = false
		if poly_count == 0:
			all_non_empty = false
	return {
		"regions": regions,
		"center": center,
		"all_same_map": all_same_map,
		"all_edge_connections": all_edge_connections,
		"all_non_empty": all_non_empty,
	}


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
