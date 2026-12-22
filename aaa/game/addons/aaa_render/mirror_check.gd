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
	print("BUILD MIRROR " + JSON.stringify(stats))
	first.free()
	second.free()
	quit(0)
