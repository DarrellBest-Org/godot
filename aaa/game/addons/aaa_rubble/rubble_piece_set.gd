@tool
extends Resource
## A set of scanned broken pieces of one kind for `rubble_field.gd`: one scene, one material. Every piece in the scene comes
## as three meshes, `<name>`, `<name>_mid` and `<name>_far`, at real size (meters), lying at rest with its middle at the origin.
## The three become one mesh with levels of detail, so a heap draws near pieces in full and distant ones in a few triangles.

## The share of a piece's length a coarser version may be off by. The engine shows a version once that is under a pixel:
## the middle one below about 100 pixels across, the far one below about 30.
const MID_ERROR := 0.01
const FAR_ERROR := 0.03
const VERSIONS: Array[String] = ["", "_mid", "_far"]

@export var scene: PackedScene
@export var material: Material
## Which share of the heap these pieces are (`RubbleField.Kind`).
@export_enum("Concrete", "Plaster", "Tile", "Brick") var kind := 0
## Names that start with this are crumbs, which may be shrunk to any size.
@export var crumbs := ""
## Names that start with this are clumps, still stuck together. Only `clump_share` of the times one would fit the size is it
## used; the rest are loose pieces.
@export var clumps := ""
@export_range(0.0, 1.0, 0.01) var clump_share := 0.3
## Names that start with this keep near white instead of the field's paint (the plaster inside a house).
@export var plain := ""
## How far a piece may be scaled from its real size.
@export var stretch := Vector2(0.9, 1.1)
## Share of the pieces that lie with their finished face down.
@export_range(0.0, 1.0, 0.01) var face_down := 0.0

var _made: Array[Dictionary] = []


## The pieces, made once: "name", "kind", "box" (its size, m), "length" (its longest side), "crumb", "plain", "clump",
## "clump_share", "stretch", "face_down", "fill", "hull" (points for collision), and by size class (large, medium, small) "meshes" and the
## "triangles" to share cells out by: those of the middle version, since a cell in full detail is one close to the camera.
func pieces() -> Array[Dictionary]:
	if not _made.is_empty() or scene == null:
		return _made
	var root := scene.instantiate()
	var found: Dictionary[String, Mesh] = {}
	for node: MeshInstance3D in root.find_children("*", "MeshInstance3D", true, false):
		found[String(node.name)] = node.mesh
	root.free()
	var names := found.keys()
	names.sort()
	for label: String in names:
		if label.ends_with(VERSIONS[1]) or label.ends_with(VERSIONS[2]):
			continue
		var surfaces: Array[Array] = []
		var box := found[label].get_aabb()
		for version in VERSIONS:
			if not found.has(label + version):
				push_error("%s: %s has no version '%s'" % [scene.resource_path, label, version])
				return []
			surfaces.append(found[label + version].surface_get_arrays(0))
			box = box.merge(found[label + version].get_aabb())
		_made.append(_piece(label, box, surfaces))
	return _made


@warning_ignore("integer_division")
func _piece(label: String, box: AABB, surfaces: Array[Array]) -> Dictionary:
	var length := box.get_longest_axis_size()
	var near := _with_details(surfaces, [MID_ERROR * length, FAR_ERROR * length], box.get_center())
	var crumb := _with_details([surfaces[1], surfaces[2]], [FAR_ERROR * length], box.get_center())
	var hull := PackedVector3Array()
	for point: Vector3 in surfaces[2][Mesh.ARRAY_VERTEX]:
		hull.append(point - box.get_center())
	var middle: int = surfaces[1][Mesh.ARRAY_INDEX].size() / 3
	return {
		"name": label, "kind": kind, "box": box.size, "length": length, "stretch": stretch, "face_down": face_down,
		"crumb": crumbs != "" and label.begins_with(crumbs), "plain": plain != "" and label.begins_with(plain),
		"clump": clumps != "" and label.begins_with(clumps), "clump_share": clump_share, "fill": material, "hull": hull, "meshes": [near, near, crumb],
		"triangles": [middle, middle, surfaces[2][Mesh.ARRAY_INDEX].size() / 3],
	}


## One surface with the first version as its full detail and the others as its levels of detail, moved so `middle` is the
## origin. `errors` (m) are how far off each of the others is.
static func _with_details(versions: Array, errors: Array, middle: Vector3) -> ArrayMesh:
	var points := PackedVector3Array()
	var normals := PackedVector3Array()
	var tangents := PackedFloat32Array()
	var uvs := PackedVector2Array()
	var colors := PackedColorArray()
	var indices: Array[PackedInt32Array] = []
	for arrays: Array in versions:
		var first := points.size()
		var own := PackedInt32Array()
		for index: int in arrays[Mesh.ARRAY_INDEX]:
			own.append(first + index)
		indices.append(own)
		for point: Vector3 in arrays[Mesh.ARRAY_VERTEX]:
			points.append(point - middle)
		normals.append_array(arrays[Mesh.ARRAY_NORMAL])
		tangents.append_array(arrays[Mesh.ARRAY_TANGENT])
		uvs.append_array(arrays[Mesh.ARRAY_TEX_UV])
		if arrays[Mesh.ARRAY_COLOR] == null:
			var white := PackedColorArray()
			white.resize(points.size() - first)
			white.fill(Color.WHITE)
			colors.append_array(white)
		else:
			colors.append_array(arrays[Mesh.ARRAY_COLOR])
	var surface := []
	surface.resize(Mesh.ARRAY_MAX)
	surface[Mesh.ARRAY_VERTEX] = points
	surface[Mesh.ARRAY_NORMAL] = normals
	surface[Mesh.ARRAY_TANGENT] = tangents
	surface[Mesh.ARRAY_TEX_UV] = uvs
	surface[Mesh.ARRAY_COLOR] = colors
	surface[Mesh.ARRAY_INDEX] = indices[0]
	var details := {}
	for i in errors.size():
		details[errors[i]] = indices[i + 1]
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, surface, [], details)
	return mesh
