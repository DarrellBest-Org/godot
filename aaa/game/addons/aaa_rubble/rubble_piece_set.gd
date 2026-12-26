@tool
extends Resource
## A set of scanned broken pieces of one kind for `rubble_field.gd`: one scene, one material. Every piece in the scene comes
## as three meshes, `<name>`, `<name>_mid` and `<name>_far`, at real size (meters), lying at rest with its middle at the origin.
## All shapes of a set are drawn by one mesh: it only says how many corners to draw, and rubble_piece.gdshader looks each one
## up in `shapes` by the shape number in the piece's custom data. So a cell of a heap is one draw call however many shapes lie
## in it, and its levels of detail are the three versions. Anything that draws that mesh with another shader sees nothing.

## The share of a piece's length a coarser version is off by, about the average of its surface. The engine shows a version once
## that is under a pixel for the longest piece of a batch: the middle one below 250 pixels across, the far one below 50.
const MID_ERROR := 0.004
const FAR_ERROR := 0.02
const VERSIONS: Array[String] = ["", "_mid", "_far"]
## Pieces are drawn together with those of their set about as long (m): the largest of a batch decides from how far all of it is
## drawn in full.
const GROUPS: Array[float] = [0.3, 0.6, 1.2]
const SHAPES_WIDTH := 1536  # texels in a row of the shapes' texture: 512 corners of three

@export var scene: PackedScene
## Its shader must be rubble_piece.gdshader, or place the corners as that one does.
@export var material: ShaderMaterial
## Which share of the heap these pieces are (`RubbleField.Kind`).
@export_enum("Concrete", "Plaster", "Tile", "Brick", "Timber", "Roof tile", "Litter", "Shingle") var kind := 0
## Names that start with this are crumbs, which may be shrunk to any size.
@export var crumbs := ""
## Names that start with this are clumps, still stuck together. Only `clump_share` of the times one would fit the size is it
## used; the rest are loose pieces.
@export var clumps := ""
@export_range(0.0, 1.0, 0.01) var clump_share := 0.3
## Names that start with this keep near white instead of the field's paint (the plaster inside a house).
@export var plain := ""
## Share of the pieces whose finished face is painted in one of the field's `paint_colors` (walls and ceilings of concrete).
@export_range(0.0, 1.0, 0.01) var painted := 0.0
## Names that start with this come in one size and are not stretched (concrete block).
@export var rigid := ""
## How far a piece may be scaled from its real size.
@export var stretch := Vector2(0.9, 1.1)
## Scale pieces along their length (X) only, as lumber keeps its section.
@export var lengthwise := false
## Share of the pieces that lie with their finished face down.
@export_range(0.0, 1.0, 0.01) var face_down := 0.0

var _made: Array[Dictionary] = []
var _shapes: ImageTexture
var _fill: ShaderMaterial
var _batches: Dictionary[Array, ArrayMesh] = {}


## The pieces, made once: "name", "kind", "box" (its size, m), "length" (its longest side), "crumb", "plain", "clump",
## "clump_share", "stretch", "face_down", "hull" (points for collision), "shape" (its number in the set),
## "group" (of GROUPS) and "triangles" of each version.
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
	names = names.filter(func(label: String) -> bool: return not (label.ends_with(VERSIONS[1]) or label.ends_with(VERSIONS[2])))
	var table := PackedFloat32Array()  # where each version of each shape starts (in corners), its corners and its length
	var corners := PackedFloat32Array()
	for label: String in names:
		var surfaces: Array[Array] = []
		var box := found[label].get_aabb()
		for version in VERSIONS:
			if not found.has(label + version):
				push_error("%s: %s has no version '%s'" % [scene.resource_path, label, version])
				_made.clear()
				return _made
			surfaces.append(found[label + version].surface_get_arrays(0))
			box = box.merge(found[label + version].get_aabb())
		_made.append(_piece(label, box, surfaces))
		for surface: Array in surfaces:
			@warning_ignore("integer_division")
			var first := corners.size() / 12
			var count := (surface[Mesh.ARRAY_INDEX] as PackedInt32Array).size()
			table.append_array([first, count, box.get_longest_axis_size(), 0.0])
			_append_corners(corners, surface, box.get_center())
	_shapes = _texture(table, corners)
	return _made


## The set's material with its shapes in it.
func fill() -> ShaderMaterial:
	pieces()
	if _fill == null:
		_fill = material.duplicate()
		_fill.set_shader_parameter(&"piece_shapes", _shapes)
		_fill.set_shader_parameter(&"piece_table_size", _made.size() * VERSIONS.size())
	return _fill


## How many triangles each version of a batch of these shapes draws for every piece: those of the shape with the most.
func batch_triangles(shapes: PackedInt32Array) -> Array[int]:
	var most: Array[int] = [0, 0, 0]
	for shape in shapes:
		for version in VERSIONS.size():
			most[version] = maxi(most[version], pieces()[shape]["triangles"][version])
	return most


## One mesh that draws any of these shapes, from version `finest` (0: near, 1: middle, 2: far) down to the far one. Pieces
## shrunk to `limit` (m) have versions that much less off.
func batch_mesh(shapes: PackedInt32Array, finest: int, limit := INF) -> ArrayMesh:
	var box := Vector3.ZERO
	var longest := 0.0
	for shape in shapes:
		box = box.max(pieces()[shape]["box"])
		longest = maxf(longest, pieces()[shape]["length"])
	longest = minf(longest, limit)
	var triangles := batch_triangles(shapes)
	var key := [finest, triangles, box, longest]
	if _batches.has(key):
		return _batches[key]
	var uvs := PackedVector2Array()  # which corner of the shape, in which version
	var indices: Array[PackedInt32Array] = []
	for version in range(finest, VERSIONS.size()):
		var own := PackedInt32Array()
		for corner in triangles[version] * 3:
			own.append(uvs.size())
			uvs.append(Vector2(corner, version))
		indices.append(own)
	var points := PackedVector3Array()
	points.resize(uvs.size())
	var surface := []
	surface.resize(Mesh.ARRAY_MAX)
	surface[Mesh.ARRAY_VERTEX] = points
	surface[Mesh.ARRAY_TEX_UV] = uvs
	surface[Mesh.ARRAY_INDEX] = indices[0]
	var errors: Array[float] = [0.0, MID_ERROR * longest, FAR_ERROR * longest]
	var details := {}
	for i in range(1, indices.size()):
		details[errors[finest + i]] = indices[i]
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, surface, [], details)
	mesh.custom_aabb = AABB(-0.5 * box, box)
	_batches[key] = mesh
	return mesh


## The mesh that casts the shadows of any piece of the set.
func shade_mesh() -> ArrayMesh:
	return batch_mesh(PackedInt32Array(range(pieces().size())), VERSIONS.size() - 1)


@warning_ignore("integer_division")
func _piece(label: String, box: AABB, surfaces: Array[Array]) -> Dictionary:
	var hull := PackedVector3Array()
	for point: Vector3 in surfaces[2][Mesh.ARRAY_VERTEX]:
		hull.append(point - box.get_center())
	var triangles: Array[int] = []
	for surface in surfaces:
		triangles.append((surface[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3)
	return {
		"name": label, "kind": kind, "box": box.size, "length": box.get_longest_axis_size(), "painted": painted, "lengthwise": lengthwise,
		"stretch": Vector2.ONE if rigid != "" and label.begins_with(rigid) else stretch,
		"face_down": face_down, "crumb": crumbs != "" and label.begins_with(crumbs),
		"plain": plain != "" and label.begins_with(plain), "clump": clumps != "" and label.begins_with(clumps),
		"clump_share": clump_share, "hull": hull, "shape": _made.size(),
		"group": GROUPS.bsearch(box.get_longest_axis_size()), "triangles": triangles,
	}


## Every corner of every triangle, three texels each: place and finish (0 or 1), normal and U, tangent and V. The tangent's
## length holds its sign: 1 or 2 for a bitangent that points the other way.
static func _append_corners(corners: PackedFloat32Array, surface: Array, middle: Vector3) -> void:
	var points: PackedVector3Array = surface[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = surface[Mesh.ARRAY_NORMAL]
	var tangents: PackedFloat32Array = surface[Mesh.ARRAY_TANGENT]
	var uvs: PackedVector2Array = surface[Mesh.ARRAY_TEX_UV]
	var colors := PackedColorArray()
	if surface[Mesh.ARRAY_COLOR] != null:
		colors = surface[Mesh.ARRAY_COLOR]
	for i: int in surface[Mesh.ARRAY_INDEX]:
		var at := points[i] - middle
		var side := 1.0 if tangents[i * 4 + 3] >= 0.0 else 2.0
		corners.append_array([
			at.x, at.y, at.z, 1.0 if colors.is_empty() or colors[i].r > 0.002 else 0.0,
			normals[i].x, normals[i].y, normals[i].z, uvs[i].x,
			tangents[i * 4] * side, tangents[i * 4 + 1] * side, tangents[i * 4 + 2] * side, uvs[i].y])


## The table in the first row or rows, the corners from the next one on.
static func _texture(table: PackedFloat32Array, corners: PackedFloat32Array) -> ImageTexture:
	var row := SHAPES_WIDTH * 4
	var data := table.duplicate()
	data.resize(ceili(float(table.size()) / row) * row)
	data.append_array(corners)
	data.resize(ceili(float(data.size()) / row) * row)
	@warning_ignore("integer_division")
	return ImageTexture.create_from_image(
			Image.create_from_data(SHAPES_WIDTH, data.size() / row, false, Image.FORMAT_RGBAF, data.to_byte_array()))
