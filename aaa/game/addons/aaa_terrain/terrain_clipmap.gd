class_name AaaTerrainClipmap
extends RefCounted
## Geometry clipmap layout, shared grid mesh, and vertex morph arithmetic for `AaaTerrain`.
##
## Every LOD level draws from ONE shared square patch mesh (`patch_cells x patch_cells` quads). Each patch is a rendering
## server instance with its own height bounds, so the engine leaves out what is behind the camera, hidden or outside a
## shadow split, and still draws the rest in one instanced call: they share mesh and material. Each level `l` has vertex
## spacing `s_l = cell_size * 2^l`, patch width `P_l = patch_cells * s_l`, and a `10 x 10` grid of patches snapped to
## `2 * P_l`.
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
const COLUMN_CELLS := 8
const MORPH_START_RATIO := 3.1
const MORPH_END_RATIO := 3.9

var _levels := 8
var _patch_cells := 8
var _cell_size := 1.0
var _last_origins := PackedFloat64Array()
var _cur_origins := PackedFloat64Array()
var _instances: Array[RID] = []
var _shown := PackedByteArray()
var visible_instances := 0

# Lowest and highest ground, in squares that double in size from level to level: what a patch's bounds are read from.
var _bounds_lo: Array[PackedFloat32Array] = []
var _bounds_hi: Array[PackedFloat32Array] = []
var _bounds_side := PackedInt32Array()
var _bounds_cell := Vector2.ONE
var _bounds_margin := 0.0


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
## clockwise `+Y` triangles split along the `(0, 0) -> (1, 1)` diagonal (invariant under XZ morphing), or along the other one.
static func build_patch_mesh(patch_cells: int = 8, other_diagonal: bool = false) -> ArrayMesh:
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

	# In columns a few cells wide: the card then still has a row's vertices at hand for the next, and works out each about once
	# instead of twice.
	var at := 0
	for x0 in range(0, patch_cells, COLUMN_CELLS):
		for z in patch_cells:
			for x in range(x0, mini(x0 + COLUMN_CELLS, patch_cells)):
				var v00 := z * verts_side + x
				var v10 := v00 + 1
				var v01 := v00 + verts_side
				var v11 := v01 + 1
				indices[at] = v00
				indices[at + 1] = v10
				indices[at + 2] = v01 if other_diagonal else v11
				indices[at + 3] = v10 if other_diagonal else v00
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


## Exact CPU mirror of `terrain_ground.gdshaderinc`'s vertex morph: maps an unmorphed level vertex `(wx, wz)` (metres) to its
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
	lattice: Vector2 = Vector2.ZERO,
) -> Vector2:
	var gx := roundf((wx - terrain_origin.x - lattice.x) / step_m)
	var gz := roundf((wz - terrain_origin.y - lattice.y) / step_m)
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


## Configures pre-allocated origin scratch buffers for `levels` levels (zero allocations during `update_patches`).
func configure(levels: int, patch_cells: int, cell_size: float) -> void:
	_levels = maxi(levels, 1)
	_patch_cells = maxi(patch_cells, 2)
	_cell_size = maxf(cell_size, 0.01)
	_last_origins.resize(_levels * 2)
	_cur_origins.resize(_levels * 2)
	forget_origins()


## The next `update_patches` places every patch again.
func forget_origins() -> void:
	for i in _last_origins.size():
		_last_origins[i] = NAN


func create_instances(mesh: RID, material: RID, scenario: RID, layers: int, cast_shadow: bool) -> void:
	free_instances()
	var n := max_instances(_levels)
	_instances.resize(n)
	_shown.resize(n)
	_shown.fill(0)
	for i in n:
		var rid := RenderingServer.instance_create2(mesh, scenario)
		RenderingServer.instance_geometry_set_material_override(rid, material)
		RenderingServer.instance_set_layer_mask(rid, layers)
		RenderingServer.instance_geometry_set_cast_shadows_setting(
			rid,
			RenderingServer.SHADOW_CASTING_SETTING_ON if cast_shadow else RenderingServer.SHADOW_CASTING_SETTING_OFF,
		)
		RenderingServer.instance_set_visible(rid, false)
		_instances[i] = rid
	forget_origins()


func free_instances() -> void:
	for rid in _instances:
		RenderingServer.free_rid(rid)
	_instances.clear()
	_shown.resize(0)
	visible_instances = 0


func set_scenario(scenario: RID) -> void:
	for rid in _instances:
		RenderingServer.instance_set_scenario(rid, scenario)


## Shows or hides the whole terrain; patches outside it stay hidden.
func set_shown(shown: bool) -> void:
	for i in _instances.size():
		if _shown[i] == 1:
			RenderingServer.instance_set_visible(_instances[i], shown)


## The ground's lowest and highest points in squares of every size, from `heights` (`side + 1` samples a side). Any thread.
static func measure_bounds(heights: PackedFloat32Array, side: int) -> Dictionary:
	var lo: Array[PackedFloat32Array] = []
	var hi: Array[PackedFloat32Array] = []
	var sides := PackedInt32Array()
	var n := side
	while true:
		var empty := PackedFloat32Array()
		empty.resize(n * n)
		lo.append(empty)
		hi.append(empty.duplicate())
		sides.append(n)
		if n == 1:
			break
		n = (n + 1) / 2
	_measure(lo, hi, sides, heights, 0, 0, side - 1, side - 1)
	return {"lo": lo, "hi": hi, "sides": sides}


## Takes what `measure_bounds` found; its samples lie `cell` metres apart, and between two the ground may stand `margin` metres
## past them.
func set_bounds(measured: Dictionary, cell: Vector2, margin: float) -> void:
	_bounds_lo = measured["lo"]
	_bounds_hi = measured["hi"]
	_bounds_side = measured["sides"]
	_bounds_cell = cell
	_bounds_margin = margin


## The same for the cells from `(x0, z0)` to `(x1, z1)` only, after an edit.
func update_bounds(heights: PackedFloat32Array, x0: int, z0: int, x1: int, z1: int) -> void:
	if _bounds_side.is_empty():
		return
	var last := _bounds_side[0] - 1
	_measure(
		_bounds_lo, _bounds_hi, _bounds_side, heights,
		clampi(x0, 0, last), clampi(z0, 0, last), clampi(x1, 0, last), clampi(z1, 0, last),
	)


static func _measure(
	all_lo: Array[PackedFloat32Array], all_hi: Array[PackedFloat32Array], sides: PackedInt32Array, heights: PackedFloat32Array,
	x0: int, z0: int, x1: int, z1: int,
) -> void:
	var n := sides[0]
	var lo := all_lo[0]
	var hi := all_hi[0]
	for z in range(z0, z1 + 1):
		var row := z * (n + 1)
		for x in range(x0, x1 + 1):
			var a := heights[row + x]
			var b := heights[row + x + 1]
			var c := heights[row + n + 1 + x]
			var d := heights[row + n + 2 + x]
			lo[z * n + x] = minf(minf(a, b), minf(c, d))
			hi[z * n + x] = maxf(maxf(a, b), maxf(c, d))
	all_lo[0] = lo
	all_hi[0] = hi
	for k in range(1, sides.size()):
		var fine_lo := all_lo[k - 1]
		var fine_hi := all_hi[k - 1]
		var m := sides[k - 1]
		n = sides[k]
		lo = all_lo[k]
		hi = all_hi[k]
		x0 /= 2
		z0 /= 2
		x1 /= 2
		z1 /= 2
		for z in range(z0, z1 + 1):
			var r0 := z * 2 * m
			var r1 := mini(z * 2 + 1, m - 1) * m
			for x in range(x0, x1 + 1):
				var c0 := x * 2
				var c1 := mini(c0 + 1, m - 1)
				lo[z * n + x] = minf(minf(fine_lo[r0 + c0], fine_lo[r0 + c1]), minf(fine_lo[r1 + c0], fine_lo[r1 + c1]))
				hi[z * n + x] = maxf(maxf(fine_hi[r0 + c0], fine_hi[r0 + c1]), maxf(fine_hi[r1 + c0], fine_hi[r1 + c1]))
		all_lo[k] = lo
		all_hi[k] = hi


## Lowest and highest ground of a square from `(x, z)` (metres from the terrain's corner), `size` metres wide.
func height_bounds(x: float, z: float, size: float) -> Vector2:
	if _bounds_side.is_empty():
		return Vector2(-10000.0, 10000.0)
	var k := 0
	var cell := _bounds_cell
	while k < _bounds_side.size() - 1 and minf(cell.x, cell.y) < size:
		k += 1
		cell *= 2.0
	var n := _bounds_side[k]
	var x0 := clampi(floori(x / cell.x), 0, n - 1)
	var z0 := clampi(floori(z / cell.y), 0, n - 1)
	var x1 := clampi(ceili((x + size) / cell.x) - 1, x0, n - 1)
	var z1 := clampi(ceili((z + size) / cell.y) - 1, z0, n - 1)
	var lo := INF
	var hi := -INF
	for j in range(z0, z1 + 1):
		for i in range(x0, x1 + 1):
			lo = minf(lo, _bounds_lo[k][j * n + i])
			hi = maxf(hi, _bounds_hi[k][j * n + i])
	return Vector2(lo - _bounds_margin, hi + _bounds_margin)


## Moves the patches of every level that crossed a snap boundary, and of the level around it whose gap moved (all when
## `force` is true). Returns `true` if any were moved, `false` when nothing changed (no calls to the rendering server).
## `node_origin` is the terrain node's world position. `lattice` is the point the rings snap to, from the terrain's corner:
## terrains side by side that name the same world point have the same vertices along their shared edge. With a
## `skirt_depth` the patches reach past the terrain's edge, for the shader to hang them down there.
func update_patches(
	cam_xz: Vector2,
	node_origin: Vector3,
	terrain_origin: Vector2,
	terrain_size: Vector2,
	lattice: Vector2 = Vector2.ZERO,
	skirt_depth: float = 0.0,
	shown: bool = true,
	force: bool = false,
) -> bool:
	var rel_x := cam_xz.x - terrain_origin.x - lattice.x
	var rel_z := cam_xz.y - terrain_origin.y - lattice.y
	var any := false
	var inner_moved := false
	var step_m := _cell_size
	for l in _levels:
		var patch_world := step_m * float(_patch_cells)
		var ox := snapped_origin(rel_x, patch_world)
		var oz := snapped_origin(rel_z, patch_world)
		var at := l * 2
		_cur_origins[at] = ox
		_cur_origins[at + 1] = oz
		var moved := force or _last_origins[at] != ox or _last_origins[at + 1] != oz
		if moved or inner_moved:
			_place_level(l, step_m, node_origin, terrain_origin, terrain_size, lattice, skirt_depth, shown)
			any = true
		_last_origins[at] = ox
		_last_origins[at + 1] = oz
		inner_moved = moved
		step_m *= 2.0
	return any


func _place_level(
	l: int, step_m: float, node_origin: Vector3, terrain_origin: Vector2, terrain_size: Vector2, lattice: Vector2,
	skirt_depth: float, shown: bool,
) -> void:
	var patch_world := step_m * float(_patch_cells)
	var ox := _cur_origins[l * 2] + lattice.x
	var oz := _cur_origins[l * 2 + 1] + lattice.y
	# The shader reads a level's vertex spacing from its scale, and from the height's whether it morphs: the last does not.
	var morph := 1.0 if l < _levels - 1 else 0.5
	var basis := Basis.from_scale(Vector3(step_m, morph, step_m))
	var hole_min_x := 0
	var hole_max_x := -1
	var hole_min_z := 0
	var hole_max_z := -1
	if l > 0:
		var dx := roundi((_cur_origins[(l - 1) * 2] - _cur_origins[l * 2]) / patch_world)
		var dz := roundi((_cur_origins[(l - 1) * 2 + 1] - _cur_origins[l * 2 + 1]) / patch_world)
		hole_min_x = dx - 2
		hole_max_x = dx + 2
		hole_min_z = dz - 2
		hole_max_z = dz + 2
	# With a skirt, also the patches that only touch the edge: their next vertices hang down from it.
	var past := step_m * 0.5 if skirt_depth > 0.0 else -1e-6
	var slot := 0 if l == 0 else LEVEL0_PATCHES + (l - 1) * RING_PATCHES
	for j in range(MIN_INDEX, MAX_INDEX + 1):
		var pz := oz + float(j) * patch_world
		var in_z := pz < terrain_size.y + past and pz + patch_world > -past
		for i in range(MIN_INDEX, MAX_INDEX + 1):
			if l > 0 and i >= hole_min_x and i <= hole_max_x and j >= hole_min_z and j <= hole_max_z:
				continue
			var px := ox + float(i) * patch_world
			var rid := _instances[slot]
			if in_z and px < terrain_size.x + past and px + patch_world > -past:
				var y := height_bounds(px, pz, patch_world)
				y.x -= skirt_depth
				var side := float(_patch_cells)
				RenderingServer.instance_set_custom_aabb(
					rid, AABB(Vector3(0.0, y.x / morph, 0.0), Vector3(side, maxf(y.y - y.x, 0.01) / morph, side)),
				)
				RenderingServer.instance_set_transform(
					rid, Transform3D(basis, node_origin + Vector3(terrain_origin.x + px, 0.0, terrain_origin.y + pz)),
				)
				if _shown[slot] == 0:
					_shown[slot] = 1
					visible_instances += 1
					RenderingServer.instance_set_visible(rid, shown)
			elif _shown[slot] == 1:
				_shown[slot] = 0
				visible_instances -= 1
				RenderingServer.instance_set_visible(rid, false)
			slot += 1
