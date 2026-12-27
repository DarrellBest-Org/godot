extends RefCounted
## The top of a heap of scanned pieces as a height map: lets pieces that hang in the air down until they lie on something, and
## works out how high the fines (dust, grit, crushed plaster) stand between them. For `rubble_field.gd`; its buffers have
## STRIDE floats a piece, the transform first. Use: `settle` or `add` once, then `fines`.

const STRIDE := 20
const CELL := 0.04  # of the height map (m)
## The fines stand at most this far under the surface the heap was filled to (m), and never under half its height.
const FLOOR_BELOW := 0.28
## A piece counts for this much of its box: its rim is broken, and what lay on a missing corner would hang.
const SOLID := 0.88
## A piece comes down until this share of it, from its first touch to lying flat, is reached: it digs in a little.
const BITE := 0.3
## Between high pieces they stand at the mean height of the pieces within FINES_REACH, less FINES_BELOW (m).
const FINES_REACH := 0.22
const FINES_BELOW := 0.06
## Dust drifts: this much of the fines' colour comes from the pieces beside them, the rest from the whole heap.
const LOCAL_TINT := 0.25
## A piece under this height (m) over the floor or the fines may stay as it was.
const SLACK := 0.01

var _half: Vector2
var _columns: int
var _rows: int
var _floor: PackedFloat32Array  # the least height of the fines, 0: bare floor
var _tops: PackedFloat32Array
var _level: PackedFloat32Array  # the height of the fines
var _colors: PackedColorArray  # by cell of the map, of the highest piece there


## `surface` gives the height a heap over `footprint` was filled to at a place (x, z).
func _init(footprint: Vector2, surface: Callable) -> void:
	_half = footprint * 0.75
	_columns = maxi(ceili(2.0 * _half.x / CELL), 1)
	_rows = maxi(ceili(2.0 * _half.y / CELL), 1)
	_floor.resize(_columns * _rows)
	for row in _rows:
		for column in _columns:
			var height: float = surface.call((column + 0.5) * CELL - _half.x, (row + 0.5) * CELL - _half.y)
			_floor[row * _columns + column] = maxf(height - FLOOR_BELOW, 0.5 * height)
	_tops = _floor.duplicate()
	_colors.resize(_columns * _rows)


## Lets the pieces down, lowest first. `box_of` gives the size (m) of a key's shape before it is scaled.
func settle(buffers: Dictionary[Vector3i, PackedFloat32Array], box_of: Callable) -> void:
	_lay_all(buffers, box_of)
	_fill()


## The pieces where they are.
func add(buffers: Dictionary[Vector3i, PackedFloat32Array], box_of: Callable) -> void:
	for key in buffers:
		var box: Vector3 = box_of.call(key)
		for at in range(0, buffers[key].size(), STRIDE):
			_lay(buffers[key], at, box, false)
	_fill()


## How high the fines stand among the pieces.
func _fill() -> void:
	var span := maxi(roundi(FINES_REACH / CELL), 1)
	_level = _blurred(_blurred(_tops, span), span)
	for i in _level.size():
		_level[i] = maxf(_level[i] - FINES_BELOW, _floor[i])


func _lay_all(buffers: Dictionary[Vector3i, PackedFloat32Array], box_of: Callable) -> void:
	var keys := buffers.keys()
	keys.sort()
	var boxes: Array[Vector3] = []
	var order: Array[Vector3] = []  # height, number of the key, place in its buffer
	for i in keys.size():
		boxes.append(box_of.call(keys[i]))
		for at in range(0, buffers[keys[i]].size(), STRIDE):
			order.append(Vector3(buffers[keys[i]][at + 7], i, at))
	order.sort()
	for entry in order:
		var key: Vector3i = keys[int(entry.y)]
		var at := int(entry.z)
		var drop := _lay(buffers[key], at, boxes[int(entry.y)], true)
		if drop > 0.0:
			buffers[key][at + 7] -= drop
			buffers[key][at + 19] -= drop


## A place for something flat `reach` (m) to each side that lies on the heap or the floor at (x, z), on whatever is highest
## there, the fines too when the heap has a body of them: where it lies, which way is up, and how far what is under it is
## from flat (m).
func rest_at(x: float, z: float, reach: float, on_fines: bool) -> Array:
	var around: Array[float] = []
	for way: Vector2 in [Vector2.ZERO, Vector2(reach, 0), Vector2(-reach, 0), Vector2(0, reach), Vector2(0, -reach)]:
		around.append(_top_at(x + way.x, z + way.y, on_fines))
	var slope := Vector2(around[1] - around[2], around[3] - around[4]) / (2.0 * reach)
	var middle := (around[1] + around[2] + around[3] + around[4]) * 0.25
	var rough := absf(around[0] - middle) + absf(around[1] + around[2] - around[3] - around[4]) * 0.5
	return [Vector3(x, maxf(around[0], middle), z), Vector3(-slope.x, 1.0, -slope.y).normalized(), rough]


func _top_at(x: float, z: float, on_fines: bool) -> float:
	var column := floori((x + _half.x) / CELL)
	var row := floori((z + _half.y) / CELL)
	if column < 0 or row < 0 or column >= _columns or row >= _rows:
		return 0.0
	var index := row * _columns + column
	return maxf(_tops[index], _level[index]) if on_fines else _tops[index]


## Puts the points of a grid at the height of the fines. `colors` gets the colour of the pieces round each, most of it that
## of the whole heap's.
func fines(points: PackedVector3Array, colors: PackedColorArray) -> void:
	var whole := Color(0, 0, 0, 0)
	for color in _colors:
		whole += color
	whole = whole / whole.a if whole.a > 0.0 else Color.WHITE
	for i in points.size():
		var column := clampi(floori((points[i].x + _half.x) / CELL), 0, _columns - 1)
		var row := clampi(floori((points[i].z + _half.y) / CELL), 0, _rows - 1)
		points[i].y = _level[row * _columns + column]
		var sum := Color(0, 0, 0, 0)
		for y in range(maxi(row - 5, 0), mini(row + 6, _rows), 2):
			for x in range(maxi(column - 5, 0), mini(column + 6, _columns), 2):
				sum += _colors[y * _columns + x]
		colors[i] = whole.lerp(sum / sum.a, LOCAL_TINT) if sum.a > 0.0 else whole


## Raises the map to the top of a piece: its box as it lies turned. With `down`, first lets it down and returns by how much.
func _lay(buffer: PackedFloat32Array, at: int, box: Vector3, down: bool) -> float:
	var middle := Vector3(buffer[at + 3], buffer[at + 7], buffer[at + 11])
	var axes: Array[Vector3] = []
	var halves := Vector3.ZERO
	var reach := Vector3.ZERO
	for k in 3:
		var axis := Vector3(buffer[at + k], buffer[at + 4 + k], buffer[at + 8 + k])
		halves[k] = 0.5 * SOLID * axis.length() * box[k]
		axis = axis.normalized()
		if absf(axis.y) < 0.001:  # so that every side has a height somewhere
			axis.y = 0.001
		axes.append(axis)
		reach += axis.abs() * halves[k]
	var cells := PackedInt32Array()
	var tops := PackedFloat32Array()
	var least := INF
	var sum := 0.0
	for row in range(maxi(ceili((middle.z - reach.z + _half.y) / CELL - 0.5), 0),
			mini(floori((middle.z + reach.z + _half.y) / CELL + 0.5), _rows)):
		for column in range(maxi(ceili((middle.x - reach.x + _half.x) / CELL - 0.5), 0),
				mini(floori((middle.x + reach.x + _half.x) / CELL + 0.5), _columns)):
			var x := (column + 0.5) * CELL - _half.x - middle.x
			var z := (row + 0.5) * CELL - _half.y - middle.z
			# Where the upright line through the cell goes into the box and out of it.
			var low := -INF
			var high := INF
			for k in 3:
				var off := axes[k].x * x + axes[k].z * z
				var one := (halves[k] - off) / axes[k].y
				var other := (-halves[k] - off) / axes[k].y
				low = maxf(low, minf(one, other))
				high = minf(high, maxf(one, other))
			if low >= high:
				continue
			cells.append(row * _columns + column)
			tops.append(middle.y + high)
			var gap := middle.y + low - _tops[cells[-1]]
			least = minf(least, gap)
			sum += gap
	if cells.is_empty():  # smaller than a cell
		var column := floori((middle.x + _half.x) / CELL)
		var row := floori((middle.z + _half.y) / CELL)
		if column < 0 or row < 0 or column >= _columns or row >= _rows:
			return 0.0
		cells.append(row * _columns + column)
		tops.append(middle.y + reach.y)
		least = middle.y - reach.y - _tops[cells[0]]
		sum = least
	var drop := least + BITE * (sum / cells.size() - least) if down else 0.0
	drop = drop if drop > SLACK else 0.0
	for i in cells.size():
		if tops[i] - drop > _tops[cells[i]]:
			_tops[cells[i]] = tops[i] - drop
			_colors[cells[i]] = Color(buffer[at + 12], buffer[at + 13], buffer[at + 14], 1.0)
	return drop


## The mean over a square `span` cells to each side.
func _blurred(from: PackedFloat32Array, span: int) -> PackedFloat32Array:
	return _blurred_rows(_blurred_rows(from, span, _columns, _rows, 1, _columns), span, _rows, _columns, _columns, 1)


static func _blurred_rows(from: PackedFloat32Array, span: int, length: int, lines: int, step: int,
		line_step: int) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(from.size())
	for line in lines:
		var start := line * line_step
		var sum := 0.0
		for i in mini(span, length):
			sum += from[start + i * step]
		for i in length:
			if i + span < length:
				sum += from[start + (i + span) * step]
			if i - span - 1 >= 0:
				sum -= from[start + (i - span - 1) * step]
			out[start + i * step] = sum / (2 * span + 1)
	return out
