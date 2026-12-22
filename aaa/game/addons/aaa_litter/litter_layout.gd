extends RefCounted
## Decides where pieces of litter lie: in drifts, along walls, out of what is excluded, and on top of each other without
## passing through. It keeps a height map of everything laid so far, on whatever ground it is given; each piece comes
## down on its own underside (`Imprint`) until it touches.

## Finest cell of the height map (m), and how many cells it may have.
const CELL := 0.02
const MOST_CELLS := 1500000
## Air between two sheets, so they do not flicker through each other.
const CLEARANCE := 0.0008

## The under and upper side of a mesh, sampled on a grid.
class Imprint:
	var spots := PackedVector3Array()  # x, lowest y, z
	var tops := PackedFloat32Array()
	var mean_low := 0.0
	var radius := 0.0
	var cell := CELL

	static func of(mesh: Mesh, cell := CELL) -> Imprint:
		var lows: Dictionary[Vector2i, float] = {}
		var highs: Dictionary[Vector2i, float] = {}
		var made := Imprint.new()
		made.cell = cell
		var corners := mesh.get_faces()
		for i in range(0, corners.size(), 3):
			var a := corners[i]
			var ab := corners[i + 1] - a
			var ac := corners[i + 2] - a
			var steps := clampi(ceili(maxf(maxf(ab.length(), ac.length()), (ac - ab).length()) / (cell * 0.6)), 1, 60)
			for u in steps + 1:
				for v in steps + 1 - u:
					var p := a + ab * (float(u) / steps) + ac * (float(v) / steps)
					var key := Vector2i(floori(p.x / cell), floori(p.z / cell))
					lows[key] = minf(lows.get(key, INF), p.y)
					highs[key] = maxf(highs.get(key, -INF), p.y)
					made.radius = maxf(made.radius, Vector2(p.x, p.z).length())
		for key in lows:
			made.spots.append(Vector3((key.x + 0.5) * cell, lows[key], (key.y + 0.5) * cell))
			made.tops.append(highs[key])
			made.mean_low += lows[key] / lows.size()
		return made

var area := Vector2.ONE
## Pairs of points (X, Z): the walls litter gathers along.
var walls := PackedVector2Array()
var exclude: Array[AABB] = []
## Node asked for the ground's height through `surface_at` or `height_at`; null: a flat floor at Y = 0.
var ground_node: Node = null
## 0 spreads litter evenly, 1 leaves the floor between the drifts almost bare.
var clustering := 0.8
var drift_width := 0.45
## The widest mean gap accepted under any piece, over what its own shape leaves (m), and the widest there is.
var widest_gap := 0.0

var _rng: RandomNumberGenerator
var _drifts := FastNoiseLite.new()
var _cell := CELL
var _columns := 0
var _rows := 0
var _tops := PackedFloat32Array()


func begin(rng: RandomNumberGenerator) -> void:
	_rng = rng
	_drifts.seed = rng.randi()
	_drifts.frequency = 0.55
	_drifts.fractal_octaves = 3
	_cell = maxf(CELL, sqrt(area.x * area.y / MOST_CELLS))
	_columns = maxi(1, ceili(area.x / _cell))
	_rows = maxi(1, ceili(area.y / _cell))
	_tops.resize(_columns * _rows)
	_tops.fill(NAN)


func ground(x: float, z: float) -> float:
	if ground_node == null:
		return 0.0
	return ground_node.call(&"surface_at" if ground_node.has_method(&"surface_at") else &"height_at", x, z)


## How much litter gathers at a place, 0 to 1. `to_walls`: how strongly this kind keeps to the walls (0 to 1).
func gathers(at: Vector2, to_walls: float) -> float:
	var near := INF
	for i in range(0, walls.size() - 1, 2):
		near = minf(near, at.distance_to(Geometry2D.get_closest_point_to_segment(at, walls[i], walls[i + 1])))
	var wall := exp(-near / drift_width) if near < INF else 0.0
	var patch := smoothstep(0.08, 0.38, _drifts.get_noise_2d(at.x, at.y))
	var drift := clampf(wall * (0.35 + 1.1 * patch) + (1.0 - to_walls) * patch * 0.75, 0.0, 1.0)
	return maxf(0.02 * (1.0 - to_walls) + drift, pow(1.0 - clustering, 2.0) * (1.0 - 0.9 * to_walls * clustering))


## Finds a place for a piece and lays it there. `gap`: the widest mean gap it may have under it over its own shape (m);
## `beside`: places it would rather be next to. Returns a zero basis when nothing fits.
func lay(imprint: Imprint, scale: float, to_walls: float, gap: float, beside := PackedVector2Array()) -> Transform3D:
	var reach := imprint.radius * scale
	var tries := 0
	for draw in 600:  # drawing a place is cheap, trying one is not
		var middle := Vector2(_rng.randf() - 0.5, _rng.randf() - 0.5) * (area - Vector2.ONE * minf(reach, area.x * 0.2))
		if not beside.is_empty() and tries < 20 and _rng.randf() < 0.75:
			middle = beside[_rng.randi() % beside.size()] + Vector2.from_angle(_rng.randf() * TAU) * reach * _rng.randf_range(1.1, 2.2)
		elif _rng.randf() > gathers(middle, to_walls):
			continue
		tries += 1
		if tries > 40:
			break
		var place := _rest(imprint, scale, middle, _rng.randf() * TAU, gap)
		if place.basis.determinant() != 0.0:
			return place
	return Transform3D(Basis.from_scale(Vector3.ZERO), Vector3.ZERO)


func _rest(imprint: Imprint, scale: float, middle: Vector2, yaw: float, gap: float) -> Transform3D:
	var none := Transform3D(Basis.from_scale(Vector3.ZERO), Vector3.ZERO)
	var up := Vector3.UP
	if ground_node != null:
		var arm := maxf(imprint.radius * scale * 0.6, 0.03)
		up = Vector3(ground(middle.x - arm, middle.y) - ground(middle.x + arm, middle.y), 2.0 * arm,
				ground(middle.x, middle.y - arm) - ground(middle.x, middle.y + arm)).normalized()
	var basis := (Basis(Quaternion(Vector3.UP, up)) * Basis(Vector3.UP, yaw)).scaled_local(Vector3.ONE * scale)
	var half := area * 0.5
	var cells := PackedInt32Array()
	var heights := PackedFloat32Array()
	var rise := -INF
	var mean := 0.0
	var margin := imprint.cell * 0.75 * scale  # a spot stands for its whole cell
	for spot in imprint.spots:
		var p := basis * spot
		var x := middle.x + p.x
		var z := middle.y + p.z
		if absf(x) + margin > half.x or absf(z) + margin > half.y or _excluded(x, z, margin):
			return none
		var index := clampi(floori((z + half.y) / _cell), 0, _rows - 1) * _columns + clampi(floori((x + half.x) / _cell), 0, _columns - 1)
		var top := _tops[index]
		if is_nan(top):
			top = ground(x, z)
			_tops[index] = top
		rise = maxf(rise, top - p.y)
		mean += (p.y - top - spot.y * scale) / imprint.spots.size()
		cells.append(index)
		heights.append(p.y)
	mean += rise
	if mean > gap:
		return none
	widest_gap = maxf(widest_gap, mean)
	rise += CLEARANCE
	for i in cells.size():
		_tops[cells[i]] = maxf(_tops[cells[i]], rise + heights[i] + (imprint.tops[i] - imprint.spots[i].y) * scale)
	return Transform3D(basis, Vector3(middle.x, rise, middle.y))


func _excluded(x: float, z: float, margin: float) -> bool:
	for box in exclude:
		if x > box.position.x - margin and x < box.end.x + margin and z > box.position.z - margin and z < box.end.z + margin:
			return true
	return false
