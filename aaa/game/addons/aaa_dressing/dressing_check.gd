extends SceneTree
## Builds the dressing generators headless and prints their stats as one JSON line, for tests:
##
##     godot --headless --path game --script res://addons/aaa_dressing/dressing_check.gd


func _initialize() -> void:
	# The nodes build in _ready, which runs once the tree's first frame starts.
	_run.call_deferred()


func _run() -> void:
	var stats := {}
	var bunting := AaaBunting.new()
	bunting.start = Vector3(-5.0, 4.0, 0.0)
	bunting.end = Vector3(5.0, 4.0, 0.0)
	bunting.sag = 1.0
	bunting.missing = 0.0
	root.add_child(bunting)
	stats["bunting_pennants"] = bunting.pennant_count()
	stats["bunting_lowest"] = bunting.point_at(0.5).y
	stats["bunting_end_y"] = bunting.point_at(1.0).y
	stats["bunting_surfaces"] = _mesh(bunting).get_surface_count()

	for name: String in ["climb_a", "climb_b", "climb_other", "trail"]:
		var ivy := AaaIvy.new()
		ivy.wall_size = Vector2(3.0, 4.0)
		ivy.ivy_seed = 9 if name != "climb_other" else 10
		ivy.trailing = name == "trail"
		root.add_child(ivy)
		var box := _mesh(ivy).get_aabb()
		stats[name] = {
			"leaves": ivy.leaf_count,
			"aabb": [box.position.x, box.position.y, box.end.x, box.end.y],
			"surfaces": _mesh(ivy).get_surface_count(),
		}
	for name: String in ["walls_a", "walls_b", "walls_other", "floors"]:
		stats["scatter_" + name] = await _scatter(name)
	for name: String in ["patch", "dense", "mirrored"]:
		stats["scatter_" + name] = await _scatter_floor(name)
	print("BUILD DRESSING " + JSON.stringify(stats))
	quit(0)


func _mesh(node: Node) -> Mesh:
	return (node.get_child(0, true) as MeshInstance3D).mesh


## A wall slab (6 x 3 m, 0.2 thick, faces toward +Z and -Z) standing on a floor slab, scattered over.
func _scatter(name: String) -> Dictionary:
	var room := Node3D.new()
	root.add_child(room)
	for size: Vector3 in [Vector3(6.0, 3.0, 0.2), Vector3(6.0, 0.2, 6.0)]:
		var slab := MeshInstance3D.new()
		var box := BoxMesh.new()
		box.size = size
		slab.mesh = box
		slab.position = Vector3(0.0, 1.5 if size.y > 1.0 else -0.1, 0.0)
		room.add_child(slab)
	var scatter := AaaDecalScatter.new()
	var texture := ImageTexture.create_from_image(Image.create(64, 96, false, Image.FORMAT_RGBA8))
	scatter.textures = [texture]
	scatter.region = Vector3(8.0, 4.0, 8.0)
	scatter.position = Vector3(0.0, 1.5, 0.0)
	scatter.count = 10
	scatter.spacing = 0.5
	scatter.scatter_seed = 7 if name != "walls_other" else 8
	scatter.surfaces = AaaDecalScatter.Surfaces.FLOORS if name == "floors" else AaaDecalScatter.Surfaces.WALLS
	room.add_child(scatter)
	await process_frame  # it builds a frame after _ready
	var placed := []
	for entry: Array in scatter.placements():
		var at: Vector3 = entry[0]
		var normal: Vector3 = entry[1]
		placed.append([snappedf(at.x, 0.0001), snappedf(at.y, 0.0001), snappedf(at.z, 0.0001), snappedf(normal.x, 0.001), snappedf(normal.y, 0.001), snappedf(normal.z, 0.001), snappedf(entry[2], 0.0001)])
	room.queue_free()
	return {"placed": placed}


## Floors the review found the scatter missed (2026-12-20): `patch`, a 4 m box over a 30 x 30 m floor of two big
## triangles with every corner outside the box; `dense`, a 6 x 6 m floor of 7,200 small triangles (0.0025 m² each);
## `mirrored`, a floor slab under a negative scale, whose winding is reversed. Ten 0.5 m decals each.
func _scatter_floor(name: String) -> Dictionary:
	var room := Node3D.new()
	root.add_child(room)
	var floor := MeshInstance3D.new()
	if name == "dense":
		var plane := PlaneMesh.new()
		plane.size = Vector2(6.0, 6.0)
		plane.subdivide_width = 59
		plane.subdivide_depth = 59
		floor.mesh = plane
	else:
		var box := BoxMesh.new()
		box.size = Vector3(30.0, 0.2, 30.0) if name == "patch" else Vector3(6.0, 0.2, 6.0)
		floor.mesh = box
		floor.position = Vector3(0.0, -0.1, 0.0)
		if name == "mirrored":
			floor.scale = Vector3(-1.0, 1.0, 1.0)
	room.add_child(floor)
	var scatter := AaaDecalScatter.new()
	scatter.textures = [ImageTexture.create_from_image(Image.create(64, 64, false, Image.FORMAT_RGBA8))]
	scatter.region = Vector3(4.0, 1.0, 4.0)
	scatter.count = 10
	scatter.spacing = 0.5
	scatter.width_range = Vector2(0.5, 0.5)
	scatter.surfaces = AaaDecalScatter.Surfaces.FLOORS
	room.add_child(scatter)
	await process_frame
	var placed := []
	for entry: Array in scatter.placements():
		var at: Vector3 = entry[0]
		var normal: Vector3 = entry[1]
		placed.append([snappedf(at.x, 0.0001), snappedf(at.y, 0.0001), snappedf(at.z, 0.0001), snappedf(normal.y, 0.001)])
	room.queue_free()
	return {"placed": placed}
