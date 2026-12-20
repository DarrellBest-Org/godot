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
	print("BUILD MIRROR " + JSON.stringify(stats))
	first.free()
	second.free()
	quit(0)
