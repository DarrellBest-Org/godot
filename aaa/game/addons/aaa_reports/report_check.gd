extends SceneTree
## Headless verification harness for `addons/aaa_reports/` (`tests/test_reports.py`):
##
##     godot --headless --path game --script res://addons/aaa_reports/report_check.gd -- <work_dir> crash <log_path>
##     godot --headless --path game --script res://addons/aaa_reports/report_check.gd -- <work_dir> recover <log_path> <url>
##     godot --headless --path game --script res://addons/aaa_reports/report_check.gd -- <work_dir> bench
##
## Prints one JSON line "BUILD REPORTS {json}" (except in `crash`, which calls OS.crash()).

const CrashReporter := preload("res://addons/aaa_reports/crash_reporter.gd")
const ReportLogger := preload("res://addons/aaa_reports/report_logger.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() < 2:
		push_error("usage: report_check.gd -- <work_dir> <crash|recover|withdraw|bench> ...")
		quit(1)
		return
	var work_dir := args[0]
	var mode := args[1]
	DirAccess.make_dir_recursive_absolute(work_dir)
	if mode == "crash":
		_run_crash(work_dir, args[2] if args.size() > 2 else "")
		return
	var report: Dictionary
	if mode == "withdraw":
		report = _run_withdraw(work_dir, args[2])
	elif mode == "recover":
		report = _run_recover(work_dir, args[2], args[3])
	else:
		report = _run_bench(work_dir)
	print("BUILD REPORTS " + JSON.stringify(report))
	await process_frame
	quit(0)


func _run_crash(work_dir: String, log_path: String) -> void:
	var store := work_dir.path_join("game_reports")
	var reporter := CrashReporter.new(store)
	var home := OS.get_environment("HOME")
	reporter.start_run({
		"version": "1.2.3", "build_id": "build-abc", "scene": "res://slices/pool/pool.tscn",
		"state": {
			"room": "pool", "player_dir": home.path_join("secret_save"),
			"sn_path": &"/home/charlie/sn", "np_path": NodePath("/Users/dana/np"),
			"psa_paths": PackedStringArray(["/home/erin/p1", "C:\\Users\\frank\\p2"]),
		},
		"settings": {"quality": "high"}, "log_path": log_path,
	})
	reporter.set_scene("res://slices/pool/pool.tscn")
	reporter.add_breadcrumb("checkpoint", "entered pool from /home/alice/mods/test.pck", {"step": 1})
	for i: int in 60:
		reporter.record_frame_ms(14.0 + float(i % 5) * 0.5)
	# Real Godot Logger interception: 10,000 repeated pushed errors collapse into 1 grouped entry.
	for _i: int in 10000:
		push_error("aaa_reports repeated fault at /Users/bob/game.gd")
	push_warning("aaa_reports test warning")
	reporter.flush_now()
	OS.crash("aaa_reports forced test crash")


func _run_recover(work_dir: String, log_path: String, collector_url: String) -> Dictionary:
	var store := work_dir.path_join("game_reports")
	var reporter := CrashReporter.new(store)
	var crash_report := reporter.check_previous_run(log_path)
	var preview := reporter.preview_report(crash_report)
	var refused_sync := reporter.send_pending(collector_url + "/before_consent")
	var refused_async := reporter.start_send_pending(collector_url + "/before_consent_async")
	reporter.set_consent(true)
	var t0 := Time.get_ticks_usec()
	var started := reporter.start_send_pending(collector_url)
	var start_send_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var sent := {"done": false}
	while not bool(sent.get("done", false)):
		sent = reporter.poll_send()
		if not bool(sent.get("done", false)):
			OS.delay_msec(5)
	var remaining := reporter.pending_reports().size()
	var second_check := reporter.check_previous_run(log_path)
	return {
		"found_crash": not crash_report.is_empty(),
		"preview_len": preview.length(),
		"preview_json": preview,
		"refused_without_consent": refused_sync,
		"refused_async_without_consent": refused_async,
		"started_async_send": started,
		"start_send_ms": snappedf(start_send_ms, 0.01),
		"sent_with_consent": sent,
		"remaining_pending": remaining,
		"second_check_empty": second_check.is_empty(),
		"home_env": OS.get_environment("HOME"),
	}


func _run_bench(work_dir: String) -> Dictionary:
	# 1. Idle cost when nothing asks: create reporter without start_run().
	var idle_mem_before := OS.get_static_memory_usage()
	var idle_default := CrashReporter.new()
	var idle_mem_delta := OS.get_static_memory_usage() - idle_mem_before
	var default_in_user_dir := idle_default.storage_path().begins_with(OS.get_user_data_dir().replace("\\", "/"))

	# 2. Linux ASLR backtrace fingerprinting: different bare-hex ASLR addresses yield identical fingerprint.
	var bt_a := "handle_crash: Program crashed with signal 4\nLoad address: 55aabbcc0000\n" \
			+ "[1] 7f1122334455 (libc.so.6+42520) - gsignal\n[2] 55aabbcc1234 (main+2a1b3c) - OS::crash()\n-- END OF C++ BACKTRACE --"
	var bt_b := "handle_crash: Program crashed with signal 4\nLoad address: 56ddeeff0000\n" \
			+ "[1] 7f9988776655 (libc.so.6+42520) - gsignal\n[2] 56ddeeff9988 (main+2a1b3c) - OS::crash()\n-- END OF C++ BACKTRACE --"
	var bt_other := "handle_crash: Program crashed with signal 11\n[1] 55aabbcc5678 (main+999999) - Render::draw()\n-- END OF C++ BACKTRACE --"
	var fp_a := CrashReporter.crash_fingerprint(bt_a, {})
	var fp_b := CrashReporter.crash_fingerprint(bt_b, {})
	var fp_other := CrashReporter.crash_fingerprint(bt_other, {})

	# 3. RotatedFileLogger + script-backtrace-before-crash test (no log_path_override).
	var script_bt := "ERROR: earlier script fault\n   at: earlier_fn (res://foo.gd:12)\n" \
			+ "   GDScript backtrace (most recent call first):\n" \
			+ "       [0] earlier_fn (res://foo.gd:12)\n       [1] caller_fn (res://foo.gd:4)\n" \
			+ "================================================================\n"
	var script_only_empty := CrashReporter.extract_backtrace(script_bt).is_empty()
	var after_script_bt := CrashReporter.extract_backtrace(script_bt + bt_a + "\n")
	var ignores_script_bt_before_crash := after_script_bt.begins_with("handle_crash:") \
			and not after_script_bt.contains("earlier_fn") and after_script_bt.contains("(main+2a1b3c)")
	var rot_dir := work_dir.path_join("rot_logs")
	DirAccess.make_dir_recursive_absolute(rot_dir)
	var old_log := rot_dir.path_join("godot2026-12-23T05.00.00.log")
	var new_log := rot_dir.path_join("godot.log")
	var f_old := FileAccess.open(old_log, FileAccess.WRITE)
	f_old.store_string("boot\n" + script_bt + bt_a + "\n")
	f_old.close()
	var f_new := FileAccess.open(new_log, FileAccess.WRITE)
	f_new.store_string("fresh launch\n")
	f_new.close()
	var rot_store := work_dir.path_join("rot_store")
	var rot_rep := CrashReporter.new(rot_store)
	rot_rep.start_run({"version": "1.0.0", "scene": "res://rot.tscn", "log_path": new_log}, false)
	var rot_rec := CrashReporter.new(rot_store).check_previous_run("", new_log)
	var rotated_picked_bt := str(rot_rec.get("backtrace", "")).begins_with("handle_crash:") \
			and str(rot_rec.get("backtrace", "")).contains("(main+2a1b3c)") \
			and not str(rot_rec.get("backtrace", "")).contains("earlier_fn")

	# 4. Write-failure safety: if pending dir cannot be written, active_run.json is NOT deleted.
	var fail_store := work_dir.path_join("fail_store")
	var fail_rep := CrashReporter.new(fail_store)
	fail_rep.start_run({"version": "1.0.0", "scene": "res://fail.tscn"}, false)
	var blocker := FileAccess.open(fail_store.path_join("pending"), FileAccess.WRITE)
	blocker.store_string("block pending dir")
	blocker.close()
	var fail_rec := CrashReporter.new(fail_store).check_previous_run()
	var marker_preserved_on_write_fail := FileAccess.file_exists(fail_store.path_join("active_run.json")) \
			and not bool(fail_rec.get("persisted", true))

	# 5. Scrubbing of StringName, NodePath and PackedStringArray.
	var scrubbed_types: Dictionary = ReportLogger.scrub_value({
		"sn": &"/home/charlie/a", "np": NodePath("/Users/dana/b"),
		"psa": PackedStringArray(["/home/erin/c", "C:\\Users\\frank\\d"]),
	}) as Dictionary
	var scrub_str := JSON.stringify(scrubbed_types)
	var types_scrubbed_ok := not scrub_str.contains("charlie") and not scrub_str.contains("dana") \
			and not scrub_str.contains("erin") and not scrub_str.contains("frank") \
			and scrub_str.contains("/home/<USER>/a") and scrub_str.contains("/Users/<USER>/b")

	# 6. Logger 10,000 identical (Tier 1) + 10,000 varying-ID (Tier 2) + steady-state 600-tick burst.
	var store := work_dir.path_join("bench_reports")
	var reporter := CrashReporter.new(store)
	reporter.flush_interval_sec = 1.0
	var mem_start := OS.get_static_memory_usage()
	reporter.start_run({"version": "2.0.0", "build_id": "bench-1", "scene": "res://bench.tscn"}, false)
	var logger := ReportLogger.new()
	var bt_empty: Array[ScriptBacktrace] = []
	var t_id0 := Time.get_ticks_usec()
	for _i: int in 10000:
		logger._log_error("tick", "/home/alice/src/game.gd", 41, "Same failed",
				"identical message", false, Logger.ERROR_TYPE_SCRIPT, bt_empty)
	var log_10k_same_ms := (Time.get_ticks_usec() - t_id0) / 1000.0
	var t_var0 := Time.get_ticks_usec()
	for i: int in 10000:
		logger._log_error("tick", "/home/alice/src/game.gd", 42, "Method failed",
				"bad ptr 0x%08x on node #%d" % [0x1000 + (i % 4), 10000 + i], false, Logger.ERROR_TYPE_SCRIPT, bt_empty)
	var log_10k_var_ms := (Time.get_ticks_usec() - t_var0) / 1000.0
	var log_snap := logger.snapshot()

	for i: int in 100:
		reporter.add_breadcrumb("nav", "step %d" % i, {"idx": i})

	# Flush right before the 600-tick burst so slow runners never cross the 1 s window mid-burst.
	reporter.flush_now()
	var flushes_before := reporter.flush_count()
	var tick_times: Array[float] = []
	tick_times.resize(600)
	var mem_before_ticks := OS.get_static_memory_usage()
	for i: int in 600:
		var t0 := Time.get_ticks_usec()
		reporter.record_frame_ms(16.6)
		tick_times[i] = float(Time.get_ticks_usec() - t0) / 1000.0
	var mem_after_ticks := OS.get_static_memory_usage()
	tick_times.sort()
	var tick_sum := 0.0
	for ms: float in tick_times:
		tick_sum += ms
	var flushes_during_burst := reporter.flush_count() - flushes_before
	OS.delay_msec(1050)
	reporter.record_frame_ms(16.6)
	reporter.wait_flush()
	var flushes_after_1s := reporter.flush_count() - flushes_before

	var err_report := reporter.make_error_report()
	var error_report_ok := str(err_report.get("kind", "")) == "error" and str(err_report.get("fingerprint", "")).length() == 16
	reporter.end_run()
	var mem_end := OS.get_static_memory_usage()
	var clean_check := reporter.check_previous_run()

	return {
		"idle_mem_bytes": idle_mem_delta,
		"default_in_user_dir": default_in_user_dir,
		"fp_aslr_stable": fp_a == fp_b and fp_a != fp_other,
		"script_only_empty": script_only_empty,
		"ignores_script_bt_before_crash": ignores_script_bt_before_crash,
		"rotated_picked_bt": rotated_picked_bt,
		"marker_preserved_on_write_fail": marker_preserved_on_write_fail,
		"types_scrubbed_ok": types_scrubbed_ok,
		"error_report_ok": error_report_ok,
		"tick_mean_ms": snappedf(tick_sum / 600.0, 0.0001),
		"tick_p95_ms": snappedf(tick_times[570], 0.0001),
		"tick_max_ms": snappedf(tick_times[599], 0.0001),
		"tick_mem_delta_bytes": mem_after_ticks - mem_before_ticks,
		"flushes_during_burst": flushes_during_burst,
		"flushes_after_1s": flushes_after_1s,
		"log_10k_same_ms": snappedf(log_10k_same_ms, 0.01),
		"log_10k_var_ms": snappedf(log_10k_var_ms, 0.01),
		"log_error_total": log_snap["error_total"],
		"log_error_groups": (log_snap["errors"] as Array).size(),
		"log_first_file": str(log_snap["errors"][0]["file"]) if not (log_snap["errors"] as Array).is_empty() else "",
		"total_mem_delta_mb": snappedf(float(mem_end - mem_start) / 1048576.0, 0.001),
		"clean_shutdown_no_crash": clean_check.is_empty(),
	}


func _run_withdraw(work_dir: String, url: String) -> Dictionary:
	var reporter := CrashReporter.new(work_dir)
	DirAccess.make_dir_recursive_absolute(reporter._pending_dir())
	# Simulate an unrelated active profile that shares the first word of the queued path.
	ReportLogger._home_paths.append("C:\\Users\\Jane")
	var report := {"kind": "error", "log_tail": "C:\\Users\\Jane O'Brien\\mods\\test.pck"}
	for i in 2:
		var file := FileAccess.open(reporter._pending_dir().path_join("%d.json" % i), FileAccess.WRITE)
		file.store_string(JSON.stringify(report))
		file.close()
	reporter.set_consent(true)
	if not reporter.start_send_pending(url):
		return {"started": false}
	var deadline := Time.get_ticks_msec() + 5000
	while not FileAccess.file_exists(work_dir.path_join("started")) and Time.get_ticks_msec() < deadline:
		OS.delay_msec(2)
	reporter.set_consent(false)
	FileAccess.open(work_dir.path_join("revoked"), FileAccess.WRITE).close()
	var result := reporter.wait_send()
	return {
		"result": result,
		"preview": reporter.preview_report(report),
		"pending": reporter.pending_reports().size(),
	}
