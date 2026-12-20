@tool
class_name AaaDecalScatter
extends Node3D
## Scatters Decals (water stains, cracks, any RGBA texture) over the surfaces of existing meshes inside a box:
## the box is this node's local space, `region` wide (centred). Triangles of the meshes under `target` that face
## the chosen way (walls, floors or ceilings) are picked at random by area, so a big wall gets more than a small
## one, and decals keep `spacing` metres apart. Placement is deterministic for a `scatter_seed`.
##
## Meshes are read from their surface arrays (no physics), so it works headless, in the editor and in tests.
## On walls `upright` keeps each texture's top pointing up (a stain's streaks run down); elsewhere, and when
## `upright` is off, each decal is turned at random. Built at _ready and when a property changes; the decals
## are not saved with the scene.

enum Surfaces { WALLS, FLOORS, CEILINGS }

## Textures to pick from (RGBA, alpha = coverage), e.g. from `aaa stain` and `aaa crack`.
@export var textures: Array[Texture2D] = []:
	set(value):
		textures = value
		_rebuild()
## Where decals may go: this node's local box, centred, in metres.
@export var region := Vector3(10.0, 4.0, 10.0):
	set(value):
		region = value
		_rebuild()
## The meshes to dress: every MeshInstance3D under this node (default: the parent).
@export var target: NodePath = NodePath(".."):
	set(value):
		target = value
		_rebuild()
@export var surfaces := Surfaces.WALLS:
	set(value):
		surfaces = value
		_rebuild()
@export_range(0, 500) var count := 12:
	set(value):
		count = value
		_rebuild()
@export var scatter_seed := 1:
	set(value):
		scatter_seed = value
		_rebuild()
## Decal width range in metres (the height follows the texture's aspect).
@export var width_range := Vector2(0.8, 2.0):
	set(value):
		width_range = value
		_rebuild()
## Least distance between two decal centres, in metres.
@export_range(0.0, 20.0, 0.05) var spacing := 1.0:
	set(value):
		spacing = value
		_rebuild()
## Faces smaller than this (m²) take no decals. Keep it small for dense meshes (scans, subdivided walls);
## raise it to keep decals off narrow faces such as wall ends at corners.
@export_range(0.0, 4.0, 0.01) var min_face_area := 0.0:
	set(value):
		min_face_area = value
		_rebuild()
@export var upright := true:
	set(value):
		upright = value
		_rebuild()
## How far each decal projects, in metres (keep it small, or it reaches round corners onto other surfaces).
@export_range(0.02, 2.0, 0.01) var depth := 0.3:
	set(value):
		depth = value
		_rebuild()
@export_range(0.0, 1.0, 0.01) var albedo_mix := 0.85:
	set(value):
		albedo_mix = value
		_rebuild()

## Facing tolerance: a wall's normal is within this of horizontal, a floor's or ceiling's of vertical.
const FACING := 0.25
const TRIES_PER_DECAL := 30

var _built := false


func _ready() -> void:
	_rebuild.call_deferred()  # other generators (and imported scenes) finish their own _ready first


## The placed decals, for tests and tools: [position in this node's space, its surface normal, width].
func placements() -> Array:
	var out := []
	for decal: Decal in _decals():
		out.append([decal.position, decal.basis.y.normalized(), decal.size.x])
	return out


func _decals() -> Array[Decal]:
	var out: Array[Decal] = []
	for child in get_children(true):
		if child is Decal:
			out.append(child)
	return out


func _rebuild() -> void:
	if not is_inside_tree():
		return
	for child in _decals():
		remove_child(child)
		child.free()
	if textures.is_empty() or count == 0:
		return
	var triangles := _triangles()
	if triangles.is_empty():
		push_warning("%s: no faces to dress (target, region, surfaces or min_face_area)" % get_path())
		return
	var cumulative := PackedFloat32Array()
	var total := 0.0
	for triangle: Array in triangles:
		total += triangle[2]
		cumulative.append(total)
	var rng := RandomNumberGenerator.new()
	rng.seed = scatter_seed
	var placed: Array[Vector3] = []
	var tries := 0
	while placed.size() < count and tries < count * TRIES_PER_DECAL:
		tries += 1
		var triangle: Array = triangles[mini(cumulative.bsearch(rng.randf() * total), triangles.size() - 1)]
		var point := _sample(triangle, rng)
		if not _inside(point) or placed.any(func(other: Vector3) -> bool: return other.distance_to(point) < spacing):
			continue
		placed.append(point)
		_add_decal(point, triangle[1], rng)
	if placed.size() < count:
		push_warning("%s: placed %d of %d decals (no room at this spacing, or few faces in the region)" % [get_path(), placed.size(), count])


## Triangles of the target's meshes in this node's space that face the chosen way, overlap the box and hold at
## least `min_face_area`: [[a, b, c], normal, pick weight, clipped box or null when wholly inside]. Points
## picked on them are checked against the box again.
func _triangles() -> Array:
	var root := get_node_or_null(target)
	if root == null:
		return []
	var to_local := global_transform.affine_inverse()
	var box := AABB(-region / 2.0, region)
	var out := []
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var instance := node as MeshInstance3D
		if instance.mesh == null or not instance.is_visible_in_tree() or is_ancestor_of(instance):
			continue
		var into := to_local * instance.global_transform
		if not (into * instance.get_aabb()).intersects(box):
			continue
		var mirrored := into.basis.determinant() < 0.0  # a negative scale reverses the winding
		for surface in instance.mesh.get_surface_count():
			var array_mesh := instance.mesh as ArrayMesh  # only ArrayMesh can hold strips or lines; primitives are triangles
			if array_mesh and array_mesh.surface_get_primitive_type(surface) != Mesh.PRIMITIVE_TRIANGLES:
				continue
			var arrays := instance.mesh.surface_get_arrays(surface)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
			var corners := indices.size() if not indices.is_empty() else vertices.size()
			for i in range(0, corners - 2, 3):
				var a := into * vertices[indices[i] if not indices.is_empty() else i]
				var b := into * vertices[indices[i + 1] if not indices.is_empty() else i + 1]
				var c := into * vertices[indices[i + 2] if not indices.is_empty() else i + 2]
				var cross := (c - a).cross(b - a)  # Godot's front faces wind clockwise
				if mirrored:
					cross = -cross
				var area := cross.length() / 2.0
				if area < maxf(min_face_area, 1e-6) or not AABB(a, Vector3.ZERO).expand(b).expand(c).intersects(box):
					continue
				var normal := cross.normalized()
				if not _faces(normal):
					continue
				var bounds := AABB(a, Vector3.ZERO).expand(b).expand(c)
				if box.encloses(bounds):
					out.append([[a, b, c], normal, area, null])
				else:
					# Partly outside: weight by the share of its footprint in the box, sample inside the clipped box.
					var clip := bounds.intersection(box)
					var axis := normal.abs().max_axis_index()
					var share := _footprint(clip, axis) / maxf(_footprint(bounds, axis), 1e-6)
					out.append([[a, b, c], normal, area * clampf(share, 0.0, 1.0), clip])
	return out


## A random point on the triangle. One that is partly outside the box: a random point of the clipped box, moved
## along the triangle's main axis onto its plane; Vector3.INF when that lands off the triangle (the caller retries).
func _sample(triangle: Array, rng: RandomNumberGenerator) -> Vector3:
	var a: Vector3 = triangle[0][0]
	var b: Vector3 = triangle[0][1]
	var c: Vector3 = triangle[0][2]
	if triangle[3] == null:
		var u := rng.randf()
		var v := rng.randf()
		if u + v > 1.0:
			u = 1.0 - u
			v = 1.0 - v
		return a + (b - a) * u + (c - a) * v
	var clip: AABB = triangle[3]
	var normal: Vector3 = triangle[1]
	var axis := normal.abs().max_axis_index()
	var point := clip.position + clip.size * Vector3(rng.randf(), rng.randf(), rng.randf())
	point[axis] = a[axis] - (normal.dot(point - a) - normal[axis] * (point[axis] - a[axis])) / normal[axis]
	var weights := Geometry3D.get_triangle_barycentric_coords(point, a, b, c)
	return point if weights.x >= 0.0 and weights.y >= 0.0 and weights.z >= 0.0 else Vector3.INF


## The box's size across the two axes other than `axis` (the area it covers seen along that axis).
func _footprint(bounds: AABB, axis: int) -> float:
	var size := bounds.size
	size[axis] = 1.0
	return size.x * size.y * size.z


func _faces(normal: Vector3) -> bool:
	match surfaces:
		Surfaces.WALLS:
			return absf(normal.y) < FACING
		Surfaces.FLOORS:
			return normal.y > 1.0 - FACING
		_:
			return normal.y < -(1.0 - FACING)


func _inside(point: Vector3) -> bool:
	return point.is_finite() and absf(point.x) <= region.x / 2.0 and absf(point.y) <= region.y / 2.0 and absf(point.z) <= region.z / 2.0


func _add_decal(point: Vector3, normal: Vector3, rng: RandomNumberGenerator) -> void:
	var texture: Texture2D = textures[rng.randi_range(0, textures.size() - 1)]
	var width := rng.randf_range(width_range.x, width_range.y)
	var height := width * float(texture.get_height()) / float(maxi(texture.get_width(), 1))
	# A Decal projects down its local -Y onto what is below it, texture top toward -Z: +Y out of the surface.
	var reference := Vector3.UP if absf(normal.y) < 0.9 else Vector3.FORWARD
	var along := reference.cross(normal).normalized()
	if not (upright and surfaces == Surfaces.WALLS):
		along = along.rotated(normal, rng.randf() * TAU)
	var decal := Decal.new()
	decal.name = "decal_%d" % _decals().size()
	decal.texture_albedo = texture
	decal.transform = Transform3D(Basis(along, normal, along.cross(normal)), point)
	decal.size = Vector3(width, depth, height)
	decal.albedo_mix = albedo_mix
	decal.normal_fade = 0.5
	decal.upper_fade = 0.1
	decal.lower_fade = 0.1
	add_child(decal)
