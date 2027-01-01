@tool
class_name AaaTerrain
extends Node3D
## Height-field terrain rendered by a geometry clipmap with async distance-based tile streaming, localized
## `HeightMapShape3D` collision, holes, up to 8 height-blended material layers with triplanar cliff projection,
## 16-bit PNG / EXR height import, and rectangle-scoped undoable editing.
##
## Efficiency & budgets:
## - No autoload; zero per-frame work and zero allocations when `auto_follow_camera` is false or when the camera and
##   tracked bodies are still and streaming is settled.
## - One shared `patch_cells x patch_cells` grid mesh, an instance a patch with its own height bounds: the engine leaves out
##   what the camera or a light cannot see and draws the rest together (at most 80,000 triangles for 8 levels covering
##   4 x 4 km from any corner).
## - Between two looks at which tiles to load the camera moves a sixteenth of a tile; until then a frame only sets where it is.
## - Fixed-size `Texture2DArray` slot pool (`max_gpu_slots` layers, ~29 MB at 112 slots of `129 x 129`) plus a pooled
##   tile cache and `WorkerThreadPool` off-thread tile population so steady-state driving stays well under 25 ms/frame.
## - Tile streaming obeys `tile_budget_per_frame` loads/unloads per step with `unload_radius > load_radius` hysteresis
##   and farthest-tile eviction when GPU slots are saturated.
## - Collision `HeightMapShape3D` tiles exist only within `collision_radius` metres of registered `collision_bodies`.

enum StampMode { ADD, REPLACE, MAX }

const SHADER := preload("res://addons/aaa_terrain/shaders/terrain.gdshader")
const Clipmap := preload("res://addons/aaa_terrain/terrain_clipmap.gd")
const Tile := preload("res://addons/aaa_terrain/terrain_tile.gd")

const MAX_LAYERS := 8
const DEFAULT_LAYER_TEX_SIZE := 64
const MAX_IN_FLIGHT_TASKS := 4
const _IDLE_RESULT := {"idle": true, "loads": 0, "unloads": 0, "clipmap_updated": false}

## Number of tiles along X and Z (`32 x 32` tiles of `128 m` = `4096 x 4096 m`).
@export var grid_size := Vector2i(32, 32):
	set(value):
		var v := value.max(Vector2i.ONE)
		if v != grid_size:
			grid_size = v
			_invalidate_config()
## Grid cells per tile side (`tile_cells + 1` vertices per side with duplicated borders).
@export var tile_cells := 128:
	set(value):
		var v := maxi(value, 4)
		if v != tile_cells:
			tile_cells = v
			_invalidate_config()
## World metres per finest grid cell.
@export_range(0.1, 16.0, 0.1, "suffix:m") var cell_size := 1.0:
	set(value):
		var v := maxf(value, 0.01)
		if v != cell_size:
			cell_size = v
			_invalidate_config()
## Quads per side of the single shared clipmap patch mesh (must be even).
@export var patch_cells := 8:
	set(value):
		var v := maxi(2, (value / 2) * 2)
		if v != patch_cells:
			patch_cells = v
			_invalidate_config()
## Cells per side of the map of the whole terrain that is drawn where no tile is loaded. Its spacing is exact ground when it is a
## whole number of `cell_size` steps (4000 m of 1 m cells with 800: a sample every 5 m).
@export_range(16, 2048) var overview_cells := 128:
	set(value):
		var v := clampi(value, 16, 2048)
		if v != overview_cells:
			overview_cells = v
			_invalidate_config()
## A game's own ground in place of `terrain.gdshader`: its shader includes `terrain_ground.gdshaderinc`, which says how. The
## material layers' weights are then not kept, which halves the terrain's memory.
@export var ground_material: ShaderMaterial:
	set(value):
		if value != ground_material:
			ground_material = value
			_invalidate_config()
## Which way each square cell is cut into two triangles: from its north-west to its south-east corner, or (true) the other way. On
## steep ground the two lie decimetres apart, so choose what the game's own height query or collision does.
@export var other_diagonal := false:
	set(value):
		if value != other_diagonal:
			other_diagonal = value
			_invalidate_config()
## For terrains side by side: the point the clipmap's rings snap to, from this terrain's west-north corner. Terrains that name the
## same world point have the same vertices along the edge they share.
@export var lattice_offset := Vector2.ZERO:
	set(value):
		if value != lattice_offset:
			lattice_offset = value
			_invalidate_config()
## How far the terrain's edge hangs down, in metres, to close the gap to a neighbour drawn with other vertices. 0: not at all.
@export_range(0.0, 50.0, 0.5, "suffix:m") var skirt_depth := 0.0:
	set(value):
		if value != skirt_depth:
			skirt_depth = value
			_invalidate_config()
## How far from the camera the rings must reach, for a camera that also stands outside the terrain. 0: the terrain's own size.
@export_range(0.0, 65536.0, 16.0, "suffix:m") var reach := 0.0:
	set(value):
		if value != reach:
			reach = value
			_invalidate_config()
@export var cast_shadow := true:
	set(value):
		if value != cast_shadow:
			cast_shadow = value
			_invalidate_config()
@export_flags_3d_render var render_layers := 1:
	set(value):
		if value != render_layers:
			render_layers = value
			_invalidate_config()
## Terrain-local XZ coordinate of the west-north corner `(0, 0)` in metres.
@export var terrain_origin := Vector2.ZERO:
	set(value):
		if value != terrain_origin:
			terrain_origin = value
			_invalidate_config()
## Tile streaming load radius from the camera in metres.
@export_range(64.0, 4096.0, 16.0, "suffix:m") var load_radius := 450.0
## Tile streaming unload radius from the camera in metres (keep > `load_radius` for hysteresis).
@export_range(96.0, 4608.0, 16.0, "suffix:m") var unload_radius := 580.0
## Maximum tiles loaded and maximum tiles unloaded in a single frame.
@export_range(1, 16) var tile_budget_per_frame := 2
## Layers in the GPU `Texture2DArray` pool (bounds VRAM independently of terrain size).
@export_range(4, 255) var max_gpu_slots := 112:
	set(value):
		var v := clampi(value, 4, 255)
		if v != max_gpu_slots:
			max_gpu_slots = v
			_invalidate_config()
## Distance in metres around each tracked collision body where `HeightMapShape3D` tiles stay active.
@export_range(16.0, 512.0, 8.0, "suffix:m") var collision_radius := 128.0
## Maximum collision `HeightMapShape3D` tiles built per frame during `step()`.
@export_range(1, 8) var collision_budget_per_frame := 1
## Populate tiles off the main thread on `WorkerThreadPool` to avoid streaming hitches.
@export var async_tile_loads := true
## When true, `_process` follows the active viewport camera automatically; disable to drive via `step()`.
@export var auto_follow_camera := true:
	set(value):
		auto_follow_camera = value
		if is_inside_tree():
			set_process(value)

var _default_albedo_array: Texture2DArray
var _default_detail_array: Texture2DArray
var _scratch_w := PackedFloat32Array([0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0])
var _scratch_vals := PackedInt32Array([0, 0, 0, 0, 0, 0, 0, 0])

var _clipmap := Clipmap.new()
var _patch_mesh: ArrayMesh
var _placed_at := Vector3(NAN, NAN, NAN)
var _overview_task := -1   # working out the overview while the game runs (import_heights)
var _overview_done: Dictionary = {}
var _material: ShaderMaterial
var _levels := 8
var _initialized := false

var _page_image: Image
var _page_texture: ImageTexture
var _any_holes := false   # so far: ground without any is not looked at for them
var _pool_layers := 0
var _pool_task := -1
var _pool_made: Array = []
var _height_array: Texture2DArray
var _normal_hole_array: Texture2DArray
var _weight_a_array: Texture2DArray
var _weight_b_array: Texture2DArray
var _overview_height_img: Image
var _overview_normal_img: Image
var _overview_wa_img: Image
var _overview_wb_img: Image
var _overview_height_tex: ImageTexture
var _overview_normal_tex: ImageTexture
var _overview_wa_tex: ImageTexture
var _overview_wb_tex: ImageTexture
var _scratch_height_img: Image
var _scratch_normal_img: Image
var _scratch_wa_img: Image
var _scratch_wb_img: Image

var _free_slots := PackedInt32Array()
var _free_slot_top := 0
var _loaded_tiles: Dictionary = {}  # Vector2i -> Tile (resident in GPU pool)
var _edited_tiles: Dictionary = {}  # Vector2i -> Tile (dirty backing store)
var _tile_pool: Array[Tile] = []
var _pending_tasks: Dictionary = {}  # Vector2i -> {"task_id": int, "tile": Tile}

var _height_fn: Callable
var _layer_fn: Callable
var _imported_heights := PackedFloat32Array()
var _imported_w := 0
var _imported_h := 0
## Most recent non-OK error message from `import_height_image()` (empty when the last call succeeded).
var last_error := ""

var _collision_bodies: Array[Node3D] = []
var _collision_root: Node3D
var _collision_nodes: Dictionary = {}  # Vector2i -> StaticBody3D
var _pending_col_tasks: Dictionary = {}  # Vector2i -> {"task_id": int, "box": Dictionary, "done": bool}
var _last_body_cells := PackedInt32Array()
var _collision_settled := true

var _last_cam_xz := Vector2(NAN, NAN)
var _streamed_at := Vector2(NAN, NAN)   # where the camera was when the tiles were last looked at
var _streamed_time := 0.0
var _stream_settled := false
var _scratch_unload: Array[Vector2i] = []
# Preserve the full-precision distances and swap/pop order during budgeted teleport evictions.
var _scratch_unload_dists := PackedFloat64Array()
# Exact per-camera farthest residency result, invalidated whenever membership changes.
var _stream_far_valid := false
var _stream_far_cam := Vector2.ZERO
var _stream_far_result := Vector3(0.0, -1.0, 0.0)
var _scratch_done: Array[Vector2i] = []
var _scratch_best_coords: Array[Vector2i] = []
var _scratch_best_scores := PackedFloat64Array()
var _scratch_col_keep: Dictionary = {}
var _scratch_col_drop: Array[Vector2i] = []
var _scratch_col_missing: Array[Vector2i] = []
var _scratch_col_dists := PackedFloat64Array()
var _last_step_loads := 0
var _last_step_unloads := 0
var _last_step_clipmap := false
var _total_loads := 0
var _total_unloads := 0
var _peak_loaded := 0
var _peak_loads_in_frame := 0
var _peak_unloads_in_frame := 0


func _ready() -> void:
	ensure_initialized()
	set_process(auto_follow_camera)


func _exit_tree() -> void:
	_wait_all_pending_tasks()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_ENTER_WORLD:
			_clipmap.set_scenario(get_world_3d().scenario)
		NOTIFICATION_EXIT_WORLD:
			_clipmap.set_scenario(RID())
		NOTIFICATION_VISIBILITY_CHANGED:
			_clipmap.set_shown(is_visible_in_tree())
		NOTIFICATION_PREDELETE:
			if _clipmap != null:
				_clipmap.free_instances()


func _process(delta: float) -> void:
	if not auto_follow_camera:
		return
	var viewport := get_viewport()
	if viewport == null:
		return
	var cam := viewport.get_camera_3d()
	if cam == null:
		return
	_step_internal(cam.global_position, delta)


## World width and depth of the entire height field in metres.
func terrain_size_m() -> Vector2:
	return Vector2(float(grid_size.x * tile_cells) * cell_size, float(grid_size.y * tile_cells) * cell_size)


## Width of one tile in metres.
func tile_world_size() -> float:
	return float(tile_cells) * cell_size


## Sets a procedural height generator `height_fn(x_m, z_m) -> float` and optional material layer generator
## `layer_fn(x_m, z_m, height_m, slope_ny) -> PackedFloat32Array` (8 weights), then rebuilds the coarse overview.
func set_generator(height_fn: Callable, layer_fn: Callable = Callable()) -> void:
	_wait_all_pending_tasks()
	_height_fn = height_fn
	_layer_fn = layer_fn
	_imported_heights = PackedFloat32Array()
	_imported_w = 0
	_imported_h = 0
	reset_tiles()
	ensure_initialized()
	rebuild_overview()


## Imports a 16-bit PNG, EXR, or Godot `Image` height field with vertical `height_scale` (metres) and `height_offset`
## (metres). Resizes `grid_size` to cover the image at `cell_size_m` metres per sample.
func import_height_image(
	source: Variant,
	height_scale: float = 100.0,
	height_offset: float = 0.0,
	cell_size_m: float = 1.0,
) -> Error:
	var decoded := Tile.decode_height_image(source, height_scale, height_offset)
	if not bool(decoded.get("ok", false)):
		last_error = String(decoded.get("error", "unknown error"))
		return ERR_CANT_OPEN
	last_error = ""
	import_heights(decoded["heights"] as PackedFloat32Array, int(decoded["width"]), int(decoded["height"]), cell_size_m)
	return OK


## Takes heights in metres, row by row from the west-north corner. With `wait` false the map of the whole terrain is worked out on
## a worker thread, and the ground shows once it is there (`is_ready()`): for a game that loads terrain while it runs. Call it before
## the terrain enters the tree then, or it is first set up without heights.
func import_heights(heights: PackedFloat32Array, width: int, depth: int, cell_size_m: float = 1.0, wait: bool = true) -> void:
	_wait_all_pending_tasks()
	_imported_w = width
	_imported_h = depth
	_imported_heights = heights
	_height_fn = Callable()
	cell_size = maxf(cell_size_m, 0.01)
	grid_size = Vector2i(
		maxi(1, ceili(float(maxi(_imported_w - 1, 1)) / float(tile_cells))),
		maxi(1, ceili(float(maxi(_imported_h - 1, 1)) / float(tile_cells))),
	)
	reset_tiles()
	_initialized = false
	_set_up(wait)


## Whether the ground is drawn: false only while `import_heights` works without waiting.
func is_ready() -> bool:
	return _initialized and _overview_task < 0


## Registers a body near which `HeightMapShape3D` collision tiles will be maintained.
func add_collision_body(body: Node3D) -> void:
	_prune_collision_bodies()
	if body != null and is_instance_valid(body) and not _collision_bodies.has(body):
		_collision_bodies.append(body)
		_last_body_cells.clear()
		_collision_settled = false


## Unregisters a collision body; unused collision tiles drop on the next `step()` (or immediately via `update_collision()`).
func remove_collision_body(body: Node3D) -> void:
	_prune_collision_bodies()
	var idx := _collision_bodies.find(body)
	if idx >= 0:
		_collision_bodies.remove_at(idx)
		_last_body_cells.clear()
		if _collision_bodies.is_empty():
			_clear_all_collision()


## Initializes clipmap mesh, GPU texture arrays, page table, and overview maps. Safe to call repeatedly.
func ensure_initialized() -> void:
	_set_up(true)


func _set_up(wait: bool) -> void:
	if _initialized:
		return
	patch_cells = maxi(2, (patch_cells / 2) * 2)
	var size_m := terrain_size_m()
	var extent := maxf(maxf(size_m.x, size_m.y), reach)
	_levels = Clipmap.required_levels(extent, cell_size, patch_cells)
	_clipmap.configure(_levels, patch_cells, cell_size)

	if _collision_root == null:
		_collision_root = Node3D.new()
		_collision_root.name = "CollisionTiles"
		add_child(_collision_root)

	_allocate_gpu_pool()
	_setup_material()
	_patch_mesh = Clipmap.build_patch_mesh(patch_cells, other_diagonal)
	_clipmap.create_instances(
		_patch_mesh.get_rid(), _material.get_rid(), get_world_3d().scenario if is_inside_tree() else RID(), render_layers, cast_shadow,
	)
	_initialized = true
	if wait:
		rebuild_overview()
	else:
		var job := _overview_job()
		_overview_done = {}
		var done := _overview_done
		_overview_task = WorkerThreadPool.add_task(func() -> void:
			for k in int(job["strips"]):
				_overview_heights(job, k)
			_overview_join(job)
			for k in int(job["strips"]):
				_overview_maps(job, k)
			done["bounds"] = Clipmap.measure_bounds(job["heights"], int(job["n"]) - 1)
			done["textures"] = _overview_textures(job)
			done["job"] = job
		)


## Drops all resident GPU tiles, pending async tasks, dirty tile edits, and collision bodies cleanly.
func reset_tiles() -> void:
	_wait_all_pending_tasks()
	for coord: Vector2i in _loaded_tiles.keys():
		var tile: Tile = _loaded_tiles[coord]
		if tile.gpu_slot > 0 and _free_slots.size() > 0:
			_push_free_slot(tile.gpu_slot)
			tile.gpu_slot = 0
		if not tile.dirty:
			_tile_pool.append(tile)
	_loaded_tiles.clear()
	_stream_far_valid = false
	_edited_tiles.clear()
	_any_holes = false
	if _material != null:
		_material.set_shader_parameter(&"any_holes", false)
	_clear_all_collision()
	_last_body_cells.clear()
	if _page_image != null and _page_texture != null:
		_page_image.fill(Color(0.0, 0.0, 0.0, 1.0))
		_page_texture.update(_page_image)
	_last_cam_xz = Vector2(NAN, NAN)
	_streamed_at = Vector2(NAN, NAN)
	_stream_settled = false
	_collision_settled = _collision_bodies.is_empty()
	_total_loads = 0
	_total_unloads = 0
	_peak_loaded = 0
	_peak_loads_in_frame = 0
	_peak_unloads_in_frame = 0


## Advances clipmap snapping, budgeted tile streaming, and localized collision for one frame.
## Returns a shared constant dictionary (zero allocation) when idle.
func step(camera_world: Vector3, dt: float = 0.0) -> Dictionary:
	if not _step_internal(camera_world, dt):
		return _IDLE_RESULT
	return {
		"idle": false,
		"loads": _last_step_loads,
		"unloads": _last_step_unloads,
		"clipmap_updated": _last_step_clipmap,
	}


## Synchronously drains streaming around `camera_world` until all reachable tiles settle (useful on scene load or teleport).
func flush_streaming(camera_world: Vector3, max_steps: int = 512) -> void:
	ensure_initialized()
	var prev_async := async_tile_loads
	async_tile_loads = false
	for _i in max_steps:
		for coord: Vector2i in _pending_tasks.keys():
			var entry: Dictionary = _pending_tasks[coord]
			if not bool(entry["done"]):
				WorkerThreadPool.wait_for_task_completion(int(entry["task_id"]))
				entry["done"] = true
		if not _step_internal(camera_world, 0.0):
			break
		if _stream_settled and _pending_tasks.is_empty():
			break
	async_tile_loads = prev_async
	if not _collision_bodies.is_empty():
		update_collision(-1)


## Returns true if tile `coord` is currently resident in the GPU texture pool.
func is_tile_loaded(coord: Vector2i) -> bool:
	return _loaded_tiles.has(coord)


## Updates `HeightMapShape3D` collision tiles strictly within `collision_radius` of registered `collision_bodies`.
## When `budget > 0` (used by `step()`), builds at most `budget` closest tiles per frame and generates unloaded tile
## heights off-thread on `WorkerThreadPool`; `budget < 0` builds all missing collision tiles immediately.
func update_collision(budget: int = -1) -> void:
	_prune_collision_bodies()
	if _collision_bodies.is_empty():
		_clear_all_collision()
		_collision_settled = true
		return
	var tw := tile_world_size()
	var unload_r := collision_radius + tw * 0.5
	_scratch_col_keep.clear()
	_scratch_col_missing.clear()
	_scratch_col_dists.resize(0)
	var gx_max := grid_size.x - 1
	var gz_max := grid_size.y - 1

	for body in _collision_bodies:
		var lp := body.global_position - global_position
		var bx := lp.x
		var bz := lp.z
		var tx0 := clampi(floori((bx - collision_radius - terrain_origin.x) / tw), 0, gx_max)
		var tx1 := clampi(floori((bx + collision_radius - terrain_origin.x) / tw), 0, gx_max)
		var tz0 := clampi(floori((bz - collision_radius - terrain_origin.y) / tw), 0, gz_max)
		var tz1 := clampi(floori((bz + collision_radius - terrain_origin.y) / tw), 0, gz_max)
		for tz in range(tz0, tz1 + 1):
			for tx in range(tx0, tx1 + 1):
				var coord := Vector2i(tx, tz)
				var d := _tile_distance(coord, bx, bz)
				if d <= collision_radius:
					var prev_d: float = _scratch_col_keep.get(coord, INF)
					if d < prev_d:
						_scratch_col_keep[coord] = d

	# 1. Consume completed async collision height tasks (up to budget).
	var built := 0
	_scratch_done.clear()
	for coord: Vector2i in _pending_col_tasks:
		var entry: Dictionary = _pending_col_tasks[coord]
		if bool(entry["done"]) or WorkerThreadPool.is_task_completed(int(entry["task_id"])):
			_scratch_done.append(coord)
			if budget > 0 and _scratch_done.size() >= budget:
				break
	for coord in _scratch_done:
		var entry: Dictionary = _pending_col_tasks[coord]
		if not bool(entry["done"]):
			WorkerThreadPool.wait_for_task_completion(int(entry["task_id"]))
			entry["done"] = true
		_pending_col_tasks.erase(coord)
		if _scratch_col_keep.has(coord) and not _collision_nodes.has(coord):
			if _edited_tiles.has(coord):
				_create_collision_tile(coord)
			else:
				var box: Dictionary = entry["box"]
				_create_collision_tile_from_data(coord, box["heights"] as PackedFloat32Array, float(box["min_h"]), float(box["max_h"]))
			built += 1

	# 2. Gather missing collision tiles sorted closest-first.
	for coord: Vector2i in _scratch_col_keep:
		if not _collision_nodes.has(coord) and not _pending_col_tasks.has(coord):
			_scratch_col_missing.append(coord)
			_scratch_col_dists.append(float(_scratch_col_keep[coord]))
	for i in range(1, _scratch_col_missing.size()):
		var kc := _scratch_col_missing[i]
		var kd := _scratch_col_dists[i]
		var j := i - 1
		while j >= 0 and _scratch_col_dists[j] > kd:
			_scratch_col_missing[j + 1] = _scratch_col_missing[j]
			_scratch_col_dists[j + 1] = _scratch_col_dists[j]
			j -= 1
		_scratch_col_missing[j + 1] = kc
		_scratch_col_dists[j + 1] = kd

	var more_col := false
	for coord in _scratch_col_missing:
		if budget > 0 and built >= budget:
			more_col = true
			break
		var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
		if tile != null or budget < 0 or not async_tile_loads:
			_create_collision_tile(coord)
			built += 1
		else:
			more_col = true
			if _pending_col_tasks.size() < MAX_IN_FLIGHT_TASKS:
				_launch_col_height_task(coord)

	# 3. Drop collision tiles past unload hysteresis radius.
	_scratch_col_drop.clear()
	for coord: Vector2i in _collision_nodes:
		if _scratch_col_keep.has(coord):
			continue
		var keep := false
		for body in _collision_bodies:
			var lp := body.global_position - global_position
			if _tile_distance(coord, lp.x, lp.z) <= unload_r:
				keep = true
				break
		if not keep:
			_scratch_col_drop.append(coord)

	for coord in _scratch_col_drop:
		var node: StaticBody3D = _collision_nodes[coord]
		_collision_nodes.erase(coord)
		_collision_root.remove_child(node)
		node.free()

	_collision_settled = _pending_col_tasks.is_empty() and not more_col


## Exact finest-surface bilinear height in metres at world `(x, z)`, or `NAN` outside terrain bounds or inside a hole.
func height_at(x: float, z: float) -> float:
	var lx := x - global_position.x - terrain_origin.x
	var lz := z - global_position.z - terrain_origin.y
	var size_m := terrain_size_m()
	if lx < 0.0 or lz < 0.0 or lx > size_m.x or lz > size_m.y:
		return NAN
	var tw := tile_world_size()
	var tx := clampi(floori(lx / tw), 0, grid_size.x - 1)
	var tz := clampi(floori(lz / tw), 0, grid_size.y - 1)
	var coord := Vector2i(tx, tz)
	var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
	var cell_x := (lx - float(tx) * tw) / cell_size
	var cell_z := (lz - float(tz) * tw) / cell_size
	if tile != null:
		if tile.sample_hole_local(cell_x, cell_z) > 0.5:
			return NAN
		return global_position.y + tile.sample_height_local(cell_x, cell_z)
	return global_position.y + _bilerp_source_height(lx / cell_size, lz / cell_size)


## Exact analytical unit surface normal of the finest bilinear surface at world `(x, z)`.
func normal_at(x: float, z: float) -> Vector3:
	var lx := x - global_position.x - terrain_origin.x
	var lz := z - global_position.z - terrain_origin.y
	var size_m := terrain_size_m()
	if lx < 0.0 or lz < 0.0 or lx > size_m.x or lz > size_m.y:
		return Vector3.UP
	var tw := tile_world_size()
	var tx := clampi(floori(lx / tw), 0, grid_size.x - 1)
	var tz := clampi(floori(lz / tw), 0, grid_size.y - 1)
	var coord := Vector2i(tx, tz)
	var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
	var cell_x := (lx - float(tx) * tw) / cell_size
	var cell_z := (lz - float(tz) * tw) / cell_size
	if tile != null:
		return tile.sample_normal_local(cell_x, cell_z, cell_size)
	var fx_all := clampf(lx / cell_size, 0.0, float(grid_size.x * tile_cells))
	var fz_all := clampf(lz / cell_size, 0.0, float(grid_size.y * tile_cells))
	var gx0 := mini(floori(fx_all), grid_size.x * tile_cells - 1)
	var gz0 := mini(floori(fz_all), grid_size.y * tile_cells - 1)
	var fx := fx_all - float(gx0)
	var fz := fz_all - float(gz0)
	var h00 := _source_grid_height(gx0, gz0)
	var h10 := _source_grid_height(gx0 + 1, gz0)
	var h01 := _source_grid_height(gx0, gz0 + 1)
	var h11 := _source_grid_height(gx0 + 1, gz0 + 1)
	var dh_dx := ((1.0 - fz) * (h10 - h00) + fz * (h11 - h01)) / cell_size
	var dh_dz := ((1.0 - fx) * (h01 - h00) + fx * (h11 - h10)) / cell_size
	return Vector3(-dh_dx, 1.0, -dh_dz).normalized()


## Returns true if world `(x, z)` lies inside a masked terrain hole.
func is_hole(x: float, z: float) -> bool:
	var lx := x - global_position.x - terrain_origin.x
	var lz := z - global_position.z - terrain_origin.y
	var size_m := terrain_size_m()
	if lx < 0.0 or lz < 0.0 or lx > size_m.x or lz > size_m.y:
		return false
	var tw := tile_world_size()
	var tx := clampi(floori(lx / tw), 0, grid_size.x - 1)
	var tz := clampi(floori(lz / tw), 0, grid_size.y - 1)
	var coord := Vector2i(tx, tz)
	var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
	if tile == null:
		return false
	return tile.sample_hole_local((lx - float(tx) * tw) / cell_size, (lz - float(tz) * tw) / cell_size) > 0.5


## Returns the 8 material layer weights (summing to ~1.0) at world `(x, z)`, falling back to procedural weights when
## the tile is unloaded.
func weights_at(x: float, z: float) -> PackedFloat32Array:
	var out := PackedFloat32Array([1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0])
	var lx := x - global_position.x - terrain_origin.x
	var lz := z - global_position.z - terrain_origin.y
	var size_m := terrain_size_m()
	if lx < 0.0 or lz < 0.0 or lx > size_m.x or lz > size_m.y:
		return out
	var tw := tile_world_size()
	var tx := clampi(floori(lx / tw), 0, grid_size.x - 1)
	var tz := clampi(floori(lz / tw), 0, grid_size.y - 1)
	var coord := Vector2i(tx, tz)
	var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
	if tile != null:
		var cx := clampi(roundi((lx - float(tx) * tw) / cell_size), 0, tile_cells)
		var cz := clampi(roundi((lz - float(tz) * tw) / cell_size), 0, tile_cells)
		var o := (cz * tile.samples + cx) * 4
		for k in 4:
			out[k] = float(tile.weights_a[o + k]) / 255.0
			out[k + 4] = float(tile.weights_b[o + k]) / 255.0
		return out
	var h := _bilerp_source_height(lx / cell_size, lz / cell_size)
	var n := normal_at(x, z)
	_fill_layer_weights(terrain_origin.x + lx, terrain_origin.y + lz, h, n.y, _layer_fn.is_valid())
	for k in MAX_LAYERS:
		out[k] = _scratch_w[k]
	return out


## Raises (or lowers when `delta < 0`) heights inside world `rect` by `delta` metres. Returns undo data.
func raise_rect(rect: Rect2, delta: float, falloff: float = 0.0) -> Dictionary:
	return _edit_heights(rect, "raise", func(_gx: int, _gz: int, h: float, w: float, _u: float, _v: float) -> float:
		return h + delta * w
	, falloff)


## Flattens heights inside world `rect` toward `target_height` (metres) by `strength` in `[0, 1]`. Returns undo data.
func flatten_rect(rect: Rect2, target_height: float, strength: float = 1.0, falloff: float = 0.0) -> Dictionary:
	var s := clampf(strength, 0.0, 1.0)
	var local_target := target_height - global_position.y
	return _edit_heights(rect, "flatten", func(_gx: int, _gz: int, h: float, w: float, _u: float, _v: float) -> float:
		return lerpf(h, local_target, s * w)
	, falloff)


## Stamps an `Image` across world `rect` scaled by `scale` metres (`ADD`, `REPLACE`, or `MAX`). Returns undo data.
func stamp_rect(rect: Rect2, stamp: Image, scale: float = 1.0, mode: int = StampMode.ADD) -> Dictionary:
	if stamp == null or stamp.is_empty():
		return {"op": "stamp", "rect": rect, "touched_tiles": [], "tiles": {}}
	var decoded := Tile.decode_height_image(stamp, scale, 0.0)
	if not bool(decoded.get("ok", false)):
		return {"op": "stamp", "rect": rect, "touched_tiles": [], "tiles": {}}
	var sw := int(decoded["width"])
	var sh := int(decoded["height"])
	var buf := decoded["heights"] as PackedFloat32Array
	return _edit_heights(rect, "stamp", func(_gx: int, _gz: int, h: float, _w: float, u: float, v: float) -> float:
		var sx := clampf(u * float(sw - 1), 0.0, float(sw - 1))
		var sy := clampf(v * float(sh - 1), 0.0, float(sh - 1))
		var x0 := mini(floori(sx), maxi(sw - 2, 0))
		var y0 := mini(floori(sy), maxi(sh - 2, 0))
		var x1 := mini(x0 + 1, sw - 1)
		var y1 := mini(y0 + 1, sh - 1)
		var fx := sx - float(x0)
		var fy := sy - float(y0)
		var val := lerpf(
			lerpf(buf[y0 * sw + x0], buf[y0 * sw + x1], fx),
			lerpf(buf[y1 * sw + x0], buf[y1 * sw + x1], fx),
			fy,
		)
		if mode == StampMode.REPLACE:
			return val
		if mode == StampMode.MAX:
			return maxf(h, val)
		return h + val
	, 0.0)


## Smooths heights inside world `rect` with `iterations` passes of a 3x3 average at `strength`. Returns undo data.
func smooth_rect(rect: Rect2, strength: float = 0.5, iterations: int = 1) -> Dictionary:
	var bounds := _rect_to_grid_bounds(rect)
	if bounds.size.x <= 0 or bounds.size.y <= 0:
		return {"op": "smooth", "rect": rect, "touched_tiles": [], "tiles": {}}
	var s := clampf(strength, 0.0, 1.0)
	var touched := _tiles_for_grid_bounds(bounds)
	var undo := _snapshot_tiles(touched, bounds, "smooth", rect, true, false, false)

	var gw := bounds.size.x + 2
	var gh := bounds.size.y + 2
	var gx0 := bounds.position.x - 1
	var gz0 := bounds.position.y - 1
	var buf_a := PackedFloat32Array()
	buf_a.resize(gw * gh)
	for j in gh:
		for i in gw:
			buf_a[j * gw + i] = _current_grid_height(gx0 + i, gz0 + j)
	var buf_b := buf_a.duplicate()

	for _pass in maxi(iterations, 1):
		for j in range(1, gh - 1):
			for i in range(1, gw - 1):
				var avg := (
					buf_a[(j - 1) * gw + i - 1] + buf_a[(j - 1) * gw + i] + buf_a[(j - 1) * gw + i + 1]
					+ buf_a[j * gw + i - 1] + buf_a[j * gw + i] + buf_a[j * gw + i + 1]
					+ buf_a[(j + 1) * gw + i - 1] + buf_a[(j + 1) * gw + i] + buf_a[(j + 1) * gw + i + 1]
				) / 9.0
				buf_b[j * gw + i] = lerpf(buf_a[j * gw + i], avg, s)
		var swap := buf_a
		buf_a = buf_b
		buf_b = swap

	for coord in touched:
		var tile := _ensure_editable_tile(coord)
		var lr := _tile_local_rect(coord, bounds)
		var base_gx := coord.x * tile_cells
		var base_gz := coord.y * tile_cells
		for lz in range(lr.position.y, lr.end.y):
			var row := lz * tile.samples
			var bj := (base_gz + lz) - gz0
			for lx in range(lr.position.x, lr.end.x):
				var bi := (base_gx + lx) - gx0
				tile.heights[row + lx] = buf_a[bj * gw + bi]
	_finalize_tiles(touched, bounds, true, true)
	return undo


## Paints material `layer` (`0..7`) toward `weight` in `[0, 1]` inside world `rect`, keeping all 8 weights normalized.
func paint_rect(rect: Rect2, layer: int, weight: float, strength: float = 1.0, falloff: float = 0.0) -> Dictionary:
	var bounds := _rect_to_grid_bounds(rect)
	if bounds.size.x <= 0 or bounds.size.y <= 0 or layer < 0 or layer >= MAX_LAYERS:
		return {"op": "paint", "rect": rect, "touched_tiles": [], "tiles": {}}
	var target := clampf(weight, 0.0, 1.0)
	var str_c := clampf(strength, 0.0, 1.0)
	var touched := _tiles_for_grid_bounds(bounds)
	var undo := _snapshot_tiles(touched, bounds, "paint", rect, false, true, false)

	for coord in touched:
		var tile := _ensure_editable_tile(coord)
		var lr := _tile_local_rect(coord, bounds)
		var base_gx := coord.x * tile_cells
		var base_gz := coord.y * tile_cells
		for lz in range(lr.position.y, lr.end.y):
			var row := lz * tile.samples
			var gz := base_gz + lz
			for lx in range(lr.position.x, lr.end.x):
				var gx := base_gx + lx
				var mask := _rect_falloff(gx, gz, bounds, falloff) * str_c
				if mask <= 0.0:
					continue
				var o := (row + lx) * 4
				for k in 4:
					_scratch_w[k] = float(tile.weights_a[o + k]) / 255.0
					_scratch_w[k + 4] = float(tile.weights_b[o + k]) / 255.0
				var new_w := clampf(lerpf(_scratch_w[layer], target, mask), 0.0, 1.0)
				var old_other := 0.0
				for k in MAX_LAYERS:
					if k != layer:
						old_other += _scratch_w[k]
				var rem := 1.0 - new_w
				_scratch_w[layer] = new_w
				if old_other > 1e-5:
					var scale_other := rem / old_other
					for k in MAX_LAYERS:
						if k != layer:
							_scratch_w[k] *= scale_other
				else:
					var fallback := 0 if layer != 0 else 1
					for k in MAX_LAYERS:
						if k != layer:
							_scratch_w[k] = rem if k == fallback else 0.0
				_write_packed_weights(tile, o, _scratch_w)
	_finalize_tiles(touched, bounds, false, false)
	return undo


## Marks or clears the terrain hole mask across world `rect`. Returns undo data.
func set_hole_rect(rect: Rect2, hole: bool = true) -> Dictionary:
	var bounds := _rect_to_grid_bounds(rect)
	if bounds.size.x <= 0 or bounds.size.y <= 0:
		return {"op": "hole", "rect": rect, "touched_tiles": [], "tiles": {}}
	var touched := _tiles_for_grid_bounds(bounds)
	var undo := _snapshot_tiles(touched, bounds, "hole", rect, false, false, true)
	var byte_val := 255 if hole else 0
	for coord in touched:
		var tile := _ensure_editable_tile(coord)
		var lr := _tile_local_rect(coord, bounds)
		for lz in range(lr.position.y, lr.end.y):
			var row := lz * tile.samples
			for lx in range(lr.position.x, lr.end.x):
				tile.normals_holes[(row + lx) * 4 + 3] = byte_val
	_finalize_tiles(touched, bounds, false, true)
	return undo


## Restores the exact heights, weights, or holes recorded in an undo dictionary returned by an edit method.
func apply_undo(undo: Dictionary) -> void:
	var tiles_dict: Dictionary = undo.get("tiles", {})
	if tiles_dict.is_empty():
		return
	var touched: Array[Vector2i] = []
	var has_heights := false
	var has_holes := false
	for coord_var: Variant in tiles_dict:
		var coord := coord_var as Vector2i
		touched.append(coord)
		var snap: Dictionary = tiles_dict[coord]
		var lr: Rect2i = snap["local_rect"]
		var tile := _ensure_editable_tile(coord)
		var idx := 0
		if snap.has("heights"):
			has_heights = true
			var h_buf: PackedFloat32Array = snap["heights"]
			for lz in range(lr.position.y, lr.end.y):
				var row := lz * tile.samples
				for lx in range(lr.position.x, lr.end.x):
					tile.heights[row + lx] = h_buf[idx]
					idx += 1
		if snap.has("weights_a"):
			var wa_buf: PackedByteArray = snap["weights_a"]
			var wb_buf: PackedByteArray = snap["weights_b"]
			var b := 0
			for lz in range(lr.position.y, lr.end.y):
				var row := lz * tile.samples
				for lx in range(lr.position.x, lr.end.x):
					var o := (row + lx) * 4
					for k in 4:
						tile.weights_a[o + k] = wa_buf[b + k]
						tile.weights_b[o + k] = wb_buf[b + k]
					b += 4
		if snap.has("holes"):
			has_holes = true
			var m_buf: PackedByteArray = snap["holes"]
			var m := 0
			for lz in range(lr.position.y, lr.end.y):
				var row := lz * tile.samples
				for lx in range(lr.position.x, lr.end.x):
					tile.normals_holes[(row + lx) * 4 + 3] = m_buf[m]
					m += 1
	var rect: Rect2 = undo.get("rect", Rect2())
	_finalize_tiles(touched, _rect_to_grid_bounds(rect), has_heights, has_heights or has_holes)


## Rebuilds the low-resolution global overview textures (used for distant unloaded tiles).
func rebuild_overview() -> void:
	if not _initialized:
		return
	_wait_overview()
	var job := _overview_job()
	var strips := int(job["strips"])
	WorkerThreadPool.wait_for_group_task_completion(
		WorkerThreadPool.add_group_task(func(k: int) -> void: _overview_heights(job, k), strips, -1, true)
	)
	_overview_join(job)
	WorkerThreadPool.wait_for_group_task_completion(
		WorkerThreadPool.add_group_task(func(k: int) -> void: _overview_maps(job, k), strips, -1, true)
	)
	_apply_overview(job, Clipmap.measure_bounds(job["heights"], overview_cells), _overview_textures(job))
	for coord: Vector2i in _edited_tiles:
		_update_overview_rect(Rect2i(coord * tile_cells, Vector2i(tile_cells + 1, tile_cells + 1)))


## Everything the overview is made from, so that worker threads touch nothing of the node.
func _overview_job() -> Dictionary:
	var n := overview_cells + 1
	var strips := mini(n, 64)
	var parts: Array = []
	parts.resize(strips)
	var maps: Array = []
	maps.resize(strips)
	return {
		"n": n, "strips": strips, "ratio": Vector2(grid_size * tile_cells) / float(overview_cells), "max": grid_size * tile_cells,
		"cell": cell_size, "origin": terrain_origin, "height_fn": _height_fn, "layer_fn": _layer_fn, "imported": _imported_heights,
		"imported_w": _imported_w, "imported_h": _imported_h, "weights": ground_material == null, "parts": parts, "maps": maps,
		"heights": PackedFloat32Array(),
	}


static func _overview_heights(job: Dictionary, k: int) -> void:
	var n: int = job["n"]
	var strips: int = job["strips"]
	var ratio: Vector2 = job["ratio"]
	var most: Vector2i = job["max"]
	var c_size: float = job["cell"]
	var t_origin: Vector2 = job["origin"]
	var h_fn: Callable = job["height_fn"]
	var imp_h: PackedFloat32Array = job["imported"]
	var imp_w: int = job["imported_w"]
	var imp_hh: int = job["imported_h"]
	var z0 := k * n / strips
	var z1 := (k + 1) * n / strips
	var out := PackedFloat32Array()
	out.resize((z1 - z0) * n)
	var at := 0
	for z in range(z0, z1):
		var gz := float(z) * ratio.y
		var iz := mini(floori(gz), most.y - 1)
		var fz := gz - float(iz)
		for x in n:
			var gx := float(x) * ratio.x
			var ix := mini(floori(gx), most.x - 1)
			var fx := gx - float(ix)
			var h := _eval_source(ix, iz, most.x, most.y, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
			if fx > 0.0:
				h = lerpf(h, _eval_source(ix + 1, iz, most.x, most.y, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh), fx)
			if fz > 0.0:
				var h1 := _eval_source(ix, iz + 1, most.x, most.y, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
				if fx > 0.0:
					h1 = lerpf(h1, _eval_source(ix + 1, iz + 1, most.x, most.y, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh), fx)
				h = lerpf(h, h1, fz)
			out[at] = h
			at += 1
	job["parts"][k] = out


static func _overview_join(job: Dictionary) -> void:
	var heights := PackedFloat32Array()
	for part: PackedFloat32Array in job["parts"]:
		heights.append_array(part)
	job["heights"] = heights


## A strip's normals and, for the built-in shader, its layers' weights.
static func _overview_maps(job: Dictionary, k: int) -> void:
	var n: int = job["n"]
	var strips: int = job["strips"]
	var heights: PackedFloat32Array = job["heights"]
	var with_weights: bool = job["weights"]
	var l_fn: Callable = job["layer_fn"]
	var t_origin: Vector2 = job["origin"]
	var cell := (job["ratio"] as Vector2) * float(job["cell"])
	var z0 := k * n / strips
	var z1 := (k + 1) * n / strips
	var nh := PackedByteArray()
	nh.resize((z1 - z0) * n * 4)
	var wa := PackedByteArray()
	var wb := PackedByteArray()
	if with_weights:
		wa.resize(nh.size())
		wb.resize(nh.size())
	var at := 0
	for z in range(z0, z1):
		var up := maxi(z - 1, 0)
		var down := mini(z + 1, n - 1)
		for x in n:
			var left := maxi(x - 1, 0)
			var right := mini(x + 1, n - 1)
			var dx := (heights[z * n + right] - heights[z * n + left]) / (cell.x * float(right - left))
			var dz := (heights[down * n + x] - heights[up * n + x]) / (cell.y * float(down - up))
			var normal := Vector3(-dx, 1.0, -dz).normalized()
			nh[at] = clampi(roundi((normal.x * 0.5 + 0.5) * 255.0), 0, 255)
			nh[at + 1] = clampi(roundi((normal.z * 0.5 + 0.5) * 255.0), 0, 255)
			if with_weights:
				var h := heights[z * n + x]
				var w: PackedFloat32Array
				if l_fn.is_valid():
					w = l_fn.call(t_origin.x + float(x) * cell.x, t_origin.y + float(z) * cell.y, h, normal.y)
				else:
					w = _default_weights(h, normal.y)
				var sum := 0.0
				for i in mini(MAX_LAYERS, w.size()):
					sum += maxf(w[i], 0.0)
				for i in mini(MAX_LAYERS, w.size()):
					var v := clampi(roundi(maxf(w[i], 0.0) / maxf(sum, 1e-5) * 255.0), 0, 255)
					if i < 4:
						wa[at + i] = v
					else:
						wb[at + i - 4] = v
			at += 4
	job["maps"][k] = [nh, wa, wb]


## The overview's pictures and textures: height, normal and hole, and two of weights. Any thread.
static func _overview_textures(job: Dictionary) -> Array:
	var n: int = job["n"]
	var nh := PackedByteArray()
	var wa := PackedByteArray()
	var wb := PackedByteArray()
	for m: Array in job["maps"]:
		nh.append_array(m[0])
		wa.append_array(m[1])
		wb.append_array(m[2])
	var images: Array[Image] = [
		Image.create_from_data(n, n, false, Image.FORMAT_RF, (job["heights"] as PackedFloat32Array).to_byte_array()),
		Image.create_from_data(n, n, false, Image.FORMAT_RGBA8, nh),
	]
	if bool(job["weights"]):
		images.append(Image.create_from_data(n, n, false, Image.FORMAT_RGBA8, wa))
		images.append(Image.create_from_data(n, n, false, Image.FORMAT_RGBA8, wb))
	var out: Array = []
	for image in images:
		out.append([image, ImageTexture.create_from_image(image)])
	return out


func _apply_overview(job: Dictionary, bounds: Dictionary, made: Array) -> void:
	_overview_height_img = made[0][0]
	_overview_height_tex = made[0][1]
	_overview_normal_img = made[1][0]
	_overview_normal_tex = made[1][1]
	_material.set_shader_parameter(&"overview_height", _overview_height_tex)
	_material.set_shader_parameter(&"overview_normal_hole", _overview_normal_tex)
	if made.size() > 2:
		_overview_wa_img = made[2][0]
		_overview_wa_tex = made[2][1]
		_overview_wb_img = made[3][0]
		_overview_wb_tex = made[3][1]
		_material.set_shader_parameter(&"overview_weight_a", _overview_wa_tex)
		_material.set_shader_parameter(&"overview_weight_b", _overview_wb_tex)
	# Between two samples the ground may stand past both: by as much as they lie apart, on a slope of 45 degrees.
	var spacing := (job["ratio"] as Vector2) * float(job["cell"])
	_clipmap.set_bounds(bounds, spacing, maxf(maxf(spacing.x, spacing.y), 2.0))
	_placed_at = Vector3(NAN, NAN, NAN)


## Takes the overview a worker is at, waiting for it.
func _finish_overview() -> void:
	if _overview_task < 0:
		return
	_wait_overview()
	_apply_overview(_overview_done["job"], _overview_done["bounds"], _overview_done["textures"])
	_overview_done = {}


func _wait_overview() -> void:
	if _overview_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_overview_task)
		_overview_task = -1


func _upload_overview() -> void:
	_overview_height_tex.update(_overview_height_img)
	_overview_normal_tex.update(_overview_normal_img)
	if ground_material == null:
		_overview_wa_tex.update(_overview_wa_img)
		_overview_wb_tex.update(_overview_wb_img)


static func _default_weights(h: float, ny: float) -> PackedFloat32Array:
	var rock := clampf((0.86 - ny) / 0.24, 0.0, 1.0)
	var snow := clampf((h - 55.0) / 25.0, 0.0, 1.0) * (1.0 - rock * 0.7)
	var rem := maxf(1.0 - rock - snow, 0.0)
	var dirt := clampf((h - 25.0) / 30.0, 0.0, 1.0) * rem
	return PackedFloat32Array([rem - dirt, dirt, 0.0, 0.0, rock, 0.0, snow, 0.0])


## Current draw-call, geometry, streaming, collision, and memory statistics.
func stats() -> Dictionary:
	var s := tile_cells + 1
	var bytes_per_tile := s * s * (8 if ground_material != null else 16)  # 4 B height + 4 B normal/hole + 8 B weights
	var cpu_tiles := _loaded_tiles.size() + _tile_pool.size() + _pending_tasks.size()
	for coord: Vector2i in _edited_tiles:
		if not _loaded_tiles.has(coord):
			cpu_tiles += 1
	var gpu_pool_bytes := _pool_layers * bytes_per_tile
	var overview_bytes := (overview_cells + 1) * (overview_cells + 1) * (8 if ground_material != null else 16)
	var col_bytes := _collision_nodes.size() * s * s * 4
	return {
		"draw_calls": 1 if _initialized else 0,
		"shared_meshes": 1 if _initialized else 0,
		"clipmap_levels": _levels,
		"max_instances": Clipmap.max_instances(_levels),
		"visible_instances": _clipmap.visible_instances,
		"triangles": _clipmap.visible_instances * Clipmap.patch_triangles(patch_cells),
		"max_triangles": Clipmap.max_instances(_levels) * Clipmap.patch_triangles(patch_cells),
		"loaded_tiles": _loaded_tiles.size(),
		"pooled_tiles": _tile_pool.size(),
		"pending_tasks": _pending_tasks.size(),
		"edited_tiles": _edited_tiles.size(),
		"collision_tiles": _collision_nodes.size(),
		"total_loads": _total_loads,
		"total_unloads": _total_unloads,
		"peak_loaded_tiles": _peak_loaded,
		"peak_loads_in_frame": _peak_loads_in_frame,
		"peak_unloads_in_frame": _peak_unloads_in_frame,
		"cpu_tile_mb": float(cpu_tiles * bytes_per_tile + col_bytes) / 1048576.0,
		"gpu_pool_mb": float(gpu_pool_bytes + overview_bytes) / 1048576.0,
	}


func _invalidate_config() -> void:
	if not _initialized:
		return
	reset_tiles()
	_tile_pool.clear()
	_initialized = false


func _step_internal(camera_world: Vector3, dt: float) -> bool:
	ensure_initialized()
	if _overview_task >= 0:
		if not WorkerThreadPool.is_task_completed(_overview_task):
			return false
		_finish_overview()
	var cam_local := camera_world - global_position
	var cam_xz := Vector2(cam_local.x, cam_local.z)
	var cam_moved := is_nan(_last_cam_xz.x) or cam_xz != _last_cam_xz
	if cam_moved and not is_nan(_last_cam_xz.x):
		# Seen from outside, the rings over the terrain are wide, and a small step changes nothing in them: a fiftieth of a morph is
		# left out at most.
		var away := cam_xz - cam_xz.clamp(terrain_origin, terrain_origin + terrain_size_m())
		cam_moved = cam_xz.distance_squared_to(_last_cam_xz) > away.length_squared() * 0.000016
	var bodies_moved := _check_collision_bodies_moved()

	if (
		not cam_moved
		and global_position == _placed_at
		and _stream_settled
		and _pending_tasks.is_empty()
		and _collision_settled
		and _pending_col_tasks.is_empty()
		and not bodies_moved
	):
		return false

	if cam_moved:
		_last_cam_xz = cam_xz
	_last_step_clipmap = false
	_last_step_loads = 0
	_last_step_unloads = 0
	var placed_at := global_position
	if cam_moved or placed_at != _placed_at:
		_material.set_shader_parameter(&"camera_local_xz", cam_xz)
		if placed_at != _placed_at:
			_material.set_shader_parameter(&"node_origin", placed_at)
		_last_step_clipmap = _clipmap.update_patches(
			cam_xz, placed_at, terrain_origin, terrain_size_m(), lattice_offset, skirt_depth, is_visible_in_tree(), placed_at != _placed_at,
		)
		_placed_at = placed_at

	_streamed_time += dt
	if _stream_due(cam_xz):
		var vx := 0.0
		var vz := 0.0
		if _streamed_time > 1e-4 and not is_nan(_streamed_at.x):
			vx = (cam_xz.x - _streamed_at.x) / _streamed_time
			vz = (cam_xz.y - _streamed_at.y) / _streamed_time
		_streamed_at = cam_xz
		_streamed_time = 0.0
		var stream_res := _step_streaming(cam_xz, vx, vz)
		_last_step_loads = stream_res.x
		_last_step_unloads = stream_res.y
	if bodies_moved or not _collision_settled or not _pending_col_tasks.is_empty():
		update_collision(collision_budget_per_frame)
	return true


## Whether to look at which tiles to load and drop: after a sixteenth of a tile's way, or when there was more to do than one frame's
## budget. While every worker is busy nothing new can start until one is done.
func _stream_due(cam_xz: Vector2) -> bool:
	if is_nan(_streamed_at.x) or cam_xz.distance_to(_streamed_at) >= tile_world_size() / 16.0:
		return true
	if _stream_settled:
		return false
	if _scratch_unload.is_empty() and _pending_tasks.size() >= MAX_IN_FLIGHT_TASKS and _edited_tiles.is_empty():
		for coord: Vector2i in _pending_tasks:
			var entry: Dictionary = _pending_tasks[coord]
			if bool(entry["done"]) or WorkerThreadPool.is_task_completed(int(entry["task_id"])):
				return true
		return false
	return true


func _allocate_gpu_pool() -> void:
	var s := tile_cells + 1
	_free_slots.resize(max_gpu_slots)
	for i in max_gpu_slots:
		_free_slots[i] = max_gpu_slots - i
	_free_slot_top = max_gpu_slots

	_page_image = Image.create_empty(grid_size.x, grid_size.y, false, Image.FORMAT_RF)
	_page_image.fill(Color(0.0, 0.0, 0.0, 1.0))
	_page_texture = ImageTexture.create_from_image(_page_image)

	_make_pool(1)

	_scratch_height_img = Image.create_empty(s, s, false, Image.FORMAT_RF)
	_scratch_normal_img = Image.create_empty(s, s, false, Image.FORMAT_RGBA8)
	_scratch_wa_img = Image.create_empty(s, s, false, Image.FORMAT_RGBA8)
	_scratch_wb_img = Image.create_empty(s, s, false, Image.FORMAT_RGBA8)

	# Until the overview is worked out nothing is drawn, so its textures are made with it (_overview_textures).
	_overview_height_tex = null
	_overview_normal_tex = null
	_overview_wa_tex = null
	_overview_wb_tex = null


## The tiles' texture arrays, with this many layers: slot 0 is "not resident". The full pool is only made when the first tile comes
## near, so a terrain that is only seen from afar holds its overview and nothing else.
func _make_pool(layers: int) -> void:
	_take_pool(_new_pool(tile_cells + 1, layers, ground_material == null), layers)


static func _new_pool(s: int, layers: int, weights: bool) -> Array:
	var pool := [
		_make_empty_array(s, layers, Image.FORMAT_RF, Color(0.0, 0.0, 0.0, 1.0)),
		_make_empty_array(s, layers, Image.FORMAT_RGBA8, Color(0.5, 0.5, 0.0, 0.0)), null, null,
	]
	if weights:
		pool[2] = _make_empty_array(s, layers, Image.FORMAT_RGBA8, Color(1.0, 0.0, 0.0, 0.0))
		pool[3] = _make_empty_array(s, layers, Image.FORMAT_RGBA8, Color(0.0, 0.0, 0.0, 0.0))
	return pool


func _take_pool(pool: Array, layers: int) -> void:
	_pool_layers = layers
	_height_array = pool[0]
	_normal_hole_array = pool[1]
	_weight_a_array = pool[2]
	_weight_b_array = pool[3]
	if _material != null:
		_bind_pool()


## The full pool, made on a worker thread while the first tiles are read: 10 MB and more took a frame 17 ms.
func _ask_for_pool() -> void:
	if _pool_layers > max_gpu_slots or _pool_task >= 0:
		return
	var s := tile_cells + 1
	var layers := max_gpu_slots + 1
	var weights := ground_material == null
	_pool_made = []
	var made := _pool_made
	_pool_task = WorkerThreadPool.add_task(func() -> void: made.append(_new_pool(s, layers, weights)))


## Whether tiles can go into the pool. Takes the one a worker made; with `wait` it is there afterwards.
func _pool_ready(wait: bool) -> bool:
	if _pool_task >= 0:
		if not wait and not WorkerThreadPool.is_task_completed(_pool_task):
			return false
		WorkerThreadPool.wait_for_task_completion(_pool_task)
		_pool_task = -1
		_take_pool(_pool_made[0], max_gpu_slots + 1)
		_pool_made = []
	if _pool_layers <= max_gpu_slots:
		if not wait:
			return false
		_make_pool(max_gpu_slots + 1)
	return true


func _bind_pool() -> void:
	_material.set_shader_parameter(&"height_array", _height_array)
	_material.set_shader_parameter(&"normal_hole_array", _normal_hole_array)
	if _weight_a_array != null:
		_material.set_shader_parameter(&"weight_a_array", _weight_a_array)
		_material.set_shader_parameter(&"weight_b_array", _weight_b_array)


static func _make_empty_array(size: int, layers: int, format: Image.Format, fill: Color) -> Texture2DArray:
	var blank := Image.create_empty(size, size, false, format)
	blank.fill(fill)
	var imgs: Array[Image] = []
	imgs.resize(layers)
	for i in layers:
		imgs[i] = blank
	var arr := Texture2DArray.new()
	arr.create_from_images(imgs)
	return arr


func _setup_material() -> void:
	if ground_material != null:
		_material = ground_material
	else:
		_material = ShaderMaterial.new()
		_material.shader = SHADER
	_placed_at = Vector3(NAN, NAN, NAN)
	_material.set_shader_parameter(&"lattice_offset", lattice_offset)
	_material.set_shader_parameter(&"skirt_depth", skirt_depth)
	_material.set_shader_parameter(&"any_holes", _any_holes)
	_material.set_shader_parameter(&"terrain_origin", terrain_origin)
	_material.set_shader_parameter(&"terrain_size", terrain_size_m())
	_material.set_shader_parameter(&"grid_size", grid_size)
	_material.set_shader_parameter(&"tile_cells", tile_cells)
	_material.set_shader_parameter(&"patch_cells", patch_cells)
	_material.set_shader_parameter(&"cell_size", cell_size)
	_material.set_shader_parameter(&"overview_cells", overview_cells)
	_material.set_shader_parameter(&"page_table", _page_texture)
	_bind_pool()
	if ground_material != null:
		return
	_ensure_default_layer_textures()
	_material.set_shader_parameter(&"layer_albedo", _default_albedo_array)
	_material.set_shader_parameter(&"layer_detail", _default_detail_array)


func _step_streaming(cam_xz: Vector2, vx: float, vz: float) -> Vector2i:
	var budget := maxi(tile_budget_per_frame, 1)
	var eff_unload := maxf(unload_radius, load_radius + tile_world_size() * 0.25)
	var loads := 0
	var unloads := 0
	var page_dirty := false

	# 1. Unload farthest tiles past unload_radius (up to budget).
	_scratch_unload.clear()
	_scratch_unload_dists.resize(0)
	_stream_far_cam = cam_xz
	var far_d_exact := -1.0
	var far_coord_exact := Vector2i.ZERO
	for coord: Vector2i in _loaded_tiles:
		var d := _tile_distance(coord, cam_xz.x, cam_xz.y)
		if d > eff_unload:
			_scratch_unload.append(coord)
			_scratch_unload_dists.append(d)
		if d > far_d_exact:
			far_d_exact = d
			far_coord_exact = coord
	_stream_far_result = Vector3(float(far_coord_exact.x), far_d_exact, float(far_coord_exact.y))
	_stream_far_valid = true

	while unloads < budget and not _scratch_unload.is_empty():
		var far_i := 0
		var far_d := _scratch_unload_dists[0]
		for i in range(1, _scratch_unload.size()):
			var d := _scratch_unload_dists[i]
			if d > far_d:
				far_d = d
				far_i = i
		var coord := _scratch_unload[far_i]
		_scratch_unload[far_i] = _scratch_unload[_scratch_unload.size() - 1]
		_scratch_unload.pop_back()
		_scratch_unload_dists[far_i] = _scratch_unload_dists[_scratch_unload_dists.size() - 1]
		_scratch_unload_dists.resize(_scratch_unload_dists.size() - 1)
		_evict_loaded_tile(coord)
		page_dirty = true
		unloads += 1
		_total_unloads += 1

	# 2. Consume completed WorkerThreadPool tile tasks (up to remaining load budget).
	_scratch_done.clear()
	var into_pool := not _pending_tasks.is_empty() and _pool_ready(false)
	for coord: Vector2i in _pending_tasks:
		if not into_pool:
			break
		var entry: Dictionary = _pending_tasks[coord]
		if bool(entry["done"]) or WorkerThreadPool.is_task_completed(int(entry["task_id"])):
			_scratch_done.append(coord)
			if _scratch_done.size() >= budget:
				break
	for coord in _scratch_done:
		var entry: Dictionary = _pending_tasks[coord]
		if not bool(entry["done"]):
			WorkerThreadPool.wait_for_task_completion(int(entry["task_id"]))
			entry["done"] = true
		_pending_tasks.erase(coord)
		var tile: Tile = entry["tile"]
		var d_now := _tile_distance(coord, cam_xz.x, cam_xz.y)
		if loads >= budget or d_now > eff_unload or _loaded_tiles.has(coord):
			_tile_pool.append(tile)
			continue
		var slot := _acquire_slot_for(d_now, cam_xz)
		if slot == 0:
			_tile_pool.append(tile)
			continue
		if _edited_tiles.has(coord):
			_tile_pool.append(tile)
			tile = _edited_tiles[coord]
		elif _has_edited_neighbor(coord):
			tile.recompute_border_normals(cell_size, _current_grid_height)
		tile.gpu_slot = slot
		_upload_tile(tile, slot)
		_loaded_tiles[coord] = tile
		_stream_far_valid = false
		_page_image.set_pixel(coord.x, coord.y, Color(float(slot), 0.0, 0.0, 1.0))
		page_dirty = true
		loads += 1
		_total_loads += 1

	# 3. Pick highest-priority unloaded tiles within load_radius.
	var tw := tile_world_size()
	var tx0 := clampi(floori((cam_xz.x - load_radius - terrain_origin.x) / tw), 0, grid_size.x - 1)
	var tx1 := clampi(floori((cam_xz.x + load_radius - terrain_origin.x) / tw), 0, grid_size.x - 1)
	var tz0 := clampi(floori((cam_xz.y - load_radius - terrain_origin.y) / tw), 0, grid_size.y - 1)
	var tz1 := clampi(floori((cam_xz.y + load_radius - terrain_origin.y) / tw), 0, grid_size.y - 1)

	_scratch_best_coords.clear()
	_scratch_best_scores.resize(0)
	var more_to_load := false
	# No new async tile can be dispatched when all worker slots are occupied.
	# Edited tiles still require the synchronous scan. Pending work keeps this step unsettled.
	if async_tile_loads and _pending_tasks.size() >= MAX_IN_FLIGHT_TASKS and _edited_tiles.is_empty():
		more_to_load = true
	else:
		for tz in range(tz0, tz1 + 1):
			for tx in range(tx0, tx1 + 1):
				var coord := Vector2i(tx, tz)
				if _loaded_tiles.has(coord) or _pending_tasks.has(coord):
					continue
				var d_now := _tile_distance(coord, cam_xz.x, cam_xz.y)
				if d_now > load_radius:
					continue
				var prio := d_now + _tile_distance(coord, cam_xz.x + vx * 2.0, cam_xz.y + vz * 2.0)
				if _scratch_best_coords.size() < budget:
					_scratch_best_coords.append(coord)
					_scratch_best_scores.append(prio)
				else:
					more_to_load = true
					var worst := 0
					for k in range(1, _scratch_best_scores.size()):
						if _scratch_best_scores[k] > _scratch_best_scores[worst]:
							worst = k
					if prio < _scratch_best_scores[worst]:
						_scratch_best_coords[worst] = coord
						_scratch_best_scores[worst] = prio

	# Sort tiny candidate list (size <= budget) so closest/best priority goes first.
	for i in range(1, _scratch_best_coords.size()):
		var kc := _scratch_best_coords[i]
		var ks := _scratch_best_scores[i]
		var j := i - 1
		while j >= 0 and _scratch_best_scores[j] > ks:
			_scratch_best_coords[j + 1] = _scratch_best_coords[j]
			_scratch_best_scores[j + 1] = _scratch_best_scores[j]
			j -= 1
		_scratch_best_coords[j + 1] = kc
		_scratch_best_scores[j + 1] = ks

	var dispatched := 0
	var pool_saturated := false
	var moving := absf(vx) + absf(vz) > 1e-3
	for coord in _scratch_best_coords:
		var d_now := _tile_distance(coord, cam_xz.x, cam_xz.y)
		if not _can_acquire_slot_for(d_now, cam_xz):
			pool_saturated = not moving
			break
		if _edited_tiles.has(coord) or not async_tile_loads:
			if loads >= budget:
				more_to_load = true
				break
			var slot := _acquire_slot_for(d_now, cam_xz)
			if slot == 0:
				pool_saturated = not moving
				break
			var tile: Tile = _edited_tiles.get(coord)
			if tile == null:
				tile = _acquire_tile(coord)
				_populate_tile_sync(tile)
			tile.gpu_slot = slot
			_upload_tile(tile, slot)
			_loaded_tiles[coord] = tile
			_stream_far_valid = false
			_page_image.set_pixel(coord.x, coord.y, Color(float(slot), 0.0, 0.0, 1.0))
			page_dirty = true
			loads += 1
			_total_loads += 1
		else:
			if _pending_tasks.size() >= MAX_IN_FLIGHT_TASKS:
				more_to_load = true
				break
			_launch_tile_task(coord)
			dispatched += 1

	if page_dirty:
		_page_texture.update(_page_image)

	_peak_loaded = maxi(_peak_loaded, _loaded_tiles.size())
	_peak_loads_in_frame = maxi(_peak_loads_in_frame, loads)
	_peak_unloads_in_frame = maxi(_peak_unloads_in_frame, unloads)
	_stream_settled = (
		_pending_tasks.is_empty()
		and _scratch_unload.is_empty()
		and (pool_saturated or (not more_to_load and loads == 0 and dispatched == 0 and unloads == 0))
	)
	return Vector2i(loads, unloads)


func _evict_loaded_tile(coord: Vector2i) -> void:
	var tile: Tile = _loaded_tiles[coord]
	_loaded_tiles.erase(coord)
	_stream_far_valid = false
	if tile.gpu_slot > 0:
		_push_free_slot(tile.gpu_slot)
		tile.gpu_slot = 0
	_page_image.set_pixel(coord.x, coord.y, Color(0.0, 0.0, 0.0, 1.0))
	if not tile.dirty:
		_tile_pool.append(tile)


func _can_acquire_slot_for(want_d: float, cam_xz: Vector2) -> bool:
	if _free_slot_top > _pending_tasks.size():
		return true
	var far := _farthest_loaded_tile(cam_xz)
	return far.y > want_d + 1.0


func _acquire_slot_for(want_d: float, cam_xz: Vector2) -> int:
	if _free_slot_top > 0:
		return _pop_free_slot()
	var far := _farthest_loaded_tile(cam_xz)
	if far.y <= want_d + 1.0:
		return 0
	var far_coord := Vector2i(int(far.x), int(far.z))
	_evict_loaded_tile(far_coord)
	_total_unloads += 1
	return _pop_free_slot()


## Returns `Vector3(coord.x, distance_m, coord.y)` of the farthest loaded tile, or `y = -1.0` when none are loaded.
func _farthest_loaded_tile(cam_xz: Vector2) -> Vector3:
	if _stream_far_valid and _stream_far_cam == cam_xz:
		return _stream_far_result
	var best_d := -1.0
	var best_c := Vector2i.ZERO
	for coord: Vector2i in _loaded_tiles:
		var d := _tile_distance(coord, cam_xz.x, cam_xz.y)
		if d > best_d:
			best_d = d
			best_c = coord
	_stream_far_cam = cam_xz
	_stream_far_result = Vector3(float(best_c.x), best_d, float(best_c.y))
	_stream_far_valid = true
	return _stream_far_result


func _has_edited_neighbor(coord: Vector2i) -> bool:
	if _edited_tiles.is_empty():
		return false
	return (
		_edited_tiles.has(coord + Vector2i(-1, 0))
		or _edited_tiles.has(coord + Vector2i(1, 0))
		or _edited_tiles.has(coord + Vector2i(0, -1))
		or _edited_tiles.has(coord + Vector2i(0, 1))
	)


func _launch_tile_task(coord: Vector2i) -> void:
	_ask_for_pool()
	var tile := _acquire_tile(coord)
	var t_cells := tile_cells
	var c_size := cell_size
	var t_origin := terrain_origin
	var g_size := grid_size
	var h_fn := _height_fn
	var l_fn := _layer_fn
	var imp_h := _imported_heights
	var imp_w := _imported_w
	var imp_hh := _imported_h
	var task_id := WorkerThreadPool.add_task(func() -> void:
		_populate_tile_offthread(tile, t_cells, c_size, t_origin, g_size, h_fn, l_fn, imp_h, imp_w, imp_hh)
	)
	_pending_tasks[coord] = {"task_id": task_id, "tile": tile, "done": false}


func _wait_all_pending_tasks() -> void:
	if _pool_task >= 0:
		WorkerThreadPool.wait_for_task_completion(_pool_task)
		_pool_task = -1
		_pool_made = []
	_finish_overview()
	for coord: Vector2i in _pending_tasks.keys():
		var entry: Dictionary = _pending_tasks[coord]
		if not bool(entry["done"]):
			WorkerThreadPool.wait_for_task_completion(int(entry["task_id"]))
			entry["done"] = true
		_tile_pool.append(entry["tile"] as Tile)
	_pending_tasks.clear()
	for coord: Vector2i in _pending_col_tasks.keys():
		var entry: Dictionary = _pending_col_tasks[coord]
		if not bool(entry["done"]):
			WorkerThreadPool.wait_for_task_completion(int(entry["task_id"]))
			entry["done"] = true
	_pending_col_tasks.clear()


func _launch_col_height_task(coord: Vector2i) -> void:
	var t_cells := tile_cells
	var c_size := cell_size
	var t_origin := terrain_origin
	var g_size := grid_size
	var h_fn := _height_fn
	var imp_h := _imported_heights
	var imp_w := _imported_w
	var imp_hh := _imported_h
	var box := {"heights": PackedFloat32Array(), "min_h": 0.0, "max_h": 0.0}
	var task_id := WorkerThreadPool.add_task(func() -> void:
		var s := t_cells + 1
		var data := PackedFloat32Array()
		data.resize(s * s)
		var gx0 := coord.x * t_cells
		var gz0 := coord.y * t_cells
		var max_gx := g_size.x * t_cells
		var max_gz := g_size.y * t_cells
		var lo := INF
		var hi := -INF
		for lz in s:
			var row := lz * s
			var gz := gz0 + lz
			for lx in s:
				var h := _eval_source(gx0 + lx, gz, max_gx, max_gz, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
				data[row + lx] = h
				if h < lo:
					lo = h
				if h > hi:
					hi = h
		box["heights"] = data
		box["min_h"] = lo
		box["max_h"] = hi
	)
	_pending_col_tasks[coord] = {"task_id": task_id, "box": box, "done": false}


func _wait_pending_tile(coord: Vector2i) -> void:
	if not _pending_tasks.has(coord):
		return
	var entry: Dictionary = _pending_tasks[coord]
	if not bool(entry["done"]):
		WorkerThreadPool.wait_for_task_completion(int(entry["task_id"]))
		entry["done"] = true
	_pending_tasks.erase(coord)
	_tile_pool.append(entry["tile"] as Tile)


func _acquire_tile(coord: Vector2i) -> Tile:
	var tile: Tile
	if not _tile_pool.is_empty():
		tile = _tile_pool.pop_back()
		if tile.cells != tile_cells:
			tile.allocate(tile_cells)
	else:
		tile = Tile.new()
		tile.allocate(tile_cells)
	tile.reset(coord)
	return tile


func _populate_tile_sync(tile: Tile) -> void:
	_populate_tile_offthread(
		tile, tile_cells, cell_size, terrain_origin, grid_size,
		_height_fn, _layer_fn, _imported_heights, _imported_w, _imported_h,
	)
	if _has_edited_neighbor(tile.coord):
		tile.recompute_border_normals(cell_size, _current_grid_height)


## Pure thread-safe tile generator (touches no `AaaTerrain` instance state; safe on `WorkerThreadPool`).
static func _populate_tile_offthread(
	tile: Tile,
	t_cells: int,
	c_size: float,
	t_origin: Vector2,
	g_size: Vector2i,
	h_fn: Callable,
	l_fn: Callable,
	imp_h: PackedFloat32Array,
	imp_w: int,
	imp_hh: int,
) -> void:
	var has_imp := not imp_h.is_empty()
	var has_fn := h_fn.is_valid()
	if not has_imp and not has_fn:
		tile.fill_flat(0.0)
		return
	var s := tile.samples
	var gx0 := tile.coord.x * t_cells
	var gz0 := tile.coord.y * t_cells
	var max_gx := g_size.x * t_cells
	var max_gz := g_size.y * t_cells
	var lo := INF
	var hi := -INF

	for lz in s:
		var row := lz * s
		var gz := gz0 + lz
		var wz := t_origin.y + float(gz) * c_size
		for lx in s:
			var gx := gx0 + lx
			var h: float
			if has_imp:
				h = imp_h[mini(gz, imp_hh - 1) * imp_w + mini(gx, imp_w - 1)]
			else:
				h = float(h_fn.call(t_origin.x + float(gx) * c_size, wz))
			tile.heights[row + lx] = h
			if h < lo:
				lo = h
			if h > hi:
				hi = h

	tile.min_height = lo
	tile.max_height = hi
	tile.has_holes = false
	var inv_2s := 1.0 / (2.0 * c_size)
	var use_custom := l_fn.is_valid()
	for lz in s:
		var row := lz * s
		var gz := gz0 + lz
		var wz := t_origin.y + float(gz) * c_size
		for lx in s:
			var gx := gx0 + lx
			var hl := tile.heights[row + lx - 1] if lx > 0 else _eval_source(gx - 1, gz, max_gx, max_gz, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
			var hr := tile.heights[row + lx + 1] if lx < t_cells else _eval_source(gx + 1, gz, max_gx, max_gz, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
			var hd := tile.heights[row - s + lx] if lz > 0 else _eval_source(gx, gz - 1, max_gx, max_gz, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
			var hu := tile.heights[row + s + lx] if lz < t_cells else _eval_source(gx, gz + 1, max_gx, max_gz, c_size, t_origin, h_fn, imp_h, imp_w, imp_hh)
			var dh_dx := (hr - hl) * inv_2s
			var dh_dz := (hu - hd) * inv_2s
			var inv_len := 1.0 / sqrt(dh_dx * dh_dx + 1.0 + dh_dz * dh_dz)
			var o := (row + lx) * 4
			tile.normals_holes[o] = clampi(roundi((-dh_dx * inv_len * 0.5 + 0.5) * 255.0), 0, 255)
			tile.normals_holes[o + 1] = clampi(roundi((-dh_dz * inv_len * 0.5 + 0.5) * 255.0), 0, 255)
			tile.normals_holes[o + 2] = 0
			tile.normals_holes[o + 3] = 0
			var h := tile.heights[row + lx]
			if not use_custom:
				var rock := clampf((0.86 - inv_len) / 0.24, 0.0, 1.0)
				var snow := clampf((h - 55.0) / 25.0, 0.0, 1.0) * (1.0 - rock * 0.7)
				var rem := maxf(1.0 - rock - snow, 0.0)
				var dirt := clampf((h - 25.0) / 30.0, 0.0, 1.0) * rem
				var b_rock := clampi(roundi(rock * 255.0), 0, 255)
				var b_snow := clampi(roundi(snow * 255.0), 0, 255)
				var b_dirt := clampi(roundi(dirt * 255.0), 0, 255)
				tile.weights_a[o] = clampi(255 - b_rock - b_snow - b_dirt, 0, 255)
				tile.weights_a[o + 1] = b_dirt
				tile.weights_a[o + 2] = 0
				tile.weights_a[o + 3] = 0
				tile.weights_b[o] = b_rock
				tile.weights_b[o + 1] = 0
				tile.weights_b[o + 2] = b_snow
				tile.weights_b[o + 3] = 0
			else:
				var custom := l_fn.call(t_origin.x + float(gx) * c_size, wz, h, inv_len) as PackedFloat32Array
				var sum := 0.0
				for k in MAX_LAYERS:
					sum += maxf(custom[k], 0.0) if k < custom.size() else 0.0
				var inv := 255.0 / sum if sum > 1e-5 else 0.0
				var total := 0
				var best_k := 0
				var best_v := -1
				for k in MAX_LAYERS:
					var wv := maxf(custom[k], 0.0) if k < custom.size() else 0.0
					var bv := clampi(roundi(wv * inv), 0, 255)
					total += bv
					if bv > best_v:
						best_v = bv
						best_k = k
					if k < 4:
						tile.weights_a[o + k] = bv
					else:
						tile.weights_b[o + k - 4] = bv
				if total == 0:
					tile.weights_a[o] = 255
				elif best_k < 4:
					tile.weights_a[o + best_k] = clampi(tile.weights_a[o + best_k] + (255 - total), 0, 255)
				else:
					tile.weights_b[o + best_k - 4] = clampi(tile.weights_b[o + best_k - 4] + (255 - total), 0, 255)
	tile.height_bytes = tile.heights.to_byte_array()


static func _eval_source(
	gx: int, gz: int, max_gx: int, max_gz: int, c_size: float, t_origin: Vector2,
	h_fn: Callable, imp_h: PackedFloat32Array, imp_w: int, imp_hh: int,
) -> float:
	var cx := clampi(gx, 0, max_gx)
	var cz := clampi(gz, 0, max_gz)
	if not imp_h.is_empty():
		return imp_h[mini(cz, imp_hh - 1) * imp_w + mini(cx, imp_w - 1)]
	if h_fn.is_valid():
		return float(h_fn.call(t_origin.x + float(cx) * c_size, t_origin.y + float(cz) * c_size))
	return 0.0


func _upload_tile(tile: Tile, slot: int) -> void:
	_pool_ready(true)
	var s := tile.samples
	if tile.height_bytes.size() != s * s * 4:
		tile.height_bytes = tile.heights.to_byte_array()
	_scratch_height_img.set_data(s, s, false, Image.FORMAT_RF, tile.height_bytes)
	_scratch_normal_img.set_data(s, s, false, Image.FORMAT_RGBA8, tile.normals_holes)
	_height_array.update_layer(_scratch_height_img, slot)
	_normal_hole_array.update_layer(_scratch_normal_img, slot)
	if _weight_a_array != null:
		_scratch_wa_img.set_data(s, s, false, Image.FORMAT_RGBA8, tile.weights_a)
		_scratch_wb_img.set_data(s, s, false, Image.FORMAT_RGBA8, tile.weights_b)
		_weight_a_array.update_layer(_scratch_wa_img, slot)
		_weight_b_array.update_layer(_scratch_wb_img, slot)


func _create_collision_tile(coord: Vector2i) -> void:
	var body := StaticBody3D.new()
	body.name = "Col_%d_%d" % [coord.x, coord.y]
	var tw := tile_world_size()
	body.position = Vector3(
		terrain_origin.x + (float(coord.x) + 0.5) * tw,
		0.0,
		terrain_origin.y + (float(coord.y) + 0.5) * tw,
	)
	var col := CollisionShape3D.new()
	col.name = "Shape"
	col.scale = Vector3(cell_size, 1.0, cell_size)
	var shape := HeightMapShape3D.new()
	col.shape = shape
	_fill_collision_shape(coord, col, shape)
	body.add_child(col)
	_collision_root.add_child(body)
	_collision_nodes[coord] = body


func _create_collision_tile_from_data(coord: Vector2i, data: PackedFloat32Array, min_h: float, max_h: float) -> void:
	var body := StaticBody3D.new()
	body.name = "Col_%d_%d" % [coord.x, coord.y]
	var tw := tile_world_size()
	body.position = Vector3(
		terrain_origin.x + (float(coord.x) + 0.5) * tw,
		0.0,
		terrain_origin.y + (float(coord.y) + 0.5) * tw,
	)
	var col := CollisionShape3D.new()
	col.name = "Shape"
	col.scale = Vector3(cell_size, 1.0, cell_size)
	var shape := HeightMapShape3D.new()
	col.shape = shape
	var s := tile_cells + 1
	PhysicsServer3D.shape_set_data(shape.get_rid(), {
		"width": s,
		"depth": s,
		"heights": data,
		"min_height": min_h,
		"max_height": max_h,
	})
	body.add_child(col)
	_collision_root.add_child(body)
	_collision_nodes[coord] = body


## Uploads collision height data directly via `PhysicsServer3D.shape_set_data` with finite min/max computed over
## non-hole samples, avoiding `HeightMapShape3D::set_map_data`'s NaN AABB bug when vertex `(0, 0)` is a hole.
func _fill_collision_shape(coord: Vector2i, col: CollisionShape3D, shape: HeightMapShape3D) -> void:
	var s := tile_cells + 1
	var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
	if tile != null and not tile.has_holes:
		col.disabled = false
		PhysicsServer3D.shape_set_data(shape.get_rid(), {
			"width": s,
			"depth": s,
			"heights": tile.heights,
			"min_height": tile.min_height,
			"max_height": tile.max_height,
		})
		return

	var data := PackedFloat32Array()
	data.resize(s * s)
	var min_h := INF
	var max_h := -INF
	var any_solid := false
	if tile != null:
		for i in s * s:
			if tile.normals_holes[i * 4 + 3] >= 128:
				data[i] = NAN
			else:
				var h := tile.heights[i]
				data[i] = h
				if h < min_h:
					min_h = h
				if h > max_h:
					max_h = h
				any_solid = true
	else:
		var gx0 := coord.x * tile_cells
		var gz0 := coord.y * tile_cells
		for lz in s:
			var row := lz * s
			for lx in s:
				var h := _source_grid_height(gx0 + lx, gz0 + lz)
				data[row + lx] = h
				if h < min_h:
					min_h = h
				if h > max_h:
					max_h = h
				any_solid = true

	if not any_solid:
		col.disabled = true
		return
	col.disabled = false
	PhysicsServer3D.shape_set_data(shape.get_rid(), {
		"width": s,
		"depth": s,
		"heights": data,
		"min_height": min_h,
		"max_height": max_h,
	})


func _clear_all_collision() -> void:
	for coord: Vector2i in _collision_nodes.keys():
		var node: StaticBody3D = _collision_nodes[coord]
		if _collision_root != null and node.get_parent() == _collision_root:
			_collision_root.remove_child(node)
		node.free()
	_collision_nodes.clear()


func _prune_collision_bodies() -> bool:
	var pruned := false
	for i in range(_collision_bodies.size() - 1, -1, -1):
		if not is_instance_valid(_collision_bodies[i]):
			_collision_bodies.remove_at(i)
			pruned = true
	if pruned:
		_last_body_cells.clear()
	return pruned


func _check_collision_bodies_moved() -> bool:
	var pruned := _prune_collision_bodies()
	var n := _collision_bodies.size()
	if n == 0:
		return pruned or not _collision_nodes.is_empty()
	if _last_body_cells.size() != n * 2:
		_last_body_cells.resize(n * 2)
		for i in n:
			var lp := _collision_bodies[i].global_position - global_position
			_last_body_cells[i * 2] = floori(lp.x / 8.0)
			_last_body_cells[i * 2 + 1] = floori(lp.z / 8.0)
		return true
	var moved := pruned
	for i in n:
		var lp := _collision_bodies[i].global_position - global_position
		var cx := floori(lp.x / 8.0)
		var cz := floori(lp.z / 8.0)
		if _last_body_cells[i * 2] != cx or _last_body_cells[i * 2 + 1] != cz:
			_last_body_cells[i * 2] = cx
			_last_body_cells[i * 2 + 1] = cz
			moved = true
	return moved


func _edit_heights(rect: Rect2, op: String, fn: Callable, falloff: float) -> Dictionary:
	var bounds := _rect_to_grid_bounds(rect)
	if bounds.size.x <= 0 or bounds.size.y <= 0:
		return {"op": op, "rect": rect, "touched_tiles": [], "tiles": {}}
	var touched := _tiles_for_grid_bounds(bounds)
	var undo := _snapshot_tiles(touched, bounds, op, rect, true, false, false)
	var span_x := float(maxi(bounds.size.x - 1, 1))
	var span_z := float(maxi(bounds.size.y - 1, 1))

	for coord in touched:
		var tile := _ensure_editable_tile(coord)
		var lr := _tile_local_rect(coord, bounds)
		var base_gx := coord.x * tile_cells
		var base_gz := coord.y * tile_cells
		for lz in range(lr.position.y, lr.end.y):
			var row := lz * tile.samples
			var gz := base_gz + lz
			var v := float(gz - bounds.position.y) / span_z
			for lx in range(lr.position.x, lr.end.x):
				var gx := base_gx + lx
				var u := float(gx - bounds.position.x) / span_x
				var w := _rect_falloff(gx, gz, bounds, falloff)
				tile.heights[row + lx] = float(fn.call(gx, gz, tile.heights[row + lx], w, u, v))
	_finalize_tiles(touched, bounds, true, true)
	return undo


func _ensure_editable_tile(coord: Vector2i) -> Tile:
	_wait_pending_tile(coord)
	var tile: Tile = _edited_tiles.get(coord)
	if tile != null:
		return tile
	tile = _loaded_tiles.get(coord)
	if tile == null:
		tile = _acquire_tile(coord)
		_populate_tile_sync(tile)
	tile.dirty = true
	_edited_tiles[coord] = tile
	return tile


func _snapshot_tiles(
	touched: Array[Vector2i],
	bounds: Rect2i,
	op: String,
	rect: Rect2,
	save_heights: bool,
	save_weights: bool,
	save_holes: bool,
) -> Dictionary:
	var tiles_snap: Dictionary = {}
	for coord in touched:
		var tile := _ensure_editable_tile(coord)
		var lr := _tile_local_rect(coord, bounds)
		var n := lr.size.x * lr.size.y
		var entry: Dictionary = {"local_rect": lr}
		if save_heights:
			var h_buf := PackedFloat32Array()
			h_buf.resize(n)
			var idx := 0
			for lz in range(lr.position.y, lr.end.y):
				var row := lz * tile.samples
				for lx in range(lr.position.x, lr.end.x):
					h_buf[idx] = tile.heights[row + lx]
					idx += 1
			entry["heights"] = h_buf
		if save_weights:
			var wa_buf := PackedByteArray()
			var wb_buf := PackedByteArray()
			wa_buf.resize(n * 4)
			wb_buf.resize(n * 4)
			var b := 0
			for lz in range(lr.position.y, lr.end.y):
				var row := lz * tile.samples
				for lx in range(lr.position.x, lr.end.x):
					var o := (row + lx) * 4
					for k in 4:
						wa_buf[b + k] = tile.weights_a[o + k]
						wb_buf[b + k] = tile.weights_b[o + k]
					b += 4
			entry["weights_a"] = wa_buf
			entry["weights_b"] = wb_buf
		if save_holes:
			var m_buf := PackedByteArray()
			m_buf.resize(n)
			var m := 0
			for lz in range(lr.position.y, lr.end.y):
				var row := lz * tile.samples
				for lx in range(lr.position.x, lr.end.x):
					m_buf[m] = tile.normals_holes[(row + lx) * 4 + 3]
					m += 1
			entry["holes"] = m_buf
		tiles_snap[coord] = entry
	return {"op": op, "rect": rect, "touched_tiles": touched.duplicate(), "tiles": tiles_snap}


func _finalize_tiles(touched: Array[Vector2i], bounds: Rect2i, recompute_nrm: bool, update_col: bool) -> void:
	for coord in touched:
		var tile: Tile = _edited_tiles[coord]
		if recompute_nrm:
			tile.recompute_normals(cell_size, _current_grid_height)
		tile.refresh_bounds()
		if tile.has_holes and not _any_holes:
			_any_holes = true
			if _material != null:
				_material.set_shader_parameter(&"any_holes", true)
		if tile.gpu_slot > 0 and _initialized:
			_upload_tile(tile, tile.gpu_slot)
		if update_col and _collision_nodes.has(coord):
			var body: StaticBody3D = _collision_nodes[coord]
			var col := body.get_child(0) as CollisionShape3D
			_fill_collision_shape(coord, col, col.shape as HeightMapShape3D)

	# Refresh border normals on adjacent loaded/edited tiles when height edits touch a 1-cell border.
	if recompute_nrm and bounds.size.x > 0 and bounds.size.y > 0:
		var max_gx := grid_size.x * tile_cells
		var max_gz := grid_size.y * tile_cells
		var ex0 := maxi(0, bounds.position.x - 1)
		var ez0 := maxi(0, bounds.position.y - 1)
		var ex1 := mini(max_gx, bounds.end.x)
		var ez1 := mini(max_gz, bounds.end.y)
		var expanded := Rect2i(ex0, ez0, ex1 - ex0 + 1, ez1 - ez0 + 1)
		for n_coord in _tiles_for_grid_bounds(expanded):
			if touched.has(n_coord):
				continue
			var n_tile: Tile = _edited_tiles.get(n_coord, _loaded_tiles.get(n_coord))
			if n_tile != null:
				n_tile.recompute_border_normals(cell_size, _current_grid_height)
				if n_tile.gpu_slot > 0 and _initialized:
					_upload_tile(n_tile, n_tile.gpu_slot)

	if _initialized and bounds.size.x > 0 and bounds.size.y > 0:
		_update_overview_rect(bounds)


## Updates only the overview texels intersecting `bounds` (plus 1-texel normal margin), reading current heights,
## holes, and painted/procedural weights so edits stay consistent even after tiles unload.
func _update_overview_rect(bounds: Rect2i) -> void:
	_finish_overview()
	var total_x := float(grid_size.x * tile_cells)
	var total_z := float(grid_size.y * tile_cells)
	var ox0 := clampi(floori(float(bounds.position.x) / total_x * float(overview_cells)) - 1, 0, overview_cells)
	var oz0 := clampi(floori(float(bounds.position.y) / total_z * float(overview_cells)) - 1, 0, overview_cells)
	var ox1 := clampi(ceili(float(bounds.end.x - 1) / total_x * float(overview_cells)) + 1, 0, overview_cells)
	var oz1 := clampi(ceili(float(bounds.end.y - 1) / total_z * float(overview_cells)) + 1, 0, overview_cells)

	for z in range(oz0, oz1 + 1):
		var gz := float(z) * total_z / float(overview_cells)
		for x in range(ox0, ox1 + 1):
			var gx := float(x) * total_x / float(overview_cells)
			var h := _bilerp_current_height(gx, gz)
			_overview_height_img.set_pixel(x, z, Color(h, 0.0, 0.0, 1.0))

	var step_x := (total_x * cell_size) / float(overview_cells)
	var step_z := (total_z * cell_size) / float(overview_cells)
	for z in range(oz0, oz1 + 1):
		var gz := float(z) * total_z / float(overview_cells)
		var wz := global_position.z + terrain_origin.y + gz * cell_size
		for x in range(ox0, ox1 + 1):
			var gx := float(x) * total_x / float(overview_cells)
			var wx := global_position.x + terrain_origin.x + gx * cell_size
			var hl := _overview_height_img.get_pixel(maxi(x - 1, 0), z).r
			var hr := _overview_height_img.get_pixel(mini(x + 1, overview_cells), z).r
			var hd := _overview_height_img.get_pixel(x, maxi(z - 1, 0)).r
			var hu := _overview_height_img.get_pixel(x, mini(z + 1, overview_cells)).r
			var dx := (hr - hl) / (step_x * (2.0 if x > 0 and x < overview_cells else 1.0))
			var dz := (hu - hd) / (step_z * (2.0 if z > 0 and z < overview_cells else 1.0))
			var n := Vector3(-dx, 1.0, -dz).normalized()
			var hole_a := 1.0 if is_hole(wx, wz) else 0.0
			_overview_normal_img.set_pixel(x, z, Color(n.x * 0.5 + 0.5, n.z * 0.5 + 0.5, 0.0, hole_a))
			if ground_material == null:
				var w := weights_at(wx, wz)
				_overview_wa_img.set_pixel(x, z, Color(w[0], w[1], w[2], w[3]))
				_overview_wb_img.set_pixel(x, z, Color(w[4], w[5], w[6], w[7]))

	_upload_overview()
	_clipmap.update_bounds(_overview_height_img.get_data().to_float32_array(), ox0 - 1, oz0 - 1, ox1, oz1)
	_placed_at = Vector3(NAN, NAN, NAN)


func _rect_to_grid_bounds(rect: Rect2) -> Rect2i:
	var max_gx := grid_size.x * tile_cells
	var max_gz := grid_size.y * tile_cells
	var x0 := ceili((rect.position.x - global_position.x - terrain_origin.x) / cell_size)
	var z0 := ceili((rect.position.y - global_position.z - terrain_origin.y) / cell_size)
	var x1 := floori((rect.end.x - global_position.x - terrain_origin.x) / cell_size)
	var z1 := floori((rect.end.y - global_position.z - terrain_origin.y) / cell_size)
	x0 = clampi(x0, 0, max_gx)
	z0 = clampi(z0, 0, max_gz)
	x1 = clampi(x1, -1, max_gx)
	z1 = clampi(z1, -1, max_gz)
	if x1 < x0 or z1 < z0:
		return Rect2i()
	return Rect2i(x0, z0, x1 - x0 + 1, z1 - z0 + 1)


func _tiles_for_grid_bounds(bounds: Rect2i) -> Array[Vector2i]:
	var gx0 := bounds.position.x
	var gz0 := bounds.position.y
	var gx1 := bounds.end.x - 1
	var gz1 := bounds.end.y - 1
	var tx0 := (gx0 - 1) / tile_cells if (gx0 > 0 and gx0 % tile_cells == 0) else gx0 / tile_cells
	var tz0 := (gz0 - 1) / tile_cells if (gz0 > 0 and gz0 % tile_cells == 0) else gz0 / tile_cells
	var tx1 := mini(grid_size.x - 1, gx1 / tile_cells)
	var tz1 := mini(grid_size.y - 1, gz1 / tile_cells)
	var out: Array[Vector2i] = []
	for tz in range(tz0, tz1 + 1):
		for tx in range(tx0, tx1 + 1):
			out.append(Vector2i(tx, tz))
	return out


func _tile_local_rect(coord: Vector2i, bounds: Rect2i) -> Rect2i:
	var base_gx := coord.x * tile_cells
	var base_gz := coord.y * tile_cells
	var x0 := maxi(0, bounds.position.x - base_gx)
	var z0 := maxi(0, bounds.position.y - base_gz)
	var x1 := mini(tile_cells, bounds.end.x - 1 - base_gx)
	var z1 := mini(tile_cells, bounds.end.y - 1 - base_gz)
	return Rect2i(x0, z0, x1 - x0 + 1, z1 - z0 + 1)


static func _rect_falloff(gx: int, gz: int, bounds: Rect2i, falloff: float) -> float:
	if falloff <= 0.0:
		return 1.0
	var hw := maxf(float(bounds.size.x - 1) * 0.5, 0.5)
	var hh := maxf(float(bounds.size.y - 1) * 0.5, 0.5)
	var cx := float(bounds.position.x) + hw
	var cz := float(bounds.position.y) + hh
	var d := maxf(absf(float(gx) - cx) / hw, absf(float(gz) - cz) / hh)
	var edge := 1.0 - clampf(falloff, 0.0, 1.0)
	if d <= edge:
		return 1.0
	if d >= 1.0:
		return 0.0
	var t := (1.0 - d) / maxf(1.0 - edge, 1e-5)
	return t * t * (3.0 - 2.0 * t)


func _tile_distance(coord: Vector2i, x: float, z: float) -> float:
	var tw := tile_world_size()
	var x0 := terrain_origin.x + float(coord.x) * tw
	var z0 := terrain_origin.y + float(coord.y) * tw
	var dx := maxf(maxf(x0 - x, x - (x0 + tw)), 0.0)
	var dz := maxf(maxf(z0 - z, z - (z0 + tw)), 0.0)
	return sqrt(dx * dx + dz * dz)


func _source_grid_height(gx: int, gz: int) -> float:
	return _eval_source(
		gx, gz, grid_size.x * tile_cells, grid_size.y * tile_cells,
		cell_size, terrain_origin, _height_fn, _imported_heights, _imported_w, _imported_h,
	)


func _current_grid_height(gx: int, gz: int) -> float:
	var cx := clampi(gx, 0, grid_size.x * tile_cells)
	var cz := clampi(gz, 0, grid_size.y * tile_cells)
	var tx := mini(cx / tile_cells, grid_size.x - 1)
	var tz := mini(cz / tile_cells, grid_size.y - 1)
	var coord := Vector2i(tx, tz)
	var tile: Tile = _edited_tiles.get(coord, _loaded_tiles.get(coord))
	if tile != null:
		return tile.heights[(cz - tz * tile_cells) * tile.samples + (cx - tx * tile_cells)]
	return _source_grid_height(cx, cz)


func _bilerp_source_height(fx_all: float, fz_all: float) -> float:
	var max_x := grid_size.x * tile_cells
	var max_z := grid_size.y * tile_cells
	var cx := clampf(fx_all, 0.0, float(max_x))
	var cz := clampf(fz_all, 0.0, float(max_z))
	var x0 := mini(floori(cx), max_x - 1)
	var z0 := mini(floori(cz), max_z - 1)
	var fx := cx - float(x0)
	var fz := cz - float(z0)
	return lerpf(
		lerpf(_source_grid_height(x0, z0), _source_grid_height(x0 + 1, z0), fx),
		lerpf(_source_grid_height(x0, z0 + 1), _source_grid_height(x0 + 1, z0 + 1), fx),
		fz,
	)


func _bilerp_current_height(fx_all: float, fz_all: float) -> float:
	var max_x := grid_size.x * tile_cells
	var max_z := grid_size.y * tile_cells
	var cx := clampf(fx_all, 0.0, float(max_x))
	var cz := clampf(fz_all, 0.0, float(max_z))
	var x0 := mini(floori(cx), max_x - 1)
	var z0 := mini(floori(cz), max_z - 1)
	var fx := cx - float(x0)
	var fz := cz - float(z0)
	return lerpf(
		lerpf(_current_grid_height(x0, z0), _current_grid_height(x0 + 1, z0), fx),
		lerpf(_current_grid_height(x0, z0 + 1), _current_grid_height(x0 + 1, z0 + 1), fx),
		fz,
	)


func _fill_layer_weights(wx: float, wz: float, h: float, ny: float, use_custom: bool) -> void:
	if use_custom:
		var custom := _layer_fn.call(wx, wz, h, ny) as PackedFloat32Array
		for k in MAX_LAYERS:
			_scratch_w[k] = custom[k] if k < custom.size() else 0.0
		return
	_scratch_w = _default_weights(h, ny)


func _write_packed_weights(tile: Tile, offset: int, w: PackedFloat32Array) -> void:
	var sum := 0.0
	for k in MAX_LAYERS:
		sum += maxf(w[k], 0.0)
	var inv := 255.0 / sum if sum > 1e-5 else 0.0
	var total := 0
	var best_k := 0
	var best_v := -1
	for k in MAX_LAYERS:
		var v := clampi(roundi(maxf(w[k], 0.0) * inv), 0, 255)
		_scratch_vals[k] = v
		total += v
		if v > best_v:
			best_v = v
			best_k = k
	if total == 0:
		_scratch_vals[0] = 255
	else:
		_scratch_vals[best_k] = clampi(_scratch_vals[best_k] + (255 - total), 0, 255)
	for k in 4:
		tile.weights_a[offset + k] = _scratch_vals[k]
		tile.weights_b[offset + k] = _scratch_vals[k + 4]


func _pop_free_slot() -> int:
	_free_slot_top -= 1
	return _free_slots[_free_slot_top]


func _push_free_slot(slot: int) -> void:
	_free_slots[_free_slot_top] = slot
	_free_slot_top += 1


func _ensure_default_layer_textures() -> void:
	if _default_albedo_array != null:
		return
	var palette := [
		Color(0.24, 0.36, 0.16),  # 0 grass
		Color(0.34, 0.25, 0.17),  # 1 dirt
		Color(0.62, 0.54, 0.38),  # 2 sand
		Color(0.42, 0.40, 0.37),  # 3 gravel
		Color(0.32, 0.33, 0.35),  # 4 cliff rock
		Color(0.16, 0.29, 0.14),  # 5 moss
		Color(0.84, 0.87, 0.90),  # 6 snow
		Color(0.20, 0.16, 0.12),  # 7 wet mud
	]
	var roughs := [0.88, 0.92, 0.86, 0.90, 0.82, 0.85, 0.65, 0.42]
	var albs: Array[Image] = []
	var dets: Array[Image] = []
	var s := DEFAULT_LAYER_TEX_SIZE
	for layer in MAX_LAYERS:
		var a_img := Image.create_empty(s, s, false, Image.FORMAT_RGBA8)
		var d_img := Image.create_empty(s, s, false, Image.FORMAT_RGBA8)
		var base: Color = palette[layer]
		var r_base: float = roughs[layer]
		for y in s:
			for x in s:
				var fx := float(x) / float(s) * TAU
				var fy := float(y) / float(s) * TAU
				var n := 0.5 + 0.28 * sin(fx * 3.0 + float(layer) * 1.7) * cos(fy * 3.0 - float(layer))
				n += 0.16 * sin(fx * 7.0 - fy * 5.0 + float(layer) * 2.3)
				if layer == 4:
					n = 0.5 + 0.38 * sin(fy * 5.0 + 0.4 * sin(fx * 2.0))
				n = clampf(n, 0.0, 1.0)
				var shade := 0.84 + 0.32 * n
				a_img.set_pixel(x, y, Color(
					clampf(base.r * shade, 0.0, 1.0),
					clampf(base.g * shade, 0.0, 1.0),
					clampf(base.b * shade, 0.0, 1.0),
					1.0,
				))
				d_img.set_pixel(x, y, Color(n, clampf(r_base + (0.5 - n) * 0.15, 0.1, 1.0), 0.5, 1.0))
		a_img.generate_mipmaps()
		d_img.generate_mipmaps()
		albs.append(a_img)
		dets.append(d_img)
	_default_albedo_array = Texture2DArray.new()
	_default_albedo_array.create_from_images(albs)
	_default_detail_array = Texture2DArray.new()
	_default_detail_array.create_from_images(dets)
