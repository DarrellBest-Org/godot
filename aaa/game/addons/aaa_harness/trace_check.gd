extends SceneTree
## Headless verification harness for `addons/aaa_harness/trace.gd` and `trace_view.gd` (`tests/test_trace.py`):
##
##     godot --headless --path game --script res://addons/aaa_harness/trace_check.gd -- <work_dir>
##
## Prints one JSON line "BUILD TRACE {json}" covering nesting, worker thread isolation, named unclosed scopes,
## a seeded slow function, edge cases (NaN/Inf, empty, pause/stop/restart, listener mutation, freed target,
## late worker arrivals, 30 & 144 fps clocks, two simultaneous instances, debug view lifecycle) and cost limits.

const Trace := preload("res://addons/aaa_harness/trace.gd")
const TraceView := preload("res://addons/aaa_harness/trace_view.gd")


class _WorkerJob extends RefCounted:
	var trace: Trace
	var label: String
	var scope_name: String
	var busy_usec: int
	var iterations: int

	func run() -> void:
		trace.set_thread_name(label)
		for i in iterations:
			trace.begin(scope_name)
			trace.begin(scope_name + "_inner")
			var target := Time.get_ticks_usec() + busy_usec
			while Time.get_ticks_usec() < target:
				pass
			trace.end(scope_name + "_inner")
			trace.counter("worker_items", float(i + 1))
			trace.end(scope_name)


class _LateWorkerJob extends RefCounted:
	var trace: Trace
	var gate: Semaphore

	func run() -> void:
		gate.wait()
		trace.begin("late_after_stop")
		trace.counter("late_counter", 99.0)
		trace.counter("late_nan", NAN)
		trace.end("late_after_stop")


class _MutatingListener extends RefCounted:
	var trace: Trace
	var events: Array[String] = []
	var self_cb: Callable
	var added_cb: Callable

	func on_state(state: String) -> void:
		events.append(state)
		# Mutate the listener list while `_notify_listeners` is iterating.
		trace.remove_listener(self_cb)
		if added_cb.is_valid():
			trace.add_listener(added_cb)


class _NodeListener extends Node:
	var calls := 0

	func on_state(_state: String) -> void:
		calls += 1


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: trace_check.gd -- <work_dir>")
		quit(1)
		return
	var work_dir := args[0]
	DirAccess.make_dir_recursive_absolute(work_dir)
	var report := {
		"nesting": _check_nesting(work_dir),
		"threads": _check_threads(work_dir),
		"unclosed": _check_unclosed(work_dir),
		"seeded_slow": _check_seeded_slow(work_dir),
		"edge_cases": _check_edge_cases(work_dir),
		"two_instances": _check_two_instances(),
		"clocks": _check_clocks(),
		"debug_view": await _check_debug_view(),
		"limits": _check_limits(),
	}
	await process_frame
	report["orphans"] = int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	print("BUILD TRACE " + JSON.stringify(report))
	await process_frame
	quit(0)


static func _busy_wait_usec(usec: int) -> void:
	var until := Time.get_ticks_usec() + usec
	while Time.get_ticks_usec() < until:
		pass


func _check_nesting(work_dir: String) -> Dictionary:
	var tr := Trace.new()
	tr.start()
	tr.mark_frame()
	tr.begin("outer")
	_busy_wait_usec(400)
	tr.begin("mid_a")
	_busy_wait_usec(600)
	tr.end("mid_a")
	tr.begin("mid_b")
	tr.begin("leaf")
	_busy_wait_usec(800)
	tr.end("leaf")
	_busy_wait_usec(300)
	tr.end("mid_b")
	tr.end("outer")
	tr.stop()
	var path := work_dir.path_join("nesting.aaatrace")
	var saved := tr.save_file(path)
	var summary := tr.summarize(60.0, 5, 10, true)
	var fs := tr.frame_spans(0, 60.0)
	var by_name: Dictionary = {}
	for sp_var: Variant in (summary["spans"] as Array):
		var sp: Dictionary = sp_var
		by_name[sp["name"]] = sp
	var outer: Dictionary = by_name.get("outer", {})
	var mid_a: Dictionary = by_name.get("mid_a", {})
	var mid_b: Dictionary = by_name.get("mid_b", {})
	var leaf: Dictionary = by_name.get("leaf", {})
	return {
		"saved_ok": saved["ok"],
		"path": path,
		"nesting_valid": summary["nesting_valid"],
		"unclosed_count": (summary["unclosed_scopes"] as Array).size(),
		"frame_0_span_count": int(fs["span_count"]),
		"outer_dur_us": int(outer.get("dur_us", 0)),
		"outer_children_us": int(outer.get("children_us", 0)),
		"outer_self_us": int(outer.get("self_us", 0)),
		"mid_a_dur_us": int(mid_a.get("dur_us", 0)),
		"mid_b_dur_us": int(mid_b.get("dur_us", 0)),
		"mid_b_children_us": int(mid_b.get("children_us", 0)),
		"mid_b_self_us": int(mid_b.get("self_us", 0)),
		"leaf_dur_us": int(leaf.get("dur_us", 0)),
		"outer_children_exact": int(outer.get("children_us", -1)) == int(mid_a.get("dur_us", 0)) + int(mid_b.get("dur_us", 0)),
		"mid_b_children_exact": int(mid_b.get("children_us", -1)) == int(leaf.get("dur_us", 0)),
		"outer_sum_exact": int(outer.get("self_us", -1)) + int(outer.get("children_us", -1)) == int(outer.get("dur_us", -2)),
		"mid_b_sum_exact": int(mid_b.get("self_us", -1)) + int(mid_b.get("children_us", -1)) == int(mid_b.get("dur_us", -2)),
	}


func _check_threads(work_dir: String) -> Dictionary:
	var tr := Trace.new()
	tr.start()
	tr.mark_frame()
	var job_a := _WorkerJob.new()
	job_a.trace = tr
	job_a.label = "WorkerAlpha"
	job_a.scope_name = "alpha_work"
	job_a.busy_usec = 500
	job_a.iterations = 3
	var job_b := _WorkerJob.new()
	job_b.trace = tr
	job_b.label = "WorkerBeta"
	job_b.scope_name = "beta_work"
	job_b.busy_usec = 500
	job_b.iterations = 3
	var id_a := WorkerThreadPool.add_task(job_a.run)
	var id_b := WorkerThreadPool.add_task(job_b.run)
	# Overlap main thread scopes concurrently with workers.
	tr.begin("main_overlap")
	_busy_wait_usec(1200)
	tr.end("main_overlap")
	WorkerThreadPool.wait_for_task_completion(id_a)
	WorkerThreadPool.wait_for_task_completion(id_b)
	tr.stop()
	var path := work_dir.path_join("threads.aaatrace")
	var saved := tr.save_file(path)
	var summary := tr.summarize(60.0, 5, 10, true)
	var main_span_children := -1
	var worker_tids: Dictionary = {}
	for sp_var: Variant in (summary["spans"] as Array):
		var sp: Dictionary = sp_var
		if String(sp["name"]) == "main_overlap":
			main_span_children = int(sp["children_us"])
		if String(sp["name"]).begins_with("alpha_") or String(sp["name"]).begins_with("beta_"):
			worker_tids[int(sp["tid"])] = String(sp["thread"])
	return {
		"saved_ok": saved["ok"],
		"path": path,
		"thread_count": (summary["threads"] as Array).size(),
		"threads": summary["threads"],
		"main_overlap_children_us": main_span_children,
		"worker_tids_distinct_from_main": not worker_tids.has(1) and not worker_tids.is_empty(),
		"unclosed_count": (summary["unclosed_scopes"] as Array).size(),
		"nesting_valid": summary["nesting_valid"],
	}


func _check_unclosed(work_dir: String) -> Dictionary:
	var tr := Trace.new()
	tr.start()
	tr.mark_frame()
	tr.begin("frame_root")
	tr.begin("leaked_inner_step")
	tr.begin("closed_leaf_under_leaked")
	_busy_wait_usec(500)
	tr.end("closed_leaf_under_leaked")
	_busy_wait_usec(200)
	# Intentionally skip end("leaked_inner_step") and close parent.
	tr.end("frame_root")
	tr.begin("leaked_tail_scope")
	_busy_wait_usec(200)
	tr.end("never_opened_end")
	tr.stop()
	var path := work_dir.path_join("unclosed.aaatrace")
	var saved := tr.save_file(path)
	var summary := tr.summarize(60.0, 5, 10, true)
	var unclosed_names: Array[String] = []
	for u_var: Variant in (summary["unclosed_scopes"] as Array):
		unclosed_names.append(String((u_var as Dictionary)["name"]))
	var unmatched_names: Array[String] = []
	for m_var: Variant in (summary["unmatched_ends"] as Array):
		unmatched_names.append(String((m_var as Dictionary)["name"]))
	var spans_by_name: Dictionary = {}
	for sp_var: Variant in (summary["spans"] as Array):
		var sp: Dictionary = sp_var
		spans_by_name[sp["name"]] = sp
	var root_sp: Dictionary = spans_by_name.get("frame_root", {})
	var leaf_sp: Dictionary = spans_by_name.get("closed_leaf_under_leaked", {})
	return {
		"saved_ok": saved["ok"],
		"path": path,
		"unclosed_names": unclosed_names,
		"unmatched_names": unmatched_names,
		"frame_root_closed": int(summary["scope_count"]) == 2,
		"rolled_up_children_exact": int(root_sp.get("children_us", -1)) == int(leaf_sp.get("dur_us", -2)),
	}


func _check_seeded_slow(work_dir: String) -> Dictionary:
	var rng := RandomNumberGenerator.new()
	rng.seed = 42
	var slow_frame := rng.randi_range(2, 6)
	var tr := Trace.new()
	tr.start()
	for frame_i in 8:
		tr.mark_frame()
		tr.begin("frame_tick")
		tr.begin("input_poll")
		_busy_wait_usec(120)
		tr.end("input_poll")
		tr.begin("physics_step")
		if frame_i == slow_frame:
			tr.begin("seeded_slow_solver")
			_busy_wait_usec(6000)
			tr.end("seeded_slow_solver")
		else:
			_busy_wait_usec(150)
		tr.end("physics_step")
		tr.counter("draw_calls", float(100 + frame_i * 10))
		tr.end("frame_tick")
	tr.stop()
	var path := work_dir.path_join("seeded.aaatrace")
	var saved := tr.save_file(path)
	var summary := tr.summarize(60.0, 5, 10)
	var top_scopes: Array = summary["top_scopes"]
	var worst_frames: Array = summary["worst_frames"]
	return {
		"saved_ok": saved["ok"],
		"path": path,
		"seeded_slow_frame": slow_frame,
		"top_scope_name": String((top_scopes[0] as Dictionary)["name"]) if not top_scopes.is_empty() else "",
		"top_scope_self_ms": float((top_scopes[0] as Dictionary)["self_ms"]) if not top_scopes.is_empty() else 0.0,
		"worst_frame": int((worst_frames[0] as Dictionary)["frame"]) if not worst_frames.is_empty() else -1,
		"worst_frame_ms": float((worst_frames[0] as Dictionary)["duration_ms"]) if not worst_frames.is_empty() else 0.0,
	}


func _check_edge_cases(work_dir: String) -> Dictionary:
	# 1. Empty trace, NaN/Inf/empty inputs, save refusal while recording.
	var tr := Trace.new()
	var unused_mem := tr.memory_bytes()
	tr.begin("ignored_while_stopped")
	tr.end("ignored_while_stopped")
	tr.counter("ignored_counter", 1.0)
	var idle_events := tr.event_count()

	tr.start()
	var save_while_rec := tr.save_file(work_dir.path_join("should_fail.aaatrace"))
	tr.begin("")
	tr.counter("", 5.0)
	tr.counter("bad_nan", NAN)
	tr.counter("bad_pos_inf", INF)
	tr.counter("bad_neg_inf", -INF)
	tr.counter("good_val", 42.5)
	tr.set_thread_name("")
	tr.stop()
	tr.stop()  # idempotent second stop
	var empty_path := work_dir.path_join("empty_scopes.aaatrace")
	var empty_save := tr.save_file(empty_path)
	var empty_path_res := tr.save_file("")
	var sum_empty := tr.summarize()
	tr.clear()
	var cleared_mem := tr.memory_bytes()

	# 2. Pause/resume gap excluded from frame AND enclosing scope durations; snapshot while paused preserves frame.
	tr.start()
	tr.mark_frame()
	tr.begin("outer_spanning_pause")
	tr.begin("work_before_pause")
	_busy_wait_usec(600)
	tr.end("work_before_pause")
	tr.pause()
	var paused_path := work_dir.path_join("paused.aaatrace")
	var paused_save := tr.save_file(paused_path)
	var sum_while_paused := tr.summarize()
	tr.begin("ignored_while_paused")
	tr.end("ignored_while_paused")
	_busy_wait_usec(30000)
	tr.resume()
	tr.begin("work_after_resume")
	_busy_wait_usec(600)
	tr.end("work_after_resume")
	tr.end("outer_spanning_pause")
	tr.stop()
	var sum_pause := tr.summarize(60.0, 5, 10, true)
	var worst_pause: Array = sum_pause["worst_frames"]
	var paused_frame_ms := float((worst_pause[0] as Dictionary)["duration_ms"]) if not worst_pause.is_empty() else -1.0
	var outer_pause_ms := -1.0
	var post_resume_in_frame := false
	var frame0_start_act := int(((sum_pause["frames"] as Array)[0] as Dictionary)["start_active_us"])
	var frame0_dur_us := int(round(paused_frame_ms * 1000.0))
	for sp_var: Variant in (sum_pause["spans"] as Array):
		var sp: Dictionary = sp_var
		if String(sp["name"]) == "outer_spanning_pause":
			outer_pause_ms = float(sp["dur_us"]) / 1000.0
		if String(sp["name"]) == "work_after_resume":
			var rel := int(sp["start_us"]) - frame0_start_act
			post_resume_in_frame = rel >= 0 and rel + int(sp["dur_us"]) <= frame0_dur_us + 2

	# Restart must wipe prior events completely.
	tr.start()
	tr.mark_frame()
	tr.begin("fresh_only")
	tr.end("fresh_only")
	tr.stop()
	var sum_restart := tr.summarize()

	# 3. Listener mutating list during callback + freed node target pruned cleanly.
	var mut := _MutatingListener.new()
	mut.trace = tr
	var secondary_hits := {"count": 0}
	mut.added_cb = func(_s: String) -> void:
		secondary_hits["count"] = int(secondary_hits["count"]) + 1
	mut.self_cb = Callable(mut, &"on_state")
	var doom_node := _NodeListener.new()
	tr.add_listener(mut.self_cb)
	tr.add_listener(Callable(doom_node, &"on_state"))
	doom_node.free()
	tr.start()
	tr.stop()
	tr.clear()

	# 4. Worker thread arriving strictly AFTER stop() via Semaphore must not record events or invalid_values.
	tr.start()
	var gate := Semaphore.new()
	var late := _LateWorkerJob.new()
	late.trace = tr
	late.gate = gate
	var late_id := WorkerThreadPool.add_task(late.run)
	tr.stop()
	gate.post()
	WorkerThreadPool.wait_for_task_completion(late_id)
	var late_events := tr.event_count()
	var late_invalids := tr.invalid_values()
	tr.clear()

	return {
		"unused_mem": unused_mem,
		"idle_events": idle_events,
		"refused_while_recording": not save_while_rec["ok"] and save_while_rec["code"] == "still_recording",
		"refused_empty_path": not empty_path_res["ok"] and empty_path_res["code"] == "bad_path",
		"empty_save_ok": empty_save["ok"],
		"empty_path": empty_path,
		"invalid_values_rejected": int(sum_empty["invalid_values"]) == 3,
		"good_counter_kept": (sum_empty["counters"] as Dictionary).has("good_val") and (sum_empty["counters"] as Dictionary).size() == 1,
		"cleared_mem": cleared_mem,
		"paused_save_ok": paused_save["ok"],
		"paused_path": paused_path,
		"paused_snapshot_frames": int(sum_while_paused["frame_count"]),
		"paused_snapshot_duration_ms": float(sum_while_paused["duration_ms"]),
		"paused_frame_ms": paused_frame_ms,
		"outer_pause_ms": outer_pause_ms,
		"post_resume_in_frame": post_resume_in_frame,
		"pause_ignored_scopes": int(sum_pause["scope_count"]) == 3,
		"restart_clean": int(sum_restart["scope_count"]) == 1,
		"mutating_listener_events": mut.events,
		"secondary_listener_hits": int(secondary_hits["count"]),
		"late_worker_events": late_events,
		"late_worker_invalids": late_invalids,
	}


func _check_two_instances() -> Dictionary:
	var enabled_before := Trace.enabled
	var a := Trace.new()
	var b := Trace.new()
	a.start()
	var enabled_after_a := Trace.enabled
	b.start()
	a.mark_frame()
	b.mark_frame()
	a.begin("only_in_a")
	b.begin("only_in_b")
	a.pause()
	var enabled_a_paused_b_running := Trace.enabled
	a.begin("paused_in_a")
	a.end("paused_in_a")
	b.begin("still_running_in_b")
	b.end("still_running_in_b")
	a.resume()
	a.end("only_in_a")
	b.end("only_in_b")
	a.stop()
	var enabled_a_stopped_b_running := Trace.enabled
	b.begin("after_a_stopped")
	b.end("after_a_stopped")
	b.stop()
	var enabled_both_stopped := Trace.enabled
	# Verify an abandoned instance dropped while recording clears static `enabled` via NOTIFICATION_PREDELETE.
	var abandoned := Trace.new()
	abandoned.start()
	var enabled_abandoned_running := Trace.enabled
	abandoned = null
	var enabled_after_drop := Trace.enabled
	var sa := a.summarize()
	var sb := b.summarize()
	var names_a: Array[String] = []
	for s_var: Variant in (sa["top_scopes"] as Array):
		names_a.append(String((s_var as Dictionary)["name"]))
	var names_b: Array[String] = []
	for s_var: Variant in (sb["top_scopes"] as Array):
		names_b.append(String((s_var as Dictionary)["name"]))
	names_a.sort()
	names_b.sort()
	a.clear()
	b.clear()
	return {
		"names_a": names_a,
		"names_b": names_b,
		"enabled_flags": {
			"before": enabled_before,
			"after_a": enabled_after_a,
			"a_paused_b_running": enabled_a_paused_b_running,
			"a_stopped_b_running": enabled_a_stopped_b_running,
			"both_stopped": enabled_both_stopped,
			"abandoned_running": enabled_abandoned_running,
			"after_drop": enabled_after_drop,
		},
	}


func _check_clocks() -> Dictionary:
	var tr := Trace.new()
	tr.start()
	for _i in 3:
		tr.mark_frame()
		tr.begin("tick")
		_busy_wait_usec(8000)
		tr.end("tick")
	tr.stop()
	var at_30 := tr.summarize(30.0)
	var at_144 := tr.summarize(144.0)
	tr.clear()
	return {
		"fps30_budget_ms": float(at_30["budget_ms"]),
		"fps30_over_budget": int(at_30["frames_over_budget"]),
		"fps144_budget_ms": float(at_144["budget_ms"]),
		"fps144_over_budget": int(at_144["frames_over_budget"]),
		"frame_count": int(at_30["frame_count"]),
	}


func _check_debug_view() -> Dictionary:
	# Locally visible view under a hidden parent Control must not refresh or draw.
	var parent := Control.new()
	parent.visible = false
	var view := TraceView.new()
	view.custom_minimum_size = Vector2(640, 320)
	view.size = Vector2(640, 320)
	view.visible = true
	parent.add_child(view)
	root.add_child(parent)
	await process_frame
	var process_off := not view.is_processing() and not view.is_physics_processing()
	var draws_while_hidden := view.draw_count()

	var tr := Trace.new()
	view.set_trace(tr)
	tr.start()
	tr.mark_frame()
	tr.begin("view_scope")
	_busy_wait_usec(300)
	tr.end("view_scope")
	tr.stop()
	await process_frame
	var draws_still_hidden := view.draw_count()

	# Leave and re-enter tree cleanly, then make visible and verify draw runs once and stays idle after.
	parent.remove_child(view)
	tr.start()
	tr.mark_frame()
	tr.begin("while_detached")
	_busy_wait_usec(50)
	tr.end("while_detached")
	tr.stop()
	parent.add_child(view)
	parent.visible = true
	await process_frame
	var selected_after_show := view.selected_frame()
	var draws_after_show := view.draw_count()
	await process_frame
	var draws_after_idle := view.draw_count()

	# Second recording on the same AaaTrace without clear(): worst frame moves to frame 2, view must reselect it.
	tr.start()
	for fi in 3:
		tr.mark_frame()
		tr.begin("rec2_work")
		_busy_wait_usec(2500 if fi == 2 else 150)
		tr.end("rec2_work")
	tr.stop()
	await process_frame
	var selected_after_second := view.selected_frame()

	# Free parent + view, then notify trace: listener must be detached / pruned cleanly.
	root.remove_child(parent)
	parent.free()
	tr.start()
	tr.stop()
	tr.clear()
	return {
		"process_off": process_off,
		"draws_while_hidden": draws_while_hidden,
		"draws_still_hidden": draws_still_hidden,
		"selected_after_show": selected_after_show,
		"draws_after_show": draws_after_show,
		"draws_after_idle": draws_after_idle,
		"selected_after_second": selected_after_second,
	}


static func _noop_scope(_name: String) -> void:
	pass


func _check_limits() -> Dictionary:
	# Measure the best of 7 passes (20,000 scopes per pass) so contention from other processes on the
	# machine does not mask the true uncontended cost; also report median and max.
	const PASSES := 7
	const SCOPES_PER_PASS := 20000

	# 1a. Idle guarded scope: one static bool read (`if Trace.enabled:`) before begin/end.
	# Pre-size batch arrays BEFORE sampling static memory so harness storage does not pollute alloc deltas.
	var tr: Trace = Trace.new()
	var idle_batches := PackedFloat64Array()
	idle_batches.resize(PASSES)
	var idle_mem_before := OS.get_static_memory_usage()
	var idle_total_us := 0
	for b in PASSES:
		var t0 := Time.get_ticks_usec()
		for _i in SCOPES_PER_PASS:
			if Trace.enabled:
				tr.begin("bench_scope")
			if Trace.enabled:
				tr.end("bench_scope")
		var dt := Time.get_ticks_usec() - t0
		idle_total_us += dt
		idle_batches[b] = float(dt) / float(SCOPES_PER_PASS)
	var idle_mem_delta := maxi(0, OS.get_static_memory_usage() - idle_mem_before)
	idle_batches.sort()

	# 1b. Idle unguarded direct call (`tr.begin` + `tr.end`) vs empty GDScript call-pair floor on this binary.
	var unguarded_batches := PackedFloat64Array()
	unguarded_batches.resize(PASSES)
	var unguarded_mem_before := OS.get_static_memory_usage()
	var unguarded_total_us := 0
	for b in PASSES:
		var t0 := Time.get_ticks_usec()
		for _i in SCOPES_PER_PASS:
			tr.begin("bench_scope")
			tr.end("bench_scope")
		var dt := Time.get_ticks_usec() - t0
		unguarded_total_us += dt
		unguarded_batches[b] = float(dt) / float(SCOPES_PER_PASS)
	var unguarded_mem_delta := maxi(0, OS.get_static_memory_usage() - unguarded_mem_before)
	unguarded_batches.sort()

	var noop_batches := PackedFloat64Array()
	noop_batches.resize(PASSES)
	for b in PASSES:
		var t0 := Time.get_ticks_usec()
		for _i in SCOPES_PER_PASS:
			_noop_scope("bench_scope")
			_noop_scope("bench_scope")
		noop_batches[b] = float(Time.get_ticks_usec() - t0) / float(SCOPES_PER_PASS)
	noop_batches.sort()

	# 2. Recording cost: 7 passes x 20,000 scopes, pre-allocated chunk (zero per-frame alloc).
	tr.start(PASSES * SCOPES_PER_PASS * 2 + 1024)
	tr.begin("bench_scope")  # warm string table once
	tr.end("bench_scope")
	var rec_batches := PackedFloat64Array()
	rec_batches.resize(PASSES)
	var rec_mem_before := OS.get_static_memory_usage()
	var rec_total_us := 0
	for b in PASSES:
		var t0 := Time.get_ticks_usec()
		for _i in SCOPES_PER_PASS:
			tr.begin("bench_scope")
			tr.end("bench_scope")
		var dt := Time.get_ticks_usec() - t0
		rec_total_us += dt
		rec_batches[b] = float(dt) / float(SCOPES_PER_PASS)
	var rec_mem_delta := maxi(0, OS.get_static_memory_usage() - rec_mem_before)
	tr.stop()
	tr.clear()
	rec_batches.sort()

	# 3. 60 s of 500 scopes a frame (3,600 frames x 500 = 1,800,000 scopes = 3,600,000 half-events) < 200 MB.
	var long_mem_before := OS.get_static_memory_usage()
	var long_t0 := Time.get_ticks_usec()
	tr.start()
	var scope_names: PackedStringArray = PackedStringArray(["physics", "ai", "anim", "render_prep", "audio"])
	for _f in 3600:
		tr.mark_frame()
		for s in 500:
			var sn := scope_names[s % 5]
			tr.begin(sn)
			tr.end(sn)
	tr.stop()
	var long_cpu_ms := (Time.get_ticks_usec() - long_t0) / 1000.0
	var long_buf_bytes := tr.memory_bytes()
	var long_static_delta := maxi(0, OS.get_static_memory_usage() - long_mem_before)
	var long_events := tr.event_count()
	var long_dropped := tr.dropped_events()
	tr.clear()

	return {
		"idle_us_per_scope_best": idle_batches[0],
		"idle_us_per_scope_median": idle_batches[3],
		"idle_us_per_scope_max": idle_batches[6],
		"idle_cpu_ms": idle_total_us / 1000.0,
		"idle_alloc_bytes": idle_mem_delta,
		"idle_unguarded_us_per_scope_best": unguarded_batches[0],
		"idle_unguarded_us_per_scope_median": unguarded_batches[3],
		"idle_unguarded_us_per_scope_max": unguarded_batches[6],
		"idle_unguarded_cpu_ms": unguarded_total_us / 1000.0,
		"idle_unguarded_alloc_bytes": unguarded_mem_delta,
		"noop_call_pair_us_best": noop_batches[0],
		"noop_call_pair_us_median": noop_batches[3],
		"recording_us_per_scope_best": rec_batches[0],
		"recording_us_per_scope_median": rec_batches[3],
		"recording_us_per_scope_max": rec_batches[6],
		"recording_cpu_ms": rec_total_us / 1000.0,
		"recording_alloc_bytes": rec_mem_delta,
		"long_run_60s": {
			"frames": 3600,
			"scopes_per_frame": 500,
			"event_count": long_events,
			"dropped_events": long_dropped,
			"memory_bytes": long_buf_bytes,
			"static_mem_delta_bytes": long_static_delta,
			"cpu_ms": long_cpu_ms,
		},
	}
