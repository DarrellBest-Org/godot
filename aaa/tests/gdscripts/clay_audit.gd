## Test helper: checks a saved clay variant the way the editor's lightmap bake and a game run see it.
##     godot --headless --path <project> --script clay_audit.gd -- res://<scene>_clay.tscn res://<scene>.tscn
## Prints "AUDIT <json>":
##   static:  the variant's GI surfaces loaded without running anything (as the bake reads them): clay, clear
##            (see-through made fully clear), see-through left as it is, and "other" (a real material: by file),
##            and the source's surface total for comparison (a node lost by the save shows as a smaller total);
##   runtime: MeshInstance3D count after both scenes have run _ready for a few frames (a node saved into the
##            variant and built again by its script shows as a larger count).
## Independent of clay_scene.gd except for the see-through rule (AaaClayOverride.is_see_through).
extends SceneTree


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var variant := _load(args[0] if args.size() > 0 else "")
	var source := _load(args[1] if args.size() > 1 else "")
	if variant == null or source == null:
		push_error("usage: clay_audit.gd -- <variant res://> <source res://>")
		quit(1)
		return
	var result := _surfaces(variant.instantiate())
	result["source_total"] = _surfaces(source.instantiate())["total"]
	result["runtime_meshes"] = await _running_meshes(variant)
	result["source_runtime_meshes"] = await _running_meshes(source)
	print("AUDIT " + JSON.stringify(result))
	quit()


func _load(path: String) -> PackedScene:
	return load(path) as PackedScene if path != "" and ResourceLoader.exists(path) else null


## Every surface of every GI-enabled geometry node, sorted into clay, see-through and other.
func _surfaces(scene: Node) -> Dictionary:
	var clay_color := Color(0.5, 0.5, 0.5).linear_to_srgb()
	var counts := {"clay": 0, "clear": 0, "see_through": 0, "total": 0, "other": {}}
	for geometry: GeometryInstance3D in scene.find_children("*", "GeometryInstance3D", true, false):
		if geometry.gi_mode == GeometryInstance3D.GI_MODE_DISABLED or geometry is MultiMeshInstance3D:
			continue  # not in the bake (the reference leaves scatter out too)
		var materials: Array[Material] = []
		var mesh_instance := geometry as MeshInstance3D
		if mesh_instance != null and mesh_instance.mesh != null:
			for surface in mesh_instance.mesh.get_surface_count():
				materials.append(mesh_instance.get_active_material(surface))
		else:
			materials.append(geometry.material_override)
		for material in materials:
			counts["total"] += 1
			var standard := material as StandardMaterial3D
			if standard != null and standard.albedo_texture == null and standard.albedo_color.is_equal_approx(clay_color):
				counts["clay"] += 1
			elif standard != null and standard.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA and standard.albedo_color.a == 0.0:
				counts["clear"] += 1  # fully clear, as Cycles draws see-through materials
			elif AaaClayOverride.is_see_through(material):
				counts["see_through"] += 1
			else:
				var key := material.resource_path.get_file() if material != null else "none"
				counts["other"][key] = counts["other"].get(key, 0) + 1
	scene.free()
	return counts


## Left out: what the reference leaves out too (a stained-glass window's sun blockers, which clay mode has none of).
func _running_meshes(packed: PackedScene) -> int:
	var scene := packed.instantiate()
	root.add_child(scene)
	for frame in 4:
		await process_frame
	var count := scene.find_children("*", "MeshInstance3D", true, false).filter(
			func(node: Node) -> bool: return not node.is_in_group(&"aaa_no_reference")).size()
	scene.queue_free()
	await process_frame
	return count
