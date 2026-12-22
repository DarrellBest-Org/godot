extends SceneTree
## Builds heads and grooms and prints what came out, for tests/test_character.py:
##
##     godot --headless --path game --script res://addons/aaa_character/head_check.gd -- <head folder> [groom ...]
##
## Prints "BUILD HEAD {json}": the materials' shaders per mesh, triangles per groom, and for each extra groom its triangles
## at full and half density (-1 where AaaHair refused the file).


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		push_error("usage: head_check.gd -- <head folder> [groom ...]")
		quit(1)
		return
	var head := AaaHead.new()
	head.folder = args[0]
	root.add_child(head)
	var report := {"meshes": {}, "hair": {}, "grooms": [], "children": head.get_child_count(true)}
	for mesh: MeshInstance3D in head.find_children("*", "MeshInstance3D", true, false):
		if mesh is AaaHair:
			report["hair"][str(mesh.name)] = _triangles(mesh.mesh)
			continue
		var shaders := []
		for surface in mesh.mesh.get_surface_count():
			var material := mesh.get_surface_override_material(surface)
			shaders.append(material.shader.resource_path.get_file() if material is ShaderMaterial else "standard")
		report["meshes"][str(mesh.name)] = shaders
	head.rebuild()
	report["children_after_rebuild"] = head.get_child_count(true)
	for path in args.slice(1):
		report["grooms"].append([_triangles(AaaHair.build(path)), _triangles(AaaHair.build(path, 0.5))])
	print("BUILD HEAD %s" % JSON.stringify(report))
	quit()


func _triangles(mesh: Mesh) -> int:
	return -1 if mesh == null else mesh.surface_get_array_index_len(0) / 3
