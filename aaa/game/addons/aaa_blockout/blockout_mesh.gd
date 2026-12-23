class_name AaaBlockoutMesh
extends RefCounted
## Pure level-blockout solid mesh engine with no editor dependencies.
##
## Stores a set of interior-disjoint closed convex cells (boxes, rooms, stairs, ramps, extruded or clipped solids)
## and resolves their exposed boundary into a single closed, outward-wound (Godot CW) 2-manifold with zero internal
## faces and zero T-junctions. World-scale metre UVs (1 UV unit = 1 m) are computed per planar face; lightmap UV2
## charts are packed deterministically into [0, 1]^2 with uniform texel density and non-overlapping gutters.

const TAG_WALL := 0
const TAG_FLOOR := 1
const TAG_CEILING := 2
const TAG_STAIRS := 3
const TAG_RAMP := 4
const TAG_CUT := 5
const TAG_SOLID := 6

const MAGIC := "AAAB"
const FORMAT_VERSION := 1
const SNAP_EPS := 1e-4
const COLLINEAR_EPS := 2e-5
const AREA_EPS := 1e-6
const MIN_DIM := 0.02
const MIN_VOL := 1e-5
const POS_QUANT := 10000.0
const MAX_COORD := 100000.0
const EDGE_HASH_CELL := 0.01
const MAX_CELLS := 16384
const MAX_VERTS_PER_CELL := 4096
const MAX_FACES_PER_CELL := 2048

## Optional grid snap step in metres (0.0 disables snapping).
var grid_snap := 0.0
## Maximum undo snapshots kept in history.
var max_undo := 64

var _cells: Array[Dictionary] = []
var _exposed: Array[Dictionary] = []
var _dirty := true
var _cache_ready := false
var _dirty_cell_idx := -1
var _dirty_old_cell: Dictionary = {}
var _bucket_meta := {}
var _bucket_faces := {}
var _bucket_raw := {}
var _bucket_aabb := {}
var _bucket_stitched := {}
var _bucket_mesh := {}
var _bucket_one_sided := {}
var _ordered_bucket_keys: Array[Vector4i] = []
var _cell_face_keys: Array[Array] = []
var _tri_data_cache: Dictionary = {}
var _undo_stack: Array[PackedByteArray] = []
var _redo_stack: Array[PackedByteArray] = []


## Removes all geometry and marks the mesh dirty (does not touch undo history unless `clear_history()` is called).
func clear() -> void:
	_cells.clear()
	_exposed.clear()
	_invalidate_full()


## Clears undo and redo stacks.
func clear_history() -> void:
	_undo_stack.clear()
	_redo_stack.clear()


## Number of convex cells currently stored.
func cell_count() -> int:
	return _cells.size()


## Number of exposed manifold faces after removing touching internal faces.
func face_count() -> int:
	_ensure_exposed()
	return _exposed.size()


## Returns the exposed manifold polygons (each with `verts`, `normal`, `d`, `tag`, `cell`, `local_face`, `centroid`).
func get_exposed_faces() -> Array[Dictionary]:
	_ensure_exposed()
	return _exposed


## Axis-aligned bounding box enclosing all solid geometry (empty AABB when no cells exist).
func get_bounds() -> AABB:
	if _cells.is_empty():
		return AABB()
	var box: AABB = _cells[0]["aabb"]
	for ci in range(1, _cells.size()):
		box = box.merge(_cells[ci]["aabb"] as AABB)
	return box


## Snaps a scalar value to `grid_snap` when `grid_snap > 0.0`.
func snap_value(value: float) -> float:
	if grid_snap > 0.0 and is_finite(value):
		return snappedf(value, grid_snap)
	return value


## Snaps a 3D point to `grid_snap` when `grid_snap > 0.0`.
func snap_vec(point: Vector3) -> Vector3:
	if grid_snap > 0.0 and point.is_finite():
		return Vector3(snappedf(point.x, grid_snap), snappedf(point.y, grid_snap), snappedf(point.z, grid_snap))
	return point


# --- undo / redo & deterministic serialization ------------------------------------------------------------------


## Pushes the current state onto the undo stack and clears redo history.
func push_undo_snapshot() -> void:
	_undo_stack.append(serialize_bytes())
	while _undo_stack.size() > maxi(1, max_undo):
		_undo_stack.remove_at(0)
	_redo_stack.clear()


func can_undo() -> bool:
	return not _undo_stack.is_empty()


func can_redo() -> bool:
	return not _redo_stack.is_empty()


## Restores the previous snapshot byte-for-byte; returns false if nothing to undo.
func undo() -> bool:
	if _undo_stack.is_empty():
		return false
	var current := serialize_bytes()
	var prev: PackedByteArray = _undo_stack.pop_back()
	if not deserialize_bytes(prev):
		return false
	_redo_stack.append(current)
	return true


## Re-applies the most recently undone snapshot byte-for-byte; returns false if nothing to redo.
func redo() -> bool:
	if _redo_stack.is_empty():
		return false
	var current := serialize_bytes()
	var next_state: PackedByteArray = _redo_stack.pop_back()
	if not deserialize_bytes(next_state):
		return false
	_undo_stack.append(current)
	return true


## Canonical, deterministic little-endian binary serialization of all solid cells.
func serialize_bytes() -> PackedByteArray:
	var peer := StreamPeerBuffer.new()
	peer.big_endian = false
	peer.put_data(MAGIC.to_ascii_buffer())
	peer.put_u32(FORMAT_VERSION)
	peer.put_u32(_cells.size())
	for ci in _cells.size():
		var cell: Dictionary = _cells[ci]
		var verts: PackedVector3Array = cell["verts"]
		var faces: Array = cell["faces"]
		peer.put_u32(verts.size())
		for vi in verts.size():
			var p := verts[vi]
			peer.put_float(0.0 if p.x == 0.0 else p.x)
			peer.put_float(0.0 if p.y == 0.0 else p.y)
			peer.put_float(0.0 if p.z == 0.0 else p.z)
		peer.put_u32(faces.size())
		for fi in faces.size():
			var f: Dictionary = faces[fi]
			var n: Vector3 = f["normal"]
			var d := float(f["d"])
			var fv: PackedInt32Array = f["verts"]
			peer.put_u32(int(f["tag"]))
			peer.put_float(0.0 if n.x == 0.0 else n.x)
			peer.put_float(0.0 if n.y == 0.0 else n.y)
			peer.put_float(0.0 if n.z == 0.0 else n.z)
			peer.put_float(0.0 if d == 0.0 else d)
			peer.put_u32(fv.size())
			for k in fv.size():
				peer.put_u32(fv[k])
	return peer.data_array


## Loads cells from `data`; refuses corrupt, truncated or non-finite input without mutating existing state.
func deserialize_bytes(data: PackedByteArray) -> bool:
	if data.size() < 12:
		return false
	if data.slice(0, 4).get_string_from_ascii() != MAGIC:
		return false
	var peer := StreamPeerBuffer.new()
	peer.big_endian = false
	peer.data_array = data
	peer.seek(4)
	var ver := peer.get_u32()
	if ver != FORMAT_VERSION:
		return false
	var count := peer.get_u32()
	if count > MAX_CELLS:
		return false
	var loaded: Array[Dictionary] = []
	for _ci in count:
		if peer.get_available_bytes() < 4:
			return false
		var v_count := peer.get_u32()
		if v_count < 4 or v_count > MAX_VERTS_PER_CELL or peer.get_available_bytes() < v_count * 12 + 4:
			return false
		var verts := PackedVector3Array()
		verts.resize(v_count)
		for vi in v_count:
			var p := Vector3(peer.get_float(), peer.get_float(), peer.get_float())
			if not p.is_finite() or absf(p.x) > MAX_COORD or absf(p.y) > MAX_COORD or absf(p.z) > MAX_COORD:
				return false
			verts[vi] = p
		var f_count := peer.get_u32()
		if f_count < 4 or f_count > MAX_FACES_PER_CELL:
			return false
		var faces: Array[Dictionary] = []
		for _fi in f_count:
			if peer.get_available_bytes() < 24:
				return false
			var tag := peer.get_u32()
			var n := Vector3(peer.get_float(), peer.get_float(), peer.get_float())
			var d := peer.get_float()
			var fv_count := peer.get_u32()
			var lsq := n.length_squared()
			if not n.is_finite() or not is_finite(lsq) or lsq < 0.25 or lsq > 4.0:
				return false
			if not is_finite(d) or absf(d) > MAX_COORD * 2.0:
				return false
			if fv_count < 3 or fv_count > v_count or peer.get_available_bytes() < fv_count * 4:
				return false
			var fv := PackedInt32Array()
			fv.resize(fv_count)
			var seen_idx := {}
			for k in fv_count:
				var idx := peer.get_u32()
				if idx < 0 or idx >= v_count or seen_idx.has(idx):
					return false
				seen_idx[idx] = true
				fv[k] = idx
			faces.append({"verts": fv, "normal": n.normalized(), "d": d, "tag": tag})
		var cell := {"verts": verts, "faces": faces, "aabb": _compute_aabb(verts)}
		if _cell_volume(cell) <= MIN_VOL:
			return false
		loaded.append(cell)
	if peer.get_available_bytes() != 0:
		return false
	_cells = loaded
	_exposed.clear()
	_invalidate_full()
	return true


## Deterministic SHA-256 hex digest of the serialized geometry bytes.
func sha256() -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(serialize_bytes())
	return ctx.finish().hex_encode()


# --- solid construction & editing operations --------------------------------------------------------------------


## Adds an axis-aligned solid box from `min_pt` to `max_pt` (metres). Subtracts any interior overlap from existing cells.
func add_box(min_pt: Vector3, max_pt: Vector3, tag: int = TAG_SOLID) -> bool:
	if not (min_pt.is_finite() and max_pt.is_finite()):
		return false
	var lo := Vector3(minf(min_pt.x, max_pt.x), minf(min_pt.y, max_pt.y), minf(min_pt.z, max_pt.z))
	var hi := Vector3(maxf(min_pt.x, max_pt.x), maxf(min_pt.y, max_pt.y), maxf(min_pt.z, max_pt.z))
	var sz := hi - lo
	if sz.x < MIN_DIM or sz.y < MIN_DIM or sz.z < MIN_DIM or sz.x * sz.y * sz.z <= MIN_VOL:
		return false
	var cell := _make_box_cell(lo, hi, tag)
	_insert_cell_disjoint(cell)
	return true


## Draws a closed hollow walkable room with interior floor corner `origin` and interior walkable `size` (width, height,
## depth in metres). Floor sits below `origin.y`; walls wrap the perimeter; optional ceiling sits above `origin.y + size.y`.
## `wall_segments` optionally splits each wall into a grid (cols along length, rows vertically) for face-level push/pull.
func add_room(origin: Vector3, size: Vector3, wall_thickness: float = 0.25, floor_thickness: float = 0.2,
		ceiling_thickness: float = 0.2, has_ceiling: bool = true, wall_segments: Vector2i = Vector2i.ONE) -> bool:
	if not (origin.is_finite() and size.is_finite()):
		return false
	if not (is_finite(wall_thickness) and is_finite(floor_thickness) and is_finite(ceiling_thickness)):
		return false
	if size.x < MIN_DIM or size.y < MIN_DIM or size.z < MIN_DIM:
		return false
	if wall_thickness < MIN_DIM or floor_thickness < MIN_DIM:
		return false
	if has_ceiling and ceiling_thickness < MIN_DIM:
		return false
	var cols := maxi(1, wall_segments.x)
	var rows := maxi(1, wall_segments.y)
	var x0 := origin.x
	var y0 := origin.y
	var z0 := origin.z
	var x1 := origin.x + size.x
	var y1 := origin.y + size.y
	var z1 := origin.z + size.z
	var wt := wall_thickness
	var dx_ns := ((x1 + wt) - (x0 - wt)) / float(cols)
	var dy := (y1 - y0) / float(rows)
	var dz_ew := (z1 - z0) / float(cols)
	if dx_ns < MIN_DIM or dy < MIN_DIM or dz_ew < MIN_DIM:
		return false
	var new_cells: Array[Dictionary] = []
	# Floor slab spans full outer footprint.
	new_cells.append(_make_box_cell(Vector3(x0 - wt, y0 - floor_thickness, z0 - wt),
			Vector3(x1 + wt, y0, z1 + wt), TAG_FLOOR))
	# Ceiling slab spans full outer footprint when enabled.
	if has_ceiling:
		new_cells.append(_make_box_cell(Vector3(x0 - wt, y1, z0 - wt),
				Vector3(x1 + wt, y1 + ceiling_thickness, z1 + wt), TAG_CEILING))
	# North (-Z) and South (+Z) walls span full outer X width; subdivided if requested.
	for ri in rows:
		var ry0 := y0 + float(ri) * dy
		var ry1 := y1 if ri == rows - 1 else y0 + float(ri + 1) * dy
		for ci in cols:
			var rx0 := (x0 - wt) + float(ci) * dx_ns
			var rx1 := (x1 + wt) if ci == cols - 1 else (x0 - wt) + float(ci + 1) * dx_ns
			new_cells.append(_make_box_cell(Vector3(rx0, ry0, z0 - wt), Vector3(rx1, ry1, z0), TAG_WALL))
			new_cells.append(_make_box_cell(Vector3(rx0, ry0, z1), Vector3(rx1, ry1, z1 + wt), TAG_WALL))
	# West (-X) and East (+X) walls fit cleanly between North and South walls (z0..z1).
	for ri in rows:
		var ry0 := y0 + float(ri) * dy
		var ry1 := y1 if ri == rows - 1 else y0 + float(ri + 1) * dy
		for ci in cols:
			var rz0 := z0 + float(ci) * dz_ew
			var rz1 := z1 if ci == cols - 1 else z0 + float(ci + 1) * dz_ew
			new_cells.append(_make_box_cell(Vector3(x0 - wt, ry0, rz0), Vector3(x0, ry1, rz1), TAG_WALL))
			new_cells.append(_make_box_cell(Vector3(x1, ry0, rz0), Vector3(x1 + wt, ry1, rz1), TAG_WALL))
	for cell in new_cells:
		_insert_cell_disjoint(cell)
	return true


## Returns `Vector2i(cell_idx, local_face_idx)` for an exposed face index, or `Vector2i(-1, -1)` if out of range.
func get_face_cell_ref(exposed_face_idx: int) -> Vector2i:
	_ensure_exposed()
	if exposed_face_idx < 0 or exposed_face_idx >= _exposed.size():
		return Vector2i(-1, -1)
	var f: Dictionary = _exposed[exposed_face_idx]
	return Vector2i(int(f["cell"]), int(f["local_face"]))


## Finds the exposed face matching `(cell_idx, local_face)` (or closest matching `normal` near `near_point`), or -1.
func find_exposed_face_for_cell(cell_idx: int, local_face: int, normal: Vector3,
		near_point: Vector3 = Vector3(INF, INF, INF)) -> int:
	_ensure_exposed()
	for fi in _exposed.size():
		var f: Dictionary = _exposed[fi]
		if int(f["cell"]) == cell_idx and int(f["local_face"]) == local_face:
			if (f["normal"] as Vector3).dot(normal) > 0.99:
				return fi
	if not near_point.is_finite():
		return -1
	var best_idx := -1
	var best_d2 := INF
	for fi in _exposed.size():
		var f: Dictionary = _exposed[fi]
		if (f["normal"] as Vector3).dot(normal) > 0.99:
			var d2 := (f["centroid"] as Vector3).distance_squared_to(near_point)
			if d2 < best_d2:
				best_d2 = d2
				best_idx = fi
	return best_idx


## Pushes (`distance > 0`) or pulls (`distance < 0`) the exposed face `exposed_face_idx` along its outward normal
## (metres). Keeps every cell closed and outward-facing; refuses moves that would invert or collapse a cell.
## When the exposed face is partially occluded by neighboring cells (such as an interior room wall or floor),
## extrudes or carves only the exposed polygon prism so perpendicular corners and wall supports stay attached.
func push_pull_face(exposed_face_idx: int, distance: float) -> bool:
	if not is_finite(distance) or absf(distance) < 1e-5:
		return false
	_ensure_exposed()
	if exposed_face_idx < 0 or exposed_face_idx >= _exposed.size():
		return false
	var target: Dictionary = _exposed[exposed_face_idx]
	var ci := int(target["cell"])
	var fi := int(target["local_face"])
	if ci < 0 or ci >= _cells.size():
		return false
	var cell: Dictionary = _cells[ci]
	var faces: Array = cell["faces"]
	if fi < 0 or fi >= faces.size():
		return false
	var face: Dictionary = faces[fi]
	var normal: Vector3 = face["normal"]
	var old_d := float(face["d"])
	var new_d := old_d + distance
	var verts: PackedVector3Array = cell["verts"]
	var fv: PackedInt32Array = face["verts"]
	var exposed_verts: PackedVector3Array = target["verts"]
	var exposed_area := _poly_area_3d(exposed_verts)
	var cell_face_area := _face_area_3d(verts, fv)
	if exposed_area < cell_face_area - AREA_EPS * 10.0:
		var base_poly := _simplify_collinear_3d(exposed_verts)
		if base_poly.size() < 3:
			return false
		if distance > 0.0:
			var prism := _make_prism_cell(base_poly, normal, distance, int(face["tag"]))
			if prism.is_empty() or _cell_volume(prism) <= MIN_VOL:
				return false
			_insert_cell_disjoint(prism)
			return true
		var min_proj := INF
		for vi in verts.size():
			min_proj = minf(min_proj, normal.dot(verts[vi]))
		if new_d <= min_proj + MIN_DIM:
			return false
		var recessed := PackedVector3Array()
		recessed.resize(base_poly.size())
		var shift_in := normal * distance
		for k in base_poly.size():
			recessed[k] = base_poly[k] + shift_in
		var carve_prism := _make_prism_cell(recessed, normal, -distance, int(face["tag"]))
		if carve_prism.is_empty() or _cell_volume(carve_prism) <= MIN_VOL:
			return false
		var sub := _subtract_planes_from_cell(cell, _cell_planes(carve_prism), int(face["tag"]))
		if not sub["changed"] or (sub["pieces"] as Array).is_empty():
			return false
		var next_cells: Array[Dictionary] = []
		for idx in _cells.size():
			if idx == ci:
				for piece: Dictionary in sub["pieces"]:
					next_cells.append(piece)
			else:
				next_cells.append(_cells[idx])
		_cells = next_cells
		_invalidate_full()
		return true
	var all_perp := _neighbors_perpendicular(faces, fi, normal)
	if distance > 0.0:
		var updated: Dictionary = {}
		if all_perp:
			var new_verts := verts.duplicate()
			var shift := normal * distance
			for k in fv.size():
				new_verts[fv[k]] = new_verts[fv[k]] + shift
			var new_faces := _clone_faces(faces)
			new_faces[fi]["d"] = new_d
			updated = {"verts": new_verts, "faces": new_faces, "aabb": _compute_aabb(new_verts)}
		else:
			var planes: Array[Plane] = []
			var tags := PackedInt32Array()
			for idx in faces.size():
				var df: Dictionary = faces[idx]
				var d_val := new_d if idx == fi else float(df["d"])
				planes.append(Plane(df["normal"] as Vector3, d_val))
				tags.append(int(df["tag"]))
			updated = _build_cell_from_planes(planes, tags)
		if updated.is_empty() or _cell_volume(updated) <= MIN_VOL:
			return false
		_cells[ci] = updated
		if _subtract_cell_from_others(ci):
			_invalidate_full()
		else:
			_mark_single_cell_dirty(ci, cell)
		return true
	# Pull inward (`distance < 0`): fast O(1) vertex slide if all adjacent faces are perpendicular and no other vertex
	# crosses the moved plane; otherwise exact half-space clip.
	if all_perp:
		var on_face := {}
		for k in fv.size():
			on_face[fv[k]] = true
		var safe_slide := true
		for vi in verts.size():
			if not on_face.has(vi) and normal.dot(verts[vi]) >= new_d - MIN_DIM:
				safe_slide = false
				break
		if safe_slide:
			var new_verts := verts.duplicate()
			var shift := normal * distance
			for k in fv.size():
				new_verts[fv[k]] = new_verts[fv[k]] + shift
			var new_faces := _clone_faces(faces)
			new_faces[fi]["d"] = new_d
			var slid := {"verts": new_verts, "faces": new_faces, "aabb": _compute_aabb(new_verts)}
			if _cell_volume(slid) > MIN_VOL:
				_cells[ci] = slid
				_mark_single_cell_dirty(ci, cell)
				return true
			return false
	var clipped := _clip_cell_by_plane(cell, Plane(normal, new_d), int(face["tag"]))
	if clipped.is_empty() or _cell_volume(clipped) <= MIN_VOL:
		return false
	_cells[ci] = clipped
	_mark_single_cell_dirty(ci, cell)
	return true


## Subtracts an oriented box centered at `center` with extents `size` (metres) and orthonormal orientation `basis`
## from every intersecting cell. Returns true when at least one cell was cut.
func cut_box(center: Vector3, size: Vector3, basis: Basis = Basis.IDENTITY) -> bool:
	if not (center.is_finite() and size.is_finite() and basis.is_finite()):
		return false
	if size.x < MIN_DIM or size.y < MIN_DIM or size.z < MIN_DIM:
		return false
	if absf(basis.determinant()) < 1e-4:
		return false
	var ortho := basis.orthonormalized()
	var cut_planes := _oriented_box_planes(center, size, ortho)
	var cut_aabb := _oriented_box_aabb(center, size, ortho)
	var next_cells: Array[Dictionary] = []
	var changed := false
	for ci in _cells.size():
		var cell: Dictionary = _cells[ci]
		if not _aabb_overlaps(cell["aabb"] as AABB, cut_aabb, SNAP_EPS):
			next_cells.append(cell)
			continue
		var result := _subtract_planes_from_cell(cell, cut_planes, TAG_CUT)
		if result["changed"]:
			changed = true
			for piece: Dictionary in result["pieces"]:
				next_cells.append(piece)
		else:
			next_cells.append(cell)
	if not changed:
		return false
	_cells = next_cells
	_invalidate_full()
	return true


## Cuts a rectangular doorway centered horizontally at `center` (floor threshold at `center.y`) with dimensions
## `(width, height, depth)` in metres along walk-through direction `normal`. When `depth` spans two walls, opens both.
func cut_door(center: Vector3, width: float = 1.0, height: float = 2.2, depth: float = 0.8,
		normal: Vector3 = Vector3.BACK) -> bool:
	if not (center.is_finite() and normal.is_finite()):
		return false
	if not (is_finite(width) and is_finite(height) and is_finite(depth)):
		return false
	if width < MIN_DIM or height < MIN_DIM or depth < MIN_DIM:
		return false
	var basis := _horizontal_basis(normal)
	if absf(basis.determinant()) < 0.5:
		return false
	var box_center := center + Vector3(0.0, height * 0.5, 0.0)
	return cut_box(box_center, Vector3(width, height, depth), basis)


## Cuts a rectangular window opening centered horizontally at `center` (floor at `center.y`, sill at
## `center.y + sill_height`) with opening `(width, height, depth)` in metres along `normal`.
func cut_window(center: Vector3, width: float = 1.4, height: float = 1.2, sill_height: float = 0.9,
		depth: float = 0.8, normal: Vector3 = Vector3.BACK) -> bool:
	if not (center.is_finite() and normal.is_finite()):
		return false
	if not (is_finite(width) and is_finite(height) and is_finite(sill_height) and is_finite(depth)):
		return false
	if width < MIN_DIM or height < MIN_DIM or depth < MIN_DIM or sill_height < 0.0:
		return false
	var basis := _horizontal_basis(normal)
	if absf(basis.determinant()) < 0.5:
		return false
	var box_center := center + Vector3(0.0, sill_height + height * 0.5, 0.0)
	return cut_box(box_center, Vector3(width, height, depth), basis)


## Adds a closed solid staircase starting at bottom-front-center `origin`, climbing `height` over horizontal `run`
## along `direction` with `width` laterally and `step_count` equal risers/treads (all in metres).
func add_stairs(origin: Vector3, width: float = 1.4, height: float = 3.0, run: float = 4.2,
		step_count: int = 12, direction: Vector3 = Vector3.BACK) -> bool:
	if not (origin.is_finite() and direction.is_finite()):
		return false
	if not (is_finite(width) and is_finite(height) and is_finite(run)):
		return false
	if width < MIN_DIM or height < MIN_DIM or run < MIN_DIM or step_count < 1 or step_count > 256:
		return false
	var basis := _horizontal_basis(direction)
	if absf(basis.determinant()) < 0.5:
		return false
	var tread := run / float(step_count)
	var riser := height / float(step_count)
	if tread < MIN_DIM or riser < MIN_DIM or width * tread * riser <= MIN_VOL:
		return false
	var half_w := width * 0.5
	for si in step_count:
		var z0 := float(si) * tread
		var z1 := run if si == step_count - 1 else float(si + 1) * tread
		var top_y := height if si == step_count - 1 else float(si + 1) * riser
		var local_min := Vector3(-half_w, 0.0, z0)
		var local_max := Vector3(half_w, top_y, z1)
		var cell := _make_oriented_box_cell(origin, basis, local_min, local_max, TAG_STAIRS)
		_insert_cell_disjoint(cell)
	return true


## Adds a closed solid wedge ramp starting at bottom-front-center `origin`, rising `height` over `run` along
## `direction` with lateral `width` (all in metres).
func add_ramp(origin: Vector3, width: float = 1.6, height: float = 1.5, run: float = 4.0,
		direction: Vector3 = Vector3.BACK) -> bool:
	if not (origin.is_finite() and direction.is_finite()):
		return false
	if not (is_finite(width) and is_finite(height) and is_finite(run)):
		return false
	if width < MIN_DIM or height < MIN_DIM or run < MIN_DIM or 0.5 * width * height * run <= MIN_VOL:
		return false
	var basis := _horizontal_basis(direction)
	if absf(basis.determinant()) < 0.5:
		return false
	var hw := width * 0.5
	# Local frame: X = right, Y = up, Z = along climb direction.
	var local_pts := PackedVector3Array([
		Vector3(-hw, 0.0, 0.0),   # 0: front-left bottom (toe)
		Vector3(hw, 0.0, 0.0),    # 1: front-right bottom (toe)
		Vector3(hw, 0.0, run),    # 2: back-right bottom
		Vector3(-hw, 0.0, run),   # 3: back-left bottom
		Vector3(hw, height, run), # 4: back-right top
		Vector3(-hw, height, run),# 5: back-left top
	])
	var world_pts := PackedVector3Array()
	world_pts.resize(6)
	for vi in 6:
		world_pts[vi] = origin + basis * local_pts[vi]
	# Outward CW loops verified by (c - a).cross(b - a) = outward normal:
	# Bottom (-Y): [0, 1, 2, 3] -> (2-0)x(1-0) = (2hw,0,run)x(2hw,0,0) = (0, -2hw*run, 0) = -Y
	# Back (+Z):   [3, 2, 4, 5] -> (4-3)x(2-3) = (2hw,h,0)x(2hw,0,0) = (0, 0, -2hw*h)? Wait: check!
	# Let's compute directly via _make_face_checked so winding is verified against exact outward normals!
	var face_defs: Array[Array] = [
		[PackedInt32Array([0, 1, 2, 3]), -basis.y],
		[PackedInt32Array([3, 5, 4, 2]), basis.z],
		[PackedInt32Array([0, 3, 5]), -basis.x],
		[PackedInt32Array([1, 4, 2]), basis.x],
		[PackedInt32Array([0, 5, 4, 1]), (basis.y * run - basis.z * height).normalized()],
	]
	var faces: Array[Dictionary] = []
	for fd in face_defs:
		faces.append(_make_face_checked(world_pts, fd[0] as PackedInt32Array, fd[1] as Vector3, TAG_RAMP))
	var cell := {"verts": world_pts, "faces": faces, "aabb": _compute_aabb(world_pts)}
	_insert_cell_disjoint(cell)
	return true


## Merges all cells of `other` transformed by `xform` into this mesh, keeping interiors disjoint.
func merge_from(other: AaaBlockoutMesh, xform: Transform3D = Transform3D.IDENTITY) -> bool:
	if other == null or not xform.is_finite():
		return false
	var det := xform.basis.determinant()
	if absf(det) < 1e-6:
		return false
	var flip := det < 0.0
	var normal_basis := xform.basis.inverse().transposed()
	var src_cells: Array[Dictionary] = other._cells.duplicate()
	for ci in src_cells.size():
		var src: Dictionary = src_cells[ci]
		var sverts: PackedVector3Array = src["verts"]
		var nverts := PackedVector3Array()
		nverts.resize(sverts.size())
		for vi in sverts.size():
			nverts[vi] = xform * sverts[vi]
		var sfaces: Array = src["faces"]
		var nfaces: Array[Dictionary] = []
		for fi in sfaces.size():
			var sf: Dictionary = sfaces[fi]
			var fv: PackedInt32Array = (sf["verts"] as PackedInt32Array).duplicate()
			if flip:
				fv.reverse()
			var n := (normal_basis * (sf["normal"] as Vector3)).normalized()
			nfaces.append(_make_face_checked(nverts, fv, n, int(sf["tag"])))
		_insert_cell_disjoint({"verts": nverts, "faces": nfaces, "aabb": _compute_aabb(nverts)})
	return true


# --- picking, mesh generation, baking & verification ------------------------------------------------------------


## Ray-picks the closest exposed face hit by `(ray_origin, ray_dir)`; returns exposed face index or -1.
func pick_face(ray_origin: Vector3, ray_dir: Vector3) -> int:
	if not (ray_origin.is_finite() and ray_dir.is_finite()) or ray_dir.length_squared() < 1e-12:
		return -1
	_ensure_exposed()
	var dir := ray_dir.normalized()
	var best_idx := -1
	var best_t := INF
	for fi in _exposed.size():
		var f: Dictionary = _exposed[fi]
		var n: Vector3 = f["normal"]
		var denom := n.dot(dir)
		if denom >= -1e-6:
			continue  # ignore backfaces and parallel rays
		var t := (float(f["d"]) - n.dot(ray_origin)) / denom
		if t < 0.0 or t >= best_t:
			continue
		var hit := ray_origin + dir * t
		if _point_in_convex_face(hit, f["verts"] as PackedVector3Array, n):
			best_t = t
			best_idx = fi
	return best_idx


## Builds an indexed `ArrayMesh` (1 surface, flat outward normals, world-metre UV1, optional non-overlapping
## shelf-packed lightmap UV2 with `lightmap_size_hint`).
func build_array_mesh(include_uv2: bool = false, texel_size: float = 0.1) -> ArrayMesh:
	var tri_data := _triangulate_exposed(include_uv2, texel_size)
	var mesh := ArrayMesh.new()
	var verts: PackedVector3Array = tri_data["vertices"]
	if verts.is_empty():
		return mesh
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = tri_data["normals"]
	arrays[Mesh.ARRAY_TEX_UV] = tri_data["uvs"]
	arrays[Mesh.ARRAY_COLOR] = tri_data["colors"]
	arrays[Mesh.ARRAY_INDEX] = tri_data["indices"]
	if include_uv2:
		arrays[Mesh.ARRAY_TEX_UV2] = tri_data["uv2s"]
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	if include_uv2:
		mesh.lightmap_size_hint = tri_data["lightmap_size_hint"] as Vector2i
	return mesh


## Builds flat triangle vertices (3 per triangle) for `ConcavePolygonShape3D.set_faces()`.
func build_collision_faces() -> PackedVector3Array:
	var tri_data := _triangulate_exposed(false, 0.1)
	var verts: PackedVector3Array = tri_data["vertices"]
	var indices: PackedInt32Array = tri_data["indices"]
	var faces := PackedVector3Array()
	faces.resize(indices.size())
	for k in indices.size():
		faces[k] = verts[indices[k]]
	return faces


## Builds an on-demand `PRIMITIVE_LINES` wireframe + outward face-normal debug mesh (zero per-frame cost).
func build_debug_wireframe_mesh(selected_face: int = -1, normal_length: float = 0.25) -> ArrayMesh:
	_ensure_exposed()
	var mesh := ArrayMesh.new()
	if _exposed.is_empty():
		return mesh
	var pts := PackedVector3Array()
	var cols := PackedColorArray()
	var edge_col := Color(0.25, 0.85, 1.0, 1.0)
	var sel_col := Color(1.0, 0.85, 0.15, 1.0)
	var norm_col := Color(1.0, 0.45, 0.15, 1.0)
	for fi in _exposed.size():
		var f: Dictionary = _exposed[fi]
		var fv: PackedVector3Array = f["verts"]
		var n: Vector3 = f["normal"]
		var c := sel_col if fi == selected_face else edge_col
		var off := n * 0.002
		var count := fv.size()
		for vi in count:
			pts.append(fv[vi] + off)
			pts.append(fv[(vi + 1) % count] + off)
			cols.append(c)
			cols.append(c)
		var cen: Vector3 = f["centroid"]
		pts.append(cen + off)
		pts.append(cen + n * normal_length)
		cols.append(norm_col)
		cols.append(norm_col)
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = pts
	arrays[Mesh.ARRAY_COLOR] = cols
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, arrays)
	return mesh


## Independently verifies closedness, 2-manifold edge pairing, outward winding (including enclosed cavity shells of
## sealed hollow rooms while rejecting freestanding inside-out shells), component volumes, and UV metre scale.
func validate_manifold() -> Dictionary:
	var tri_data := _triangulate_exposed(false, 0.1)
	return validate_mesh_manifold(
		tri_data["vertices"] as PackedVector3Array,
		tri_data["normals"] as PackedVector3Array,
		tri_data["uvs"] as PackedVector2Array,
		tri_data["indices"] as PackedInt32Array,
		_exposed.size(),
	)


## Independently verifies closedness, 2-manifold edge pairing, outward winding, cavity nesting, and UV metre scale on
## raw triangle arrays (welding vertices by position before edge-pairing).
static func validate_mesh_manifold(verts: PackedVector3Array, normals: PackedVector3Array, uvs: PackedVector2Array,
		indices: PackedInt32Array, exposed_count: int = 0) -> Dictionary:
	@warning_ignore("integer_division")
	var tri_count := indices.size() / 3
	var pos_to_id := {}
	var unique_pos: Array[Vector3] = []
	var v_map := PackedInt32Array()
	v_map.resize(verts.size())
	for vi in verts.size():
		var key := _pos_key(verts[vi])
		if not pos_to_id.has(key):
			pos_to_id[key] = unique_pos.size()
			unique_pos.append(verts[vi])
		v_map[vi] = int(pos_to_id[key])

	var dir_edges := {}
	var adj: Array[Array] = []
	adj.resize(unique_pos.size())
	for i in unique_pos.size():
		adj[i] = []

	var degenerate := 0
	var flipped := 0
	var signed_vol := 0.0
	var area := 0.0
	var max_uv_err := 0.0
	var tri_vols := PackedFloat64Array()
	tri_vols.resize(tri_count)
	var tri_v0 := PackedInt32Array()
	tri_v0.resize(tri_count)

	for ti in tri_count:
		var i0 := indices[ti * 3]
		var i1 := indices[ti * 3 + 1]
		var i2 := indices[ti * 3 + 2]
		var p0 := verts[i0]
		var p1 := verts[i1]
		var p2 := verts[i2]
		var cross := (p2 - p0).cross(p1 - p0)
		var tri_area := cross.length() * 0.5
		if tri_area <= 1e-8 or not is_finite(tri_area):
			degenerate += 1
		else:
			area += tri_area
			var gn := cross.normalized()
			if gn.dot(normals[i0]) < 0.99 or gn.dot(normals[i1]) < 0.99 or gn.dot(normals[i2]) < 0.99:
				flipped += 1
			var uv0 := uvs[i0]
			var uv1 := uvs[i1]
			var uv2 := uvs[i2]
			var uv_area := absf((uv1.x - uv0.x) * (uv2.y - uv0.y) - (uv1.y - uv0.y) * (uv2.x - uv0.x)) * 0.5
			max_uv_err = maxf(max_uv_err, absf(uv_area - tri_area) / maxf(tri_area, 1e-6))
			max_uv_err = maxf(max_uv_err, absf(uv0.distance_to(uv1) - p0.distance_to(p1)))
			max_uv_err = maxf(max_uv_err, absf(uv1.distance_to(uv2) - p1.distance_to(p2)))
			max_uv_err = maxf(max_uv_err, absf(uv2.distance_to(uv0) - p2.distance_to(p0)))
		var v_tet := p0.dot(p2.cross(p1)) / 6.0
		signed_vol += v_tet
		tri_vols[ti] = v_tet
		var u0 := v_map[i0]
		var u1 := v_map[i1]
		var u2 := v_map[i2]
		tri_v0[ti] = u0
		var pairs: Array[Vector2i] = [Vector2i(u0, u1), Vector2i(u1, u2), Vector2i(u2, u0)]
		for e in pairs:
			dir_edges[e] = int(dir_edges.get(e, 0)) + 1
			adj[e.x].append(e.y)
			adj[e.y].append(e.x)

	var open_edges := 0
	var non_manifold := 0
	for e: Vector2i in dir_edges:
		var fwd := int(dir_edges[e])
		var rev := int(dir_edges.get(Vector2i(e.y, e.x), 0))
		if fwd != rev:
			open_edges += absi(fwd - rev)
		if fwd > 1:
			non_manifold += fwd - 1

	# Per-connected-component signed volume and nesting check: positive shells are outer boundaries; negative shells
	# are valid ONLY when strictly enclosed inside an outer solid (such as a sealed hollow room's interior shell).
	var comp_id := PackedInt32Array()
	comp_id.resize(unique_pos.size())
	comp_id.fill(-1)
	var num_comps := 0
	for start in unique_pos.size():
		if comp_id[start] != -1:
			continue
		var stack: Array[int] = [start]
		comp_id[start] = num_comps
		while not stack.is_empty():
			var cur := int(stack.pop_back())
			for nxt: int in adj[cur]:
				if comp_id[nxt] == -1:
					comp_id[nxt] = num_comps
					stack.append(nxt)
		num_comps += 1
	var comp_vols := PackedFloat64Array()
	comp_vols.resize(num_comps)
	var comp_tris: Array[Array] = []
	comp_tris.resize(num_comps)
	var comp_aabbs: Array[AABB] = []
	comp_aabbs.resize(num_comps)
	var comp_has_box: Array[bool] = []
	comp_has_box.resize(num_comps)
	for c in num_comps:
		comp_tris[c] = []
		comp_aabbs[c] = AABB()
		comp_has_box[c] = false
	for ti in tri_count:
		var c := comp_id[tri_v0[ti]]
		comp_vols[c] += tri_vols[ti]
		comp_tris[c].append(ti)
		var p0 := verts[indices[ti * 3]]
		var p1 := verts[indices[ti * 3 + 1]]
		var p2 := verts[indices[ti * 3 + 2]]
		var tbox := AABB(p0, Vector3.ZERO).expand(p1).expand(p2)
		if not comp_has_box[c]:
			comp_aabbs[c] = tbox
			comp_has_box[c] = true
		else:
			comp_aabbs[c] = comp_aabbs[c].merge(tbox)

	var min_comp_vol := INF if num_comps > 0 else 0.0
	var all_comps_outward := num_comps > 0
	var cavity_comps := 0
	for c in num_comps:
		min_comp_vol = minf(min_comp_vol, comp_vols[c])
		if absf(comp_vols[c]) <= MIN_VOL:
			all_comps_outward = false
		elif comp_vols[c] < -MIN_VOL:
			if _is_cavity_enclosed(c, comp_vols, comp_aabbs, comp_tris, verts, indices):
				cavity_comps += 1
			else:
				all_comps_outward = false

	return {
		"closed": tri_count > 0 and open_edges == 0,
		"manifold": tri_count > 0 and open_edges == 0 and non_manifold == 0 and degenerate == 0,
		"outward": tri_count > 0 and flipped == 0 and signed_vol > MIN_VOL and all_comps_outward,
		"open_edges": open_edges,
		"non_manifold_edges": non_manifold,
		"degenerate_triangles": degenerate,
		"flipped_normals": flipped,
		"triangle_count": tri_count,
		"vertex_count": unique_pos.size(),
		"exposed_faces": exposed_count,
		"signed_volume": signed_vol,
		"surface_area": area,
		"components": num_comps,
		"cavity_components": cavity_comps,
		"min_component_volume": min_comp_vol,
		"max_uv_metre_error": max_uv_err,
	}


static func _is_cavity_enclosed(comp_idx: int, comp_vols: PackedFloat64Array, comp_aabbs: Array[AABB],
		comp_tris: Array[Array], verts: PackedVector3Array, indices: PackedInt32Array) -> bool:
	var ctris: Array = comp_tris[comp_idx]
	if ctris.is_empty():
		return false
	var ti0 := int(ctris[0])
	var probe := (verts[indices[ti0 * 3]] + verts[indices[ti0 * 3 + 1]] + verts[indices[ti0 * 3 + 2]]) / 3.0
	var dirs: Array[Vector3] = [
		Vector3(0.7131, 0.5273, 0.4619).normalized(),
		Vector3(-0.3719, 0.8123, 0.4491).normalized(),
		Vector3(0.4891, -0.3117, 0.8147).normalized(),
	]
	var nesting := 0
	for other in comp_vols.size():
		if other == comp_idx:
			continue
		if not comp_aabbs[other].has_point(probe):
			continue
		var otris: Array = comp_tris[other]
		var odd_votes := 0
		for d in dirs:
			var hit_ts: Array[float] = []
			for k in otris.size():
				var oti := int(otris[k])
				var p0 := verts[indices[oti * 3]]
				var p1 := verts[indices[oti * 3 + 1]]
				var p2 := verts[indices[oti * 3 + 2]]
				var t := _ray_hit_triangle_t(probe, d, p0, p1, p2)
				if t > 0.0:
					hit_ts.append(t)
			hit_ts.sort()
			var hits := 0
			var last_t := -1.0
			for hi in hit_ts.size():
				var ht := float(hit_ts[hi])
				if hits == 0 or ht - last_t > SNAP_EPS:
					hits += 1
					last_t = ht
			if (hits & 1) == 1:
				odd_votes += 1
		if odd_votes >= 2:
			nesting += 1 if comp_vols[other] > 0.0 else -1
	return nesting == 1


static func _ray_hit_triangle_t(orig: Vector3, dir: Vector3, a: Vector3, b: Vector3, c: Vector3) -> float:
	var e1 := b - a
	var e2 := c - a
	var h := dir.cross(e2)
	var det := e1.dot(h)
	if absf(det) < 1e-8:
		return -1.0
	var f := 1.0 / det
	var s := orig - a
	var u := f * s.dot(h)
	if u < -1e-6 or u > 1.0 + 1e-6:
		return -1.0
	var q := s.cross(e1)
	var v := f * dir.dot(q)
	if v < -1e-6 or u + v > 1.0 + 1e-6:
		return -1.0
	var t := f * e2.dot(q)
	return t if t > 1e-6 else -1.0


## Independently verifies lightmap UV2 bounds, finiteness, positive area, and non-overlapping chart packing on `mesh`.
static func validate_uv2(mesh: ArrayMesh) -> Dictionary:
	if mesh == null or mesh.get_surface_count() == 0:
		return {"ok": false, "reason": "empty_mesh"}
	var arrays := mesh.surface_get_arrays(0)
	if arrays[Mesh.ARRAY_TEX_UV2] == null:
		return {"ok": false, "reason": "missing_uv2"}
	var uv2s: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV2]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	@warning_ignore("integer_division")
	var tri_count := indices.size() / 3
	var out_of_range := 0
	var non_finite := 0
	var zero_area := 0
	var uv2_area_sum := 0.0
	for vi in uv2s.size():
		var uv := uv2s[vi]
		if not uv.is_finite():
			non_finite += 1
		elif uv.x < 0.0 or uv.x > 1.0 or uv.y < 0.0 or uv.y > 1.0:
			out_of_range += 1
	for ti in tri_count:
		var a := uv2s[indices[ti * 3]]
		var b := uv2s[indices[ti * 3 + 1]]
		var c := uv2s[indices[ti * 3 + 2]]
		var ta := absf((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) * 0.5
		if ta <= 1e-12:
			zero_area += 1
		uv2_area_sum += ta
	# Verify no two UV2 triangles overlap strictly in the interior (O(T log T) X sweep-and-prune + zero-alloc SAT).
	var overlaps := 0
	var tri_aabb: Array[Rect2] = []
	tri_aabb.resize(tri_count)
	var order: Array[int] = []
	order.resize(tri_count)
	for ti in tri_count:
		var a := uv2s[indices[ti * 3]]
		var b := uv2s[indices[ti * 3 + 1]]
		var c := uv2s[indices[ti * 3 + 2]]
		var lo := Vector2(minf(a.x, minf(b.x, c.x)), minf(a.y, minf(b.y, c.y)))
		var hi := Vector2(maxf(a.x, maxf(b.x, c.x)), maxf(a.y, maxf(b.y, c.y)))
		tri_aabb[ti] = Rect2(lo, hi - lo)
		order[ti] = ti
	order.sort_custom(func(ia: int, ib: int) -> bool:
		var xa := tri_aabb[ia].position.x
		var xb := tri_aabb[ib].position.x
		return xa < xb if xa != xb else ia < ib)
	for oi in tri_count:
		var i := order[oi]
		var ra := tri_aabb[i]
		var a0 := uv2s[indices[i * 3]]
		var a1 := uv2s[indices[i * 3 + 1]]
		var a2 := uv2s[indices[i * 3 + 2]]
		for oj in range(oi + 1, tri_count):
			var j := order[oj]
			var rb := tri_aabb[j]
			if rb.position.x >= ra.end.x - 1e-7:
				break
			if ra.end.y <= rb.position.y + 1e-7 or rb.end.y <= ra.position.y + 1e-7:
				continue
			if _tris_2d_overlap(a0, a1, a2, uv2s[indices[j * 3]], uv2s[indices[j * 3 + 1]], uv2s[indices[j * 3 + 2]]):
				overlaps += 1
	return {
		"ok": tri_count > 0 and non_finite == 0 and out_of_range == 0 and zero_area == 0 and overlaps == 0
				and mesh.lightmap_size_hint.x > 0 and mesh.lightmap_size_hint.y > 0,
		"non_finite": non_finite,
		"out_of_range": out_of_range,
		"zero_area": zero_area,
		"overlaps": overlaps,
		"uv2_area_sum": uv2_area_sum,
		"lightmap_size_hint": [mesh.lightmap_size_hint.x, mesh.lightmap_size_hint.y],
	}


# --- internal: manifold shell construction (plane bucketing + 2D subtraction + T-junction stitch) ----------------


func _invalidate_full() -> void:
	_dirty = true
	_cache_ready = false
	_dirty_cell_idx = -1
	_dirty_old_cell = {}
	_tri_data_cache = {}


func _mark_single_cell_dirty(cell_idx: int, old_cell: Dictionary) -> void:
	if _cache_ready and _dirty_cell_idx == -1:
		_dirty = true
		_dirty_cell_idx = cell_idx
		_dirty_old_cell = old_cell
		_tri_data_cache = {}
	else:
		_invalidate_full()


func _ensure_exposed() -> void:
	if not _dirty:
		return
	_dirty = false
	_tri_data_cache = {}
	if _cells.is_empty():
		_exposed.clear()
		_bucket_meta.clear()
		_bucket_faces.clear()
		_bucket_raw.clear()
		_bucket_aabb.clear()
		_bucket_stitched.clear()
		_bucket_mesh.clear()
		_bucket_one_sided.clear()
		_ordered_bucket_keys.clear()
		_cell_face_keys.clear()
		_cache_ready = false
		_dirty_cell_idx = -1
		_dirty_old_cell = {}
		return
	if _cache_ready and _dirty_cell_idx >= 0 and _dirty_cell_idx < _cells.size():
		_update_exposed_incremental()
		return
	_rebuild_exposed_full()


func _rebuild_exposed_full() -> void:
	_bucket_meta.clear()
	_bucket_faces.clear()
	_bucket_raw.clear()
	_bucket_aabb.clear()
	_bucket_stitched.clear()
	_bucket_mesh.clear()
	_bucket_one_sided.clear()
	_cell_face_keys.clear()
	_cell_face_keys.resize(_cells.size())

	# Step 1: map every cell face directly to its canonical plane bucket so coplanar opposite faces meet in the same bucket.
	for ci in _cells.size():
		var cell: Dictionary = _cells[ci]
		var faces: Array = cell["faces"]
		var fkeys: Array[Vector4i] = []
		fkeys.resize(faces.size())
		for fi in faces.size():
			var f: Dictionary = faces[fi]
			var n: Vector3 = f["normal"]
			var d := float(f["d"])
			var canon := _canonical_plane(n, d)
			var key: Vector4i = canon["key"]
			var cn: Vector3 = canon["n"]
			var cd := float(canon["d"])
			var matched_key := _find_plane_bucket(_bucket_meta, key, n, d)
			if not _bucket_meta.has(matched_key):
				_bucket_meta[key] = {"n": cn, "d": cd}
				_bucket_faces[key] = []
				matched_key = key
			(_bucket_faces[matched_key] as Array).append(Vector2i(ci, fi))
			fkeys[fi] = matched_key
		_cell_face_keys[ci] = fkeys

	_ordered_bucket_keys = _sorted_plane_keys(_bucket_meta)

	# Step 2: cancel/subtract coplanar opposite faces per plane bucket.
	for key in _ordered_bucket_keys:
		var solved := _solve_bucket_raw(key)
		_bucket_raw[key] = solved["raw"]
		_bucket_one_sided[key] = bool(solved["one_sided"])
		_rebuild_bucket_aabb(key)

	# Step 3: stitch T-junctions and populate per-face & per-bucket triangulation caches in canonical bucket order.
	var vert_by_key := {}
	var uverts: Array[Vector3] = []
	for key in _ordered_bucket_keys:
		var raw_list: Array = _bucket_raw[key]
		for ri in raw_list.size():
			var fv: PackedVector3Array = (raw_list[ri] as Dictionary)["verts"]
			for vi in fv.size():
				var vk := _pos_key(fv[vi])
				if not vert_by_key.has(vk):
					vert_by_key[vk] = uverts.size()
					uverts.append(fv[vi])
	var hash_data := _build_vertex_edge_hashes(uverts)
	var by_yz: Dictionary = hash_data["by_yz"]
	var by_xz: Dictionary = hash_data["by_xz"]
	var by_xy: Dictionary = hash_data["by_xy"]
	var x_order: Array[Array] = hash_data["x_order"]

	for key in _ordered_bucket_keys:
		var raw_list: Array = _bucket_raw[key]
		var st_list: Array[Dictionary] = []
		st_list.resize(raw_list.size())
		for ri in raw_list.size():
			var st := _stitch_single_face(raw_list[ri] as Dictionary, uverts, by_yz, by_xz, by_xy, x_order)
			_populate_face_tri_cache(st)
			st_list[ri] = st
		_bucket_stitched[key] = st_list
		_rebuild_bucket_mesh(key)

	_flatten_exposed()
	_cache_ready = true
	_dirty_cell_idx = -1
	_dirty_old_cell = {}


## Incremental single-cell update for `push_pull_face`: skips unchanged cell planes, re-solves only changed plane
## buckets, and re-stitches/re-triangulates only faces intersecting the moved cell's AABB (bit-for-bit identical).
func _update_exposed_incremental() -> void:
	var ci := _dirty_cell_idx
	var old_cell := _dirty_old_cell
	_dirty_cell_idx = -1
	_dirty_old_cell = {}
	var new_cell: Dictionary = _cells[ci]
	var affected_aabb := (old_cell["aabb"] as AABB).merge(new_cell["aabb"] as AABB).grow(SNAP_EPS * 4.0)

	var old_fkeys: Array = _cell_face_keys[ci]
	var old_by_key := {}
	for ofi in old_fkeys.size():
		old_by_key[old_fkeys[ofi] as Vector4i] = ofi

	var new_faces: Array = new_cell["faces"]
	var new_fkeys: Array[Vector4i] = []
	new_fkeys.resize(new_faces.size())
	var new_by_key := {}
	for nfi in new_faces.size():
		var f: Dictionary = new_faces[nfi]
		var n: Vector3 = f["normal"]
		var d := float(f["d"])
		var canon := _canonical_plane(n, d)
		var key: Vector4i = canon["key"]
		var cn: Vector3 = canon["n"]
		var cd := float(canon["d"])
		var matched_key := _find_plane_bucket(_bucket_meta, key, n, d)
		if not _bucket_meta.has(matched_key):
			_bucket_meta[key] = {"n": cn, "d": cd}
			_bucket_faces[key] = []
			matched_key = key
		new_fkeys[nfi] = matched_key
		new_by_key[matched_key] = nfi
	_cell_face_keys[ci] = new_fkeys

	var dirty_keys := {}
	for ok: Vector4i in old_by_key:
		var ofi := int(old_by_key[ok])
		if new_by_key.has(ok):
			var nfi := int(new_by_key[ok])
			if ofi == nfi and _cell_face_unchanged(old_cell, ofi, new_cell, nfi):
				continue
			if _bucket_faces.has(ok):
				_remove_face_ref(_bucket_faces[ok] as Array, Vector2i(ci, ofi))
			_insert_sorted_face_ref(_bucket_faces[ok] as Array, Vector2i(ci, nfi))
			dirty_keys[ok] = true
		else:
			if _bucket_faces.has(ok):
				_remove_face_ref(_bucket_faces[ok] as Array, Vector2i(ci, ofi))
			dirty_keys[ok] = true

	for nk: Vector4i in new_by_key:
		if not old_by_key.has(nk):
			var nfi := int(new_by_key[nk])
			_insert_sorted_face_ref(_bucket_faces[nk] as Array, Vector2i(ci, nfi))
			dirty_keys[nk] = true

	var surviving_dirty: Array[Vector4i] = []
	for dk: Vector4i in dirty_keys:
		if not _bucket_faces.has(dk) or (_bucket_faces[dk] as Array).is_empty():
			_bucket_meta.erase(dk)
			_bucket_faces.erase(dk)
			_bucket_raw.erase(dk)
			_bucket_aabb.erase(dk)
			_bucket_stitched.erase(dk)
			_bucket_mesh.erase(dk)
			_bucket_one_sided.erase(dk)
		else:
			surviving_dirty.append(dk)

	_ordered_bucket_keys = _sorted_plane_keys(_bucket_meta)

	var to_stitch: Array[Array] = []
	var mesh_dirty_keys := {}
	for dk in surviving_dirty:
		mesh_dirty_keys[dk] = true
		var prev_map := {}
		if bool(_bucket_one_sided.get(dk, false)) and _bucket_stitched.has(dk):
			var prev_st: Array = _bucket_stitched[dk]
			for pi in prev_st.size():
				var pf: Dictionary = prev_st[pi]
				prev_map[Vector2i(int(pf["cell"]), int(pf["local_face"]))] = pf
		var solved := _solve_bucket_raw(dk)
		var raw_list: Array = solved["raw"]
		var now_one_sided := bool(solved["one_sided"])
		_bucket_raw[dk] = raw_list
		_bucket_one_sided[dk] = now_one_sided
		_rebuild_bucket_aabb(dk)
		var st_list: Array[Dictionary] = []
		st_list.resize(raw_list.size())
		for ri in raw_list.size():
			var rf: Dictionary = raw_list[ri]
			var ref := Vector2i(int(rf["cell"]), int(rf["local_face"]))
			if now_one_sided and prev_map.has(ref) and int(rf["cell"]) != ci and not _aabb_touches(rf["aabb"] as AABB, affected_aabb):
				st_list[ri] = prev_map[ref] as Dictionary
			else:
				to_stitch.append([dk, ri])
		_bucket_stitched[dk] = st_list

	for key in _ordered_bucket_keys:
		if dirty_keys.has(key) or not _bucket_aabb.has(key):
			continue
		if not _aabb_touches(_bucket_aabb[key] as AABB, affected_aabb):
			continue
		var raw_list: Array = _bucket_raw[key]
		for ri in raw_list.size():
			var rf: Dictionary = raw_list[ri]
			if _aabb_touches(rf["aabb"] as AABB, affected_aabb):
				to_stitch.append([key, ri])
				mesh_dirty_keys[key] = true

	if not to_stitch.is_empty():
		var first_pair: Array = to_stitch[0]
		var first_rf: Dictionary = (_bucket_raw[first_pair[0] as Vector4i] as Array)[int(first_pair[1])]
		var stitch_aabb: AABB = first_rf["aabb"]
		for si in range(1, to_stitch.size()):
			var pair: Array = to_stitch[si]
			var rf: Dictionary = (_bucket_raw[pair[0] as Vector4i] as Array)[int(pair[1])]
			stitch_aabb = stitch_aabb.merge(rf["aabb"] as AABB)
		stitch_aabb = stitch_aabb.grow(SNAP_EPS * 4.0)

		var vert_by_key := {}
		var uverts: Array[Vector3] = []
		for key in _ordered_bucket_keys:
			if not _bucket_aabb.has(key) or not _aabb_touches(_bucket_aabb[key] as AABB, stitch_aabb):
				continue
			var raw_list: Array = _bucket_raw[key]
			for ri in raw_list.size():
				var rf: Dictionary = raw_list[ri]
				if not _aabb_touches(rf["aabb"] as AABB, stitch_aabb):
					continue
				var fv: PackedVector3Array = rf["verts"]
				for vi in fv.size():
					var vk := _pos_key(fv[vi])
					if not vert_by_key.has(vk):
						vert_by_key[vk] = uverts.size()
						uverts.append(fv[vi])
		var hash_data := _build_vertex_edge_hashes(uverts)
		var by_yz: Dictionary = hash_data["by_yz"]
		var by_xz: Dictionary = hash_data["by_xz"]
		var by_xy: Dictionary = hash_data["by_xy"]
		var x_order: Array[Array] = hash_data["x_order"]

		for si in to_stitch.size():
			var pair: Array = to_stitch[si]
			var k: Vector4i = pair[0]
			var ri := int(pair[1])
			var rf: Dictionary = (_bucket_raw[k] as Array)[ri]
			var st := _stitch_single_face(rf, uverts, by_yz, by_xz, by_xy, x_order)
			_populate_face_tri_cache(st)
			var st_arr: Array = _bucket_stitched[k]
			st_arr[ri] = st

	for mk: Vector4i in mesh_dirty_keys:
		if _bucket_stitched.has(mk):
			_rebuild_bucket_mesh(mk)

	_flatten_exposed()


func _solve_bucket_raw(key: Vector4i) -> Dictionary:
	var meta: Dictionary = _bucket_meta[key]
	var bn: Vector3 = meta["n"]
	var bd := float(meta["d"])
	var face_list: Array = _bucket_faces[key]
	var pos_list: Array[Dictionary] = []
	var neg_list: Array[Dictionary] = []
	for idx in face_list.size():
		var ref: Vector2i = face_list[idx]
		var ci := ref.x
		var fi := ref.y
		var cell: Dictionary = _cells[ci]
		var verts: PackedVector3Array = cell["verts"]
		var f: Dictionary = (cell["faces"] as Array)[fi]
		var n: Vector3 = f["normal"]
		var d := float(f["d"])
		var fv: PackedInt32Array = f["verts"]
		var poly3 := PackedVector3Array()
		poly3.resize(fv.size())
		for k in fv.size():
			poly3[k] = verts[fv[k]]
		var entry := {
			"verts": poly3, "normal": n, "d": d, "tag": int(f["tag"]),
			"cell": ci, "local_face": fi, "aabb": _compute_aabb(poly3),
		}
		if bn.dot(n) >= 0.0:
			pos_list.append(entry)
		else:
			neg_list.append(entry)
	var raw_out: Array[Dictionary] = []
	if neg_list.is_empty():
		return {"raw": pos_list, "one_sided": true}
	if pos_list.is_empty():
		return {"raw": neg_list, "one_sided": true}
	var frame := _plane_frame(bn)
	var u: Vector3 = frame["u"]
	var v: Vector3 = frame["v"]
	var pos_2d := _project_entries(pos_list, u, v)
	var neg_2d := _project_entries(neg_list, u, v)
	_emit_subtracted_side(pos_2d, neg_2d, bn, bd, u, v, true, raw_out)
	_emit_subtracted_side(neg_2d, pos_2d, -bn, -bd, u, v, false, raw_out)
	return {"raw": raw_out, "one_sided": false}


func _rebuild_bucket_aabb(key: Vector4i) -> void:
	var raw_list: Array = _bucket_raw[key]
	if raw_list.is_empty():
		_bucket_aabb.erase(key)
		return
	var box: AABB = (raw_list[0] as Dictionary)["aabb"]
	for ri in range(1, raw_list.size()):
		box = box.merge((raw_list[ri] as Dictionary)["aabb"] as AABB)
	_bucket_aabb[key] = box


func _rebuild_bucket_mesh(key: Vector4i) -> void:
	var st_list: Array = _bucket_stitched[key]
	var total_indices := 0
	for si in st_list.size():
		total_indices += ((st_list[si] as Dictionary)["tri_indices"] as PackedInt32Array).size()
	var bv := PackedVector3Array()
	var bn := PackedVector3Array()
	var buv := PackedVector2Array()
	var bcol := PackedColorArray()
	var bi := PackedInt32Array()
	bi.resize(total_indices)
	var cursor := 0
	for si in st_list.size():
		var f: Dictionary = st_list[si]
		var base := bv.size()
		bv.append_array(f["verts"] as PackedVector3Array)
		bn.append_array(f["tri_normals"] as PackedVector3Array)
		buv.append_array(f["tri_uvs"] as PackedVector2Array)
		bcol.append_array(f["tri_colors"] as PackedColorArray)
		var lt: PackedInt32Array = f["tri_indices"]
		for k in lt.size():
			bi[cursor] = base + lt[k]
			cursor += 1
	_bucket_mesh[key] = {"verts": bv, "normals": bn, "uvs": buv, "colors": bcol, "indices": bi}


func _flatten_exposed() -> void:
	var total := 0
	for key in _ordered_bucket_keys:
		total += (_bucket_stitched[key] as Array).size()
	_exposed.resize(total)
	var dst := 0
	for key in _ordered_bucket_keys:
		var st_list: Array = _bucket_stitched[key]
		for si in st_list.size():
			_exposed[dst] = st_list[si] as Dictionary
			dst += 1


static func _sorted_plane_keys(meta_dict: Dictionary) -> Array[Vector4i]:
	var keys: Array[Vector4i] = []
	for k: Vector4i in meta_dict:
		keys.append(k)
	keys.sort_custom(func(a: Vector4i, b: Vector4i) -> bool:
		if a.x != b.x:
			return a.x < b.x
		if a.y != b.y:
			return a.y < b.y
		if a.z != b.z:
			return a.z < b.z
		return a.w < b.w)
	return keys


static func _insert_sorted_face_ref(arr: Array, value: Vector2i) -> void:
	for i in arr.size():
		var cur: Vector2i = arr[i]
		if cur == value:
			return
		if cur.x > value.x or (cur.x == value.x and cur.y > value.y):
			arr.insert(i, value)
			return
	arr.append(value)


static func _remove_face_ref(arr: Array, value: Vector2i) -> void:
	var pos := arr.find(value)
	if pos >= 0:
		arr.remove_at(pos)


static func _cell_face_unchanged(old_cell: Dictionary, ofi: int, new_cell: Dictionary, nfi: int) -> bool:
	var of: Dictionary = (old_cell["faces"] as Array)[ofi]
	var nf: Dictionary = (new_cell["faces"] as Array)[nfi]
	if int(of["tag"]) != int(nf["tag"]):
		return false
	var on: Vector3 = of["normal"]
	var nn: Vector3 = nf["normal"]
	if on.dot(nn) < 0.999999 or absf(float(of["d"]) - float(nf["d"])) > 1e-6:
		return false
	var ofv: PackedInt32Array = of["verts"]
	var nfv: PackedInt32Array = nf["verts"]
	if ofv.size() != nfv.size():
		return false
	var ov: PackedVector3Array = old_cell["verts"]
	var nv: PackedVector3Array = new_cell["verts"]
	for k in ofv.size():
		if ov[ofv[k]].distance_squared_to(nv[nfv[k]]) > 1e-12:
			return false
	return true


static func _aabb_touches(a: AABB, b: AABB) -> bool:
	return (a.position.x <= b.end.x and a.end.x >= b.position.x
			and a.position.y <= b.end.y and a.end.y >= b.position.y
			and a.position.z <= b.end.z and a.end.z >= b.position.z)


static func _poly_bounds_2d(poly: PackedVector2Array) -> Array[Vector2]:
	var lo := Vector2(INF, INF)
	var hi := Vector2(-INF, -INF)
	for k in poly.size():
		var pt := poly[k]
		lo.x = minf(lo.x, pt.x)
		lo.y = minf(lo.y, pt.y)
		hi.x = maxf(hi.x, pt.x)
		hi.y = maxf(hi.y, pt.y)
	return [lo, hi]


static func _is_axis_rect_2d(poly: PackedVector2Array, lo: Vector2, hi: Vector2) -> bool:
	if poly.size() != 4:
		return false
	for k in 4:
		var pt := poly[k]
		var on_x := absf(pt.x - lo.x) <= SNAP_EPS or absf(pt.x - hi.x) <= SNAP_EPS
		var on_y := absf(pt.y - lo.y) <= SNAP_EPS or absf(pt.y - hi.y) <= SNAP_EPS
		if not (on_x and on_y):
			return false
	var rect_area := (hi.x - lo.x) * (hi.y - lo.y)
	return rect_area > AREA_EPS and absf(absf(_poly_signed_area_2d(poly)) - rect_area) <= AREA_EPS * 4.0


func _project_entries(entries: Array, u: Vector3, v: Vector3) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for entry: Dictionary in entries:
		var p3: PackedVector3Array = entry["verts"]
		var p2 := PackedVector2Array()
		p2.resize(p3.size())
		var lo := Vector2(INF, INF)
		var hi := Vector2(-INF, -INF)
		for k in p3.size():
			var pt := Vector2(p3[k].dot(u), p3[k].dot(v))
			p2[k] = pt
			lo.x = minf(lo.x, pt.x)
			lo.y = minf(lo.y, pt.y)
			hi.x = maxf(hi.x, pt.x)
			hi.y = maxf(hi.y, pt.y)
		out.append({"entry": entry, "p2": p2, "lo": lo, "hi": hi, "is_rect": _is_axis_rect_2d(p2, lo, hi)})
	return out


func _emit_subtracted_side(subject_list: Array[Dictionary], cutter_list: Array[Dictionary], normal: Vector3,
		d_val: float, u: Vector3, v: Vector3, is_pos: bool, out: Array[Dictionary]) -> void:
	for si in subject_list.size():
		var subj: Dictionary = subject_list[si]
		var entry: Dictionary = subj["entry"]
		var pieces: Array[Dictionary] = [{"poly": subj["p2"] as PackedVector2Array, "lo": subj["lo"] as Vector2, "hi": subj["hi"] as Vector2}]
		var slo: Vector2 = subj["lo"]
		var shi: Vector2 = subj["hi"]
		for ci in cutter_list.size():
			var cut: Dictionary = cutter_list[ci]
			var clo: Vector2 = cut["lo"]
			var chi: Vector2 = cut["hi"]
			if shi.x <= clo.x + SNAP_EPS or chi.x <= slo.x + SNAP_EPS:
				continue
			if shi.y <= clo.y + SNAP_EPS or chi.y <= slo.y + SNAP_EPS:
				continue
			var cut_is_rect := bool(cut["is_rect"])
			var cut_poly: PackedVector2Array = cut["p2"]
			var cut_ccw := PackedVector2Array()
			var next_pieces: Array[Dictionary] = []
			for pitem in pieces:
				var plo: Vector2 = pitem["lo"]
				var phi: Vector2 = pitem["hi"]
				if phi.x <= clo.x + SNAP_EPS or chi.x <= plo.x + SNAP_EPS or phi.y <= clo.y + SNAP_EPS or chi.y <= plo.y + SNAP_EPS:
					next_pieces.append(pitem)
					continue
				if cut_is_rect and clo.x <= plo.x + SNAP_EPS and chi.x >= phi.x - SNAP_EPS and clo.y <= plo.y + SNAP_EPS and chi.y >= phi.y - SNAP_EPS:
					continue
				if cut_ccw.is_empty():
					cut_ccw = cut_poly if _poly_signed_area_2d(cut_poly) > 0.0 else _reverse_vec2(cut_poly)
				var sub := _subtract_convex_2d(pitem["poly"] as PackedVector2Array, cut_ccw)
				for sp in sub:
					var sb := _poly_bounds_2d(sp)
					next_pieces.append({"poly": sp, "lo": sb[0], "hi": sb[1]})
			pieces = next_pieces
			if pieces.is_empty():
				break
		var origin_on_plane := normal * d_val
		for pitem in pieces:
			var poly: PackedVector2Array = pitem["poly"]
			if poly.size() < 3 or absf(_poly_signed_area_2d(poly)) <= AREA_EPS:
				continue
			# Guarantee Godot CW winding when viewed from `normal`.
			var want_neg := is_pos
			var s_area := _poly_signed_area_2d(poly)
			var ordered := poly if ((s_area < 0.0) == want_neg) else _reverse_vec2(poly)
			var p3 := PackedVector3Array()
			p3.resize(ordered.size())
			for k in ordered.size():
				p3[k] = origin_on_plane + u * ordered[k].x + v * ordered[k].y
			out.append({
				"verts": p3, "normal": normal, "d": d_val, "aabb": _compute_aabb(p3),
				"tag": int(entry["tag"]), "cell": int(entry["cell"]), "local_face": int(entry["local_face"]),
			})


static func _build_vertex_edge_hashes(uverts: Array[Vector3]) -> Dictionary:
	var by_yz := {}
	var by_xz := {}
	var by_xy := {}
	var x_order: Array[Array] = []
	x_order.resize(uverts.size())
	for idx in uverts.size():
		var p := uverts[idx]
		x_order[idx] = [p.x, idx]
		_hash_axis_pair(by_yz, p.y, p.z, idx)
		_hash_axis_pair(by_xz, p.x, p.z, idx)
		_hash_axis_pair(by_xy, p.x, p.y, idx)
	x_order.sort_custom(func(a: Array, b: Array) -> bool:
		return float(a[0]) < float(b[0]) if float(a[0]) != float(b[0]) else int(a[1]) < int(b[1]))
	return {"by_yz": by_yz, "by_xz": by_xz, "by_xy": by_xy, "x_order": x_order}


static func _stitch_single_face(f: Dictionary, uverts: Array[Vector3], by_yz: Dictionary, by_xz: Dictionary,
		by_xy: Dictionary, x_order: Array[Array]) -> Dictionary:
	var fv: PackedVector3Array = f["verts"]
	var count := fv.size()
	var stitched := PackedVector3Array()
	var cen := Vector3.ZERO
	var snap_sq := SNAP_EPS * SNAP_EPS
	for vi in count:
		var a := fv[vi]
		var b := fv[(vi + 1) % count]
		if stitched.is_empty() or stitched[stitched.size() - 1].distance_squared_to(a) > snap_sq:
			stitched.append(a)
		cen += a
		var ab := b - a
		var len_sq := ab.length_squared()
		if len_sq <= 1e-10:
			continue
		var candidates := _edge_vertex_candidates(a, b, ab, by_yz, by_xz, by_xy, x_order)
		var inserts: Array[Array] = []
		for cidx_raw in candidates:
			var cidx := int(cidx_raw)
			var p := uverts[cidx]
			if p.distance_squared_to(a) <= snap_sq or p.distance_squared_to(b) <= snap_sq:
				continue
			var t := (p - a).dot(ab) / len_sq
			if t <= 0.0 or t >= 1.0:
				continue
			var proj := a + ab * t
			if p.distance_squared_to(proj) <= snap_sq:
				inserts.append([t, p])
		if inserts.size() > 1:
			inserts.sort_custom(func(x: Array, y: Array) -> bool: return float(x[0]) < float(y[0]))
		for item in inserts:
			var pt: Vector3 = item[1]
			if stitched.is_empty() or stitched[stitched.size() - 1].distance_squared_to(pt) > snap_sq:
				stitched.append(pt)
	if stitched.size() >= 2 and stitched[0].distance_squared_to(stitched[stitched.size() - 1]) <= snap_sq:
		stitched.resize(stitched.size() - 1)
	return {
		"verts": stitched, "normal": f["normal"], "d": float(f["d"]), "aabb": f["aabb"],
		"tag": int(f["tag"]), "cell": int(f["cell"]), "local_face": int(f["local_face"]),
		"centroid": cen / float(count),
	}


static func _hash_axis_pair(table: Dictionary, c0: float, c1: float, idx: int) -> void:
	var a0 := floori((c0 - SNAP_EPS) / EDGE_HASH_CELL)
	var a1 := floori((c0 + SNAP_EPS) / EDGE_HASH_CELL)
	var b0 := floori((c1 - SNAP_EPS) / EDGE_HASH_CELL)
	var b1 := floori((c1 + SNAP_EPS) / EDGE_HASH_CELL)
	for ia in range(a0, a1 + 1):
		for ib in range(b0, b1 + 1):
			var k := Vector2i(ia, ib)
			if not table.has(k):
				table[k] = [idx]
			else:
				(table[k] as Array).append(idx)


static func _edge_vertex_candidates(a: Vector3, b: Vector3, ab: Vector3, by_yz: Dictionary, by_xz: Dictionary,
		by_xy: Dictionary, x_order: Array[Array]) -> Array:
	if absf(ab.y) <= SNAP_EPS and absf(ab.z) <= SNAP_EPS:
		var k := Vector2i(floori(a.y / EDGE_HASH_CELL), floori(a.z / EDGE_HASH_CELL))
		return by_yz.get(k, []) as Array
	if absf(ab.x) <= SNAP_EPS and absf(ab.z) <= SNAP_EPS:
		var k := Vector2i(floori(a.x / EDGE_HASH_CELL), floori(a.z / EDGE_HASH_CELL))
		return by_xz.get(k, []) as Array
	if absf(ab.x) <= SNAP_EPS and absf(ab.y) <= SNAP_EPS:
		var k := Vector2i(floori(a.x / EDGE_HASH_CELL), floori(a.y / EDGE_HASH_CELL))
		return by_xy.get(k, []) as Array
	# General diagonal edge (e.g. ramp slope): X-interval binary search.
	var lo_x := minf(a.x, b.x) - SNAP_EPS
	var hi_x := maxf(a.x, b.x) + SNAP_EPS
	var lo_i := 0
	var hi_i := x_order.size()
	while lo_i < hi_i:
		@warning_ignore("integer_division")
		var mid := (lo_i + hi_i) / 2
		if float(x_order[mid][0]) < lo_x:
			lo_i = mid + 1
		else:
			hi_i = mid
	var out: Array = []
	for idx in range(lo_i, x_order.size()):
		if float(x_order[idx][0]) > hi_x:
			break
		out.append(int(x_order[idx][1]))
	return out


# --- triangulation, level-metre UV1 & deterministic shelf-packed lightmap UV2 -----------------------------------


static func _populate_face_tri_cache(f: Dictionary) -> void:
	var fv: PackedVector3Array = f["verts"]
	var vcount := fv.size()
	var n: Vector3 = f["normal"]
	var col := _tag_color(int(f["tag"]))
	var uv_axes := _world_metre_axes(n)
	var ux: Vector3 = uv_axes["u"]
	var vy: Vector3 = uv_axes["v"]
	var frame := _plane_frame(n)
	var fu: Vector3 = frame["u"]
	var fv_axis: Vector3 = frame["v"]
	var fn := PackedVector3Array()
	fn.resize(vcount)
	var fuv := PackedVector2Array()
	fuv.resize(vcount)
	var fcol := PackedColorArray()
	fcol.resize(vcount)
	var p2 := PackedVector2Array()
	p2.resize(vcount)
	var min_u := INF
	var min_v := INF
	var max_u := -INF
	var max_v := -INF
	for vi in vcount:
		var p := fv[vi]
		fn[vi] = n
		fuv[vi] = Vector2(p.dot(ux), p.dot(vy))
		fcol[vi] = col
		var lu := p.dot(fu)
		var lv := p.dot(fv_axis)
		p2[vi] = Vector2(lu, lv)
		min_u = minf(min_u, lu)
		min_v = minf(min_v, lv)
		max_u = maxf(max_u, lu)
		max_v = maxf(max_v, lv)
	f["tri_normals"] = fn
	f["tri_uvs"] = fuv
	f["tri_colors"] = fcol
	f["tri_indices"] = _ear_clip_cw_convex(p2)
	f["p2"] = p2
	f["p2_min"] = Vector2(min_u, min_v)
	f["p2_size"] = Vector2(maxf(max_u - min_u, 1e-4), maxf(max_v - min_v, 1e-4))


func _triangulate_exposed(include_uv2: bool, texel_size: float) -> Dictionary:
	_ensure_exposed()
	if not include_uv2 and not _tri_data_cache.is_empty():
		return _tri_data_cache

	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var colors := PackedColorArray()
	var indices := PackedInt32Array()
	var lm_hint := Vector2i(64, 64)

	if not include_uv2:
		var total_indices := 0
		for key in _ordered_bucket_keys:
			total_indices += ((_bucket_mesh[key] as Dictionary)["indices"] as PackedInt32Array).size()
		indices.resize(total_indices)
		var idx_cursor := 0
		for key in _ordered_bucket_keys:
			var bm: Dictionary = _bucket_mesh[key]
			var bv: PackedVector3Array = bm["verts"]
			if bv.is_empty():
				continue
			var base := verts.size()
			verts.append_array(bv)
			normals.append_array(bm["normals"] as PackedVector3Array)
			uvs.append_array(bm["uvs"] as PackedVector2Array)
			colors.append_array(bm["colors"] as PackedColorArray)
			var bi: PackedInt32Array = bm["indices"]
			for k in bi.size():
				indices[idx_cursor] = base + bi[k]
				idx_cursor += 1
		var res_fast := {
			"vertices": verts, "normals": normals, "uvs": uvs, "uv2s": uv2s,
			"colors": colors, "indices": indices, "lightmap_size_hint": lm_hint,
		}
		_tri_data_cache = res_fast
		return res_fast

	var total_uv2_indices := 0
	for fi in _exposed.size():
		total_uv2_indices += ((_exposed[fi] as Dictionary)["tri_indices"] as PackedInt32Array).size()
	indices.resize(total_uv2_indices)
	var charts: Array[Dictionary] = []
	var face_vert_ranges: Array[Vector2i] = []
	var uv2_idx_cursor := 0

	for fi in _exposed.size():
		var f: Dictionary = _exposed[fi]
		var fv: PackedVector3Array = f["verts"]
		var base := verts.size()
		verts.append_array(fv)
		normals.append_array(f["tri_normals"] as PackedVector3Array)
		uvs.append_array(f["tri_uvs"] as PackedVector2Array)
		colors.append_array(f["tri_colors"] as PackedColorArray)
		var lt: PackedInt32Array = f["tri_indices"]
		for k in lt.size():
			indices[uv2_idx_cursor] = base + lt[k]
			uv2_idx_cursor += 1
		face_vert_ranges.append(Vector2i(base, fv.size()))
		var p2_sz: Vector2 = f["p2_size"]
		charts.append({
			"fi": fi, "p2": f["p2"] as PackedVector2Array, "min": f["p2_min"] as Vector2,
			"w": p2_sz.x, "h": p2_sz.y,
		})

	if not verts.is_empty():
		var packed := _pack_uv2_charts(charts, face_vert_ranges, verts.size(), maxf(texel_size, 0.01))
		uv2s = packed["uv2s"]
		lm_hint = packed["hint"]

	return {
		"vertices": verts, "normals": normals, "uvs": uvs, "uv2s": uv2s,
		"colors": colors, "indices": indices, "lightmap_size_hint": lm_hint,
	}


## Deterministic shelf packing of planar face charts into [0, 1]^2 with uniform texel density and 2-texel gutters.
static func _pack_uv2_charts(charts: Array[Dictionary], ranges: Array[Vector2i], vert_count: int,
		texel_size: float) -> Dictionary:
	var pad := maxf(texel_size * 2.0, 0.02)
	var total_area := 0.0
	var max_side := 0.0
	for ch in charts:
		var w := float(ch["w"])
		var h := float(ch["h"])
		total_area += (w + pad) * (h + pad)
		max_side = maxf(max_side, maxf(w, h) + pad * 2.0)
	var order: Array[int] = []
	order.resize(charts.size())
	for i in charts.size():
		order[i] = i
	order.sort_custom(func(a: int, b: int) -> bool:
		var ha := float(charts[a]["h"])
		var hb := float(charts[b]["h"])
		if absf(ha - hb) > 1e-6:
			return ha > hb
		var wa := float(charts[a]["w"])
		var wb := float(charts[b]["w"])
		if absf(wa - wb) > 1e-6:
			return wa > wb
		return a < b)

	var shelf_w := maxf(max_side, sqrt(total_area) * 1.15)
	var layout := _run_shelf_pack(charts, order, shelf_w, pad)
	if float(layout["height"]) > shelf_w * 1.15:
		shelf_w = maxf(max_side, sqrt(shelf_w * float(layout["height"])) * 1.05)
		layout = _run_shelf_pack(charts, order, shelf_w, pad)
	var atlas_m := maxf(shelf_w, float(layout["height"]))
	var inv_atlas := 1.0 / maxf(atlas_m, 1e-4)
	var uv2s := PackedVector2Array()
	uv2s.resize(vert_count)
	var origins: Array[Vector2] = layout["origins"]
	for i in charts.size():
		var ch: Dictionary = charts[i]
		var p2: PackedVector2Array = ch["p2"]
		var lo: Vector2 = ch["min"]
		var dst := origins[i]
		var rng := ranges[int(ch["fi"])]
		for k in rng.y:
			uv2s[rng.x + k] = (dst + (p2[k] - lo)) * inv_atlas
	var hint_px := clampi(ceili(atlas_m / texel_size), 64, 4096)
	return {"uv2s": uv2s, "hint": Vector2i(hint_px, hint_px)}


static func _run_shelf_pack(charts: Array[Dictionary], order: Array[int], shelf_w: float, pad: float) -> Dictionary:
	var origins: Array[Vector2] = []
	origins.resize(charts.size())
	var cx := pad
	var cy := pad
	var row_h := 0.0
	for idx in order:
		var w := float(charts[idx]["w"])
		var h := float(charts[idx]["h"])
		if cx + w + pad > shelf_w and cx > pad + 1e-6:
			cx = pad
			cy += row_h + pad
			row_h = 0.0
		origins[idx] = Vector2(cx, cy)
		cx += w + pad
		row_h = maxf(row_h, h)
	return {"origins": origins, "height": cy + row_h + pad}


## Ear-clips a convex CW 2D polygon (possibly containing collinear T-junction vertices) with zero degenerate triangles.
## Uses chord-normalized perpendicular distances so 1-ULP float32 jitter on long collinear chains never tricks the
## clipper into removing the last non-collinear corner.
static func _ear_clip_cw_convex(p2: PackedVector2Array) -> PackedInt32Array:
	var n := p2.size()
	if n < 3:
		return PackedInt32Array()
	var loop: Array[int] = []
	loop.resize(n)
	for i in n:
		loop[i] = i
	var out := PackedInt32Array()
	var guard := n * n + 8
	while loop.size() > 3 and guard > 0:
		guard -= 1
		var cut := false
		var sz := loop.size()
		for i in sz:
			var ia := loop[(i + sz - 1) % sz]
			var ib := loop[i]
			var ic := loop[(i + 1) % sz]
			var a := p2[ia]
			var b := p2[ib]
			var c := p2[ic]
			var ac_len := a.distance_to(c)
			var cross2 := (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
			if ac_len > 1e-8 and cross2 < -ac_len * 1e-6:
				# Do not clip an apex whose removal would collapse all remaining vertices onto chord a->c.
				var leaves_area := false
				var rem_thresh := ac_len * COLLINEAR_EPS
				for oi in sz:
					var id_o := loop[oi]
					if id_o == ia or id_o == ib or id_o == ic:
						continue
					var o := p2[id_o]
					var rem_cross := (c.x - a.x) * (o.y - a.y) - (c.y - a.y) * (o.x - a.x)
					if absf(rem_cross) > rem_thresh:
						leaves_area = true
						break
				if not leaves_area:
					continue
				out.append(ia)
				out.append(ib)
				out.append(ic)
				loop.remove_at(i)
				cut = true
				break
		if not cut:
			break
	if loop.size() == 3:
		var a := p2[loop[0]]
		var b := p2[loop[1]]
		var c := p2[loop[2]]
		var cross2 := (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
		if cross2 < -1e-9:
			out.append(loop[0])
			out.append(loop[1])
			out.append(loop[2])
	return out


# --- internal: convex cell CSG, clipping & 2D polygon helpers ---------------------------------------------------


func _insert_cell_disjoint(new_cell: Dictionary) -> void:
	if new_cell.is_empty() or _cell_volume(new_cell) <= MIN_VOL:
		return
	var new_aabb: AABB = new_cell["aabb"]
	var planes := _cell_planes(new_cell)
	var next_cells: Array[Dictionary] = []
	for ci in _cells.size():
		var existing: Dictionary = _cells[ci]
		if not _aabb_overlaps(existing["aabb"] as AABB, new_aabb, SNAP_EPS):
			next_cells.append(existing)
			continue
		var res := _subtract_planes_from_cell(existing, planes, TAG_SOLID)
		if res["changed"]:
			for piece: Dictionary in res["pieces"]:
				next_cells.append(piece)
		else:
			next_cells.append(existing)
	next_cells.append(new_cell)
	_cells = next_cells
	_invalidate_full()


func _subtract_cell_from_others(source_idx: int) -> bool:
	var src: Dictionary = _cells[source_idx]
	var src_aabb: AABB = src["aabb"]
	var planes := _cell_planes(src)
	var next_cells: Array[Dictionary] = []
	var others_changed := false
	for ci in _cells.size():
		if ci == source_idx:
			next_cells.append(src)
			continue
		var other: Dictionary = _cells[ci]
		if not _aabb_overlaps(other["aabb"] as AABB, src_aabb, SNAP_EPS):
			next_cells.append(other)
			continue
		var res := _subtract_planes_from_cell(other, planes, TAG_SOLID)
		if res["changed"]:
			others_changed = true
			for piece: Dictionary in res["pieces"]:
				next_cells.append(piece)
		else:
			next_cells.append(other)
	_cells = next_cells
	return others_changed


static func _subtract_planes_from_cell(cell: Dictionary, planes: Array[Plane], cut_tag: int) -> Dictionary:
	var rem := cell
	var pieces: Array[Dictionary] = []
	for pi in planes.size():
		var pl := planes[pi]
		var outside := _clip_cell_by_plane(rem, Plane(-pl.normal, -pl.d), cut_tag)
		var inside := _clip_cell_by_plane(rem, pl, cut_tag)
		if not outside.is_empty() and _cell_volume(outside) > MIN_VOL:
			pieces.append(outside)
		if inside.is_empty() or _cell_volume(inside) <= MIN_VOL:
			# Zero volumetric intersection between `cell` and the cutting solid: keep original cell unfragmented.
			return {"changed": false, "pieces": [cell]}
		rem = inside
	return {"changed": true, "pieces": pieces}


## Clips convex `cell` to the half-space `plane.distance_to(p) <= 0`. Returns `{}` if clipped away.
static func _clip_cell_by_plane(cell: Dictionary, plane: Plane, cap_tag: int) -> Dictionary:
	var verts: PackedVector3Array = cell["verts"]
	var v_count := verts.size()
	var dists := PackedFloat32Array()
	dists.resize(v_count)
	var min_d := INF
	var max_d := -INF
	for vi in v_count:
		var d := plane.distance_to(verts[vi])
		dists[vi] = d
		min_d = minf(min_d, d)
		max_d = maxf(max_d, d)
	if max_d <= SNAP_EPS:
		return cell
	if min_d >= -SNAP_EPS:
		return {}

	var new_verts := PackedVector3Array()
	var old_to_new := PackedInt32Array()
	old_to_new.resize(v_count)
	old_to_new.fill(-1)
	for vi in v_count:
		if dists[vi] <= SNAP_EPS:
			old_to_new[vi] = new_verts.size()
			new_verts.append(verts[vi])

	var edge_vert := {}
	var cap_set := {}
	var new_faces: Array[Dictionary] = []
	var src_faces: Array = cell["faces"]
	for fi in src_faces.size():
		var f: Dictionary = src_faces[fi]
		var fv: PackedInt32Array = f["verts"]
		var fsz := fv.size()
		var out_loop := PackedInt32Array()
		for k in fsz:
			var a := fv[k]
			var b := fv[(k + 1) % fsz]
			var da := dists[a]
			var db := dists[b]
			if da <= SNAP_EPS:
				var na := old_to_new[a]
				if out_loop.is_empty() or out_loop[out_loop.size() - 1] != na:
					out_loop.append(na)
				if absf(da) <= SNAP_EPS:
					cap_set[na] = true
			if (da > SNAP_EPS and db < -SNAP_EPS) or (da < -SNAP_EPS and db > SNAP_EPS):
				var ekey := Vector2i(mini(a, b), maxi(a, b))
				var ni: int
				if edge_vert.has(ekey):
					ni = int(edge_vert[ekey])
				else:
					var lo_i := ekey.x
					var hi_i := ekey.y
					var d_lo := dists[lo_i]
					var d_hi := dists[hi_i]
					var t := clampf(d_lo / (d_lo - d_hi), 0.0, 1.0)
					var p := verts[lo_i].lerp(verts[hi_i], t)
					ni = new_verts.size()
					new_verts.append(p)
					edge_vert[ekey] = ni
				if out_loop.is_empty() or out_loop[out_loop.size() - 1] != ni:
					out_loop.append(ni)
				cap_set[ni] = true
		if out_loop.size() >= 2 and out_loop[0] == out_loop[out_loop.size() - 1]:
			out_loop.resize(out_loop.size() - 1)
		if out_loop.size() >= 3 and _face_area_3d(new_verts, out_loop) > AREA_EPS:
			new_faces.append({"verts": out_loop, "normal": f["normal"], "d": float(f["d"]), "tag": int(f["tag"])})

	# Build cap face on `plane` from all kept/cut vertices lying on `plane`, sorted CW seen from `+plane.normal`.
	if cap_set.size() >= 3:
		var cap_ids: Array[int] = []
		for vid: int in cap_set:
			cap_ids.append(vid)
		var cap_loop := _sort_face_cw(new_verts, cap_ids, plane.normal)
		if cap_loop.size() >= 3 and _face_area_3d(new_verts, cap_loop) > AREA_EPS:
			new_faces.append({"verts": cap_loop, "normal": plane.normal, "d": plane.d, "tag": cap_tag})

	if new_faces.size() < 4:
		return {}
	return _compact_cell(new_verts, new_faces)


static func _compact_cell(verts: PackedVector3Array, faces: Array[Dictionary]) -> Dictionary:
	var remap := PackedInt32Array()
	remap.resize(verts.size())
	remap.fill(-1)
	var out_verts := PackedVector3Array()
	var out_faces: Array[Dictionary] = []
	for fi in faces.size():
		var f: Dictionary = faces[fi]
		var fv: PackedInt32Array = f["verts"]
		var nfv := PackedInt32Array()
		nfv.resize(fv.size())
		for k in fv.size():
			var old_i := fv[k]
			if remap[old_i] == -1:
				remap[old_i] = out_verts.size()
				out_verts.append(verts[old_i])
			nfv[k] = remap[old_i]
		out_faces.append({"verts": nfv, "normal": f["normal"], "d": float(f["d"]), "tag": int(f["tag"])})
	return {"verts": out_verts, "faces": out_faces, "aabb": _compute_aabb(out_verts)}


static func _build_cell_from_planes(planes: Array[Plane], tags: PackedInt32Array) -> Dictionary:
	var n_pl := planes.size()
	var verts := PackedVector3Array()
	var seen := {}
	for i in n_pl:
		for j in range(i + 1, n_pl):
			for k in range(j + 1, n_pl):
				var hit: Variant = planes[i].intersect_3(planes[j], planes[k])
				if hit == null:
					continue
				var p: Vector3 = hit
				if not p.is_finite():
					continue
				var inside := true
				for m in n_pl:
					if planes[m].distance_to(p) > SNAP_EPS:
						inside = false
						break
				if not inside:
					continue
				var pk := _pos_key(p)
				if not seen.has(pk):
					seen[pk] = verts.size()
					verts.append(p)
	if verts.size() < 4:
		return {}
	var faces: Array[Dictionary] = []
	for m in n_pl:
		var on_plane: Array[int] = []
		for vi in verts.size():
			if absf(planes[m].distance_to(verts[vi])) <= SNAP_EPS * 2.0:
				on_plane.append(vi)
		if on_plane.size() < 3:
			continue
		var loop := _sort_face_cw(verts, on_plane, planes[m].normal)
		if loop.size() >= 3 and _face_area_3d(verts, loop) > AREA_EPS:
			faces.append({"verts": loop, "normal": planes[m].normal, "d": planes[m].d, "tag": tags[m]})
	if faces.size() < 4:
		return {}
	return _compact_cell(verts, faces)


static func _make_box_cell(lo: Vector3, hi: Vector3, tag: int) -> Dictionary:
	var verts := PackedVector3Array([
		Vector3(lo.x, lo.y, lo.z), # 0
		Vector3(hi.x, lo.y, lo.z), # 1
		Vector3(hi.x, hi.y, lo.z), # 2
		Vector3(lo.x, hi.y, lo.z), # 3
		Vector3(lo.x, lo.y, hi.z), # 4
		Vector3(hi.x, lo.y, hi.z), # 5
		Vector3(hi.x, hi.y, hi.z), # 6
		Vector3(lo.x, hi.y, hi.z), # 7
	])
	# Outward CW loops verified against Godot front-face rule ((c - a).cross(b - a) == +normal).
	var faces: Array[Dictionary] = [
		{"verts": PackedInt32Array([4, 7, 6, 5]), "normal": Vector3.BACK, "d": hi.z, "tag": tag},
		{"verts": PackedInt32Array([0, 1, 2, 3]), "normal": Vector3.FORWARD, "d": -lo.z, "tag": tag},
		{"verts": PackedInt32Array([1, 5, 6, 2]), "normal": Vector3.RIGHT, "d": hi.x, "tag": tag},
		{"verts": PackedInt32Array([0, 3, 7, 4]), "normal": Vector3.LEFT, "d": -lo.x, "tag": tag},
		{"verts": PackedInt32Array([3, 2, 6, 7]), "normal": Vector3.UP, "d": hi.y, "tag": tag},
		{"verts": PackedInt32Array([0, 4, 5, 1]), "normal": Vector3.DOWN, "d": -lo.y, "tag": tag},
	]
	return {"verts": verts, "faces": faces, "aabb": AABB(lo, hi - lo)}


static func _make_oriented_box_cell(origin: Vector3, basis: Basis, lo: Vector3, hi: Vector3, tag: int) -> Dictionary:
	var local := PackedVector3Array([
		Vector3(lo.x, lo.y, lo.z), Vector3(hi.x, lo.y, lo.z), Vector3(hi.x, hi.y, lo.z), Vector3(lo.x, hi.y, lo.z),
		Vector3(lo.x, lo.y, hi.z), Vector3(hi.x, lo.y, hi.z), Vector3(hi.x, hi.y, hi.z), Vector3(lo.x, hi.y, hi.z),
	])
	var verts := PackedVector3Array()
	verts.resize(8)
	for vi in 8:
		verts[vi] = origin + basis * local[vi]
	var face_defs: Array[Array] = [
		[PackedInt32Array([4, 7, 6, 5]), basis.z],
		[PackedInt32Array([0, 1, 2, 3]), -basis.z],
		[PackedInt32Array([1, 5, 6, 2]), basis.x],
		[PackedInt32Array([0, 3, 7, 4]), -basis.x],
		[PackedInt32Array([3, 2, 6, 7]), basis.y],
		[PackedInt32Array([0, 4, 5, 1]), -basis.y],
	]
	var faces: Array[Dictionary] = []
	for fd in face_defs:
		faces.append(_make_face_checked(verts, fd[0] as PackedInt32Array, fd[1] as Vector3, tag))
	return {"verts": verts, "faces": faces, "aabb": _compute_aabb(verts)}


static func _make_face_checked(verts: PackedVector3Array, loop: PackedInt32Array, normal: Vector3, tag: int) -> Dictionary:
	var n := normal.normalized()
	var fv := loop.duplicate()
	var cross := Vector3.ZERO
	var p0 := verts[fv[0]]
	for k in range(1, fv.size() - 1):
		cross += (verts[fv[k + 1]] - p0).cross(verts[fv[k]] - p0)
	if cross.dot(n) < 0.0:
		fv.reverse()
	return {"verts": fv, "normal": n, "d": n.dot(verts[fv[0]]), "tag": tag}


static func _sort_face_cw(verts: PackedVector3Array, ids: Array[int], normal: Vector3) -> PackedInt32Array:
	var cen := Vector3.ZERO
	for id in ids:
		cen += verts[id]
	cen /= float(ids.size())
	var frame := _plane_frame(normal)
	var u: Vector3 = frame["u"]
	var v: Vector3 = frame["v"]
	var keyed: Array[Array] = []
	for id in ids:
		var rel := verts[id] - cen
		keyed.append([atan2(rel.dot(v), rel.dot(u)), id])
	# Descending angle gives CW when u x v = +normal.
	keyed.sort_custom(func(a: Array, b: Array) -> bool:
		return float(a[0]) > float(b[0]) if float(a[0]) != float(b[0]) else int(a[1]) < int(b[1]))
	var loop := PackedInt32Array()
	loop.resize(keyed.size())
	for k in keyed.size():
		loop[k] = int(keyed[k][1])
	var cross := Vector3.ZERO
	var p0 := verts[loop[0]]
	for k in range(1, loop.size() - 1):
		cross += (verts[loop[k + 1]] - p0).cross(verts[loop[k]] - p0)
	if cross.dot(normal) < 0.0:
		loop.reverse()
	return loop


static func _subtract_convex_2d(subject: PackedVector2Array, cutter_ccw: PackedVector2Array) -> Array[PackedVector2Array]:
	var rem := subject
	var pieces: Array[PackedVector2Array] = []
	var n := cutter_ccw.size()
	for i in n:
		var e0 := cutter_ccw[i]
		var e1 := cutter_ccw[(i + 1) % n]
		var edge := e1 - e0
		var elen := edge.length()
		if elen <= 1e-8:
			continue
		var en := Vector2(edge.y, -edge.x) / elen  # outward normal of CCW cutter
		var outside := _clip_poly_2d(rem, e0, -en)
		var inside := _clip_poly_2d(rem, e0, en)
		if outside.size() >= 3 and absf(_poly_signed_area_2d(outside)) > AREA_EPS:
			pieces.append(outside)
		if inside.size() < 3 or absf(_poly_signed_area_2d(inside)) <= AREA_EPS:
			return [subject]
		rem = inside
	return pieces


## Clips a 2D polygon to half-plane `(p - origin).dot(outward_n) <= SNAP_EPS`.
static func _clip_poly_2d(poly: PackedVector2Array, origin: Vector2, outward_n: Vector2) -> PackedVector2Array:
	var n := poly.size()
	if n < 3:
		return PackedVector2Array()
	var out := PackedVector2Array()
	for i in n:
		var a := poly[i]
		var b := poly[(i + 1) % n]
		var da := (a - origin).dot(outward_n)
		var db := (b - origin).dot(outward_n)
		if da <= SNAP_EPS:
			if out.is_empty() or out[out.size() - 1].distance_squared_to(a) > 1e-10:
				out.append(a)
		if (da > SNAP_EPS and db < -SNAP_EPS) or (da < -SNAP_EPS and db > SNAP_EPS):
			var t := clampf(da / (da - db), 0.0, 1.0)
			var p := a.lerp(b, t)
			if out.is_empty() or out[out.size() - 1].distance_squared_to(p) > 1e-10:
				out.append(p)
	if out.size() >= 2 and out[0].distance_squared_to(out[out.size() - 1]) <= 1e-10:
		out.resize(out.size() - 1)
	return out


static func _poly_signed_area_2d(poly: PackedVector2Array) -> float:
	var n := poly.size()
	var sum := 0.0
	for i in n:
		var a := poly[i]
		var b := poly[(i + 1) % n]
		sum += a.x * b.y - b.x * a.y
	return sum * 0.5


static func _reverse_vec2(poly: PackedVector2Array) -> PackedVector2Array:
	var out := poly.duplicate()
	out.reverse()
	return out


static func _neighbors_perpendicular(faces: Array, fi: int, normal: Vector3) -> bool:
	var fset := {}
	var fv: PackedInt32Array = faces[fi]["verts"]
	for k in fv.size():
		fset[fv[k]] = true
	for idx in faces.size():
		if idx == fi:
			continue
		var ov: PackedInt32Array = faces[idx]["verts"]
		var shared := false
		for k in ov.size():
			if fset.has(ov[k]):
				shared = true
				break
		if shared and absf((faces[idx]["normal"] as Vector3).dot(normal)) > 1e-4:
			return false
	return true


static func _clone_faces(faces: Array) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	out.resize(faces.size())
	for fi in faces.size():
		var f: Dictionary = faces[fi]
		out[fi] = {
			"verts": (f["verts"] as PackedInt32Array).duplicate(),
			"normal": f["normal"], "d": float(f["d"]), "tag": int(f["tag"]),
		}
	return out


static func _cell_planes(cell: Dictionary) -> Array[Plane]:
	var faces: Array = cell["faces"]
	var out: Array[Plane] = []
	out.resize(faces.size())
	for fi in faces.size():
		out[fi] = Plane(faces[fi]["normal"] as Vector3, float(faces[fi]["d"]))
	return out


static func _oriented_box_planes(center: Vector3, size: Vector3, basis: Basis) -> Array[Plane]:
	var h := size * 0.5
	return [
		Plane(basis.x, basis.x.dot(center + basis.x * h.x)),
		Plane(-basis.x, (-basis.x).dot(center - basis.x * h.x)),
		Plane(basis.y, basis.y.dot(center + basis.y * h.y)),
		Plane(-basis.y, (-basis.y).dot(center - basis.y * h.y)),
		Plane(basis.z, basis.z.dot(center + basis.z * h.z)),
		Plane(-basis.z, (-basis.z).dot(center - basis.z * h.z)),
	]


static func _oriented_box_aabb(center: Vector3, size: Vector3, basis: Basis) -> AABB:
	var h := size * 0.5
	var ext := Vector3(
		absf(basis.x.x) * h.x + absf(basis.y.x) * h.y + absf(basis.z.x) * h.z,
		absf(basis.x.y) * h.x + absf(basis.y.y) * h.y + absf(basis.z.y) * h.z,
		absf(basis.x.z) * h.x + absf(basis.y.z) * h.y + absf(basis.z.z) * h.z,
	)
	return AABB(center - ext, ext * 2.0)


static func _horizontal_basis(dir: Vector3) -> Basis:
	var flat := Vector3(dir.x, 0.0, dir.z)
	if flat.length_squared() < 1e-8:
		return Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO)
	var z_axis := flat.normalized()
	var x_axis := Vector3.UP.cross(z_axis).normalized()
	return Basis(x_axis, Vector3.UP, z_axis)


static func _compute_aabb(verts: PackedVector3Array) -> AABB:
	if verts.is_empty():
		return AABB()
	var lo := verts[0]
	var hi := verts[0]
	for vi in range(1, verts.size()):
		var p := verts[vi]
		lo = Vector3(minf(lo.x, p.x), minf(lo.y, p.y), minf(lo.z, p.z))
		hi = Vector3(maxf(hi.x, p.x), maxf(hi.y, p.y), maxf(hi.z, p.z))
	return AABB(lo, hi - lo)


static func _aabb_overlaps(a: AABB, b: AABB, eps: float) -> bool:
	return (a.position.x < b.end.x - eps and a.end.x > b.position.x + eps
			and a.position.y < b.end.y - eps and a.end.y > b.position.y + eps
			and a.position.z < b.end.z - eps and a.end.z > b.position.z + eps)


static func _cell_volume(cell: Dictionary) -> float:
	var verts: PackedVector3Array = cell["verts"]
	var faces: Array = cell["faces"]
	if verts.is_empty() or faces.is_empty():
		return 0.0
	var ref := verts[0]
	var vol := 0.0
	for fi in faces.size():
		var fv: PackedInt32Array = faces[fi]["verts"]
		var p0 := verts[fv[0]] - ref
		for k in range(1, fv.size() - 1):
			var p1 := verts[fv[k]] - ref
			var p2 := verts[fv[k + 1]] - ref
			vol += p0.dot(p2.cross(p1)) / 6.0
	return vol


static func _face_area_3d(verts: PackedVector3Array, loop: PackedInt32Array) -> float:
	if loop.size() < 3:
		return 0.0
	var p0 := verts[loop[0]]
	var cross := Vector3.ZERO
	for k in range(1, loop.size() - 1):
		cross += (verts[loop[k + 1]] - p0).cross(verts[loop[k]] - p0)
	return cross.length() * 0.5


static func _point_in_convex_face(point: Vector3, fv: PackedVector3Array, normal: Vector3) -> bool:
	var count := fv.size()
	if count < 3:
		return false
	for i in count:
		var a := fv[i]
		var b := fv[(i + 1) % count]
		var edge := b - a
		var elen := edge.length()
		# For CW face seen from +normal, interior lies on the right of a->b: edge.cross(point - a).dot(normal) <= 0.
		if elen > 1e-8 and edge.cross(point - a).dot(normal) > elen * SNAP_EPS:
			return false
	return true


static func _poly_area_3d(poly: PackedVector3Array) -> float:
	if poly.size() < 3:
		return 0.0
	var p0 := poly[0]
	var cross := Vector3.ZERO
	for k in range(1, poly.size() - 1):
		cross += (poly[k + 1] - p0).cross(poly[k] - p0)
	return cross.length() * 0.5


static func _simplify_collinear_3d(poly: PackedVector3Array) -> PackedVector3Array:
	var n := poly.size()
	if n < 3:
		return PackedVector3Array()
	var out := PackedVector3Array()
	for i in n:
		var prev := poly[(i + n - 1) % n]
		var curr := poly[i]
		var next := poly[(i + 1) % n]
		var e0 := curr - prev
		var e1 := next - curr
		if e0.length_squared() <= 1e-10 or e1.length_squared() <= 1e-10:
			continue
		if e0.normalized().cross(e1.normalized()).length_squared() > 1e-8:
			out.append(curr)
	return out


## Builds a closed convex prism extruded from CW polygon `base_cw` along `+normal * height` (`height > 0`).
static func _make_prism_cell(base_cw: PackedVector3Array, normal: Vector3, height: float, tag: int) -> Dictionary:
	var n_pts := base_cw.size()
	if n_pts < 3 or height < MIN_DIM:
		return {}
	var unit_n := normal.normalized()
	var verts := PackedVector3Array()
	verts.resize(n_pts * 2)
	var shift := unit_n * height
	for i in n_pts:
		verts[i] = base_cw[i]
		verts[n_pts + i] = base_cw[i] + shift
	var faces: Array[Dictionary] = []
	var bottom_loop := PackedInt32Array()
	bottom_loop.resize(n_pts)
	var top_loop := PackedInt32Array()
	top_loop.resize(n_pts)
	for i in n_pts:
		bottom_loop[i] = n_pts - 1 - i
		top_loop[i] = n_pts + i
	faces.append(_make_face_checked(verts, bottom_loop, -unit_n, tag))
	faces.append(_make_face_checked(verts, top_loop, unit_n, tag))
	for i in n_pts:
		var j := (i + 1) % n_pts
		var edge := verts[j] - verts[i]
		var side_n := unit_n.cross(edge)
		if side_n.length_squared() <= 1e-12:
			return {}
		faces.append(_make_face_checked(verts, PackedInt32Array([i, j, n_pts + j, n_pts + i]), side_n.normalized(), tag))
	return {"verts": verts, "faces": faces, "aabb": _compute_aabb(verts)}


static func _canonical_plane(n: Vector3, d: float) -> Dictionary:
	var sn := Vector3(
		0.0 if absf(n.x) < 1e-5 else n.x,
		0.0 if absf(n.y) < 1e-5 else n.y,
		0.0 if absf(n.z) < 1e-5 else n.z,
	).normalized()
	var flip := false
	if absf(sn.x) > 0.25:
		flip = sn.x < 0.0
	elif absf(sn.y) > 0.25:
		flip = sn.y < 0.0
	else:
		flip = sn.z < 0.0
	var cn := -sn if flip else sn
	var cd := -d if flip else d
	var key := Vector4i(roundi(cn.x * 1000.0), roundi(cn.y * 1000.0), roundi(cn.z * 1000.0), roundi(cd * 1000.0))
	return {"n": cn, "d": cd, "sign": -1 if flip else 1, "key": key}


static func _find_plane_bucket(buckets: Dictionary, key: Vector4i, n: Vector3, d: float) -> Vector4i:
	if buckets.has(key):
		var b: Dictionary = buckets[key]
		if _plane_matches_bucket(b, n, d):
			return key
	for delta_w in [-1, 0, 1]:
		var alt := Vector4i(key.x, key.y, key.z, key.w + delta_w)
		if buckets.has(alt) and _plane_matches_bucket(buckets[alt] as Dictionary, n, d):
			return alt
	# Rotated/off-axis fallback: check existing buckets directly (only runs once per newly seen off-axis plane).
	for existing_key: Vector4i in buckets:
		if _plane_matches_bucket(buckets[existing_key] as Dictionary, n, d):
			return existing_key
	return key


static func _plane_matches_bucket(bucket: Dictionary, n: Vector3, d: float) -> bool:
	var bn: Vector3 = bucket["n"]
	var bd := float(bucket["d"])
	var dot := bn.dot(n)
	if dot > 0.9999 and absf(bd - d) <= SNAP_EPS:
		return true
	if dot < -0.9999 and absf(bd + d) <= SNAP_EPS:
		return true
	return false


static func _plane_frame(n: Vector3) -> Dictionary:
	var u := (Vector3.UP if absf(n.y) < 0.9 else Vector3.RIGHT).cross(n).normalized()
	return {"u": u, "v": n.cross(u).normalized()}


static func _world_metre_axes(n: Vector3) -> Dictionary:
	if absf(n.y) > 0.7:
		var u := (Vector3.RIGHT - n * n.x).normalized()
		return {"u": u, "v": n.cross(u).normalized()}
	var u := Vector3.UP.cross(n).normalized()
	return {"u": u, "v": n.cross(u).normalized()}


static func _pos_key(p: Vector3) -> Vector3i:
	return Vector3i(roundi(p.x * POS_QUANT), roundi(p.y * POS_QUANT), roundi(p.z * POS_QUANT))


static func _tag_color(tag: int) -> Color:
	match tag:
		TAG_FLOOR: return Color(0.58, 0.60, 0.62, 1.0)
		TAG_CEILING: return Color(0.76, 0.76, 0.74, 1.0)
		TAG_STAIRS: return Color(0.74, 0.64, 0.48, 1.0)
		TAG_RAMP: return Color(0.56, 0.70, 0.58, 1.0)
		TAG_CUT: return Color(0.68, 0.56, 0.52, 1.0)
		_: return Color(0.72, 0.72, 0.70, 1.0)


static func _tris_2d_overlap(a0: Vector2, a1: Vector2, a2: Vector2, b0: Vector2, b1: Vector2, b2: Vector2) -> bool:
	if _tri_separated_on_edge(a0, a1, a0, a1, a2, b0, b1, b2):
		return false
	if _tri_separated_on_edge(a1, a2, a0, a1, a2, b0, b1, b2):
		return false
	if _tri_separated_on_edge(a2, a0, a0, a1, a2, b0, b1, b2):
		return false
	if _tri_separated_on_edge(b0, b1, a0, a1, a2, b0, b1, b2):
		return false
	if _tri_separated_on_edge(b1, b2, a0, a1, a2, b0, b1, b2):
		return false
	if _tri_separated_on_edge(b2, b0, a0, a1, a2, b0, b1, b2):
		return false
	return true


static func _tri_separated_on_edge(e0: Vector2, e1: Vector2, a0: Vector2, a1: Vector2, a2: Vector2,
		b0: Vector2, b1: Vector2, b2: Vector2) -> bool:
	var ax := -(e1.y - e0.y)
	var ay := e1.x - e0.x
	var len_sq := ax * ax + ay * ay
	if len_sq <= 1e-16:
		return false
	var inv_len := 1.0 / sqrt(len_sq)
	ax *= inv_len
	ay *= inv_len
	var pa0 := ax * a0.x + ay * a0.y
	var pa1 := ax * a1.x + ay * a1.y
	var pa2 := ax * a2.x + ay * a2.y
	var pb0 := ax * b0.x + ay * b0.y
	var pb1 := ax * b1.x + ay * b1.y
	var pb2 := ax * b2.x + ay * b2.y
	var min_a := minf(pa0, minf(pa1, pa2))
	var max_a := maxf(pa0, maxf(pa1, pa2))
	var min_b := minf(pb0, minf(pb1, pb2))
	var max_b := maxf(pb0, maxf(pb1, pb2))
	return max_a <= min_b + 1e-7 or max_b <= min_a + 1e-7
