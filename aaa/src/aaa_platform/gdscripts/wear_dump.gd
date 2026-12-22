extends SceneTree
## Dumps a scene's triangles for the wear bake (`aaa wear`, wear.py): every visible mesh surface in world space,
## each triangle tagged with what it is made of, plus the box the wear volume covers.
##
##     godot --headless --path <project> --script wear_dump.gd -- <res:// scene> <out dir>
##
## Writes <out dir>/triangles.f32 (9 float32 per triangle: three world-space corners) and <out dir>/classes.u8
## (one byte per triangle: 0 solid, 1 see-through, 2 metal). Prints "BUILD WEAR <json>" with the counts and the
## volume: the first AaaWearVolume in the scene gives the box (its transform's origin is the box centre, `size` in
## meters) and the voxel size; with none, the box is every mesh's bounds and the voxel 0.1 m.
##
## A material's class: its `aaa_wear_class` meta ("solid", "see_through" or "metal") when set; otherwise
## see-through if it blends alpha (the same rule as the clay override) or is cut out with alpha scissor (leaf and
## bunting cards), metal if it is a BaseMaterial3D with metallic 0.5 or more. Left out, like the reference export: hidden nodes, MultiMeshInstance3D scatter and the
## "aaa_no_reference" and "aaa_no_wear" groups.

const CLAY := "res://addons/aaa_render/clay_override.gd"
const CLASSES := {"solid": 0, "see_through": 1, "metal": 2}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 2:
		push_error("usage: wear_dump.gd -- <res:// scene> <out dir>")
		quit(1)
		return
	if not ResourceLoader.exists(args[0]):
		push_error("No scene at %s." % args[0])
		quit(1)
		return
	var clay: GDScript = load(CLAY) if ResourceLoader.exists(CLAY) else null
	var out_dir := args[1]
	DirAccess.make_dir_recursive_absolute(out_dir)
	var instance := (load(args[0]) as PackedScene).instantiate()
	root.add_child(instance)
	await process_frame  # generated dressing builds in _ready

	var volume: Node3D = null
	for node in instance.find_children("*", "Node3D", true, false):
		if node.is_in_group(&"aaa_wear_volume"):
			volume = node
			break

	var corners := PackedFloat32Array()
	var classes := PackedByteArray()
	var bounds := AABB()
	var first := true
	var per_class := {"solid": 0, "see_through": 0, "metal": 0}
	for mesh_instance: MeshInstance3D in instance.find_children("*", "MeshInstance3D", true, false):
		if mesh_instance.mesh == null or not mesh_instance.is_visible_in_tree() or _skipped(mesh_instance):
			continue
		var to_world := mesh_instance.global_transform
		for surface in mesh_instance.mesh.get_surface_count():
			var kind := _class_of(mesh_instance.get_active_material(surface), clay)
			var arrays := mesh_instance.mesh.surface_get_arrays(surface)
			var vertices: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
			var count := indices.size() if not indices.is_empty() else vertices.size()
			for i in range(0, count - 2, 3):
				for k in 3:
					var p := to_world * vertices[indices[i + k] if not indices.is_empty() else i + k]
					corners.append_array(PackedFloat32Array([p.x, p.y, p.z]))
					if first:
						bounds = AABB(p, Vector3.ZERO)
						first = false
					else:
						bounds = bounds.expand(p)
				classes.append(kind)
				per_class[CLASSES.find_key(kind)] += 1

	var origin := bounds.position
	var size := bounds.size
	var voxel := 0.1
	if volume != null:
		size = volume.get(&"size")
		origin = volume.global_position - size * 0.5
		voxel = volume.get(&"voxel_size")
	var file := FileAccess.open(out_dir.path_join("triangles.f32"), FileAccess.WRITE)
	file.store_buffer(corners.to_byte_array())
	file.close()
	file = FileAccess.open(out_dir.path_join("classes.u8"), FileAccess.WRITE)
	file.store_buffer(classes)
	file.close()
	var report := {
		"ok": classes.size() > 0, "triangles": classes.size(), "per_class": per_class,
		"origin": [origin.x, origin.y, origin.z], "size": [size.x, size.y, size.z], "voxel": voxel,
		"volume_node": String(instance.get_path_to(volume)) if volume != null else "",
	}
	print("BUILD WEAR " + JSON.stringify(report))
	quit(0 if report["ok"] else 1)


func _skipped(node: Node) -> bool:
	var at := node
	while at != null:
		if at.is_in_group(&"aaa_no_reference") or at.is_in_group(&"aaa_no_wear"):
			return true
		at = at.get_parent()
	return false


func _class_of(material: Material, clay: GDScript) -> int:
	if material == null:
		return CLASSES["solid"]
	if material.has_meta(&"aaa_wear_class"):
		return CLASSES.get(String(material.get_meta(&"aaa_wear_class")), CLASSES["solid"])
	if clay != null and clay.is_see_through(material):
		return CLASSES["see_through"]
	# Cut-out cards (leaves, bunting, wire mesh): mostly holes. They neither shelter nor make crevices.
	if material is BaseMaterial3D and (material as BaseMaterial3D).transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
		return CLASSES["see_through"]
	if material is ShaderMaterial and (material as ShaderMaterial).shader != null \
			and (material as ShaderMaterial).shader.code.contains("ALPHA_SCISSOR_THRESHOLD"):
		return CLASSES["see_through"]
	if material is BaseMaterial3D and (material as BaseMaterial3D).metallic >= 0.5:
		return CLASSES["metal"]
	return CLASSES["solid"]
