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
		var u := rng.randf()
		var v := rng.randf()
		if u + v > 1.0:
			u = 1.0 - u
			v = 1.0 - v
		var point: Vector3 = triangle[0][0] + (triangle[0][1] - triangle[0][0]) * u + (triangle[0][2] - triangle[0][0]) * v
		if not _inside(point) or placed.any(func(other: Vector3) -> bool: return other.distance_to(point) < spacing):
			continue
		placed.append(point)
		_add_decal(point, triangle[1], rng)


## Triangles of the target's meshes in this node's space that face the chosen way and have a corner in the box:
## [[a, b, c], normal, area].
func _triangles() -> Array:
	var root := get_node_or_null(target)
	if root == null:
		return []
	var to_local := global_transform.affine_inverse()
	var box := AABB(-region / 2.0, region)
	var out := []
	# A face must hold half of the smallest decal: wall end caps and frame edges at corners do not count.
	var smallest := width_range.x * width_range.x / 2.0
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var instance := node as MeshInstance3D
		if instance.mesh == null or not instance.is_visible_in_tree() or is_ancestor_of(instance):
			continue
		var into := to_local * instance.global_transform
		if not (into * instance.get_aabb()).intersects(box):
			continue
		for surface in instance.mesh.get_surface_count():
			var arrays := instance.mesh.surface_get_arrays(surface)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
			var corners := indices.size() if not indices.is_empty() else vertices.size()
			for i in range(0, corners - 2, 3):
				var a := into * vertices[indices[i] if not indices.is_empty() else i]
				var b := into * vertices[indices[i + 1] if not indices.is_empty() else i + 1]
				var c := into * vertices[indices[i + 2] if not indices.is_empty() else i + 2]
				var cross := (c - a).cross(b - a)  # Godot's front faces wind clockwise
				var area := cross.length() / 2.0
				if area < smallest or not (_inside(a) or _inside(b) or _inside(c)):
					continue
				var normal := cross.normalized()
				if _faces(normal):
					out.append([[a, b, c], normal, area])
	return out


func _faces(normal: Vector3) -> bool:
	match surfaces:
		Surfaces.WALLS:
			return absf(normal.y) < FACING
		Surfaces.FLOORS:
			return normal.y > 1.0 - FACING
		_:
			return normal.y < -(1.0 - FACING)


func _inside(point: Vector3) -> bool:
	return absf(point.x) <= region.x / 2.0 and absf(point.y) <= region.y / 2.0 and absf(point.z) <= region.z / 2.0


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
