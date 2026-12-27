class_name AaaWorldStreamer
extends Node3D
## Keeps the scene tiles round one or more moving points loaded. Tiles sit on a square grid in x and z; files load on
## Godot's loader threads, scenes are instantiated on a worker thread, and their nodes enter the tree a few at a time so
## that a frame never spends more than `budget_ms` here.
##
##   var streamer := AaaWorldStreamer.new()
##   streamer.source = AaaWorldSource.from_manifest("res://world/tiles.json")
##   streamer.cell_size = 128.0
##   streamer.add_focus(player)      # none: the viewport's current camera
##   add_child(streamer)             # as a child of the world's root, at the identity
##
## A tile is wanted while any focus is within `load_radius` of its nearest edge, and let go once all have been farther
## than `unload_radius` for `unload_delay` seconds. The gap between the radii is what stops a tile at the edge from
## coming and going, so leave at least the distance a player dithers over.
##
## How a tile is split: the children of plain, scriptless Node3D and Node nodes are added one by one, from the first to
## the last; anything else (a mesh, a body with its shapes, a skeleton, a node with a script) goes in whole with all below
## it, as its `_ready` and its siblings expect. A tile whose root has a script, or a node with the metadata `aaa_whole`,
## is therefore one step, however long it takes; `stats().over_budget_steps` counts those that took too long. A tile stays
## hidden until all of it is in.
##
## With an AaaFloatingOrigin beside it, tiles are placed from their cell in 64 bits after each shift, so they gather no
## error. Moving a tile costs time for each mesh instance in it, so a shift moves at once only the tiles that matter in
## that frame, and the others under the budget in the frames after (`late` in `stats()`). A tile may be late only while
##   - it is farther than `shift_near` from every focus, and its old place, where it still is, farther than any loaded tile;
##   - no camera that draws this world, mirrors and split screens included, has either place in its frustum. This is
##     checked again each frame, and once more right before drawing.
## So `AaaFloatingOrigin.threshold` must be large, or old places come too close and all tiles move at once: at least
## `unload_radius` twice and three `cell_size`. `tile_at` puts a late tile in place first.

signal tile_loaded(cell: Vector2i, root: Node)  ## All in the tree and visible. `root` is null for an empty cell.
signal tile_unloading(cell: Vector2i, root: Node)  ## Still whole: the moment to save its state.
signal tile_unloaded(cell: Vector2i)
signal tile_failed(cell: Vector2i, reason: String)

enum State { LOADING, BUILDING, ATTACHING, LOADED, DETACHING }

## Unloading is sure of this much of the budget, or a camera that never stops would let old tiles pile up.
const UNLOAD_SHARE := 0.25
## A moved tile costs this many times what setting its position does: the rest falls due after `_process`, when Godot tells
## each node below it and the rendering server takes in each instance (measured by slices/world/shift_profile.gd).
const MOVE_SHARE := 5.5
## Metres above and below a camera in which a tile's contents are looked for.
const TILE_HEIGHT := 512.0
## A step's time is guessed from its nodes; this much is added for a guess that is too low.
const GUESS_MARGIN := 1.5

@export_range(1.0, 4096.0, 0.1, "or_greater", "suffix:m") var cell_size := 128.0
@export_range(0.0, 65536.0, 1.0, "or_greater", "suffix:m") var load_radius := 512.0
@export_range(0.0, 65536.0, 1.0, "or_greater", "suffix:m") var unload_radius := 640.0
@export_range(0.0, 60.0, 0.1, "or_greater", "suffix:s") var unload_delay := 1.0
## Main-thread time a frame for everything this node does. 0: no limit.
@export_range(0.0, 16.0, 0.1, "or_greater", "suffix:ms") var budget_ms := 2.0
## Tiles on their way from disk to the tree at once: more is faster and holds more memory.
@export_range(1, 64) var max_in_flight := 6
## Files read at once. More than 1 is not safe without a renderer (`--headless`, a server) on Godot 4.7.2: two loader
## threads creating meshes or materials at the same time now and then mix up RIDs ("Attempting to initialize the wrong
## RID"). It was not seen with Vulkan.
@export_range(1, 16) var max_loads := 1
## Seconds ahead of the focus that count when choosing what to load first.
@export_range(0.0, 30.0, 0.1, "suffix:s") var look_ahead := 2.0
## Unloaded tiles kept out of the tree for reuse, by scene path (a procedural tile only for its own cell). They come
## back as they left: `_ready` does not run again and changes made in play are still there.
@export_range(0, 1024) var pool_size := 0
@export var instantiate_on_worker := true
## Metres a focus moves before the set of wanted tiles is worked out again: tiles may come this much late.
@export_range(0.0, 100.0, 0.1, "suffix:m") var update_distance := 4.0
## An origin shift moves tiles this near to a focus at once, whether seen or not: what the player may touch, and what may
## cast a shadow into view. INF: all tiles, always.
@export_range(0.0, 65536.0, 1.0, "or_greater", "suffix:m") var shift_near := 192.0
## Metres by which a tile's contents may stick out of its cell.
@export_range(0.0, 1024.0, 1.0, "or_greater", "suffix:m") var overhang := 16.0
## Where in its cell a tile's scene has its origin: (0, 0) the corner with the least x and z, (0.5, 0.5) the middle.
@export var anchor := Vector2.ZERO

var source: AaaWorldSource:
	set(value):
		if value != source:
			source = value
			_size_checked = false
			remake()
		_dirty = true

## Null with a renderer. Without one, two threads that create and free meshes, MultiMeshes or instances at the same time
## mix up their RIDs (Godot 4.7.2): this node frees under this lock, and a `procedural` that makes such things takes it.
static var rid_lock: Mutex = Mutex.new() if DisplayServer.get_name() == "headless" else null

var _foci: Array[Node3D] = []
var _points: Array[PackedFloat64Array] = []  # per focus: world x, z, velocity x, z
var _planned_at: Array[PackedFloat64Array] = []
var _offset := PackedFloat64Array([0.0, 0.0, 0.0])
var _dirty := true
var _size_checked := false
var _now := 0.0
var _tiles: Dictionary[Vector2i, Tile] = {}
var _queue: Array[Vector2i] = []  # the most urgent last
var _loads := {}  # path -> the cells waiting for it (none: no longer wanted, but a load cannot be called off)
var _jobs: Array[Job] = []
var _attaching: Array[Tile] = []
var _detaching: Array[Tile] = []
var _leaving: Dictionary[Vector2i, float] = {}  # cell -> when it goes
var _failed: Dictionary[Vector2i, String] = {}
var _pool: Array[Tile] = []  # the oldest first
var _late: Array[Tile] = []  # still where they were before the last origin shift
var _late_by := Vector3.ZERO  # from where they belong to where they are
var _just_shifted := false
var _node_ms := 0.02  # what a node costs to add, to remove and to show, learned as it goes
var _free_ms := 0.02
var _show_ms := 0.002
var _frame_began := 0
var _owed_ms := 0.0  # falls due later in this frame, for the tiles moved in it: the streaming leaves room
var _steps_this_frame := 0
var _attach_usec := 0
var _loaded := 0
var _stats := {
	"last_instantiate_ms": 0.0, "worst_instantiate_ms": 0.0, "last_frame_ms": 0.0, "worst_frame_ms": 0.0,
	"over_budget_steps": 0, "moved_at_once": 0, "loads": 0, "unloads": 0, "pool_hits": 0,
}


class Part:
	extends RefCounted
	var node: Node
	var parent: Node
	var count := 1
	var owned: Array[Node] = []  # those of its nodes that the tile's root owns


class Tile:
	extends RefCounted
	var cell: Vector2i
	var state := State.LOADING
	var key := ""
	var root: Node
	var parts: Array[Part] = []
	var attached := 0  # parts in the tree; they go in first to last and come out last to first
	var in_tree := false
	var announced := false  # tile_loaded was sent, so tile_unloaded is owed
	var visible := true  # as the scene was authored
	var node_count := 1
	var bodies: Array[Node] = []
	var priority := 0.0

	## Takes the tile apart, off the tree and on the worker thread, into what goes in one step at a time.
	func split() -> void:
		var spatial := root as Node3D
		if spatial != null:
			visible = spatial.visible
		for body in root.find_children("*", "PhysicsBody3D", true, false) + [root]:
			var rigid := body as RigidBody3D
			if (
				body is CharacterBody3D or body is AnimatableBody3D
				or (rigid != null and rigid.freeze_mode == RigidBody3D.FREEZE_MODE_KINEMATIC)
			):
				bodies.append(body)
		_split_below(root)
		for part in parts:
			node_count += part.count

	func _split_below(parent: Node) -> void:
		if (
			parent.get_script() != null or parent.has_meta(&"aaa_whole")
			or parent.get_class() not in ["Node3D", "Node"]
		):
			return
		var children := parent.get_children()
		for index in range(children.size() - 1, -1, -1):  # from the last, which is quick
			parent.remove_child(children[index])
		for child in children:
			var part := Part.new()
			part.node = child
			part.parent = parent
			parts.append(part)
			_split_below(child)
			var below := child.find_children("*", "", true, false)
			part.count = 1 + below.size()
			below.append(child)
			for node in below:
				if node.owner == root:
					node.owner = null  # Godot complains about an owner that is not above it yet
					part.owned.append(node)


class Job:
	extends RefCounted
	var tile: Tile
	var scene: PackedScene
	var maker: Callable
	var task := -1
	var error := ""

	func run() -> void:
		if scene != null:
			tile.root = scene.instantiate()
			if tile.root == null:
				error = "the scene could not be instantiated"
		else:
			tile.root = maker.call(tile.cell)
		scene = null
		if tile.root != null:
			tile.split()


# --- for the game -----------------------------------------------------------------------------------------------


func add_focus(node: Node3D) -> void:
	if node not in _foci:
		_foci.append(node)
		_dirty = true


func remove_focus(node: Node3D) -> void:
	_foci.erase(node)
	_dirty = true


func stats() -> Dictionary:
	var report := _stats.duplicate()
	report.merge({
		"loaded": _loaded, "loading": _loads.size() + _jobs.size(), "attaching": _attaching.size(),
		"unloading": _detaching.size(), "queue": _queue.size(), "pooled": _pool.size(), "failed": _failed.size(),
		"late": _late.size(),
	})
	return report


func reset_worst() -> void:
	_stats["worst_instantiate_ms"] = 0.0
	_stats["worst_frame_ms"] = 0.0
	_stats["over_budget_steps"] = 0


## Nothing left to load or unload for where the foci are now.
func is_settled() -> bool:
	return (
		not _dirty and _queue.is_empty() and _loads.is_empty() and _jobs.is_empty() and _attaching.is_empty()
		and _detaching.is_empty() and _leaving.is_empty() and _late.is_empty()
	)


func loaded_cells() -> Array[Vector2i]:
	var cells: Array[Vector2i] = []
	for cell in _tiles:
		if _tiles[cell].state == State.LOADED:
			cells.append(cell)
	return cells


## The root of a loaded tile, or null.
func tile_at(cell: Vector2i) -> Node:
	var tile: Tile = _tiles.get(cell)
	if tile == null or tile.state != State.LOADED:
		return null
	if tile in _late:
		_late.erase(tile)
		_place(tile)
	return tile.root


func failures() -> Dictionary[Vector2i, String]:
	return _failed.duplicate()


## Failed cells are not asked for again until this is called.
func retry_failed() -> void:
	_failed.clear()
	_dirty = true


## Has the tiles that `source.procedural` made in these cells (none given: in all) made again, as what they are made from
## has changed. The old ones go first, so a cell in view is empty for some frames.
func remake(cells: Array[Vector2i] = []) -> void:
	var old: Array[Tile] = []
	old.append_array(_tiles.values())
	old.append_array(_detaching)
	old.append_array(_pool)
	for job in _jobs:
		old.append(job.tile)
	for tile in old:
		if tile.key.begins_with("cell:") and (cells.is_empty() or tile.cell in cells):
			tile.key = ""  # so it is not pooled
			if tile in _pool:
				_pool.erase(tile)
				_detaching.append(tile)
			elif _tiles.get(tile.cell) == tile:
				_drop(tile)
	_dirty = true


## Metres from the nearest focus to the nearest wanted tile that is not visible yet (INF: none). The view is whole as
## long as this is beyond the camera's far plane.
func clear_distance() -> float:
	var nearest := INF
	for cell in _queue:
		nearest = minf(nearest, _distance(cell))
	for path: String in _loads:
		for cell: Vector2i in _loads[path]:
			nearest = minf(nearest, _distance(cell))
	for job in _jobs:
		if _tiles.get(job.tile.cell) == job.tile:
			nearest = minf(nearest, _distance(job.tile.cell))
	for tile in _attaching:
		nearest = minf(nearest, _distance(tile.cell))
	return nearest


## A cell's origin in the scene as it is now shifted.
func cell_position(cell: Vector2i) -> Vector3:
	return Vector3(
		(cell.x + anchor.x) * cell_size - _offset[0], -_offset[1], (cell.y + anchor.y) * cell_size - _offset[2]
	)


## AaaFloatingOrigin calls this at each shift, once everything else has moved.
func aaa_origin_shifted(offset: PackedFloat64Array) -> void:
	var by := Vector3(offset[0] - _offset[0], offset[1] - _offset[1], offset[2] - _offset[2])
	var lagging := not _late.is_empty()  # from a shift just before: they must not fall two behind
	_offset = offset
	if is_inside_tree():
		_read_foci(0.0)
	_late.clear()
	_late_by = by
	_just_shifted = true
	var tiles: Array[Tile] = []
	for tile in _detaching:  # the first here is the last to be moved later, and has gone by then, with luck
		if tile.in_tree:
			tiles.append(tile)
	for cell in _tiles:
		if _tiles[cell].in_tree:
			tiles.append(_tiles[cell])
	var needed := tiles if lagging else _needed_now(tiles, _late)
	for tile in needed:
		_place(tile)
	_stats["moved_at_once"] = needed.size()
	if not _late.is_empty() and not RenderingServer.frame_pre_draw.is_connected(_before_drawing):
		RenderingServer.frame_pre_draw.connect(_before_drawing)


# --- the frame ----------------------------------------------------------------------------------------------------


func _process(delta: float) -> void:
	if source == null:
		return
	_frame_began = Time.get_ticks_usec()
	_owed_ms = 0.0
	_steps_this_frame = 0
	_attach_usec = 0
	_now += delta
	_read_foci(delta)
	if _just_shifted:
		# The shift has had this frame's time, and more: the rest waits for the next. A camera that has turned since is
		# seen to by _before_drawing.
		_just_shifted = false
		_stats["last_frame_ms"] = (Time.get_ticks_usec() - _frame_began) / 1000.0
		_stats["last_instantiate_ms"] = 0.0
		return
	if not _late.is_empty():
		_catch_up(budget_ms)
	if _dirty or _has_moved():
		_plan()
	for cell: Vector2i in _leaving.keys():
		if _now >= _leaving[cell]:
			_leaving.erase(cell)
			_drop(_tiles[cell])
	_collect_loads()
	_collect_jobs()
	_start_loads()
	_detach_some(budget_ms * UNLOAD_SHARE)
	_attach_some()
	_detach_some(budget_ms)
	var spent := (Time.get_ticks_usec() - _frame_began) / 1000.0
	_stats["last_frame_ms"] = spent
	_stats["worst_frame_ms"] = maxf(_stats["worst_frame_ms"], spent)
	_stats["last_instantiate_ms"] = _attach_usec / 1000.0
	_stats["worst_instantiate_ms"] = maxf(_stats["worst_instantiate_ms"], _attach_usec / 1000.0)


func _read_foci(delta: float) -> void:
	var nodes: Array[Node3D] = []
	for index in range(_foci.size() - 1, -1, -1):
		if not is_instance_valid(_foci[index]):
			_foci.remove_at(index)
			_dirty = true
		elif _foci[index].is_inside_tree():
			nodes.append(_foci[index])
	if _foci.is_empty():
		var camera := get_viewport().get_camera_3d()
		if camera != null:
			nodes.append(camera)
	if nodes.is_empty():
		return  # between two cameras, say: keep what is loaded
	if nodes.size() != _points.size():
		_points.clear()
		_dirty = true
	for index in nodes.size():
		var at := nodes[index].global_position
		var x := at.x + _offset[0]
		var z := at.z + _offset[2]
		if index == _points.size():
			_points.append(PackedFloat64Array([x, z, 0.0, 0.0]))
			continue
		var point := _points[index]
		var step := Vector2(x - point[0], z - point[1])
		if step.length() > maxf(cell_size, load_radius * 0.5):  # a teleport says nothing about where it goes next
			point[2] = 0.0
			point[3] = 0.0
		elif delta > 0.0:
			var blend := minf(delta * 5.0, 1.0)
			point[2] = lerpf(point[2], step.x / delta, blend)
			point[3] = lerpf(point[3], step.y / delta, blend)
		point[0] = x
		point[1] = z
		_points[index] = point


# --- after an origin shift ------------------------------------------------------------------------------------


## Moves the late tiles that have come to matter, and as many others as fit into `limit_ms`.
func _catch_up(limit_ms: float) -> void:
	_move_needed()
	var due := 0.0
	while not _late.is_empty() and (limit_ms > 0.0 or budget_ms <= 0.0):
		var began := Time.get_ticks_usec()
		_place(_late.pop_back())
		_steps_this_frame += 1
		due += (Time.get_ticks_usec() - began) / 1000.0 * MOVE_SHARE
		if budget_ms > 0.0 and due >= limit_ms:
			break
	_owed_ms = due * (1.0 - 1.0 / MOVE_SHARE)
	if _late.is_empty() and RenderingServer.frame_pre_draw.is_connected(_before_drawing):
		RenderingServer.frame_pre_draw.disconnect(_before_drawing)


## A camera may have turned after `_process`. Godot has sent this frame's transforms by now, so these are sent by hand.
func _before_drawing() -> void:
	if _late.is_empty() or not is_inside_tree():
		return
	for tile in _move_needed():
		if is_instance_valid(tile.root):
			tile.root.propagate_call(&"force_update_transform")


func _move_needed() -> Array[Tile]:
	var rest: Array[Tile] = []
	var needed := _needed_now(_late, rest)
	_late = rest
	for tile in needed:
		_place(tile)
	return needed


## Which of these tiles cannot be late (see the top of this file); the others are added to `rest`.
func _needed_now(tiles: Array[Tile], rest: Array[Tile]) -> Array[Tile]:
	if tiles.is_empty() or is_inf(shift_near) or _points.is_empty():
		return tiles.duplicate()
	var half := Vector3(cell_size * 0.5 + overhang, TILE_HEIGHT, cell_size * 0.5 + overhang)
	# A frustum as [normal, limit, ...]: a tile is outside if its centre is beyond the limit of any plane. The limit has the
	# tile's size in it, the same for all.
	var frusta: Array[Array] = []
	for camera in _cameras():
		var planes := []
		for plane: Plane in camera.get_frustum():
			planes.append([plane.normal, plane.d + plane.normal.abs().dot(half)])
		frusta.append([camera.global_position.y, planes])
	var clear := maxf(unload_radius, load_radius) + 2.0 * cell_size
	var needed: Array[Tile] = []
	for tile in tiles:
		var centre := cell_position(tile.cell) + Vector3(0.5 - anchor.x, 0.0, 0.5 - anchor.y) * cell_size
		var old := centre + _late_by
		var matters := _distance(tile.cell) <= shift_near
		if not matters:
			for point in _points:
				if Vector2(old.x + _offset[0] - point[0], old.z + _offset[2] - point[1]).length() <= clear:
					matters = true
		if not matters:
			for frustum in frusta:
				centre.y = frustum[0]
				old.y = frustum[0]
				if _meets(centre, frustum[1]) or _meets(old, frustum[1]):
					matters = true
					break
		if matters:
			needed.append(tile)
		else:
			rest.append(tile)
	return needed


static func _meets(centre: Vector3, planes: Array) -> bool:
	for plane: Array in planes:
		if centre.dot(plane[0]) > plane[1]:
			return false
	return true


## The current cameras of all viewports that show this node's world. Every Viewport is in Godot's group `_viewports`.
func _cameras() -> Array[Camera3D]:
	var cameras: Array[Camera3D] = []
	var world := get_world_3d()
	for viewport: Viewport in get_tree().get_nodes_in_group(&"_viewports"):
		var camera := viewport.get_camera_3d()
		if camera != null and viewport.find_world_3d() == world:
			cameras.append(camera)
	return cameras


func _has_moved() -> bool:
	if _planned_at.size() != _points.size():
		return true
	for index in _points.size():
		var dx := _points[index][0] - _planned_at[index][0]
		var dz := _points[index][1] - _planned_at[index][1]
		if dx * dx + dz * dz > 0.0 and dx * dx + dz * dz >= update_distance * update_distance:
			return true
	return false


func _plan() -> void:
	if _points.is_empty():
		return
	_dirty = false
	if not _size_checked:
		_size_checked = true
		if source.cell_size > 0.0 and not is_equal_approx(source.cell_size, cell_size):
			push_error("AaaWorldStreamer: cell_size is %s m, but its source's tiles are %s m." % [cell_size, source.cell_size])
	_planned_at.clear()
	for point in _points:
		_planned_at.append(point.duplicate())
	var urgency := {}
	for point in _points:
		for cell in AaaWorldGrid.cells_within(point[0], point[1], cell_size, load_radius):
			if _tiles.has(cell) or _failed.has(cell) or not source.has(cell):
				continue
			urgency[cell] = minf(urgency.get(cell, INF), _priority(cell, point))
	for tile in _detaching:
		urgency.erase(tile.cell)  # asked for again when it has gone
	_queue.assign(urgency.keys())
	_queue.sort_custom(func(a: Vector2i, b: Vector2i) -> bool: return urgency[a] > urgency[b])
	for cell: Vector2i in _tiles.keys():
		var tile := _tiles[cell]
		if _distance(cell) <= maxf(unload_radius, load_radius):
			_leaving.erase(cell)
		elif tile.state != State.LOADED:
			_drop(tile)  # after a teleport, make room at once
		elif not _leaving.has(cell):
			_leaving[cell] = _now + unload_delay
		if tile.state == State.ATTACHING:
			tile.priority = INF
			for point in _points:
				tile.priority = minf(tile.priority, _priority(cell, point))


func _priority(cell: Vector2i, point: PackedFloat64Array) -> float:
	return AaaWorldGrid.priority(cell, point[0], point[1], point[2], point[3], look_ahead, cell_size)


func _distance(cell: Vector2i) -> float:
	var nearest := INF
	for point in _points:
		nearest = minf(nearest, AaaWorldGrid.distance_to(cell, point[0], point[1], cell_size))
	return nearest


# --- from disk to a split tile --------------------------------------------------------------------------------


func _start_loads() -> void:
	while (
		not _queue.is_empty() and _loads.size() < max_loads
		and _loads.size() + _jobs.size() + _attaching.size() < max_in_flight
	):
		if _steps_this_frame > 0 and _over_budget(0.0):
			return
		_steps_this_frame += 1
		var tile := Tile.new()
		tile.cell = _queue.pop_back()
		var path := source.path(tile.cell)
		tile.key = path if path != "" else "cell:%s" % tile.cell
		_tiles[tile.cell] = tile
		var kept := _pool.find_custom(func(other: Tile) -> bool: return other.key == tile.key)
		if kept >= 0:
			var cell := tile.cell
			tile = _pool.pop_at(kept)
			tile.cell = cell
			_tiles[cell] = tile
			_stats["pool_hits"] += 1
			_ready_to_attach(tile)
		elif path == "":
			_build(tile, null)
		elif _loads.has(path):
			_loads[path].append(tile.cell)
		else:
			var error := ResourceLoader.load_threaded_request(path, "PackedScene")
			if error != OK:
				_fail(tile, "%s: %s" % [path, error_string(error)])
			else:
				_loads[path] = [tile.cell]


func _collect_loads() -> void:
	for path: String in _loads.keys():
		var status := ResourceLoader.load_threaded_get_status(path)
		if status == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
			continue
		var scene := ResourceLoader.load_threaded_get(path) as PackedScene
		var cells: Array = _loads[path]
		_loads.erase(path)
		for cell: Vector2i in cells:
			if scene == null:
				_fail(_tiles[cell], "%s did not load as a scene" % path)
			else:
				_build(_tiles[cell], scene)


func _build(tile: Tile, scene: PackedScene) -> void:
	tile.state = State.BUILDING
	var job := Job.new()
	job.tile = tile
	job.scene = scene
	job.maker = source.procedural
	if instantiate_on_worker:
		job.task = WorkerThreadPool.add_task(job.run, false, "AaaWorldStreamer tile")
	else:
		var began := Time.get_ticks_usec()
		job.run()
		_attach_usec += Time.get_ticks_usec() - began
	_jobs.append(job)


func _collect_jobs() -> void:
	for index in range(_jobs.size() - 1, -1, -1):
		var job := _jobs[index]
		if job.task >= 0:
			if not WorkerThreadPool.is_task_completed(job.task):
				continue
			WorkerThreadPool.wait_for_task_completion(job.task)
		_jobs.remove_at(index)
		if _tiles.get(job.tile.cell) != job.tile:  # let go meanwhile
			if job.tile.root != null:
				job.tile.state = State.DETACHING
				_detaching.append(job.tile)
		elif job.error != "":
			_fail(job.tile, job.error)
		elif job.tile.root == null:
			_finish(job.tile)
		else:
			_ready_to_attach(job.tile)


func _ready_to_attach(tile: Tile) -> void:
	tile.state = State.ATTACHING
	tile.priority = INF
	for point in _points:
		tile.priority = minf(tile.priority, _priority(tile.cell, point))
	_attaching.append(tile)


func _fail(tile: Tile, reason: String) -> void:
	_tiles.erase(tile.cell)
	_failed[tile.cell] = reason
	push_warning("AaaWorldStreamer: cell %s: %s" % [tile.cell, reason])
	tile_failed.emit(tile.cell, reason)


# --- into the tree and out of it ------------------------------------------------------------------------------


func _spent_ms() -> float:
	return (Time.get_ticks_usec() - _frame_began) / 1000.0 + _owed_ms


func _over_budget(next_ms: float) -> bool:
	return budget_ms > 0.0 and _spent_ms() + next_ms > budget_ms


## Before a step: whether it may still go into this frame. The first of a frame always may, or a step longer than the
## budget would never happen.
func _may_step(guess_ms: float, limit_ms: float) -> bool:
	if _steps_this_frame > 0 and budget_ms > 0.0:
		if _spent_ms() + guess_ms * GUESS_MARGIN > limit_ms:
			return false
	_steps_this_frame += 1
	return true


## Mixes a step's cost into the guess for the next. One that took far longer than guessed (the thread lost its core)
## counts for four times the guess at most.
func _learned(guess: float, usec: int, nodes: int) -> float:
	var took := usec / 1000.0
	if budget_ms > 0.0 and took > budget_ms:
		_stats["over_budget_steps"] += 1
	return maxf(lerpf(guess, minf(took / nodes, guess * 4.0), 0.1), 0.0001)


func _attach_some() -> void:
	var began := Time.get_ticks_usec()
	while not _attaching.is_empty():
		var tile := _attaching[0]
		for other in _attaching:
			if other.in_tree and not tile.in_tree or other.in_tree == tile.in_tree and other.priority < tile.priority:
				tile = other
		if not _attach(tile):
			break
	_attach_usec += Time.get_ticks_usec() - began


## False: out of budget.
func _attach(tile: Tile) -> bool:
	var spatial := tile.root as Node3D
	if not tile.in_tree:
		if not _may_step(_node_ms, budget_ms):
			return false
		if spatial != null:
			spatial.visible = false
		tile.in_tree = true
		_place(tile)
		var began := Time.get_ticks_usec()
		add_child(tile.root)
		_node_ms = _learned(_node_ms, Time.get_ticks_usec() - began, 1 if tile.parts else tile.node_count)
	while tile.attached < tile.parts.size():
		var part := tile.parts[tile.attached]
		if not _may_step(_node_ms * part.count, budget_ms):
			return false
		var began := Time.get_ticks_usec()
		if is_instance_valid(part.node) and is_instance_valid(part.parent):
			part.parent.add_child(part.node)
			for node in part.owned:
				if is_instance_valid(node) and node.owner == null:
					node.owner = tile.root
		tile.attached += 1
		_node_ms = _learned(_node_ms, Time.get_ticks_usec() - began, part.count)
	if spatial != null and tile.visible:
		if not _may_step(_show_ms * tile.node_count, budget_ms):
			return false
		var began := Time.get_ticks_usec()
		if tile in _late:
			_late.erase(tile)
			_place(tile)
		spatial.visible = true
		_show_ms = _learned(_show_ms, Time.get_ticks_usec() - began, tile.node_count)
	_attaching.erase(tile)
	_finish(tile)
	return true


func _finish(tile: Tile) -> void:
	tile.state = State.LOADED
	tile.announced = true
	_loaded += 1
	_stats["loads"] += 1
	tile_loaded.emit(tile.cell, tile.root)


func _place(tile: Tile) -> void:
	var spatial := tile.root as Node3D
	if spatial == null or not tile.in_tree:
		return
	if not spatial.is_inside_tree():
		spatial.position = cell_position(tile.cell)
	elif tile.bodies.is_empty():
		spatial.position = cell_position(tile.cell)
		if spatial.is_physics_interpolated_and_enabled():
			spatial.reset_physics_interpolation()
	else:
		tile.bodies.assign(tile.bodies.filter(func(node: Variant) -> bool: return is_instance_valid(node)))
		var platforms := AaaFloatingOrigin.release_platforms(tile.bodies)
		spatial.position = cell_position(tile.cell)
		AaaFloatingOrigin.teleport_kinematic(tile.bodies, platforms)
		if spatial.is_physics_interpolated_and_enabled():
			spatial.reset_physics_interpolation()


## Lets a tile go, whatever state it is in.
func _drop(tile: Tile) -> void:
	_tiles.erase(tile.cell)
	_leaving.erase(tile.cell)
	_attaching.erase(tile)
	match tile.state:
		State.LOADING:
			for path: String in _loads:
				_loads[path].erase(tile.cell)
			return
		State.BUILDING:
			return  # _collect_jobs finds it unwanted
		State.LOADED:
			_loaded -= 1
			tile_unloading.emit(tile.cell, tile.root if is_instance_valid(tile.root) else null)
	if tile.root == null:
		_gone(tile)
		return
	tile.state = State.DETACHING
	_detaching.append(tile)


func _detach_some(limit_ms: float) -> void:
	while not _detaching.is_empty():
		if not _detach(_detaching[0], limit_ms):
			return
		var tile: Tile = _detaching.pop_front()
		_gone(tile)


func _gone(tile: Tile) -> void:
	_late.erase(tile)
	_dirty = true  # it may have been wanted again meanwhile
	if tile.announced:
		tile.announced = false
		_stats["unloads"] += 1
		tile_unloaded.emit(tile.cell)


## False: out of budget.
func _detach(tile: Tile, limit_ms: float) -> bool:
	var pooling := pool_size > 0 and tile.key != "" and tile.in_tree and _is_whole(tile)
	while not pooling and not tile.parts.is_empty() or pooling and tile.attached > 0:
		var index := tile.attached - 1 if pooling else tile.parts.size() - 1
		var part := tile.parts[index]
		if not _may_step(_free_ms * part.count, limit_ms):
			return false
		var began := Time.get_ticks_usec()
		if pooling:
			part.parent.remove_child(part.node)
			tile.attached = index
		else:
			tile.parts.pop_back()
			# One that the game has freed is gone, and one it has moved elsewhere is no longer the tile's.
			if is_instance_valid(part.node) and (
				index >= tile.attached or is_instance_valid(part.parent) and part.node.get_parent() == part.parent
			):
				_free(part.node)
			tile.attached = mini(tile.attached, index)
		_free_ms = _learned(_free_ms, Time.get_ticks_usec() - began, part.count)
	if not _may_step(_free_ms, limit_ms):
		return false
	if pooling:
		remove_child(tile.root)
		tile.in_tree = false
		_pool.append(tile)
		if _pool.size() > pool_size:
			_detaching.append(_pool.pop_front())
	elif is_instance_valid(tile.root):
		_free(tile.root)
	return true


static func _free(node: Node) -> void:
	if rid_lock != null:
		rid_lock.lock()
	node.free()
	if rid_lock != null:
		rid_lock.unlock()


## Whether a tile is still as it was added, so that it can be pooled.
func _is_whole(tile: Tile) -> bool:
	if not is_instance_valid(tile.root) or tile.root.get_parent() != self:
		return false
	for index in tile.attached:
		var part := tile.parts[index]
		if not is_instance_valid(part.node) or part.node.get_parent() != part.parent:
			return false
	return true


func _notification(what: int) -> void:
	if what != NOTIFICATION_PREDELETE:
		return
	# Tiles in the tree go with this node; what is still outside it would leak.
	for path: String in _loads:
		ResourceLoader.load_threaded_get(path)
	var outside: Array[Tile] = []
	for job in _jobs:
		if job.task >= 0:
			WorkerThreadPool.wait_for_task_completion(job.task)
		outside.append(job.tile)
	outside.append_array(_attaching)
	outside.append_array(_detaching)
	outside.append_array(_pool)
	for tile in outside:
		for index in range(tile.parts.size() - 1, tile.attached - 1, -1):
			if is_instance_valid(tile.parts[index].node):
				tile.parts[index].node.free()
		if not tile.in_tree and is_instance_valid(tile.root):
			tile.root.free()
