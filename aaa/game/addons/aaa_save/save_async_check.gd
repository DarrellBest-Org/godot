extends SceneTree
## Headless verification harness for off-thread saving (`addons/aaa_save/save_job.gd` & `save_file.gd`):
##
##     godot --headless --path game --script res://addons/aaa_save/save_async_check.gd -- <work_dir> <mode> [arg]
##
## Modes:
##   main          Runs equivalence, live-mutation, queueing, thumbnail, cancellation and 20 MiB timing checks;
##                 prints one line "BUILD SAVE_ASYNC {json}".
##   kill_mid_save Saves a known good v1 file, queues 20 MiB async writes, prints "GOOD_SHA ..." and "KILL_NOW"
##                 so the parent test can SIGKILL the process mid-save.
##   quit_mid_save Saves a known good v1 file, starts a 20 MiB async save and calls `quit(0)` immediately.
##   verify_slot   Strictly loads `<work_dir>/<arg>` without backup fallback and prints "BUILD SAVE_ASYNC {json}".

const SaveFile := preload("res://addons/aaa_save/save_file.gd")
const SaveJob := preload("res://addons/aaa_save/save_job.gd")
const WorldState := preload("res://addons/aaa_save/world_state.gd")

var _quit_sf: SaveFile = null
static var _pinned_job: SaveJob = null


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() < 2:
		push_error("usage: save_async_check.gd -- <work_dir> <main|kill_mid_save|quit_mid_save|verify_slot> [arg]")
		quit(1)
		return
	var work_dir := args[0]
	var mode := args[1]
	DirAccess.make_dir_recursive_absolute(work_dir)
	match mode:
		"main":
			var report := await _run_main(work_dir)
			print("BUILD SAVE_ASYNC " + JSON.stringify(report))
			await process_frame
			quit(0)
		"kill_mid_save":
			await _run_kill_mid_save(work_dir)
		"quit_mid_save":
			_run_quit_mid_save(work_dir)
		"quit_pinned_mid_save":
			_run_quit_pinned_mid_save(work_dir)
		"verify_slot":
			if args.size() < 3:
				push_error("verify_slot requires filename argument")
				quit(1)
				return
			var rep := _run_verify_slot(work_dir.path_join(args[2]))
			print("BUILD SAVE_ASYNC " + JSON.stringify(rep))
			await process_frame
			quit(0)
		_:
			push_error("unknown mode: %s" % mode)
			quit(1)


func _run_main(work_dir: String) -> Dictionary:
	var eq := await _check_equivalence(work_dir)
	var mut := await _check_mutation_isolation(work_dir)
	var q := await _check_queue(work_dir)
	var thumb := await _check_thumbnail(work_dir)
	var det := await _check_detached_owner(work_dir)
	var bak := await _check_backup_integrity(work_dir)
	var can := await _check_cancel_and_drop(work_dir)
	var perf := await _check_perf_20mb(work_dir)
	return {
		"cpu_ms": perf["async_max_frame_ms"],
		"memory_bytes": perf["memory_bytes"],
		"load_ms": perf["load_ms"],
		"equivalence": eq,
		"packed_sections": _check_packed_sections(work_dir),
		"detached_cancel": _check_detached_cancel(work_dir),
		"shutdown_callbacks": _check_shutdown_callbacks(work_dir),
		"mutation": mut,
		"queue": q,
		"thumbnail": thumb,
		"detached_owner": det,
		"backup_integrity": bak,
		"cancel": can,
		"perf_20mb": perf,
	}


func _check_packed_sections(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var path := work_dir.path_join("packed.aaasave")
	# No worker can read the second payload until the main thread collects the first job.
	sf.save_file_async(work_dir.path_join("first.aaasave"), {"gen": 1})
	var bytes := PackedByteArray([7])
	var names := PackedStringArray(["before"])
	var job := sf.save_file_async(path, {"bytes": bytes, "names": names})
	var queued := job.is_queued()
	bytes[0] = 42
	names[0] = "after"
	job.wait()
	var loaded := sf.load_file(path, false)
	var sections: Dictionary = loaded.get("sections", {})
	var typed: Dictionary[String, PackedByteArray] = {"bytes": bytes}
	var typed_path := work_dir.path_join("typed.aaasave")
	var sync_path := work_dir.path_join("typed_sync.aaasave")
	var thumb := _make_pattern_image(16, 9, 1)
	var header: Dictionary[String, int] = {"time": 1735000000}
	var typed_job := sf.save_file_async(typed_path, typed, header, -1, thumb)
	typed_job.wait()
	var sync := sf.save_file(sync_path, typed, header, -1, thumb)
	var round_trip := sf.load_file(typed_path, false)
	return {
		"queued": queued, "saved": job.is_ok() and loaded["ok"],
		"byte": sections["bytes"][0] if loaded["ok"] else -1,
		"name": sections["names"][0] if loaded["ok"] else "",
		"typed_thumbnail": typed_job.is_ok() and sf.read_thumbnail(typed_path, false)["ok"] and typed.size() == 1,
		"typed_header_unchanged": header.size() == 1 and header["time"] == 1735000000,
		"async_dimensions": sf.read_header(typed_path, false).get("header", {}).get("thumbnail_size", []),
		"sync_dimensions": sf.read_header(sync_path, false).get("header", {}).get("thumbnail_size", []),
		"typed_bytes": round_trip.get("sections", {}).get("bytes") == PackedByteArray([42]),
		"typed_sync_matches": sync["ok"] and sync["sha256"] == typed_job.result.get("sha256"),
	}


func _check_detached_cancel(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var order: Array[int] = []
	var first := sf.save_file_async(work_dir.path_join("detached_first.aaasave"), {"gen": 1})
	var middle := sf.save_file_async(work_dir.path_join("detached_middle.aaasave"), {"gen": 2})
	var last := sf.save_file_async(work_dir.path_join("detached_last.aaasave"), {"gen": 3})
	first.finished.connect(func(_r: Dictionary) -> void: order.append(1))
	last.finished.connect(func(_r: Dictionary) -> void: order.append(3))
	sf = null
	middle.cancel()
	last.wait()
	var drained := first.is_done()
	first.wait()  # Collect even on regression so the next check starts with an empty registry.
	# Cancelling the only retained handle must also release its unobserved predecessor.
	var tail := _queue_two_and_drop_owner(work_dir.path_join("detached_tail.aaasave"))
	tail.cancel()
	return {
		"drained": drained, "order": order, "saved": first.is_ok() and last.is_ok(),
		"cancelled": middle.get_error_code() == "cancelled" and not FileAccess.file_exists(middle.path),
		"idle": SaveJob.active_task_count() == 0,
	}


func _check_shutdown_callbacks(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var retry := work_dir.path_join("retry.aaasave")
	var attempts: Array[SaveJob] = []
	var running := sf.save_file_async(work_dir.path_join("running.aaasave"), {"gen": 1})
	var queued := sf.save_file_async(work_dir.path_join("queued.aaasave"), {"gen": 2})
	var sibling := sf.save_file_async(work_dir.path_join("sibling.aaasave"), {"gen": 3})
	var observed: Array[String] = []
	var sync_codes: Array[String] = []
	var resubmit := func(_r: Dictionary) -> void:
		attempts.append(sf.save_file_async(retry, {"gen": 4}))
	queued.finished.connect(func(_r: Dictionary) -> void: observed.append(sibling.get_error_code()), CONNECT_ONE_SHOT)
	queued.finished.connect(resubmit, CONNECT_ONE_SHOT)
	running.finished.connect(resubmit, CONNECT_ONE_SHOT)
	running.finished.connect(func(_r: Dictionary) -> void:
		sync_codes.append(sf.save_file(retry, {"gen": 4}).get("code", "")), CONNECT_ONE_SHOT)
	sf.shutdown()
	var idle := not sf.has_pending_saves() and SaveJob.active_task_count() == 0
	var codes: Array[String] = []
	for job in attempts:
		codes.append(job.get_error_code())
	sf.wait_all()
	var wrote_retry := FileAccess.file_exists(retry)
	var next := sf.save_file_async(retry, {"gen": 5})
	next.wait()
	return {
		"idle": idle, "codes": codes, "wrote_retry": wrote_retry, "reusable": next.is_ok(),
		"finished": running.is_done() and queued.get_error_code() == "cancelled",
		"sibling_when_notified": observed,
		"sync_codes": sync_codes,
	}


func _check_equivalence(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	sf.game_version = "2.5.0"
	var uploads: Array[Dictionary] = []
	sf.cloud_upload_ready.connect(func(p: String, h: String, sz: int, hdr: Dictionary) -> void:
		uploads.append({"path": p, "sha256": h, "size": sz, "label": hdr["label"]}))
	var thumb := _make_pattern_image(320, 180, 1)
	var hdr := {"time": 1735000000, "play_time": 123.5, "label": "Equivalence — 日本語"}
	var secs_a := {
		"world": {"player": {"hp": 88, "pos": Vector3(1.5, 2.25, -3.75)}, "flags": [true, false, "ok"]},
		"chunks": {"a": _noise_bytes(11, 256, 256), "ids": PackedInt32Array([10, 20, -30, 40])},
	}
	var secs_reordered := {
		"chunks": {"ids": PackedInt32Array([10, 20, -30, 40]), "a": _noise_bytes(11, 256, 256)},
		"world": {"flags": [true, false, "ok"], "player": {"pos": Vector3(1.5, 2.25, -3.75), "hp": 88}},
	}
	var p_sync := work_dir.path_join("eq_sync.aaasave")
	var p_async := work_dir.path_join("eq_async.aaasave")
	var p_reord := work_dir.path_join("eq_reord.aaasave")

	var sync_res := sf.save_file(p_sync, secs_a, hdr, -1, thumb)
	var finished_calls: Array[Dictionary] = []
	var job1 := sf.save_file_async(p_async, secs_a, hdr, -1, thumb)
	job1.finished.connect(func(r: Dictionary) -> void: finished_calls.append(r))
	while not job1.is_done():
		await process_frame
		sf.poll_async()

	var job2 := sf.save_file_async(p_reord, secs_reordered, hdr, -1, thumb)
	var res2 := job2.wait()
	var sync_bytes := FileAccess.get_file_as_bytes(p_sync)
	var async_bytes := FileAccess.get_file_as_bytes(p_async)
	var reord_bytes := FileAccess.get_file_as_bytes(p_reord)
	var loaded := sf.load_file(p_async, false)
	return {
		"sync_ok": sync_res["ok"],
		"async_ok": job1.is_ok(),
		"reord_ok": bool(res2.get("ok", false)),
		"sync_sha": sync_res.get("sha256", ""),
		"async_sha": job1.result.get("sha256", ""),
		"reord_sha": res2.get("sha256", ""),
		"bytes_identical": sync_bytes == async_bytes and async_bytes == reord_bytes,
		"finished_emitted": finished_calls.size() == 1 and bool(finished_calls[0].get("ok", false)),
		"upload_count": uploads.size(),
		"loaded_matches": loaded["ok"] and WorldState._variants_equal(loaded["sections"]["world"], secs_a["world"]),
	}


func _check_mutation_isolation(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	sf.game_version = "1.0.0"
	var blob := _noise_bytes(21, 2048, 2048)  # 4 MiB
	var ids := _noise_bytes(22, 1024, 1024).to_int32_array()  # 1 MiB
	var orig_b0 := blob[0]
	var orig_id0 := ids[0]
	var secs := {
		"world": {"player": {"hp": 100, "name": "original"}, "log": ["a", "b"]},
		"chunks": {"blob": blob, "ids": ids, "extra": _noise_bytes(23, 2048, 2048)},
	}
	var hdr := {"time": 1735000100, "play_time": 45.0, "label": "Original State"}
	var thumb := _make_pattern_image(320, 180, 2)
	var thumb_ref := thumb.duplicate() as Image

	var p_ref := work_dir.path_join("mut_ref.aaasave")
	var p_async := work_dir.path_join("mut_async.aaasave")
	var ref_res := sf.save_file(p_ref, secs, hdr, -1, thumb)

	var job := sf.save_file_async(p_async, secs, hdr, -1, thumb)
	var running_during_mutation := job.is_running()
	# Mutate every mutable container, CoW packed array, Image thumbnail, header, and SaveFile config immediately.
	(secs["world"]["player"] as Dictionary)["hp"] = -999
	(secs["world"]["player"] as Dictionary)["name"] = "MUTATED"
	(secs["world"]["log"] as Array).append("mutated_entry")
	secs["world"]["injected"] = 12345
	blob[0] = (orig_b0 + 77) & 0xFF
	blob[blob.size() - 1] ^= 0xFF
	ids[0] = orig_id0 ^ 0x55AA55
	secs["chunks"]["blob"] = blob
	secs["chunks"]["ids"] = ids
	thumb.fill(Color(1.0, 0.0, 0.0, 1.0))
	hdr["label"] = "MUTATED HEADER"
	sf.game_version = "9.9.9"

	var mut_frames := 0
	while not job.is_done():
		await process_frame
		(secs["world"]["player"] as Dictionary)["hp"] -= 1
		mut_frames += 1
		sf.poll_async()

	var ref_bytes := FileAccess.get_file_as_bytes(p_ref)
	var async_bytes := FileAccess.get_file_as_bytes(p_async)
	var thumb_read := sf.read_thumbnail(p_async, false)
	var thumb_diff: int = _max_pixel_diff(thumb_ref, thumb_read["image"] as Image) if thumb_read["ok"] else 999
	var live_mutated: bool = (
		int(secs["world"]["player"]["hp"]) < -999
		and (secs["chunks"]["blob"] as PackedByteArray)[0] != orig_b0
		and (secs["chunks"]["ids"] as PackedInt32Array)[0] != orig_id0
		and thumb.get_pixel(0, 0).is_equal_approx(Color(1.0, 0.0, 0.0, 1.0))
	)
	return {
		"ref_ok": ref_res["ok"],
		"async_ok": job.is_ok(),
		"running_during_mutation": running_during_mutation,
		"mut_frames": mut_frames,
		"bytes_identical": ref_bytes == async_bytes,
		"sha_match": SaveFile.file_sha256(p_ref) == SaveFile.file_sha256(p_async),
		"thumb_exact": thumb_read["ok"] and thumb_diff == 0,
		"live_mutated": live_mutated,
	}


func _check_queue(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	sf.backup_count = 2
	var finish_order: Array[String] = []
	var upload_shas: Array[String] = []
	sf.cloud_upload_ready.connect(func(_p: String, h: String, _sz: int, _hdr: Dictionary) -> void:
		upload_shas.append(h))

	var path := work_dir.path_join("queue_same.aaasave")
	var d1 := {"meta": {"gen": 1}, "payload": _noise_bytes(31, 2048, 2048)}
	var d2 := {"meta": {"gen": 2}, "payload": _noise_bytes(32, 2048, 2048)}
	var t1 := _make_pattern_image(160, 90, 3)
	var t2 := _make_pattern_image(160, 90, 4)

	var job1 := sf.save_file_async(path, d1, {"time": 1735000201, "play_time": 10.0, "label": "Gen 1"}, -1, t1)
	var job2 := sf.save_file_async(path, d2, {"time": 1735000202, "play_time": 20.0, "label": "Gen 2"}, -1, t2)
	var j1_running := job1.is_running()
	var j2_queued := job2.is_queued()
	var pending_after_submit := sf.pending_save_count()

	job1.finished.connect(func(_r: Dictionary) -> void: finish_order.append("job1"))
	job2.finished.connect(func(_r: Dictionary) -> void: finish_order.append("job2"))
	while sf.has_pending_saves():
		await process_frame
		sf.poll_async()

	var loaded_primary := sf.load_file(path, false)
	var loaded_bak1 := sf.load_file(SaveFile.backup_path(path, 1), false)
	var thumb_primary := sf.read_thumbnail(path, false)
	var thumb_bak1 := sf.read_thumbnail(SaveFile.backup_path(path, 1), false)

	# Second queue check: two different paths, calling wait() directly on the second job drains the first in order.
	var pa := work_dir.path_join("queue_a.aaasave")
	var pb := work_dir.path_join("queue_b.aaasave")
	var two_order: Array[String] = []
	var ja := sf.save_file_async(pa, {"id": "A", "buf": _noise_bytes(33, 1024, 1024)}, {"time": 1735000210, "label": "A"})
	var jb := sf.save_file_async(pb, {"id": "B", "buf": _noise_bytes(34, 1024, 1024)}, {"time": 1735000211, "label": "B"})
	ja.finished.connect(func(_r: Dictionary) -> void: two_order.append("A"))
	jb.finished.connect(func(_r: Dictionary) -> void: two_order.append("B"))
	var rb := jb.wait()
	var la := sf.load_file(pa, false)
	var lb := sf.load_file(pb, false)
	# Third queue check: cancelling a middle queued job directly removes it immediately from pending_save_count().
	var pm := work_dir.path_join("queue_mid_cancel.aaasave")
	var mid_order: Array[String] = []
	var jm1 := sf.save_file_async(pm, {"meta": {"gen": 1}, "buf": _noise_bytes(35, 2048, 2048)}, {"time": 1735000221, "label": "M1"})
	var jm2 := sf.save_file_async(pm, {"meta": {"gen": 2}, "buf": _noise_bytes(36, 1024, 1024)}, {"time": 1735000222, "label": "M2"})
	var jm3 := sf.save_file_async(pm, {"meta": {"gen": 3}, "buf": _noise_bytes(37, 1024, 1024)}, {"time": 1735000223, "label": "M3"})
	jm1.finished.connect(func(_r: Dictionary) -> void: mid_order.append("j1"))
	jm3.finished.connect(func(_r: Dictionary) -> void: mid_order.append("j3"))
	jm2.cancel()
	var pending_after_mid_cancel := sf.pending_save_count()
	while sf.has_pending_saves():
		await process_frame
		sf.poll_async()
	var lm_primary := sf.load_file(pm, false)
	var lm_bak1 := sf.load_file(SaveFile.backup_path(pm, 1), false)

	return {
		"j1_running": j1_running,
		"j2_queued": j2_queued,
		"pending_after_submit": pending_after_submit,
		"pending_after_done": sf.pending_save_count(),
		"j1_ok": job1.is_ok(),
		"j2_ok": job2.is_ok(),
		"finish_order": finish_order,
		"upload_matches_jobs": upload_shas.size() >= 2 and upload_shas[0] == job1.result["sha256"] and upload_shas[1] == job2.result["sha256"],
		"primary_gen": loaded_primary["sections"]["meta"]["gen"] if loaded_primary["ok"] else -1,
		"backup1_gen": loaded_bak1["sections"]["meta"]["gen"] if loaded_bak1["ok"] else -1,
		"primary_thumb_exact": thumb_primary["ok"] and _max_pixel_diff(t2, thumb_primary["image"] as Image) == 0,
		"backup1_thumb_exact": thumb_bak1["ok"] and _max_pixel_diff(t1, thumb_bak1["image"] as Image) == 0,
		"two_paths_ok": ja.is_ok() and bool(rb.get("ok", false)) and two_order == ["A", "B"] and la["ok"] and lb["ok"] and la["sections"]["id"] == "A" and lb["sections"]["id"] == "B",
		"pending_after_mid_cancel": pending_after_mid_cancel,
		"mid_cancel_code": jm2.get_error_code(),
		"mid_cancel_order": mid_order,
		"mid_primary_gen": lm_primary["sections"]["meta"]["gen"] if lm_primary["ok"] else -1,
		"mid_bak1_gen": lm_bak1["sections"]["meta"]["gen"] if lm_bak1["ok"] else -1,
	}


func _check_thumbnail(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var orig := _make_pattern_image(320, 180, 7)
	var path := work_dir.path_join("thumb.aaasave")
	var job := sf.save_file_async(path, {"state": {"level": 5}}, {"time": 1735000300, "play_time": 12.0, "label": "Thumb"}, -1, orig)
	job.wait()

	var hdr := sf.read_header(path, false)
	var r_thumb := sf.read_thumbnail(path, false)
	var loaded := sf.load_file(path, false)
	var ex_thumb := SaveFile.extract_thumbnail(loaded)

	var empty_job := sf.save_file_async(work_dir.path_join("bad_thumb.aaasave"), {"s": {}}, {"time": 1735000301}, -1, Image.new())
	var reserved_job := sf.save_file_async(work_dir.path_join("bad_res.aaasave"), {SaveFile.THUMBNAIL_SECTION: {}}, {"time": 1735000302}, -1, orig)
	var no_thumb_path := work_dir.path_join("no_thumb.aaasave")
	sf.save_file(no_thumb_path, {"s": {"v": 1}}, {"time": 1735000303})
	var missing_thumb := sf.read_thumbnail(no_thumb_path, false)

	# Stale backup thumbnail guard: gen=1 has a thumbnail (.bak.1), gen=2 is intact without a thumbnail (primary).
	var stale_path := work_dir.path_join("thumb_stale.aaasave")
	sf.save_file(stale_path, {"meta": {"gen": 1}}, {"time": 1735000310, "label": "With Thumb"}, -1, orig)
	sf.save_file(stale_path, {"meta": {"gen": 2}}, {"time": 1735000311, "label": "No Thumb"}, -1, null)
	var intact_no_thumb := sf.read_thumbnail(stale_path, true)

	# Corrupt primary -> fallback MUST recover gen=1's thumbnail from .bak.1.
	var damaged := FileAccess.get_file_as_bytes(stale_path)
	damaged[0] ^= 0xFF
	var f_dmg := FileAccess.open(stale_path, FileAccess.WRITE)
	f_dmg.store_buffer(damaged)
	f_dmg.close()
	var corrupt_fallback := sf.read_thumbnail(stale_path, true)
	return {
		"saved_ok": job.is_ok(),
		"header_size": hdr.get("header", {}).get("thumbnail_size", []),
		"read_thumb_ok": r_thumb["ok"],
		"read_thumb_size": [int((r_thumb["size"] as Vector2i).x), int((r_thumb["size"] as Vector2i).y)] if r_thumb["ok"] else [],
		"read_max_diff": _max_pixel_diff(orig, r_thumb["image"] as Image) if r_thumb["ok"] else 999,
		"extract_ok": ex_thumb["ok"],
		"extract_max_diff": _max_pixel_diff(orig, ex_thumb["image"] as Image) if ex_thumb["ok"] else 999,
		"empty_thumb_code": empty_job.get_error_code(),
		"reserved_section_code": reserved_job.get_error_code(),
		"no_thumb_code": missing_thumb.get("code", ""),
		"intact_no_thumb_ok": intact_no_thumb["ok"],
		"intact_no_thumb_code": intact_no_thumb.get("code", ""),
		"intact_no_thumb_used_backup": bool(intact_no_thumb.get("used_backup", false)),
		"corrupt_fallback_ok": corrupt_fallback["ok"],
		"corrupt_fallback_used_backup": bool(corrupt_fallback.get("used_backup", false)),
		"corrupt_fallback_index": int(corrupt_fallback.get("backup_index", 0)),
		"corrupt_fallback_diff": _max_pixel_diff(orig, corrupt_fallback["image"] as Image) if corrupt_fallback["ok"] else 999,
	}


func _check_detached_owner(work_dir: String) -> Dictionary:
	# 1. Dropping a temporary SaveFile while keeping the returned AaaSaveJob must NOT abort the save.
	var p_single := work_dir.path_join("detached_single.aaasave")
	var p_ref := work_dir.path_join("detached_ref.aaasave")
	var secs := {"meta": {"gen": 7}, "blob": _noise_bytes(81, 2048, 2048)}
	var hdr := {"time": 1735000350, "play_time": 15.0, "label": "Detached Single"}
	var thumb := _make_pattern_image(160, 90, 15)
	SaveFile.new().save_file(p_ref, secs, hdr, -1, thumb)

	var job := SaveFile.new().save_file_async(p_single, secs, hdr, -1, thumb)
	var single_running := job.is_running()
	var single_finished := [false]
	job.finished.connect(func(r: Dictionary) -> void: single_finished[0] = bool(r.get("ok", false)))
	while not job.is_done():
		await process_frame
		job.poll()

	# 2. Dropping SaveFile AND job1 while holding only queued job2 must still finish job1 then job2 in FIFO order.
	var p_chain := work_dir.path_join("detached_chain.aaasave")
	var job2 := _queue_two_and_drop_owner(p_chain)
	var chain_queued := job2.is_queued()
	var chain_res := job2.wait()
	var sf_verify := SaveFile.new()
	var chain_primary := sf_verify.load_file(p_chain, false)
	var chain_bak1 := sf_verify.load_file(SaveFile.backup_path(p_chain, 1), false)
	return {
		"single_running": single_running,
		"single_ok": job.is_ok(),
		"single_finished": single_finished[0],
		"single_bytes_match": SaveFile.file_sha256(p_single) == SaveFile.file_sha256(p_ref),
		"chain_queued": chain_queued,
		"chain_ok": bool(chain_res.get("ok", false)) and job2.is_ok(),
		"chain_primary_gen": chain_primary["sections"]["meta"]["gen"] if chain_primary["ok"] else -1,
		"chain_bak1_gen": chain_bak1["sections"]["meta"]["gen"] if chain_bak1["ok"] else -1,
	}


func _queue_two_and_drop_owner(path: String) -> SaveJob:
	var sf := SaveFile.new()
	sf.backup_count = 2
	var _j1 := sf.save_file_async(path, {"meta": {"gen": 1}, "buf": _noise_bytes(82, 1024, 1024)}, {"time": 1735000361, "label": "C1"})
	return sf.save_file_async(path, {"meta": {"gen": 2}, "buf": _noise_bytes(83, 1024, 1024)}, {"time": 1735000362, "label": "C2"})


func _check_backup_integrity(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	sf.backup_count = 2
	var path := work_dir.path_join("bak_ring.aaasave")
	for gen in range(1, 4):
		sf.save_file(path, {"meta": {"gen": gen}, "buf": _noise_bytes(90 + gen, 512, 512)}, {"time": 1735000370 + gen, "label": "G%d" % gen})
	var bak1 := SaveFile.backup_path(path, 1)
	var bak2 := SaveFile.backup_path(path, 2)
	var sha_p := SaveFile.file_sha256(path)
	var sha_b1 := SaveFile.file_sha256(bak1)
	var sha_b2 := SaveFile.file_sha256(bak2)

	# Build a gen=4 container and trigger cancel right after .tmp and .bak.1.tmp have both been written/flushed.
	var built := SaveFile._build_container_cfg(
		{"meta": {"gen": 4}, "buf": _noise_bytes(94, 512, 512)},
		{"time": 1735000374, "label": "G4 Cancelled"}, 1, sf.game_version, sf.compression_codec,
		sf.max_header_bytes, sf.max_section_bytes
	)
	var cancel_state := {"bak_checks": 0}
	var bak1_tmp := bak1 + ".tmp"
	var cancel_right_before_commit := func() -> bool:
		if FileAccess.file_exists(bak1_tmp):
			cancel_state["bak_checks"] = int(cancel_state["bak_checks"]) + 1
			return int(cancel_state["bak_checks"]) >= 2
		return false
	var commit_res := SaveFile._commit_container_cfg(
		path, built["bytes"] as PackedByteArray, 2, sf.max_header_bytes, sf.max_section_bytes, cancel_right_before_commit
	)

	# Missing source during chunked backup copy must fail cleanly without creating a 0-byte file.
	var missing_dst := work_dir.path_join("missing_copy.tmp")
	var copy_err := SaveFile._copy_file_chunked(work_dir.path_join("does_not_exist.aaasave"), missing_dst, Callable())

	# Explicit shutdown() cancels and joins an in-flight save while preserving the entire backup ring.
	var big := _build_20mb_world(95)
	var _j_shut := sf.save_file_async(path, big, {"time": 1735000375, "label": "Shutdown"})
	sf.shutdown()
	return {
		"seen_bak_tmp": int(cancel_state["bak_checks"]) >= 2,
		"commit_cancel_code": commit_res.get("code", ""),
		"ring_preserved": SaveFile.file_sha256(path) == sha_p and SaveFile.file_sha256(bak1) == sha_b1 and SaveFile.file_sha256(bak2) == sha_b2,
		"temps_cleaned": not FileAccess.file_exists(SaveFile.temp_path(path)) and not FileAccess.file_exists(bak1_tmp),
		"copy_missing_code": copy_err.get("code", ""),
		"copy_missing_no_file": not FileAccess.file_exists(missing_dst),
		"shutdown_idle": not sf.has_pending_saves() and sf.pending_save_count() == 0,
	}


func _check_cancel_and_drop(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var path := work_dir.path_join("cancel_slot.aaasave")
	var v1 := sf.save_file(path, {"meta": {"gen": 1}}, {"time": 1735000400, "label": "Stable v1"})
	var v1_sha: String = v1["sha256"]
	var big := _build_20mb_world(41)

	var j_active := sf.save_file_async(path, big, {"time": 1735000401, "label": "Cancel v2"})
	var j_queued := sf.save_file_async(path, big, {"time": 1735000402, "label": "Cancel v3"})
	var cancelled_count := sf.cancel_pending()
	while sf.has_pending_saves():
		await process_frame
		sf.poll_async()
	var after_cancel := sf.load_file(path, false)

	# Drop SaveFile and AaaSaveJob while an async save is in flight: static registry must cancel & join cleanly.
	var drop_path := work_dir.path_join("drop_slot.aaasave")
	var drop_v1 := sf.save_file(drop_path, {"meta": {"gen": 1}}, {"time": 1735000410, "label": "Drop v1"})
	var drop_v1_sha: String = drop_v1["sha256"]
	_start_and_drop_save(drop_path, big)
	var active_after_drop := SaveJob.active_task_count()
	var guard_after_drop := root.get_node_or_null(^"_AaaSaveShutdownGuard") != null
	await process_frame
	var after_drop := sf.load_file(drop_path, false)
	return {
		"cancelled_count": cancelled_count,
		"queued_code": j_queued.get_error_code(),
		"active_code": j_active.get_error_code(),
		"after_cancel_ok": after_cancel["ok"],
		"after_cancel_gen": after_cancel["sections"]["meta"]["gen"] if after_cancel["ok"] else -1,
		"after_cancel_sha_preserved": after_cancel["ok"] and after_cancel["sha256"] == v1_sha,
		"cancel_tmp_exists": FileAccess.file_exists(SaveFile.temp_path(path)),
		"active_after_drop": active_after_drop,
		"guard_after_drop": guard_after_drop,
		"after_drop_ok": after_drop["ok"],
		"after_drop_sha_preserved": after_drop["ok"] and after_drop["sha256"] == drop_v1_sha,
		"drop_tmp_exists": FileAccess.file_exists(SaveFile.temp_path(drop_path)),
	}


func _start_and_drop_save(path: String, big: Dictionary) -> void:
	var transient := SaveFile.new()
	var _job := transient.save_file_async(path, big, {"time": 1735000411, "label": "Dropped"})


func _check_perf_20mb(work_dir: String) -> Dictionary:
	var sf := SaveFile.new()
	var world := _build_20mb_world(50)
	var thumb := _make_pattern_image(320, 180, 9)
	var hdr := {"time": 1735000500, "play_time": 7200.0, "label": "20 MiB World"}
	var p_sync := work_dir.path_join("world_20mb_sync.aaasave")
	var p_async := work_dir.path_join("world_20mb_async.aaasave")

	# Measure raw size independently by summing known bulk buffers.
	var raw_bytes := 0
	for k: String in ["terrain_0", "terrain_1", "terrain_2", "terrain_3", "nav_grid"]:
		raw_bytes += (world[k] as PackedByteArray).size()
	raw_bytes += (world["entity_ids"] as PackedInt64Array).size() * 8
	raw_bytes += (world["entity_flags"] as PackedInt32Array).size() * 4

	# --- After: async save_file_async frame times (run first so peak memory reflects async save) ---
	var mem_before := OS.get_static_memory_usage()
	var peak_before := OS.get_static_memory_peak_usage()
	var mem_during_peak := mem_before
	var async_frames := PackedFloat64Array()
	var idle_max_ms := 0.0
	for _i in 5:
		await process_frame
		var t0 := Time.get_ticks_usec()
		sf.poll_async()
		var dt := (Time.get_ticks_usec() - t0) / 1000.0
		async_frames.append(dt)
		idle_max_ms = maxf(idle_max_ms, dt)

	await process_frame
	var ta0 := Time.get_ticks_usec()
	var job := sf.save_file_async(p_async, world, hdr, -1, thumb)
	var submit_ms := (Time.get_ticks_usec() - ta0) / 1000.0
	async_frames.append(submit_ms)
	mem_during_peak = maxi(mem_during_peak, OS.get_static_memory_usage())

	var poll_max_ms := 0.0
	var in_flight_poll_max_ms := 0.0
	var completion_ms := 0.0
	var in_flight_frames := 0
	while not job.is_done():
		await process_frame
		var tp0 := Time.get_ticks_usec()
		var done_now := sf.poll_async()
		var dt := (Time.get_ticks_usec() - tp0) / 1000.0
		async_frames.append(dt)
		poll_max_ms = maxf(poll_max_ms, dt)
		if done_now > 0:
			completion_ms = dt
		else:
			in_flight_poll_max_ms = maxf(in_flight_poll_max_ms, dt)
		mem_during_peak = maxi(mem_during_peak, OS.get_static_memory_usage())
		in_flight_frames += 1

	for _i in 5:
		await process_frame
		var t0 := Time.get_ticks_usec()
		sf.poll_async()
		var dt := (Time.get_ticks_usec() - t0) / 1000.0
		async_frames.append(dt)
		idle_max_ms = maxf(idle_max_ms, dt)

	var mem_after := OS.get_static_memory_usage()
	var peak_delta := maxi(maxi(0, OS.get_static_memory_peak_usage() - peak_before), maxi(0, mem_during_peak - mem_before))
	var retained_delta := maxi(0, mem_after - mem_before)

	# --- Before: blocking save_file frame times ---
	var sync_frames := PackedFloat64Array()
	for _i in 5:
		await process_frame
		var t0 := Time.get_ticks_usec()
		sf.poll_async()
		sync_frames.append((Time.get_ticks_usec() - t0) / 1000.0)
	await process_frame
	var ts0 := Time.get_ticks_usec()
	var sync_res := sf.save_file(p_sync, world, hdr, -1, thumb)
	sync_frames.append((Time.get_ticks_usec() - ts0) / 1000.0)
	for _i in 5:
		await process_frame
		var t0 := Time.get_ticks_usec()
		sf.poll_async()
		sync_frames.append((Time.get_ticks_usec() - t0) / 1000.0)

	# --- Load timing and fast thumbnail read ---
	var tl0 := Time.get_ticks_usec()
	var loaded := sf.load_file(p_async, false)
	var load_ms := (Time.get_ticks_usec() - tl0) / 1000.0

	var tt0 := Time.get_ticks_usec()
	var thumb_only := sf.read_thumbnail(p_async, false)
	var read_thumb_ms := (Time.get_ticks_usec() - tt0) / 1000.0

	# Render before/after frame-time debug chart.
	var chart_img := SaveJob.render_frame_time_chart(sync_frames, async_frames, 2.0, 800, 360)
	var chart_path := work_dir.path_join("frame_times.png")
	var chart_err := chart_img.save_png(chart_path)

	# Detached large Dictionary tree handoff (`clone_sections = false`, e.g. AaaWorldState.capture_diff()): O(1) submit.
	var big_dict := {}
	for i in 5000:
		big_dict["e_%04d" % i] = {"hp": 50 + (i % 50), "pos": Vector3(float(i), 0.5, -float(i)), "open": (i % 2) == 0}
	var p_dict_sync := work_dir.path_join("dict_5000_sync.aaasave")
	var p_dict_async := work_dir.path_join("dict_5000_async.aaasave")
	var dhdr := {"time": 1735000510, "play_time": 100.0, "label": "5000 Entity Dicts"}
	sf.save_file(p_dict_sync, {"world": big_dict}, dhdr)
	var td0 := Time.get_ticks_usec()
	var dict_job := sf.save_file_async(p_dict_async, {"world": big_dict}, dhdr, -1, null, false)
	var dict_submit_ms := (Time.get_ticks_usec() - td0) / 1000.0
	dict_job.wait()

	var sync_max := _max_f64(sync_frames)
	var async_max := _max_f64(async_frames)
	var max_phase := "idle"
	if submit_ms >= async_max - 1e-6:
		max_phase = "submit"
	elif completion_ms >= async_max - 1e-6:
		max_phase = "complete"
	elif in_flight_poll_max_ms >= async_max - 1e-6:
		max_phase = "in_flight_poll"
	var loaded_matches: bool = (
		loaded["ok"]
		and (loaded["sections"]["terrain_0"] as PackedByteArray) == (world["terrain_0"] as PackedByteArray)
		and (loaded["sections"]["entity_ids"] as PackedInt64Array) == (world["entity_ids"] as PackedInt64Array)
		and WorldState._variants_equal(loaded["sections"]["world"], world["world"])
	)
	return {
		"raw_bytes": raw_bytes,
		"disk_bytes": int(job.result.get("bytes", 0)),
		"sync_ok": sync_res["ok"],
		"async_ok": job.is_ok(),
		"bytes_identical": SaveFile.file_sha256(p_sync) == SaveFile.file_sha256(p_async),
		"sync_max_frame_ms": snappedf(sync_max, 0.001),
		"async_max_frame_ms": snappedf(async_max, 0.001),
		"max_frame_phase": max_phase,
		"idle_max_ms": snappedf(idle_max_ms, 0.001),
		"snapshot_ms": snappedf(job.snapshot_ms, 0.001),
		"submit_ms": snappedf(submit_ms, 0.001),
		"poll_max_ms": snappedf(poll_max_ms, 0.001),
		"in_flight_poll_max_ms": snappedf(in_flight_poll_max_ms, 0.001),
		"completion_ms": snappedf(completion_ms, 0.001),
		"worker_ms": snappedf(job.worker_ms, 0.001),
		"encode_ms": snappedf(job.encode_ms, 0.001),
		"io_ms": snappedf(job.io_ms, 0.001),
		"total_ms": snappedf(job.total_ms, 0.001),
		"in_flight_frames": in_flight_frames,
		"load_ok": loaded["ok"],
		"loaded_matches": loaded_matches,
		"load_ms": snappedf(load_ms, 0.001),
		"read_thumb_ok": thumb_only["ok"],
		"read_thumb_ms": snappedf(read_thumb_ms, 0.001),
		"memory_bytes": peak_delta,
		"retained_memory_bytes": retained_delta,
		"sync_frame_ms": _to_plain_array(sync_frames),
		"async_frame_ms": _to_plain_array(async_frames),
		"chart_saved": chart_err == OK and FileAccess.file_exists(chart_path),
		"chart_size": [chart_img.get_width(), chart_img.get_height()],
		"dict_handoff_ok": dict_job.is_ok() and SaveFile.file_sha256(p_dict_sync) == SaveFile.file_sha256(p_dict_async),
		"dict_handoff_submit_ms": snappedf(dict_submit_ms, 0.001),
		"idle_after_perf": SaveJob.active_task_count() == 0 and root.get_node_or_null(^"_AaaSaveShutdownGuard") == null,
	}


func _run_kill_mid_save(work_dir: String) -> void:
	var sf := SaveFile.new()
	var path := work_dir.path_join("kill_slot.aaasave")
	var thumb := _make_pattern_image(160, 90, 12)
	var v1 := sf.save_file(path, {"meta": {"gen": 1}}, {"time": 1735000600, "label": "Last Good Save"}, -1, thumb)
	_write_marker(work_dir.path_join("kill_ready.json"), JSON.stringify({"good_sha": v1["sha256"]}))
	var big := _build_20mb_world(60)
	for gen in range(2, 5):
		var d := big.duplicate(false)
		d["meta"] = {"gen": gen}
		sf.save_file_async(path, d, {"time": 1735000600 + gen, "label": "In Flight %d" % gen}, -1, thumb)
	_write_marker(work_dir.path_join("kill_now.flag"), "1")
	print("KILL_NOW")
	while sf.has_pending_saves():
		await process_frame
		sf.poll_async()
	print("UNEXPECTED_COMPLETE")
	quit(0)


func _run_quit_mid_save(work_dir: String) -> void:
	_quit_sf = SaveFile.new()
	var path := work_dir.path_join("quit_slot.aaasave")
	var thumb := _make_pattern_image(160, 90, 13)
	var v1 := _quit_sf.save_file(path, {"meta": {"gen": 1}}, {"time": 1735000700, "label": "Before Quit"}, -1, thumb)
	var big := _build_20mb_world(70)
	big["meta"] = {"gen": 2}
	print("BUILD SAVE_ASYNC " + JSON.stringify({"good_sha": v1["sha256"]}))
	_quit_sf.save_file_async(path, big, {"time": 1735000701, "label": "Aborted By Quit"}, -1, thumb)
	quit(0)


func _run_quit_pinned_mid_save(work_dir: String) -> void:
	var sf := SaveFile.new()
	var path := work_dir.path_join("quit_pinned_slot.aaasave")
	var thumb := _make_pattern_image(160, 90, 14)
	var v1 := sf.save_file(path, {"meta": {"gen": 1}}, {"time": 1735000710, "label": "Before Pinned Quit"}, -1, thumb)
	var big := _build_20mb_world(71)
	big["meta"] = {"gen": 2}
	print("BUILD SAVE_ASYNC " + JSON.stringify({"good_sha": v1["sha256"]}))
	# Pin the job in a static variable so its RefCounted destructor would not fire during SceneTree teardown;
	# the on-demand shutdown guard must still cancel and join the worker cleanly before exit.
	_pinned_job = sf.save_file_async(path, big, {"time": 1735000711, "label": "Aborted Pinned"}, -1, thumb)
	quit(0)


static func _write_marker(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f != null:
		f.store_string(text)
		f.flush()
		f.close()


func _run_verify_slot(path: String) -> Dictionary:
	var sf := SaveFile.new()
	var loaded := sf.load_file(path, false)
	var thumb := sf.read_thumbnail(path, false)
	return {
		"ok": loaded["ok"],
		"code": loaded.get("code", ""),
		"sha256": loaded.get("sha256", ""),
		"gen": loaded["sections"]["meta"]["gen"] if loaded["ok"] and loaded["sections"].has("meta") else -1,
		"label": loaded["header"]["label"] if loaded["ok"] else "",
		"thumb_ok": thumb["ok"],
		"tmp_exists": FileAccess.file_exists(SaveFile.temp_path(path)),
	}


func _build_20mb_world(seed_base: int) -> Dictionary:
	var entities: Array = []
	for i in 200:
		entities.append({
			"id": "npc_%04d" % i,
			"hp": 50 + (i % 50),
			"pos": Vector3(float(i) * 1.25, 0.5, float((i * 7) % 100)),
			"active": (i % 3) != 0,
			"inventory": ["key_%d" % (i % 10), "ration"],
		})
	return {
		"world": {"player": {"hp": 100, "stamina": 85.5, "pos": Vector3(12.5, 2.0, -40.25)}, "entities": entities},
		"terrain_0": _noise_bytes(seed_base + 0, 2048, 2048),  # 4 MiB
		"terrain_1": _noise_bytes(seed_base + 1, 2048, 2048),  # 4 MiB
		"terrain_2": _noise_bytes(seed_base + 2, 2048, 2048),  # 4 MiB
		"terrain_3": _noise_bytes(seed_base + 3, 2048, 2048),  # 4 MiB
		"entity_ids": _noise_bytes(seed_base + 4, 2048, 1024).to_int64_array(),  # 2 MiB
		"entity_flags": _noise_bytes(seed_base + 5, 2048, 1024).to_int32_array(),  # 2 MiB
		"nav_grid": _noise_bytes(seed_base + 6, 1024, 1024),  # 1 MiB
	}


static func _noise_bytes(noise_seed: int, width: int, height: int) -> PackedByteArray:
	var noise := FastNoiseLite.new()
	noise.seed = noise_seed
	noise.noise_type = FastNoiseLite.TYPE_VALUE
	noise.fractal_type = FastNoiseLite.FRACTAL_NONE
	noise.frequency = 0.08
	return noise.get_image(width, height, false, false, false).get_data()


static func _make_pattern_image(width: int, height: int, variant_seed: int) -> Image:
	var img := Image.create_empty(width, height, false, Image.FORMAT_RGBA8)
	var data := PackedByteArray()
	data.resize(width * height * 4)
	var off := 0
	for y in height:
		for x in width:
			data[off + 0] = (x + variant_seed * 29) & 0xFF
			data[off + 1] = (y * 2 + variant_seed * 17) & 0xFF
			data[off + 2] = ((x ^ y) + variant_seed * 53) & 0xFF
			data[off + 3] = 192 + ((x + y + variant_seed) & 0x3F)
			off += 4
	img.set_data(width, height, false, Image.FORMAT_RGBA8, data)
	return img


static func _max_pixel_diff(a: Image, b: Image) -> int:
	if a == null or b == null or a.get_width() != b.get_width() or a.get_height() != b.get_height():
		return 255
	var cb := b
	if cb.get_format() != a.get_format():
		cb = b.duplicate() as Image
		cb.convert(a.get_format())
	var da := a.get_data()
	var db := cb.get_data()
	if da.size() != db.size():
		return 255
	var worst := 0
	for i in da.size():
		var d := absi(int(da[i]) - int(db[i]))
		if d > worst:
			worst = d
	return worst


static func _max_f64(vals: PackedFloat64Array) -> float:
	var m := 0.0
	for v in vals:
		if v > m:
			m = v
	return m


static func _to_plain_array(vals: PackedFloat64Array) -> Array:
	var out: Array = []
	for v in vals:
		out.append(snappedf(v, 0.001))
	return out
