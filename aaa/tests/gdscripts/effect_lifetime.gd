## Test helper: makes every compositor effect of aaa_render, draws with it and drops it, then makes and drops one that never
## drew, and prints "EFFECT_LIFETIME <json>" with how many it went through. What it leaks, Godot reports on the way out.
##     godot --path <project> --render-thread separate --script effect_lifetime.gd
extends SceneTree


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	root.add_child(world)
	root.add_child(Camera3D.new())
	var effects: Array[GDScript] = [AaaSunShafts, AaaLens, AaaGrade, AaaMotionBlur, AaaAutoExposure, AaaSkinScatter]
	for script in effects:
		var effect := script.new() as CompositorEffect
		world.compositor = Compositor.new()
		world.compositor.compositor_effects = [effect]
		await RenderingServer.frame_post_draw
		world.compositor = null
		# With a separate render thread, stock Godot 4.7 can crash when an effect goes while a frame that uses it is drawn.
		for settle in 2:
			await RenderingServer.frame_post_draw
		effect = null
		script.new()
		await RenderingServer.frame_post_draw
	print("EFFECT_LIFETIME " + JSON.stringify({"effects": effects.size()}))
	quit()
