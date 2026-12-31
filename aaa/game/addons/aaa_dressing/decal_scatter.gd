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
## `upright` is off, each decal is turned at random. Built a frame after _ready, and once at the end of a frame in
## which properties changed (however many did); moving the node does not rebuild, call `rebuild()`. `placements()`
## and `rebuild()` answer at once. The decals are not saved with the scene.
##
## A decal lands whole on one surface (`avoid_seams`): points where it would smear over a corner, a chamfer or a tight
## curve, hang over an edge or run into a step are skipped and another is tried. AaaDecalFit has the limits.
##
## A re-scatter reads only the triangles near the box: each mesh's triangles are sorted once into a grid of small
## cells, cached for every scatter and instance that uses the mesh and dropped on Mesh.changed (see CACHE_TRIANGLES).

enum Surfaces { WALLS, FLOORS, CEILINGS }

## Textures to pick from (RGBA, alpha = coverage), e.g. from `aaa stain` and `aaa crack`.
@export var textures: Array[Texture2D] = []:
	set(value):
		textures = value
		_queue_rebuild()
## Where decals may go: this node's local box, centred, in metres.
@export var region := Vector3(10.0, 4.0, 10.0):
	set(value):
		region = value
		_queue_rebuild()
## The meshes to dress: every MeshInstance3D under this node (default: the parent).
@export var target: NodePath = NodePath(".."):
	set(value):
		target = value
		_queue_rebuild()
@export var surfaces := Surfaces.WALLS:
	set(value):
		surfaces = value
		_queue_rebuild()
@export_range(0, 500) var count := 12:
	set(value):
		count = value
		_queue_rebuild()
@export var scatter_seed := 1:
	set(value):
		scatter_seed = value
		_queue_rebuild()
## Decal width range in metres (the height follows the texture's aspect).
@export var width_range := Vector2(0.8, 2.0):
	set(value):
		width_range = value
		_queue_rebuild()
## Least distance between two decal centres, in metres.
@export_range(0.0, 20.0, 0.05) var spacing := 1.0:
	set(value):
		spacing = value
		_queue_rebuild()
## Faces smaller than this (m²) take no decals. Keep it small for dense meshes (scans, subdivided walls);
## raise it to keep decals off narrow faces such as wall ends at corners.
@export_range(0.0, 4.0, 0.01) var min_face_area := 0.0:
	set(value):
		min_face_area = value
		_queue_rebuild()
@export var upright := true:
	set(value):
		upright = value
		_queue_rebuild()
## How far each decal projects, in metres (keep it small, or it reaches round corners onto other surfaces).
@export_range(0.02, 2.0, 0.01) var depth := 0.3:
	set(value):
		depth = value
		_queue_rebuild()
## Strength over the texture's own alpha. Below 1 the wall shows through solid paint, in linear light: at 0.85 a black
## crack on light plaster comes out mid-grey (about sRGB 85).
@export_range(0.0, 1.0, 0.01) var albedo_mix := 1.0:
	set(value):
		albedo_mix = value
		_queue_rebuild()

## Skip points where the decal would be stretched or cut by a corner, an edge or a step of the `target` meshes. Off, it
## goes wherever its centre fits, which costs less on dense meshes.
@export var avoid_seams := true:
	set(value):
		avoid_seams = value
		_queue_rebuild()

const NORMAL_FADE := 0.5

## Facing tolerance: a wall's normal is within this of horizontal, a floor's or ceiling's of vertical.
const FACING := 0.25
const TRIES_PER_DECAL := 30

## Most triangles whose grids stay cached (about 25 bytes each, so 38 MB); the least recently used mesh goes first.
## A mesh with more than this is walked whole every time.
const CACHE_TRIANGLES := 1_500_000
## Average triangles to a grid cell. A mesh with fewer than two cells' worth has no grid.
const CELL_TRIANGLES := 48

## What the last rebuild read: `visited` triangles of `total` in the meshes whose bounds touch the box, and how
## many surface grids it had to `build` (0 when all were cached).
var scan := {"visited": 0, "total": 0, "build": 0}

## Mesh instance id -> [triangles, one grid per surface (null for lines and strips)], least recently used first.
static var _cache := {}
static var _cached_triangles := 0

var _built := false
var _dirty := false


## One surface's triangles sorted into cubic cells by their first corner. `bounds` holds each cell's triangles
## whole, corners that stick out of the cell included, so a box that misses it misses all of them.
class Grid:
	var vertices: PackedVector3Array
	var indices: PackedInt32Array
	var triangles := 0
	var lists: Array[PackedInt32Array] = []
	var bounds: Array[AABB] = []

	func _init(arrays: Array) -> void:
		vertices = arrays[Mesh.ARRAY_VERTEX]
		if arrays[Mesh.ARRAY_INDEX] != null:
			indices = arrays[Mesh.ARRAY_INDEX]
		if indices.is_empty():
			indices = PackedInt32Array(range(vertices.size()))
		@warning_ignore("integer_division")
		triangles = indices.size() / 3

	func sort_into_cells(whole: AABB) -> void:
		var size := whole.size
		# A surface seen from its three sides covers about this much; a cell of side `edge` takes edge² of it.
		var edge := sqrt((size.x * size.y + size.y * size.z + size.z * size.x) * CELL_TRIANGLES / triangles)
		edge = maxf(edge, whole.get_longest_axis_size() / 1024.0)
		if edge <= 0.0:
			return
		var origin := whole.position
		var step := 1.0 / edge
		var slots := {}
		var corner := 0
		for triangle in triangles:
			var a := vertices[indices[corner]]
			var cell := Vector3i((a - origin) * step)
			var slot: int = slots.get(cell, -1)
			if slot < 0:
				slot = lists.size()
				slots[cell] = slot
				lists.append(PackedInt32Array())
				bounds.append(AABB(a, Vector3.ZERO))
			lists[slot].append(triangle)
			bounds[slot] = bounds[slot].expand(a).expand(vertices[indices[corner + 1]]).expand(vertices[indices[corner + 2]])
			corner += 3

	## Triangles whose bounds may touch `box` once moved by `into`, in surface order, so that a scatter picks as if
	## it had read all. Cells are moved into the box's space, not the box into the mesh's: the walk keeps a triangle
	## by its bounds in the box's space, and a big turned triangle can pass there without touching the box at all.
	func near(into: Transform3D, box: AABB) -> PackedInt32Array:
		if lists.is_empty():
			return PackedInt32Array(range(triangles))
		var out := PackedInt32Array()
		for slot in cells(into, box):
			out.append_array(lists[slot])
		out.sort()
		return out

	## The cells whose bounds may touch `box` once moved by `into`.
	func cells(into: Transform3D, box: AABB) -> PackedInt32Array:
		var out := PackedInt32Array()
		for slot in lists.size():
			if (into * bounds[slot]).intersects(box):
				out.append(slot)
		return out


## A surface's triangles around the scatter's box, ready to be read again for every decal that is tried.
class Patch:
	var into: Transform3D  # from the mesh to the scatter's space
	var mirrored := false
	var grid: Grid
	var slots: PackedInt32Array

	## Appends the corners of the triangles that may touch `box` (in the space `to_decal` leads to), clockwise.
	func collect(to_decal: Transform3D, box: AABB, out: PackedVector3Array) -> void:
		var whole := to_decal * into
		if grid.lists.is_empty():
			for id in grid.triangles:
				_append(id, whole, out)
			return
		for slot in slots:
			if (whole * grid.bounds[slot]).intersects(box):
				for id in grid.lists[slot]:
					_append(id, whole, out)

	func _append(id: int, whole: Transform3D, out: PackedVector3Array) -> void:
		var b := grid.indices[id * 3 + 1]
		var c := grid.indices[id * 3 + 2]
		out.append(whole * grid.vertices[grid.indices[id * 3]])
		out.append(whole * grid.vertices[c if mirrored else b])
		out.append(whole * grid.vertices[b if mirrored else c])


func _ready() -> void:
	_rebuild.call_deferred()  # other generators (and imported scenes) finish their own _ready first


func _enter_tree() -> void:
	if _dirty and is_node_ready():  # a property changed while it was out of the tree
		_flush.call_deferred()


## The placed decals, for tests and tools: [position in this node's space, its surface normal, width].
func placements() -> Array:
	if _built:  # not before the first build: the target may not be ready
		_flush()
	var out := []
	for decal: Decal in _decals():
		out.append([decal.position, decal.basis.y.normalized(), decal.size.x])
	return out


## Scatters again now, e.g. after moving the node or its target.
func rebuild() -> void:
	_rebuild()


## Drops every cached mesh grid (they are rebuilt when next needed).
static func clear_cache() -> void:
	for id: int in _cache.keys():
		_forget(id)


func _queue_rebuild() -> void:
	if _dirty:
		return
	_dirty = true
	if _built and is_inside_tree():  # before the first build, the one _ready queued takes the new values
		_flush.call_deferred()


func _flush() -> void:
	if _dirty:
		_rebuild()


func _decals() -> Array[Decal]:
	var out: Array[Decal] = []
	for child in get_children(true):
		if child is Decal:
			out.append(child)
	return out


func _rebuild() -> void:
	if not is_inside_tree():
		_dirty = true
		return
	_built = true
	_dirty = false
	# The old decals are freed only after the new ones hold their textures: a texture that loses its last decal
	# leaves the renderer's decal atlas, and the whole atlas is drawn again.
	var old := _decals()
	for decal in old:
		remove_child(decal)
	_place()
	for decal in old:
		decal.free()


func _place() -> void:
	scan = {"visited": 0, "total": 0, "build": 0}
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
	var patches := _patches() if avoid_seams else ([] as Array[Patch])
	var placed: Array[Vector3] = []
	var tries := 0
	while placed.size() < count and tries < count * TRIES_PER_DECAL:
		tries += 1
		var triangle: Array = triangles[mini(cumulative.bsearch(rng.randf() * total), triangles.size() - 1)]
		var point := _sample(triangle, rng)
		if not _inside(point) or placed.any(func(other: Vector3) -> bool: return other.distance_to(point) < spacing):
			continue
		var decal := _make_decal(point, triangle[1], rng)
		if avoid_seams and not _fits(decal, patches):
			decal.free()
			continue
		decal.name = "decal_%d" % placed.size()
		add_child(decal)
		placed.append(point)
	if placed.size() < count:
		push_warning("%s: placed %d of %d decals (no room at this spacing, few faces in the region, or no flat spot wide enough)" % [get_path(), placed.size(), count])


## The surfaces a decal placed in the box can touch.
func _patches() -> Array[Patch]:
	var out: Array[Patch] = []
	var tallest := 0.0
	for texture in textures:
		tallest = maxf(tallest, float(texture.get_height()) / float(maxi(texture.get_width(), 1)))
	var width := maxf(width_range.x, width_range.y)
	var reach := AABB(-region / 2.0, region).grow(Vector3(width, depth, width * tallest).length() / 2.0)
	for instance in _instances(reach):
		var into := global_transform.affine_inverse() * instance.global_transform
		for grid: Grid in _grids(instance.mesh):
			if grid == null:
				continue
			var patch := Patch.new()
			patch.into = into
			patch.mirrored = into.basis.determinant() < 0.0
			patch.grid = grid
			patch.slots = grid.cells(into, reach)
			out.append(patch)
	return out


func _fits(decal: Decal, patches: Array[Patch]) -> bool:
	var box := AABB(-decal.size / 2.0, decal.size)
	var to_decal := decal.transform.affine_inverse()
	var corners := PackedVector3Array()
	for patch in patches:
		patch.collect(to_decal, box, corners)
	return AaaDecalFit.is_clean(AaaDecalFit.measure(corners, decal.size, decal.normal_fade))


## The visible target meshes whose bounds touch `box` (this node's space).
func _instances(box: AABB) -> Array[MeshInstance3D]:
	var out: Array[MeshInstance3D] = []
	var root := get_node_or_null(target)
	if root == null:
		return out
	var to_local := global_transform.affine_inverse()
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var instance := node as MeshInstance3D
		if instance.mesh == null or not instance.is_visible_in_tree() or is_ancestor_of(instance):
			continue
		# get_aabb also makes a changed primitive mesh rebuild and emit `changed`, before the cache is asked.
		if (to_local * instance.global_transform * instance.get_aabb()).intersects(box):
			out.append(instance)
	return out


## The mesh's grids, one per surface (null for a surface that is not triangles), from the cache or built now.
func _grids(mesh: Mesh) -> Array:
	var id := mesh.get_instance_id()
	if _cache.has(id):
		var entry: Array = _cache[id]
		_cache.erase(id)  # to the end: most recently used
		_cache[id] = entry
		return entry[1]
	var grids := []
	var total := 0
	var array_mesh := mesh as ArrayMesh  # only ArrayMesh can hold strips or lines; primitives are triangles
	for surface in mesh.get_surface_count():
		if array_mesh and array_mesh.surface_get_primitive_type(surface) != Mesh.PRIMITIVE_TRIANGLES:
			grids.append(null)
			continue
		var grid := Grid.new(mesh.surface_get_arrays(surface))
		total += grid.triangles
		grids.append(grid)
	if mesh is ImmediateMesh or total > CACHE_TRIANGLES:  # an ImmediateMesh does not say when it is cleared
		return grids
	for grid: Grid in grids:
		if grid and grid.triangles >= CELL_TRIANGLES * 2:
			var whole := AABB(grid.vertices[grid.indices[0]], Vector3.ZERO)
			for vertex in grid.vertices:
				whole = whole.expand(vertex)
			grid.sort_into_cells(whole)
			scan["build"] += 1
	for other: int in _cache.keys():
		if not is_instance_id_valid(other) or _cached_triangles + total > CACHE_TRIANGLES:
			_forget(other)
	_cache[id] = [total, grids]
	_cached_triangles += total
	mesh.changed.connect(_forget.bind(id))
	return grids


static func _forget(id: int) -> void:
	if not _cache.has(id):
		return
	_cached_triangles -= _cache[id][0]
	_cache.erase(id)
	var mesh := instance_from_id(id) as Mesh
	if mesh:
		mesh.changed.disconnect(_forget.bind(id))


## Triangles of the target's meshes in this node's space that face the chosen way, overlap the box and hold at
## least `min_face_area`: [[a, b, c], normal, pick weight, clipped box or null when wholly inside]. Points
## picked on them are checked against the box again.
func _triangles() -> Array:
	var to_local := global_transform.affine_inverse()
	var box := AABB(-region / 2.0, region)
	var least_area := maxf(min_face_area, 1e-6)
	var out := []
	for instance in _instances(box):
		var into := to_local * instance.global_transform
		var mirrored := into.basis.determinant() < 0.0  # a negative scale reverses the winding
		# Room for rounding when whole cells are moved: 1e-5 of the distances the transform works with.
		var reach := box.grow(1e-5 * (region.length() + into.origin.length() + (into * instance.get_aabb()).size.length()))
		var grids := _grids(instance.mesh)
		for grid: Grid in grids:
			if grid == null:
				continue
			var vertices := grid.vertices
			var indices := grid.indices
			var ids := grid.near(into, reach)
			scan["visited"] += ids.size()
			scan["total"] += grid.triangles
			for id in ids:
				var a := into * vertices[indices[id * 3]]
				var b := into * vertices[indices[id * 3 + 1]]
				var c := into * vertices[indices[id * 3 + 2]]
				var cross := (c - a).cross(b - a)  # Godot's front faces wind clockwise
				if mirrored:
					cross = -cross
				var area := cross.length() / 2.0
				if area < least_area:
					continue
				var normal := cross.normalized()
				if not _faces(normal):
					continue
				var bounds := AABB(a, Vector3.ZERO).expand(b).expand(c)
				if not bounds.intersects(box):
					continue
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


func _make_decal(point: Vector3, normal: Vector3, rng: RandomNumberGenerator) -> Decal:
	var texture: Texture2D = textures[rng.randi_range(0, textures.size() - 1)]
	var width := rng.randf_range(width_range.x, width_range.y)
	var height := width * float(texture.get_height()) / float(maxi(texture.get_width(), 1))
	# A Decal projects down its local -Y onto what is below it, texture top toward -Z: +Y out of the surface.
	var reference := Vector3.UP if absf(normal.y) < 0.9 else Vector3.FORWARD
	var along := reference.cross(normal).normalized()
	if not (upright and surfaces == Surfaces.WALLS):
		along = along.rotated(normal, rng.randf() * TAU)
	var decal := Decal.new()
	decal.texture_albedo = texture
	decal.transform = Transform3D(Basis(along, normal, along.cross(normal)), point)
	decal.size = Vector3(width, depth, height)
	decal.albedo_mix = albedo_mix
	decal.normal_fade = NORMAL_FADE
	decal.upper_fade = 0.1
	decal.lower_fade = 0.1
	return decal
