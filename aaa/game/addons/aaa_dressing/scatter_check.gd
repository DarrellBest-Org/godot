extends SceneTree
## Checks AaaDecalScatter's mesh lookup against a brute-force walk of every triangle, for tests:
##
##     godot --headless --path game --script res://addons/aaa_dressing/scatter_check.gd
##
## Prints one JSON line: per case whether the candidate triangles are exactly the reference's and how many it read,
## then what a burst of property changes, a changed mesh and a freed mesh do.

const REGIONS: Array[Vector3] = [Vector3(1.5, 1.5, 1.5), Vector3(4.0, 0.7, 2.0), Vector3(80.0, 40.0, 80.0)]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var terrain := _terrain(120)
	var soup := _soup(20000)
	var turned := Basis(Vector3(0.3, 1.0, -0.2).normalized(), 0.7)
	var transforms := {
		"plain": Transform3D.IDENTITY,
		"turned": Transform3D(turned, Vector3(3.0, 1.0, -2.0)),
		"stretched": Transform3D(turned.scaled(Vector3(3.0, 0.4, 1.7)), Vector3(-1.0, 0.0, 2.0)),
		"mirrored": Transform3D(turned.scaled(Vector3(-1.0, 1.0, 1.3)), Vector3(0.5, 0.0, 0.0)),
		"far": Transform3D(turned, Vector3(4000.0, 20.0, -3000.0)),
	}
	var cases := []
	for mesh: Mesh in [terrain, soup, _sheet()]:
		for transform_name: String in transforms:
			var at: Transform3D = transforms[transform_name]
			var room := Node3D.new()
			root.add_child(room)
			var instance := MeshInstance3D.new()
			instance.mesh = mesh
			instance.transform = at
			room.add_child(instance)
			var scatter := _scatter()
			room.add_child(scatter)
			await process_frame
			for region in REGIONS:
				for surfaces: int in [0, 1, 2]:
					scatter.region = region
					scatter.surfaces = surfaces
					scatter.transform = Transform3D(Basis(Vector3.UP, 0.4), at * Vector3(1.3, 0.1, -2.1))
					var found := scatter._triangles()
					scatter.placements()  # applies the changes, so `scan` below is this region's
					var scan: Variant = scatter.get("scan")
					var reference := _reference(instance, scatter)
					cases.append({
						"mesh": mesh.resource_name, "transform": transform_name, "region": region.x,
						"same": found == reference, "found": found.size(),
						"visited": scan["visited"] if scan else _count(mesh), "total": _count(mesh),
					})
			room.free()
	print("BUILD SCATTER " + JSON.stringify({"cases": cases, "burst": await _burst(), "cache": await _cache(terrain)}))
	quit(0)


func _scatter() -> AaaDecalScatter:
	var scatter := AaaDecalScatter.new()
	scatter.textures = [ImageTexture.create_from_image(Image.create(64, 64, false, Image.FORMAT_RGBA8))]
	scatter.count = 5
	scatter.spacing = 0.1
	return scatter


## Decals added when six properties change in one frame, and the placements before and after.
func _burst() -> Dictionary:
	var room := Node3D.new()
	root.add_child(room)
	var instance := MeshInstance3D.new()
	instance.mesh = _sheet()
	room.add_child(instance)
	var scatter := _scatter()
	scatter.surfaces = AaaDecalScatter.Surfaces.FLOORS
	room.add_child(scatter)
	await process_frame
	var added := [0]
	scatter.child_entered_tree.connect(func(_node: Node) -> void: added[0] += 1)
	var before := scatter.placements()
	scatter.region = Vector3(3.0, 1.0, 3.0)
	scatter.count = 7
	scatter.spacing = 0.2
	scatter.width_range = Vector2(0.5, 0.6)
	scatter.scatter_seed = 9
	scatter.depth = 0.2
	var at_once := scatter.placements()  # tools read it straight after a change: never stale
	await process_frame
	var out := {
		"added": added[0], "placed": at_once.size(), "changed": before != at_once,
		"settled": at_once == scatter.placements(), "albedo_mix": (scatter.get_child(0, true) as Decal).albedo_mix,
	}
	scatter.count = 3  # nobody asks: it still happens by the next frame
	await process_frame
	out["deferred"] = scatter.get_child_count(true)
	room.remove_child(scatter)
	scatter.count = 4  # changed out of the tree: applied when it is back
	room.add_child(scatter)
	await process_frame
	out["re_entered"] = scatter.get_child_count(true)
	room.free()
	return out


## Two instances share one build; a changed mesh is read again; a freed one is dropped.
func _cache(terrain: Mesh) -> Dictionary:
	var out := {}
	var room := Node3D.new()
	root.add_child(room)
	var mesh := terrain.duplicate() as ArrayMesh
	for x: float in [0.0, 1.0]:
		var instance := MeshInstance3D.new()
		instance.mesh = mesh
		instance.position.x = x
		room.add_child(instance)
	var scatter := _scatter()
	scatter.surfaces = AaaDecalScatter.Surfaces.FLOORS
	room.add_child(scatter)
	await process_frame
	out["first_build"] = scatter.scan["build"]
	scatter.rebuild()
	out["second_build"] = scatter.scan["build"]
	var arrays := mesh.surface_get_arrays(0)
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	for i in vertices.size():
		vertices[i].y += 1.0
	arrays[Mesh.ARRAY_VERTEX] = vertices
	mesh.clear_surfaces()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	scatter.region = Vector3(4.0, 4.0, 4.0)
	out["changed_same"] = scatter._triangles() == _reference(room.get_child(0), scatter) + _reference(room.get_child(1), scatter)
	var plane := PlaneMesh.new()
	plane.subdivide_width = 40
	plane.subdivide_depth = 40
	(room.get_child(0) as MeshInstance3D).mesh = plane
	(room.get_child(1) as MeshInstance3D).mesh = null
	scatter.rebuild()
	plane.size = Vector2(3.0, 3.0)  # a primitive emits `changed` only when it is next read
	out["primitive_same"] = scatter._triangles() == _reference(room.get_child(0), scatter)
	var held := AaaDecalScatter._cached_triangles
	AaaDecalScatter.clear_cache()
	out["held"] = held
	out["held_after_clear"] = AaaDecalScatter._cached_triangles
	room.free()
	return out


func _is_lines(mesh: Mesh, surface: int) -> bool:
	return mesh is ArrayMesh and (mesh as ArrayMesh).surface_get_primitive_type(surface) == Mesh.PRIMITIVE_LINES


func _count(mesh: Mesh) -> int:
	var total := 0
	for surface in mesh.get_surface_count():
		if _is_lines(mesh, surface):
			continue
		var arrays := mesh.surface_get_arrays(surface)
		var corners: int = arrays[Mesh.ARRAY_INDEX].size() if arrays[Mesh.ARRAY_INDEX] != null else arrays[Mesh.ARRAY_VERTEX].size()
		@warning_ignore("integer_division")
		total += corners / 3
	return total


## What the scatter must find: every triangle, transformed and tested one by one.
func _reference(instance: MeshInstance3D, scatter: AaaDecalScatter) -> Array:
	var into := scatter.global_transform.affine_inverse() * instance.global_transform
	var box := AABB(-scatter.region / 2.0, scatter.region)
	var out := []
	for surface in instance.mesh.get_surface_count():
		if _is_lines(instance.mesh, surface):
			continue
		var arrays := instance.mesh.surface_get_arrays(surface)
		var corners: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		if arrays[Mesh.ARRAY_INDEX] != null:
			var indexed := PackedVector3Array()
			for index: int in arrays[Mesh.ARRAY_INDEX]:
				indexed.append(corners[index])
			corners = indexed
		for i in range(0, corners.size() - 2, 3):
			var a := into * corners[i]
			var b := into * corners[i + 1]
			var c := into * corners[i + 2]
			var cross := (c - a).cross(b - a) * (-1.0 if into.basis.determinant() < 0.0 else 1.0)
			var bounds := AABB(a, Vector3.ZERO).expand(b).expand(c)
			if cross.length() / 2.0 < 1e-6 or not bounds.intersects(box) or not scatter._faces(cross.normalized()):
				continue
			if box.encloses(bounds):
				out.append([[a, b, c], cross.normalized(), cross.length() / 2.0, null])
				continue
			var clip := bounds.intersection(box)
			var axis := cross.normalized().abs().max_axis_index()
			var share := scatter._footprint(clip, axis) / maxf(scatter._footprint(bounds, axis), 1e-6)
			out.append([[a, b, c], cross.normalized(), cross.length() / 2.0 * clampf(share, 0.0, 1.0), clip])
	return out


## A 30 x 30 m hilly ground of 2 (n + 1)² triangles, indexed.
func _terrain(n: int) -> ArrayMesh:
	var plane := PlaneMesh.new()
	plane.size = Vector2(30.0, 30.0)
	plane.subdivide_width = n
	plane.subdivide_depth = n
	var arrays := plane.get_mesh_arrays()
	var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	for i in vertices.size():
		vertices[i].y = sin(vertices[i].x * 0.9) * cos(vertices[i].z * 0.7) * 1.5
	arrays[Mesh.ARRAY_VERTEX] = vertices
	var mesh := ArrayMesh.new()
	mesh.resource_name = "terrain"
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var line := []  # a surface that holds no faces: skipped
	line.resize(Mesh.ARRAY_MAX)
	line[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3.ZERO, Vector3.ONE, Vector3.UP, Vector3.RIGHT])
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_LINES, line)
	return mesh


## Loose triangles of 5 cm to 12 m in random order and directions, no index: the grid's hard case.
func _soup(triangles: int) -> ArrayMesh:
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var vertices := PackedVector3Array()
	for i in triangles:
		var at := Vector3(rng.randf_range(-10, 10), rng.randf_range(-4, 4), rng.randf_range(-10, 10))
		var reach := 12.0 if i % 200 == 0 else rng.randf_range(0.05, 0.8)
		for corner in 3:
			vertices.append(at + reach * Vector3(rng.randf() - 0.5, rng.randf() - 0.5, rng.randf() - 0.5))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	var mesh := ArrayMesh.new()
	mesh.resource_name = "soup"
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


## Two triangles, 30 m wide: no corner near the box.
func _sheet() -> PlaneMesh:
	var plane := PlaneMesh.new()
	plane.resource_name = "sheet"
	plane.size = Vector2(30.0, 30.0)
	return plane
