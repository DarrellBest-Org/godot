extends RefCounted
## Records frame times over a window and summarizes them: frame interval (what the player feels), and the
## renderer's own CPU and GPU time for the main viewport. Raw samples are kept for the report.
## With Godot's timestamps on (the game started with --gpu-profile, as `--perf` runs are), also the GPU time of
## every render pass (PASS-MS), per viewport: "viewport 0/Render Opaque Pass" and so on.

const MemoryInspector := preload("res://addons/aaa_core/memory_inspector.gd")

## A recording lasts at least this many frames, however slow: two or three are lost to the frames in flight.
const MIN_FRAMES := 5
## How often soak memory/node/resource counters are sampled during a perf run (0.5 s = zero per-frame heap cost).
const SOAK_INTERVAL_USEC := 500000

var soak_interval_usec := SOAK_INTERVAL_USEC
var frame_ms: PackedFloat32Array = []
var cpu_ms: PackedFloat32Array = []
var gpu_ms: PackedFloat32Array = []
var soak_t_s: PackedFloat64Array = []
var soak_ram_bytes: PackedInt64Array = []
var soak_vram_bytes: PackedInt64Array = []
var soak_nodes: PackedInt64Array = []
var soak_resources: PackedInt64Array = []

## Per pass ("viewport N/pass name"): its GPU milliseconds, one entry per frame it ran in.
var pass_ms: Dictionary[String, PackedFloat32Array] = {}
## Per viewport ("viewport N", Godot's draw order; "frame" = outside any viewport): its passes' GPU ms summed.
var viewport_ms: Dictionary[String, PackedFloat32Array] = {}
## What reading the timestamps cost the main thread, per captured frame (ms).
var read_ms: PackedFloat32Array = []

var _viewport: RID
var _timestamps_frame := -1
var _last_usec := 0
var _soak_start_usec := 0
var _last_soak_usec := 0


func start(viewport: Viewport) -> void:
	_viewport = viewport.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(_viewport, true)
	frame_ms.clear()
	cpu_ms.clear()
	gpu_ms.clear()
	soak_t_s.clear()
	soak_ram_bytes.clear()
	soak_vram_bytes.clear()
	soak_nodes.clear()
	soak_resources.clear()
	pass_ms.clear()
	viewport_ms.clear()
	read_ms.clear()
	_timestamps_frame = -1
	_last_usec = 0
	_soak_start_usec = Time.get_ticks_usec()
	_last_soak_usec = 0
	_sample_soak(_soak_start_usec)


## Records for ``seconds`` of real time, and past that until MIN_FRAMES frames are in. Not a SceneTree timer: it
## counts down by the frame's delta, so one frame longer than the window (the first after a load, or any on a
## software renderer) ended the recording with nothing in it.
func record(tree: SceneTree, viewport: Viewport, seconds: float) -> void:
	start(viewport)
	var until := Time.get_ticks_usec() + int(seconds * 1e6)
	while Time.get_ticks_usec() < until or frame_ms.size() < MIN_FRAMES:
		await tree.process_frame
		sample()


## Call once per rendered frame. No heap objects are allocated per frame.
func sample() -> void:
	var now := Time.get_ticks_usec()
	if _last_usec != 0:
		frame_ms.append((now - _last_usec) / 1000.0)
		cpu_ms.append(RenderingServer.viewport_get_measured_render_time_cpu(_viewport)
				+ RenderingServer.get_frame_setup_time_cpu())
		gpu_ms.append(RenderingServer.viewport_get_measured_render_time_gpu(_viewport))
		_sample_passes()
	if now - _last_soak_usec >= soak_interval_usec:
		_sample_soak(now)
	_last_usec = now


func _sample_soak(now_usec: int) -> void:
	_last_soak_usec = now_usec
	soak_t_s.append((now_usec - _soak_start_usec) / 1e6)
	soak_ram_bytes.append(OS.get_static_memory_usage())
	soak_vram_bytes.append(int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)))
	soak_nodes.append(int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)))
	soak_resources.append(int(Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT)))


## Reads the last captured frame's timestamps (once per captured frame; they lag the frame being sampled by the
## frames in flight, so compare medians, not single frames). A pass's time is the gap to the next timestamp, as
## Godot's own --gpu-profile print counts it; "> X" / "< X" open and close scopes and their gaps are not booked.
func _sample_passes() -> void:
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
	var scope := "frame"
	for i in count - 1:
		var name := rd.get_captured_timestamp_name(i)
		if name.begins_with("> Render Viewport "):
			scope = "viewport " + name.trim_prefix("> Render Viewport ")
		elif name.begins_with("< Render Viewport "):
			scope = "frame"
		if name.begins_with(">") or name.begins_with("<"):
			continue
		var gap := (rd.get_captured_timestamp_gpu_time(i + 1) - rd.get_captured_timestamp_gpu_time(i)) / 1e6
		var key := scope + "/" + name
		totals[key] = totals.get(key, 0.0) + gap  # a pass that runs twice in a scope (Tonemap) counts once, summed
	var scopes: Dictionary[String, float] = {}
	for key in totals:
		if not pass_ms.has(key):
			pass_ms[key] = PackedFloat32Array()
		pass_ms[key].append(totals[key])
		var owner := key.get_slice("/", 0)
		scopes[owner] = scopes.get(owner, 0.0) + totals[key]
	for owner in scopes:
		if not viewport_ms.has(owner):
			viewport_ms[owner] = PackedFloat32Array()
		viewport_ms[owner].append(scopes[owner])
	read_ms.append((Time.get_ticks_usec() - began) / 1000.0)


func summary(include_samples: bool, root: Node = null) -> Dictionary:
	var now := Time.get_ticks_usec()
	if _soak_start_usec > 0 and now > _last_soak_usec:
		_sample_soak(now)
	var video_bytes := int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED))
	var texture_bytes := int(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED))
	var buffer_bytes := int(Performance.get_monitor(Performance.RENDER_BUFFER_MEM_USED))
	# Note: Godot 4.7's RENDER_TEXTURE_MEM_USED counts all RD textures including render-target attachments, while
	# RENDER_VIDEO_MEM_USED is the driver/VMA total. Render-target bytes come from active viewports and shadow
	# atlases via MemoryInspector; the residual is allocator/driver overhead, not render targets.
	var memory := {
		"static_bytes": OS.get_static_memory_usage(),
		"static_peak_bytes": OS.get_static_memory_peak_usage(),
		"video_bytes": video_bytes,
		"texture_bytes": texture_bytes,
		"buffer_bytes": buffer_bytes,
		"allocator_overhead_bytes": maxi(0, video_bytes - texture_bytes - buffer_bytes),
	}
	if root != null:
		var holders := MemoryInspector.inspect(root, 5)
		memory["holders"] = holders
		memory["render_target_bytes"] = int((holders["totals"] as Dictionary).get("render_target_bytes", 0))
	var result := {
		"frames": frame_ms.size(),
		"frame_ms": _stats(frame_ms),
		"render_cpu_ms": _stats(cpu_ms),
		"render_gpu_ms": _stats(gpu_ms),
		"passes_gpu_ms": _pass_stats(),
		"viewports_gpu_ms": _viewport_stats(),
		"main_viewport": _main_viewport(),
		"timestamp_read_ms": _stats(read_ms),
		"memory": memory,
		"scene": {
			"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
			"primitives": int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)),
			"objects": int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME)),
			"nodes": int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)),
			"orphan_nodes": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)),
			"resources": int(Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT)),
		},
	}
	if include_samples:
		result["samples"] = {"frame_ms": Array(frame_ms), "render_cpu_ms": Array(cpu_ms),
				"render_gpu_ms": Array(gpu_ms)}
		result["soak"] = {
			"t_s": Array(soak_t_s),
			"ram_bytes": Array(soak_ram_bytes),
			"vram_bytes": Array(soak_vram_bytes),
			"nodes": Array(soak_nodes),
			"resources": Array(soak_resources),
		}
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
