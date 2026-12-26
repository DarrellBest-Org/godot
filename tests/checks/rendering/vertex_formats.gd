extends Node3D
# One ball stored in many vertex formats, all drawn with one shader. Each must look the same, whichever was drawn before it, and formats
# must not need pipelines of their own where the device sets them while drawing (rendering_device/vulkan/dynamic_vertex_formats).

const COLUMNS := 5
const CELL := 60 # Pixels, and one metre.
const SHADER := "shader_type spatial;
render_mode specular_disabled;
varying vec4 mark;
void vertex() { mark = COLOR * CUSTOM0; }
void fragment() { ALBEDO = vec3(fract(UV * 4.0), 0.3) * mark.rgb; ROUGHNESS = 0.4; }"

var _names: PackedStringArray = []
var _balls: Array[MeshInstance3D] = []


func _ready() -> void:
	var arrays := _ball()
	var white := PackedColorArray()
	white.resize(arrays[Mesh.ARRAY_VERTEX].size())
	white.fill(Color.WHITE)
	arrays[Mesh.ARRAY_COLOR] = white
	arrays[Mesh.ARRAY_CUSTOM0] = _ones(4)
	arrays[Mesh.ARRAY_TANGENT] = null
	var full := Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT
	_add("plain", arrays, full)
	_add("tangents", _with(arrays, Mesh.ARRAY_TANGENT, _ball()[Mesh.ARRAY_TANGENT]), full)
	_add("uv2", _with(arrays, Mesh.ARRAY_TEX_UV2, arrays[Mesh.ARRAY_TEX_UV]), full)
	_add("custom1", _with(arrays, Mesh.ARRAY_CUSTOM1, _ones(1)), full | (Mesh.ARRAY_CUSTOM_R_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM1_SHIFT))
	var bytes := PackedByteArray()
	bytes.resize(white.size() * 4)
	bytes.fill(255)
	_add("custom0 in bytes", _with(arrays, Mesh.ARRAY_CUSTOM0, bytes), Mesh.ARRAY_CUSTOM_RGBA8_UNORM << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT)
	_add("custom0 in three", _with(arrays, Mesh.ARRAY_CUSTOM0, _ones(3)), Mesh.ARRAY_CUSTOM_RGB_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT)
	_add("compressed", _with(arrays, Mesh.ARRAY_TANGENT, _ball()[Mesh.ARRAY_TANGENT]), full | Mesh.ARRAY_FLAG_COMPRESS_ATTRIBUTES)
	var bones := PackedInt32Array()
	bones.resize(white.size() * 4)
	var weights := PackedFloat32Array()
	weights.resize(white.size() * 4)
	for i: int in white.size():
		weights[i * 4] = 1.0
	var skinned := _with(_with(arrays, Mesh.ARRAY_BONES, bones), Mesh.ARRAY_WEIGHTS, weights)
	_add("bones", skinned, full)
	_add("on a skeleton", skinned, full)
	var skeleton := Skeleton3D.new()
	skeleton.add_bone("root")
	add_child(skeleton)
	_balls[-1].reparent(skeleton)
	_balls[-1].skeleton = NodePath("..")
	_add("no colour", _with(arrays, Mesh.ARRAY_COLOR, null), full)

	var shader := Shader.new()
	shader.code = SHADER
	var material := ShaderMaterial.new()
	material.shader = shader
	var rows := ceili(float(_balls.size()) / COLUMNS)
	get_window().size = Vector2i(COLUMNS, rows) * CELL
	for i: int in _balls.size():
		_balls[i].material_override = material
		_balls[i].position = Vector3(i % COLUMNS + 0.5 - COLUMNS * 0.5, rows * 0.5 - i / COLUMNS - 0.5, 0)
		_balls[i].visible = false
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = rows
	camera.position.z = 5
	add_child(camera)
	var lamp := DirectionalLight3D.new()
	lamp.rotation = Vector3(-0.6, 0.5, 0)
	add_child(lamp)
	if OS.has_environment("MOTION"): # Motion vectors: the shader reads the vertices of the last frame too.
		get_viewport().use_taa = true

	# One after the other first, to count what each one adds.
	var good := true
	var before := 0
	for i: int in _balls.size():
		_balls[i].visible = true
		await _frames(4)
		var built := _pipelines()
		print("%s: %d pipelines" % [_names[i], built - before])
		if i > 0 and built != before and not OS.has_environment("ANY_COUNT"):
			good = false
		before = built
	await _frames(20)
	var picture := get_viewport().get_texture().get_image()
	picture.convert(Image.FORMAT_RGB8)
	if OS.has_environment("SHOTS"):
		picture.save_png(OS.get_environment("SHOTS").path_join("vertex_formats.png"))
	var first := picture.get_region(Rect2i(0, 0, CELL, CELL))
	var empty := Image.create_empty(CELL, CELL, false, Image.FORMAT_RGB8)
	empty.fill(picture.get_pixel(0, 0))
	if first.compute_image_metrics(empty, false).mean < 5.0:
		print("nothing is drawn")
		good = false
	for i: int in _balls.size():
		var cell := picture.get_region(Rect2i(Vector2i(i % COLUMNS, i / COLUMNS) * CELL, Vector2i(CELL, CELL)))
		var off: float = first.compute_image_metrics(cell, false).mean
		if off > 1.0: # Of 255. Compressed vertices are a little off.
			print("%s: looks different, by %.2f" % [_names[i], off])
			good = false
	print("OK" if good else "FAIL")
	get_tree().quit(0 if good else 1)


func _ball() -> Array:
	var ball := SphereMesh.new()
	ball.radius = 0.4
	ball.height = 0.8
	ball.radial_segments = 24
	ball.rings = 12
	return ball.get_mesh_arrays()


func _ones(parts: int) -> PackedFloat32Array:
	var ones := PackedFloat32Array()
	ones.resize(_ball()[Mesh.ARRAY_VERTEX].size() * parts)
	ones.fill(1.0)
	return ones


func _with(arrays: Array, index: int, value: Variant) -> Array:
	var changed := arrays.duplicate()
	changed[index] = value
	return changed


func _add(what: String, arrays: Array, flags: int) -> void:
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {}, flags)
	var ball := MeshInstance3D.new()
	ball.mesh = mesh
	add_child(ball)
	_balls.append(ball)
	_names.append(what)


func _frames(count: int) -> void:
	for i: int in count:
		await RenderingServer.frame_post_draw


func _pipelines() -> int:
	var sum := 0
	for kind: int in [RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_MESH, RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SURFACE, RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW, RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SPECIALIZATION]:
		sum += RenderingServer.get_rendering_info(kind)
	return sum
