extends Node3D

# An occluder that is hidden when it leaves the scene must not stay behind in the occlusion scene:
# a streamed world would keep the shape of every building it ever hid.

const COUNT := 40
const POINTS := 30000
const ROUNDS := 6


func _ready() -> void:
	get_viewport().use_occlusion_culling = true
	add_child(Camera3D.new())
	await _round() # What is made once.
	var before := OS.get_static_memory_usage()
	for i: int in ROUNDS:
		await _round()
	var kept := (OS.get_static_memory_usage() - before) / 1048576.0
	var one_round := COUNT * POINTS * 16 / 1048576.0
	var good := kept < one_round * 0.5
	print("%s: %.1f MB kept after %d rounds of %d hidden occluders, %.1f MB each" % ["OK" if good else "FAIL", kept, ROUNDS, COUNT, one_round])
	get_tree().quit(0 if good else 1)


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
