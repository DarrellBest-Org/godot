extends Node3D
## A MultiMesh whose mesh changes while it runs, as levels of detail do. With a custom AABB that must not read the instances
## back from the GPU, which waits until it has finished everything. Without one, and after the custom one is taken away, the
## box must still fit the mesh and buffer it has now.

const COUNT := 40
const SPACING := 2.0

var _device := RenderingServer.get_rendering_device()
var _meshes: Array[Mesh] = [_box(1.0), _box(3.0)]
var _failures: PackedStringArray = []


func _ready() -> void:
	add_child(Camera3D.new())
	await get_tree().process_frame

	var kept := _multimesh(AABB(Vector3(-5, -5, -5), Vector3(100, 10, 10)))
	var before := _full_waits()
	for i in 20:
		kept.mesh = _meshes[i % 2]
		await get_tree().process_frame
	_expect(_full_waits() - before == 0, "%d full waits while the mesh changed under a custom AABB" % (_full_waits() - before))

	# The custom AABB goes: the box is that of the last mesh, and of a buffer set in the meantime.
	kept.mesh = _meshes[1]
	kept.custom_aabb = AABB()
	_expect_box(kept, 3.0, 0.0, "after the custom AABB, another mesh")
	kept.custom_aabb = AABB(Vector3.ZERO, Vector3.ONE)
	kept.buffer = _buffer(10.0)
	kept.custom_aabb = AABB()
	_expect_box(kept, 3.0, 10.0, "after the custom AABB, another buffer")

	# The same where the instances are set one at a time and the engine keeps a copy.
	kept.set_instance_transform(0, Transform3D(Basis(), Vector3(0, 20, 0)))
	kept.custom_aabb = AABB(Vector3.ZERO, Vector3.ONE)
	kept.mesh = _meshes[0]
	await get_tree().process_frame
	kept.custom_aabb = AABB()
	_expect(is_equal_approx(RenderingServer.multimesh_get_aabb(kept.get_rid()).end.y, 20.5), "after the custom AABB, single instances: %s" % kept.get_aabb())

	var plain := _multimesh(AABB())
	before = _full_waits()
	plain.mesh = _meshes[1]
	_expect_box(plain, 3.0, 0.0, "without a custom AABB")
	_expect(_full_waits() - before == 1, "without a custom AABB: %d full waits counted, expected 1" % (_full_waits() - before))

	for failure in _failures:
		print("FAIL: ", failure)
	print("OK" if _failures.is_empty() else "%d failures" % _failures.size())
	get_tree().quit(mini(_failures.size(), 1))


func _multimesh(custom: AABB) -> MultiMesh:
	var multimesh := MultiMesh.new()
	multimesh.transform_format = MultiMesh.TRANSFORM_3D
	multimesh.mesh = _meshes[0]
	multimesh.instance_count = COUNT
	multimesh.custom_aabb = custom
	multimesh.buffer = _buffer(0.0)
	var node := MultiMeshInstance3D.new()
	node.multimesh = multimesh
	add_child(node)
	return multimesh


func _buffer(height: float) -> PackedFloat32Array:
	var buffer := PackedFloat32Array()
	for i in COUNT:
		buffer.append_array([1, 0, 0, i * SPACING, 0, 1, 0, height, 0, 0, 1, 0])
	return buffer


func _expect_box(multimesh: MultiMesh, size: float, height: float, what: String) -> void:
	var expected := AABB(Vector3(-size / 2, height - size / 2, -size / 2), Vector3((COUNT - 1) * SPACING + size, size, size))
	var box := RenderingServer.multimesh_get_aabb(multimesh.get_rid())
	_expect(box.is_equal_approx(expected), "%s: %s, expected %s" % [what, box, expected])


func _expect(good: bool, what: String) -> void:
	if not good:
		_failures.append(what)


func _full_waits() -> int:
	return _device.get_perf_report().get_slice("full waits:", 1).to_int()


static func _box(size: float) -> Mesh:
	var box := BoxMesh.new()
	box.size = Vector3.ONE * size
	return box
