extends RefCounted
## The top of a rubble heap as it is drawn. rubble_field.gd's `surface_at` is the smooth body the pieces fill; the pieces
## stand out of it by up to half their size, which is nothing to a slab but buries a cable. This reads the pieces back
## from the heap's MultiMeshes into a height grid.

const CELL := 0.02
## Pieces shorter than this (meters) are left out: a cable beds into crumbs.
const SMALLEST := 0.045
## A mesh with more triangles than this (a scan) is read by its points alone, which lie close enough together.
const MOST_TRIANGLES := 80
## Where no piece lies, the heap's own surface less this (meters): the body between the pieces.
const HOLLOW := 0.03

## Banked soil (drift_bank.gd) over the floor and the foot of the heap, or null, and where the heap stands in the world.
var soil: Node
var frame := Transform3D.IDENTITY

var _heap: Node
var _corner := Vector2.ZERO
var _columns := 0
var _rows := 0
var _heights := PackedFloat32Array()


## Reads `heap` (it must have generated already: before this node in the tree). Null: a flat floor at Y = 0.
func read(heap: Node) -> void:
	_heap = heap
	if heap == null:
		return
	var size: Vector2 = (heap.get(&"footprint") as Vector2) * 1.7
	_corner = -size * 0.5
	_columns = ceili(size.x / CELL)
	_rows = ceili(size.y / CELL)
	_heights.resize(_columns * _rows)
	_heights.fill(-1.0)
	for child in heap.get_children():
		var cell := child as MultiMeshInstance3D
		if cell == null or not cell.multimesh.mesh is ArrayMesh or cell.name == &"Contacts" or String(cell.name).begins_with("Far"):
			continue
		_read_pieces(cell.multimesh)


func uneven() -> bool:
	return _heap != null or soil != null


## The height of the topmost piece at a point, in the heap's space.
func at(x: float, z: float) -> float:
	if soil == null:
		return _pieces_at(x, z)
	var world: Vector3 = frame * Vector3(x, 0.0, z)
	return maxf(_pieces_at(x, z), (soil.call(&"height_at_global", world) as float) - world.y)


func _pieces_at(x: float, z: float) -> float:
	if _heap == null:
		return 0.0
	var column := floori((x - _corner.x) / CELL)
	var row := floori((z - _corner.y) / CELL)
	if column >= 0 and row >= 0 and column < _columns and row < _rows:
		var height := _heights[row * _columns + column]
		if height >= 0.0:
			return height
	return maxf((_heap.call(&"surface_at", x, z) as float) - HOLLOW, 0.0)


func _read_pieces(pieces: MultiMesh) -> void:
	var mesh := pieces.mesh as ArrayMesh
	var arrays := mesh.surface_get_arrays(0)
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var corners := PackedInt32Array()
	if arrays[Mesh.ARRAY_INDEX] != null:
		corners = arrays[Mesh.ARRAY_INDEX]
	else:
		corners = PackedInt32Array(range(points.size()))
	var buffer := pieces.buffer
	@warning_ignore("integer_division")
	var stride := buffer.size() / maxi(pieces.instance_count, 1)
	for i in pieces.instance_count:
		var b := i * stride
		var place := Transform3D(Vector3(buffer[b], buffer[b + 4], buffer[b + 8]), Vector3(buffer[b + 1], buffer[b + 5], buffer[b + 9]),
				Vector3(buffer[b + 2], buffer[b + 6], buffer[b + 10]), Vector3(buffer[b + 3], buffer[b + 7], buffer[b + 11]))
		var box := place * mesh.get_aabb()
		if maxf(box.size.x, box.size.z) < SMALLEST:
			continue
		if box.end.y < (_heap.call(&"surface_at", place.origin.x, place.origin.z) as float) - HOLLOW:
			continue
		var placed := place * points
		for point in placed:
			_raise(floori((point.x - _corner.x) / CELL), floori((point.z - _corner.y) / CELL), point.y)
		if corners.size() <= MOST_TRIANGLES * 3:
			for k in range(0, corners.size(), 3):
				_read_triangle(placed[corners[k]], placed[corners[k + 1]], placed[corners[k + 2]])


func _read_triangle(a: Vector3, b: Vector3, c: Vector3) -> void:
	var area := (b.x - a.x) * (c.z - a.z) - (c.x - a.x) * (b.z - a.z)
	if area <= 1e-6:  # clockwise from above is Godot's front: this keeps the sides that face up
		return
	for row in range(ceili((minf(a.z, minf(b.z, c.z)) - _corner.y) / CELL - 0.5), floori((maxf(a.z, maxf(b.z, c.z)) - _corner.y) / CELL - 0.5) + 1):
		var z := _corner.y + (row + 0.5) * CELL
		for column in range(ceili((minf(a.x, minf(b.x, c.x)) - _corner.x) / CELL - 0.5), floori((maxf(a.x, maxf(b.x, c.x)) - _corner.x) / CELL - 0.5) + 1):
			var x := _corner.x + (column + 0.5) * CELL
			var v := ((x - a.x) * (c.z - a.z) - (c.x - a.x) * (z - a.z)) / area
			var w := ((b.x - a.x) * (z - a.z) - (x - a.x) * (b.z - a.z)) / area
			if v >= 0.0 and w >= 0.0 and v + w <= 1.0:
				_raise(column, row, a.y + v * (b.y - a.y) + w * (c.y - a.y))


func _raise(column: int, row: int, height: float) -> void:
	if column >= 0 and row >= 0 and column < _columns and row < _rows:
		var index := row * _columns + column
		_heights[index] = maxf(_heights[index], height)
