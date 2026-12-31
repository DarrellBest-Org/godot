extends SceneTree
## The glass slice as shipped: the panes its AaaGlassSorter draws from each of its views, farthest first.
## Prints "BUILD GLASSSLICE {json}".


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var slice := (load("res://slices/glass/glass.tscn") as PackedScene).instantiate()
	root.add_child(slice)
	var sorter := slice.get_node("GlassSorter") as AaaGlassSorter
	var report := {}
	for view: Camera3D in slice.find_children("view_*", "Camera3D"):
		view.make_current()
		await process_frame
		await process_frame
		report[view.name] = sorter.order().map(func(pane: MeshInstance3D) -> String: return pane.name)
	print("BUILD GLASSSLICE " + JSON.stringify(report))
	quit(0)
