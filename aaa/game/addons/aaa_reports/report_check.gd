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
		push_error("usage: report_check.gd -- <work_dir> <crash|recover|bench> ...")
		quit(1)
		return
	var work_dir := args[0]
	var mode := args[1]
	DirAccess.make_dir_recursive_absolute(work_dir)
	if mode == "crash":
		_run_crash(work_dir, args[2] if args.size() > 2 else "")
		return
	var report := _run_recover(work_dir, args[2], args[3]) if mode == "recover" else _run_bench(work_dir)
	print("BUILD REPORTS " + JSON.stringify(report))
	await process_frame
	quit(0)


func _run_crash(work_dir: String, log_path: String) -> void:
	var store := work_dir.path_join("game_reports")
	var reporter := CrashReporter.new(store)
	var home := OS.get_environment("HOME")
	reporter.start_run({
		"version": "1.2.3", "build_id": "build-abc", "scene": "res://slices/pool/pool.tscn",
		"state": {"room": "pool", "player_dir": home.path_join("secret_save")},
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
	var refused := reporter.send_pending(collector_url + "/before_consent")
	reporter.set_consent(true)
	var sent := reporter.send_pending(collector_url)
	var remaining := reporter.pending_reports().size()
	var second_check := reporter.check_previous_run(log_path)
	return {
		"found_crash": not crash_report.is_empty(),
		"preview_len": preview.length(),
		"preview_json": preview,
		"refused_without_consent": refused,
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

	# 2. Active steady-state frame recording + rate-limited off-thread writes + 10,000 repeated faults.
	var store := work_dir.path_join("bench_reports")
	var reporter := CrashReporter.new(store)
	reporter.flush_interval_sec = 1.0
	var mem_start := OS.get_static_memory_usage()
	reporter.start_run({"version": "2.0.0", "build_id": "bench-1", "scene": "res://bench.tscn"}, false)
	var logger := ReportLogger.new()
	var bt_empty: Array[ScriptBacktrace] = []
	var t_log0 := Time.get_ticks_usec()
	for i: int in 10000:
		logger._log_error("tick", "/home/alice/src/game.gd", 42, "Method failed",
				"bad ptr 0x%08x on node #%d" % [0x1000 + (i % 4), 10000 + i], false, Logger.ERROR_TYPE_SCRIPT, bt_empty)
	var log_10k_ms := (Time.get_ticks_usec() - t_log0) / 1000.0
	var log_snap := logger.snapshot()

	for i: int in 100:
		reporter.add_breadcrumb("nav", "step %d" % i, {"idx": i})

	# Measure 600 non-flush steady-state ticks (all within < 1 s -> zero flushes, zero heap allocation).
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
	var flushes_during_burst := reporter.flush_count()
	# After 1.05 s, one periodic off-main-thread flush triggers.
	OS.delay_msec(1050)
	reporter.record_frame_ms(16.6)
	reporter.wait_flush()
	var flushes_after_1s := reporter.flush_count()

	var err_report := reporter.make_error_report()
	var error_report_ok := str(err_report.get("kind", "")) == "error" and str(err_report.get("fingerprint", "")).length() == 16

	# Clean end_run removes marker so next check_previous_run sees no crash.
	reporter.end_run()
	var mem_end := OS.get_static_memory_usage()
	var clean_check := reporter.check_previous_run()

	return {
		"idle_mem_bytes": idle_mem_delta,
		"default_in_user_dir": default_in_user_dir,
		"error_report_ok": error_report_ok,
		"tick_mean_ms": snappedf(tick_sum / 600.0, 0.0001),
		"tick_p95_ms": snappedf(tick_times[570], 0.0001),
		"tick_max_ms": snappedf(tick_times[599], 0.0001),
		"tick_mem_delta_bytes": mem_after_ticks - mem_before_ticks,
		"flushes_during_burst": flushes_during_burst,
		"flushes_after_1s": flushes_after_1s,
		"log_10k_ms": snappedf(log_10k_ms, 0.01),
		"log_error_total": log_snap["error_total"],
		"log_error_groups": (log_snap["errors"] as Array).size(),
		"log_first_count": int(log_snap["errors"][0]["count"]) if not (log_snap["errors"] as Array).is_empty() else 0,
		"log_first_file": str(log_snap["errors"][0]["file"]) if not (log_snap["errors"] as Array).is_empty() else "",
		"total_mem_delta_mb": snappedf(float(mem_end - mem_start) / 1048576.0, 0.001),
		"clean_shutdown_no_crash": clean_check.is_empty(),
	}
