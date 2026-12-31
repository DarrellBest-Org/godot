class_name AaaMeshCopy
extends RefCounted
## What a mesh holds, in main memory. Godot keeps meshes on the graphics card only, and to read one back, with all its shapes,
## the game has to stand still: up to 34 ms for a body. Here each is read once for as long as it is there.

const KEPT := [Mesh.ARRAY_VERTEX, Mesh.ARRAY_NORMAL, Mesh.ARRAY_TEX_UV2, Mesh.ARRAY_BONES, Mesh.ARRAY_WEIGHTS, Mesh.ARRAY_INDEX]

var _mesh: WeakRef
var _surfaces := {}  # their arrays, without those that nobody needs
var _shapes := {}  # [surface, shape]: the places of its vertices
var _lock := Mutex.new()

static var _known := {}  # by the number of the mesh
static var _all := Mutex.new()


## The copy of a mesh. It may be used on any thread.
static func of(mesh: ArrayMesh) -> AaaMeshCopy:
	_all.lock()
	var id := mesh.get_instance_id()
	if not _known.has(id) or _known[id]._mesh.get_ref() != mesh:
		_known[id] = _new(mesh)
	var out: AaaMeshCopy = _known[id]
	_all.unlock()
	return out


static func _new(mesh: ArrayMesh) -> AaaMeshCopy:
	for other: int in _known.keys():
		if _known[other]._mesh.get_ref() == null:
			_known.erase(other)
	var out := AaaMeshCopy.new()
	out._mesh = weakref(mesh)
	mesh.changed.connect(out._forget)
	return out


func arrays(surface: int) -> Array:
	_lock.lock()
	if not _surfaces.has(surface):
		var mesh: ArrayMesh = _mesh.get_ref()
		_surfaces[surface] = _some(mesh.surface_get_arrays(surface))
	var out: Array = _surfaces[surface]
	_lock.unlock()
	return out


func shape(surface: int, number: int, wanted: Array) -> PackedVector3Array:
	_lock.lock()
	if not _shapes.has([surface, number]):
		var mesh: ArrayMesh = _mesh.get_ref()
		var all := mesh.surface_get_blend_shape_arrays(surface)
		for one: int in wanted:  # they come all together, and a body has a hundred of them
			_shapes[[surface, one]] = all[one][Mesh.ARRAY_VERTEX]
	var out: PackedVector3Array = _shapes[[surface, number]]
	_lock.unlock()
	return out


static func _some(arrays: Array) -> Array:
	var out := []
	out.resize(Mesh.ARRAY_MAX)
	for kind: int in KEPT:
		out[kind] = arrays[kind]
	return out


func _forget() -> void:
	_lock.lock()
	_surfaces.clear()
	_shapes.clear()
	_lock.unlock()


## The vertices of a surface that are still drawn if those marked 1 in `hidden` are not: a triangle goes with its three corners.
static func drawn(arrays: Array, hidden: PackedByteArray) -> PackedInt32Array:
	var index: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array(range(arrays[Mesh.ARRAY_VERTEX].size()))
	if hidden.size() != arrays[Mesh.ARRAY_VERTEX].size():
		return index
	var out := PackedInt32Array()
	for t in range(0, index.size() - 2, 3):
		if not (hidden[index[t]] and hidden[index[t + 1]] and hidden[index[t + 2]]):
			out.append(index[t])
			out.append(index[t + 1])
			out.append(index[t + 2])
	return out
