extends Node3D
## What the frame costs with a MultiMesh of 10,000, 100,000 and 1,000,000 instances, all drawn and culled on the GPU. Most
## of them are out of view. COUNTS=10000,100000 picks other numbers, FRAMES=60 how many frames to measure. Prints one line of
## JSON for each. The pass times need --gpu-profile.

const SETTLE := 30 # Frames before measuring, or as many as are measured if those are fewer.

var _device := RenderingServer.get_rendering_device()


func _ready() -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var counts := PackedStringArray(["10000", "100000", "1000000"])
	if OS.has_environment("COUNTS"):
		counts = OS.get_environment("COUNTS").split(",")
	var frames := OS.get_environment("FRAMES").to_int() if OS.has_environment("FRAMES") else 300
	var viewport := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.8, 0.5, 0.0)
	add_child(sun)
	var camera := Camera3D.new()
	camera.position = Vector3(0, 3, 0)
	camera.far = 150.0
	add_child(camera)
	print(JSON.stringify({"gpu": RenderingServer.get_video_adapter_name(), "driver": OS.get_video_adapter_driver_info(), "engine": Engine.get_version_info().hash, "size": get_viewport().get_visible_rect().size, "frames": frames}))

	for count in counts:
		var node := MultiMeshInstance3D.new()
		node.multimesh = _field(count.to_int())
		add_child(node)
		for culled: bool in [false, true]:
			node.multimesh.gpu_culling = culled
			camera.rotation = Vector3.ZERO
			for i in mini(SETTLE, frames):
				await RenderingServer.frame_post_draw
			var processor := PackedFloat64Array()
			var card := PackedFloat64Array()
			var passes: Dictionary[String, PackedFloat64Array] = {}
			for i in frames:
				camera.rotation.y = TAU * i / frames
				await RenderingServer.frame_post_draw
				processor.append(RenderingServer.viewport_get_measured_render_time_cpu(viewport))
				card.append(RenderingServer.viewport_get_measured_render_time_gpu(viewport))
				_add_passes(passes)
			var result := {"instances": count.to_int(), "gpu_culling": culled, "cpu_ms": _summary(processor), "gpu_ms": _summary(card)}
			if not passes.is_empty():
				var summaries := {}
				for pass_name in passes:
					summaries[pass_name] = _summary(passes[pass_name])
				result["passes_gpu_ms"] = summaries
			if culled:
				var commands := RenderingServer.multimesh_get_culled_command_buffer_rd_rid(node.multimesh.get_rid())
				result["kept_in_last_frame"] = _device.buffer_get_data(commands).decode_u32(4)
			print(JSON.stringify(result))
		node.free()
	get_tree().quit()


## Adds the time of each pass that this is about, from where it starts to where the next one does.
func _add_passes(passes: Dictionary[String, PackedFloat64Array]) -> void:
	for i in _device.get_captured_timestamps_count() - 1:
		var pass_name := _device.get_captured_timestamp_name(i)
		if pass_name.begins_with("Cull MultiMesh") or pass_name.contains("Depth Pre-Pass") or pass_name == "Render Opaque Pass":
			if not passes.has(pass_name):
				passes[pass_name] = PackedFloat64Array()
			passes[pass_name].append((_device.get_captured_timestamp_gpu_time(i + 1) - _device.get_captured_timestamp_gpu_time(i)) / 1e6)


static func _summary(times: PackedFloat64Array) -> Dictionary:
	times.sort()
	return {"median": snappedf(times[times.size() / 2], 0.001), "p95": snappedf(times[mini(times.size() * 95 / 100, times.size() - 1)], 0.001)}


## Stones on a square field, as dense for every number.
static func _field(count: int) -> MultiMesh:
	var stone := SphereMesh.new()
	stone.radial_segments = 12
	stone.rings = 6
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.mesh = stone
	multimesh.instance_count = count
	var side := ceili(sqrt(count))
	var buffer := PackedFloat32Array()
	buffer.resize(count * 12)
	for i in count:
		var at := i * 12
		buffer[at] = 1.0
		buffer[at + 5] = 1.0
		buffer[at + 10] = 1.0
		buffer[at + 3] = (i % side - side / 2.0) * 2.0
		buffer[at + 11] = (i / side - side / 2.0) * 2.0
	multimesh.buffer = buffer
	return multimesh
