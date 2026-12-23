@tool
extends RefCounted
## Marks the narrow faces inside cracks as shaded: the edges of roof boards laid next to each other. From across a room
## such an edge covers less than a pixel, so each one turns up in a pixel here and there. Lit as if it stood under the
## open sky, it makes a dark roof glitter with bright dots that jump with every step.
##
## The mark is the vertex colour, black inside a crack and white elsewhere, which materials read as occlusion.

## The widest crack that counts, and the widest face in one, in metres. A wider face can show where its neighbour ends.
const CRACK := 0.012
const EDGE := 0.05
## How far off the face the search starts, so it does not find the face itself.
const LIFT := 0.0002


## The surface arrays with the cracks marked; the same arrays when there are none, or when they have colours of their own.
## `solid` is the whole mesh.
static func marked(arrays: Array, solid: TriangleMesh) -> Array:
	if arrays[Mesh.ARRAY_INDEX] == null or arrays[Mesh.ARRAY_COLOR] != null:
		return arrays
	var points: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var colors := PackedColorArray()
	colors.resize(points.size())
	colors.fill(Color.WHITE)
	for first in range(0, indices.size(), 3):
		var corners := indices.slice(first, first + 3)
		if _in_crack(points[corners[0]], points[corners[1]], points[corners[2]], solid):
			for vertex in corners:
				colors[vertex] = Color.BLACK
	if not colors.has(Color.BLACK):
		return arrays
	var result := arrays.duplicate()
	result[Mesh.ARRAY_COLOR] = colors
	return result


## Whether another face looks straight back at the middle of this narrow triangle from across a crack.
static func _in_crack(a: Vector3, b: Vector3, c: Vector3, solid: TriangleMesh) -> bool:
	var area := (c - a).cross(b - a)  # Godot's front faces are clockwise.
	var longest := maxf(a.distance_to(b), maxf(b.distance_to(c), c.distance_to(a)))
	if area == Vector3.ZERO or area.length() / longest > EDGE:
		return false
	var normal := area.normalized()
	var middle := (a + b + c) / 3.0
	var hit := solid.intersect_ray(middle + normal * LIFT, normal)
	return not hit.is_empty() and middle.distance_to(hit["position"]) < CRACK and normal.dot(hit["normal"]) < -0.95
