class_name AaaTerrainClipmap
extends RefCounted
## Geometry clipmap layout, shared grid mesh, and vertex morph arithmetic for `AaaTerrain`.
##
## Every LOD level draws from ONE shared square patch mesh (`patch_cells x patch_cells` quads) instanced in a single
## `MultiMeshInstance3D` (1 draw call regardless of world size). Each level `l` has vertex spacing `s_l = cell_size * 2^l`,
## patch width `P_l = patch_cells * s_l`, and a `10 x 10` grid of patches snapped to `2 * P_l`.
##
## Level `l - 1` covers exactly a `5 x 5` block of level `l` patches shifted by `delta in {0, 1}^2`, so level `l >= 1`
## omits those 25 interior patches and draws a closed 75-patch ring. Because the camera stays within `[0, 2 * P_l)` of
## level `l`'s snapped origin, every inner-boundary vertex lies at Chebyshev distance `<= 3 * P_l` and every
## outer-boundary vertex lies at `>= 4 * P_l`. Morphing across `[3.1 * P_l, 3.9 * P_l]` leaves the inner boundary
## unmorphed (`alpha = 0`) and collapses the outer boundary onto level `l + 1`'s exact coarse triangles (`alpha = 1`),
## preventing both cracks and popping when rings snap.

const GRID_PATCHES := 10
const MIN_INDEX := -4
const MAX_INDEX := 5
const LEVEL0_PATCHES := 100
const RING_PATCHES := 75
const MORPH_START_RATIO := 3.1
const MORPH_END_RATIO := 3.9

var _levels := 8
var _patch_cells := 8
var _cell_size := 1.0
var _last_origins := PackedFloat64Array()
var _cur_origins := PackedFloat64Array()
var visible_instances := 0


## Maximum `MultiMesh` instances needed for `levels` nested clipmap levels.
static func max_instances(levels: int) -> int:
	if levels <= 0:
		return 0
	return LEVEL0_PATCHES + (levels - 1) * RING_PATCHES


## Number of triangles in one shared `patch_cells x patch_cells` grid patch.
static func patch_triangles(patch_cells: int) -> int:
	return patch_cells * patch_cells * 2


## Minimum clipmap levels whose outermost ring reaches at least `extent_m` metres from the camera in every direction.
static func required_levels(extent_m: float, cell_size: float, patch_cells: int) -> int:
	var levels := 1
	var min_reach := 4.0 * float(patch_cells) * cell_size
	while min_reach < extent_m and levels < 14:
		levels += 1
		min_reach *= 2.0
	return levels


## Snapped grid origin (metres, relative to terrain origin) for a level with patch width `patch_world`.
static func snapped_origin(cam_rel: float, patch_world: float) -> float:
	var snap := 2.0 * patch_world
	return floorf(cam_rel / snap) * snap


## Builds the single shared `patch_cells x patch_cells` grid mesh with vertices at integer `(u, 0, v)` and
## clockwise `+Y` triangles split along the `(0, 0) -> (1, 1)` diagonal (invariant under XZ morphing).
static func build_patch_mesh(patch_cells: int = 8) -> ArrayMesh:
	var verts_side := patch_cells + 1
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var indices := PackedInt32Array()
	vertices.resize(verts_side * verts_side)
	normals.resize(vertices.size())
	normals.fill(Vector3.UP)
	indices.resize(patch_cells * patch_cells * 6)

	for z in verts_side:
		for x in verts_side:
			vertices[z * verts_side + x] = Vector3(float(x), 0.0, float(z))

	var at := 0
	for z in patch_cells:
		for x in patch_cells:
			var v00 := z * verts_side + x
			var v10 := v00 + 1
			var v01 := v00 + verts_side
			var v11 := v01 + 1
			indices[at] = v00
			indices[at + 1] = v10
			indices[at + 2] = v11
			indices[at + 3] = v00
			indices[at + 4] = v11
			indices[at + 5] = v01
			at += 6

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## Exact CPU mirror of `terrain.gdshader`'s vertex morph: maps an unmorphed level vertex `(wx, wz)` (metres) to its
## morphed and terrain-clamped XZ position (metres). Used by crack verification tests.
static func morph_vertex(
	wx: float,
	wz: float,
	terrain_origin: Vector2,
	terrain_size: Vector2,
	cam_xz: Vector2,
	step_m: float,
	patch_cells: int,
	morph_enabled: bool,
) -> Vector2:
	var gx := roundf((wx - terrain_origin.x) / step_m)
	var gz := roundf((wz - terrain_origin.y) / step_m)
	var fx := gx - 2.0 * floorf(gx * 0.5)
	var fz := gz - 2.0 * floorf(gz * 0.5)
	var patch_world := step_m * float(patch_cells)
	var cheb := maxf(absf(wx - cam_xz.x), absf(wz - cam_xz.y))
	var m_start := MORPH_START_RATIO * patch_world
	var m_end := MORPH_END_RATIO * patch_world
	var alpha := clampf((cheb - m_start) / (m_end - m_start), 0.0, 1.0) if morph_enabled else 0.0
	return Vector2(
		clampf(wx - alpha * fx * step_m, terrain_origin.x, terrain_origin.x + terrain_size.x),
		clampf(wz - alpha * fz * step_m, terrain_origin.y, terrain_origin.y + terrain_size.y),
	)


## Configures pre-allocated origin scratch buffers for `levels` levels (zero allocations during `update_multimesh`).
func configure(levels: int, patch_cells: int, cell_size: float) -> void:
	_levels = maxi(levels, 1)
	_patch_cells = maxi(patch_cells, 2)
	_cell_size = maxf(cell_size, 0.01)
	_last_origins.resize(_levels * 2)
	_cur_origins.resize(_levels * 2)
	for i in _last_origins.size():
		_last_origins[i] = NAN


## Updates `MultiMesh` custom data in place when any level crosses a snap boundary (or `force` is true).
## Returns `true` if instances were rewritten, `false` when nothing changed (zero GPU writes).
func update_multimesh(
	mm: MultiMesh,
	cam_xz: Vector2,
	terrain_origin: Vector2,
	terrain_size: Vector2,
	force: bool = false,
) -> bool:
	var rel_x := cam_xz.x - terrain_origin.x
	var rel_z := cam_xz.y - terrain_origin.y
	var changed := force
	var step_m := _cell_size
	for l in _levels:
		var patch_world := step_m * float(_patch_cells)
		var ox := snapped_origin(rel_x, patch_world)
		var oz := snapped_origin(rel_z, patch_world)
		var idx := l * 2
		_cur_origins[idx] = ox
		_cur_origins[idx + 1] = oz
		if not changed and (_last_origins[idx] != ox or _last_origins[idx + 1] != oz):
			changed = true
		step_m *= 2.0

	if not changed:
		return false

	for i in _cur_origins.size():
		_last_origins[i] = _cur_origins[i]

	var t_min_x := terrain_origin.x
	var t_min_z := terrain_origin.y
	var t_max_x := t_min_x + terrain_size.x
	var t_max_z := t_min_z + terrain_size.y

	var written := 0
	step_m = _cell_size
	for l in _levels:
		var patch_world := step_m * float(_patch_cells)
		var ox := _cur_origins[l * 2]
		var oz := _cur_origins[l * 2 + 1]
		var morph_flag := 1.0 if l < _levels - 1 else 0.0
		var has_hole := l > 0
		var hole_min_x := 0
		var hole_max_x := -1
		var hole_min_z := 0
		var hole_max_z := -1
		if has_hole:
			var dx := roundi((_cur_origins[(l - 1) * 2] - ox) / patch_world)
			var dz := roundi((_cur_origins[(l - 1) * 2 + 1] - oz) / patch_world)
			hole_min_x = dx - 2
			hole_max_x = dx + 2
			hole_min_z = dz - 2
			hole_max_z = dz + 2

		for j in range(MIN_INDEX, MAX_INDEX + 1):
			var pz := t_min_z + oz + float(j) * patch_world
			if pz >= t_max_z or pz + patch_world <= t_min_z:
				continue
			for i in range(MIN_INDEX, MAX_INDEX + 1):
				if has_hole and i >= hole_min_x and i <= hole_max_x and j >= hole_min_z and j <= hole_max_z:
					continue
				var px := t_min_x + ox + float(i) * patch_world
				if px >= t_max_x or px + patch_world <= t_min_x:
					continue
				mm.set_instance_custom_data(written, Color(px, pz, step_m, morph_flag))
				written += 1
		step_m *= 2.0

	mm.visible_instance_count = written
	visible_instances = written
	return true
