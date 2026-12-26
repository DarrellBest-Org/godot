extends Node3D
## Moves many large occluders at once, frame after frame, then checks that they still hide what is behind them.
## `count=N` sets how many: over 128 per worker thread they are updated on all worker threads.

const FRAMES := 60
const SETTLE_MS := 8_000 # The occluders are rebuilt on a thread, beside the frames.
const LIMIT_MS := 20_000
const SIDE := 36 # 1296 vertices: over 1024, the size from which an occluder's vertices are worth several threads.
const HIDDEN_BOXES := 100

var _frame := 0
var _stopped_at := 0
var _watchdog := Thread.new()
var _done := false


func _ready() -> void:
	_watchdog.start(_watch)
	var count := 900
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("count="):
			count = int(argument.trim_prefix("count="))

	add_child(Camera3D.new())
	var occluder := _wall()
	for i in count:
		var instance := OccluderInstance3D.new()
		instance.occluder = occluder
		instance.position.z = -10.0 - i * 0.001
		add_child(instance)

	_add_box(Vector3(0, 0, -5))
	for i in HIDDEN_BOXES:
		_add_box(Vector3(i % 10 - 4.5, i / 10 - 4.5, -40))
	print("%d occluders" % count)


func _process(_delta: float) -> void:
	_frame += 1
	if _frame <= FRAMES:
		position.x += 1.0 # Every occluder is dirty.
		_stopped_at = Time.get_ticks_msec()
		return
	var drawn := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_OBJECTS_IN_FRAME)
	if drawn == 1:
		_finish("")
	elif Time.get_ticks_msec() - _stopped_at > SETTLE_MS:
		_finish("%d boxes drawn instead of the 1 in front of the occluders" % drawn)


func _finish(problem: String) -> void:
	_done = true
	_watchdog.wait_to_finish()
	print("OK" if problem.is_empty() else "FAIL: " + problem)
	get_tree().quit(0 if problem.is_empty() else 1)
	set_process(false)


## A frozen main thread cannot report itself.
func _watch() -> void:
	var start := Time.get_ticks_msec()
	while not _done:
		if Time.get_ticks_msec() - start > LIMIT_MS:
			printerr("FAIL: frozen in frame %d" % _frame)
			OS.kill(OS.get_process_id())
		OS.delay_msec(50)


func _add_box(at: Vector3) -> void:
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.position = at
	add_child(box)


## A 100 m square facing the camera.
func _wall() -> ArrayOccluder3D:
	var vertices := PackedVector3Array()
	var indices := PackedInt32Array()
	for y in SIDE:
		for x in SIDE:
			vertices.append(Vector3(x, y, 0) * (100.0 / (SIDE - 1)) - Vector3(50, 50, 0))
			if x > 0 and y > 0:
				var i := y * SIDE + x
				indices.append_array([i, i - 1, i - SIDE, i - 1, i - SIDE - 1, i - SIDE])
	var occluder := ArrayOccluder3D.new()
	occluder.set_arrays(vertices, indices)
	return occluder
