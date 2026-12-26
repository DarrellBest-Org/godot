extends SceneTree
## Headless verification harness for `addons/aaa_save/` (`tests/test_save.py`):
##
##     godot --headless --path game --script res://addons/aaa_save/save_check.gd -- <work_dir> <main|fuzz>
##
## Prints one JSON line "BUILD SAVE {json}".

const SaveFile := preload("res://addons/aaa_save/save_file.gd")
const SaveMigrations := preload("res://addons/aaa_save/save_migrations.gd")
const WorldState := preload("res://addons/aaa_save/world_state.gd")

const PROP_SCRIPT_SRC := """extends Node3D
var save_id := ""
var health := 100
var open := false
var label := "authored"
var extra_flag := 1

func _init() -> void:
	add_to_group(&"aaa_world_state")

func _enter_tree() -> void:
	add_to_group(&"aaa_world_state")

func aaa_save_id() -> String:
	return save_id

func aaa_save_state() -> Dictionary:
	var out := {"health": health, "open": open, "label": label, "pos": position}
	if extra_flag >= 0:
		out["extra_flag"] = extra_flag
	return out

func aaa_load_state(s: Dictionary) -> void:
	health = int(s.get("health", 100))
	open = bool(s.get("open", false))
	label = String(s.get("label", "authored"))
	position = s.get("pos", Vector3.ZERO)
	extra_flag = int(s.get("extra_flag", -1))
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: save_check.gd -- <work_dir> <main|fuzz>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	var report := _run_main(args[0]) if args[1] == "main" else _run_fuzz(args[0])
	print("BUILD SAVE " + JSON.stringify(report))
	await process_frame
	quit(0)


func _run_main(work_dir: String) -> Dictionary:
	return {
		"variants": _check_variants(work_dir), "determinism": _check_determinism(work_dir),
		"cloud": _check_cloud(work_dir), "backups": _check_backups(work_dir),
		"migrations": _check_migrations(work_dir), "world": _check_world(work_dir),
		"world_edge_cases": _check_world_edge_cases(work_dir),
		"scale_5000": _check_scale_5000(work_dir),
	}


func _check_variants(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	sf.game_version = "2.4.1"
	var payload := _all_plain_variants()
	var hdr := {"time": 1734864000, "play_time": 421.5, "label": "All Types — 日本語", "thumbnail_size": Vector2i(320, 180)}
	var path := work_dir.path_join("variants.aaasave")
	var saved := sf.save_file(path, {"all": payload, "empty": {}}, hdr)
	var hdr_read := sf.read_header(path)
	var loaded := sf.load_file(path, false)
	var mismatches: Array[String] = []
	if loaded["ok"]:
		var got: Dictionary = loaded["sections"]["all"]
		for k: String in payload:
			if not got.has(k) or not WorldState._variants_equal(payload[k], got[k]):
				mismatches.append(k)
		if got.size() != payload.size():
			mismatches.append("_size")
	var refused := {}
	var tmp_node := Node.new()
	var cyclic: Array = []
	cyclic.append(cyclic)
	var bad_cases := {
		"object": tmp_node, "callable": Callable(self, &"_run"), "signal": Signal(self, &"process_frame"),
		"rid": RID(), "nan_float": NAN, "nan_vec3": Vector3(1.0, NAN, 2.0),
		"nan_f64": PackedFloat64Array([1.0, NAN]), "cyclic": cyclic,
	}
	for name: String in bad_cases:
		var r := sf.save_file(work_dir.path_join("bad_%s.aaasave" % name), {"s": bad_cases[name]}, hdr)
		refused[name] = {"ok": r["ok"], "code": r.get("code", "")}
	cyclic.clear()
	tmp_node.free()
	return {
		"saved_ok": saved["ok"], "loaded_ok": loaded["ok"], "header_ok": hdr_read["ok"],
		"header": hdr_read.get("header", {}), "game_version": hdr_read.get("game_version", ""),
		"format_version": hdr_read.get("format_version", 0), "section_count": hdr_read.get("section_count", 0),
		"variant_count": payload.size(), "mismatches": mismatches, "refused": refused,
		"int_max_exact": loaded["ok"] and loaded["sections"]["all"]["int_max"] == 9223372036854775807,
		"int_min_exact": loaded["ok"] and loaded["sections"]["all"]["int_min"] == -9223372036854775807 - 1,
		"int_53_plus_1_exact": loaded["ok"] and loaded["sections"]["all"]["int_big"] == 9007199254740993,
		"unicode_exact": loaded["ok"] and loaded["sections"]["all"]["str_unicode"] == payload["str_unicode"],
	}


func _check_determinism(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var hdr := {"time": 1700000000, "play_time": 12.25, "label": "Determinism", "thumbnail_size": [64, 36]}
	var r1 := sf.save_file(work_dir.path_join("det_a.aaasave"),
			{"beta": {2: "two", "a": 1, Vector2i(1, 0): true}, "alpha": {"z": 1, "a": {"b": -0.0, "a": "x"}, "m": [1, 2]}}, hdr)
	var r2 := sf.save_file(work_dir.path_join("det_b.aaasave"),
			{"alpha": {"m": [1, 2], "a": {"a": "x", "b": 0.0}, "z": 1}, "beta": {Vector2i(1, 0): true, "a": 1, 2: "two"}}, hdr)
	return {"ok": r1["ok"] and r2["ok"], "sha_a": r1.get("sha256", ""), "sha_b": r2.get("sha256", ""),
			"bytes_a": r1.get("bytes", 0), "bytes_b": r2.get("bytes", 0)}


func _check_cloud(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var events: Array[Dictionary] = []
	sf.cloud_upload_ready.connect(func(p: String, h: String, sz: int, hdr: Dictionary) -> void:
		events.append({"ev": "upload", "path": p, "sha256": h, "size": sz, "label": hdr["label"]}))
	sf.cloud_pull_requested.connect(func(p: String) -> void:
		events.append({"ev": "pull", "path": p}))
	sf.save_loaded.connect(func(p: String, h: String, bak: bool) -> void:
		events.append({"ev": "loaded", "path": p, "sha256": h, "used_backup": bak}))
	var path := work_dir.path_join("cloud.aaasave")
	sf.save_file(path, {"state": {"score": 99}}, {"time": 1700000100, "play_time": 5.0, "label": "CloudSlot"})
	sf.load_file(path)
	return {"events": events, "file_sha256": SaveFile.file_sha256(path)}


func _check_backups(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	sf.backup_count = 2
	var path := work_dir.path_join("slot.aaasave")
	for gen in range(1, 5):
		sf.save_file(path, {"player": {"gen": gen}, "inventory": {"coins": gen * 100}},
				{"time": 1700000000 + gen, "play_time": float(gen) * 10.0, "label": "Gen %d" % gen})
	_write_raw(SaveFile.temp_path(path), "PARTIAL_UNFINISHED".to_ascii_buffer())
	var after_tmp := sf.load_file(path)
	var bytes := FileAccess.get_file_as_bytes(path)
	bytes[_find_bytes(bytes, "inventory".to_ascii_buffer()) + 53] ^= 0xFF
	_write_raw(path, bytes)
	var hdr_ok := sf.read_header(path, false)
	var strict_fail := sf.load_file(path, false)
	var rec1 := sf.load_file(path, true)
	var b1 := FileAccess.get_file_as_bytes(SaveFile.backup_path(path, 1))
	b1[b1.size() - 1] ^= 0x55
	_write_raw(SaveFile.backup_path(path, 1), b1)
	var rec2 := sf.load_file(path, true)
	var b2 := FileAccess.get_file_as_bytes(SaveFile.backup_path(path, 2))
	b2[0] ^= 0xFF
	_write_raw(SaveFile.backup_path(path, 2), b2)
	var all_bad := sf.load_file(path, true)
	return {
		"after_tmp_ok": after_tmp["ok"], "after_tmp_gen": after_tmp["sections"]["player"]["gen"],
		"after_tmp_used_backup": after_tmp["used_backup"], "bak3_exists": FileAccess.file_exists(SaveFile.backup_path(path, 3)),
		"header_readable_despite_body_damage": hdr_ok["ok"] and hdr_ok["header"]["label"] == "Gen 4",
		"strict_fail_code": strict_fail.get("code", ""), "strict_fail_section": strict_fail.get("section", ""),
		"rec_bak1_ok": rec1["ok"], "rec_bak1_used": rec1.get("used_backup", false),
		"rec_bak1_index": rec1.get("backup_index", 0), "rec_bak1_gen": rec1["sections"]["player"]["gen"],
		"rec_bak1_primary_section": rec1.get("primary_error", {}).get("section", ""),
		"rec_bak2_ok": rec2["ok"], "rec_bak2_index": rec2.get("backup_index", 0),
		"rec_bak2_gen": rec2["sections"]["player"]["gen"], "rec_bak2_failed_count": rec2.get("failed_backups", []).size(),
		"all_bad_ok": all_bad["ok"], "all_bad_failed_count": all_bad.get("failed_backups", []).size(),
	}


func _check_migrations(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var mig := _build_migrations()
	var hdr := {"time": 1700001000, "play_time": 60.0, "label": "Migration Fixture"}
	var fixtures := {
		1: {"player": {"hp": 75, "pos": [2.0, 3.0, -4.0], "items": ["key", "lamp"]}, "world": {"door_1": {"open": true}}},
		2: {"player": {"health": 75, "max_health": 100, "pos": Vector3(2.0, 3.0, -4.0), "items": ["key", "lamp"]}, "world": {"door_1": {"open": true}}},
		3: {"player": {"health": 75, "max_health": 100, "pos": Vector3(2.0, 3.0, -4.0)},
			"inventory": {"items": ["key", "lamp"], "gold": 12}, "world": {"nodes": {"door_1": {"open": true}}}},
		4: {"player": {"health": 75, "max_health": 100, "stamina": 100.0, "pos": Vector3(2.0, 3.0, -4.0)},
			"inventory": {"items": ["key", "lamp"]}, "economy": {"coins": 120}, "world": {"nodes": {"door_1": {"open": true}}}},
	}
	var results := {}
	for ver: int in [1, 2, 3, 4]:
		var p := work_dir.path_join("mig_v%d.aaasave" % ver)
		sf.save_file(p, fixtures[ver], hdr, ver)
		var res := mig.load_and_migrate(sf, p, 4, false)
		var sec: Dictionary = res.get("sections", {})
		var pos: Vector3 = sec.get("player", {}).get("pos", Vector3.ZERO)
		results[str(ver)] = {
			"ok": res["ok"], "steps_run": res.get("steps_run", []),
			"health": sec.get("player", {}).get("health", -1), "max_health": sec.get("player", {}).get("max_health", -1),
			"stamina": sec.get("player", {}).get("stamina", -1.0), "pos": [pos.x, pos.y, pos.z],
			"items": sec.get("inventory", {}).get("items", []), "coins": sec.get("economy", {}).get("coins", -1),
			"door_open": sec.get("world", {}).get("nodes", {}).get("door_1", {}).get("open", false),
		}
	var rw_p := work_dir.path_join("mig_v1_rw.aaasave")
	sf.save_file(rw_p, fixtures[1], hdr, 1)
	var rw := mig.load_and_migrate(sf, rw_p, 4, true)
	var miss_mig := SaveMigrations.new()
	miss_mig.register(1, mig._steps[1])
	miss_mig.register(3, mig._steps[3])
	var fail_mig := SaveMigrations.new()
	fail_mig.register(1, mig._steps[1])
	fail_mig.register(2, func(_s: Dictionary, _h: Dictionary) -> Dictionary: return {"ok": false, "error": "bad inventory"})
	fail_mig.register(3, mig._steps[3])
	return {
		"versions": results,
		"rewrite_ok": rw["ok"] and rw["rewritten"] and sf.read_header(rw_p)["format_version"] == 4 and sf.read_header(SaveFile.backup_path(rw_p, 1))["format_version"] == 1,
		"missing": _mig_err_case(sf, miss_mig, work_dir.path_join("mig_miss.aaasave"), fixtures[1], hdr, 1, 4),
		"newer": _mig_err_case(sf, mig, work_dir.path_join("mig_v5.aaasave"), fixtures[4], hdr, 5, 4),
		"failing": _mig_err_case(sf, fail_mig, work_dir.path_join("mig_fail.aaasave"), fixtures[1], hdr, 1, 4),
	}


func _build_migrations() -> SaveMigrations:
	var mig := SaveMigrations.new()
	mig.register(1, func(s: Dictionary, _h: Dictionary) -> Dictionary:
		var p: Dictionary = s["player"]
		var a: Array = p["pos"]
		p["pos"] = Vector3(float(a[0]), float(a[1]), float(a[2]))
		p["health"] = int(p["hp"])
		p.erase("hp")
		p["max_health"] = 100
		return {"ok": true, "sections": s})
	mig.register(2, func(s: Dictionary, _h: Dictionary) -> Dictionary:
		var p: Dictionary = s["player"]
		s["inventory"] = {"items": p.get("items", []), "gold": 12}
		p.erase("items")
		s["world"] = {"nodes": s["world"]}
		return {"ok": true, "sections": s})
	mig.register(3, func(s: Dictionary, _h: Dictionary) -> Dictionary:
		var inv: Dictionary = s["inventory"]
		s["economy"] = {"coins": int(inv.get("gold", 0)) * 10}
		inv.erase("gold")
		s["player"]["stamina"] = 100.0
		return {"ok": true, "sections": s})
	return mig


func _mig_err_case(sf: SaveFile, m: SaveMigrations, path: String, data: Dictionary, hdr: Dictionary, ver: int, target: int) -> Dictionary:
	sf.save_file(path, data, hdr, ver)
	var before := SaveFile.file_sha256(path)
	var res := m.load_and_migrate(sf, path, target, true)
	return {"ok": res["ok"], "code": res.get("code", ""), "from": res.get("from_version", 0),
			"file_ver": res.get("file_version", 0), "unchanged": before == SaveFile.file_sha256(path)}


func _check_world(work_dir: String) -> Dictionary:
	var prop_tscn := _make_prop_scene(work_dir.path_join("prop.tscn"))
	var forbidden_tscn := _make_prop_scene(work_dir.path_join("forbidden.tscn"))
	var prop_packed := ResourceLoader.load(prop_tscn) as PackedScene
	var ws := WorldState.new()
	ws.allow_scene(prop_tscn)
	var uid := ResourceUID.create_id()
	ResourceUID.add_id(uid, prop_tscn)
	var by_uid := WorldState.new()
	by_uid.allow_scene(ResourceUID.id_to_text(uid))
	var world_a := _build_test_world(prop_packed)
	root.add_child(world_a)
	ws.capture_baseline(world_a)

	world_a.get_node(^"Authored_1").set(&"open", true)
	world_a.get_node(^"Props/Authored_4").set(&"health", 35)
	world_a.get_node(^"Props/Authored_4").set(&"extra_flag", -1)
	var n_rm := world_a.get_node(^"Authored_2")
	world_a.remove_child(n_rm)
	n_rm.free()
	var sp1 := _make_prop(prop_packed, "SpawnedRoot", "spawn_1", "crate_one", Vector3(5.0, 1.0, -2.0))
	sp1.set(&"health", 42)
	world_a.add_child(sp1)
	var sp2 := _make_prop(prop_packed, "SpawnedChild", "spawn_2", "crate_two", Vector3.ZERO)
	sp2.set(&"open", true)
	world_a.get_node(^"Props").add_child(sp2)

	var diff_res := ws.capture_diff(world_a)
	var diff: Dictionary = diff_res["diff"]
	var snap_a := _snapshot_world(world_a)
	diff["changed"]["unknown_shrine"] = {"set": {"lit": true, "offerings": 3}}
	diff["removed"].append("unknown_barrel")
	diff["removed"].sort()
	var sf := SaveFile.new()
	var hdr := {"time": 1700002000, "play_time": 90.0, "label": "World Diff"}
	var p1 := work_dir.path_join("world.aaasave")
	sf.save_file(p1, {"world": diff}, hdr)

	var ws_b := WorldState.new()
	ws_b.allow_scene(prop_tscn)
	var world_b := _build_test_world(prop_packed)
	root.add_child(world_b)
	ws_b.capture_baseline(world_b)
	var applied := ws_b.apply_diff(world_b, sf.load_file(p1)["sections"]["world"])
	var snap_b := _snapshot_world(world_b)
	var diff_again := ws_b.capture_diff(world_b)
	var p2 := work_dir.path_join("world_resaved.aaasave")
	sf.save_file(p2, {"world": diff_again["diff"]}, hdr)

	var world_c := _build_test_world(prop_packed)
	root.add_child(world_c)
	var ws_c := WorldState.new()
	ws_c.allow_scene(prop_tscn)
	ws_c.capture_baseline(world_c)
	var bad_scene := ws_c.apply_diff(world_c, {"changed": {"a_1": {"set": {"open": true}}}, "removed": [],
			"spawned": {"evil": {"scene": forbidden_tscn, "parent": ".", "name": "Evil", "state": {}}}})
	var bad_parent := ws_c.apply_diff(world_c, {"changed": {}, "removed": [],
			"spawned": {"esc": {"scene": prop_tscn, "parent": "../outside", "name": "Esc", "state": {}}}})
	var untouched: bool = not world_c.get_node(^"Authored_1").get(&"open")
	world_a.queue_free()
	world_b.queue_free()
	world_c.queue_free()
	return {
		"diff_ok": diff_res["ok"], "applied_ok": applied["ok"], "changed_keys": diff["changed"].keys(),
		"removed": diff["removed"], "spawned_keys": diff["spawned"].keys(),
		"only_one_field_in_a1_patch": diff["changed"]["a_1"]["set"].keys() == ["open"] and not diff["changed"]["a_1"].has("unset"),
		"unset_in_a4_patch": diff["changed"]["a_4"].get("unset", []) == ["extra_flag"],
		"restored_matches_original": WorldState._variants_equal(snap_a, snap_b),
		"unknown_ids_reported": applied.get("unknown_ids", []),
		"unknown_shrine_preserved": diff_again["diff"]["changed"].get("unknown_shrine", {}) == {"set": {"lit": true, "offerings": 3}},
		"unknown_barrel_preserved": "unknown_barrel" in diff_again["diff"]["removed"],
		"resaved_sha_matches": SaveFile.file_sha256(p1) == SaveFile.file_sha256(p2),
		"allowed_by_uid": by_uid.is_scene_allowed(prop_tscn) and not by_uid.is_scene_allowed(forbidden_tscn),
		"disallowed_scene_code": bad_scene.get("code", ""), "bad_parent_code": bad_parent.get("code", ""),
		"untouched_after_refusal": untouched,
	}


func _check_world_edge_cases(work_dir: String) -> Dictionary:
	var prop_tscn := _make_prop_scene(work_dir.path_join("edge_prop.tscn"))
	var prop_packed := ResourceLoader.load(prop_tscn) as PackedScene

	# Helper assets for Defect 2: a valid Resource that is not a PackedScene, and a PackedScene without save methods.
	var not_scene_path := work_dir.path_join("not_a_scene.tres")
	ResourceSaver.save(Resource.new(), not_scene_path)
	var no_methods_path := work_dir.path_join("no_methods.tscn")
	var plain_node := Node3D.new()
	plain_node.name = "Plain"
	var plain_packed := PackedScene.new()
	plain_packed.pack(plain_node)
	ResourceSaver.save(plain_packed, no_methods_path)
	plain_node.free()

	# Defect 1: removing a saved parent whose child (and nested grandchild under an unsaved holder) are also saved,
	# plus a changed entry targeting a child under a removed parent — tested both outside and inside the SceneTree.
	var d1_results := {}
	for inside: bool in [false, true]:
		var key := "in_tree" if inside else "out_tree"
		var w_src := _build_nested_world(prop_packed)
		if inside:
			root.add_child(w_src)
		var ws_src := WorldState.new()
		ws_src.capture_baseline(w_src)
		var p_node := w_src.get_node(^"ParentBox")
		w_src.remove_child(p_node)
		p_node.free()
		var rm_diff: Dictionary = ws_src.capture_diff(w_src)["diff"]

		var w_dst := _build_nested_world(prop_packed)
		if inside:
			root.add_child(w_dst)
		var ws_dst := WorldState.new()
		ws_dst.capture_baseline(w_dst)
		var rm_res := ws_dst.apply_diff(w_dst, rm_diff)
		var rm_matches := WorldState._variants_equal(_snapshot_world(w_src), _snapshot_world(w_dst))

		var w_chg := _build_nested_world(prop_packed)
		if inside:
			root.add_child(w_chg)
		var ws_chg := WorldState.new()
		ws_chg.capture_baseline(w_chg)
		var chg_res := ws_chg.apply_diff(w_chg, {
			"removed": ["parent_box"],
			"changed": {"child_item": {"set": {"open": true}}, "grandchild_item": {"set": {"health": 5}}},
			"spawned": {},
		})
		var chg_ok: bool = chg_res["ok"] and chg_res["unknown_ids"].is_empty() and _snapshot_world(w_chg).keys() == ["survivor"]
		d1_results[key] = {
			"rm_ok": rm_res["ok"], "rm_matches": rm_matches, "rm_unknown": rm_res.get("unknown_ids", []),
			"rm_list": rm_diff["removed"], "chg_under_removed_ok": chg_ok,
		}
		for w_tmp: Node3D in [w_src, w_dst, w_chg]:
			if inside:
				w_tmp.queue_free()
			else:
				w_tmp.free()

	# Defect 2 & Defect 3: every invalid diff (with real removals, changes, and a valid first spawn alongside the bad
	# entry) must fail with its specific code and leave the world snapshot completely untouched.
	var atomic_cases := {}
	var bad_diffs := {
		"missing_parent": {
			"removed": ["a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {
				"ok_first": {"scene": prop_tscn, "parent": ".", "name": "OkFirst", "state": {}},
				"bad_parent": {"scene": prop_tscn, "parent": "NoSuchParent", "name": "Bad", "state": {}},
			},
		},
		"removed_parent": {
			"removed": ["a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {
				"ok_first": {"scene": prop_tscn, "parent": ".", "name": "OkFirst", "state": {}},
				"under_removed": {"scene": prop_tscn, "parent": "Authored_2", "name": "UnderRm", "state": {}},
			},
		},
		"not_packed_scene": {
			"removed": ["a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {
				"ok_first": {"scene": prop_tscn, "parent": ".", "name": "OkFirst", "state": {}},
				"not_scene": {"scene": not_scene_path, "parent": ".", "name": "NotScene", "state": {}},
			},
		},
		"missing_methods": {
			"removed": ["a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {
				"ok_first": {"scene": prop_tscn, "parent": ".", "name": "OkFirst", "state": {}},
				"plain": {"scene": no_methods_path, "parent": ".", "name": "Plain", "state": {}},
			},
		},
		"parent_cycle": {
			"removed": ["a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {
				"cyc_a": {"scene": prop_tscn, "parent_id": "cyc_b", "parent": ".", "name": "CycA", "state": {}},
				"cyc_b": {"scene": prop_tscn, "parent_id": "cyc_a", "parent": ".", "name": "CycB", "state": {}},
			},
		},
		"spawn_exists_in_scene": {
			"removed": [], "changed": {"a_3": {"set": {"open": true}}},
			"spawned": {"a_1": {"scene": prop_tscn, "parent": ".", "name": "Dup", "state": {}}},
		},
		"spawn_and_changed": {
			"removed": ["a_2"], "changed": {"clash_c": {"set": {"open": true}}},
			"spawned": {"clash_c": {"scene": prop_tscn, "parent": ".", "name": "ClashC", "state": {}}},
		},
		"spawn_and_removed": {
			"removed": ["clash_r", "a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {"clash_r": {"scene": prop_tscn, "parent": ".", "name": "ClashR", "state": {}}},
		},
		"path_name_clash": {
			"removed": ["a_2"], "changed": {"a_1": {"set": {"open": true}}},
			"spawned": {
				"c1": {"scene": prop_tscn, "parent": "Props", "name": "Crate", "state": {}},
				"c2": {"scene": prop_tscn, "parent": "Props", "name": "Crate", "state": {}},
				"child": {"scene": prop_tscn, "parent": "Props/Crate", "name": "Child", "state": {}},
			},
		},
	}
	for case_name: String in bad_diffs:
		var w := _build_test_world(prop_packed)
		root.add_child(w)
		var ws := WorldState.new()
		ws.allow_scene(prop_tscn)
		ws.allow_scene(not_scene_path)
		ws.allow_scene(no_methods_path)
		ws.capture_baseline(w)
		var before := _snapshot_world(w)
		var res := ws.apply_diff(w, bad_diffs[case_name])
		var after := _snapshot_world(w)
		atomic_cases[case_name] = {
			"ok": res["ok"], "code": res.get("code", ""),
			"untouched": WorldState._variants_equal(before, after),
		}
		w.queue_free()

	# Defect 4: two spawned crates with the same name under one parent, each holding a spawned child.
	var w_crates_a := _build_test_world(prop_packed)
	root.add_child(w_crates_a)
	var ws_ca := WorldState.new()
	ws_ca.allow_scene(prop_tscn)
	ws_ca.capture_baseline(w_crates_a)
	var crate_1 := _make_prop(prop_packed, "Crate", "crate_1", "first_crate", Vector3(1.0, 0.0, 2.0))
	var crate_2 := _make_prop(prop_packed, "Crate", "crate_2", "second_crate", Vector3(3.0, 0.0, 2.0))
	w_crates_a.get_node(^"Props").add_child(crate_1, true)
	w_crates_a.get_node(^"Props").add_child(crate_2, true)
	var inner_1 := _make_prop(prop_packed, "Loot", "inner_1", "in_first", Vector3(0.0, 0.5, 0.0))
	var inner_2 := _make_prop(prop_packed, "Loot", "inner_2", "in_second", Vector3(0.0, 0.5, 0.0))
	crate_1.add_child(inner_1, true)
	crate_2.add_child(inner_2, true)

	var crates_diff: Dictionary = ws_ca.capture_diff(w_crates_a)["diff"]
	# Explicitly force both crates to carry the identical authored name "Crate" in the saved diff so Godot must rename
	# the second one during apply_diff while its child still follows parent_id.
	crates_diff["spawned"]["crate_1"]["name"] = "Crate"
	crates_diff["spawned"]["crate_2"]["name"] = "Crate"
	var snap_crates_a := _snapshot_by_parent_id(w_crates_a)

	var sf := SaveFile.new()
	var crates_path := work_dir.path_join("dup_crates.aaasave")
	sf.save_file(crates_path, {"world": crates_diff}, {"time": 1700004000, "play_time": 10.0, "label": "Dup Crates"})
	var loaded_crates := sf.load_file(crates_path, false)

	var w_crates_b := _build_test_world(prop_packed)
	root.add_child(w_crates_b)
	var ws_cb := WorldState.new()
	ws_cb.allow_scene(prop_tscn)
	ws_cb.capture_baseline(w_crates_b)
	var crates_applied := ws_cb.apply_diff(w_crates_b, loaded_crates["sections"]["world"])
	var snap_crates_b := _snapshot_by_parent_id(w_crates_b)
	w_crates_a.queue_free()
	w_crates_b.queue_free()

	return {
		"removed_subtree": d1_results,
		"atomic_refusals": atomic_cases,
		"duplicate_names": {
			"applied_ok": crates_applied["ok"],
			"inner_1_parent_id": crates_diff["spawned"]["inner_1"].get("parent_id", ""),
			"inner_2_parent_id": crates_diff["spawned"]["inner_2"].get("parent_id", ""),
			"restored_inner_1_parent": snap_crates_b.get("inner_1", {}).get("parent_id", ""),
			"restored_inner_2_parent": snap_crates_b.get("inner_2", {}).get("parent_id", ""),
			"restored_matches": WorldState._variants_equal(snap_crates_a, snap_crates_b),
		},
	}


func _build_nested_world(prop_packed: PackedScene) -> Node3D:
	var w := Node3D.new()
	w.name = "NestedWorld"
	var survivor := _make_prop(prop_packed, "Survivor", "survivor", "stays", Vector3.ZERO)
	w.add_child(survivor)
	var parent_box := _make_prop(prop_packed, "ParentBox", "parent_box", "parent", Vector3(2.0, 0.0, 0.0))
	w.add_child(parent_box)
	var child_item := _make_prop(prop_packed, "ChildItem", "child_item", "child", Vector3(0.0, 1.0, 0.0))
	parent_box.add_child(child_item)
	var holder := Node3D.new()
	holder.name = "Holder"
	parent_box.add_child(holder)
	var grandchild := _make_prop(prop_packed, "GrandChild", "grandchild_item", "grandchild", Vector3(0.0, 2.0, 0.0))
	holder.add_child(grandchild)
	return w


func _snapshot_by_parent_id(w: Node3D) -> Dictionary:
	var out := {}
	var stack: Array[Node] = [w]
	while not stack.is_empty():
		var cur: Node = stack.pop_back()
		if cur.is_in_group(&"aaa_world_state"):
			var p := cur.get_parent()
			var pid := String(p.call(&"aaa_save_id")) if p != null and p.is_in_group(&"aaa_world_state") else String(w.get_path_to(p))
			out[cur.call(&"aaa_save_id")] = {"parent_id": pid, "state": cur.call(&"aaa_save_state")}
		for child in cur.get_children():
			stack.append(child)
	return out


func _check_scale_5000(work_dir: String) -> Dictionary:
	var count := 5000
	var script := GDScript.new()
	script.source_code = PROP_SCRIPT_SRC
	script.reload()
	var wa := Node3D.new()
	wa.name = "ScaleA"
	root.add_child(wa)
	var wb := Node3D.new()
	wb.name = "ScaleB"
	root.add_child(wb)
	for i in count:
		for w: Node3D in [wa, wb]:
			var n := Node3D.new()
			n.set_script(script)
			n.name = "N_%04d" % i
			n.set(&"save_id", "n_%04d" % i)
			n.position = Vector3(float(i % 100), 0.0, float(floori(i / 100.0)))
			w.add_child(n)
	var ws_a := WorldState.new()
	ws_a.capture_baseline(wa)
	var ws_b := WorldState.new()
	ws_b.capture_baseline(wb)
	for i in count:
		var n := wa.get_child(i)
		n.set(&"health", 10 + (i % 90))
		n.set(&"open", (i % 2) == 0)
		n.position = Vector3(float(i % 100) + 0.5, 1.25, float(floori(i / 100.0)) - 0.5)
	var sf := SaveFile.new()
	var path := work_dir.path_join("scale_5000.aaasave")
	var hdr := {"time": 1700003000, "play_time": 1234.0, "label": "Scale 5000"}
	var t0 := Time.get_ticks_usec()
	var save_res := sf.save_file(path, {"world": ws_a.capture_diff(wa)["diff"]}, hdr)
	var save_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var t1 := Time.get_ticks_usec()
	var load_res := sf.load_file(path, false)
	var apply_res := ws_b.apply_diff(wb, load_res["sections"]["world"])
	var load_ms := (Time.get_ticks_usec() - t1) / 1000.0
	var matched := 0
	for i in count:
		if WorldState._variants_equal(wa.get_child(i).call(&"aaa_save_state"), wb.get_child(i).call(&"aaa_save_state")):
			matched += 1
	wa.queue_free()
	wb.queue_free()
	return {"count": count, "matched": matched, "save_ok": save_res["ok"], "load_ok": load_res["ok"],
			"apply_ok": apply_res["ok"], "bytes": save_res.get("bytes", 0),
			"save_ms": snappedf(save_ms, 0.01), "load_ms": snappedf(load_ms, 0.01)}


func _run_fuzz(work_dir: String) -> Dictionary:
	var manifest: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(work_dir.path_join("fuzz/manifest.json")))
	var sf := SaveFile.new()
	sf.backup_count = 1
	var counts := {"trunc_refused": 0, "trunc_restored": 0, "flip_refused": 0, "flip_restored": 0}
	for kind: String in ["trunc", "flip"]:
		for p: String in manifest["truncations" if kind == "trunc" else "flips"]:
			if not sf.load_file(p, false)["ok"]:
				counts[kind + "_refused"] += 1
			var r := sf.load_file(p, true)
			if r["ok"] and r["used_backup"] and r["sections"]["all"]["int_max"] == 9223372036854775807:
				counts[kind + "_restored"] += 1
	var peak_before := OS.get_static_memory_peak_usage()
	var attacks := {}
	for name: String in manifest["attacks"]:
		var r := sf.load_file(manifest["attacks"][name], false)
		attacks[name] = {"ok": r["ok"], "code": r.get("code", "")}
	return {"trunc_total": manifest["truncations"].size(), "flip_total": manifest["flips"].size(),
			"trunc_refused": counts["trunc_refused"], "trunc_restored": counts["trunc_restored"],
			"flip_refused": counts["flip_refused"], "flip_restored": counts["flip_restored"],
			"attacks": attacks, "peak_delta_bytes": OS.get_static_memory_peak_usage() - peak_before}


func _make_prop_scene(path: String) -> String:
	var script := GDScript.new()
	script.source_code = PROP_SCRIPT_SRC
	script.reload()
	var node := Node3D.new()
	node.name = "Prop"
	node.set_script(script)
	node.add_to_group(&"aaa_world_state", true)
	var packed := PackedScene.new()
	packed.pack(node)
	ResourceSaver.save(packed, path)
	node.free()
	return path


func _make_prop(packed: PackedScene, node_name: String, id: String, label: String, pos: Vector3) -> Node3D:
	var n := packed.instantiate() as Node3D
	n.name = node_name
	n.set(&"save_id", id)
	n.set(&"label", label)
	n.position = pos
	return n


func _build_test_world(prop_packed: PackedScene) -> Node3D:
	var w := Node3D.new()
	w.name = "World"
	var props := Node3D.new()
	props.name = "Props"
	w.add_child(props)
	for i in range(1, 6):
		var n := _make_prop(prop_packed, "Authored_%d" % i, "a_%d" % i, "authored_%d" % i, Vector3(float(i), 0.0, 0.0))
		(w if i <= 3 else props).add_child(n)
	return w


func _snapshot_world(w: Node3D) -> Dictionary:
	var out := {}
	var stack: Array[Node] = [w]
	while not stack.is_empty():
		var cur: Node = stack.pop_back()
		if cur.is_in_group(&"aaa_world_state"):
			out[cur.call(&"aaa_save_id")] = {"path": String(w.get_path_to(cur)), "state": cur.call(&"aaa_save_state")}
		for child in cur.get_children():
			stack.append(child)
	return out


func _all_plain_variants() -> Dictionary:
	return {
		"nil": null, "bool_t": true, "bool_f": false, "int_zero": 0, "int_neg": -987654321,
		"int_max": 9223372036854775807, "int_min": -9223372036854775807 - 1, "int_big": 9007199254740993,
		"float_zero": 0.0, "float_pi": 3.141592653589793, "float_tiny": 1.25e-200, "float_huge": -1.75e250,
		"float_inf": INF, "float_ninf": -INF,
		"str_empty": "", "str_ascii": "hello save", "str_unicode": "Café naïve — 日本語 — Ελληνικά — кириллица — 🏔️",
		"string_name": &"spawn_point_01", "node_path": ^"World/Room/Door:open",
		"vec2": Vector2(-12.5, 34.25), "vec2i": Vector2i(-100000, 200000),
		"rect2": Rect2(1.5, -2.5, 100.25, 50.75), "rect2i": Rect2i(-10, 20, 300, 400),
		"vec3": Vector3(1.25, -2.5, 3.75), "vec3i": Vector3i(-500, 0, 999999),
		"xform2d": Transform2D(0.5, Vector2(12.0, -3.5)), "vec4": Vector4(0.25, -0.5, 0.75, 1.0),
		"vec4i": Vector4i(1, -2, 3, -4), "plane": Plane(0.0, 1.0, 0.0, 4.5),
		"quat": Quaternion(0.0, 0.70710678, 0.0, 0.70710678), "aabb": AABB(Vector3(-1, -2, -3), Vector3(4, 5, 6)),
		"basis": Basis.from_euler(Vector3(0.3, 1.1, -0.4)),
		"xform3d": Transform3D(Basis.from_euler(Vector3(0.2, -0.8, 0.5)), Vector3(10.5, 2.0, -7.25)),
		"projection": Projection.create_perspective(60.0, 16.0 / 9.0, 0.1, 500.0), "color": Color(0.25, 0.5, 0.75, 0.9),
		"nested": {"arr": [1, {"inner": [Vector3(1, 2, 3), {"k": "v", 7: "seven", Vector2i(1, 2): "pair"}]}], "e": [], "d": {}},
		"packed_byte": PackedByteArray([0, 1, 127, 128, 255]), "packed_byte_empty": PackedByteArray(),
		"packed_i32": PackedInt32Array([-2147483648, 0, 2147483647]),
		"packed_i64": PackedInt64Array([-9223372036854775807 - 1, 9007199254740993, 9223372036854775807]),
		"packed_f32": PackedFloat32Array([-3.5, 0.0, 1.25]), "packed_f64": PackedFloat64Array([-1e200, 0.0, 3.141592653589793]),
		"packed_str": PackedStringArray(["alpha", "", "日本語", "🏔️"]),
		"packed_v2": PackedVector2Array([Vector2(1, 2), Vector2(-3.5, 4.25)]),
		"packed_v3": PackedVector3Array([Vector3(1, 2, 3), Vector3(-4, 5, -6)]),
		"packed_col": PackedColorArray([Color(1, 0, 0, 1), Color(0, 0.5, 1, 0.25)]),
		"packed_v4": PackedVector4Array([Vector4(1, 2, 3, 4), Vector4(-1, -2, -3, -4)]),
	}


static func _find_bytes(haystack: PackedByteArray, needle: PackedByteArray) -> int:
	for i in range(haystack.size() - needle.size() + 1):
		var ok := true
		for j in needle.size():
			if haystack[i + j] != needle[j]:
				ok = false
				break
		if ok:
			return i
	return -1


static func _write_raw(path: String, bytes: PackedByteArray) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(bytes)
	f.close()
