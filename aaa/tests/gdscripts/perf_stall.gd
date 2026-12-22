## Test helper: records frame times for 0.2 s while every frame takes 0.3 s, longer than the whole window, as on a
## software renderer, and prints "PERF_STALL <json>" with what was recorded.
##     godot --headless --path <project> --script perf_stall.gd
extends SceneTree

const WINDOW_SECONDS := 0.2
const FRAME_MSEC := 300


func _initialize() -> void:
	process_frame.connect(func() -> void: OS.delay_msec(FRAME_MSEC))
	_run.call_deferred()


func _run() -> void:
	var recorder: RefCounted = (load("res://addons/aaa_harness/perf_recorder.gd") as GDScript).new()
	await recorder.call(&"record", self, root, WINDOW_SECONDS)
	var summary: Dictionary = recorder.call(&"summary", false)
	print("PERF_STALL " + JSON.stringify({"frames": summary["frames"], "median_ms": summary["frame_ms"].get("median", 0.0)}))
	quit()
