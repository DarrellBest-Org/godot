extends Node3D

# An occluder that is hidden when it leaves the scene must not stay behind in the occlusion scene:
# a streamed world would keep the shape of every building it ever hid.
# One that comes back within the same frame must still follow its shape.

const COUNT := 40
const POINTS := 30000
const ROUNDS := 6


func _ready() -> void:
	get_viewport().use_occlusion_culling = true
	add_child(Camera3D.new())
	for shown: bool in [false, true]:
		for by_shape: bool in [false, true]:
			if not await _comes_back(shown, by_shape):
				print("FAIL: an occluder that was %s and came back by its %s kept its old shape" % ["shown" if shown else "hidden", "shape" if by_shape else "parent"])
				get_tree().quit(1)
				return
	await _round() # What is made once.
	var before := OS.get_static_memory_usage()
	for i: int in ROUNDS:
		await _round()
	var kept := (OS.get_static_memory_usage() - before) / 1048576.0
	var one_round := COUNT * POINTS * 16 / 1048576.0
	var good := kept < one_round * 0.5
	print("%s: %.1f MB kept after %d rounds of %d hidden occluders, %.1f MB each" % ["OK" if good else "FAIL", kept, ROUNDS, COUNT, one_round])
	get_tree().quit(0 if good else 1)


## A box behind an occluder that leaves and comes back at once, is shown and made tiny: whether the box is seen then, and was not before.
func _comes_back(shown: bool, by_shape: bool) -> bool:
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.position.z = -20
	add_child(box)
	var quad := QuadOccluder3D.new()
	quad.size = Vector2(20, 20)
	var node := OccluderInstance3D.new()
	node.occluder = quad
	node.position.z = -5
	add_child(node)
	var hid := await _becomes(false)
	node.visible = shown
	await _frames()
	if by_shape:
		node.occluder = null
		node.occluder = quad
	else:
		var parent := Node3D.new()
		add_child(parent)
		node.reparent(parent)
	node.show()
	await _frames()
	quad.size = Vector2(0.01, 0.01)
	var seen := await _becomes(true)
	node.queue_free()
	box.queue_free()
	await _frames()
	return hid and seen


## Whether the box is seen, or not, within a second: the occlusion scene is made on a thread.
func _becomes(seen: bool) -> bool:
	for i: int in 60:
		await get_tree().process_frame
		if i > 5 and (get_viewport().get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_OBJECTS_IN_FRAME) > 0) == seen:
			return true
	return false


func _round() -> void:
	var points := PackedVector3Array()
	points.resize(POINTS)
	var indices := PackedInt32Array()
	indices.resize(POINTS)
	for i: int in POINTS:
		points[i] = Vector3(i % 100, i / 100, -10 - i % 3)
		indices[i] = i
	var shape := ArrayOccluder3D.new()
	shape.set_arrays(points, indices)
	var nodes: Array[OccluderInstance3D] = []
	for i: int in COUNT:
		var node := OccluderInstance3D.new()
		node.occluder = shape
		nodes.push_back(node)
		add_child(node)
	await _frames()
	for node: OccluderInstance3D in nodes:
		node.hide()
	await _frames()
	for node: OccluderInstance3D in nodes:
		node.queue_free()
	await _frames()


func _frames() -> void:
	for i: int in 10:
		await get_tree().process_frame
