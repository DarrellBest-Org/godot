extends Node3D

# Closes the game while pipelines are still built in the background. It must end by itself, soon and without errors.
# The shaders are held by static variables, so that they are freed as late as a game's scripts can: when the languages finish.

const COUNT := 10

static var _held: Array[Mesh] = []

var _frames := 0
var _wait := 1


func _ready() -> void:
	# As when the cache on disk has grown: every few pipelines it is saved again.
	ProjectSettings.set_setting("rendering/rendering_device/pipeline_cache/save_chunk_size_mb", 0.0001)
	_wait = OS.get_environment("FRAMES").to_int() if OS.has_environment("FRAMES") else randi_range(1, 4)
	var camera := Camera3D.new()
	camera.position.z = 12
	add_child(camera)
	var lamp := DirectionalLight3D.new()
	lamp.shadow_enabled = true
	add_child(lamp)
	var long_part := _long_part() if OS.has_environment("LONG") else ""
	for i: int in COUNT:
		var shader := Shader.new() # New each time, so no cache has it.
		shader.code = "shader_type spatial;\nvoid fragment() {\n\tALBEDO = vec3(fract(UV.x * %f), %f, sin(UV.y * %f));\n\tif (UV.x < %f) discard;\n%s}" % [randf(), randf(), randf() * 9.0, randf() * 0.1, long_part]
		var material := ShaderMaterial.new()
		material.shader = shader
		var mesh := BoxMesh.new()
		mesh.material = material
		_held.push_back(mesh)
		var body := MeshInstance3D.new()
		body.mesh = mesh
		body.position = Vector3(i % 10 - 5, i / 10 - 3, 0)
		add_child(body)


# Makes the driver work for many seconds on each pipeline, as a game's largest shaders do. It can't be told to stop.
func _long_part() -> String:
	var lines := PackedStringArray(["\tvec3 p = vec3(UV, TIME);\n"])
	for i: int in OS.get_environment("LONG").to_int():
		lines.push_back("\tif (p.x > %f) { p = fract(p.zxy * %f + sin(p.yzx * %f)); } else { p += cos(p.zyx * %f) * ALBEDO; }\n" % [randf(), randf(), randf() * 9.0, randf() * 7.0])
	lines.push_back("\tALBEDO *= p;\n")
	return "".join(lines)


func _process(_delta: float) -> void:
	_frames += 1
	if _frames == _wait:
		print("Closing after %d frames and %d ms, with %d pipelines started." % [_frames, Time.get_ticks_msec(), _built()])
		get_tree().quit()


func _built() -> int:
	return (RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_MESH)
			+ RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SURFACE)
			+ RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SPECIALIZATION))
