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
	print("BUILD DRESSING " + JSON.stringify(stats))
	quit(0)


func _mesh(node: Node) -> Mesh:
	return (node.get_child(0, true) as MeshInstance3D).mesh
