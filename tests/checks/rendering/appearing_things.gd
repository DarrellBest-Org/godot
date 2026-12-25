extends Node3D

# Things that appear need their pipelines made ahead of the draw, each only once. This adds 120 things a frame, every one with a mesh of its
# own, and prints how long the processor takes to draw such a frame. Then it changes the code of their shader: the pipelines are gone with it, and
# the next thing that appears must ask for them again.

const FRAMES := 60
const THINGS := 120
const FORMATS := 4

var _frame := 0
var _shaders: Array[Shader] = []
var _materials: Array[ShaderMaterial] = []
var _times: Array[float] = []
var _before_change := 0
var _failed := false


func _ready() -> void:
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 30, 80), Vector3.ZERO)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.8, 0.5, 0)
	sun.shadow_enabled = true
	add_child(sun)
	for i in 8:
		var shader := Shader.new()
		shader.code = _code(i, 0)
		_shaders.append(shader)
		var material := ShaderMaterial.new()
		material.shader = shader
		_materials.append(material)


func _code(i: int, version: int) -> String:
	return "shader_type spatial;\nvoid vertex() { VERTEX.y += %d.0 * 0.1; }\nvoid fragment() { ALBEDO = vec3(%f, 0.5, %d.0 * 0.5) + COLOR.rgb * 0.1 + vec3(UV2, 0.0) * 0.1; }\n" % [version, i / 8.0, version]


func _add(n: int) -> void:
	var arrays := BoxMesh.new().get_mesh_arrays()
	var count: int = arrays[Mesh.ARRAY_VERTEX].size()
	if n % FORMATS & 1:
		var colors := PackedColorArray()
		colors.resize(count)
		arrays[Mesh.ARRAY_COLOR] = colors
	if n % FORMATS & 2:
		arrays[Mesh.ARRAY_TEX_UV2] = arrays[Mesh.ARRAY_TEX_UV]
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var thing := MeshInstance3D.new()
	thing.mesh = mesh
	thing.material_override = _materials[(n / FORMATS) % _materials.size()]
	thing.position = Vector3(n % 60 - 30, 0, (n / 60) % 80 - 40)
	if n % 7 == 0:
		thing.visibility_range_end = 500
		thing.visibility_range_end_margin = 10
		thing.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
	add_child(thing)


func _asked() -> int:
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SURFACE) \
			+ RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_MESH)


func _late() -> int:
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW)


func _process(_delta: float) -> void:
	_frame += 1
	if _frame <= FRAMES:
		if _frame > 10:
			_times.append(RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()))
		for i in THINGS:
			_add(_frame * THINGS + i)
	elif _frame == FRAMES + 10:
		_times.sort()
		print("processor time of a frame with %d new things: %.2f ms (median)" % [THINGS, _times[_times.size() / 2]])
		print("%d pipelines asked for ahead, %d only when they were drawn" % [_asked(), _late()])
		_failed = _asked() == 0
		_before_change = _asked()
		for i in _shaders.size():
			_shaders[i].code = _code(i, 1)
	elif _frame == FRAMES + 12:
		for i in _shaders.size() * FORMATS:
			_add(i)
	elif _frame == FRAMES + 30:
		print("after the shaders changed: %d more ahead, %d in all only when they were drawn" % [_asked() - _before_change, _late()])
		_failed = _failed or _asked() == _before_change
		print("FAIL" if _failed else "OK")
		get_tree().quit(1 if _failed else 0)
