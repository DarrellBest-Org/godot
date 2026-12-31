extends SceneTree
## AaaGlassSorter beside a changing scene: what it does to sorting_offset when panes come and go, when the camera is
## orthographic and when it is removed. Prints "BUILD GLASSSORTER {json}".


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var windows := Node3D.new()
	root.add_child(windows)
	var panes: Array[MeshInstance3D] = []
	for i in 3:
		panes.append(_pane(windows, Vector3(0.475 * i, 0.0, -0.1 * i)))
	panes[0].sorting_offset = 0.25
	var plain := MeshInstance3D.new()
	plain.mesh = QuadMesh.new()
	plain.sorting_offset = 0.5
	windows.add_child(plain)
	var camera := Camera3D.new()
	camera.position = Vector3(3.0, 0.1, 1.0)
	root.add_child(camera)
	var sorter := AaaGlassSorter.new()
	sorter.root = windows
	root.add_child(sorter)
	sorter.set_process(false)
	var report := {}
	sorter.sort_now()
	report["order"] = _numbers(sorter, panes)
	report["keys_fall"] = _keys_fall(sorter, camera)
	report["plain_offset"] = plain.sorting_offset

	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	sorter.sort_now()
	report["orthographic_offsets"] = panes.map(func(pane: MeshInstance3D) -> float: return pane.sorting_offset)
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE

	# Seen from behind, the order turns round.
	camera.position.z = -3.0
	camera.rotation.y = PI
	sorter.sort_now()
	report["order_from_behind"] = _numbers(sorter, panes)

	panes[1].free()
	panes.remove_at(1)
	sorter.sort_now()
	report["after_free"] = _numbers(sorter, panes)

	panes.append(_pane(windows, Vector3(0.2, 0.0, -0.4)))
	sorter.refresh()
	sorter.sort_now()
	report["after_adding"] = _numbers(sorter, panes)

	sorter.free()
	report["offsets_given_back"] = panes.map(func(pane: MeshInstance3D) -> float: return pane.sorting_offset)
	print("BUILD GLASSSORTER " + JSON.stringify(report))
	quit(0)


func _pane(parent: Node, at: Vector3) -> MeshInstance3D:
	var material := ShaderMaterial.new()
	material.shader = AaaGlass.FULL
	var pane := MeshInstance3D.new()
	pane.mesh = QuadMesh.new()
	pane.material_override = material
	pane.position = at
	parent.add_child(pane)
	return pane


func _numbers(sorter: AaaGlassSorter, panes: Array[MeshInstance3D]) -> Array:
	return sorter.order().map(func(pane: MeshInstance3D) -> int: return panes.find(pane))


func _keys_fall(sorter: AaaGlassSorter, camera: Camera3D) -> bool:
	var last := INF
	for pane in sorter.order():
		var key := camera.global_position.distance_to(pane.global_position) - pane.sorting_offset
		if key >= last:
			return false
		last = key
	return true
