extends Node3D

# A viewport's measured render time must stay possible when the frame is flushed while the viewport draws,
# as happens when more data is uploaded than the staging buffer holds.

const FRAMES := 60
const PAUSE := 80 # Milliseconds between frames. A begin and an end from two frames have it between them.


class Flush extends CompositorEffect:
	var on := false
	var _buffer: RID

	func _init() -> void:
		effect_callback_type = EFFECT_CALLBACK_TYPE_POST_OPAQUE

	func _render_callback(_type: int, _data: RenderData) -> void:
		var device := RenderingServer.get_rendering_device()
		if not _buffer.is_valid():
			_buffer = device.storage_buffer_create(16)
		if on:
			device.buffer_get_data(_buffer)

	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE and _buffer.is_valid():
			RenderingServer.get_rendering_device().free_rid(_buffer)


func _ready() -> void:
	var flush := Flush.new()
	var camera := Camera3D.new()
	camera.compositor = Compositor.new()
	camera.compositor.compositor_effects = [flush]
	add_child(camera)
	var viewport := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)

	var worst := 0.0
	var least := 0.0
	for i: int in FRAMES * 2:
		# Now and then, and at other places in the row of frames that are in flight.
		flush.on = i >= FRAMES and i % 5 < 2
		OS.delay_msec(PAUSE)
		await RenderingServer.frame_post_draw
		if i < 10:
			continue
		for time: float in [
			RenderingServer.viewport_get_measured_render_time_gpu(viewport),
			RenderingServer.viewport_get_measured_render_time_cpu(viewport),
		]:
			worst = maxf(worst, time)
			least = minf(least, time)
	var good := worst > 0.0 and worst < PAUSE and least >= 0.0
	print("%s: measured times between %.3f and %.3f ms, with %d ms between frames that must not count" % ["OK" if good else "FAIL", least, worst, PAUSE])
	get_tree().quit(0 if good else 1)
