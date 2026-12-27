extends Node3D

# A streamed city holds thousands of occluders, and every one that comes or goes makes the occlusion scene anew.
# The thread that draws must not wait for that: a frame in which one occluder comes costs about what any other does.

const COUNT := 6000
const ROUNDS := 24
const ALLOWED_MS := 2.5


func _ready() -> void:
	get_viewport().use_occlusion_culling = true
	add_child(Camera3D.new())
	for i: int in COUNT:
		_add(Vector3(i % 80 - 40, 0, -10 - i / 80) * 4.0)
	for i: int in 30:
		await get_tree().process_frame
	var usual: Array[float] = []
	var changed: Array[float] = []
	for round: int in ROUNDS:
		var node := _add(Vector3(round * 4.0, 12, -40))
		changed.append(_draw_ms())
		OS.delay_msec(60) # The rebuild has ended.
		usual.append(_draw_ms())
		usual.append(_draw_ms())
		node.queue_free()
		await get_tree().process_frame
		OS.delay_msec(60)
		_draw_ms()
	usual.sort()
	changed.sort()
	var more := changed[ROUNDS / 2] - usual[ROUNDS]
	var good := more < ALLOWED_MS
	print("%s: a frame takes %.2f ms, one in which an occluder comes %.2f ms (worst %.2f), with %d occluders" % ["OK" if good else "FAIL", usual[ROUNDS], changed[ROUNDS / 2], changed[-1], COUNT])
	get_tree().quit(0 if good else 1)


func _draw_ms() -> float:
	var from := Time.get_ticks_usec()
	RenderingServer.force_draw(false)
	return (Time.get_ticks_usec() - from) / 1000.0


func _add(at: Vector3) -> OccluderInstance3D:
	var box := BoxOccluder3D.new()
	box.size = Vector3(2, 6, 2)
	var node := OccluderInstance3D.new()
	node.occluder = box
	node.position = at
	add_child(node)
	return node
