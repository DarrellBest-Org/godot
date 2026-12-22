class_name AaaSurfaceProbe
extends RefCounted
## The solid faces of a scene as one ray-castable mesh, with the questions growth asks of a spot: what is under it,
## how far the nearest wall is, how much sun and sky reach it, does rain. Works on a tree that is not running yet
## (a builder's), headless. Glass lets light through and keeps rain out; cut-out cards (leaves) do neither.

const FLOOR_NORMAL := 0.7
## Nodes in this group, and everything under them, are not surfaces.
const IGNORE_GROUP := &"aaa_no_cover"

var _solid := TriangleMesh.new()
var _glass := TriangleMesh.new()
var _has_solid := false
var _has_glass := false
var triangle_count := 0


## Collects every visible mesh under `root`, in the space of `root`'s parent.
static func from_scene(root: Node) -> AaaSurfaceProbe:
	var probe := AaaSurfaceProbe.new()
	var solid: Array[PackedVector3Array] = []
	var glass: Array[PackedVector3Array] = []
	var cache := {}
	probe._collect(root, Transform3D.IDENTITY, solid, glass, cache)
	var faces := PackedVector3Array()
	for part in solid:
		faces.append_array(part)
	probe._has_solid = not faces.is_empty() and probe._solid.create_from_faces(faces)
	probe.triangle_count = faces.size() / 3
	var panes := PackedVector3Array()
	for part in glass:
		panes.append_array(part)
	probe._has_glass = not panes.is_empty() and probe._glass.create_from_faces(panes)
	return probe


func _collect(node: Node, parent: Transform3D, solid: Array[PackedVector3Array], glass: Array[PackedVector3Array],
		cache: Dictionary) -> void:
	if node.is_in_group(IGNORE_GROUP):
		return
	var here := parent
	if node is Node3D:
		if not (node as Node3D).visible:
			return
		here = (node as Node3D).transform if (node as Node3D).top_level else parent * (node as Node3D).transform
	if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
		var instance := node as MeshInstance3D
		for surface in instance.mesh.get_surface_count():
			var material := instance.get_surface_override_material(surface)
			if instance.material_override != null:
				material = instance.material_override
			elif material == null:
				material = instance.mesh.surface_get_material(surface)
			var kind := _kind(material)
			if kind == &"cards":
				continue
			var key := [instance.mesh, surface]
			if not cache.has(key):
				cache[key] = _faces(instance.mesh, surface)
			(glass if kind == &"glass" else solid).append(here * (cache[key] as PackedVector3Array))
	for child in node.get_children():
		_collect(child, here, solid, glass, cache)


static func _kind(material: Material) -> StringName:
	if material is BaseMaterial3D:
		match (material as BaseMaterial3D).transparency:
			BaseMaterial3D.TRANSPARENCY_ALPHA, BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS:
				return &"glass"
			BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR, BaseMaterial3D.TRANSPARENCY_ALPHA_HASH:
				return &"cards"
	elif material is ShaderMaterial and (material as ShaderMaterial).shader != null:
		var code := (material as ShaderMaterial).shader.code
		if code.contains("ALPHA_SCISSOR_THRESHOLD"):
			return &"cards"
		if code.contains("ALPHA ="):
			return &"glass"
	return &"solid"


static func _faces(mesh: Mesh, surface: int) -> PackedVector3Array:
	if mesh is ArrayMesh and (mesh as ArrayMesh).surface_get_primitive_type(surface) != Mesh.PRIMITIVE_TRIANGLES:
		return PackedVector3Array()
	var arrays := mesh.surface_get_arrays(surface)
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	if arrays[Mesh.ARRAY_INDEX] == null:
		return vertices
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var out := PackedVector3Array()
	out.resize(indices.size())
	for i in indices.size():
		out[i] = vertices[indices[i]]
	return out


## The first solid face between two points: {position, normal (toward `from`)}, or empty.
func hit(from: Vector3, to: Vector3) -> Dictionary:
	if not _has_solid:
		return {}
	var found := _solid.intersect_segment(from, to)
	if not found.is_empty() and (found["normal"] as Vector3).dot(to - from) > 0.0:
		found["normal"] = -(found["normal"] as Vector3)
	return found


func blocked(from: Vector3, to: Vector3) -> bool:
	return _has_solid and not _solid.intersect_segment(from, to).is_empty()


## The nearest upright face around a spot on a floor: {distance, point, normal}; distance INF when none is in reach.
func wall(at: Vector3, reach: float, rays: int = 8, height: float = 0.04) -> Dictionary:
	var best := {"distance": INF}
	var from := at + Vector3(0.0, height, 0.0)
	for i in rays:
		var angle := TAU * i / rays
		var found := hit(from, from + Vector3(cos(angle), 0.0, sin(angle)) * reach)
		if found.is_empty() or absf((found["normal"] as Vector3).y) > 0.5:
			continue
		# The perpendicular distance to the face's plane, so slanted rays do not overstate it.
		var normal: Vector3 = found["normal"]
		var distance := absf((from - (found["position"] as Vector3)).dot(normal))
		if distance < best["distance"]:
			best = {"distance": distance, "point": found["position"], "normal": normal}
	return best


## Share of the day's direct sun that reaches a spot: `sun` (direction toward it) and the same height some hours
## either side, 0..1.
func sun(at: Vector3, to_sun: Vector3) -> float:
	var open := 0.0
	var weights := [0.15, 0.2, 0.3, 0.2, 0.15]
	for i in 5:
		var direction := to_sun.rotated(Vector3.UP, (i - 2) * 0.22)
		if not blocked(at + Vector3(0.0, 0.03, 0.0), at + direction * 60.0):
			open += weights[i]
	return open


## Share of the sky a spot sees, glass included, 0..1.
func sky(at: Vector3) -> float:
	var open := 0
	for i in 12:
		var up := 0.25 + 0.7 * (i % 3) / 2.0
		var angle := TAU * i / 12.0
		var flat := sqrt(1.0 - up * up)
		if not blocked(at + Vector3(0.0, 0.03, 0.0), at + Vector3(cos(angle) * flat, up, sin(angle) * flat) * 60.0):
			open += 1
	return open / 12.0


## True when rain falls on the spot: nothing overhead, glass counts as roof.
func rain(at: Vector3) -> bool:
	var from := at + Vector3(0.0, 0.03, 0.0)
	var to := at + Vector3(0.0, 60.0, 0.0)
	return not blocked(from, to) and not (_has_glass and not _glass.intersect_segment(from, to).is_empty())
