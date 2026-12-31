extends "res://slices/dof/dof_check.gd"
## What AaaDepthOfField costs the GPU (`aaa dof-edges --cost`):
##
##     godot --gpu-profile --disable-vsync --path game --script res://slices/dof/dof_cost.gd -- <request.json>
##
## The request: `out` (folder), `width`, `height`, `f_stop`, `rounds`, `seconds`. The two cases dof_edges.gd draws, as
## the HIGH preset draws them, timed in turn with the effect and with none. Writes cost.json and a picture of each side.

const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")
const Edges := preload("res://slices/dof/dof_edges.gd")
const SETTLE_FRAMES := 12  # frames in flight when the side changes, whose timings belong to the other one
const DEVICE_TYPES := {
	RenderingDevice.DEVICE_TYPE_DISCRETE_GPU: "discrete", RenderingDevice.DEVICE_TYPE_INTEGRATED_GPU: "integrated",
	RenderingDevice.DEVICE_TYPE_VIRTUAL_GPU: "virtual", RenderingDevice.DEVICE_TYPE_CPU: "cpu",
}
const SIDES := {"effect": "ours", "none": "sharp"}


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: dof_cost.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	_size = Vector2i(int(request["width"]), int(request["height"]))
	_stop = float(request["f_stop"])
	_build()
	root.disable_3d = true
	Edges.use_high(_viewport)
	var names := SIDES.keys()
	var cases := {}
	for case in Edges.EDGE_CASES:
		_scene.case = case
		for side: String in names:
			_lens(SIDES[side])
			await _draw(FRAMES["msaa"])
			_viewport.get_texture().get_image().save_exr(out.path_join("%s_%s.exr" % [case, side]))
		var rounds := []
		for number in int(request["rounds"]):
			var timed := {}
			# Which side goes first alternates, so a clock that drifts one way does not favour a side.
			for i in names.size():
				var side: String = names[(i + number) % names.size()]
				_lens(SIDES[side])
				await _draw(SETTLE_FRAMES)
				var recorder := PerfRecorder.new()
				await recorder.record(self, _viewport, float(request["seconds"]))
				var summary := recorder.summary(false)
				timed[side] = {
					"gpu_total_ms": summary["gpu_total_ms"].get("median"), "gpu_frames": summary["gpu_frames"],
				}
			rounds.append(timed)
		cases[case] = rounds
	var file := FileAccess.open(out.path_join("cost.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"software": RenderingServer.get_video_adapter_type() == RenderingDevice.DEVICE_TYPE_CPU,
		"vendor": RenderingServer.get_video_adapter_vendor(),
		"device_type": DEVICE_TYPES.get(RenderingServer.get_video_adapter_type(), "other"),
		"api_version": RenderingServer.get_video_adapter_api_version(), "driver_info": Array(OS.get_video_adapter_driver_info()),
		"size": [_size.x, _size.y],
		"preset": "high", "rings": _effect().rings, "cases": cases,
	}, "\t"))
	file.close()
	print("BUILD DOF_COST %d cases" % cases.size())
	quit(0)


func _draw(frames: int) -> void:
	for i in frames:
		await RenderingServer.frame_post_draw
