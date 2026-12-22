extends SceneTree
## Exports a scene for an offline reference render (the platform's `aaa reference`): its geometry as glTF
## (meshes and generated dressing, after _ready has built them) and a JSON sidecar with what glTF does not carry
## the same way: the views (cameras in the "aaa_view" group), the sun, the sky (panorama HDRI, rotation,
## energy), which materials are see-through and any stained glass (its images and where each window is).
##
##     godot --headless --path <project> --script scene_export.gd -- <res:// scene> <out dir>
##
## Prints "BUILD EXPORT <json>". Materials are not exported: the reference is a clay render (lighting only),
## compared with the game's clay mode (addons/aaa_render/clay_override.gd). Left out: lights and cameras (the
## sidecar carries them), hidden nodes, instanced scatter (MultiMeshInstance3D) and anything in the
## "aaa_no_reference" group.

const CLAY := "res://addons/aaa_render/clay_override.gd"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 2:
		push_error("usage: scene_export.gd -- <res:// scene> <out dir>")
		quit(1)
		return
	if not ResourceLoader.exists(args[0]):
		push_error("No scene at %s." % args[0])
		quit(1)
		return
	var clay: GDScript = load(CLAY) if ResourceLoader.exists(CLAY) else null
	if clay == null:
		push_error("The project has no %s (the platform's aaa_render addon)." % CLAY)
		quit(1)
		return
	var out_dir := args[1]
	DirAccess.make_dir_recursive_absolute(out_dir)
	var instance := (load(args[0]) as PackedScene).instantiate()
	root.add_child(instance)
	await process_frame  # generated dressing builds in _ready

	var sidecar := {"scene": args[0], "views": {}, "sun": null, "sky": null, "see_through": [],
			"stained_glass": []}
	for camera: Camera3D in instance.find_children("*", "Camera3D", true, false):
		if not camera.is_in_group(&"aaa_view"):
			continue
		var t := camera.global_transform
		sidecar["views"][String(camera.name)] = {
			"origin": _vec(t.origin), "basis": [_vec(t.basis.x), _vec(t.basis.y), _vec(t.basis.z)],
			"fov_degrees": camera.fov,
		}
	for light: DirectionalLight3D in instance.find_children("*", "DirectionalLight3D", true, false):
		if light.visible and sidecar["sun"] == null:
			sidecar["sun"] = {
				"toward_light": _vec(light.global_transform.basis.z), "energy": light.light_energy,
				"color": [light.light_color.r, light.light_color.g, light.light_color.b],
				"angular_distance": light.light_angular_distance,
			}
	for world: WorldEnvironment in instance.find_children("*", "WorldEnvironment", true, false):
		var environment := world.environment
		if environment == null:
			continue
		sidecar["exposure"] = environment.tonemap_exposure
		if environment.sky != null and environment.sky.sky_material is PanoramaSkyMaterial:
			var sky := environment.sky.sky_material as PanoramaSkyMaterial
			sidecar["sky"] = {
				"hdri": ProjectSettings.globalize_path(sky.panorama.resource_path),
				"energy": sky.energy_multiplier, "rotation_y": environment.sky_rotation.y,
			}

	for node in instance.find_children("*", "Node3D", true, false):
		if node.has_method(&"reference_panels"):
			sidecar["stained_glass"].append(node.call(&"reference_panels"))

	var see_through := {}
	for mesh_instance: MeshInstance3D in instance.find_children("*", "MeshInstance3D", true, false):
		if mesh_instance.mesh == null:
			continue
		for surface in mesh_instance.mesh.get_surface_count():
			var material := mesh_instance.get_active_material(surface)
			if clay.is_see_through(material):
				see_through[material.resource_name] = true
	sidecar["see_through"] = see_through.keys()

	var dropped := 0
	for node in instance.find_children("*", "", true, false):
		if not is_instance_valid(node):
			continue
		# Blender's importer turns each scatter instance into its own object (58,000 for the pool), and small
		# debris barely changes the lighting being compared. Hidden nodes render nothing; dropping them also keeps
		# KHR_node_visibility, which Blender's importer refuses, out of the file.
		var drop := node is Light3D or node is Camera3D or node is MultiMeshInstance3D
		drop = drop or node.is_in_group(&"aaa_no_reference") or (node is Node3D and not (node as Node3D).visible)
		if drop:
			node.free()
			dropped += 1
	var document := GLTFDocument.new()
	var state := GLTFState.new()
	var error := document.append_from_scene(instance, state)
	var glb := out_dir.path_join("scene.glb")
	if error == OK:
		error = document.write_to_filesystem(state, glb)
	var json := out_dir.path_join("scene.json")
	var file := FileAccess.open(json, FileAccess.WRITE)
	file.store_string(JSON.stringify(sidecar, "  "))
	file.close()
	var report := {
		"ok": error == OK and not sidecar["views"].is_empty(), "glb": glb, "json": json, "error": error,
		"views": sidecar["views"].keys(), "sun": sidecar["sun"] != null, "sky": sidecar["sky"] != null,
		"dropped": dropped, "exposure": sidecar.get("exposure", 1.0),
	}
	print("BUILD EXPORT " + JSON.stringify(report))
	quit(0 if report["ok"] else 1)


func _vec(v: Vector3) -> Array:
	return [v.x, v.y, v.z]
