extends "res://addons/aaa_world/world_fly.gd"
## Flies the same lap through a streamed world for an hour and more, and writes down its memory as it goes (`aaa soak`;
## soak.py makes the report):
##   godot [--headless] --path game --script res://addons/aaa_world/world_soak.gd -- <request.json>
##
## A cycle is a lap and the wait until just the nearest tiles are left. It ends at the same place with the same tiles,
## so the `checkpoint` rows written there may be compared; the `sample` rows in between are for the graph and the peaks.
## Before every `reload_every`th cycle the whole world is freed and built again.
##
## The request is a flight's (see world_fly.gd) and: warmup_seconds, measure_seconds (from the first checkpoint after the
## warm-up to the last), sample_seconds and reload_every (0: never). `out` gets one JSON object a line, flushed
## at once: what was measured outlives a crash. Nothing is kept here, or the soak would measure itself.

const HEARTBEAT_SECONDS := 60.0  # soak.py takes a longer silence for a hang
## What draws, in soak.py's words.
const ADAPTERS := {
	RenderingDevice.DEVICE_TYPE_DISCRETE_GPU: "discrete",
	RenderingDevice.DEVICE_TYPE_INTEGRATED_GPU: "integrated",
	RenderingDevice.DEVICE_TYPE_VIRTUAL_GPU: "virtual",
	RenderingDevice.DEVICE_TYPE_CPU: "cpu",
	RenderingDevice.DEVICE_TYPE_OTHER: "other",
}

var _out: FileAccess
var _cycle := 0
var _reloads := 0
var _next_sample := 0.0
var _next_heartbeat := 0.0
var _static_peak := 0
var _video_peak := 0
var _texture_peak := 0


func _run() -> void:
	var source := _open()
	if source == null:
		quit(1)
		return
	_out = FileAccess.open(_request["out"], FileAccess.WRITE)
	if _out == null:
		push_error("cannot write %s: %s" % [_request["out"], error_string(FileAccess.get_open_error())])
		quit(1)
		return
	_began = Time.get_ticks_usec()
	_resumed = _began
	await _load(source)
	_write_line(_machine())
	var path: Array = _request["path"]
	var warm_from := INF
	while true:
		_cycle += 1
		var reload_every := int(_request["reload_every"])
		if reload_every > 0 and _cycle % reload_every == 0:
			await _reload(source)
		await _fly(path)
		await _settle_exactly()
		var at := _seconds()
		_sample("checkpoint")
		if at >= float(_request["warmup_seconds"]):
			warm_from = minf(warm_from, at)
			if at - warm_from >= float(_request["measure_seconds"]):
				break
	_write_line({"kind": "end", "t": _seconds()})
	_out.close()
	print("BUILD SOAK %s" % _request["out"])
	_world.free()
	quit(0)


func _load(source: AaaWorldSource) -> void:
	_build_world(source)
	_put(_request["path"][0])
	_streamer.source = source
	await _settle()


## Until exactly the tiles within the load radius are left. Which of those between the two radii are still there depends
## on how fast each lap's tiles came in, and one more would read as growth.
func _settle_exactly() -> void:
	var unload_radius := _streamer.unload_radius
	_streamer.unload_radius = _streamer.load_radius
	_streamer.retry_failed()  # has it look again at what it wants, though the camera stands still
	await _settle()
	_streamer.unload_radius = unload_radius


func _reload(source: AaaWorldSource) -> void:
	_world.free()
	_reloads += 1
	await _load(source)


func _seconds() -> float:
	return (Time.get_ticks_usec() - _began) / 1.0e6


func _record(done: int) -> void:
	_static_peak = maxi(_static_peak, OS.get_static_memory_usage())
	_video_peak = maxi(_video_peak, int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)))
	_texture_peak = maxi(_texture_peak, int(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED)))
	var at := (done - _began) / 1.0e6
	if at >= _next_sample:
		_next_sample = at + float(_request["sample_seconds"])
		_sample("sample")
	if at >= _next_heartbeat:
		_next_heartbeat = at + HEARTBEAT_SECONDS
		print("BUILD SOAK %d s, cycle %d, %.1f MB static, %.1f MB video" % [
			at, _cycle, OS.get_static_memory_usage() / 1048576.0,
			Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0])


## The memory and what is resident now, and the highest since the row before.
func _sample(kind: String) -> void:
	_write_line({
		"kind": kind, "t": _seconds(), "cycle": _cycle, "reloads": _reloads,
		"static_bytes": OS.get_static_memory_usage(),
		"process_bytes": _process_bytes(),
		"video_bytes": int(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)),
		"texture_bytes": int(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED)),
		# For the reader: video memory less these two is what Godot does not name, its upload buffers above all.
		"buffer_bytes": int(Performance.get_monitor(Performance.RENDER_BUFFER_MEM_USED)),
		"static_peak_bytes": _static_peak, "video_peak_bytes": _video_peak, "texture_peak_bytes": _texture_peak,
		"tiles": _streamer.stats()["loaded"],
		"objects": int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		"nodes": int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)),
		"resources": int(Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT)),
		"orphans": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)),
	})
	_static_peak = 0
	_video_peak = 0
	_texture_peak = 0


## The process's own memory, in RAM or swapped out, without mapped files. Linux only (null elsewhere): Godot has no call
## for it. Holds what Godot does not count: libraries, the graphics driver, holes between allocations.
static func _process_bytes() -> Variant:
	if not OS.has_feature("linux"):
		return null
	var status := FileAccess.open("/proc/self/status", FileAccess.READ)
	if status == null:
		return null
	var kilobytes := 0
	var line := status.get_line()
	while line != "":
		if line.begins_with("RssAnon:") or line.begins_with("VmSwap:"):
			kilobytes += line.get_slice(":", 1).to_int()
		line = status.get_line()
	return kilobytes * 1024 if kilobytes > 0 else null


func _machine() -> Dictionary:
	var version := Engine.get_version_info()
	return {
		"kind": "machine", "t": _seconds(),
		"gpu": RenderingServer.get_video_adapter_name(),
		"gpu_api": RenderingServer.get_video_adapter_api_version(),
		"adapter": ADAPTERS.get(RenderingServer.get_video_adapter_type(), "unknown"),
		"gpu_driver": " ".join(OS.get_video_adapter_driver_info()),
		"driver": RenderingServer.get_current_rendering_driver_name(),
		"headless": _headless,
		"renderer": RenderingServer.get_current_rendering_method(),
		"size": [root.size.x, root.size.y],
		"engine": "%s %s" % [version["string"], str(version["hash"]).left(12)],
		"debug_build": OS.is_debug_build(),
		"cpu": "%s, %d threads" % [OS.get_processor_name(), OS.get_processor_count()],
		"os": "%s %s" % [OS.get_name(), OS.get_version()],
	}


func _write_line(row: Dictionary) -> void:
	_out.store_line(JSON.stringify(row))
	_out.flush()
