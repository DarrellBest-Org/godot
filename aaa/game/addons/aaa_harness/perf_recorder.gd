extends RefCounted
## Records frame times over a window and summarizes them: frame interval (what the player feels), and the
## renderer's own CPU and GPU time for the main viewport. Raw samples are kept for the report.

var frame_ms: PackedFloat32Array = []
var cpu_ms: PackedFloat32Array = []
var gpu_ms: PackedFloat32Array = []

var _viewport: RID
var _last_usec := 0


func start(viewport: Viewport) -> void:
	_viewport = viewport.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(_viewport, true)
	frame_ms.clear()
	cpu_ms.clear()
	gpu_ms.clear()
	_last_usec = 0


## Call once per rendered frame.
func sample() -> void:
	var now := Time.get_ticks_usec()
	if _last_usec != 0:
		frame_ms.append((now - _last_usec) / 1000.0)
		cpu_ms.append(RenderingServer.viewport_get_measured_render_time_cpu(_viewport)
				+ RenderingServer.get_frame_setup_time_cpu())
		gpu_ms.append(RenderingServer.viewport_get_measured_render_time_gpu(_viewport))
	_last_usec = now


func summary(include_samples: bool) -> Dictionary:
	var result := {
		"frames": frame_ms.size(),
		"frame_ms": _stats(frame_ms),
		"render_cpu_ms": _stats(cpu_ms),
		"render_gpu_ms": _stats(gpu_ms),
		"memory": {
			"static_bytes": OS.get_static_memory_usage(),
			"static_peak_bytes": OS.get_static_memory_peak_usage(),
			"video_bytes": int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)),
			"texture_bytes": int(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED)),
		},
		"scene": {
			"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
			"primitives": int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)),
			"objects": int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME)),
			"nodes": int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)),
		},
	}
	if include_samples:
		result["samples"] = {"frame_ms": Array(frame_ms), "render_cpu_ms": Array(cpu_ms),
				"render_gpu_ms": Array(gpu_ms)}
	return result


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
