extends SceneTree
## Headless verification harness for `addons/aaa_data/` (`tests/test_tables.py`):
##
##     godot --headless --path game --script res://addons/aaa_data/aaa_data_check.gd -- <work_dir>
##
## Writes the full report to `<work_dir>/report.json` (preserving arbitrary Unicode such as U+2028
## intact without stdout line-splitting) and prints one ASCII summary line "BUILD DATA {json}"
## carrying `load_ms`, `lookup_us`, `memory_bytes`, and `cpu_ms`.

const Table := preload("res://addons/aaa_data/table.gd")
const TableSchema := preload("res://addons/aaa_data/table_schema.gd")


class _ListenerNode extends Node:
	var seen_generations: Array[int] = []

	func on_reloaded(gen: int) -> void:
		seen_generations.append(gen)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args: PackedStringArray = OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: aaa_data_check.gd -- <work_dir>")
		quit(1)
		return
	var work_dir: String = args[0]
	var roundtrip: Dictionary = _check_roundtrip(work_dir)
	var reload_res: Dictionary = _check_reload(work_dir)
	var two_inst: Dictionary = _check_two_instances(work_dir)
	var scale_str: Dictionary = _check_scale_str(work_dir)
	var scale_int: Dictionary = _check_scale_int(work_dir)
	var idle_res: Dictionary = await _check_idle(work_dir)

	var report: Dictionary = {
		"roundtrip": roundtrip,
		"reload": reload_res,
		"two_instances": two_inst,
		"scale_str": scale_str,
		"scale_int": scale_int,
		"idle": idle_res,
		"load_ms": float(scale_str.get("load_median_ms", -1.0)),
		"load_max_ms": float(scale_str.get("load_ms", -1.0)),
		"lookup_us": float(scale_str.get("lookup_us", -1.0)),
		"memory_bytes": int(scale_str.get("memory_bytes", 0)),
		"cpu_ms": float(idle_res.get("idle_cpu_ms", -1.0)),
	}
	var report_path: String = work_dir.path_join("report.json")
	var wrote_report: bool = _write_bytes(report_path, JSON.stringify(report).to_utf8_buffer())
	var summary_line: Dictionary = {
		"ok": wrote_report and bool(roundtrip.get("ok", false)) and bool(reload_res.get("ok", false)),
		"report": "report.json",
		"load_ms": float(scale_str.get("load_median_ms", -1.0)),
		"load_max_ms": float(scale_str.get("load_ms", -1.0)),
		"lookup_us": float(scale_str.get("lookup_us", -1.0)),
		"memory_bytes": int(scale_str.get("memory_bytes", 0)),
		"cpu_ms": float(idle_res.get("idle_cpu_ms", -1.0)),
	}
	print("BUILD DATA " + JSON.stringify(summary_line))
	await process_frame
	quit(0 if wrote_report else 1)


func _check_roundtrip(work_dir: String) -> Dictionary:
	var path: String = work_dir.path_join("roundtrip.aaatab")
	var db := Table.new()
	var res: Dictionary = db.load_file(path, "items")
	if not res["ok"]:
		return {"ok": false, "error": res}

	var factions: Table = db.get_table("factions")
	var levels: Table = db.get_table("levels")
	var empty_tbl: Table = db.get_table("empty_tbl")
	var delim_tbl: Table = db.get_table("delim_keys")
	var same_handle: bool = (db.get_table("factions") == factions)

	var rarity := db.column_index("rarity")
	var enum_copy := db.schema().enum_values(rarity)
	enum_copy[2] = "mutated"
	var enum_isolated := db.schema().enum_values(rarity)[2] == "epic"
	var quoted_row: Dictionary = db.get_row("quoted_item")
	var i18n_row: Dictionary = db.get_row("日本語_key")
	var faction_ref: Dictionary = db.resolve_ref("quoted_item", "faction")
	var self_ref: Dictionary = db.resolve_ref("quoted_item", "upgrade_to")
	var empty_ref: Dictionary = db.resolve_ref("日本語_key", "faction")
	var empty_ref_row: int = db.resolve_ref_row("日本語_key", "faction")

	var big_id: int = 9007199254740993
	var neg_id: int = -42
	var big_row: Dictionary = levels.get_row(big_id)
	var neg_row: Dictionary = levels.get_row(neg_id)

	var delim_key: String = "left" + String.chr(31) + "right"
	var delim_row: Dictionary = delim_tbl.get_row(delim_key)

	# Edge inputs: NaN, INF, null, empty, out-of-bounds (including resolve_ref* col_idx), wrong key type.
	var edge_ok: bool = (
		db.find_row(NAN) == -1
		and db.find_row(INF) == -1
		and db.find_row(null) == -1
		and db.find_row("") == -1
		and db.find_row(12345) == -1
		and levels.find_row("not_an_int") == -1
		and levels.find_row(NAN) == -1
		and db.get_row_at(-1).is_empty()
		and db.get_row_at(999999).is_empty()
		and db.get_int("quoted_item", "no_such_col", -7) == -7
		and db.resolve_ref_table(-1) == null
		and db.resolve_ref_table(999) == null
		and db.resolve_ref("quoted_item", -1).is_empty()
		and db.resolve_ref("quoted_item", 999).is_empty()
		and empty_tbl.row_count() == 0
		and empty_tbl.find_row("anything") == -1
		and empty_tbl.keys().is_empty()
	)

	var sch: TableSchema = db.schema()
	return {
		"ok": true,
		"sha256": db.sha256(),
		"tables": Array(db.table_names()),
		"same_sibling_handle": same_handle,
		"enum_isolated": enum_isolated,
		"schema_name": sch.table_name,
		"schema_key": sch.key_column,
		"schema_cols": Array(sch.column_names()),
		"quoted_row": quoted_row,
		"i18n_row": i18n_row,
		"faction_ref": faction_ref,
		"self_ref_id": String(self_ref.get("id", "")),
		"empty_ref_is_empty": empty_ref.is_empty() and empty_ref_row == -1,
		"factions_count": factions.row_count(),
		"big_int_exact": int(big_row.get("id", 0)) == big_id and String(big_row.get("title", "")) == "Big64",
		"neg_int_exact": int(neg_row.get("id", 0)) == neg_id and String(neg_row.get("title", "")) == "SubZero",
		"delim_key_roundtrip": String(delim_row.get("label", "")) == "unit_sep_ok",
		"delim_flag_false": not delim_tbl.schema().key_delimited,
		"edge_ok": edge_ok,
		"summary_loaded": bool(db.summary().get("loaded", false)),
	}


func _check_reload(work_dir: String) -> Dictionary:
	var live_path: String = work_dir.path_join("live.aaatab")
	var v2_path: String = work_dir.path_join("live_v2.aaatab")
	var db := Table.new()
	var init_res: Dictionary = db.load_file(live_path, "items")
	if not init_res["ok"]:
		return {"ok": false, "stage": "init", "error": init_res}
	var factions: Table = db.get_table("factions")

	var ev_log: Dictionary = {"items_gens": [], "factions_gens": [], "reentrant_code": ""}
	# The signal belongs to db. Capturing db strongly here would keep the pack alive.
	var db_ref: WeakRef = weakref(db)
	db.reloaded.connect(func(gen: int) -> void:
		var current := db_ref.get_ref() as Table
		(ev_log["items_gens"] as Array).append(gen)
		# Verify listener sees the swapped new data AND a recursive reload is blocked cleanly.
		var r_rec: Dictionary = current.reload()
		ev_log["reentrant_code"] = String(r_rec.get("code", ""))
		ev_log["seen_damage_in_cb"] = current.get_int("sword", "damage")
		ev_log["seen_faction_in_cb"] = factions.get_string("guild", "label")
	)
	factions.reloaded.connect(func(gen: int) -> void:
		(ev_log["factions_gens"] as Array).append(gen)
	)

	# Connect a Node listener, then free it before reload to verify no crash / dangling callback.
	var doomed := _ListenerNode.new()
	root.add_child(doomed)
	db.reloaded.connect(doomed.on_reloaded)
	root.remove_child(doomed)
	doomed.free()

	# Unchanged reload_if_changed must skip parsing and keep generation 1.
	var unchanged: Dictionary = db.reload_if_changed()

	# Save v1 bytes, test every corrupt/broken reload case — each MUST fail and preserve v1!
	var v1_bytes: PackedByteArray = FileAccess.get_file_as_bytes(live_path)
	var v1_sha: String = db.sha256()
	var bad_dir: String = work_dir.path_join("live_bad")
	var bad_cases: PackedStringArray = PackedStringArray([
		"missing", "empty", "truncated_header", "truncated_body", "flipped",
		"bad_magic", "bad_version", "trailing", "nan_float", "bad_enum", "bad_ref", "missing_table",
		"swapped_rows", "invalid_row", "unsorted", "bad_offset",
	])
	var bad_results: Dictionary = {}
	for case_idx: int in range(bad_cases.size()):
		var cname: String = bad_cases[case_idx]
		if cname == "missing":
			DirAccess.remove_absolute(live_path)
		else:
			if not _write_bytes(live_path, FileAccess.get_file_as_bytes(bad_dir.path_join(cname + ".aaatab"))):
				return {"ok": false, "stage": "write_bad_" + cname}
		var r_bad: Dictionary = db.reload()
		var preserved: bool = (
			not r_bad["ok"]
			and db.generation() == 1
			and db.sha256() == v1_sha
			and db.get_int("sword", "damage") == 25
			and factions.get_string("guild", "label") == "Guild v1"
			and (ev_log["items_gens"] as Array).is_empty()
		)
		bad_results[cname] = {"ok": bool(r_bad["ok"]), "code": String(r_bad.get("code", "")), "preserved": preserved}

	# Same-second, same-size rebuild: reload_if_changed() must detect the trailer hash change and reload!
	var same_size_bytes: PackedByteArray = FileAccess.get_file_as_bytes(work_dir.path_join("live_same_size.aaatab"))
	var same_size_matches_len: bool = (same_size_bytes.size() == v1_bytes.size())
	if not _write_bytes(live_path, same_size_bytes):
		return {"ok": false, "stage": "write_same_size"}
	var r_same: Dictionary = db.reload_if_changed()
	var same_size_damage: int = db.get_int("sword", "damage")

	# Swap to valid v2 on disk and live-reload!
	if not _write_bytes(live_path, FileAccess.get_file_as_bytes(v2_path)):
		return {"ok": false, "stage": "write_v2"}
	var r_v2: Dictionary = db.reload()

	return {
		"ok": true,
		"unchanged_skipped": bool(unchanged["ok"]) and not bool(unchanged["reloaded"]) and int(unchanged.get("generation", -1)) == 1,
		"bad_results": bad_results,
		"same_size_matches_len": same_size_matches_len,
		"same_size_reloaded": bool(r_same.get("ok", false)) and bool(r_same.get("reloaded", false)),
		"same_size_damage": same_size_damage,
		"v2_ok": bool(r_v2["ok"]),
		"v2_generation": db.generation(),
		"v2_damage": db.get_int("sword", "damage"),
		"v2_new_item_damage": db.get_int("axe", "damage"),
		"v2_faction_label": factions.get_string("guild", "label"),
		"v2_ref_label": String(db.resolve_ref("axe", "faction").get("label", "")),
		"items_gens": ev_log["items_gens"],
		"factions_gens": ev_log["factions_gens"],
		"reentrant_code": ev_log["reentrant_code"],
		"seen_damage_in_cb": int(ev_log.get("seen_damage_in_cb", -1)),
		"seen_faction_in_cb": String(ev_log.get("seen_faction_in_cb", "")),
	}


func _check_two_instances(work_dir: String) -> Dictionary:
	var path_a: String = work_dir.path_join("live.aaatab")
	var path_b: String = work_dir.path_join("other.aaatab")
	var t1 := Table.new()
	var t2 := Table.new()
	var r1: Dictionary = t1.load_file(path_a, "items")
	var r2: Dictionary = t2.load_file(path_b, "items")
	var counts: Dictionary = {"t1": 0, "t2": 0}
	t1.reloaded.connect(func(_g: int) -> void: counts["t1"] = int(counts["t1"]) + 1)
	t2.reloaded.connect(func(_g: int) -> void: counts["t2"] = int(counts["t2"]) + 1)
	var reload_t1: Dictionary = t1.reload()

	# Rebind test: reusing a handle with load_file() must detach it completely from its previous pack.
	var rebind := Table.new()
	var rb_a: Dictionary = rebind.load_file(path_a, "items")
	var old_fac: Table = rebind.get_table("factions")
	var rb_events: Dictionary = {"rebind": 0, "old_fac": 0}
	rebind.reloaded.connect(func(_g: int) -> void: rb_events["rebind"] = int(rb_events["rebind"]) + 1)
	old_fac.reloaded.connect(func(_g: int) -> void: rb_events["old_fac"] = int(rb_events["old_fac"]) + 1)
	var rb_b: Dictionary = rebind.load_file(path_b, "items")
	var old_fac_reload: Dictionary = old_fac.reload()
	var old_items_from_fac: Table = old_fac.get_table("items")

	return {
		"loaded_both": bool(r1["ok"]) and bool(r2["ok"]),
		"reload_t1_ok": bool(reload_t1["ok"]),
		"t1_damage": t1.get_int("sword", "damage"),
		"t2_damage": t2.get_int("shield", "damage"),
		"t1_has_shield": t1.has_key("shield"),
		"t2_has_sword": t2.has_key("sword"),
		"t1_gen": t1.generation(),
		"t2_gen": t2.generation(),
		"t1_events": int(counts["t1"]),
		"t2_events": int(counts["t2"]),
		"rebind_ok": (
			bool(rb_a.get("ok", false))
			and bool(rb_b.get("ok", false))
			and bool(old_fac_reload.get("ok", false))
			and rebind.get_int("shield", "damage") == 77
			and not rebind.has_key("sword")
			and rebind.generation() == 1
			and int(rb_events["rebind"]) == 0
			and int(rb_events["old_fac"]) == 1
			and old_items_from_fac != null
			and old_items_from_fac != rebind
			and old_items_from_fac.get_int("sword", "damage") == 90
		),
	}


func _check_scale_str(work_dir: String) -> Dictionary:
	var path: String = work_dir.path_join("scale_str_100k.aaatab")
	var load_times: Array[float] = []
	var tbl: Table = null
	var mem_before: int = OS.get_static_memory_usage()
	for run_idx: int in range(3):
		tbl = null
		tbl = Table.new()
		var t0: int = Time.get_ticks_usec()
		var res: Dictionary = tbl.load_file(path, "bench_str")
		var dt_ms: float = (Time.get_ticks_usec() - t0) / 1000.0
		if not res["ok"]:
			return {"ok": false, "error": res}
		load_times.append(dt_ms)
	var mem_after: int = OS.get_static_memory_usage()
	var mem_delta: int = maxi(0, mem_after - mem_before)

	# Pre-generate 10,000 deterministic keys across the 100,000 rows so key formatting isn't timed.
	var probe_count: int = 10000
	var probe_keys: PackedStringArray = PackedStringArray()
	var probe_ids: PackedInt32Array = PackedInt32Array()
	var found_rows: PackedInt32Array = PackedInt32Array()
	probe_keys.resize(probe_count)
	probe_ids.resize(probe_count)
	found_rows.resize(probe_count)
	for p_idx: int in range(probe_count):
		var id_num: int = (p_idx * 7919) % 100000
		probe_ids[p_idx] = id_num
		probe_keys[p_idx] = "row_%06d" % id_num

	var t_look: int = Time.get_ticks_usec()
	for q_idx: int in range(probe_count):
		found_rows[q_idx] = tbl.find_row_str(probe_keys[q_idx])
	var lookup_us: float = float(Time.get_ticks_usec() - t_look) / float(probe_count)

	var score_col: int = tbl.column_index("score")
	var weight_col: int = tbl.column_index("weight")
	var enabled_col: int = tbl.column_index("enabled")
	var t_read: int = Time.get_ticks_usec()
	var read_sum: int = 0
	for r_idx_i: int in range(probe_count):
		var rr: int = tbl.find_row_str(probe_keys[r_idx_i])
		read_sum += tbl.get_int_at(rr, score_col)
	var lookup_read_us: float = float(Time.get_ticks_usec() - t_read) / float(probe_count)

	var matched: int = 0
	var expected_sum: int = 0
	for v_idx: int in range(probe_count):
		var fr: int = found_rows[v_idx]
		var expected_score: int = (probe_ids[v_idx] * 17 + 5) % 100000
		expected_sum += expected_score
		if fr >= 0 and tbl.get_int_at(fr, score_col) == expected_score:
			matched += 1

	# Also spot-check weight, enabled, and enum values independently.
	var spot_row: int = tbl.find_row_str("row_054321")
	var spot_ok: bool = (
		spot_row >= 0
		and read_sum == expected_sum
		and tbl.get_int_at(spot_row, score_col) == (54321 * 17 + 5) % 100000
		and absf(tbl.get_float_at(spot_row, weight_col) - float(54321 % 1000) * 0.25) < 1e-9
		and tbl.get_bool_at(spot_row, enabled_col) == ((54321 % 3) == 0)
		and tbl.get_string("row_054321", "tier") == "low"
		and tbl.find_row_str("row_missing") == -1
	)

	load_times.sort()
	return {
		"ok": true,
		"rows": tbl.row_count(),
		"load_ms": snappedf(load_times[2], 0.01),
		"load_median_ms": snappedf(load_times[1], 0.01),
		"load_min_ms": snappedf(load_times[0], 0.01),
		"lookup_us": snappedf(lookup_us, 0.001),
		"lookup_read_us": snappedf(lookup_read_us, 0.001),
		"matched": matched,
		"probe_count": probe_count,
		"spot_ok": spot_ok,
		"memory_bytes": mem_delta,
	}


func _check_scale_int(work_dir: String) -> Dictionary:
	var path: String = work_dir.path_join("scale_int_100k.aaatab")
	var load_times: Array[float] = []
	var tbl: Table = null
	var mem_before: int = OS.get_static_memory_usage()
	for run_idx: int in range(3):
		tbl = null
		tbl = Table.new()
		var t0: int = Time.get_ticks_usec()
		var res: Dictionary = tbl.load_file(path, "bench_int")
		var dt_ms: float = (Time.get_ticks_usec() - t0) / 1000.0
		if not res["ok"]:
			return {"ok": false, "error": res}
		load_times.append(dt_ms)
	var mem_after: int = OS.get_static_memory_usage()
	var mem_delta: int = maxi(0, mem_after - mem_before)

	var probe_count: int = 10000
	var probe_keys: PackedInt64Array = PackedInt64Array()
	var probe_ids: PackedInt32Array = PackedInt32Array()
	var found_rows: PackedInt32Array = PackedInt32Array()
	probe_keys.resize(probe_count)
	probe_ids.resize(probe_count)
	found_rows.resize(probe_count)
	for p_idx: int in range(probe_count):
		var id_num: int = (p_idx * 7919) % 100000
		probe_ids[p_idx] = id_num
		probe_keys[p_idx] = id_num * 10 + 7

	var t_look: int = Time.get_ticks_usec()
	for q_idx: int in range(probe_count):
		found_rows[q_idx] = tbl.find_row_int(probe_keys[q_idx])
	var lookup_us: float = float(Time.get_ticks_usec() - t_look) / float(probe_count)

	var score_col: int = tbl.column_index("score")
	var matched: int = 0
	for v_idx: int in range(probe_count):
		var fr: int = found_rows[v_idx]
		if fr >= 0 and tbl.get_int_at(fr, score_col) == (probe_ids[v_idx] * 17 + 5) % 100000:
			matched += 1

	load_times.sort()
	return {
		"ok": true,
		"rows": tbl.row_count(),
		"load_ms": snappedf(load_times[2], 0.01),
		"load_median_ms": snappedf(load_times[1], 0.01),
		"lookup_us": snappedf(lookup_us, 0.001),
		"matched": matched,
		"probe_count": probe_count,
		"missing_ok": tbl.find_row_int(-999999) == -1 and tbl.find_row_int(10000000) == -1,
		"memory_bytes": mem_delta,
	}


func _check_idle(work_dir: String) -> Dictionary:
	# Measure 10 frames before loading a 100,000-row table, then 10 frames while loaded.
	await process_frame
	var nodes_before: int = root.get_child_count()
	var conns_before: int = process_frame.get_connections().size()
	var t_base: int = Time.get_ticks_usec()
	for b_idx: int in range(10):
		await process_frame
	var base_ms: float = (Time.get_ticks_usec() - t_base) / 1000.0

	var tbl := Table.new()
	tbl.load_file(work_dir.path_join("scale_str_100k.aaatab"), "bench_str")
	await process_frame
	var nodes_after: int = root.get_child_count()
	var conns_after: int = process_frame.get_connections().size()
	var mem_before: int = OS.get_static_memory_usage()
	var t0: int = Time.get_ticks_usec()
	for f_idx: int in range(10):
		await process_frame
	var after_ms: float = (Time.get_ticks_usec() - t0) / 1000.0
	var mem_after: int = OS.get_static_memory_usage()
	var tbl_obj: Object = tbl
	return {
		"frames": 10,
		"baseline_ms": snappedf(base_ms, 0.01),
		"wall_ms": snappedf(after_ms, 0.01),
		"idle_cpu_ms": snappedf(maxf(0.0, (after_ms - base_ms) / 10.0), 0.001),
		"added_nodes": nodes_after - nodes_before,
		"added_process_connections": conns_after - conns_before,
		"idle_alloc_bytes": maxi(0, mem_after - mem_before),
		"still_loaded": tbl.is_loaded(),
		"is_refcounted": tbl_obj is RefCounted and not (tbl_obj is Node),
	}


static func _write_bytes(path: String, bytes: PackedByteArray) -> bool:
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return false
	f.store_buffer(bytes)
	f.flush()
	var err: Error = f.get_error()
	f.close()
	return err == OK
