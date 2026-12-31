class_name AaaGlassSorter
extends Node
## Draws the glass panes at or below `root` in their true back-to-front order for the active perspective camera, so
## that overlapping panes neither mix wrongly nor pop as the camera moves. Godot sorts them by the distance to each
## centre, which is wrong for close panes seen off to the side.
##
##     var sorter := AaaGlassSorter.new()
##     sorter.root = $Windows
##     add_child(sorter)
##
## Two panes that do not touch have a plane between them, and the one on the camera's side of it is in front. That must
## hold for every two panes that overlap on screen. The order is kept as long as it does, and any other that does looks
## the same, so a change never shows.
## It is applied through VisualInstance3D.sorting_offset, which this node owns while it is in the tree. The panes share
## out their own distances, so other transparent surfaces keep their usual place among them.
##
## Limits: panes that cut through each other, or that overlap in a ring, have no right order and can still pop. A mesh
## counts as its bounding box. One camera is served, the viewport's own; orthographic cameras keep Godot's order. A
## MultiMesh is one instance to Godot and cannot be sorted inside. The work grows with the square of the panes.

## Panes may overlap by this much, in metres, and still count as only touching.
const TOUCHING := 0.0005

## Everything at or below this node is searched for AaaGlass materials. Empty: this node's parent.
@export var root: Node

var _panes: Array[MeshInstance3D] = []
var _offsets: Array[float] = []  # each pane's own sorting_offset, given back on leaving the tree
var _placed: Array[Transform3D] = []
var _centres := PackedVector3Array()
var _axes: Array[Basis] = []  # each pane's own directions, unit length
var _halves := PackedVector3Array()  # half its size along them
## For the pair a < b, at _pair(a, b): the plane between them with b on its positive side. No normal: they cut.
var _between: Array[Plane] = []
var _order: Array[int] = []  # farthest first
var _rank := PackedInt32Array()  # each pane's place in _order


func _enter_tree() -> void:
	process_priority = 1000  # after whatever moves the camera


func _ready() -> void:
	refresh()


func _exit_tree() -> void:
	_give_back()
	_panes.clear()


func _process(_delta: float) -> void:
	sort_now()


## Finds the panes again. Call it after adding or removing glass.
func refresh() -> void:
	_give_back()
	_panes = AaaGlass.panes(root if root != null else get_parent())
	_offsets.clear()
	for pane in _panes:
		_offsets.append(pane.sorting_offset)
	_placed.clear()
	_order.clear()


## The panes, farthest first, as they were last drawn.
func order() -> Array[MeshInstance3D]:
	var panes: Array[MeshInstance3D] = []
	for i in _order:
		panes.append(_panes[i])
	return panes


## Sorts for the camera as it stands. Runs by itself every frame.
func sort_now() -> void:
	if _panes.any(func(pane: Variant) -> bool: return not is_instance_valid(pane) or not pane.is_inside_tree()):
		refresh()
	var camera := get_viewport().get_camera_3d()
	if _panes.is_empty() or camera == null:
		return
	if camera.projection != Camera3D.PROJECTION_PERSPECTIVE:
		_give_back()
		return
	_measure()
	var eye := camera.global_position
	var seen := _on_screen(camera)
	if not _holds(eye, seen):
		_order = _back_to_front(eye, seen)
		_rank.resize(_order.size())
		for rank in _order.size():
			_rank[_order[rank]] = rank
	_apply(eye)


## Reads where the panes are, and finds the planes between those that moved and the rest.
func _measure() -> void:
	var count := _panes.size()
	if _placed.size() != count:
		_placed.clear()
		_placed.resize(count)
		_axes.resize(count)
		_centres.resize(count)
		_halves.resize(count)
		_between.resize(count * (count - 1) / 2)
		for i in count:
			_place(i)
		for b in count:
			for a in b:
				_between[_pair(a, b)] = _separate(a, b)
		return
	var moved: Array[int] = []
	for i in count:
		if _panes[i].global_transform != _placed[i]:
			_place(i)
			moved.append(i)
	for i in moved:
		for other in count:
			if other != i:
				_between[_pair(mini(i, other), maxi(i, other))] = _separate(mini(i, other), maxi(i, other))


func _place(i: int) -> void:
	var placed := _panes[i].global_transform
	var box := _panes[i].get_aabb()
	_placed[i] = placed
	_centres[i] = placed * box.get_center()
	_halves[i] = box.size * 0.5 * placed.basis.get_scale().abs()
	_axes[i] = placed.basis.orthonormalized()


func _pair(a: int, b: int) -> int:
	return b * (b - 1) / 2 + a


## The plane midway in the widest gap between two boxes (separating axes: the faces, then pairs of edges).
func _separate(a: int, b: int) -> Plane:
	var best := Plane(Vector3.ZERO, 0.0)
	var widest := -TOUCHING
	for faces: bool in [true, false]:
		for i in 3:
			for j in 3 if not faces else 2:
				var axis: Vector3
				if faces:
					axis = _axes[a if j == 0 else b][i]
				else:
					axis = _axes[a][i].cross(_axes[b][j])
					if axis.length_squared() < 1e-6:
						continue
					axis = axis.normalized()
				if axis.dot(_centres[b] - _centres[a]) < 0.0:
					axis = -axis
				var end := axis.dot(_centres[a]) + _reach(a, axis)
				var start := axis.dot(_centres[b]) - _reach(b, axis)
				if start - end > widest:
					widest = start - end
					best = Plane(axis, (start + end) * 0.5)
		if best.normal != Vector3.ZERO:
			break
	return best


func _reach(i: int, axis: Vector3) -> float:
	var along := Vector3(_axes[i].x.dot(axis), _axes[i].y.dot(axis), _axes[i].z.dot(axis))
	return along.abs().dot(_halves[i])


## The rectangle each pane takes up on the plane one metre before the camera. Empty when it is all behind the camera,
## endless when only part of it is.
func _on_screen(camera: Camera3D) -> Array[Rect2]:
	var view := camera.global_transform.orthonormalized().affine_inverse()
	var found: Array[Rect2] = []
	for i in _panes.size():
		var centre := view * _centres[i]
		var x := view.basis * _axes[i].x * _halves[i].x
		var y := view.basis * _axes[i].y * _halves[i].y
		var z := view.basis * _axes[i].z * _halves[i].z
		var low := Vector2(INF, INF)
		var high := Vector2(-INF, -INF)
		var behind := 0
		for corner in 8:
			var at := (centre + (x if corner & 1 else -x) + (y if corner & 2 else -y)
					+ (z if corner & 4 else -z))
			if at.z > -camera.near:
				behind += 1
				continue
			var spot := Vector2(at.x, at.y) / -at.z
			low = low.min(spot)
			high = high.max(spot)
		if behind == 8:
			found.append(Rect2())
		elif behind > 0:
			found.append(Rect2(-1e6, -1e6, 2e6, 2e6))
		else:
			found.append(Rect2(low, high - low))
	return found


## Whether the last order is still right for every two panes that overlap on screen.
func _holds(eye: Vector3, seen: Array[Rect2]) -> bool:
	if _order.size() != _panes.size():
		return false
	var pair := 0
	for b in _panes.size():
		var rank := _rank[b]
		for a in b:
			var between := _between[pair]
			pair += 1
			if (between.distance_to(eye) >= 0.0) != (_rank[a] < rank):
				if between.normal != Vector3.ZERO and seen[a].intersects(seen[b]):
					return false
	return true


## Repeatedly takes a pane with nothing left behind it, by its place in the list so that a free choice never depends
## on the camera. Where panes overlap in a ring there is none: the farthest is taken.
func _back_to_front(eye: Vector3, seen: Array[Rect2]) -> Array[int]:
	var count := _panes.size()
	var waiting := PackedInt32Array()  # panes still to be drawn before this one
	waiting.resize(count)
	var in_front: Array[PackedInt32Array] = []
	for a in count:
		in_front.append(PackedInt32Array())
	for a in count:
		for b in range(a + 1, count):
			var pair := _pair(a, b)
			if _between[pair].normal == Vector3.ZERO or not seen[a].intersects(seen[b]):
				continue
			if _between[pair].distance_to(eye) >= 0.0:
				in_front[a].append(b)
				waiting[b] += 1
			else:
				in_front[b].append(a)
				waiting[a] += 1
	var left: Array[int] = []
	left.assign(range(count))
	var sorted: Array[int] = []
	while not left.is_empty():
		var next := -1
		for i in left:
			if waiting[i] == 0:
				next = i
				break
		if next < 0:
			next = left[0]
			for i in left:
				if eye.distance_squared_to(_centres[i]) > eye.distance_squared_to(_centres[next]):
					next = i
		left.erase(next)
		sorted.append(next)
		for i in in_front[next]:
			waiting[i] -= 1
	return sorted


## Deals the panes' own distances out again, largest to the first drawn. Godot sorts by distance - sorting_offset.
func _apply(eye: Vector3) -> void:
	var distances := PackedFloat32Array()
	for centre in _centres:
		distances.append(eye.distance_to(centre))
	var keys := distances.duplicate()
	keys.sort()
	var above := INF
	for rank in _order.size():
		var pane := _order[rank]
		# Equal distances would leave the order open.
		var key := minf(keys[_order.size() - 1 - rank], above - maxf(0.0001, absf(above) * 0.000001))
		if is_inf(above):
			key = keys[_order.size() - 1]
		_panes[pane].sorting_offset = distances[pane] - key
		above = key


func _give_back() -> void:
	for i in _panes.size():
		if is_instance_valid(_panes[i]):
			_panes[i].sorting_offset = _offsets[i]
