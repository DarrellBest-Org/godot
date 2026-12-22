@tool
extends Node3D
## Soil, silt and dust banked up over a rectangle of floor: highest where the floor meets a wall or a corner and
## round the feet of heaps, thinning to a ragged, broken rim, with isolated patches further out. A height field is
## computed from the wall lines, the mounds and seeded noise when the scene loads, then drawn as:
##
## - one mesh in two passes: solid soil that breaks up into grit at the rim (`drift_soil.gdshader`), and a thin film
##   of silt fading out past it (`drift_film.gdshader`), so there is never a clean outline;
## - clods and chips (MultiMesh) half sunk in the soil, thinning out past the rim.
##
## Deterministic for a `seed`. Nothing generated is stored in the scene. Visual only: no collision, so walking routes
## stay as they were. Put scattered debris on the soil with `height_at` / `height_at_global`; both work before the
## node is ready, because they compute the field when it is first asked for.
## Everything is in this node's space: X and Z in meters from its origin, the floor at Y = 0. Only turn it about Y.

## The rectangle of floor (meters, X and Z), centred on this node.
@export var size := Vector2(8.0, 4.0)
@export var seed := 1
## Where the soil banks up: pairs of points (X, Z), one pair per straight run of wall. Leave a doorway out by ending one
## pair at its jamb and starting the next at the other.
@export var walls := PackedVector2Array()
## How much soil each run of `walls` holds (1 when missing): less for a curb than for a wall.
@export var wall_weights := PackedFloat32Array()
## Soil round the feet of heaps and big objects: X, Z, radius (meters), height (meters).
@export var mounds := PackedVector4Array()
## Parts of the rectangle with no floor (a pit, a basin), in this node's X and Z.
@export var holes: Array[Rect2] = []
## Height of the soil against a wall where it lies thickest (meters).
@export_range(0.0, 0.5, 0.001, "or_greater") var peak_height := 0.12
## The bank reaches this far from the wall (meters), varying along it between the two.
@export_range(0.05, 3.0, 0.01, "or_greater") var reach_min := 0.2
@export_range(0.05, 5.0, 0.01, "or_greater") var reach_max := 1.2
## How much heavier the soil lies where two walls meet.
@export_range(0.0, 2.0, 0.01) var corner_boost := 0.8
## Bare stretches along the walls (0 none).
@export_range(0.0, 1.0, 0.01) var gaps := 0.45
## Isolated patches of thin soil out on the open floor (0 none).
@export_range(0.0, 1.0, 0.01) var patches := 0.35
## How ragged the outline is.
@export_range(0.0, 1.0, 0.01) var raggedness := 0.6
## Grid step of the mesh (meters). The shader breaks up the rim much finer than this.
@export_range(0.02, 0.5, 0.005) var step := 0.05
## Clods of the same soil and chips of debris lying in it, per square meter of covered floor.
@export_range(0.0, 500.0, 1.0, "or_greater") var clods_per_m2 := 90.0
@export_range(0.0, 200.0, 1.0, "or_greater") var chips_per_m2 := 30.0
@export var clod_size := Vector2(0.008, 0.06)
@export var chip_size := Vector2(0.015, 0.13)
## Colours of the chips, picked at random (broken tile, plaster, brick). They come out dirtied.
@export var chip_colors := PackedColorArray([Color(0.6, 0.58, 0.53), Color(0.5, 0.3, 0.22), Color(0.45, 0.47, 0.42)])
## Clods and chips are drawn up to this far (meters).
@export var debris_range := 18.0
## The soil's material (a ShaderMaterial of drift_soil.gdshader, with its scans). The film and the clods take their
## settings from it. Empty: the shader's plain colours.
@export var material: ShaderMaterial

const SOIL_SHADER := "res://addons/aaa_drift/drift_soil.gdshader"
const FILM_SHADER := "res://addons/aaa_drift/drift_film.gdshader"
const DEBRIS_SHADER := "res://addons/aaa_drift/drift_debris.gdshader"
## Cover is 0 at the soil's rim, 1 deep in the bank and negative on open floor. The mesh goes on to this value, for the
## film and the stray crumbs.
const MESH_COVER := -0.7
## Cover over open floor, far from any wall.
const OPEN_COVER := -0.6
const DEBRIS_CELL := 4.0
## Clods smaller than this (meters) are drawn as simple crumbs.
const CRUMB_SIZE := 0.02
const NO_FLOOR := -10.0

var stats: Dictionary = {}

var _columns := 0
var _rows := 0
var _heights := PackedFloat32Array()
var _covers := PackedFloat32Array()


func _ready() -> void:
	add_to_group(&"aaa_state")
	generate()


## Rebuilds the soil from the settings. Returns the stats also kept in `stats`.
@warning_ignore("integer_division")
func generate() -> Dictionary:
	var started := Time.get_ticks_usec()
	for child in get_children():
		if child.has_meta(&"aaa_drift"):
			remove_child(child)
			child.queue_free()
	_compute_field()
	var soil := material if material != null else _plain_material()
	var mesh := _soil_mesh()
	var triangles := 0
	if mesh != null:
		triangles = mesh.surface_get_array_index_len(0) / 3
		var film := _share_settings(soil, FILM_SHADER)
		film.render_priority = -1  # under other transparent surfaces lying on the same floor
		for pass_material: ShaderMaterial in [soil, film]:
			var node := MeshInstance3D.new()
			node.name = "Soil" if pass_material == soil else "Film"
			node.set_meta(&"aaa_drift", true)
			node.add_to_group(&"aaa_no_reference")  # the shader cuts its outline; in clay it would be a whole sheet
			node.mesh = mesh
			node.material_override = pass_material
			node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
			node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF  # centimeters high: only acne to gain
			add_child(node)
	var pieces := _scatter_debris(_share_settings(soil, DEBRIS_SHADER))
	var covered := 0
	var highest := 0.0
	for i in _covers.size():
		covered += 1 if _covers[i] > 0.0 else 0
		highest = maxf(highest, _heights[i])
	stats = {
		"triangles": triangles,
		"covered_m2": covered * step * step,
		"highest": highest,
		"clods": pieces[0],
		"chips": pieces[1],
		"fingerprint": str(hash([hash(_heights), hash(_covers), pieces[2]])),
		"seconds": (Time.get_ticks_usec() - started) / 1000000.0,
	}
	return stats


## Height of the soil (meters above the floor) at a point in this node's space, on the drawn mesh (the shaders draw it
## 2 mm higher, clear of the floor). 0 where there is none.
func height_at(x: float, z: float) -> float:
	return maxf(_sample(x, z, false), 0.0)


## How well the soil covers a point in this node's space: 0 at the rim, 1 deep in the bank, below 0 outside it.
func cover_at(x: float, z: float) -> float:
	return _sample(x, z, true)


## World height of the soil, or of the bare floor, under a world position (its Y is ignored).
func height_at_global(at: Vector3) -> float:
	var frame := global_transform if is_inside_tree() else transform
	var local := frame.affine_inverse() * at
	return (frame * Vector3(local.x, height_at(local.x, local.z), local.z)).y


func aaa_get_state() -> Dictionary:
	return {"drift": {String(name): stats}}


# --- the field -------------------------------------------------------------------------------------------

static func _noise(noise_seed: int, per_meter: float, octaves: int) -> FastNoiseLite:
	var noise := FastNoiseLite.new()
	noise.seed = noise_seed
	noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	noise.frequency = per_meter
	noise.fractal_octaves = octaves
	return noise


@warning_ignore("integer_division")
func _compute_field() -> void:
	_columns = maxi(2, ceili(size.x / step) + 1)
	_rows = maxi(2, ceili(size.y / step) + 1)
	_heights.resize(_columns * _rows)
	_covers.resize(_columns * _rows)
	var along := _noise(seed, 0.55, 2)  # how far the bank reaches, metre by metre
	var bare := _noise(seed + 1, 0.32, 2)  # stretches swept clean
	var ragged := _noise(seed + 2, 1.7, 4)  # tongues and bays, 0.6 m down to 7 cm
	var spots := _noise(seed + 3, 0.6, 3)  # patches on the open floor
	var lumps := _noise(seed + 4, 7.0, 2)  # the soil's own unevenness
	var runs := walls.size() / 2
	for row in _rows:
		var z := _grid_z(row)
		for column in _columns:
			var x := _grid_x(column)
			var index := row * _columns + column
			var at := Vector2(x, z)
			if _in_hole(at):
				_covers[index] = NO_FLOOR
				_heights[index] = 0.0
				continue
			# Each wall gives 1 at its foot down to 0 at the bank's reach there; two walls add up in the corner.
			var bank := 0.0
			var nearest := 0.0
			var second := 0.0
			for run in runs:
				var foot := Geometry2D.get_closest_point_to_segment(at, walls[run * 2], walls[run * 2 + 1])
				var distance := at.distance_to(foot)
				if distance >= reach_max * 1.3:
					continue
				var weight := wall_weights[run] if run < wall_weights.size() else 1.0
				var wide := smoothstep(-0.55, 0.6, along.get_noise_2d(foot.x + run * 31.0, foot.y))
				var reach := lerpf(reach_min, reach_max, wide) * lerpf(0.5, 1.0, weight)
				var near := maxf(0.0, 1.0 - distance / reach) * weight
				bank = bank + near - bank * near
				var close := maxf(0.0, 1.0 - distance / reach_max) * weight
				if close > nearest:
					second = nearest
					nearest = close
				else:
					second = maxf(second, close)
			var corner := nearest * second
			bank += corner * corner_boost
			var swept := gaps * smoothstep(-0.05, 0.45, bare.get_noise_2d(x, z)) * (1.0 - minf(corner * 2.0, 1.0))
			var rough := ragged.get_noise_2d(x, z)
			var cover := OPEN_COVER + bank * 1.45 - swept * 0.8 * minf(bank * 3.0, 1.0)
			cover += rough * raggedness * 1.05
			cover += patches * 1.7 * smoothstep(-0.15, 0.55, spots.get_noise_2d(x, z))
			# A mound's soil lies thickest under the heap and runs out past its foot.
			var mound_height := 0.0
			for mound in mounds:
				var away := at.distance_to(Vector2(mound.x, mound.y)) / maxf(mound.z, 0.01)
				# Lopsided, not a disc: the outline swings in and out by half the radius.
				away += 0.7 * along.get_noise_2d(x * 1.3 + 50.0, z * 1.3)
				if away < 1.8:
					var foot := smoothstep(1.35, 0.7, away + rough * raggedness * 0.9)
					cover = maxf(cover, lerpf(cover, 0.85 + rough * 0.3, foot))
					mound_height = maxf(mound_height, mound.w * foot)
			cover = clampf(cover, -1.0, 1.0)
			_covers[index] = cover
			# Concave like a heap of loose soil: thin over most of its width, steep only against the wall.
			var deep := maxf(cover, 0.0)
			var banked := minf(bank, 1.25)
			var height := peak_height * banked * pow(deep, 0.8) * minf(banked, 1.0)
			# Uneven along the wall, so the line where it meets the wall rises and dips.
			height *= clampf(0.75 + 0.35 * rough + 0.8 * along.get_noise_2d(x * 1.6 - 90.0, z * 1.6), 0.3, 1.1)
			height = maxf(height, mound_height * minf(deep * 1.6, 1.0))
			height += deep * 0.012 * (0.5 + 0.8 * lumps.get_noise_2d(x, z)) + minf(deep * 6.0, 1.0) * 0.003
			_heights[index] = maxf(height, 0.0)


func _in_hole(at: Vector2) -> bool:
	for hole in holes:
		if hole.has_point(at):
			return true
	return false


func _grid_x(column: int) -> float:
	return minf(column * step, size.x) - size.x * 0.5


func _grid_z(row: int) -> float:
	return minf(row * step, size.y) - size.y * 0.5


## The field at a point, on the same triangles as the mesh (each cell split from its -X -Z to its +X +Z corner).
func _sample(x: float, z: float, cover: bool) -> float:
	if _heights.is_empty():
		_compute_field()
	var outside := NO_FLOOR if cover else 0.0
	if absf(x) > size.x * 0.5 or absf(z) > size.y * 0.5:
		return outside
	var column := clampi(floori((x + size.x * 0.5) / step), 0, _columns - 2)
	var row := clampi(floori((z + size.y * 0.5) / step), 0, _rows - 2)
	var u := clampf((x - _grid_x(column)) / maxf(_grid_x(column + 1) - _grid_x(column), 1e-5), 0.0, 1.0)
	var v := clampf((z - _grid_z(row)) / maxf(_grid_z(row + 1) - _grid_z(row), 1e-5), 0.0, 1.0)
	var i := row * _columns + column
	var drawn := minf(minf(_covers[i], _covers[i + 1]), minf(_covers[i + _columns], _covers[i + _columns + 1])) > NO_FLOOR
	if not drawn:
		return outside
	var field := _covers if cover else _heights
	var a := field[i]
	var b := field[i + 1]
	var c := field[i + _columns + 1]
	var d := field[i + _columns]
	return a + (b - a) * u + (c - b) * v if u > v else a + (c - d) * u + (d - a) * v


# --- what is drawn ---------------------------------------------------------------------------------------

@warning_ignore("integer_division")
func _soil_mesh() -> ArrayMesh:
	var points := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()  # x: cover, y: height (m)
	var indices := PackedInt32Array()
	var vertex_of := PackedInt32Array()
	vertex_of.resize(_columns * _rows)
	vertex_of.fill(-1)
	for row in _rows - 1:
		for column in _columns - 1:
			var corner := row * _columns + column
			var cell: Array[int] = [corner, corner + 1, corner + _columns + 1, corner + _columns]
			var most := -INF
			var least := INF
			for index in cell:
				most = maxf(most, _covers[index])
				least = minf(least, _covers[index])
			if most <= MESH_COVER or least <= NO_FLOOR:
				continue
			for index in cell:
				if vertex_of[index] >= 0:
					continue
				vertex_of[index] = points.size()
				var at := Vector2i(index % _columns, index / _columns)
				points.append(Vector3(_grid_x(at.x), _heights[index], _grid_z(at.y)))
				normals.append(_normal_at(at.x, at.y))
				uvs.append(Vector2(_covers[index], _heights[index]))
			# Clockwise from above: Godot's front faces.
			indices.append_array([vertex_of[cell[0]], vertex_of[cell[1]], vertex_of[cell[2]],
					vertex_of[cell[0]], vertex_of[cell[2]], vertex_of[cell[3]]])
	if indices.is_empty():
		return null
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _normal_at(column: int, row: int) -> Vector3:
	var left := _heights[row * _columns + maxi(column - 1, 0)]
	var right := _heights[row * _columns + mini(column + 1, _columns - 1)]
	var back := _heights[maxi(row - 1, 0) * _columns + column]
	var front := _heights[mini(row + 1, _rows - 1) * _columns + column]
	return Vector3(left - right, 2.0 * step, back - front).normalized()


## Clods and chips over the rectangle: dense on the soil, a few strays past its rim, each sunk by a third or more.
## Returns [clods, chips, a hash of every instance].
func _scatter_debris(fill: ShaderMaterial) -> Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed
	var counts: Array[int] = [0, 0]
	var fingerprint := 0
	var ranges: Array[Vector2] = [clod_size, chip_size]
	for kind in 2:
		var density := clods_per_m2 if kind == 0 else chips_per_m2
		var mesh := _clod_mesh(rng) if kind == 0 else _chip_mesh(rng)
		var crumb := _crumb_mesh()
		var buffers: Dictionary[Vector3i, PackedFloat32Array] = {}
		for i in roundi(density * size.x * size.y):
			var x := (rng.randf() - 0.5) * size.x
			var z := (rng.randf() - 0.5) * size.y
			var roll := rng.randf()
			# A power law: many crumbs, few lumps.
			var across := ranges[kind].x * pow(ranges[kind].y / maxf(ranges[kind].x, 1e-4), pow(rng.randf(), 2.2))
			var turn := rng.randf() * TAU
			var tilt := Vector2(rng.randf_range(-0.35, 0.35), rng.randf_range(-0.35, 0.35))
			var sunk := rng.randf_range(0.0, 0.35)
			var tone := rng.randf()
			var pick := rng.randi()
			var cover := cover_at(x, z)
			if roll > smoothstep(-0.3, 0.25, cover):
				continue
			var extent := Vector3(across, across * (0.6 if kind == 0 else 0.0), across * lerpf(0.6, 1.0, tone))
			if kind == 1:
				extent.y = lerpf(0.006, 0.014, tone)
			var basis := (Basis.from_euler(Vector3(tilt.x, 0.0, tilt.y)) * Basis(Vector3.UP, turn)).scaled_local(extent)
			var origin := Vector3(x, height_at(x, z) + extent.y * (0.35 - sunk), z)
			if kind == 1:
				origin.y += (absf(tilt.x) + absf(tilt.y)) * across * 0.15
			var color := Color.WHITE
			if kind == 1 and not chip_colors.is_empty():
				color = chip_colors[pick % chip_colors.size()]
			var cell := Vector3i(floori(x / DEBRIS_CELL), floori(z / DEBRIS_CELL),
					1 if kind == 0 and across < CRUMB_SIZE else 0)
			if not buffers.has(cell):
				buffers[cell] = PackedFloat32Array()
			buffers[cell].append_array(PackedFloat32Array([
				basis.x.x, basis.y.x, basis.z.x, origin.x,
				basis.x.y, basis.y.y, basis.z.y, origin.y,
				basis.x.z, basis.y.z, basis.z.z, origin.z,
				color.r, color.g, color.b, 1.0,
				float(kind), tone, height_at(x, z), 0.0,  # custom data: kind, a random, the soil's height there
			]))
			counts[kind] += 1
		var cells := buffers.keys()
		cells.sort()
		for cell: Vector3i in cells:
			fingerprint = hash([fingerprint, cell, hash(buffers[cell])])
			var multimesh := MultiMesh.new()
			multimesh.transform_format = MultiMesh.TRANSFORM_3D
			multimesh.use_colors = true
			multimesh.use_custom_data = true
			multimesh.mesh = crumb if cell.z == 1 else mesh
			@warning_ignore("integer_division")
			multimesh.instance_count = buffers[cell].size() / 20
			multimesh.buffer = buffers[cell]
			var node := MultiMeshInstance3D.new()
			node.name = "%s_%d_%d" % ["Crumbs" if cell.z == 1 else ("Clods" if kind == 0 else "Chips"), cell.x, cell.y]
			node.set_meta(&"aaa_drift", true)
			node.multimesh = multimesh
			node.material_override = fill
			node.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
			node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			node.visibility_range_end = debris_range
			node.visibility_range_end_margin = debris_range * 0.15
			node.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
			add_child(node)
	return [counts[0], counts[1], fingerprint]


## A lump about 1 m across: an octahedron split once, its corners pushed in and out.
static func _clod_mesh(rng: RandomNumberGenerator) -> Mesh:
	var triangles: Array[PackedVector3Array] = []
	for sx: float in [-1.0, 1.0]:
		for sy: float in [-1.0, 1.0]:
			for sz: float in [-1.0, 1.0]:
				var a := Vector3(sx, 0, 0)
				var b := Vector3(0, sy, 0)
				var c := Vector3(0, 0, sz)
				var ab := (a + b).normalized()
				var bc := (b + c).normalized()
				var ca := (c + a).normalized()
				for t: Array in [[a, ab, ca], [ab, b, bc], [ca, bc, c], [ab, bc, ca]]:
					triangles.append(PackedVector3Array(t))
	var pushed: Dictionary[Vector3i, float] = {}
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for t in triangles:
		var corners: Array[Vector3] = []
		for p in t:
			var key := Vector3i((p * 100.0).round())
			if not pushed.has(key):
				pushed[key] = rng.randf_range(0.33, 0.56)
			corners.append(p * pushed[key])
		_add_facet(tool, corners[0], corners[1], corners[2])
	return tool.commit()


## A crumb about 1 m across: eight uneven facets, enough for something a few pixels wide.
static func _crumb_mesh() -> Mesh:
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for sx: float in [-0.5, 0.42]:
		for sy: float in [-0.45, 0.5]:
			for sz: float in [-0.4, 0.5]:
				_add_facet(tool, Vector3(sx, 0, 0), Vector3(0, sy, 0), Vector3(0, 0, sz))
	return tool.commit()


## A flat broken piece, 1 m across and 1 m thick before scaling: an uneven polygon with six sides.
static func _chip_mesh(rng: RandomNumberGenerator) -> Mesh:
	var rim: Array[Vector3] = []
	for i in 6:
		var angle := TAU * (i + rng.randf_range(-0.3, 0.3)) / 6.0
		var radius := rng.randf_range(0.3, 0.55)
		rim.append(Vector3(cos(angle) * radius, 0.5, sin(angle) * radius))
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	var down := Vector3.DOWN
	for i in 6:
		var a := rim[i]
		var b := rim[(i + 1) % 6]
		_add_facet(tool, Vector3(0, 0.5, 0), a, b)
		_add_facet(tool, a, a + down, b)
		_add_facet(tool, b, a + down, b + down)
	return tool.commit()


## Adds a flat triangle facing away from the origin (clockwise from outside).
static func _add_facet(tool: SurfaceTool, a: Vector3, b: Vector3, c: Vector3) -> void:
	var outward := (c - a).cross(b - a).normalized()
	if outward.dot(a + b + c) < 0.0:
		outward = -outward
		var swap := b
		b = c
		c = swap
	for corner in [a, b, c]:
		tool.set_normal(outward)
		tool.add_vertex(corner)


static func _plain_material() -> ShaderMaterial:
	var plain := ShaderMaterial.new()
	plain.shader = load(SOIL_SHADER)
	return plain


## A material of another shader of this add-on with the soil's settings (they declare the same uniforms).
static func _share_settings(soil: ShaderMaterial, shader_path: String) -> ShaderMaterial:
	var out := ShaderMaterial.new()
	out.shader = load(shader_path)
	for uniform in out.shader.get_shader_uniform_list():
		var value: Variant = soil.get_shader_parameter(uniform["name"])
		if value != null:
			out.set_shader_parameter(uniform["name"], value)
	return out
