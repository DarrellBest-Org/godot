extends RefCounted
## Records frame times over a window and summarizes them: frame interval (what the player feels), and the
## renderer's own CPU and GPU time for the main viewport. Raw samples are kept for the report.
## With Godot's timestamps on (the game started with --gpu-profile, as `--perf` runs are), also the GPU time of
## every render pass (PASS-MS), per viewport: "viewport 0/Render Opaque Pass" and so on.
##
## The main thread's part of each frame (CPU-MS):
## - `process_ms`: from SceneTree.process_frame to RenderingServer.frame_pre_draw, just before drawing: every
##   script's and node's _process, deferred calls, timers, tweens, navigation, the wait for a separate render thread.
##   A headless run draws nothing and never sends frame_pre_draw: there it ends with the tweens. Godot times scripts
##   on their own only under a debugger, so script time cannot be told from the engine's own node processing here.
## - `physics_ms`: per physics step, from SceneTree.physics_frame to the end of the frame's steps: _physics_process,
##   navigation and the physics server's step. Contact callbacks are flushed before that signal, so those of a
##   frame's first step are left out. Frames without a step add no sample.
## - `threads`: CPU time of each thread over the recording, from the operating system (Linux only: Godot has no call for
##   it). Time on the CPU, not waiting: other programs on the machine add little to it.

## A recording lasts at least this many frames, however slow: two or three are lost to the frames in flight.
const MIN_FRAMES := 5
## Reading the timestamps takes about 0.0015 ms a pass (a frame of the pool has hundreds): after the first
## FREE_READS frames, only as many frames are read as keep it under this much a frame on average.
const READ_MS_A_FRAME := 0.05
const FREE_READS := 20

var frame_ms: PackedFloat32Array = []
var cpu_ms: PackedFloat32Array = []
var gpu_ms: PackedFloat32Array = []

## Per pass ("viewport N/pass name"): its GPU milliseconds, one entry per frame it ran in.
var pass_ms: Dictionary[String, PackedFloat32Array] = {}
## Per viewport ("viewport N", Godot's draw order; "frame" = outside any viewport): its passes' GPU ms summed.
var viewport_ms: Dictionary[String, PackedFloat32Array] = {}
## What reading the timestamps cost the main thread, per captured frame (ms).
var read_ms: PackedFloat32Array = []

## Every pass of every viewport and outside them, summed: the GPU's whole frame (render_gpu_ms is the main view alone).
var gpu_total_ms: PackedFloat32Array = []
var process_ms: PackedFloat32Array = []
var physics_ms: PackedFloat32Array = []
var draw_calls: PackedFloat32Array = []
## What sample() itself cost the main thread, per frame (ms), reading the timestamps included. Not in process_ms.
var record_ms: PackedFloat32Array = []

var _viewport: RID
var _tree: SceneTree
var _tween: Tween
var _read_allowance := 0.0
var _keys: Dictionary[String, Dictionary] = {}
var _process_from := 0
var _physics_from := 0
var _physics_steps := 0
var _video_peak := 0
var _texture_peak := 0
var _threads_before: Dictionary[String, Dictionary] = {}
var _threads: Variant = null
var _started_usec := 0
var _timestamps_frame := -1
var _last_usec := 0


func start(viewport: Viewport) -> void:
	_viewport = viewport.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(_viewport, true)
	frame_ms.clear()
	cpu_ms.clear()
	gpu_ms.clear()
	pass_ms.clear()
	viewport_ms.clear()
	read_ms.clear()
	gpu_total_ms.clear()
	process_ms.clear()
	physics_ms.clear()
	draw_calls.clear()
	record_ms.clear()
	_timestamps_frame = -1
	_read_allowance = 0.0
	_last_usec = 0
	_process_from = 0
	_physics_from = 0
	_physics_steps = 0
	_video_peak = 0
	_texture_peak = 0
	stop()
	_threads = null
	_tree = Engine.get_main_loop() as SceneTree
	_tree.physics_frame.connect(_on_physics_frame)
	if DisplayServer.get_name() == "headless":
		# Called every frame, after the timers and every tween made before it, whatever the game's pause or time scale.
		_tween = _tree.create_tween().set_loops().set_pause_mode(Tween.TWEEN_PAUSE_PROCESS).set_ignore_time_scale()
		_tween.tween_method(func(_at: float) -> void: _on_processed(), 0.0, 1.0, 3600.0)
	else:
		RenderingServer.frame_pre_draw.connect(_on_processed)
	_started_usec = Time.get_ticks_usec()
	_threads_before = _read_threads()


## Ends the recording: nothing of the recorder runs in later frames. summary() calls it.
func stop() -> void:
	if _tree == null:
		return
	_threads = _thread_stats(_read_threads(), (Time.get_ticks_usec() - _started_usec) / 1000.0)
	_tree.physics_frame.disconnect(_on_physics_frame)
	if _tween != null:
		_tween.kill()
		_tween = null
	else:
		RenderingServer.frame_pre_draw.disconnect(_on_processed)
	_tree = null


func _on_physics_frame() -> void:
	if _physics_steps == 0:
		_physics_from = Time.get_ticks_usec()
	_physics_steps += 1


func _on_processed() -> void:
	if _process_from != 0:
		process_ms.append((Time.get_ticks_usec() - _process_from) / 1000.0)
		_process_from = 0


## Records for ``seconds`` of real time, and past that until MIN_FRAMES frames are in. Not a SceneTree timer: it
## counts down by the frame's delta, so one frame longer than the window (the first after a load, or any on a
## software renderer) ended the recording with nothing in it.
func record(tree: SceneTree, viewport: Viewport, seconds: float) -> void:
	start(viewport)
	var until := Time.get_ticks_usec() + int(seconds * 1e6)
	while Time.get_ticks_usec() < until or frame_ms.size() < MIN_FRAMES:
		await tree.process_frame
		sample()


## Call once per rendered frame.
func sample() -> void:
	var now := Time.get_ticks_usec()
	if _last_usec != 0:
		frame_ms.append((now - _last_usec) / 1000.0)
		cpu_ms.append(RenderingServer.viewport_get_measured_render_time_cpu(_viewport)
				+ RenderingServer.get_frame_setup_time_cpu())
		gpu_ms.append(RenderingServer.viewport_get_measured_render_time_gpu(_viewport))
		if _physics_steps > 0:
			physics_ms.append((now - _physics_from) / 1000.0 / _physics_steps)
		draw_calls.append(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
		_video_peak = maxi(_video_peak, int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)))
		_texture_peak = maxi(_texture_peak, int(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED)))
		_sample_passes()
		record_ms.append((Time.get_ticks_usec() - now) / 1000.0)
	_physics_steps = 0
	_last_usec = now
	_process_from = Time.get_ticks_usec()


## Reads the last captured frame's timestamps (once per captured frame; they lag the frame being sampled by the
## frames in flight, so compare medians, not single frames). A pass's time is the gap to the next timestamp, as
## Godot's own --gpu-profile print counts it; "> X" / "< X" open and close scopes and their gaps are not booked.
func _sample_passes() -> void:
	_read_allowance = minf(_read_allowance + READ_MS_A_FRAME, 0.0)
	if _read_allowance < 0.0 and read_ms.size() >= FREE_READS:
		return
	var rd := RenderingServer.get_rendering_device()
	if rd == null:
		return
	var count := rd.get_captured_timestamps_count()
	var frame := rd.get_captured_timestamps_frame()
	if count < 2 or frame == _timestamps_frame:
		return
	_timestamps_frame = frame
	var began := Time.get_ticks_usec()
	var totals: Dictionary[String, float] = {}
	var scopes: Dictionary[String, float] = {}
	var scope := "frame"
	var keys := _keys_of(scope)
	var from := rd.get_captured_timestamp_gpu_time(0)
	for i in count - 1:
		var name := rd.get_captured_timestamp_name(i)
		var to := rd.get_captured_timestamp_gpu_time(i + 1)
		var gap := (to - from) / 1e6
		from = to
		var first := name.unicode_at(0)
		if first == 62 or first == 60:  # ">" and "<"
			if name.begins_with("> Render Viewport "):
				scope = "viewport " + name.trim_prefix("> Render Viewport ")
				keys = _keys_of(scope)
			elif name.begins_with("< Render Viewport "):
				scope = "frame"
				keys = _keys_of(scope)
			continue
		var key: Variant = keys.get(name)
		if key == null:
			# Godot names a viewport's last timestamp by the viewport's id, another one in every run.
			key = scope + "/" + ("vp_end" if name.begins_with("vp_end_") else name)
			keys[name] = key
		totals[key] = totals.get(key, 0.0) + gap  # a pass that runs twice in a scope (Tonemap) counts once, summed
		scopes[scope] = scopes.get(scope, 0.0) + gap
	for key in totals:
		if not pass_ms.has(key):
			pass_ms[key] = PackedFloat32Array()
		pass_ms[key].append(totals[key])
	var whole := 0.0
	for owner in scopes:
		whole += scopes[owner]
		if not viewport_ms.has(owner):
			viewport_ms[owner] = PackedFloat32Array()
		viewport_ms[owner].append(scopes[owner])
	gpu_total_ms.append(whole)
	read_ms.append((Time.get_ticks_usec() - began) / 1000.0)
	if read_ms.size() >= FREE_READS:
		_read_allowance = -read_ms[-1]


## The pass keys ("viewport N/pass name") made so far in a scope, by Godot's name: joining strings every frame was a
## good part of what reading the timestamps cost.
func _keys_of(scope: String) -> Dictionary:
	if not _keys.has(scope):
		_keys[scope] = {}
	return _keys[scope]


func summary(include_samples: bool) -> Dictionary:
	stop()
	var result := {
		"frames": frame_ms.size(),
		"frame_ms": _stats(frame_ms),
		"render_cpu_ms": _stats(cpu_ms),
		"render_gpu_ms": _stats(gpu_ms),
		"gpu_total_ms": _stats(gpu_total_ms),
		"gpu_frames": gpu_total_ms.size(),  # fewer than frames: not every frame's timestamps are read
		"process_ms": _stats(process_ms),
		"physics_ms": _stats(physics_ms),
		"physics_frames": physics_ms.size(),
		"threads": _threads,
		"record_ms": _stats(record_ms),
		"passes_gpu_ms": _pass_stats(),
		"viewports_gpu_ms": _viewport_stats(),
		"main_viewport": _main_viewport(),
		"timestamp_read_ms": _stats(read_ms),
		"memory": {
			"static_bytes": OS.get_static_memory_usage(),
			"static_peak_bytes": OS.get_static_memory_peak_usage(),
			"video_bytes": int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)),
			"texture_bytes": int(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED)),
			"video_peak_bytes": _video_peak,
			"texture_peak_bytes": _texture_peak,
		},
		"scene": {
			"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
			"draw_calls_max": int(_stats(draw_calls).get("max", 0)),
			"primitives": int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)),
			"objects": int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME)),
			"nodes": int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)),
		},
	}
	if include_samples:
		result["samples"] = {"frame_ms": Array(frame_ms), "render_cpu_ms": Array(cpu_ms),
				"render_gpu_ms": Array(gpu_ms), "gpu_total_ms": Array(gpu_total_ms), "process_ms": Array(process_ms),
				"physics_ms": Array(physics_ms)}
	return result


## The viewport whose summed passes come closest to the measured main-viewport GPU time (the one the player sees;
## the others are mirrors, probes, SubViewports), or "" without timestamps.
func _main_viewport() -> String:
	if gpu_ms.is_empty():
		return ""
	var measured: float = _stats(gpu_ms)["median"]
	var best := ""
	var gap := INF
	for owner in viewport_ms:
		var difference := absf(float(_stats(viewport_ms[owner])["median"]) - measured)
		if owner != "frame" and difference < gap:
			best = owner
			gap = difference
	return best


## Each viewport's summed pass time (median, p95, frames): which viewport costs what (a mirror, a probe, the view).
func _viewport_stats() -> Dictionary:
	var result := {}
	for owner in viewport_ms:
		var stats := _stats(viewport_ms[owner])
		result[owner] = {"median": stats["median"], "p95": stats["p95"], "frames": viewport_ms[owner].size()}
	return result


## Each pass's median and p95 GPU ms and how many frames it ran in, slowest median first; empty without
## timestamps.
func _pass_stats() -> Array:
	var rows: Array = []
	for key in pass_ms:
		var stats := _stats(pass_ms[key])
		rows.append({"pass": key, "median": stats["median"], "p95": stats["p95"], "frames": pass_ms[key].size()})
	rows.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a["median"] > b["median"])
	return rows


## Each thread's CPU time so far, by its id: name and nanoseconds, from /proc (Linux; empty elsewhere).
static func _read_threads() -> Dictionary[String, Dictionary]:
	var found: Dictionary[String, Dictionary] = {}
	if not OS.has_feature("linux"):
		return found
	for id in DirAccess.get_directories_at("/proc/self/task"):
		var times := FileAccess.open("/proc/self/task/%s/schedstat" % id, FileAccess.READ)
		var name := FileAccess.open("/proc/self/task/%s/comm" % id, FileAccess.READ)
		if times != null and name != null:  # a thread may end meanwhile
			found[id] = {"name": name.get_line(), "ns": times.get_line().get_slice(" ", 0).to_int()}
	return found


## CPU milliseconds a frame of the main thread, of all threads together, and of each thread name (threads that share a
## name summed), busiest first; null where the system does not say. A thread that ended during the recording is missed.
func _thread_stats(after: Dictionary[String, Dictionary], wall_ms: float) -> Variant:
	if after.is_empty() or frame_ms.is_empty():
		return null
	var main := str(OS.get_process_id())
	var by_name: Dictionary[String, Dictionary] = {}
	var all := 0.0
	var main_ms := 0.0
	for id in after:
		var before: int = _threads_before[id]["ns"] if _threads_before.has(id) else 0
		var spent := (int(after[id]["ns"]) - before) / 1e6
		var name := "main" if id == main else str(after[id]["name"])
		if not by_name.has(name):
			by_name[name] = {"name": name, "threads": 0, "ms": 0.0}
		by_name[name]["threads"] += 1
		by_name[name]["ms"] += spent
		all += spent
		if id == main:
			main_ms = spent
	var rows: Array = by_name.values()
	rows.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a["ms"] > b["ms"])
	for row: Dictionary in rows:
		row["share_of_a_core"] = row["ms"] / wall_ms
		row["ms_per_frame"] = row["ms"] / frame_ms.size()
		row.erase("ms")
	return {"main_ms_per_frame": main_ms / frame_ms.size(), "all_ms_per_frame": all / frame_ms.size(), "by_name": rows}


static func _stats(values: PackedFloat32Array) -> Dictionary:
	if values.is_empty():
		return {}
	var sorted := values.duplicate()
	sorted.sort()
	var total := 0.0
	for value in sorted:
		total += value
	return {
		"mean": total / sorted.size(),
		"median": _percentile(sorted, 0.5),
		"p95": _percentile(sorted, 0.95),
		"p99": _percentile(sorted, 0.99),
		"max": sorted[-1],
		"min": sorted[0],
	}


static func _percentile(sorted: PackedFloat32Array, q: float) -> float:
	var position := q * (sorted.size() - 1)
	var low := int(floor(position))
	var high := mini(low + 1, sorted.size() - 1)
	return lerpf(sorted[low], sorted[high], position - low)
