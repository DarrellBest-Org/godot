class_name AaaNavTiles
extends Node3D
## Tiled 3D navigation grid over `NavigationRegion3D` that rebuilds only touched tiles off the main thread (G15).
##
## Divides the ground plane into square `tile_size` metre tiles (default 16 m), each backed by its own
## `NavigationRegion3D` with voxel-aligned Recast `border_size` and `filter_baking_aabb` so adjacent tile seams
## connect seamlessly. Automatically listens to `AaaFractureBody.broken` under the source root, and any node can
## call `mark_dirty(world_aabb)` when walls break or debris heaps land.
##
## Dirty boxes submitted within one frame are merged via fixed-point AABB union before mapping to touched tiles
## and deduplicating into a queue. For each dirty tile, source colliders (`StaticBody3D` and optional frozen
## `RigidBody3D` chunks) are queried spatially via `PhysicsDirectSpaceState3D.intersect_shape` over only that
## tile's expanded baking AABB (O(colliders in tile), independent of total world size), baked off-thread into a
## staging `NavigationMesh` via `NavigationServer3D.bake_from_source_geometry_data_async`, and swapped atomically
## on completion while untouched tiles keep their existing `NavigationMesh`.
##
## Zero cost when unused or idle: no autoload, `set_process(false)` whenever idle or waiting for worker slots,
## cached query resources (no per-frame allocation), and no debug nodes allocated until `debug_enabled = true`.

## Emitted on the main thread when a tile finishes rebuilding and swaps its new `NavigationMesh` into place.
signal tile_rebuilt(cell: Vector2i, bake_ms: float)
## Emitted when all queued dirty boxes and in-flight tile bakes complete and the node returns to idle.
signal queue_drained()

const _FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")
const MAX_GRID_TILES := 4096
const MAX_QUERY_RESULTS := 512
const DEBUG_FILL_Y := 0.04
const DEBUG_EDGE_Y := 0.055
const DEBUG_PATH_Y := 0.14
const DEBUG_PATH_HALF_WIDTH := 0.16

## Side length of each square XZ navigation tile in metres.
@export_range(2.0, 128.0, 0.5, "suffix:m") var tile_size := 16.0
## World-space XZ origin of tile `(0, 0)` in metres.
@export var grid_origin := Vector3.ZERO
## Vertical bounds (metres, source-root space) for each tile's `filter_baking_aabb`.
@export var vertical_min := -8.0
@export var vertical_max := 24.0
## Root node whose geometry is parsed for baking (empty defaults to `get_parent()`).
@export var source_root_path: NodePath
## Optional template `NavigationMesh` duplicated for each tile (null uses voxel-aligned zero-warning defaults).
@export var template_navmesh: NavigationMesh
## Maximum concurrent off-thread tile bakes.
@export_range(1, 16) var max_concurrent_bakes := 2
## Soft main-thread frame budget in milliseconds for flushing dirty boxes and launching tile bakes (limit: 0.5 ms).
@export_range(0.05, 16.0, 0.05, "suffix:ms") var frame_budget_ms := 0.35
@export_flags_3d_navigation var navigation_layers := 1
@export var auto_watch_fractures := true
@export var include_frozen_rigid_bodies := true
@export var auto_create_tiles := false
## Top-down debug overlay (tile grid, navmesh fills, rebuilt highlights, and active path). Zero cost when false.
@export var debug_enabled := false:
	set(value):
		if debug_enabled != value:
			debug_enabled = value
			_sync_debug_enabled()


class _TileEntry extends RefCounted:
	var cell: Vector2i
	var region: NavigationRegion3D
	var dirty_gen := 0
	var baked_gen := 0
	var in_flight_gen := 0
	var rebuild_count := 0
	var last_bake_ms := 0.0
	var rebuilt_after_initial := false


var _tiles: Dictionary[Vector2i, _TileEntry] = {}
var _has_grid_bounds := false
var _grid_min_cell := Vector2i.ZERO
var _grid_max_cell := Vector2i.ZERO
var _pending_dirty_boxes: Array[AABB] = []
var _dirty_tile_queue: Array[Vector2i] = []
var _dirty_tile_set: Dictionary[Vector2i, bool] = {}
var _watched_fractures: Array[Node] = []
var _watched_root: Node
var _batch_source_data: NavigationMeshSourceGeometryData3D
var _query_box: BoxShape3D
var _query_params: PhysicsShapeQueryParameters3D
var _hull_cache: Dictionary[int, Array] = {}
var _in_flight_count := 0
var _epoch := 0
var _disposed := false
var _suppress_debug_grid := false
## Last rejection reason set when `setup_grid()` or `_flush_dirty_boxes()` rejects invalid bounds.
var last_error := ""

var _total_dirty_boxes_received := 0
var _total_merged_boxes := 0
var _last_flush_raw_boxes := 0
var _last_flush_merged_boxes := 0
var _last_parsed_bodies := 0
var _total_tile_rebuilds := 0
var _last_bake_ms := 0.0
var _max_bake_ms := 0.0
var _accum_frame_id := -1
var _accum_frame_ms := 0.0
var _last_frame_ms := 0.0
var _max_frame_ms := 0.0

var _debug_root: Node3D
var _debug_grid_mesh: MeshInstance3D
var _debug_path_mesh: MeshInstance3D
var _debug_tile_meshes: Dictionary[Vector2i, MeshInstance3D] = {}
var _debug_mats: Dictionary[StringName, StandardMaterial3D] = {}
var _debug_path_points := PackedVector3Array()
var _debug_path_reachable := true


func _ready() -> void:
	set_physics_process(false)
	_update_process_state()
	if debug_enabled:
		_sync_debug_enabled()


func _enter_tree() -> void:
	if auto_watch_fractures:
		var root := resolve_source_root()
		if root != null:
			watch_subtree(root)
	for entry: _TileEntry in _tiles.values():
		_align_region_to_source_root(entry.region)
	if debug_enabled:
		_sync_debug_enabled()
	_update_process_state()


func _exit_tree() -> void:
	_reset_runtime_state()


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_disposed = true
		_reset_runtime_state()


func _process(_delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	if not _pending_dirty_boxes.is_empty():
		_flush_dirty_boxes()
	var launched := 0
	while not _dirty_tile_queue.is_empty() and _in_flight_count < max_concurrent_bakes:
		if launched > 0 and (Time.get_ticks_usec() - t0) / 1000.0 >= frame_budget_ms:
			break
		var cell: Vector2i = _dirty_tile_queue.pop_front()
		_dirty_tile_set.erase(cell)
		var entry: _TileEntry = _tiles.get(cell)
		if entry == null or not is_instance_valid(entry.region):
			if entry != null:
				_tiles.erase(cell)
				_has_grid_bounds = not _tiles.is_empty()
			continue
		if entry.in_flight_gen > 0 or entry.dirty_gen <= entry.baked_gen:
			continue
		if _start_tile_bake_async(entry):
			launched += 1
		if (Time.get_ticks_usec() - t0) / 1000.0 >= frame_budget_ms:
			break
	_record_main_thread_usec(Time.get_ticks_usec() - t0)
	_update_process_state()


## Initializes the square tile grid covering `world_bounds` in XZ, creating one `NavigationRegion3D` per tile.
func setup_grid(world_bounds: AABB) -> Array[Vector2i]:
	if not _is_valid_aabb(world_bounds):
		last_error = "AaaNavTiles.setup_grid: non-finite world_bounds."
		push_warning(last_error)
		return []
	var bounds := world_bounds.abs()
	var min_c := world_to_cell(bounds.position)
	var max_c := world_to_cell(Vector3(maxf(bounds.position.x, bounds.end.x - 1e-4), bounds.end.y, maxf(bounds.position.z, bounds.end.z - 1e-4)))
	var span_x := max_c.x - min_c.x + 1
	var span_z := max_c.y - min_c.y + 1
	if span_x <= 0 or span_z <= 0 or span_x > MAX_GRID_TILES or span_z > MAX_GRID_TILES or span_x * span_z > MAX_GRID_TILES:
		last_error = "AaaNavTiles.setup_grid: requested tile span %dx%d exceeds MAX_GRID_TILES (%d)." % [span_x, span_z, MAX_GRID_TILES]
		push_warning(last_error)
		return []
	last_error = ""
	clear_grid()
	var created: Array[Vector2i] = []
	_suppress_debug_grid = true
	for iz in range(min_c.y, max_c.y + 1):
		for ix in range(min_c.x, max_c.x + 1):
			var cell := Vector2i(ix, iz)
			ensure_tile(cell)
			created.append(cell)
	_suppress_debug_grid = false
	if auto_watch_fractures:
		var root := resolve_source_root()
		if root != null:
			watch_subtree(root)
	if debug_enabled:
		_rebuild_debug_grid()
	return created


## Removes all tile regions and resets pending queues and generation counters.
func clear_grid() -> void:
	_reset_runtime_state()
	for entry: _TileEntry in _tiles.values():
		if is_instance_valid(entry.region):
			if entry.region.get_parent() == self:
				remove_child(entry.region)
			entry.region.queue_free()
	_tiles.clear()
	_has_grid_bounds = false
	_clear_debug_tiles()


## Returns the `NavigationRegion3D` for `cell`, creating and adding it if absent.
func ensure_tile(cell: Vector2i) -> NavigationRegion3D:
	var existing: _TileEntry = _tiles.get(cell)
	if existing != null and is_instance_valid(existing.region):
		return existing.region
	var region := NavigationRegion3D.new()
	region.name = "Tile_%d_%d" % [cell.x, cell.y]
	region.use_edge_connections = true
	region.navigation_layers = navigation_layers
	add_child(region)
	_align_region_to_source_root(region)
	var entry := _TileEntry.new()
	entry.cell = cell
	entry.region = region
	_tiles[cell] = entry
	_record_cell_in_bounds(cell)
	if debug_enabled and not _suppress_debug_grid:
		_rebuild_debug_grid()
	return region


## Bakes every tile synchronously (`on_thread = false`, initial setup) or asynchronously (`on_thread = true`).
func bake_all(on_thread: bool = true) -> void:
	if _tiles.is_empty():
		return
	if on_thread:
		for cell: Vector2i in tile_cells():
			var entry: _TileEntry = _tiles[cell]
			entry.dirty_gen += 1
			if entry.in_flight_gen == 0:
				_enqueue_tile(cell)
		_batch_source_data = null
		_update_process_state()
		return
	_cancel_pending_bakes()
	var root := resolve_source_root()
	if root == null or not root.is_inside_tree():
		return
	var src := _capture_full_source_geometry(root, _make_base_navmesh())
	for cell: Vector2i in tile_cells():
		var entry: _TileEntry = _tiles[cell]
		if not is_instance_valid(entry.region):
			continue
		_align_region_to_source_root(entry.region)
		var mesh := _make_tile_navmesh(cell, root)
		var t0 := Time.get_ticks_usec()
		NavigationServer3D.bake_from_source_geometry_data(mesh, src)
		var bake_ms := (Time.get_ticks_usec() - t0) / 1000.0
		entry.dirty_gen += 1
		entry.baked_gen = entry.dirty_gen
		entry.in_flight_gen = 0
		entry.rebuild_count += 1
		entry.last_bake_ms = bake_ms
		entry.region.navigation_mesh = mesh
		_total_tile_rebuilds += 1
		_last_bake_ms = bake_ms
		if debug_enabled:
			_rebuild_debug_tile(cell)


## Marks `world_aabb` (metres) dirty; calls in the same frame merge before rebuilding touched tiles off-thread.
func mark_dirty(world_aabb: AABB) -> void:
	if not _is_valid_aabb(world_aabb):
		return
	var t0 := Time.get_ticks_usec()
	var m := _dirty_margin()
	var ch := _cell_height()
	var box := world_aabb.abs()
	_pending_dirty_boxes.append(AABB(
		Vector3(box.position.x - m, box.position.y - ch, box.position.z - m),
		Vector3(box.size.x + 2.0 * m, box.size.y + 2.0 * ch, box.size.z + 2.0 * m),
	))
	_total_dirty_boxes_received += 1
	_update_process_state()
	_record_main_thread_usec(Time.get_ticks_usec() - t0)


## Connects to `broken(point, chunk_count)` on every `AaaFractureBody` under `root` and watches new direct children.
func watch_subtree(root: Node) -> int:
	if root == null:
		return 0
	if _watched_root != root:
		if is_instance_valid(_watched_root) and _watched_root.child_entered_tree.is_connected(_on_source_child_entered):
			_watched_root.child_entered_tree.disconnect(_on_source_child_entered)
		_watched_root = root
		if not root.child_entered_tree.is_connected(_on_source_child_entered):
			root.child_entered_tree.connect(_on_source_child_entered)
	return _scan_fractures_recursive(root)


## Connects to `broken(point, chunk_count)` on a single breakable node.
func watch_fracture_body(body: Node) -> bool:
	if body == null or not is_instance_valid(body) or not body.has_signal(&"broken"):
		return false
	var cb := _on_fracture_broken.bind(body)
	if body.is_connected(&"broken", cb):
		return false
	body.connect(&"broken", cb)
	if not _watched_fractures.has(body):
		_watched_fractures.append(body)
	return true


## Disconnects from a previously watched breakable node.
func unwatch_fracture_body(body: Node) -> void:
	if body == null or not is_instance_valid(body):
		return
	var cb := _on_fracture_broken.bind(body)
	if body.has_signal(&"broken") and body.is_connected(&"broken", cb):
		body.disconnect(&"broken", cb)
	_watched_fractures.erase(body)


## Fixed-point AABB merger: repeatedly merges finite boxes intersecting within `gap` metres until pairwise disjoint.
static func merge_dirty_boxes(boxes: Array[AABB], gap: float = 0.0) -> Array[AABB]:
	var result: Array[AABB] = []
	var eps := maxf(gap, 1e-4)
	for raw: AABB in boxes:
		if not _is_valid_aabb(raw):
			continue
		var merged := raw.abs()
		var changed := true
		while changed:
			changed = false
			var i := result.size() - 1
			while i >= 0:
				if merged.grow(eps).intersects(result[i]):
					merged = merged.merge(result[i])
					result.remove_at(i)
					changed = true
				i -= 1
		result.append(merged)
	return result


func world_to_cell(world_pos: Vector3) -> Vector2i:
	var step := _safe_tile_size()
	return Vector2i(floori((world_pos.x - grid_origin.x) / step), floori((world_pos.z - grid_origin.z) / step))


func tile_aabb(cell: Vector2i) -> AABB:
	var step := _safe_tile_size()
	return AABB(
		Vector3(grid_origin.x + float(cell.x) * step, vertical_min, grid_origin.z + float(cell.y) * step),
		Vector3(step, maxf(vertical_max - vertical_min, 1.0), step),
	)


func tile_region(cell: Vector2i) -> NavigationRegion3D:
	var entry: _TileEntry = _tiles.get(cell)
	return entry.region if entry != null and is_instance_valid(entry.region) else null


func tile_mesh(cell: Vector2i) -> NavigationMesh:
	var region := tile_region(cell)
	return region.navigation_mesh if region != null else null


func tile_rebuild_count(cell: Vector2i) -> int:
	var entry: _TileEntry = _tiles.get(cell)
	return entry.rebuild_count if entry != null else 0


func tile_cells() -> Array[Vector2i]:
	var cells: Array[Vector2i] = []
	for cell: Vector2i in _tiles.keys():
		cells.append(cell)
	cells.sort_custom(func(a: Vector2i, b: Vector2i) -> bool: return a.y < b.y if a.y != b.y else a.x < b.x)
	return cells


func is_idle() -> bool:
	return _pending_dirty_boxes.is_empty() and _dirty_tile_queue.is_empty() and _in_flight_count == 0


func in_flight_count() -> int:
	return _in_flight_count


func watched_fracture_count() -> int:
	_prune_watched_fractures()
	return _watched_fractures.size()


func reset_perf_stats() -> void:
	_last_flush_raw_boxes = 0
	_last_flush_merged_boxes = 0
	_last_parsed_bodies = 0
	_last_bake_ms = 0.0
	_max_bake_ms = 0.0
	_accum_frame_id = -1
	_accum_frame_ms = 0.0
	_last_frame_ms = 0.0
	_max_frame_ms = 0.0


func stats() -> Dictionary:
	return {
		"tiles": _tiles.size(), "pending_boxes": _pending_dirty_boxes.size(),
		"queued_tiles": _dirty_tile_queue.size(), "in_flight": _in_flight_count,
		"total_dirty_boxes": _total_dirty_boxes_received, "total_merged_boxes": _total_merged_boxes,
		"last_flush_raw_boxes": _last_flush_raw_boxes, "last_flush_merged_boxes": _last_flush_merged_boxes,
		"last_parsed_bodies": _last_parsed_bodies, "total_tile_rebuilds": _total_tile_rebuilds,
		"last_bake_ms": _last_bake_ms, "max_bake_ms": _max_bake_ms,
		"last_frame_ms": _last_frame_ms, "max_frame_ms": _max_frame_ms, "processing": is_processing(),
	}


func resolve_source_root() -> Node:
	if not source_root_path.is_empty():
		var found := get_node_or_null(source_root_path)
		if found != null:
			return found
	return get_parent()


## Updates the debug path ribbon (`reachable` switches colour between yellow-green and red).
func set_debug_path(points: PackedVector3Array, reachable: bool = true) -> void:
	_debug_path_points = points.duplicate()
	_debug_path_reachable = reachable
	if debug_enabled:
		_rebuild_debug_path()


func debug_node_count() -> int:
	return _debug_root.get_child_count() if is_instance_valid(_debug_root) else 0


## Creates an orthographic top-down `Camera3D` framing the tile grid for before/after proof captures.
func make_top_view_camera(margin: float = 4.0, height: float = 36.0) -> Camera3D:
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	var bounds := _grid_world_bounds()
	var center := bounds.get_center()
	cam.position = Vector3(center.x, maxf(bounds.end.y, 0.0) + height, center.z)
	cam.rotation_degrees = Vector3(-90.0, 0.0, 0.0)
	cam.size = maxf(bounds.size.x, bounds.size.z) + 2.0 * margin
	cam.near = 0.1
	cam.far = maxf(height * 3.0, 200.0)
	return cam


func _cancel_pending_bakes() -> void:
	_epoch += 1
	_pending_dirty_boxes.clear()
	_dirty_tile_queue.clear()
	_dirty_tile_set.clear()
	_batch_source_data = null
	_hull_cache.clear()
	_in_flight_count = 0
	for entry: _TileEntry in _tiles.values():
		entry.in_flight_gen = 0
	set_process(false)


func _reset_runtime_state() -> void:
	_cancel_pending_bakes()
	_disconnect_watched()


func _update_process_state() -> void:
	var can_flush := not _pending_dirty_boxes.is_empty()
	var can_launch := not _dirty_tile_queue.is_empty() and _in_flight_count < max_concurrent_bakes
	set_process(can_flush or can_launch)


func _record_cell_in_bounds(cell: Vector2i) -> void:
	if not _has_grid_bounds:
		_grid_min_cell = cell
		_grid_max_cell = cell
		_has_grid_bounds = true
	else:
		_grid_min_cell = Vector2i(mini(_grid_min_cell.x, cell.x), mini(_grid_min_cell.y, cell.y))
		_grid_max_cell = Vector2i(maxi(_grid_max_cell.x, cell.x), maxi(_grid_max_cell.y, cell.y))


func _flush_dirty_boxes() -> void:
	var raw_count := _pending_dirty_boxes.size()
	var merged := merge_dirty_boxes(_pending_dirty_boxes, 0.0)
	_pending_dirty_boxes.clear()
	_last_flush_raw_boxes = raw_count
	_last_flush_merged_boxes = merged.size()
	_total_merged_boxes += merged.size()
	_batch_source_data = null
	var touched: Array[Vector2i] = []
	var seen: Dictionary[Vector2i, bool] = {}
	for box: AABB in merged:
		var min_c := world_to_cell(box.position)
		var max_c := world_to_cell(Vector3(maxf(box.position.x, box.end.x - 1e-4), box.end.y, maxf(box.position.z, box.end.z - 1e-4)))
		if not auto_create_tiles:
			if not _has_grid_bounds:
				continue
			min_c = Vector2i(maxi(min_c.x, _grid_min_cell.x), maxi(min_c.y, _grid_min_cell.y))
			max_c = Vector2i(mini(max_c.x, _grid_max_cell.x), mini(max_c.y, _grid_max_cell.y))
			if min_c.x > max_c.x or min_c.y > max_c.y:
				continue
		else:
			var sx := max_c.x - min_c.x + 1
			var sz := max_c.y - min_c.y + 1
			if sx > MAX_GRID_TILES or sz > MAX_GRID_TILES or sx * sz > MAX_GRID_TILES:
				last_error = "AaaNavTiles: dirty box tile span %dx%d exceeds MAX_GRID_TILES." % [sx, sz]
				push_warning(last_error)
				continue
		for iz in range(min_c.y, max_c.y + 1):
			for ix in range(min_c.x, max_c.x + 1):
				var cell := Vector2i(ix, iz)
				if not _tiles.has(cell):
					if not auto_create_tiles or _tiles.size() >= MAX_GRID_TILES:
						continue
					ensure_tile(cell)
				if not seen.has(cell):
					seen[cell] = true
					touched.append(cell)
	touched.sort_custom(func(a: Vector2i, b: Vector2i) -> bool: return a.y < b.y if a.y != b.y else a.x < b.x)
	for cell: Vector2i in touched:
		var entry: _TileEntry = _tiles[cell]
		entry.dirty_gen += 1
		if entry.in_flight_gen == 0:
			_enqueue_tile(cell)


func _enqueue_tile(cell: Vector2i) -> void:
	if _dirty_tile_set.has(cell):
		return
	_dirty_tile_set[cell] = true
	_dirty_tile_queue.append(cell)


func _start_tile_bake_async(entry: _TileEntry) -> bool:
	var root := resolve_source_root()
	if root == null or not root.is_inside_tree():
		return false
	_align_region_to_source_root(entry.region)
	var pending_mesh := _make_tile_navmesh(entry.cell, root)
	var src := _capture_tile_source_geometry(entry.cell, root, pending_mesh)
	entry.in_flight_gen = entry.dirty_gen
	_in_flight_count += 1
	var cb := Callable(self, &"_on_tile_baked").bind(
		entry.cell, _epoch, entry.in_flight_gen, pending_mesh, Time.get_ticks_usec()
	)
	NavigationServer3D.bake_from_source_geometry_data_async(pending_mesh, src, cb)
	return true


func _on_tile_baked(cell: Vector2i, epoch: int, baked_gen: int, pending_mesh: NavigationMesh, start_usec: int) -> void:
	var t0 := Time.get_ticks_usec()
	if _disposed or epoch != _epoch or not is_inside_tree():
		return
	_in_flight_count = maxi(_in_flight_count - 1, 0)
	var entry: _TileEntry = _tiles.get(cell)
	var swapped := false
	var bake_ms := (Time.get_ticks_usec() - start_usec) / 1000.0
	if entry != null and is_instance_valid(entry.region):
		entry.in_flight_gen = 0
		entry.baked_gen = baked_gen
		entry.rebuild_count += 1
		entry.last_bake_ms = bake_ms
		if entry.rebuild_count > 1:
			entry.rebuilt_after_initial = true
		entry.region.navigation_mesh = pending_mesh
		_total_tile_rebuilds += 1
		_last_bake_ms = bake_ms
		_max_bake_ms = maxf(_max_bake_ms, bake_ms)
		if debug_enabled:
			_rebuild_debug_tile(cell)
		if entry.dirty_gen > entry.baked_gen:
			_enqueue_tile(cell)
		swapped = true
	elif entry != null:
		entry.in_flight_gen = 0
		_tiles.erase(cell)
		_has_grid_bounds = not _tiles.is_empty()
	_update_process_state()
	_record_main_thread_usec(Time.get_ticks_usec() - t0)
	if swapped:
		tile_rebuilt.emit(cell, bake_ms)
	if is_idle():
		_batch_source_data = null
		set_process(false)
		queue_drained.emit()


## Captures source collision geometry overlapping only `cell`'s expanded baking AABB via physics broadphase
## (O(colliders touching the tile)). Falls back to full-tree parse only for non-collider modes or query overflow.
func _capture_tile_source_geometry(cell: Vector2i, root: Node, tile_nm: NavigationMesh) -> NavigationMeshSourceGeometryData3D:
	var use_spatial := (
		tile_nm.geometry_parsed_geometry_type == NavigationMesh.PARSED_GEOMETRY_STATIC_COLLIDERS
		and tile_nm.geometry_source_geometry_mode == NavigationMesh.SOURCE_GEOMETRY_ROOT_NODE_CHILDREN
	)
	var world_3d := get_world_3d()
	var space: PhysicsDirectSpaceState3D = world_3d.direct_space_state if use_spatial and world_3d != null else null
	if space != null:
		if _query_box == null:
			_query_box = BoxShape3D.new()
			_query_params = PhysicsShapeQueryParameters3D.new()
			_query_params.collide_with_bodies = true
			_query_params.collide_with_areas = false
		var b := tile_aabb(cell)
		var m := tile_nm.border_size
		var q_box := AABB(Vector3(b.position.x - m, b.position.y, b.position.z - m), Vector3(b.size.x + 2.0 * m, b.size.y, b.size.z + 2.0 * m))
		_query_box.size = q_box.size
		_query_params.shape = _query_box
		_query_params.transform = Transform3D(Basis.IDENTITY, q_box.get_center())
		_query_params.collision_mask = tile_nm.geometry_collision_mask
		var hits := space.intersect_shape(_query_params, MAX_QUERY_RESULTS)
		if hits.size() < MAX_QUERY_RESULTS:
			var src := NavigationMeshSourceGeometryData3D.new()
			var root_inv := (root as Node3D).global_transform.affine_inverse() if root is Node3D and (root as Node3D).is_inside_tree() else Transform3D.IDENTITY
			var seen: Dictionary[int, bool] = {}
			var parsed := 0
			for hit: Dictionary in hits:
				var obj: Object = hit.get("collider")
				if not (obj is CollisionObject3D):
					continue
				var body := obj as CollisionObject3D
				if not is_instance_valid(body) or not body.is_inside_tree():
					continue
				var is_static := body is StaticBody3D
				var is_frozen_rigid := include_frozen_rigid_bodies and body is RigidBody3D and (body as RigidBody3D).freeze
				if not (is_static or is_frozen_rigid):
					continue
				if root != body and not root.is_ancestor_of(body):
					continue
				var bid := body.get_instance_id()
				if seen.has(bid):
					continue
				seen[bid] = true
				_append_collision_object(src, body, root_inv)
				parsed += 1
			_last_parsed_bodies = parsed
			return src
	if _batch_source_data == null:
		_batch_source_data = _capture_full_source_geometry(root, tile_nm)
	return _batch_source_data


func _capture_full_source_geometry(root: Node, parse_cfg: NavigationMesh) -> NavigationMeshSourceGeometryData3D:
	var src := NavigationMeshSourceGeometryData3D.new()
	NavigationServer3D.parse_source_geometry_data(parse_cfg, src, root)
	if include_frozen_rigid_bodies:
		_prune_watched_fractures()
		for node: Node in _watched_fractures:
			if not node.is_inside_tree() or not bool(node.get(&"is_broken")) or not node.has_method(&"live_chunks"):
				continue
			var chunks: Variant = node.call(&"live_chunks")
			if not (chunks is Array):
				continue
			for body_v: Variant in (chunks as Array):
				if body_v is RigidBody3D and is_instance_valid(body_v) and (body_v as RigidBody3D).is_inside_tree() and (body_v as RigidBody3D).freeze:
					_append_collision_object(src, body_v as RigidBody3D, Transform3D.IDENTITY)
	return src


func _append_collision_object(src: NavigationMeshSourceGeometryData3D, body: CollisionObject3D, root_inv: Transform3D) -> void:
	var body_xf := body.global_transform
	for owner_id: int in body.get_shape_owners():
		if body.is_shape_owner_disabled(owner_id):
			continue
		var shape_xf := root_inv * (body_xf * body.shape_owner_get_transform(owner_id))
		for s_idx in body.shape_owner_get_shape_count(owner_id):
			var shape := body.shape_owner_get_shape(owner_id, s_idx)
			if shape != null:
				_append_shape_geometry(src, shape, shape_xf)


func _append_shape_geometry(src: NavigationMeshSourceGeometryData3D, shape: Shape3D, shape_xf: Transform3D) -> void:
	if shape is BoxShape3D:
		var sz := (shape as BoxShape3D).size
		src.add_faces(_aabb_box_faces(AABB(-sz * 0.5, sz)), shape_xf)
	elif shape is ConcavePolygonShape3D:
		var faces := (shape as ConcavePolygonShape3D).get_faces()
		if not faces.is_empty():
			src.add_faces(faces, shape_xf)
	elif shape is ConvexPolygonShape3D:
		var faces := _cached_convex_hull_faces(shape as ConvexPolygonShape3D)
		if not faces.is_empty():
			src.add_faces(faces, shape_xf)
	elif shape is SphereShape3D:
		var sm := SphereMesh.new()
		sm.radius = (shape as SphereShape3D).radius
		sm.height = sm.radius * 2.0
		sm.radial_segments = 12
		sm.rings = 6
		src.add_mesh_array(sm.get_mesh_arrays(), shape_xf)
	elif shape is CapsuleShape3D:
		var cm := CapsuleMesh.new()
		cm.radius = (shape as CapsuleShape3D).radius
		cm.height = (shape as CapsuleShape3D).height
		cm.radial_segments = 12
		cm.rings = 4
		src.add_mesh_array(cm.get_mesh_arrays(), shape_xf)
	elif shape is CylinderShape3D:
		var cy := CylinderMesh.new()
		cy.top_radius = (shape as CylinderShape3D).radius
		cy.bottom_radius = cy.top_radius
		cy.height = (shape as CylinderShape3D).height
		cy.radial_segments = 12
		src.add_mesh_array(cy.get_mesh_arrays(), shape_xf)
	elif shape is HeightMapShape3D:
		var hm := shape as HeightMapShape3D
		var w := hm.map_width
		var d := hm.map_depth
		if w >= 2 and d >= 2:
			var data := hm.map_data
			var start := Vector3(float(w - 1), 0.0, float(d - 1)) * -0.5
			var faces := PackedVector3Array()
			faces.resize((d - 1) * (w - 1) * 6)
			var vi := 0
			for dz in range(d - 1):
				for wx in range(w - 1):
					var p00 := start + Vector3(float(wx), data[w * dz + wx], float(dz))
					var p10 := start + Vector3(float(wx + 1), data[w * dz + wx + 1], float(dz))
					var p01 := start + Vector3(float(wx), data[w * (dz + 1) + wx], float(dz + 1))
					var p11 := start + Vector3(float(wx + 1), data[w * (dz + 1) + wx + 1], float(dz + 1))
					faces[vi] = p00
					faces[vi + 1] = p10
					faces[vi + 2] = p01
					faces[vi + 3] = p10
					faces[vi + 4] = p11
					faces[vi + 5] = p01
					vi += 6
			src.add_faces(faces, shape_xf)


func _cached_convex_hull_faces(shape: ConvexPolygonShape3D) -> PackedVector3Array:
	var pts := shape.points
	var n := pts.size()
	if n < 4:
		return PackedVector3Array()
	var sid := shape.get_instance_id()
	var cached: Variant = _hull_cache.get(sid)
	if cached is Array:
		var arr := cached as Array
		if int(arr[0]) == n and (arr[1] as Vector3) == pts[0] and (arr[2] as Vector3) == pts[n - 1]:
			return arr[3] as PackedVector3Array
	var faces := convex_hull_faces(pts)
	if _hull_cache.size() >= 512:
		_hull_cache.clear()
	_hull_cache[sid] = [n, pts[0], pts[n - 1], faces]
	return faces


## Exact 3D incremental convex hull triangulation from `pts` (Godot CW outward faces for `add_faces`).
## Returns an empty array if `pts` is degenerate (< 4 non-coplanar vertices).
static func convex_hull_faces(pts: PackedVector3Array) -> PackedVector3Array:
	var n_pts := pts.size()
	if n_pts < 4:
		return PackedVector3Array()
	var bounds := AABB(pts[0], Vector3.ZERO)
	for i in range(1, n_pts):
		bounds = bounds.expand(pts[i])
	var scale := maxf(bounds.get_longest_axis_size(), 1e-4)
	var eps := scale * 1e-5

	var i0 := 0
	for i in range(1, n_pts):
		if pts[i].x < pts[i0].x:
			i0 = i
	var i1 := -1
	var best_d2 := eps * eps
	for i in n_pts:
		var d2 := pts[i].distance_squared_to(pts[i0])
		if d2 > best_d2:
			best_d2 = d2
			i1 = i
	if i1 == -1:
		return PackedVector3Array()
	var e01 := pts[i1] - pts[i0]
	var i2 := -1
	var best_area2 := (eps * scale) * (eps * scale)
	for i in n_pts:
		if i == i0 or i == i1:
			continue
		var a2 := (pts[i] - pts[i0]).cross(e01).length_squared()
		if a2 > best_area2:
			best_area2 = a2
			i2 = i
	if i2 == -1:
		return PackedVector3Array()
	var base_n := (pts[i2] - pts[i0]).cross(e01).normalized()
	var i3 := -1
	var best_h := eps
	for i in n_pts:
		if i == i0 or i == i1 or i == i2:
			continue
		var h := absf(base_n.dot(pts[i] - pts[i0]))
		if h > best_h:
			best_h = h
			i3 = i
	if i3 == -1:
		return PackedVector3Array()

	var center := (pts[i0] + pts[i1] + pts[i2] + pts[i3]) * 0.25
	var fa: Array[int] = []
	var fb: Array[int] = []
	var fc: Array[int] = []
	var fn: Array[Vector3] = []
	var fd: Array[float] = []
	var alive: Array[bool] = []
	_add_hull_face(pts, center, i0, i1, i2, fa, fb, fc, fn, fd, alive)
	_add_hull_face(pts, center, i0, i3, i1, fa, fb, fc, fn, fd, alive)
	_add_hull_face(pts, center, i1, i3, i2, fa, fb, fc, fn, fd, alive)
	_add_hull_face(pts, center, i2, i3, i0, fa, fb, fc, fn, fd, alive)

	for idx in n_pts:
		if idx == i0 or idx == i1 or idx == i2 or idx == i3:
			continue
		var p := pts[idx]
		var visible: Array[int] = []
		for f in alive.size():
			if alive[f] and fn[f].dot(p) - fd[f] > eps:
				visible.append(f)
		if visible.is_empty():
			continue
		var horizon: Dictionary[int, int] = {}
		for f: int in visible:
			alive[f] = false
			var a := fa[f]
			var b := fb[f]
			var c := fc[f]
			for edge_i in 3:
				var u := a if edge_i == 0 else (b if edge_i == 1 else c)
				var v := b if edge_i == 0 else (c if edge_i == 1 else a)
				var rev := v * n_pts + u
				if horizon.has(rev):
					horizon.erase(rev)
				else:
					horizon[u * n_pts + v] = 1
		for key: int in horizon.keys():
			@warning_ignore("integer_division")
			var u := key / n_pts
			var v := key % n_pts
			_add_hull_face(pts, center, u, v, idx, fa, fb, fc, fn, fd, alive)

	var out := PackedVector3Array()
	for f in alive.size():
		if alive[f]:
			out.append(pts[fa[f]])
			out.append(pts[fb[f]])
			out.append(pts[fc[f]])
	return out


static func _add_hull_face(
	pts: PackedVector3Array,
	center: Vector3,
	a: int,
	b: int,
	c: int,
	fa: Array[int],
	fb: Array[int],
	fc: Array[int],
	fn: Array[Vector3],
	fd: Array[float],
	alive: Array[bool],
) -> void:
	var n := (pts[c] - pts[a]).cross(pts[b] - pts[a])
	var nlen := n.length()
	if nlen <= 1e-9:
		return
	n /= nlen
	if n.dot(pts[a] - center) < 0.0:
		var tmp := b
		b = c
		c = tmp
		n = -n
	fa.append(a)
	fb.append(b)
	fc.append(c)
	fn.append(n)
	fd.append(n.dot(pts[a]))
	alive.append(true)


static func _aabb_box_faces(box: AABB) -> PackedVector3Array:
	var a := box.position
	var b := box.end
	var c000 := Vector3(a.x, a.y, a.z)
	var c100 := Vector3(b.x, a.y, a.z)
	var c010 := Vector3(a.x, b.y, a.z)
	var c110 := Vector3(b.x, b.y, a.z)
	var c001 := Vector3(a.x, a.y, b.z)
	var c101 := Vector3(b.x, a.y, b.z)
	var c011 := Vector3(a.x, b.y, b.z)
	var c111 := Vector3(b.x, b.y, b.z)
	return PackedVector3Array([
		c010, c110, c111, c010, c111, c011, c001, c101, c100, c001, c100, c000,
		c110, c100, c101, c110, c101, c111, c011, c001, c000, c011, c000, c010,
		c011, c111, c101, c011, c101, c001, c110, c010, c000, c110, c000, c100,
	])


func _make_base_navmesh() -> NavigationMesh:
	if template_navmesh != null:
		var dup := template_navmesh.duplicate(false) as NavigationMesh
		dup.clear()
		return dup
	var nm := NavigationMesh.new()
	nm.sample_partition_type = NavigationMesh.SAMPLE_PARTITION_MONOTONE
	nm.geometry_parsed_geometry_type = NavigationMesh.PARSED_GEOMETRY_STATIC_COLLIDERS
	nm.geometry_source_geometry_mode = NavigationMesh.SOURCE_GEOMETRY_ROOT_NODE_CHILDREN
	nm.cell_size = 0.25
	nm.cell_height = 0.25
	nm.agent_radius = 0.5
	nm.agent_height = 1.75
	nm.agent_max_climb = 0.25
	nm.agent_max_slope = 45.0
	nm.region_min_size = 2.0
	nm.region_merge_size = 20.0
	nm.edge_max_length = 0.0
	nm.edge_max_error = 1.3
	nm.vertices_per_polygon = 6.0
	nm.detail_sample_distance = 6.0
	nm.detail_sample_max_error = 1.0
	nm.filter_low_hanging_obstacles = true
	nm.filter_ledge_spans = true
	nm.filter_walkable_low_height_spans = true
	return nm


func _make_tile_navmesh(cell: Vector2i, root: Node) -> NavigationMesh:
	var nm := _make_base_navmesh()
	var cs := maxf(nm.cell_size, 0.01)
	var border_m := float(int(ceil(nm.agent_radius / cs)) + 2) * cs
	nm.border_size = border_m
	var local_box := tile_aabb(cell)
	if root is Node3D and (root as Node3D).is_inside_tree():
		local_box = _transform_aabb((root as Node3D).global_transform.affine_inverse(), local_box)
	nm.filter_baking_aabb = AABB(
		Vector3(local_box.position.x - border_m, local_box.position.y, local_box.position.z - border_m),
		Vector3(local_box.size.x + 2.0 * border_m, local_box.size.y, local_box.size.z + 2.0 * border_m),
	)
	nm.filter_baking_aabb_offset = Vector3.ZERO
	return nm


func _align_region_to_source_root(region: NavigationRegion3D) -> void:
	if not is_instance_valid(region) or not region.is_inside_tree():
		return
	var root := resolve_source_root()
	region.global_transform = (root as Node3D).global_transform if root is Node3D and (root as Node3D).is_inside_tree() else Transform3D.IDENTITY


func _safe_tile_size() -> float:
	return maxf(tile_size, 0.5) if is_finite(tile_size) else 16.0


func _cell_size() -> float:
	return maxf(template_navmesh.cell_size, 0.01) if template_navmesh != null else 0.25


func _cell_height() -> float:
	return maxf(template_navmesh.cell_height, 0.01) if template_navmesh != null else 0.25


func _dirty_margin() -> float:
	var cs := _cell_size()
	var rad := maxf(template_navmesh.agent_radius, 0.0) if template_navmesh != null else 0.5
	return float(int(ceil(rad / cs)) + 1) * cs


static func _is_valid_aabb(box: AABB) -> bool:
	return box.position.is_finite() and box.size.is_finite()


func _scan_fractures_recursive(node: Node) -> int:
	var count := int(is_instance_of(node, _FractureBody) and watch_fracture_body(node))
	for child in node.get_children():
		count += _scan_fractures_recursive(child)
	return count


func _on_source_child_entered(node: Node) -> void:
	if auto_watch_fractures and is_instance_of(node, _FractureBody):
		watch_fracture_body(node)


func _on_fracture_broken(point: Vector3, _chunk_count: int, body: Node) -> void:
	if not _disposed and is_inside_tree():
		mark_dirty(_fracture_world_aabb(body, point))


static func _fracture_world_aabb(body: Node, fallback_point: Vector3) -> AABB:
	if body is Node3D and is_instance_valid(body) and (body as Node3D).is_inside_tree():
		var sz_v: Variant = body.get(&"size")
		if sz_v is Vector3:
			var sz := sz_v as Vector3
			return _transform_aabb((body as Node3D).global_transform, AABB(-sz * 0.5, sz)).expand(fallback_point)
	return AABB(fallback_point - Vector3.ONE, Vector3.ONE * 2.0)


static func _transform_aabb(xf: Transform3D, box: AABB) -> AABB:
	var a := box.position
	var b := box.end
	var out := AABB(xf * a, Vector3.ZERO)
	for corner: Vector3 in [
		Vector3(b.x, a.y, a.z), Vector3(a.x, b.y, a.z), Vector3(b.x, b.y, a.z),
		Vector3(a.x, a.y, b.z), Vector3(b.x, a.y, b.z), Vector3(a.x, b.y, b.z), b,
	]:
		out = out.expand(xf * corner)
	return out


func _prune_watched_fractures() -> void:
	var kept: Array[Node] = []
	for node: Node in _watched_fractures:
		if is_instance_valid(node):
			kept.append(node)
	_watched_fractures = kept


func _disconnect_watched() -> void:
	if is_instance_valid(_watched_root) and _watched_root.child_entered_tree.is_connected(_on_source_child_entered):
		_watched_root.child_entered_tree.disconnect(_on_source_child_entered)
	_watched_root = null
	for node: Node in _watched_fractures:
		if is_instance_valid(node) and node.has_signal(&"broken"):
			var cb := _on_fracture_broken.bind(node)
			if node.is_connected(&"broken", cb):
				node.disconnect(&"broken", cb)
	_watched_fractures.clear()


func _record_main_thread_usec(elapsed_usec: int) -> void:
	var ms := float(elapsed_usec) / 1000.0
	var fid := Engine.get_process_frames()
	_accum_frame_ms = ms if fid != _accum_frame_id else _accum_frame_ms + ms
	_accum_frame_id = fid
	_last_frame_ms = _accum_frame_ms
	_max_frame_ms = maxf(_max_frame_ms, _accum_frame_ms)


func _grid_world_bounds() -> AABB:
	var cells := tile_cells()
	if cells.is_empty():
		var step := _safe_tile_size()
		return AABB(grid_origin, Vector3(step, 1.0, step))
	var out := tile_aabb(cells[0])
	for i in range(1, cells.size()):
		out = out.merge(tile_aabb(cells[i]))
	return out


# -- Internal debug overlay (lazy allocation only when `debug_enabled = true`; internal child ignored by parsers) --

func _sync_debug_enabled() -> void:
	if not debug_enabled:
		if is_instance_valid(_debug_root):
			if _debug_root.get_parent() == self:
				remove_child(_debug_root)
			_debug_root.queue_free()
		_debug_root = null
		_debug_grid_mesh = null
		_debug_path_mesh = null
		_debug_tile_meshes.clear()
		return
	if not is_inside_tree():
		return
	if not is_instance_valid(_debug_root):
		_init_debug_materials()
		_debug_root = Node3D.new()
		_debug_root.name = "NavDebugOverlay"
		add_child(_debug_root, false, Node.INTERNAL_MODE_FRONT)
		_debug_grid_mesh = _make_debug_mesh_node("TileGrid")
		_debug_path_mesh = _make_debug_mesh_node("DebugPath")
	_rebuild_debug_grid()
	for cell: Vector2i in tile_cells():
		_rebuild_debug_tile(cell)
	_rebuild_debug_path()


func _make_debug_mesh_node(node_name: String) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.name = node_name
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_debug_root.add_child(mi)
	return mi


func _init_debug_materials() -> void:
	if not _debug_mats.is_empty():
		return
	_debug_mats[&"base"] = _make_debug_mat(Color(0.14, 0.68, 0.85, 0.42), true)
	_debug_mats[&"rebuilt"] = _make_debug_mat(Color(0.24, 0.88, 0.42, 0.52), true)
	_debug_mats[&"edge"] = _make_debug_mat(Color(0.05, 0.25, 0.35, 0.85), true)
	_debug_mats[&"grid"] = _make_debug_mat(Color(0.85, 0.85, 0.85, 0.55), true)
	_debug_mats[&"path_ok"] = _make_debug_mat(Color(0.98, 0.88, 0.16, 1.0), false)
	_debug_mats[&"path_blocked"] = _make_debug_mat(Color(0.95, 0.22, 0.20, 1.0), false)


static func _make_debug_mat(col: Color, alpha: bool) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mat.albedo_color = col
	if alpha:
		mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	return mat


static func _append_debug_surface(mesh: ArrayMesh, prim: Mesh.PrimitiveType, verts: PackedVector3Array, mat: Material) -> void:
	if verts.is_empty():
		return
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	mesh.add_surface_from_arrays(prim, arrays)
	mesh.surface_set_material(mesh.get_surface_count() - 1, mat)


func _clear_debug_tiles() -> void:
	for mi: MeshInstance3D in _debug_tile_meshes.values():
		if is_instance_valid(mi):
			mi.queue_free()
	_debug_tile_meshes.clear()
	if is_instance_valid(_debug_grid_mesh):
		_debug_grid_mesh.mesh = null


func _rebuild_debug_grid() -> void:
	if not is_instance_valid(_debug_grid_mesh):
		return
	var verts := PackedVector3Array()
	for cell: Vector2i in tile_cells():
		var b := tile_aabb(cell)
		var c0 := Vector3(b.position.x, DEBUG_FILL_Y, b.position.z)
		var c1 := Vector3(b.end.x, DEBUG_FILL_Y, b.position.z)
		var c2 := Vector3(b.end.x, DEBUG_FILL_Y, b.end.z)
		var c3 := Vector3(b.position.x, DEBUG_FILL_Y, b.end.z)
		verts.append_array(PackedVector3Array([c0, c1, c1, c2, c2, c3, c3, c0]))
	var mesh := ArrayMesh.new()
	_append_debug_surface(mesh, Mesh.PRIMITIVE_LINES, verts, _debug_mats[&"grid"])
	if _debug_grid_mesh.is_inside_tree():
		_debug_grid_mesh.global_transform = Transform3D.IDENTITY
	_debug_grid_mesh.mesh = mesh if mesh.get_surface_count() > 0 else null


func _rebuild_debug_tile(cell: Vector2i) -> void:
	if not is_instance_valid(_debug_root):
		return
	var entry: _TileEntry = _tiles.get(cell)
	if entry == null or not is_instance_valid(entry.region):
		return
	var mi: MeshInstance3D = _debug_tile_meshes.get(cell)
	if mi == null or not is_instance_valid(mi):
		mi = _make_debug_mesh_node("DebugTile_%d_%d" % [cell.x, cell.y])
		_debug_tile_meshes[cell] = mi
	if mi.is_inside_tree() and entry.region.is_inside_tree():
		mi.global_transform = entry.region.global_transform
	var nm := entry.region.navigation_mesh
	if nm == null or nm.get_polygon_count() == 0:
		mi.mesh = null
		return
	var src_verts := nm.get_vertices()
	var tris := PackedVector3Array()
	var edges := PackedVector3Array()
	var lf := Vector3(0.0, DEBUG_FILL_Y, 0.0)
	var le := Vector3(0.0, DEBUG_EDGE_Y, 0.0)
	for p_idx in nm.get_polygon_count():
		var poly := nm.get_polygon(p_idx)
		var n := poly.size()
		if n < 3:
			continue
		var v0 := src_verts[poly[0]] + lf
		for k in range(1, n - 1):
			tris.append(v0)
			tris.append(src_verts[poly[k]] + lf)
			tris.append(src_verts[poly[k + 1]] + lf)
		for k in n:
			edges.append(src_verts[poly[k]] + le)
			edges.append(src_verts[poly[(k + 1) % n]] + le)
	var mesh := ArrayMesh.new()
	_append_debug_surface(mesh, Mesh.PRIMITIVE_TRIANGLES, tris, _debug_mats[&"rebuilt" if entry.rebuilt_after_initial else &"base"])
	_append_debug_surface(mesh, Mesh.PRIMITIVE_LINES, edges, _debug_mats[&"edge"])
	mi.mesh = mesh


func _rebuild_debug_path() -> void:
	if not is_instance_valid(_debug_path_mesh):
		return
	var verts := PackedVector3Array()
	var lift := Vector3(0.0, DEBUG_PATH_Y, 0.0)
	for i in range(_debug_path_points.size() - 1):
		var a := _debug_path_points[i] + lift
		var b := _debug_path_points[i + 1] + lift
		var dir := Vector3(b.x - a.x, 0.0, b.z - a.z)
		if dir.length_squared() < 1e-6:
			continue
		var side := Vector3(-dir.z, 0.0, dir.x).normalized() * DEBUG_PATH_HALF_WIDTH
		verts.append_array(PackedVector3Array([a - side, b - side, b + side, a - side, b + side, a + side]))
	var mesh := ArrayMesh.new()
	_append_debug_surface(mesh, Mesh.PRIMITIVE_TRIANGLES, verts, _debug_mats[&"path_ok" if _debug_path_reachable else &"path_blocked"])
	if _debug_path_mesh.is_inside_tree():
		_debug_path_mesh.global_transform = Transform3D.IDENTITY
	_debug_path_mesh.mesh = mesh if mesh.get_surface_count() > 0 else null
