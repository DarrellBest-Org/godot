extends SceneTree
## Grows vines over a small set headless and prints where they went as one JSON line, for tests:
##
##     godot --headless --path game --script res://addons/aaa_foliage/vine_check.gd
##
## The set: a floor, a 1 m wide, 2 m high, 0.4 m deep pier with its front at z = 0 (+Z), and a 3 m high shelf that
## sticks out 0.5 m, 4 m to the side.


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var place := Node3D.new()
	root.add_child(place)
	_box(place, Vector3(12.0, 0.2, 6.0), Vector3(0.0, -0.1, 0.0))
	_box(place, Vector3(1.0, 2.0, 0.4), Vector3(0.0, 1.0, -0.2))
	_box(place, Vector3(1.5, 0.1, 0.5), Vector3(4.0, 3.0, 0.0))
	var climb := [AaaVine.source(Vector3(0.0, 0.05, 0.03), Vector3.UP, 14, Vector2(1.0, 4.0), 0.1)] as Array[Dictionary]
	var hang := [AaaVine.source(Vector3(4.0, 3.08, 0.1), Vector3.BACK, 14, Vector2(1.0, 3.0), 0.1)] as Array[Dictionary]
	var stats := {}
	for name: String in ["a", "b", "other", "hang", "dead"]:
		var vine := AaaVine.new()
		vine.vine_seed = 4 if name == "other" else 3
		vine.sources = hang if name == "hang" else climb
		vine.dying = 1.0 if name == "dead" else 0.0
		root.add_child(vine)
		vine.grow(place)
		stats[name] = _measure(vine)
	print("BUILD VINE " + JSON.stringify(stats))
	quit(0)


func _box(place: Node3D, size: Vector3, at: Vector3) -> void:
	var part := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	part.mesh = box
	part.position = at
	place.add_child(part)


func _measure(vine: AaaVine) -> Dictionary:
	var out := vine.counts()
	var faces := {}
	var sunk := 0
	var lowest := INF
	var highest := -INF
	var hanging := 0
	var row := 0.0
	for i in vine.growth.keys.size():
		var buffer := vine.growth.buffers[i]
		for k in range(0, buffer.size(), AaaVine.STRIDE):
			var at := Vector3(buffer[k + 3], buffer[k + 7], buffer[k + 11])
			var up := Vector3(buffer[k + 1], buffer[k + 5], buffer[k + 9])
			if vine.growth.keys[i].begins_with("contact"):
				var normal := Vector3(buffer[k + 2], buffer[k + 6], buffer[k + 10]).snapped(Vector3.ONE * 0.5)
				faces["%d,%d,%d" % [normal.x, normal.y, normal.z]] = true
				continue
			lowest = minf(lowest, at.y)
			highest = maxf(highest, at.y)
			hanging += int(at.y < 2.9)
			row += floorf(buffer[k + 16] / vine.leaf_grid.x)
			for point: Vector3 in [at, at + up]:
				sunk += int(AABB(Vector3(-0.495, 0.0, -0.395), Vector3(0.99, 1.995, 0.39)).has_point(point))
	out["faces"] = faces.keys()
	out["sunk"] = sunk
	out["lowest"] = lowest
	out["highest"] = highest
	out["below_shelf"] = hanging
	out["mean_row"] = row / maxf(out["leaves"], 1.0)
	out["nodes"] = vine.get_child_count(true)
	out["digest"] = hash([vine.growth.keys, vine.growth.buffers])
	return out
