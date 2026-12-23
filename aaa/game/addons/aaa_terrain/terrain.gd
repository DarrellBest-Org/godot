@tool
class_name AaaTerrain
extends Node3D
## Height-field terrain rendered by a geometry clipmap with distance-based tile streaming, localized `HeightMapShape3D`
## collision, holes, up to 8 height-blended material layers with triplanar cliff projection, 16-bit PNG / EXR height
## import, and rectangle-scoped undoable editing.
##
## Efficiency & budgets:
## - No autoload; zero per-frame work when `auto_follow_camera` is false or when the camera and tracked bodies are still.
## - One shared `patch_cells x patch_cells` grid mesh in one `MultiMeshInstance3D` (1 draw call regardless of world
##   size; `<= 80,000` triangles for 8 levels covering 4 x 4 km from any corner).
## - Fixed-size `Texture2DArray` slot pool (`max_gpu_slots` layers, ~34 MB at 128 slots of `129 x 129`) plus a pooled
##   tile cache so steady-state driving performs zero per-frame tile/image allocations.
## - Tile streaming obeys `tile_budget_per_frame` loads and unloads per step with `unload_radius > load_radius` hysteresis.
## - Collision `HeightMapShape3D` tiles exist only within `collision_radius` metres of registered `collision_bodies`.

enum StampMode { ADD, REPLACE, MAX }

const SHADER := preload("res://addons/aaa_terrain/shaders/terrain.gdshader")
const Clipmap := preload("res://addons/aaa_terrain/terrain_clipmap.gd")
const Tile := preload("res://addons/aaa_terrain/terrain_tile.gd")

const OVERVIEW_CELLS := 128
const MAX_LAYERS := 8
const DEFAULT_LAYER_TEX_SIZE := 64

## Number of tiles along X and Z (`32 x 32` tiles of `128 m` = `4096 x 4096 m`).
@export var grid_size := Vector2i(32, 32)
## Grid cells per tile side (`tile_cells + 1` vertices per side with duplicated borders).
@export var tile_cells := 128
## World metres per finest grid cell.
@export_range(0.1, 16.0, 0.1, "suffix:m") var cell_size := 1.0
## Quads per side of the single shared clipmap patch mesh (must be even).
@export var patch_cells := 8
## Terrain-local XZ coordinate of the west-north corner `(0, 0)` in metres.
@export var terrain_origin := Vector2.ZERO
## Tile streaming load radius from the camera in metres.
@export_range(64.0, 4096.0, 16.0, "suffix:m") var load_radius := 450.0
## Tile streaming unload radius from the camera in metres (keep > `load_radius` for hysteresis).
@export_range(96.0, 4608.0, 16.0, "suffix:m") var unload_radius := 580.0
## Maximum tiles loaded and maximum tiles unloaded in a single frame.
@export_range(1, 16) var tile_budget_per_frame := 2
## Layers in the GPU `Texture2DArray` pool (bounds VRAM independently of terrain size).
@export_range(16, 255) var max_gpu_slots := 112
## Distance in metres around each tracked collision body where `HeightMapShape3D` tiles stay active.
@export_range(16.0, 512.0, 8.0, "suffix:m") var collision_radius := 128.0
## Expected vertical height bounds in metres, used for `MultiMesh.custom_aabb`.
@export var height_range := Vector2(-200.0, 600.0)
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
var _mesh_instance: MultiMeshInstance3D
var _multimesh: MultiMesh
var _material: ShaderMaterial
var _levels := 8
var _initialized := false

var _page_image: Image
var _page_texture: ImageTexture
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

var _height_fn: Callable
var _layer_fn: Callable
var _imported_heights := PackedFloat32Array()
var _imported_w := 0
var _imported_h := 0

var _collision_bodies: Array[Node3D] = []
var _collision_root: Node3D
var _collision_nodes: Dictionary = {}  # Vector2i -> StaticBody3D
var _last_body_cells: PackedInt32Array = PackedInt32Array()

var _last_cam_xz := Vector2(NAN, NAN)
var _stream_settled := false
var _scratch_unload: Array[Vector2i] = []
var _scratch_best_coords: Array[Vector2i] = []
var _scratch_best_scores := PackedFloat64Array()
var _scratch_col_keep: Dictionary = {}
var _scratch_col_drop: Array[Vector2i] = []
var _total_loads := 0
var _total_unloads := 0
var _peak_loaded := 0
var _peak_loads_in_frame := 0
var _peak_unloads_in_frame := 0


func _ready() -> void:
	ensure_initialized()
	set_process(auto_follow_camera)


func _process(delta: float) -> void:
	if not auto_follow_camera:
		return
	var viewport := get_viewport()
	if viewport == null:
		return
	var cam := viewport.get_camera_3d()
	if cam == null:
		return
	step(cam.global_position, delta)


## World width and depth of the entire height field in metres.
func terrain_size_m() -> Vector2:
	return Vector2(float(grid_size.x * tile_cells) * cell_size, float(grid_size.y * tile_cells) * cell_size)


## Width of one tile in metres.
func tile_world_size() -> float:
	return float(tile_cells) * cell_size


## Sets a procedural height generator `height_fn(x_m, z_m) -> float` and optional material layer generator
## `layer_fn(x_m, z_m, height_m, slope_ny) -> PackedFloat32Array` (8 weights), then rebuilds the coarse overview.
func set_generator(height_fn: Callable, layer_fn: Callable = Callable()) -> void:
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
		push_error("AaaTerrain.import_height_image: %s" % String(decoded.get("error", "unknown error")))
		return ERR_CANT_OPEN
	_imported_w = int(decoded["width"])
	_imported_h = int(decoded["height"])
	_imported_heights = decoded["heights"] as PackedFloat32Array
	_height_fn = Callable()
	cell_size = maxf(cell_size_m, 0.01)
	grid_size = Vector2i(
		maxi(1, ceili(float(maxi(_imported_w - 1, 1)) / float(tile_cells))),
		maxi(1, ceili(float(maxi(_imported_h - 1, 1)) / float(tile_cells))),
	)
	reset_tiles()
	_initialized = false
	ensure_initialized()
	return OK


## Registers a body near which `HeightMapShape3D` collision tiles will be maintained.
func add_collision_body(body: Node3D) -> void:
	if body != null and not _collision_bodies.has(body):
		_collision_bodies.append(body)
		_last_body_cells.clear()


## Unregisters a collision body; unused collision tiles drop on the next `step()` (or immediately via `update_collision()`).
func remove_collision_body(body: Node3D) -> void:
	var idx := _collision_bodies.find(body)
	if idx >= 0:
		_collision_bodies.remove_at(idx)
		_last_body_cells.clear()
		if _collision_bodies.is_empty():
			_clear_all_collision()


## Initializes clipmap mesh, GPU texture arrays, page table, and overview maps. Safe to call repeatedly.
func ensure_initialized() -> void:
	if _initialized:
		return
	patch_cells = maxi(2, (patch_cells / 2) * 2)
	var size_m := terrain_size_m()
	var extent := maxf(size_m.x, size_m.y)
	_levels = Clipmap.required_levels(extent, cell_size, patch_cells)
	_clipmap.configure(_levels, patch_cells, cell_size)

	var max_inst := Clipmap.max_instances(_levels)
	_multimesh = MultiMesh.new()
	_multimesh.transform_format = MultiMesh.TRANSFORM_3D
	_multimesh.use_custom_data = true
	_multimesh.mesh = Clipmap.build_patch_mesh(patch_cells)
	_multimesh.instance_count = max_inst
	_multimesh.visible_instance_count = 0
	for i in max_inst:
		_multimesh.set_instance_transform(i, Transform3D.IDENTITY)
		_multimesh.set_instance_custom_data(i, Color(0.0, 0.0, cell_size, 0.0))
	_multimesh.custom_aabb = AABB(
		Vector3(terrain_origin.x, height_range.x, terrain_origin.y),
		Vector3(size_m.x, height_range.y - height_range.x, size_m.y),
	)

	if _mesh_instance == null:
		_mesh_instance = MultiMeshInstance3D.new()
		_mesh_instance.name = "ClipmapMesh"
		add_child(_mesh_instance)
	_mesh_instance.multimesh = _multimesh

	if _collision_root == null:
		_collision_root = Node3D.new()
		_collision_root.name = "CollisionTiles"
		add_child(_collision_root)

	_allocate_gpu_pool()
	_setup_material()
	_mesh_instance.material_override = _material
	_initialized = true
	rebuild_overview()


## Drops all resident GPU tiles, dirty tile edits, and collision bodies cleanly.
func reset_tiles() -> void:
	for coord: Vector2i in _loaded_tiles.keys():
		var tile: Tile = _loaded_tiles[coord]
		if tile.gpu_slot > 0:
			_push_free_slot(tile.gpu_slot)
			tile.gpu_slot = 0
		if not tile.dirty:
			_tile_pool.append(tile)
	_loaded_tiles.clear()
	_edited_tiles.clear()
	_clear_all_collision()
	if _page_image != null:
		_page_image.fill(Color(0.0, 0.0, 0.0, 1.0))
		_page_texture.update(_page_image)
	_last_cam_xz = Vector2(NAN, NAN)
	_stream_settled = false
	_total_loads = 0
	_total_unloads = 0
	_peak_loaded = 0
	_peak_loads_in_frame = 0
	_peak_unloads_in_frame = 0


## Advances clipmap snapping, budgeted tile streaming, and localized collision for one frame.
## Returns a small dictionary of frame activity; returns immediately when nothing moved and streaming is settled.
func step(camera_world: Vector3, dt: float = 0.0) -> Dictionary:
	ensure_initialized()
	var cam_local := camera_world - global_position
	var cam_xz := Vector2(cam_local.x, cam_local.z)
	var cam_moved := is_nan(_last_cam_xz.x) or cam_xz != _last_cam_xz
	var bodies_moved := _check_collision_bodies_moved()

	if not cam_moved and _stream_settled and not bodies_moved:
		return {"idle": true, "loads": 0, "unloads": 0, "clipmap_updated": false}

	var vx := 0.0
	var vz := 0.0
	if dt > 1e-4 and not is_nan(_last_cam_xz.x):
		vx = (cam_xz.x - _last_cam_xz.x) / dt
		vz = (cam_xz.y - _last_cam_xz.y) / dt

	_last_cam_xz = cam_xz
	var clipmap_updated := false
	if cam_moved:
		_material.set_shader_parameter(&"camera_local_xz", cam_xz)
		clipmap_updated = _clipmap.update_multimesh(_multimesh, cam_xz, terrain_origin, terrain_size_m())

	var stream_res := _step_streaming(cam_xz, vx, vz)
	if bodies_moved:
		update_collision()

	return {
		"idle": false,
		"loads": stream_res.x,
		"unloads": stream_res.y,
		"clipmap_updated": clipmap_updated,
	}


## Updates `HeightMapShape3D` collision tiles strictly within `collision_radius` of registered `collision_bodies`.
func update_collision() -> void:
	if _collision_bodies.is_empty():
		_clear_all_collision()
		return
	var tw := tile_world_size()
	var unload_r := collision_radius + tw * 0.5
	_scratch_col_keep.clear()
	var gx_max := grid_size.x - 1
	var gz_max := grid_size.y - 1

	for body in _collision_bodies:
		if not is_instance_valid(body):
			continue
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
				if _tile_distance(coord, bx, bz) <= collision_radius:
					_scratch_col_keep[coord] = true
					if not _collision_nodes.has(coord):
						_create_collision_tile(coord)

	_scratch_col_drop.clear()
	for coord: Vector2i in _collision_nodes:
		if _scratch_col_keep.has(coord):
			continue
		var keep := false
		for body in _collision_bodies:
			if not is_instance_valid(body):
				continue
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
	var tile: Tile = _loaded_tiles.get(coord, _edited_tiles.get(coord))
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
	var tile: Tile = _loaded_tiles.get(coord, _edited_tiles.get(coord))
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
	var tile: Tile = _loaded_tiles.get(coord, _edited_tiles.get(coord))
	if tile == null:
		return false
	return tile.sample_hole_local((lx - float(tx) * tw) / cell_size, (lz - float(tz) * tw) / cell_size) > 0.5


## Returns the 8 material layer weights (summing to ~1.0) at world `(x, z)`.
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
	var tile: Tile = _loaded_tiles.get(coord, _edited_tiles.get(coord))
	if tile == null:
		return out
	var cx := clampi(roundi((lx - float(tx) * tw) / cell_size), 0, tile_cells)
	var cz := clampi(roundi((lz - float(tz) * tw) / cell_size), 0, tile_cells)
	var o := (cz * tile.samples + cx) * 4
	for k in 4:
		out[k] = float(tile.weights_a[o + k]) / 255.0
		out[k + 4] = float(tile.weights_b[o + k]) / 255.0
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
	var buf_b := PackedFloat32Array()
	buf_a.resize(gw * gh)
	buf_b.resize(gw * gh)
	for j in gh:
		for i in gw:
			buf_a[j * gw + i] = _current_grid_height(gx0 + i, gz0 + j)
	buf_b = buf_a.duplicate()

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
	_finalize_tiles(touched, true, true)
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

	var w_arr := PackedFloat32Array()
	w_arr.resize(MAX_LAYERS)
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
					w_arr[k] = float(tile.weights_a[o + k]) / 255.0
					w_arr[k + 4] = float(tile.weights_b[o + k]) / 255.0
				var new_w := clampf(lerpf(w_arr[layer], target, mask), 0.0, 1.0)
				var old_other := 0.0
				for k in MAX_LAYERS:
					if k != layer:
						old_other += w_arr[k]
				var rem := 1.0 - new_w
				w_arr[layer] = new_w
				if old_other > 1e-5:
					var scale_other := rem / old_other
					for k in MAX_LAYERS:
						if k != layer:
							w_arr[k] *= scale_other
				else:
					var fallback := 0 if layer != 0 else 1
					for k in MAX_LAYERS:
						if k != layer:
							w_arr[k] = rem if k == fallback else 0.0
				_write_packed_weights(tile, o, w_arr)
	_finalize_tiles(touched, false, false)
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
	_finalize_tiles(touched, false, true)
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
	_finalize_tiles(touched, has_heights, has_heights or has_holes)


## Rebuilds the low-resolution global overview textures (used for distant unloaded tiles).
func rebuild_overview() -> void:
	if not _initialized:
		return
	var ov_s := OVERVIEW_CELLS + 1
	var total_x := float(grid_size.x * tile_cells)
	var total_z := float(grid_size.y * tile_cells)
	var ov_heights := PackedFloat32Array()
	ov_heights.resize(ov_s * ov_s)
	var ov_nh := PackedByteArray()
	ov_nh.resize(ov_s * ov_s * 4)
	var ov_wa := PackedByteArray()
	ov_wa.resize(ov_s * ov_s * 4)
	var ov_wb := PackedByteArray()
	ov_wb.resize(ov_s * ov_s * 4)

	for z in ov_s:
		var gz := float(z) * total_z / float(OVERVIEW_CELLS)
		for x in ov_s:
			var gx := float(x) * total_x / float(OVERVIEW_CELLS)
			ov_heights[z * ov_s + x] = _bilerp_current_height(gx, gz)

	var step_x := (total_x * cell_size) / float(OVERVIEW_CELLS)
	var step_z := (total_z * cell_size) / float(OVERVIEW_CELLS)
	var use_custom_layers := _layer_fn.is_valid()
	for z in ov_s:
		var gz := float(z) * total_z / float(OVERVIEW_CELLS)
		for x in ov_s:
			var gx := float(x) * total_x / float(OVERVIEW_CELLS)
			var hl := ov_heights[z * ov_s + maxi(x - 1, 0)]
			var hr := ov_heights[z * ov_s + mini(x + 1, OVERVIEW_CELLS)]
			var hd := ov_heights[maxi(z - 1, 0) * ov_s + x]
			var hu := ov_heights[mini(z + 1, OVERVIEW_CELLS) * ov_s + x]
			var dx := (hr - hl) / (step_x * (2.0 if x > 0 and x < OVERVIEW_CELLS else 1.0))
			var dz := (hu - hd) / (step_z * (2.0 if z > 0 and z < OVERVIEW_CELLS else 1.0))
			var n := Vector3(-dx, 1.0, -dz).normalized()
			var o := (z * ov_s + x) * 4
			ov_nh[o] = clampi(roundi((n.x * 0.5 + 0.5) * 255.0), 0, 255)
			ov_nh[o + 1] = clampi(roundi((n.z * 0.5 + 0.5) * 255.0), 0, 255)
			ov_nh[o + 2] = 0
			ov_nh[o + 3] = 255 if is_hole(global_position.x + terrain_origin.x + gx * cell_size, global_position.z + terrain_origin.y + gz * cell_size) else 0
			_fill_layer_weights(terrain_origin.x + gx * cell_size, terrain_origin.y + gz * cell_size, ov_heights[z * ov_s + x], n.y, use_custom_layers)
			for k in 4:
				ov_wa[o + k] = clampi(roundi(_scratch_w[k] * 255.0), 0, 255)
				ov_wb[o + k] = clampi(roundi(_scratch_w[k + 4] * 255.0), 0, 255)

	_overview_height_img.set_data(ov_s, ov_s, false, Image.FORMAT_RF, ov_heights.to_byte_array())
	_overview_normal_img.set_data(ov_s, ov_s, false, Image.FORMAT_RGBA8, ov_nh)
	_overview_wa_img.set_data(ov_s, ov_s, false, Image.FORMAT_RGBA8, ov_wa)
	_overview_wb_img.set_data(ov_s, ov_s, false, Image.FORMAT_RGBA8, ov_wb)
	_overview_height_tex.update(_overview_height_img)
	_overview_normal_tex.update(_overview_normal_img)
	_overview_wa_tex.update(_overview_wa_img)
	_overview_wb_tex.update(_overview_wb_img)


## Current draw-call, geometry, streaming, collision, and memory statistics.
func stats() -> Dictionary:
	var s := tile_cells + 1
	var bytes_per_tile := s * s * 16  # 4 B height + 4 B normal/hole + 8 B weights
	var cpu_tiles := _loaded_tiles.size() + _tile_pool.size()
	for coord: Vector2i in _edited_tiles:
		if not _loaded_tiles.has(coord):
			cpu_tiles += 1
	var gpu_pool_bytes := (max_gpu_slots + 1) * bytes_per_tile
	var overview_bytes := (OVERVIEW_CELLS + 1) * (OVERVIEW_CELLS + 1) * 16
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


func _allocate_gpu_pool() -> void:
	var s := tile_cells + 1
	var layers := max_gpu_slots + 1  # slot 0 reserved for "not resident"
	_free_slots.resize(max_gpu_slots)
	for i in max_gpu_slots:
		_free_slots[i] = max_gpu_slots - i
	_free_slot_top = max_gpu_slots

	_page_image = Image.create_empty(grid_size.x, grid_size.y, false, Image.FORMAT_RF)
	_page_image.fill(Color(0.0, 0.0, 0.0, 1.0))
	_page_texture = ImageTexture.create_from_image(_page_image)

	_height_array = _make_empty_array(s, layers, Image.FORMAT_RF, Color(0.0, 0.0, 0.0, 1.0))
	_normal_hole_array = _make_empty_array(s, layers, Image.FORMAT_RGBA8, Color(0.5, 0.5, 0.0, 0.0))
	_weight_a_array = _make_empty_array(s, layers, Image.FORMAT_RGBA8, Color(1.0, 0.0, 0.0, 0.0))
	_weight_b_array = _make_empty_array(s, layers, Image.FORMAT_RGBA8, Color(0.0, 0.0, 0.0, 0.0))

	_scratch_height_img = Image.create_empty(s, s, false, Image.FORMAT_RF)
	_scratch_normal_img = Image.create_empty(s, s, false, Image.FORMAT_RGBA8)
	_scratch_wa_img = Image.create_empty(s, s, false, Image.FORMAT_RGBA8)
	_scratch_wb_img = Image.create_empty(s, s, false, Image.FORMAT_RGBA8)

	var ov_s := OVERVIEW_CELLS + 1
	_overview_height_img = Image.create_empty(ov_s, ov_s, false, Image.FORMAT_RF)
	_overview_normal_img = Image.create_empty(ov_s, ov_s, false, Image.FORMAT_RGBA8)
	_overview_wa_img = Image.create_empty(ov_s, ov_s, false, Image.FORMAT_RGBA8)
	_overview_wb_img = Image.create_empty(ov_s, ov_s, false, Image.FORMAT_RGBA8)
	_overview_height_tex = ImageTexture.create_from_image(_overview_height_img)
	_overview_normal_tex = ImageTexture.create_from_image(_overview_normal_img)
	_overview_wa_tex = ImageTexture.create_from_image(_overview_wa_img)
	_overview_wb_tex = ImageTexture.create_from_image(_overview_wb_img)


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
	_ensure_default_layer_textures()
	_material = ShaderMaterial.new()
	_material.shader = SHADER
	_material.set_shader_parameter(&"terrain_origin", terrain_origin)
	_material.set_shader_parameter(&"terrain_size", terrain_size_m())
	_material.set_shader_parameter(&"grid_size", grid_size)
	_material.set_shader_parameter(&"tile_cells", tile_cells)
	_material.set_shader_parameter(&"patch_cells", patch_cells)
	_material.set_shader_parameter(&"cell_size", cell_size)
	_material.set_shader_parameter(&"overview_cells", OVERVIEW_CELLS)
	_material.set_shader_parameter(&"page_table", _page_texture)
	_material.set_shader_parameter(&"height_array", _height_array)
	_material.set_shader_parameter(&"normal_hole_array", _normal_hole_array)
	_material.set_shader_parameter(&"weight_a_array", _weight_a_array)
	_material.set_shader_parameter(&"weight_b_array", _weight_b_array)
	_material.set_shader_parameter(&"overview_height", _overview_height_tex)
	_material.set_shader_parameter(&"overview_normal_hole", _overview_normal_tex)
	_material.set_shader_parameter(&"overview_weight_a", _overview_wa_tex)
	_material.set_shader_parameter(&"overview_weight_b", _overview_wb_tex)
	_material.set_shader_parameter(&"layer_albedo", _default_albedo_array)
	_material.set_shader_parameter(&"layer_detail", _default_detail_array)


func _step_streaming(cam_xz: Vector2, vx: float, vz: float) -> Vector2i:
	var budget := maxi(tile_budget_per_frame, 1)
	var eff_unload := maxf(unload_radius, load_radius + tile_world_size() * 0.25)
	var unloads := 0
	var page_dirty := false

	_scratch_unload.clear()
	for coord: Vector2i in _loaded_tiles:
		if _tile_distance(coord, cam_xz.x, cam_xz.y) > eff_unload:
			_scratch_unload.append(coord)

	while unloads < budget and not _scratch_unload.is_empty():
		var far_i := 0
		var far_d := _tile_distance(_scratch_unload[0], cam_xz.x, cam_xz.y)
		for i in range(1, _scratch_unload.size()):
			var d := _tile_distance(_scratch_unload[i], cam_xz.x, cam_xz.y)
			if d > far_d:
				far_d = d
				far_i = i
		var coord := _scratch_unload[far_i]
		_scratch_unload[far_i] = _scratch_unload[_scratch_unload.size() - 1]
		_scratch_unload.pop_back()
		var tile: Tile = _loaded_tiles[coord]
		_loaded_tiles.erase(coord)
		if tile.gpu_slot > 0:
			_push_free_slot(tile.gpu_slot)
			tile.gpu_slot = 0
		_page_image.set_pixel(coord.x, coord.y, Color(0.0, 0.0, 0.0, 1.0))
		page_dirty = true
		if not tile.dirty:
			_tile_pool.append(tile)
		unloads += 1
		_total_unloads += 1

	var tw := tile_world_size()
	var tx0 := clampi(floori((cam_xz.x - load_radius - terrain_origin.x) / tw), 0, grid_size.x - 1)
	var tx1 := clampi(floori((cam_xz.x + load_radius - terrain_origin.x) / tw), 0, grid_size.x - 1)
	var tz0 := clampi(floori((cam_xz.y - load_radius - terrain_origin.y) / tw), 0, grid_size.y - 1)
	var tz1 := clampi(floori((cam_xz.y + load_radius - terrain_origin.y) / tw), 0, grid_size.y - 1)

	_scratch_best_coords.clear()
	_scratch_best_scores.resize(0)
	var more_to_load := false
	for tz in range(tz0, tz1 + 1):
		for tx in range(tx0, tx1 + 1):
			var coord := Vector2i(tx, tz)
			if _loaded_tiles.has(coord):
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

	var loads := 0
	for coord in _scratch_best_coords:
		if _free_slot_top <= 0:
			break
		var slot := _pop_free_slot()
		var tile: Tile = _edited_tiles.get(coord)
		if tile == null:
			tile = _acquire_tile(coord)
			_populate_tile(tile)
		tile.gpu_slot = slot
		_upload_tile(tile, slot)
		_loaded_tiles[coord] = tile
		_page_image.set_pixel(coord.x, coord.y, Color(float(slot), 0.0, 0.0, 1.0))
		page_dirty = true
		loads += 1
		_total_loads += 1

	if page_dirty:
		_page_texture.update(_page_image)

	_peak_loaded = maxi(_peak_loaded, _loaded_tiles.size())
	_peak_loads_in_frame = maxi(_peak_loads_in_frame, loads)
	_peak_unloads_in_frame = maxi(_peak_unloads_in_frame, unloads)
	_stream_settled = _scratch_unload.is_empty() and not more_to_load and loads == 0 and unloads == 0
	return Vector2i(loads, unloads)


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


func _populate_tile(tile: Tile) -> void:
	var gx0 := tile.coord.x * tile_cells
	var gz0 := tile.coord.y * tile_cells
	var s := tile.samples
	if not _height_fn.is_valid() and _imported_heights.is_empty():
		tile.fill_flat(0.0)
		return
	for lz in s:
		var row := lz * s
		var gz := gz0 + lz
		for lx in s:
			tile.heights[row + lx] = _source_grid_height(gx0 + lx, gz)
	for i in s * s:
		tile.normals_holes[i * 4 + 3] = 0
	tile.recompute_normals(cell_size, _source_grid_height)
	var ox := terrain_origin.x + float(gx0) * cell_size
	var oz := terrain_origin.y + float(gz0) * cell_size
	var use_custom_layers := _layer_fn.is_valid()
	for lz in s:
		var row := lz * s
		var wz := oz + float(lz) * cell_size
		for lx in s:
			var o := (row + lx) * 4
			var nx := (float(tile.normals_holes[o]) / 255.0) * 2.0 - 1.0
			var nz := (float(tile.normals_holes[o + 1]) / 255.0) * 2.0 - 1.0
			var ny := sqrt(maxf(1.0 - nx * nx - nz * nz, 0.001))
			_fill_layer_weights(ox + float(lx) * cell_size, wz, tile.heights[row + lx], ny, use_custom_layers)
			_write_packed_weights(tile, o, _scratch_w)


func _upload_tile(tile: Tile, slot: int) -> void:
	var s := tile.samples
	_scratch_height_img.set_data(s, s, false, Image.FORMAT_RF, tile.heights.to_byte_array())
	_scratch_normal_img.set_data(s, s, false, Image.FORMAT_RGBA8, tile.normals_holes)
	_scratch_wa_img.set_data(s, s, false, Image.FORMAT_RGBA8, tile.weights_a)
	_scratch_wb_img.set_data(s, s, false, Image.FORMAT_RGBA8, tile.weights_b)
	_height_array.update_layer(_scratch_height_img, slot)
	_normal_hole_array.update_layer(_scratch_normal_img, slot)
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
	shape.map_width = tile_cells + 1
	shape.map_depth = tile_cells + 1
	_fill_collision_shape(coord, shape)
	col.shape = shape
	body.add_child(col)
	_collision_root.add_child(body)
	_collision_nodes[coord] = body


func _fill_collision_shape(coord: Vector2i, shape: HeightMapShape3D) -> void:
	var s := tile_cells + 1
	var data := PackedFloat32Array()
	data.resize(s * s)
	var tile: Tile = _loaded_tiles.get(coord, _edited_tiles.get(coord))
	if tile != null:
		for i in s * s:
			data[i] = NAN if tile.normals_holes[i * 4 + 3] >= 128 else tile.heights[i]
	else:
		var gx0 := coord.x * tile_cells
		var gz0 := coord.y * tile_cells
		for lz in s:
			var row := lz * s
			for lx in s:
				data[row + lx] = _source_grid_height(gx0 + lx, gz0 + lz)
	shape.map_data = data


func _clear_all_collision() -> void:
	for coord: Vector2i in _collision_nodes.keys():
		var node: StaticBody3D = _collision_nodes[coord]
		if _collision_root != null and node.get_parent() == _collision_root:
			_collision_root.remove_child(node)
		node.free()
	_collision_nodes.clear()


func _check_collision_bodies_moved() -> bool:
	var n := _collision_bodies.size()
	if n == 0:
		return not _collision_nodes.is_empty()
	if _last_body_cells.size() != n * 2:
		_last_body_cells.resize(n * 2)
		for i in n:
			var lp := _collision_bodies[i].global_position - global_position
			_last_body_cells[i * 2] = floori(lp.x / 8.0)
			_last_body_cells[i * 2 + 1] = floori(lp.z / 8.0)
		return true
	var moved := false
	for i in n:
		if not is_instance_valid(_collision_bodies[i]):
			continue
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
	_finalize_tiles(touched, true, true)
	return undo


func _ensure_editable_tile(coord: Vector2i) -> Tile:
	var tile: Tile = _edited_tiles.get(coord)
	if tile != null:
		return tile
	tile = _loaded_tiles.get(coord)
	if tile == null:
		tile = _acquire_tile(coord)
		_populate_tile(tile)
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


func _finalize_tiles(touched: Array[Vector2i], recompute_nrm: bool, update_col: bool) -> void:
	for coord in touched:
		var tile: Tile = _edited_tiles[coord]
		if recompute_nrm:
			tile.recompute_normals(cell_size, _current_grid_height)
		if tile.gpu_slot > 0 and _initialized:
			_upload_tile(tile, tile.gpu_slot)
		if update_col and _collision_nodes.has(coord):
			var body: StaticBody3D = _collision_nodes[coord]
			var col := body.get_child(0) as CollisionShape3D
			_fill_collision_shape(coord, col.shape as HeightMapShape3D)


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
	var cx := clampi(gx, 0, grid_size.x * tile_cells)
	var cz := clampi(gz, 0, grid_size.y * tile_cells)
	if not _imported_heights.is_empty():
		var ix := mini(cx, _imported_w - 1)
		var iz := mini(cz, _imported_h - 1)
		return _imported_heights[iz * _imported_w + ix]
	if _height_fn.is_valid():
		return float(_height_fn.call(terrain_origin.x + float(cx) * cell_size, terrain_origin.y + float(cz) * cell_size))
	return 0.0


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
	# Default slope/altitude blend across grass (0), dirt (1), rock (4), snow (6) with zero allocations.
	var rock := clampf((0.86 - ny) / 0.24, 0.0, 1.0)
	var snow := clampf((h - 55.0) / 25.0, 0.0, 1.0) * (1.0 - rock * 0.7)
	var rem := maxf(1.0 - rock - snow, 0.0)
	var dirt := clampf((h - 25.0) / 30.0, 0.0, 1.0) * rem
	_scratch_w[0] = rem - dirt
	_scratch_w[1] = dirt
	_scratch_w[2] = 0.0
	_scratch_w[3] = 0.0
	_scratch_w[4] = rock
	_scratch_w[5] = 0.0
	_scratch_w[6] = snow
	_scratch_w[7] = 0.0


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
