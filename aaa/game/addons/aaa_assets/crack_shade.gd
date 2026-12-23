@tool
extends RefCounted
## Marks the narrow faces inside cracks as shaded: the edges of roof boards laid next to each other. From across a room
## such an edge covers less than a pixel, so each one turns up in a pixel here and there. Lit as if it stood under the
## open sky, it makes a dark roof glitter with bright dots that jump with every step.
##
## The mark is the vertex colour, black inside a crack and white elsewhere, which materials read as occlusion. A vertex
## that a crack shares with an open face is doubled, so the black never runs into a face in plain view.

## The widest crack that counts, and the widest face in one, in metres. A wider face can show beside what covers it.
const CRACK := 0.012
const EDGE := 0.03
## How far off the face the search starts, so it does not find the face itself.
const LIFT := 0.0002


## The surface arrays with the cracks marked; the same arrays when there are none, or when they have colours of their own.
## `solid` is the whole mesh.
static func marked(arrays: Array, solid: TriangleMesh) -> Array:
	if arrays[Mesh.ARRAY_INDEX] == null or arrays[Mesh.ARRAY_COLOR] != null:
		return arrays
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX].duplicate()
	var in_crack := PackedInt32Array()  # places in `indices`
	var open := PackedByteArray()
	open.resize(points.size())
	for first in range(0, indices.size(), 3):
		var crack := _in_crack(points[indices[first]], points[indices[first + 1]], points[indices[first + 2]], solid)
		for place in range(first, first + 3):
			if crack:
				in_crack.append(place)
			else:
				open[indices[place]] = 1
	if in_crack.is_empty():
		return arrays
	var doubled := PackedInt32Array()  # the vertices to add a copy of
	var copies := {}
	for place in in_crack:
		var vertex := indices[place]
		if open[vertex]:
			if not copies.has(vertex):
				copies[vertex] = points.size() + doubled.size()
				doubled.append(vertex)
			indices[place] = copies[vertex]
	var result := _with_copies(arrays, points.size(), doubled)
	var colors := PackedColorArray()
	colors.resize(points.size() + doubled.size())
	colors.fill(Color.WHITE)
	for place in in_crack:
		colors[indices[place]] = Color.BLACK
	result[Mesh.ARRAY_COLOR] = colors
	result[Mesh.ARRAY_INDEX] = indices
	return result


## The arrays with a copy of each vertex of `doubled` at the end, in every array that has values per vertex.
static func _with_copies(arrays: Array, count: int, doubled: PackedInt32Array) -> Array:
	var result := arrays.duplicate()
	for slot in Mesh.ARRAY_INDEX:
		if arrays[slot] == null:
			continue
		var values: Variant = arrays[slot].duplicate()
		var per_vertex: int = values.size() / count
		for vertex in doubled:
			values.append_array(arrays[slot].slice(vertex * per_vertex, (vertex + 1) * per_vertex))
		result[slot] = values
	return result


## Whether this triangle belongs to a narrow strip and another face looks straight back at it from across a crack, in its
## middle or towards either end.
static func _in_crack(a: Vector3, b: Vector3, c: Vector3, solid: TriangleMesh) -> bool:
	var area := (c - a).cross(b - a)  # Godot's front faces are clockwise.
	if area == Vector3.ZERO:
		return false
	var normal := area.normalized()
	var along := b - a
	for side: Vector3 in [c - b, a - c]:
		if side.length() > along.length():
			along = side
	var middle := (a + b + c) / 3.0
	var across := normal.cross(along).normalized() * EDGE
	for point: Vector3 in [middle + across, middle - across]:
		if _gap(point + normal * LIFT, -normal, solid) < LIFT * 2.0:
			return false  # The surface goes on: it is part of a wide face.
	for point: Vector3 in [middle, middle + along * 0.3, middle - along * 0.3]:
		if _gap(point + normal * LIFT, normal, solid) < CRACK:
			return true
	return false


## How far it is to a face that looks straight back.
static func _gap(from: Vector3, direction: Vector3, solid: TriangleMesh) -> float:
	var hit := solid.intersect_ray(from, direction)
	if hit.is_empty() or direction.dot(hit["normal"]) > -0.95:
		return INF
	return from.distance_to(hit["position"])
