extends Node3D

# Reading a viewport's measured render time must not wait for the frame that another thread is drawing:
# a game that shows its own performance would otherwise gain nothing from `--render-thread separate`.

const FRAMES := 40
const DRAWING := 50 # Milliseconds that each frame takes to draw.
const ALLOWED := 5.0 # Milliseconds that a read may take.


class Slow extends CompositorEffect:
	func _init() -> void:
		effect_callback_type = EFFECT_CALLBACK_TYPE_POST_OPAQUE

	func _render_callback(_type: int, _data: RenderData) -> void:
		OS.delay_msec(DRAWING)


func _ready() -> void:
	var camera := Camera3D.new()
	camera.compositor = Compositor.new()
	camera.compositor.compositor_effects = [Slow.new()]
	add_child(camera)
	var viewport := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(viewport, true)

	var worst := 0.0
	var measured := 0.0
	for i: int in FRAMES:
		await get_tree().process_frame
		var before := Time.get_ticks_usec()
		var cpu := RenderingServer.viewport_get_measured_render_time_cpu(viewport)
		var _gpu := RenderingServer.viewport_get_measured_render_time_gpu(viewport)
		if i >= 10:
			worst = maxf(worst, (Time.get_ticks_usec() - before) / 1000.0)
			measured = maxf(measured, cpu)
	var good := worst < ALLOWED and measured >= DRAWING
	print("%s: reading took %.3f ms at most, while a frame was measured at %.1f ms" % ["OK" if good else "FAIL", worst, measured])
	get_tree().quit(0 if good else 1)
