extends SceneTree
## Checks AaaPlanarReflection's ownership of its receivers headless and prints one JSON line, for tests:
##
##     godot --headless --path game --script res://addons/aaa_render/mirror_check.gd


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var material := ShaderMaterial.new()
	material.shader = load("res://materials/shaders/surface_tile.gdshader")
	var first := AaaPlanarReflection.new()
	first.materials = [material]
	var second := AaaPlanarReflection.new()
	second.materials = [material]
	var stats := {}
	root.add_child(first)
	stats["first_added"] = first.receiver_count()
	root.add_child(second)
	stats["second_while_first_holds"] = second.receiver_count()
	root.remove_child(first)
	stats["first_removed"] = first.receiver_count()
	root.remove_child(second)
	root.add_child(first)
	stats["first_re_added"] = first.receiver_count()
	stats["texture_set"] = material.get_shader_parameter(&"reflection_texture") != null
	# A mirror that needs the oblique near plane claims its receivers only on an engine that has it.
	var guarded := ShaderMaterial.new()
	guarded.shader = material.shader
	var needy := AaaPlanarReflection.new()
	needy.materials = [guarded]
	needy.needs_oblique = true
	root.add_child(needy)
	stats["engine_has_oblique"] = AaaPlanarReflection.engine_has_oblique()
	stats["needs_oblique_claims"] = needy.receiver_count()
	root.remove_child(needy)
	needy.free()
	stats.merge(_check_view())
	print("BUILD MIRROR " + JSON.stringify(stats))
	first.free()
	second.free()
	quit(0)


## What the mirror's own camera shows: its layers, its reach, its neutral exposure, and an environment that keeps up
## with the scene's when the scene changes it.
func _check_view() -> Dictionary:
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.fog_enabled = true
	world.environment.fog_density = 0.01
	world.environment.ssr_enabled = true
	world.camera_attributes = CameraAttributesPractical.new()
	world.camera_attributes.auto_exposure_enabled = true
	root.add_child(world)
	var main := Camera3D.new()
	main.far = 500.0
	main.position.y = 2.0
	main.rotation_degrees.x = -30.0
	root.add_child(main)
	main.current = true
	var receiver := ShaderMaterial.new()
	receiver.shader = load("res://materials/shaders/surface_tile.gdshader")
	var mirror := AaaPlanarReflection.new()
	mirror.materials = [receiver]
	mirror.mirror_layers = 0xF
	mirror.far_limit = 120.0
	root.add_child(mirror)
	var camera := mirror.get_child(0, true).get_child(0) as Camera3D
	world.environment.fog_density = 0.04
	world.environment.background_energy_multiplier = 0.25
	mirror._process(0.0)
	var stats := {
		"view_layers": camera.cull_mask,
		"view_far": camera.far,
		"view_fog_density": camera.environment.fog_density,
		"view_background_energy": camera.environment.background_energy_multiplier,
		"view_ssr": camera.environment.ssr_enabled,
		"view_auto_exposure": camera.attributes.auto_exposure_enabled,
	}
	mirror.far_limit = 0.0
	mirror._process(0.0)
	stats["view_far_unlimited"] = camera.far
	# A mirror above the WorldEnvironment in the scene enters the tree before the world has an environment.
	root.remove_child(world)
	var early := AaaPlanarReflection.new()
	early.materials = [ShaderMaterial.new()]
	early.materials[0].shader = receiver.shader
	root.add_child(early)
	world.environment.tonemap_mode = Environment.TONE_MAPPER_ACES
	root.add_child(world)
	early._process(0.0)
	var late := (early.get_child(0, true).get_child(0) as Camera3D).environment
	stats["view_late_environment_linear"] = late != null and late.tonemap_mode == Environment.TONE_MAPPER_LINEAR
	for node: Node in [early, mirror, main, world]:
		root.remove_child(node)
		node.free()
	return stats
