extends Node
## Blend shapes are stored packed when they move little. Reads every deformed vertex back, bit for bit, and compares it
## with the same mesh stored in full, which is what writing its own vertices to it leads to.

const VERTICES := 6000
const SHAPES := 24
const WIDTH := 256
const WORDS := 9  # Position, normal and tangent.
const TOLERANCE := 2e-6
## Normals and tangents are stored in 16 bits and the last one may round the other way, which turns them by this at most.
const TOLERANCE_NORMAL := 2e-4

# Draws each vertex as one pixel that holds one of its numbers: 11 bits in each channel of a half float.
const SHADER := """
shader_type spatial;
render_mode unshaded, cull_disabled, depth_test_disabled, shadows_disabled;
uniform int word;
uniform vec2 size;
varying flat vec3 bits;
void vertex() {
	float all[9] = float[9](VERTEX.x, VERTEX.y, VERTEX.z, NORMAL_AND_TANGENT);
	uint u = floatBitsToUint(all[word]);
	bits = vec3(float(u & 2047u), float((u >> 11u) & 2047u), float(u >> 22u)) / 2048.0;
	int rows = int(size.y) / 9;
	vec2 pixel = vec2(float(VERTEX_ID % int(size.x)), float(VERTEX_ID / int(size.x) + word * rows)) + 0.5;
	POSITION = vec4(pixel / size * 2.0 - 1.0, 0.5, 1.0);
	POINT_SIZE = 1.0;
}
void fragment() {
	ALBEDO = bits;
}
"""

var failed := false


func _ready() -> void:
	for mode: Mesh.BlendShapeMode in [Mesh.BLEND_SHAPE_MODE_NORMALIZED, Mesh.BLEND_SHAPE_MODE_RELATIVE]:
		for kind: String in ["tangents", "normals", "positions", "2d", "bones"]:
			await check(mode, kind)
	print("FAIL" if failed else "OK")
	get_tree().quit(1 if failed else 0)


func check(mode: Mesh.BlendShapeMode, kind: String) -> void:
	var label := "%s %s" % ["normalized" if mode == Mesh.BLEND_SHAPE_MODE_NORMALIZED else "relative", kind]
	var before := await memory()
	var mesh := make_mesh(mode, kind)
	var added := (await memory()) - before
	var surface: Dictionary = RenderingServer.mesh_get_surface(mesh.get_rid(), 0)
	var given: PackedByteArray = surface["blend_shape_data"]
	if OS.has_environment("DUMP"):
		print("SHAPES %s %s" % [label, given.hex_encode().md5_text()])
	# Everything the mesh needs, its vertices and bones too.
	expect(added > 0 and added < given.size() / 2, "%s: the mesh takes %d bytes, its blend shapes alone are %d in full" % [label, added, given.size()])

	var sets := [{}, {0: 1.0}, {3: 0.4, 5: 0.35, 11: 0.8}, {2: -0.5, 7: 1.6}, {}]
	for i in SHAPES:
		sets[4][i] = 0.05 * (i % 5)
	var packed: Array[PackedFloat32Array] = []
	for weights: Dictionary in sets:
		packed.append(await deformed(mesh, weights, kind))
	if OS.has_environment("DUMP"):
		var all := PackedByteArray()
		for one in packed:
			all.append_array(one.to_byte_array())
		var file := FileAccess.open(OS.get_environment("DUMP").path_join(label.replace(" ", "_") + ".bin"), FileAccess.WRITE)
		file.store_buffer(all)
	# The meshes are drawn deformed, not at rest.
	expect(packed[0] != packed[1] and packed[2] != packed[3], "%s: the blend shapes move something" % label)

	# In full, by writing what is there. Only shapes that rest on the vertices need it, the others stay packed.
	var vertices: PackedByteArray = surface["vertex_data"]
	before = await memory()
	RenderingServer.mesh_surface_update_vertex_region(mesh.get_rid(), 0, 0, vertices)
	if mode == Mesh.BLEND_SHAPE_MODE_NORMALIZED:
		expect((await memory()) - before > given.size() / 2, "%s: stored in full once its vertices are written" % label)
	expect(RenderingServer.mesh_get_surface(mesh.get_rid(), 0)["blend_shape_data"] == given, "%s: the shapes read back as they were given" % label)
	var worst := 0.0
	var worst_normal := 0.0
	var same := 0
	var count := 0
	for i in sets.size():
		var full := await deformed(mesh, sets[i], kind)
		for j in full.size():
			var difference := absf(full[j] - packed[i][j])
			if is_nan(difference):
				difference = 0.0 if is_nan(full[j]) and is_nan(packed[i][j]) else INF
			if j < VERTICES * 3:
				worst = maxf(worst, difference)
			else:
				worst_normal = maxf(worst_normal, difference)
			same += 1 if difference == 0.0 else 0
			count += 1
	expect(worst <= TOLERANCE and worst_normal <= TOLERANCE_NORMAL, "%s: %.3f %% the same, positions within %s, normals within %s" % [label, 100.0 * same / count, String.num_scientific(worst), String.num_scientific(worst_normal)])


func expect(what: bool, text: String) -> void:
	print("  %s %s" % ["ok  " if what else "FAIL", text])
	failed = failed or not what


func memory() -> int:
	for frame in 4:  # The count is as of the last frame, and what is freed goes a few frames later.
		await RenderingServer.frame_post_draw
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_BUFFER_MEM_USED)


func make_mesh(mode: Mesh.BlendShapeMode, kind: String) -> ArrayMesh:
	var random := RandomNumberGenerator.new()
	random.seed = 5
	var flat := kind == "2d"
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	var points := PackedVector3Array()
	var points_2d := PackedVector2Array()
	var normals := PackedVector3Array()
	var tangents := PackedFloat32Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	for i in VERTICES:
		points.append(Vector3(random.randf_range(-1, 1), random.randf_range(-1, 1), random.randf_range(-1, 1)))
		points_2d.append(Vector2(points[i].x, points[i].y))
		normals.append(points[i].normalized())
		var tangent := normals[i].cross(Vector3(0.3, 0.8, 0.5)).normalized()
		tangents.append_array([tangent.x, tangent.y, tangent.z, 1.0 if i % 2 else -1.0])
		bones.append_array([0, 1, 0, 0])
		weights.append_array([0.25, 0.75, 0.0, 0.0])
	fill(arrays, kind, points_2d if flat else points, normals, tangents)
	if kind == "bones":
		arrays[Mesh.ARRAY_BONES] = bones
		arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	mesh.blend_shape_mode = mode
	var shapes: Array[Array] = []
	var relative := mode == Mesh.BLEND_SHAPE_MODE_RELATIVE
	for s in SHAPES:
		mesh.add_blend_shape("shape_%d" % s)
		var p := points.duplicate()
		var p_2d := points_2d.duplicate()
		var n := normals.duplicate()
		var t := tangents.duplicate()
		if relative:
			p.fill(Vector3.ZERO)
			p_2d.fill(Vector2.ZERO)
			n.fill(Vector3.UP)
			for i in VERTICES:
				t[i * 4] = 1.0
				t[i * 4 + 1] = 0.0
				t[i * 4 + 2] = 0.0
				t[i * 4 + 3] = 1.0
		for i in range(s * 200, s * 200 + 900):
			var v := i % VERTICES
			p[v] += Vector3(0.1, 0.02 * s, -0.05)
			p_2d[v] += Vector2(0.1, 0.02 * s)
			n[v] = (n[v] + Vector3(0.4, 0.1, 0.2)).normalized()
		var shape := []
		shape.resize(Mesh.ARRAY_MAX)
		fill(shape, kind, p_2d if flat else p, n, t)
		shapes.append(shape)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_POINTS, arrays, shapes, {}, Mesh.ARRAY_FLAG_USE_2D_VERTICES if flat else 0)
	mesh.custom_aabb = AABB(Vector3.ONE * -50, Vector3.ONE * 100)
	return mesh


func fill(arrays: Array, kind: String, points: Variant, normals: PackedVector3Array, tangents: PackedFloat32Array) -> void:
	arrays[Mesh.ARRAY_VERTEX] = points
	if kind in ["tangents", "normals", "bones"]:
		arrays[Mesh.ARRAY_NORMAL] = normals
	if kind in ["tangents", "bones"]:
		arrays[Mesh.ARRAY_TANGENT] = tangents


## Position, normal and tangent of every vertex as it is drawn, one number after another.
func deformed(mesh: ArrayMesh, weights: Dictionary, kind: String) -> PackedFloat32Array:
	var rows := ceili(VERTICES / float(WIDTH))
	var viewport := SubViewport.new()
	viewport.size = Vector2i(WIDTH, rows * WORDS)
	viewport.own_world_3d = true
	viewport.use_hdr_2d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(viewport)
	var camera := Camera3D.new()
	camera.position.z = 10
	camera.environment = Environment.new()
	camera.environment.background_mode = Environment.BG_COLOR
	camera.environment.background_color = Color.BLACK
	viewport.add_child(camera)
	var skeleton: Skeleton3D
	if kind == "bones":
		skeleton = Skeleton3D.new()
		skeleton.add_bone("a")
		skeleton.add_bone("b")
		viewport.add_child(skeleton)
		skeleton.set_bone_pose_rotation(1, Quaternion(Vector3(0, 0, 1), 0.7))
	var shader := Shader.new()
	var normal := "NORMAL.x, NORMAL.y, NORMAL.z" if kind in ["tangents", "normals", "bones"] else "0.0, 0.0, 0.0"
	var tangent := "TANGENT.x, TANGENT.y, TANGENT.z" if kind in ["tangents", "bones"] else "0.0, 0.0, 0.0"
	shader.code = SHADER.replace("NORMAL_AND_TANGENT", normal + ", " + tangent)
	for word in WORDS:
		var instance := MeshInstance3D.new()
		instance.mesh = mesh
		var material := ShaderMaterial.new()
		material.shader = shader
		material.set_shader_parameter("word", word)
		material.set_shader_parameter("size", Vector2(viewport.size))
		instance.material_override = material
		if skeleton:
			skeleton.add_child(instance)
			instance.skeleton = NodePath("..")
			instance.skin = skeleton.create_skin_from_rest_transforms()
		else:
			viewport.add_child(instance)
		for shape: int in weights:
			instance.set_blend_shape_value(shape, weights[shape])
	for frame in 4:
		await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	viewport.queue_free()
	image.convert(Image.FORMAT_RGBAF)
	var pixels := image.get_data().to_float32_array()
	var words := PackedInt32Array()
	words.resize(VERTICES * WORDS)
	for word in WORDS:
		for i in VERTICES:
			var at := ((word * rows + i / WIDTH) * WIDTH + i % WIDTH) * 4
			words[word * VERTICES + i] = roundi(pixels[at] * 2048.0) | roundi(pixels[at + 1] * 2048.0) << 11 | roundi(pixels[at + 2] * 2048.0) << 22
	return words.to_byte_array().to_float32_array()
