extends Node3D

# A script keeps the drawing buffers of a view, from a CompositorEffect, for longer than the view is there: C# does until it collects
# garbage. The view must free them when it goes, and the script's reference can then end on any thread.


class Keeper extends CompositorEffect:
	var kept: RenderSceneBuffers

	func _init() -> void:
		effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT

	func _render_callback(_type: int, data: RenderData) -> void:
		kept = data.get_render_scene_buffers()


func _ready() -> void:
	var before := await _texture_mb()
	var view := SubViewport.new()
	view.size = Vector2i(1024, 1024)
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	view.own_world_3d = true
	var keeper := Keeper.new()
	var camera := Camera3D.new()
	camera.compositor = Compositor.new()
	camera.compositor.compositor_effects = [keeper]
	view.add_child(camera)
	add_child(view)
	var drawn := await _texture_mb()

	view.free()
	var gone := await _texture_mb()
	var held := keeper.kept != null
	print("texture memory: %.1f MB before the view, %.1f with it, %.1f after it" % [before, drawn, gone])
	keeper.kept = null # The last one, on the main thread. With --render-thread separate that is not the one that draws.

	var good := held and drawn > before + 8.0 and gone < before + 1.0
	print("OK" if good else "FAIL")
	get_tree().quit(0 if good else 1)


func _texture_mb() -> float:
	for i: int in 10:
		await RenderingServer.frame_post_draw
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TEXTURE_MEM_USED) / 1048576.0
