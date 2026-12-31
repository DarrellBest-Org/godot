extends SceneTree
## Flies a camera through a streamed world and writes down every frame (`aaa world-stream`; world.py makes the report):
##   godot [--headless] --path game --script res://addons/aaa_world/world_fly.gd -- <request.json>
##
## The request: manifest, out, path ([[x, y, z], ...] in world metres), speed (m/s), laps, frame_ms (the pace: a frame
## that is done sooner waits), view_distance, settle_seconds (the longest wait), origin_threshold (0: no floating
## origin), shift_every (seconds of flight between origin shifts of `origin_threshold` metres, back and forth, that come
## on top of those the threshold asks for; 0: none) and streamer (properties by name).
##
## A frame's `work` is all the main thread did between two waits. The wait comes after the last `_process`, so a frame is
## the drawing of the one before (when there is a renderer), physics with any origin shift, and streaming, in that order,
## each with the engine's own upkeep of what was added and moved.

const COLUMNS := [
	"t", "work_ms", "streamer_ms", "instantiate_ms", "loaded", "in_flight", "queue", "clear_m", "objects",
	"memory_mb", "shift_ms", "lap", "late", "moved",
]


class Tail:
	extends Node
	signal reached

	func _init() -> void:
		process_priority = 1 << 20

	func _process(_delta: float) -> void:
		reached.emit()


var _tail := Tail.new()
var _request: Dictionary
var _world: Node3D
var _camera: Camera3D
var _streamer: AaaWorldStreamer
var _origin: AaaFloatingOrigin
var _rows := PackedFloat64Array()  # flat, a row of COLUMNS a frame: an Array a frame would show up in the memory
var _events: Array[Array] = []
var _snapshots: Array[Dictionary] = []
var _began := 0
var _resumed := 0
var _shift_ms := 0.0
var _at := PackedFloat64Array([0.0, 0.0, 0.0])
var _lap := 0
var _next_shift := 0.0
var _shift_way := 1.0
var _headless := DisplayServer.get_name() == "headless"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var source := _open()
	if source == null:
		quit(1)
		return
	if not _headless:
		DisplayServer.window_set_size(Vector2i(320, 180))  # the pixels are not what is measured
	_build_world(source)
	_streamer.tile_loaded.connect(_on_tile.bind(1))
	_streamer.tile_unloaded.connect(func(cell: Vector2i) -> void: _on_tile(cell, null, 0))
	if _origin != null:
		_origin.shifted.connect(func(_shift: Vector3, _offset: PackedFloat64Array) -> void:
			_shift_ms += _origin.last_shift_ms)
		if _request["shift_every"] > 0:
			_origin.shift_by(Vector3(-0.5 * _origin.threshold, 0, 0))  # so that the shifts stay within the threshold
			physics_frame.connect(_shift_on_time)

	var path: Array = _request["path"]
	_put(path[0])
	_began = Time.get_ticks_usec()
	_resumed = _began
	for frame in 30:
		await _frame()
	_snapshot("empty")
	_streamer.source = source
	await _settle()
	_snapshot("start")
	_streamer.reset_worst()
	for lap in int(_request["laps"]):
		_lap = lap + 1
		await _fly(path)
		_lap = 0
		await _settle()
		_snapshot("lap_%d" % (lap + 1))
	var stats := _streamer.stats()
	_put([1.0e6, path[0][1], 1.0e6])
	await _settle()
	_snapshot("left")
	var failed := {}
	var failures := _streamer.failures()
	for cell in failures:
		failed["%d,%d" % [cell.x, cell.y]] = failures[cell]
	var out := FileAccess.open(_request["out"], FileAccess.WRITE)
	out.store_string(JSON.stringify({
		"columns": COLUMNS, "frames": _rows, "events": _events, "snapshots": _snapshots, "stats": stats,
		"failed": failed, "shifts": _origin.shift_count if _origin != null else 0,
		"worst_shift_ms": _origin.worst_shift_ms if _origin != null else 0.0,
		"renderer": RenderingServer.get_video_adapter_name(),
	}))
	out.close()
	print("BUILD WORLDSTREAM %s" % _request["out"])
	_world.free()
	quit(0)


## Reads the request. Null, with the error logged, when the manifest is no good.
func _open() -> AaaWorldSource:
	_request = JSON.parse_string(FileAccess.get_file_as_string(OS.get_cmdline_user_args()[0]))
	var source := AaaWorldSource.from_manifest(_request["manifest"])
	if source.error != "":
		push_error(source.error)
		return null
	if _headless:
		root.size = Vector2i(1280, 720)  # the camera's frustum: the headless window is a small square
	root.add_child(_tail)
	return source


## The world, with a streamer that has no source yet. Freeing `_world` takes all of it away again.
func _build_world(source: AaaWorldSource) -> void:
	_world = Node3D.new()
	root.add_child(_world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	_world.add_child(sun)
	_camera = Camera3D.new()
	_camera.far = _request["view_distance"]
	_world.add_child(_camera)
	_streamer = AaaWorldStreamer.new()
	_streamer.cell_size = source.cell_size
	for property: String in _request["streamer"]:
		_streamer.set(property, _request["streamer"][property])
	_world.add_child(_streamer)
	if _request["origin_threshold"] > 0:
		_origin = AaaFloatingOrigin.new()
		_origin.threshold = _request["origin_threshold"]
		_origin.focus = _camera
		_world.add_child(_origin)


## One frame, then the wait for the next; the wait is not counted.
func _frame() -> float:
	await _tail.reached
	if _headless:
		# Without drawing, the rendering server puts off its upkeep of new instances until the next one is freed, and
		# that tile would seem to cost 10 ms. Freeing one here does it every frame, as drawing would.
		RenderingServer.free_rid(RenderingServer.instance_create())
	var done := Time.get_ticks_usec()
	_record(done)
	var spare := int(_request["frame_ms"] * 1000.0) - (done - _resumed)
	if spare > 0:
		OS.delay_usec(spare)
	var now := Time.get_ticks_usec()
	var delta := (now - _resumed) / 1.0e6
	_resumed = now
	return delta


## Writes down the frame that ended at `done` (microseconds).
func _record(done: int) -> void:
	var stats := _streamer.stats()
	var clear := _streamer.clear_distance()
	_rows.append_array(PackedFloat64Array([
		(done - _began) / 1.0e6, (done - _resumed) / 1000.0, stats["last_frame_ms"], stats["last_instantiate_ms"],
		stats["loaded"], stats["loading"] + stats["attaching"], stats["queue"], clear if is_finite(clear) else -1.0,
		Performance.get_monitor(Performance.OBJECT_COUNT), Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0,
		_shift_ms, _lap, stats.get("late", 0), stats.get("moved_at_once", 0) if _shift_ms > 0.0 else 0,
	]))
	_shift_ms = 0.0


func _shift_on_time() -> void:
	var now := Time.get_ticks_usec() / 1.0e6
	if _lap == 0:
		_next_shift = now + float(_request["shift_every"])
	elif now >= _next_shift:
		_next_shift = now + float(_request["shift_every"])
		_origin.shift_by(Vector3(_origin.threshold * _shift_way, 0, 0))
		_shift_way = -_shift_way


func _settle() -> void:
	var calm := 0
	var limit := Time.get_ticks_msec() + int(_request["settle_seconds"] * 1000.0)
	while calm < 10 and Time.get_ticks_msec() < limit:
		await _frame()
		calm = calm + 1 if _streamer.is_settled() else 0
	if calm < 10:
		push_error("the streamer did not settle in %s s: %s" % [_request["settle_seconds"], _streamer.stats()])


func _fly(path: Array) -> void:
	var delta := 0.0
	for leg in path.size() - 1:
		var from: Array = path[leg]
		var to: Array = path[leg + 1]
		var length := Vector3(to[0] - from[0], to[1] - from[1], to[2] - from[2]).length()
		var gone := 0.0
		while gone < length:
			gone = minf(gone + float(_request["speed"]) * delta, length)
			var share := gone / length
			_put([lerpf(from[0], to[0], share), lerpf(from[1], to[1], share), lerpf(from[2], to[2], share)])
			if to[0] != from[0] or to[2] != from[2]:
				_camera.rotation.y = atan2(from[0] - to[0], from[2] - to[2])
			delta = await _frame()


## The camera at a world position.
func _put(at: Array) -> void:
	_at = PackedFloat64Array(at)
	if _origin != null:
		_camera.position = _origin.to_scene(at[0], at[1], at[2])
	else:
		_camera.position = Vector3(at[0], at[1], at[2])


func _on_tile(cell: Vector2i, _root: Node, loaded: int) -> void:
	_events.append([
		(Time.get_ticks_usec() - _began) / 1.0e6, cell.x, cell.y, loaded,
		AaaWorldGrid.distance_to(cell, _at[0], _at[2], _streamer.cell_size), _lap,
	])


func _snapshot(name: String) -> void:
	_snapshots.append({
		"name": name, "t": (Time.get_ticks_usec() - _began) / 1.0e6, "loaded": _streamer.stats()["loaded"],
		"objects": Performance.get_monitor(Performance.OBJECT_COUNT),
		"nodes": Performance.get_monitor(Performance.OBJECT_NODE_COUNT),
		"resources": Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT),
		"orphans": Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT),
		"memory_mb": Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0,
	})
