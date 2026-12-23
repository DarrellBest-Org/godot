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
## and deduplicating into a queue. Source colliders (`PARSED_GEOMETRY_STATIC_COLLIDERS` plus optional frozen
## `RigidBody3D` fracture chunks) are parsed once per batch on the main thread; each touched tile bakes into a
## fresh staging `NavigationMesh` via `NavigationServer3D.bake_from_source_geometry_data_async` and swaps in
## atomically on completion while untouched tiles keep their existing `NavigationMesh`.
##
## Zero cost when unused or idle: no autoload, `set_process(false)` whenever the dirty queue is empty (even while
## worker threads finish), and no debug overlay nodes allocated until `debug_enabled = true`.

## Emitted on the main thread when a tile finishes rebuilding and swaps its new `NavigationMesh` into place.
signal tile_rebuilt(cell: Vector2i, bake_ms: float)
## Emitted when all queued dirty boxes and in-flight tile bakes complete and the node returns to idle.
signal queue_drained()

const _FractureBody := preload("res://addons/aaa_destruction/fracture_body.gd")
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
var _pending_dirty_boxes: Array[AABB] = []
var _dirty_tile_queue: Array[Vector2i] = []
var _dirty_tile_set: Dictionary[Vector2i, bool] = {}
var _watched_fractures: Array[Node] = []
var _watched_root: Node
var _batch_source_data: NavigationMeshSourceGeometryData3D
var _in_flight_count := 0
var _epoch := 0
var _disposed := false

var _total_dirty_boxes_received := 0
var _total_merged_boxes := 0
var _last_flush_raw_boxes := 0
var _last_flush_merged_boxes := 0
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
	set_process(false)
	set_physics_process(false)
	if debug_enabled:
		_sync_debug_enabled()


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
			continue
		if entry.in_flight_gen > 0 or entry.dirty_gen <= entry.baked_gen:
			continue
		if _start_tile_bake_async(entry):
			launched += 1
		if (Time.get_ticks_usec() - t0) / 1000.0 >= frame_budget_ms:
			break
	_record_main_thread_usec(Time.get_ticks_usec() - t0)
	if _pending_dirty_boxes.is_empty() and _dirty_tile_queue.is_empty():
		set_process(false)


## Initializes the square tile grid covering `world_bounds` in XZ, creating one `NavigationRegion3D` per tile.
func setup_grid(world_bounds: AABB) -> Array[Vector2i]:
	clear_grid()
	var bounds := world_bounds.abs()
	var min_c := world_to_cell(bounds.position)
	var max_c := world_to_cell(Vector3(maxf(bounds.position.x, bounds.end.x - 1e-4), bounds.end.y, maxf(bounds.position.z, bounds.end.z - 1e-4)))
	var created: Array[Vector2i] = []
	for iz in range(min_c.y, max_c.y + 1):
		for ix in range(min_c.x, max_c.x + 1):
			var cell := Vector2i(ix, iz)
			ensure_tile(cell)
			created.append(cell)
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
	if debug_enabled:
		_rebuild_debug_grid()
	return region


## Bakes every tile synchronously (`on_thread = false`, initial setup) or asynchronously (`on_thread = true`).
func bake_all(on_thread: bool = true) -> void:
	if _tiles.is_empty():
		return
	if on_thread:
		for cell: Vector2i in tile_cells():
			_tiles[cell].dirty_gen += 1
			_enqueue_tile(cell)
		_batch_source_data = null
		set_process(true)
		return
	var root := resolve_source_root()
	if root == null or not root.is_inside_tree():
		return
	var src := _capture_source_geometry(root)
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
	var t0 := Time.get_ticks_usec()
	var m := _dirty_margin()
	var ch := _cell_height()
	var box := world_aabb.abs()
	_pending_dirty_boxes.append(AABB(
		Vector3(box.position.x - m, box.position.y - ch, box.position.z - m),
		Vector3(box.size.x + 2.0 * m, box.size.y + 2.0 * ch, box.size.z + 2.0 * m),
	))
	_total_dirty_boxes_received += 1
	set_process(true)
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


## Fixed-point AABB merger: repeatedly merges boxes intersecting within `gap` metres until pairwise disjoint.
static func merge_dirty_boxes(boxes: Array[AABB], gap: float = 0.0) -> Array[AABB]:
	var result: Array[AABB] = []
	var eps := maxf(gap, 1e-4)
	for raw: AABB in boxes:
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
	var step := maxf(tile_size, 0.5)
	return Vector2i(floori((world_pos.x - grid_origin.x) / step), floori((world_pos.z - grid_origin.z) / step))


func tile_aabb(cell: Vector2i) -> AABB:
	var step := maxf(tile_size, 0.5)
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
		"total_tile_rebuilds": _total_tile_rebuilds, "last_bake_ms": _last_bake_ms, "max_bake_ms": _max_bake_ms,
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


func _reset_runtime_state() -> void:
	_epoch += 1
	_disconnect_watched()
	_pending_dirty_boxes.clear()
	_dirty_tile_queue.clear()
	_dirty_tile_set.clear()
	_batch_source_data = null
	_in_flight_count = 0
	set_process(false)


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
		for iz in range(min_c.y, max_c.y + 1):
			for ix in range(min_c.x, max_c.x + 1):
				var cell := Vector2i(ix, iz)
				if not _tiles.has(cell):
					if not auto_create_tiles:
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
	if _batch_source_data == null:
		_batch_source_data = _capture_source_geometry(root)
	_align_region_to_source_root(entry.region)
	var pending_mesh := _make_tile_navmesh(entry.cell, root)
	entry.in_flight_gen = entry.dirty_gen
	_in_flight_count += 1
	var cb := Callable(self, &"_on_tile_baked").bind(
		entry.cell, _epoch, entry.in_flight_gen, pending_mesh, Time.get_ticks_usec()
	)
	NavigationServer3D.bake_from_source_geometry_data_async(pending_mesh, _batch_source_data, cb)
	return true


func _on_tile_baked(cell: Vector2i, epoch: int, baked_gen: int, pending_mesh: NavigationMesh, start_usec: int) -> void:
	var t0 := Time.get_ticks_usec()
	if _disposed or epoch != _epoch or not is_inside_tree():
		return
	_in_flight_count = maxi(_in_flight_count - 1, 0)
	var entry: _TileEntry = _tiles.get(cell)
	if entry == null or not is_instance_valid(entry.region):
		return
	var bake_ms := (Time.get_ticks_usec() - start_usec) / 1000.0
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
	if not _dirty_tile_queue.is_empty() or not _pending_dirty_boxes.is_empty():
		set_process(true)
	_record_main_thread_usec(Time.get_ticks_usec() - t0)
	tile_rebuilt.emit(cell, bake_ms)
	if is_idle():
		_batch_source_data = null
		set_process(false)
		queue_drained.emit()


func _capture_source_geometry(root: Node) -> NavigationMeshSourceGeometryData3D:
	var src := NavigationMeshSourceGeometryData3D.new()
	NavigationServer3D.parse_source_geometry_data(_make_base_navmesh(), src, root)
	if include_frozen_rigid_bodies:
		_append_frozen_fracture_chunks(src)
	return src


func _append_frozen_fracture_chunks(src: NavigationMeshSourceGeometryData3D) -> void:
	_prune_watched_fractures()
	for node: Node in _watched_fractures:
		if not node.is_inside_tree() or not bool(node.get(&"is_broken")) or not node.has_method(&"live_chunks"):
			continue
		var chunks: Variant = node.call(&"live_chunks")
		if not (chunks is Array):
			continue
		for body_v: Variant in (chunks as Array):
			if not (body_v is RigidBody3D):
				continue
			var body := body_v as RigidBody3D
			if is_instance_valid(body) and body.is_inside_tree() and body.freeze:
				var local_box := _chunk_local_aabb(body)
				if local_box.has_volume():
					src.add_faces(_aabb_box_faces(local_box), body.global_transform)


static func _chunk_local_aabb(body: RigidBody3D) -> AABB:
	var hull_v: Variant = body.get_meta(&"aaa_hull", PackedVector3Array())
	if hull_v is PackedVector3Array and not (hull_v as PackedVector3Array).is_empty():
		var hull := hull_v as PackedVector3Array
		var box := AABB(hull[0], Vector3.ZERO)
		for i in range(1, hull.size()):
			box = box.expand(hull[i])
		return box
	for child in body.get_children():
		if child is CollisionShape3D and not (child as CollisionShape3D).disabled and (child as CollisionShape3D).shape is BoxShape3D:
			var sz := ((child as CollisionShape3D).shape as BoxShape3D).size
			return AABB(-sz * 0.5, sz)
	return AABB()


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
	# Voxel-aligned defaults (exact multiples of cell_size/cell_height -> zero Recast precision warnings).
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


func _cell_size() -> float:
	return maxf(template_navmesh.cell_size, 0.01) if template_navmesh != null else 0.25


func _cell_height() -> float:
	return maxf(template_navmesh.cell_height, 0.01) if template_navmesh != null else 0.25


func _dirty_margin() -> float:
	var cs := _cell_size()
	var rad := maxf(template_navmesh.agent_radius, 0.0) if template_navmesh != null else 0.5
	return float(int(ceil(rad / cs)) + 1) * cs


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
		return AABB(grid_origin, Vector3(tile_size, 1.0, tile_size))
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
