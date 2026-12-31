extends SceneTree
## Reads a model imported from USD back out of the engine: what `aaa usd-import` counts its meshes and materials by.
##
##     godot --headless --path <project> --script usd_check.gd -- <res:// model>
##
## Prints "BUILD USD {json}": every MeshInstance3D with the prim path its glTF node carried, its triangles, and for each
## surface the material's name and the parts of it that are in use.


func _init() -> void:
	var packed := load(OS.get_cmdline_user_args()[0]) as PackedScene
	if packed == null:
		push_error("usd_check: not a scene: %s" % OS.get_cmdline_user_args()[0])
		quit(1)
		return
	var scene := packed.instantiate()
	var meshes: Array[Dictionary] = []
	for node: Node in scene.find_children("*", "MeshInstance3D", true, false):
		meshes.append(_mesh(node as MeshInstance3D, scene))
	print("BUILD USD " + JSON.stringify({"meshes": meshes}))
	scene.free()
	quit()


func _mesh(instance: MeshInstance3D, scene: Node) -> Dictionary:
	var extras: Dictionary = instance.get_meta("extras", {})
	var place := instance.transform
	var above := instance.get_parent()
	while above != scene.get_parent() and above is Node3D:
		place = (above as Node3D).transform * place
		above = above.get_parent()
	var bounds := place * instance.mesh.get_aabb()
	var surfaces: Array[Dictionary] = []
	var triangles := 0
	for surface in instance.mesh.get_surface_count():
		var arrays := instance.mesh.surface_get_arrays(surface)
		var count := (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
		var used := _material(instance.mesh.surface_get_material(surface) as BaseMaterial3D)
		used["triangles"] = count
		triangles += count
		surfaces.append(used)
	return {
		"usd_path": extras.get("usd_path", ""),
		"triangles": triangles,
		"low": [bounds.position.x, bounds.position.y, bounds.position.z],
		"high": [bounds.end.x, bounds.end.y, bounds.end.z],
		"surfaces": surfaces,
	}


func _material(material: BaseMaterial3D) -> Dictionary:
	if material == null:
		return {"material": "", "used": []}
	var used: Array[String] = []
	if material.albedo_texture != null:
		used.append("base_image")
	if material.normal_enabled and material.normal_texture != null:
		used.append("normal_image")
	if material.roughness_texture != null:
		used.append("orm_image")
	if material.emission_enabled:
		used.append("emission")
	if material.vertex_color_use_as_albedo:
		used.append("vertex_color")
	if material.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
		used.append("mask")
	elif material.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED:
		used.append("blend")
	if material.cull_mode == BaseMaterial3D.CULL_DISABLED:
		used.append("double_sided")
	return {"material": material.resource_name, "used": used}
