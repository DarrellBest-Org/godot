extends SceneTree
## Headless verification and performance benchmark for `addons/aaa_terrain`:
## checks bilinear height & normal math, clipmap seam crack elimination & grid snapping, 16-bit PNG & EXR import,
## all 6 rectangle edit ops + undo, localized `HeightMapShape3D` collision (< 1 mm accuracy & hole pass-through),
## 40 m/s straight drive over 4 x 4 km (tile budget, CPU ms/frame, MB memory), and the example scene.
##
##     godot --headless --path game --script res://addons/aaa_terrain/terrain_check.gd -- <tmp_dir>

const Terrain := preload("res://addons/aaa_terrain/terrain.gd")
const Clipmap := preload("res://addons/aaa_terrain/terrain_clipmap.gd")
const Demo := preload("res://slices/terrain/terrain_demo.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var tmp_dir := args[0] if args.size() > 0 else OS.get_user_data_dir()
	var orphans_before := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))

	var report := {
		"bilinear": _check_bilinear(),
		"clipmap": _check_clipmap(),
		"import": _check_import(tmp_dir),
		"edits": _check_edits(),
		"collision": await _check_collision(),
		"drive_40ms": _check_drive_40ms(),
		"example_scene": await _check_example_scene(),
	}
	await process_frame
	var orphans_after := int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	report["orphans_added"] = orphans_after - orphans_before
	print("BUILD TERRAIN " + JSON.stringify(report))
	quit(0)


func _check_bilinear() -> Dictionary:
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.grid_size = Vector2i(2, 2)
	t.tile_cells = 16
	t.cell_size = 1.0
	root.add_child(t)
	# Specific 2x2 cell at (3,5)-(4,6) with non-zero twist + tilted plane elsewhere.
	t.set_generator(func(x: float, z: float) -> float:
		var ix := roundi(x)
		var iz := roundi(z)
		if ix == 3 and iz == 5: return 1.0
		if ix == 4 and iz == 5: return 3.0
		if ix == 3 and iz == 6: return 5.0
		if ix == 4 and iz == 6: return 9.0
		return 0.3 * x - 0.5 * z + 2.0
	)
	t.step(Vector3(16.0, 20.0, 16.0), 0.0)
	for _i in 4:
		t.step(Vector3(16.0, 20.0, 16.0), 0.016)
	var n_mid := t.normal_at(3.5, 5.5)
	var n_sub := t.normal_at(3.25, 5.75)
	var n_plane := t.normal_at(16.25, 10.75)
	var out := {
		"grid_3_5": t.height_at(3.0, 5.0),
		"grid_4_5": t.height_at(4.0, 5.0),
		"grid_3_6": t.height_at(3.0, 6.0),
		"grid_4_6": t.height_at(4.0, 6.0),
		"sub_325_575": t.height_at(3.25, 5.75),
		"sub_350_550": t.height_at(3.5, 5.5),
		"normal_mid": [n_mid.x, n_mid.y, n_mid.z],
		"normal_sub": [n_sub.x, n_sub.y, n_sub.z],
		"border_plane_h": t.height_at(16.25, 10.75),
		"border_plane_n": [n_plane.x, n_plane.y, n_plane.z],
		"oob_is_nan": is_nan(t.height_at(-1.0, 5.0)),
	}
	root.remove_child(t)
	t.free()
	return out


func _check_clipmap() -> Dictionary:
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.grid_size = Vector2i(32, 32)
	t.tile_cells = 128
	t.cell_size = 1.0
	t.patch_cells = 8
	root.add_child(t)
	t.step(Vector3(2048.3, 100.0, 2048.7), 0.0)
	var st := t.stats()
	# Small move inside snap cell (16 m) must NOT move clipmap instances (no swimming).
	var tiny_step := t.step(Vector3(2048.6, 100.0, 2048.9), 0.016)
	# Move across snap boundary must update clipmap instances cleanly.
	var big_step := t.step(Vector3(2090.0, 100.0, 2048.9), 0.016)

	var origin := Vector2.ZERO
	var size := Vector2(4096.0, 4096.0)
	var levels := int(st["clipmap_levels"])
	var cams := [
		Vector2(2048.3, 2048.7), Vector2(12.5, 19.2), Vector2(0.0, 0.0),
		Vector2(1024.0, 2048.0), Vector2(3117.4, 889.9),
	]
	var max_crack := 0.0
	var max_inner_alpha := 0.0
	var min_outer_alpha := 1.0
	for cam: Vector2 in cams:
		var step_m := 1.0
		for l in levels - 1:
			var pw := step_m * 8.0
			var ox := Clipmap.snapped_origin(cam.x, pw)
			var oz := Clipmap.snapped_origin(cam.y, pw)
			var x_min := ox - 4.0 * pw
			var x_max := ox + 6.0 * pw
			var z_min := oz - 4.0 * pw
			var z_max := oz + 6.0 * pw
			var steps_across := 10 * 8
			for k in steps_across + 1:
				var edges := [
					Vector2(x_min + float(k) * step_m, z_min),
					Vector2(x_min + float(k) * step_m, z_max),
					Vector2(x_min, z_min + float(k) * step_m),
					Vector2(x_max, z_min + float(k) * step_m),
				]
				for p: Vector2 in edges:
					var cheb_fine := maxf(absf(p.x - cam.x), absf(p.y - cam.y))
					var alpha_fine := clampf((cheb_fine - 3.1 * pw) / (0.8 * pw), 0.0, 1.0)
					min_outer_alpha = minf(min_outer_alpha, alpha_fine)
					var cheb_coarse := cheb_fine
					var pw_c := pw * 2.0
					var alpha_coarse := clampf((cheb_coarse - 3.1 * pw_c) / (0.8 * pw_c), 0.0, 1.0)
					max_inner_alpha = maxf(max_inner_alpha, alpha_coarse)
					var m_fine := Clipmap.morph_vertex(p.x, p.y, origin, size, cam, step_m, 8, true)
					# Level l+1 vertex snapped by floor(g / 2) * 2*step_m:
					var c_step := step_m * 2.0
					var cx := floor(round(p.x / step_m) * 0.5) * c_step
					var cz := floor(round(p.y / step_m) * 0.5) * c_step
					var m_coarse := Clipmap.morph_vertex(cx, cz, origin, size, cam, c_step, 8, l + 1 < levels - 1)
					max_crack = maxf(max_crack, m_fine.distance_to(m_coarse))
			step_m *= 2.0

	root.remove_child(t)
	t.free()
	return {
		"draw_calls": st["draw_calls"],
		"shared_meshes": st["shared_meshes"],
		"levels": levels,
		"max_instances": st["max_instances"],
		"visible_instances": st["visible_instances"],
		"triangles": st["triangles"],
		"max_triangles": st["max_triangles"],
		"tiny_move_updated": tiny_step["clipmap_updated"],
		"big_move_updated": big_step["clipmap_updated"],
		"max_seam_crack_m": max_crack,
		"min_outer_alpha": min_outer_alpha,
		"max_inner_alpha": max_inner_alpha,
	}


func _check_import(tmp_dir: String) -> Dictionary:
	# 1. Real 16-bit grayscale PNG with consecutive 16-bit values (1000 vs 1001) that 8-bit would collapse.
	var png_path := tmp_dir.path_join("h16.png")
	var vals16 := PackedInt32Array([
		0, 1000, 1001, 32768,
		65535, 16384, 49152, 2000,
		100, 200, 300, 400,
		500, 600, 700, 800,
	])
	_write_png16(png_path, 4, 4, vals16)
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.tile_cells = 16
	root.add_child(t)
	var err_png := t.import_height_image(png_path, 655.35, -10.0, 1.0)
	var png_samples := [
		t.height_at(0.0, 0.0), t.height_at(1.0, 0.0), t.height_at(2.0, 0.0),
		t.height_at(3.0, 0.0), t.height_at(0.0, 1.0),
	]

	# 2. Real 32-bit float EXR with negative and > 1.0 values.
	var exr_path := tmp_dir.path_join("h32.exr")
	var exr_img := Image.create_empty(4, 4, false, Image.FORMAT_RF)
	var exr_vals := [-0.5, 0.25, 1.75, 4.125]
	for y in 4:
		for x in 4:
			exr_img.set_pixel(x, y, Color(exr_vals[x] + float(y), 0.0, 0.0, 1.0))
	var save_err := exr_img.save_exr(exr_path, true)
	var err_exr := t.import_height_image(exr_path, 20.0, 5.0, 1.0)
	var exr_samples := [
		t.height_at(0.0, 0.0), t.height_at(1.0, 0.0), t.height_at(2.0, 0.0),
		t.height_at(3.0, 0.0), t.height_at(1.0, 2.0),
	]
	root.remove_child(t)
	t.free()
	return {
		"png_err": err_png,
		"png_samples": png_samples,
		"exr_save_err": save_err,
		"exr_err": err_exr,
		"exr_samples": exr_samples,
	}


func _check_edits() -> Dictionary:
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.grid_size = Vector2i(4, 4)
	t.tile_cells = 32
	t.cell_size = 1.0
	root.add_child(t)
	t.set_generator(func(x: float, z: float) -> float: return 10.0 + 0.05 * x + 0.02 * z)
	t.step(Vector3(64.0, 30.0, 64.0), 0.0)

	var h_before := t.height_at(45.0, 45.0)
	var h_other := t.height_at(80.0, 80.0)
	var u_raise := t.raise_rect(Rect2(40.0, 40.0, 10.0, 10.0), 5.0, 0.0)
	var h_raised := t.height_at(45.0, 45.0)
	var h_other_after := t.height_at(80.0, 80.0)
	t.apply_undo(u_raise)
	var h_raise_undone := t.height_at(45.0, 45.0)

	# Stamp straddling border x = 64 between tiles (1, 1) and (2, 1).
	var stamp := Image.create_empty(4, 4, false, Image.FORMAT_RF)
	stamp.fill(Color(2.5, 0.0, 0.0, 1.0))
	var h_border_before := t.height_at(64.0, 48.0)
	var u_stamp := t.stamp_rect(Rect2(60.0, 44.0, 8.0, 8.0), stamp, 2.0, Terrain.StampMode.ADD)
	var h_border_after := t.height_at(64.0, 48.0)
	t.apply_undo(u_stamp)
	var h_border_undone := t.height_at(64.0, 48.0)

	var u_flat := t.flatten_rect(Rect2(40.0, 40.0, 10.0, 10.0), 22.5, 1.0, 0.0)
	var h_flat := t.height_at(45.0, 45.0)
	t.apply_undo(u_flat)
	var h_flat_undone := t.height_at(45.0, 45.0)

	# Spike one vertex to verify exact 3x3 smoothing + undo.
	var u_spike := t.raise_rect(Rect2(45.0, 45.0, 0.0, 0.0), 9.0, 0.0)
	var h_spiked := t.height_at(45.0, 45.0)
	var u_smooth := t.smooth_rect(Rect2(44.0, 44.0, 2.0, 2.0), 1.0, 1)
	var h_smoothed := t.height_at(45.0, 45.0)
	t.apply_undo(u_smooth)
	var h_smooth_undone := t.height_at(45.0, 45.0)
	t.apply_undo(u_spike)

	var w_before := t.weights_at(45.0, 45.0)
	var u_paint := t.paint_rect(Rect2(40.0, 40.0, 10.0, 10.0), 5, 0.8, 1.0, 0.0)
	var w_after := t.weights_at(45.0, 45.0)
	var w_sum := 0.0
	for v in w_after:
		w_sum += v
	t.apply_undo(u_paint)
	var w_undone := t.weights_at(45.0, 45.0)

	var u_hole := t.set_hole_rect(Rect2(42.0, 42.0, 6.0, 6.0), true)
	var hole_on := t.is_hole(45.0, 45.0)
	var hole_nan := is_nan(t.height_at(45.0, 45.0))
	t.apply_undo(u_hole)
	var hole_off := t.is_hole(45.0, 45.0)

	root.remove_child(t)
	t.free()
	return {
		"raise_tiles": _coords_to_list(u_raise["touched_tiles"]),
		"raise_before": h_before,
		"raise_after": h_raised,
		"raise_undone": h_raise_undone,
		"other_unchanged": absf(h_other_after - h_other) < 1e-6,
		"stamp_tiles": _coords_to_list(u_stamp["touched_tiles"]),
		"stamp_delta": h_border_after - h_border_before,
		"stamp_undone": absf(h_border_undone - h_border_before) < 1e-5,
		"flatten_after": h_flat,
		"flatten_undone": absf(h_flat_undone - h_before) < 1e-5,
		"smooth_before": h_spiked,
		"smooth_after": h_smoothed,
		"smooth_undone": absf(h_smooth_undone - h_spiked) < 1e-5,
		"paint_tiles": _coords_to_list(u_paint["touched_tiles"]),
		"paint_layer5": w_after[5],
		"paint_sum": w_sum,
		"paint_undone_err": absf(w_undone[5] - w_before[5]),
		"hole_on": hole_on,
		"hole_nan": hole_nan,
		"hole_off": hole_off,
	}


func _check_collision() -> Dictionary:
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.grid_size = Vector2i(32, 32)
	t.tile_cells = 128
	t.cell_size = 1.0
	t.collision_radius = 128.0
	root.add_child(t)
	t.set_generator(Demo.demo_height)
	t.step(Vector3(2048.0, 100.0, 2048.0), 0.0)
	var col_no_body := int(t.stats()["collision_tiles"])

	var body := Node3D.new()
	body.position = Vector3(2048.0, 80.0, 2048.0)
	root.add_child(body)
	t.add_collision_body(body)
	t.update_collision()
	var col_with_body := int(t.stats()["collision_tiles"])
	await physics_frame
	await physics_frame

	var space := root.get_world_3d().direct_space_state
	var pts := [
		Vector2(2048.0, 2048.0), Vector2(2050.37, 2061.61), Vector2(2005.25, 2040.75),
		Vector2(1980.4, 2050.2), Vector2(2110.8, 2099.1), Vector2(2048.0, 2000.5),
		Vector2(1975.1, 2048.9), Vector2(2090.6, 2012.3),
	]
	var max_err_mm := 0.0
	var hits := 0
	for p: Vector2 in pts:
		var q := PhysicsRayQueryParameters3D.create(Vector3(p.x, 400.0, p.y), Vector3(p.x, -200.0, p.y))
		var hit := space.intersect_ray(q)
		if not hit.is_empty():
			hits += 1
			var err_mm := absf((hit["position"] as Vector3).y - t.height_at(p.x, p.y)) * 1000.0
			max_err_mm = maxf(max_err_mm, err_mm)

	# Punch a hole and verify the physics ray falls through it, then undo and verify it hits again.
	var u_hole := t.set_hole_rect(Rect2(2044.0, 2044.0, 8.0, 8.0), true)
	await physics_frame
	await physics_frame
	var q_hole := PhysicsRayQueryParameters3D.create(Vector3(2048.0, 400.0, 2048.0), Vector3(2048.0, -200.0, 2048.0))
	var hole_hit := not space.intersect_ray(q_hole).is_empty()
	t.apply_undo(u_hole)
	await physics_frame
	await physics_frame
	var undone_hit := not space.intersect_ray(q_hole).is_empty()

	# Move body far away and verify old collision tiles drop and new ones appear only nearby.
	body.position = Vector3(500.0, 80.0, 500.0)
	t.update_collision()
	var col_after_move := int(t.stats()["collision_tiles"])
	t.remove_collision_body(body)
	var col_after_remove := int(t.stats()["collision_tiles"])

	root.remove_child(body)
	body.free()
	root.remove_child(t)
	t.free()
	return {
		"col_no_body": col_no_body,
		"col_with_body": col_with_body,
		"col_after_move": col_after_move,
		"col_after_remove": col_after_remove,
		"ray_hits": hits,
		"ray_total": pts.size(),
		"max_error_mm": max_err_mm,
		"hole_ray_hit": hole_hit,
		"undone_ray_hit": undone_hit,
	}


func _check_drive_40ms() -> Dictionary:
	var mem_before := OS.get_static_memory_usage()
	var t := Terrain.new()
	t.auto_follow_camera = false
	t.grid_size = Vector2i(32, 32)
	t.tile_cells = 128
	t.cell_size = 1.0
	t.load_radius = 450.0
	t.unload_radius = 580.0
	t.tile_budget_per_frame = 2
	t.collision_radius = 128.0
	root.add_child(t)
	t.set_generator(Demo.demo_height)

	var body := Node3D.new()
	body.position = Vector3(400.0, 80.0, 2048.0)
	root.add_child(body)
	t.add_collision_body(body)

	# Settle initial ring before timing idle and driving.
	for _i in 60:
		t.step(Vector3(400.0, 80.0, 2048.0), 1.0 / 60.0)

	var idle_ms: Array[float] = []
	for _i in 60:
		var t0 := Time.get_ticks_usec()
		t.step(Vector3(400.0, 80.0, 2048.0), 1.0 / 60.0)
		idle_ms.append(float(Time.get_ticks_usec() - t0) / 1000.0)

	# Straight 40 m/s drive across 3,200 m (480 frames at 60 Hz = 8 s -> 320 m, plus 450 frames at 60 Hz across
	# 1000+ m -> 80 seconds at 40 m/s sampled every 0.1 s = 800 steps -> 3200 m). Let's run 360 frames at 60 Hz
	# (240 m) for realistic per-frame timing + 180 frames at 40 m/s with dt = 0.25 s (1800 m) to churn tiles!
	var drive_60hz_ms: Array[float] = []
	var x := 400.0
	var dt := 1.0 / 60.0
	for _i in 360:
		x += 40.0 * dt
		body.position.x = x
		var t0 := Time.get_ticks_usec()
		t.step(Vector3(x, 80.0, 2048.0), dt)
		drive_60hz_ms.append(float(Time.get_ticks_usec() - t0) / 1000.0)

	var dt_sweep := 0.25
	for _i in 180:
		x += 40.0 * dt_sweep
		body.position.x = x
		t.step(Vector3(x, 80.0, 2048.0), dt_sweep)

	var st := t.stats()
	var mem_after := OS.get_static_memory_usage()
	idle_ms.sort()
	drive_60hz_ms.sort()

	root.remove_child(body)
	body.free()
	root.remove_child(t)
	t.free()
	return {
		"distance_m": x - 400.0,
		"speed_mps": 40.0,
		"budget": 2,
		"idle_median_ms": idle_ms[idle_ms.size() / 2],
		"idle_max_ms": idle_ms[idle_ms.size() - 1],
		"drive_median_ms": drive_60hz_ms[drive_60hz_ms.size() / 2],
		"drive_p95_ms": drive_60hz_ms[int(drive_60hz_ms.size() * 0.95)],
		"drive_max_ms": drive_60hz_ms[drive_60hz_ms.size() - 1],
		"peak_loads_in_frame": st["peak_loads_in_frame"],
		"peak_unloads_in_frame": st["peak_unloads_in_frame"],
		"total_loads": st["total_loads"],
		"total_unloads": st["total_unloads"],
		"peak_loaded_tiles": st["peak_loaded_tiles"],
		"final_loaded_tiles": st["loaded_tiles"],
		"pooled_tiles": st["pooled_tiles"],
		"collision_tiles": st["collision_tiles"],
		"cpu_tile_mb": st["cpu_tile_mb"],
		"gpu_pool_mb": st["gpu_pool_mb"],
		"static_mem_delta_mb": float(mem_after - mem_before) / 1048576.0,
	}


func _check_example_scene() -> Dictionary:
	var packed := load("res://slices/terrain/terrain.tscn") as PackedScene
	if packed == null:
		return {"loaded": false}
	var inst := packed.instantiate()
	root.add_child(inst)
	await process_frame
	var terrain := inst.get_node("Terrain") as Terrain
	var st := terrain.stats()
	var size_m := terrain.terrain_size_m()
	var out := {
		"loaded": true,
		"size_x": size_m.x,
		"size_z": size_m.y,
		"draw_calls": st["draw_calls"],
		"hole_present": terrain.is_hole(2040.0, 2040.0),
		"collision_tiles": st["collision_tiles"],
	}
	root.remove_child(inst)
	inst.free()
	return out


static func _coords_to_list(arr: Array) -> Array:
	var out := []
	for c: Vector2i in arr:
		out.append([c.x, c.y])
	return out


## Minimal valid 16-bit grayscale PNG writer (color type 0, bit depth 16, filter 0) for round-trip import testing.
static func _write_png16(path: String, w: int, h: int, vals: PackedInt32Array) -> void:
	var raw := PackedByteArray()
	for y in h:
		raw.append(0)  # filter None
		for x in w:
			var v := clampi(vals[y * w + x], 0, 65535)
			raw.append((v >> 8) & 255)
			raw.append(v & 255)
	var idat := raw.compress(FileAccess.COMPRESSION_DEFLATE)
	var ihdr := PackedByteArray()
	_push_u32be(ihdr, w)
	_push_u32be(ihdr, h)
	ihdr.append_array(PackedByteArray([16, 0, 0, 0, 0]))
	var out := PackedByteArray([137, 80, 78, 71, 13, 10, 26, 10])
	_push_chunk(out, "IHDR", ihdr)
	_push_chunk(out, "IDAT", idat)
	_push_chunk(out, "IEND", PackedByteArray())
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(out)
	f.close()


static func _push_u32be(buf: PackedByteArray, v: int) -> void:
	buf.append((v >> 24) & 255)
	buf.append((v >> 16) & 255)
	buf.append((v >> 8) & 255)
	buf.append(v & 255)


static func _push_chunk(out: PackedByteArray, ctype: String, data: PackedByteArray) -> void:
	_push_u32be(out, data.size())
	var body := ctype.to_ascii_buffer()
	body.append_array(data)
	out.append_array(body)
	var crc := 0xFFFFFFFF
	for b in body:
		crc ^= b
		for _bit in 8:
			crc = (crc >> 1) ^ (0xEDB88320 if (crc & 1) != 0 else 0)
	_push_u32be(out, crc ^ 0xFFFFFFFF)
