extends Node
## A MultiMesh with gpu_culling keeps exactly the instances that a calculation on the processor finds in view, in their
## order, and the picture is that of the same MultiMesh without it. Both are drawn in the same frame, in worlds of their own.

const SIZE := Vector2i(320, 180)
const SHOTS := "SHOTS"

var _device := RenderingServer.get_rendering_device()
var _failures: PackedStringArray = []
var _kept_total := 0
var _undecided_total := 0
var _pictures := 0
var _worst := 0.0
var _case := ""

var _views: Array[SubViewport] = []
var _cameras: Array[Camera3D] = []
var _nodes: Array[MultiMeshInstance3D] = []
var _suns: Array[DirectionalLight3D] = []


func _ready() -> void:
	for i in 2:
		_add_view()
	var spread := _cloud(1500, 40.0, 1)

	_case = "plain"
	_use(spread, 12, false, false)
	await _compare()

	_case = "colours and custom data, moving camera"
	_use(spread, 20, true, true)
	for step in 12:
		_aim(Vector3(step * 3.0 - 18.0, 2.0, 30.0 - step * 5.0), Vector3(0.2 * step, 0.5 * step, 0.0))
		await _compare()

	_case = "turned, stretched and moved node"
	for node in _nodes:
		node.transform = Transform3D(Basis.from_euler(Vector3(0.4, 1.1, -0.3)) * Basis.from_scale(Vector3(2.0, 0.5, -1.0)), Vector3(3000, -500, 7000))
	for step in 4:
		_aim(Vector3(3000, -500, 7000 + step * 10.0), Vector3(0.0, step * 1.3, 0.0))
		await _compare()
	for node in _nodes:
		node.transform = Transform3D()

	_case = "orthogonal camera"
	for camera in _cameras:
		camera.set_orthogonal(20.0, 0.1, 60.0)
	_aim(Vector3(0, 0, 20), Vector3(0.0, 0.3, 0.0))
	await _compare()

	await _check_boundaries()

	for camera in _cameras:
		camera.set_perspective(60.0, 0.1, 200.0)
	_case = "nothing in view"
	# Two groups with a gap that the camera looks into, so that the node itself is in view.
	var gap := _row([Vector3(-50, 0, -10), Vector3(50, 0, -10)])
	_use(gap, 12, false, false)
	_aim(Vector3.ZERO, Vector3.ZERO)
	_expect(await _compare() == 0, "instances kept")

	_case = "everything in view"
	_use(_cloud(1000, 4.0, 2), 12, false, false)
	_aim(Vector3(0, 0, 30), Vector3.ZERO)
	_expect(await _compare() == 1000, "instances missing")

	# Around the sizes of the chunks and blocks of the shader.
	for count: int in [1, 63, 64, 65, 8191, 8192, 8193, 20000]:
		_case = "resized to %d" % count
		_use(_cloud(count, 40.0, count), 12, false, false)
		_aim(Vector3(0, 0, 10), Vector3(0.0, 0.4, 0.0))
		await _compare()

	_case = "visible_instance_count"
	for visible: int in [100, 0, 7777, -1]:
		for node in _nodes:
			node.multimesh.visible_instance_count = visible
		await _compare()

	_case = "sun behind the camera"
	_use(spread, 12, false, false)
	for sun in _suns:
		sun.shadow_enabled = true
	_aim(Vector3(0, 5, 10), Vector3(-0.3, 0.0, 0.0))
	await _compare()

	for antialiasing: String in ["MSAA", "TAA"]:
		for view in _views:
			view.msaa_3d = Viewport.MSAA_4X if antialiasing == "MSAA" else Viewport.MSAA_DISABLED
			view.use_taa = antialiasing == "TAA"
		_case = antialiasing + ", moving instances"
		var before := spread
		for step in 6:
			var after := spread.duplicate()
			for i in range(3, after.size(), 12):
				after[i] += step * 0.3
			_set_buffers(after)
			_aim(Vector3(step, 5, 10), Vector3(-0.3, step * 0.1, 0.0))
			# Without motion vectors, nothing needs the previous transforms.
			await _compare(before if step > 0 and antialiasing == "TAA" else PackedFloat32Array())
			before = after
	for view in _views:
		view.use_taa = false

	_case = "see-through"
	var glass := StandardMaterial3D.new()
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.albedo_color = Color(1.0, 0.4, 0.2, 0.3)
	_wear(glass)
	await _compare()

	# These have to draw everything: the shader puts instances where their box is not, or numbers them.
	for code: String in ["VERTEX.x -= 20.0;", "COLOR = vec4(float(INSTANCE_ID % 7) / 7.0);"]:
		_case = "material with " + code
		var shader := Shader.new()
		shader.code = "shader_type spatial; void vertex() { %s } void fragment() { ALBEDO = COLOR.rgb; }" % code
		var material := ShaderMaterial.new()
		material.shader = shader
		_use(spread, 12, false, false)
		_wear(material)
		await _compare_pictures()
		var commands := RenderingServer.multimesh_get_culled_command_buffer_rd_rid(_nodes[1].multimesh.get_rid())
		_expect(not commands.is_valid(), "culled")
	_wear(null)

	# One of the two is culled, the other one draws everything.
	_case = "two nodes with one MultiMesh"
	_use(spread, 12, false, false)
	var twins: Array[MultiMeshInstance3D] = []
	for i in 2:
		twins.append(MultiMeshInstance3D.new())
		twins[i].multimesh = _nodes[i].multimesh
		twins[i].position = Vector3(25, 3, -10)
		_views[i].add_child(twins[i])
	await _compare_pictures()
	for twin in twins:
		twin.free()

	# Each view culls for itself, although the buffers are the same.
	_case = "second camera in the same world"
	for i in 2:
		var view := SubViewport.new()
		view.size = SIZE
		view.world_3d = _views[i].find_world_3d()
		view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		add_child(view)
		var camera := Camera3D.new()
		camera.position = Vector3(-10, 0, -20)
		camera.rotation.y = 2.0
		view.add_child(camera)
		_views.append(view)
	await _compare_pictures()
	await _compare_pictures(2, 2)
	_expect(not _views[3].get_texture().get_image().get_data() == _views[1].get_texture().get_image().get_data(), "both cameras show the same")

	_case = "turned off again"
	_nodes[1].multimesh.gpu_culling = false
	_expect(not RenderingServer.multimesh_get_culled_buffer_rd_rid(_nodes[1].multimesh.get_rid()).is_valid(), "buffers kept")
	await _compare_pictures()

	for failure in _failures:
		print("FAIL: ", failure)
	print("%d instances kept in all, %d of them or of the others too close to an edge to tell; %d pictures, largest difference %.4f" % [_kept_total, _undecided_total, _pictures, _worst])
	print("OK" if _failures.is_empty() else "%d failures" % _failures.size())
	get_tree().quit(mini(_failures.size(), 1))


## Boxes that touch each side of an orthogonal camera's view from outside stay, and those a little further out go.
func _check_boundaries() -> void:
	for camera in _cameras:
		camera.set_orthogonal(9.0, 1.0, 33.0) # 16 by 9 units, and 32 deep.
	_aim(Vector3.ZERO, Vector3.ZERO)
	var box := BoxMesh.new() # One unit wide.
	for out: float in [0.0, 0.0625]:
		_case = "boxes %s the edges" % ("on" if out == 0.0 else "beyond")
		var middle := -17.0
		_use(_row([
			Vector3(8.5 + out, 0, middle), Vector3(-8.5 - out, 0, middle), Vector3(0, 5.0 + out, middle),
			Vector3(0, -5.0 - out, middle), Vector3(0, 0, -0.5 + out), Vector3(0, 0, -33.5 - out)]), 12, false, false, box)
		var kept := await _compare()
		_expect(kept == (6 if out == 0.0 else 0), "%d kept" % kept)


func _add_view() -> void:
	var view := SubViewport.new()
	view.size = SIZE
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(view)
	_views.append(view)
	var surroundings := WorldEnvironment.new()
	surroundings.environment = Environment.new()
	surroundings.environment.background_mode = Environment.BG_COLOR
	surroundings.environment.background_color = Color(0.1, 0.2, 0.3)
	surroundings.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	surroundings.environment.ambient_light_color = Color(0.3, 0.3, 0.3)
	view.add_child(surroundings)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.6, 0.4, 0.0)
	view.add_child(sun)
	_suns.append(sun)
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	ground.mesh.size = Vector2(200, 200)
	ground.position.y = -6.0
	view.add_child(ground)
	var camera := Camera3D.new()
	camera.far = 60.0
	view.add_child(camera)
	_cameras.append(camera)
	var node := MultiMeshInstance3D.new()
	view.add_child(node)
	_nodes.append(node)


## Gives both views a new MultiMesh with these transforms; the second one is culled on the GPU.
func _use(transforms: PackedFloat32Array, stride: int, colors: bool, custom: bool, mesh: Mesh = _mesh()) -> void:
	var count := transforms.size() / 12
	var buffer := transforms
	if stride > 12:
		buffer = PackedFloat32Array()
		for i in count:
			buffer.append_array(transforms.slice(i * 12, i * 12 + 12))
			for j in stride - 12:
				buffer.append(fposmod(i * 0.37 + j * 0.21, 1.0))
	for i in 2:
		var multimesh := MultiMesh.new()
		multimesh.transform_format = MultiMesh.TRANSFORM_3D
		multimesh.use_colors = colors
		multimesh.use_custom_data = custom
		multimesh.mesh = mesh
		multimesh.gpu_culling = i == 1
		multimesh.instance_count = count
		multimesh.buffer = buffer
		_nodes[i].multimesh = multimesh


func _set_buffers(buffer: PackedFloat32Array) -> void:
	for node in _nodes:
		node.multimesh.buffer = buffer


func _wear(material: Material) -> void:
	for node in _nodes:
		node.material_override = material


func _aim(position: Vector3, angles: Vector3) -> void:
	for camera in _cameras:
		camera.position = position
		camera.rotation = angles


## Compares the pictures and the instances that were kept. Returns how many those are. With the previous transforms, for
## instances that were moved for the next frame, it compares those too.
func _compare(previous := PackedFloat32Array()) -> int:
	await _compare_pictures(1 if not previous.is_empty() else 2)
	var multimesh := _nodes[1].multimesh
	var visible := multimesh.visible_instance_count if multimesh.visible_instance_count >= 0 else multimesh.instance_count
	if visible == 0:
		return 0
	var command_buffer := RenderingServer.multimesh_get_culled_command_buffer_rd_rid(multimesh.get_rid())
	if not command_buffer.is_valid():
		_expect(false, "not culled")
		return -1
	var commands := _device.buffer_get_data(command_buffer).to_int32_array()
	var kept := commands[1]
	for i in range(0, commands.size(), 5):
		_expect(commands[i] > 0 and commands[i + 1] == kept and commands[i + 2] == 0 and commands[i + 3] == 0 and commands[i + 4] == 0, "command %d is %s" % [i / 5, commands.slice(i, i + 5)])
	if kept < 0 or kept > visible:
		_expect(false, "%d of %d instances" % [kept, visible])
		return kept

	var source := multimesh.buffer
	var stride := source.size() / multimesh.instance_count
	var culled := _device.buffer_get_data(RenderingServer.multimesh_get_culled_buffer_rd_rid(multimesh.get_rid())).to_float32_array()
	var is_kept := PackedByteArray()
	is_kept.resize(visible)
	var at := 0
	for i in kept:
		var item := culled.slice(i * stride, (i + 1) * stride)
		while at < visible and source.slice(at * stride, (at + 1) * stride) != item:
			at += 1
		if at == visible:
			_expect(false, "instance %d of those kept is none of the source's, or out of order" % i)
			return kept
		if not previous.is_empty() and culled.size() < 2 * visible * stride:
			_expect(false, "no previous transforms")
			return kept
		if not previous.is_empty() and culled.slice((visible + i) * stride, (visible + i + 1) * stride) != previous.slice(at * stride, (at + 1) * stride):
			_expect(false, "instance %d has another previous transform" % at)
			return kept
		is_kept[at] = 1
		at += 1

	# Sides of the frustum point out. An instance is out of view when all corners of its box are in front of one of them.
	var planes := _cameras[1].get_frustum()
	var box := multimesh.mesh.get_aabb()
	var pixel := 2.0 * tan(deg_to_rad(_cameras[1].fov) / 2.0) / SIZE.y if _views[1].use_taa else 0.0
	var wrong := 0
	for i in visible:
		var item := _nodes[1].global_transform * _transform(source, i * stride)
		var nearest := -INF # Of the side that it is furthest out of, the distance to its nearest corner.
		for plane in planes:
			var side := INF
			for corner in 8:
				side = minf(side, plane.distance_to(item * box.get_endpoint(corner)))
			nearest = maxf(nearest, side)
		var margin := 1e-5 * (1.0 + item.origin.length() + _cameras[1].position.length()) + pixel * item.origin.distance_to(_cameras[1].position)
		if absf(nearest) <= margin:
			_undecided_total += 1
		elif (nearest < 0.0) != (is_kept[i] == 1):
			wrong += 1
	_expect(wrong == 0, "%d instances of %d kept or left out wrongly" % [wrong, visible])
	_kept_total += kept
	return kept


func _compare_pictures(frames := 2, first := 0) -> void:
	for i in frames:
		await RenderingServer.frame_post_draw
	var plain := _views[first].get_texture().get_image()
	var culled := _views[first + 1].get_texture().get_image()
	_pictures += 1
	var difference: float = plain.compute_image_metrics(culled, false).max
	_worst = maxf(_worst, difference)
	_expect(difference == 0.0, "the picture differs by up to %.4f" % difference)
	if OS.has_environment(SHOTS):
		var path := OS.get_environment(SHOTS).path_join("%02d" % _pictures)
		plain.save_png(path + "_all.png")
		culled.save_png(path + "_culled.png")


func _expect(good: bool, what: String) -> void:
	if not good:
		_failures.append("%s: %s" % [_case, what])


static func _transform(buffer: PackedFloat32Array, at: int) -> Transform3D:
	return Transform3D(
			Vector3(buffer[at], buffer[at + 4], buffer[at + 8]), Vector3(buffer[at + 1], buffer[at + 5], buffer[at + 9]),
			Vector3(buffer[at + 2], buffer[at + 6], buffer[at + 10]), Vector3(buffer[at + 3], buffer[at + 7], buffer[at + 11]))


static func _row(places: Array[Vector3]) -> PackedFloat32Array:
	var buffer := PackedFloat32Array()
	for place in places:
		buffer.append_array([1, 0, 0, place.x, 0, 1, 0, place.y, 0, 0, 1, place.z])
	return buffer


## Turned and stretched in every way, all over a cube.
static func _cloud(count: int, reach: float, random_seed: int) -> PackedFloat32Array:
	var random := RandomNumberGenerator.new()
	random.seed = random_seed
	var buffer := PackedFloat32Array()
	for i in count:
		var angles := Vector3(random.randf(), random.randf(), random.randf()) * TAU
		var stretch := Vector3(random.randf_range(0.2, 2.0), random.randf_range(0.2, 2.0), random.randf_range(0.2, 2.0))
		var b := Basis.from_euler(angles) * Basis.from_scale(stretch)
		var o := Vector3(random.randf_range(-reach, reach), random.randf_range(-reach, reach), random.randf_range(-reach, reach))
		buffer.append_array([b.x.x, b.y.x, b.z.x, o.x, b.x.y, b.y.y, b.z.y, o.y, b.x.z, b.y.z, b.z.z, o.z])
	return buffer


## Two surfaces, the first with levels of detail, and not around its origin.
static func _mesh() -> Mesh:
	var ball := SphereMesh.new()
	ball.radial_segments = 24
	ball.rings = 12
	var importer := ImporterMesh.new()
	importer.add_surface(Mesh.PRIMITIVE_TRIANGLES, ball.get_mesh_arrays())
	var box := BoxMesh.new()
	box.size = Vector3(0.3, 0.3, 2.0)
	var arrays := box.get_mesh_arrays()
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	for i in vertices.size():
		vertices[i] += Vector3(0.0, 0.5, 0.7)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	importer.add_surface(Mesh.PRIMITIVE_TRIANGLES, arrays)
	importer.generate_lods(60.0, 0.0, [])
	return importer.get_mesh()
