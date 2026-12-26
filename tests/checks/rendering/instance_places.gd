extends Node3D

# More things with instance uniforms than the buffer has places for (4096 at its default size): the ones without a place
# must not print an error each time they change, and must get one once others are gone.

const FILLERS := 5000

var _errors := ErrorCount.new()


class ErrorCount extends Logger:
	var count := 0

	func _log_error(_function: String, _file: String, _line: int, _code: String, _rationale: String, _editor_notify: bool, _error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
		count += 1


func _ready() -> void:
	OS.add_logger(_errors)
	var shader := Shader.new()
	shader.code = "shader_type spatial; render_mode unshaded; instance uniform vec4 tint = vec4(1.0, 0.0, 0.0, 1.0); void fragment() { ALBEDO = tint.rgb; }"
	var material := ShaderMaterial.new()
	material.shader = shader
	var quad := QuadMesh.new()
	quad.size = Vector2(4, 4)
	quad.material = material
	var camera := Camera3D.new()
	camera.position.z = 2
	add_child(camera)
	var fillers := Node3D.new()
	add_child(fillers)
	var start := Time.get_ticks_usec()
	for i: int in FILLERS:
		var thing := MeshInstance3D.new()
		thing.mesh = quad
		thing.position = Vector3(0, 0, 100)
		fillers.add_child(thing)
	await _frames()
	var seen := MeshInstance3D.new()
	seen.mesh = quad
	add_child(seen)
	seen.set_instance_shader_parameter("tint", Color(0, 1, 0))
	await _frames()
	print("%d things made in %.1f ms" % [FILLERS, (Time.get_ticks_usec() - start) / 1000.0])
	for turn: int in 5:
		for thing: MeshInstance3D in fillers.get_children():
			thing.material_overlay = material if turn % 2 == 0 else null
		start = Time.get_ticks_usec()
		var probe := MeshInstance3D.new()
		probe.mesh = quad
		probe.free() # Frees an instance, which brings all others up to date first.
		print("one freed after all changed: %.1f ms" % ((Time.get_ticks_usec() - start) / 1000.0))
		await _frames()
	fillers.free()
	await _frames()
	seen.material_overlay = material
	seen.material_overlay = null
	await _frames()
	var pixel := get_viewport().get_texture().get_image().get_pixel(160, 90)
	var own := pixel.g > 0.9 and pixel.r < 0.1
	var good := own and _errors.count == 1
	print("%s: %d errors (1 expected), its own colour once there is a place: %s" % ["OK" if good else "FAIL", _errors.count, own])
	get_tree().quit(0 if good else 1)


func _frames() -> void:
	for i: int in 4:
		await get_tree().process_frame
