extends RefCounted
## The corrugated cardboard of the litter kit: cartons knocked down flat, cartons that caved in standing open, and torn
## pieces. Every panel has two faces and the thickness of the board between them. Vertex colour for the shader: r = the
## face (0 outside, 0.5 inside, 1 the cut edge), g = how near a torn edge it is, b = 1 where an edge cuts across the
## flutes, so their waves show. UV is in meters with the flutes running along V; on an edge V goes 0 to 1 through the
## board. UV2 places the carton's print, or is below 0 where there is none.

const LitterMesh := preload("res://addons/aaa_litter/litter_mesh.gd")
const THICK := 0.0042
const NO_PRINT := Vector2(-1.0, -1.0)
## Which sides of a panel are torn (bits).
const TORN_LEFT := 1
const TORN_RIGHT := 2
const TORN_TOP := 4
const TORN_BOTTOM := 8

var _tool := SurfaceTool.new()
var _rng := RandomNumberGenerator.new()
var _points := PackedVector3Array()
var _normals := PackedVector3Array()
var _uvs := PackedVector2Array()
var _uv2s := PackedVector2Array()
var _colors := PackedColorArray()


## `flat` (knocked-down cartons and torn pieces) and `boxes` (caved in, open). Built from `seed`.
static func pieces(seed: int) -> Dictionary[StringName, Array]:
	var flat: Array[ArrayMesh] = []
	var boxes: Array[ArrayMesh] = []
	var maker := new()
	maker._rng.seed = seed + 303
	flat.append(maker._knocked_down(Vector3(0.42, 0.26, 0.28)))
	flat.append(maker._torn(Vector2(0.46, 0.34), TORN_RIGHT | TORN_TOP, 0.5))
	flat.append(maker._torn(Vector2(0.30, 0.38), TORN_LEFT | TORN_TOP | TORN_BOTTOM, 0.9))
	flat.append(maker._torn(Vector2(0.20, 0.15), TORN_LEFT | TORN_RIGHT | TORN_TOP, 0.25))
	flat.append(maker._torn(Vector2(0.13, 0.17), TORN_LEFT | TORN_TOP | TORN_BOTTOM | TORN_RIGHT, 0.3))
	boxes.append(maker._caved_in(Vector3(0.44, 0.27, 0.31), 0.30, -1))
	boxes.append(maker._caved_in(Vector3(0.36, 0.24, 0.36), 0.45, 1))
	return {&"flat": flat, &"boxes": boxes}


## A board panel `size` (across the flutes, along them) that `place` puts in the world: it takes a point of the flat
## panel, X and Z from 0 to `size`, and returns where its outer face is; the board lies on the side away from the normal.
func _panel(size: Vector2, place: Callable, torn := 0, print_at := NO_PRINT) -> void:
	var columns := _cuts(size.x, torn & TORN_LEFT, torn & TORN_RIGHT, 0.012 if torn & (TORN_TOP | TORN_BOTTOM) else 0.045)
	var rows := _cuts(size.y, torn & TORN_TOP, torn & TORN_BOTTOM, 0.012 if torn & (TORN_LEFT | TORN_RIGHT) else 0.045)
	var ragged := FastNoiseLite.new()
	ragged.seed = _rng.randi()
	ragged.frequency = 9.0
	ragged.fractal_octaves = 3
	var wide := columns.size()
	var outer := PackedVector3Array()
	var flat := PackedVector2Array()
	var tear := PackedFloat32Array()
	for z in rows:
		for x in columns:
			var near := 0.0
			var at := Vector2(x, z)
			# A torn side runs in and out by up to 5 cm; the points behind it are drawn along, less and less.
			var bites := [torn & TORN_LEFT, torn & TORN_RIGHT, torn & TORN_TOP, torn & TORN_BOTTOM]
			for side in 4:
				if bites[side] == 0:
					continue
				var along := z if side < 2 else x
				var bite := 0.008 + 0.055 * maxf(0.0, ragged.get_noise_2d(along, side * 9.0) + 0.3)
				var from_edge: float = [x, size.x - x, z, size.y - z][side]
				var pull := bite * maxf(0.0, 1.0 - from_edge / 0.12)
				at += [Vector2(pull, 0), Vector2(-pull, 0), Vector2(0, pull), Vector2(0, -pull)][side]
				near = maxf(near, 1.0 - clampf(from_edge / 0.05, 0.0, 1.0))
			flat.append(at)
			tear.append(near)
			outer.append(place.call(Vector3(at.x, 0.0, at.y)))
	var normals := PackedVector3Array()
	for row in rows.size():
		for column in wide:
			var i := row * wide + column
			var across := outer[i + 1 if column < wide - 1 else i] - outer[i - 1 if column > 0 else i]
			var along := outer[i + wide if row < rows.size() - 1 else i] - outer[i - wide if row > 0 else i]
			normals.append(along.cross(across).normalized())
	var inner := PackedVector3Array()
	for i in outer.size():
		inner.append(outer[i] - normals[i] * THICK)
	for row in rows.size() - 1:
		for column in wide - 1:
			var a := row * wide + column
			var quad := [a, a + 1, a + wide + 1, a + wide]
			for index: int in [0, 1, 2, 0, 2, 3]:
				var i: int = quad[index]
				var mark := print_at + Vector2(flat[i].x / size.x, flat[i].y / size.y) if print_at != NO_PRINT else NO_PRINT
				_vertex(outer[i], normals[i], flat[i], mark, Color(0.0, tear[i], 0.0))
			for index: int in [0, 2, 1, 0, 3, 2]:
				var i: int = quad[index]
				_vertex(inner[i], -normals[i], flat[i], NO_PRINT, Color(0.5, tear[i], 0.0))
	var last := (rows.size() - 1) * wide
	for column in wide - 1:
		_edge(outer, inner, flat, tear, column + 1, column, true)
		_edge(outer, inner, flat, tear, last + column, last + column + 1, true)
	for row in rows.size() - 1:
		_edge(outer, inner, flat, tear, row * wide, (row + 1) * wide, false)
		_edge(outer, inner, flat, tear, (row + 2) * wide - 1, (row + 1) * wide - 1, false)


## The thickness of the board between two neighbours on its rim.
func _edge(outer: PackedVector3Array, inner: PackedVector3Array, flat: PackedVector2Array, tear: PackedFloat32Array, a: int,
		b: int, across_flutes: bool) -> void:
	var corners: Array[Vector3] = [outer[a], outer[b], inner[b], inner[a]]
	var normal := (corners[2] - corners[0]).cross(corners[1] - corners[0]).normalized()
	var from := flat[a].x if across_flutes else flat[a].y
	var to := flat[b].x if across_flutes else flat[b].y
	var uv: Array[Vector2] = [Vector2(from, 0.0), Vector2(to, 0.0), Vector2(to, 1.0), Vector2(from, 1.0)]
	for index: int in [0, 1, 2, 0, 2, 3]:
		var i := a if index == 0 or index == 3 else b
		_vertex(corners[index], normal, uv[index], NO_PRINT, Color(1.0, tear[i], 1.0 if across_flutes else 0.0))


## Where a panel is cut along one of its sides: every `step`, and closer behind a torn edge.
static func _cuts(length: float, torn_start: int, torn_end: int, step: float) -> PackedFloat32Array:
	var cuts := PackedFloat32Array()
	var count := maxi(2, ceili(length / step))
	for i in count + 1:
		cuts.append(length * i / count)
	for near: float in [0.006, 0.014, 0.03]:
		if torn_start != 0:
			cuts.append(near)
		if torn_end != 0:
			cuts.append(length - near)
	cuts.sort()
	return cuts


func _vertex(at: Vector3, normal: Vector3, uv: Vector2, uv2: Vector2, color: Color) -> void:
	_points.append(at)
	_normals.append(normal)
	_uvs.append(uv)
	_uv2s.append(uv2)
	_colors.append(color)


## Lifts the lowest point onto the floor and hands over the mesh.
func _finish() -> ArrayMesh:
	var low := INF
	for point in _points:
		low = minf(low, point.y)
	_tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in _points.size():
		_tool.set_normal(_normals[i])
		_tool.set_uv(_uvs[i])
		_tool.set_uv2(_uv2s[i])
		_tool.set_color(_colors[i])
		_tool.add_vertex(_points[i] - Vector3(0.0, low, 0.0))
	_points.clear()
	_normals.clear()
	_uvs.clear()
	_uv2s.clear()
	_colors.clear()
	_tool.index()
	return _tool.commit()


func _noise(per_meter: float) -> FastNoiseLite:
	var noise := FastNoiseLite.new()
	noise.seed = _rng.randi()
	noise.frequency = per_meter
	noise.fractal_octaves = 2
	return noise


## Turns a flap's own distance from its score line into (out, up) at an angle, drooping a little further out.
static func _hinged(out: float, angle: float, droop: float) -> Vector2:
	return Vector2(cos(angle), sin(angle)) * out - Vector2(0.0, droop * out * out)


## A carton opened at its ends and pressed flat: two layers of two walls each, with the flaps still on. `box`: length,
## height, width.
func _knocked_down(box: Vector3) -> ArrayMesh:
	var wave := _noise(3.0)
	var gap := 0.004  # the slot between two flaps
	for layer in 2:
		var base := (THICK + 0.0015) * layer + THICK
		var x := 0.0
		var skew := 0.012 * layer
		for wall in 2:
			var wide := box.x if (wall + layer) % 2 == 0 else box.z
			var left := x
			var body := func(p: Vector3) -> Vector3:
				var at := Vector3(left + p.x + skew, base, p.z)
				return at + Vector3(0.0, 0.010 * layer * (0.5 + wave.get_noise_2d(at.x, at.z)), 0.0)
			_panel(Vector2(wide, box.y), body, 0, Vector2.ZERO if wall == 0 and layer == 1 else NO_PRINT)
			for end in 2:
				var angle := _rng.randf_range(0.02, 0.1) if layer == 0 else _rng.randf_range(0.08, 0.75)
				var reach := box.z * 0.5
				if layer == 0:
					angle = 0.0
				var flap := func(p: Vector3) -> Vector3:
					var out := p.z if end == 1 else reach - p.z
					var hinge: Vector3 = body.call(Vector3(p.x + gap, 0.0, box.y if end == 1 else 0.0))
					var turned := _hinged(out, angle, 0.6 * angle)
					return hinge + Vector3(0.0, turned.y, turned.x if end == 1 else -turned.x)
				var torn := (TORN_BOTTOM if end == 1 else TORN_TOP) if _rng.randf() < 0.3 else 0
				_panel(Vector2(wide - 2.0 * gap, reach), flap, torn)
			x += wide
	return _centred()


func _centred() -> ArrayMesh:
	var box := AABB(_points[0], Vector3.ZERO)
	for point in _points:
		box = box.expand(point)
	var middle := box.get_center() * Vector3(1.0, 0.0, 1.0)
	for i in _points.size():
		_points[i] -= middle
	return _finish()


## A piece torn off a carton: warped by the damp, bent over at what was a score line.
func _torn(size: Vector2, torn: int, bend: float) -> ArrayMesh:
	var warp := _noise(2.5)
	var score := size.x * _rng.randf_range(0.5, 0.7)
	var curl := _rng.randf_range(0.10, 0.25)
	var place := func(p: Vector3) -> Vector3:
		var past := maxf(p.x - score, 0.0)
		var turned := _hinged(past, bend, bend * 0.8)
		var middle := p.z - size.y * 0.5
		return Vector3(minf(p.x, score) + turned.x, turned.y + THICK + curl * middle * middle + 0.012 * warp.get_noise_2d(p.x, p.z), p.z)
	_panel(size, place, torn, Vector2.ZERO if bend > 0.4 and bend < 0.8 else NO_PRINT)
	return _centred()


## A carton that stood open in the wet until its walls gave way: they lean over together, buckle and sag, the flaps hang
## out, and one wall (`fallen`, if not below 0) has torn loose at its corners and leans out. `crush`: how much height it lost.
func _caved_in(box: Vector3, crush: float, fallen: int) -> ArrayMesh:
	var buckle := _noise(3.2)
	var lean := Vector2.from_angle(_rng.randf() * TAU) * _rng.randf_range(0.10, 0.28)
	var half := Vector2(box.x, box.z) * 0.5
	# Board is stiff: a wall stays flat and gives way along one line, higher at one end than at the other.
	var kink := Vector3(_rng.randf_range(-0.35, 0.35), _rng.randf_range(0.35, 0.65), _rng.randf_range(-0.35, 0.35))
	var tilt := Vector2(_rng.randf_range(-1.0, 1.0), _rng.randf_range(-1.0, 1.0)) * crush * 0.5
	var sag := func(p: Vector3) -> Vector3:
		var up := clampf(p.y / box.y, 0.0, 1.0)
		var soft := (tilt.x * p.x / half.x + tilt.y * p.z / half.y) / maxf(crush, 0.01) * 0.6
		var lower := 1.0 - crush * up * (0.75 + 0.9 * soft)
		# Walls that get shorter must go somewhere: they fold out at that line.
		var line := clampf(kink.y + kink.x * p.x / half.x + kink.z * p.z / half.y, 0.2, 0.8)
		var bent := up / line if up < line else (1.0 - up) / (1.0 - line)
		var belly := 1.0 + (0.42 * crush + 0.10 * soft) * bent
		# Creases as straight ridges, not swells.
		var ridge := absf(buckle.get_noise_3d(p.x * 1.4, p.y * 1.6, p.z * 1.4))
		var wrinkle := 0.022 * (0.2 - ridge) * up
		return Vector3(p.x * belly + lean.x * p.y + wrinkle, maxf(p.y * lower, 0.0) + THICK, p.z * belly + lean.y * p.y + wrinkle)
	_panel(Vector2(box.x, box.z), func(p: Vector3) -> Vector3: return sag.call(Vector3(p.x - half.x, 0.0, p.z - half.y)))
	for wall in 4:
		var turn := Basis(Vector3.UP, wall * PI * 0.5)
		var wide := box.x if wall % 2 == 0 else box.z
		var out := half.y if wall % 2 == 0 else half.x
		var open := 0.9 if wall == fallen else 0.0
		# X along the wall, Z down from its top edge; the outside of the board faces out.
		var upright := func(along: float, height: float) -> Vector3:
			var tipped := Vector2(sin(open), cos(open)) * height
			return turn * Vector3(along - wide * 0.5, tipped.y, out + tipped.x)
		var board := func(p: Vector3) -> Vector3: return sag.call(upright.call(p.x, box.y - p.z))
		_panel(Vector2(wide, box.y), board, (TORN_LEFT | TORN_RIGHT) if wall == fallen else 0, Vector2.ZERO if wall % 2 == 0 else NO_PRINT)
		var angle := _rng.randf_range(-1.1, 0.5) - open * 0.3
		var droop := _rng.randf_range(0.2, 0.9)
		var reach := minf(box.x, box.z) * 0.5
		var gap := 0.004
		var twisted := _rng.randf_range(-0.6, 0.6)
		var flap := func(p: Vector3) -> Vector3:
			var past := reach - p.z
			var hinge: Vector3 = board.call(Vector3(p.x + gap, 0.0, 0.0))
			var twist := angle + 0.9 * (p.x / wide - 0.5) * twisted
			var turned := _hinged(past, twist, droop)
			var at := hinge + turn * Vector3(0.0, turned.y, turned.x)
			at.y = maxf(at.y, THICK * 1.2)
			return at
		_panel(Vector2(wide - 2.0 * gap, reach), flap, TORN_TOP if _rng.randf() < 0.35 else 0)
	return _centred()
