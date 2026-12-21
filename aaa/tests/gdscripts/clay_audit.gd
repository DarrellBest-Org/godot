## Test helper: loads a saved clay variant as the editor's lightmap bake sees it (no game script runs, nothing
## added to a tree) and prints "AUDIT <json>" with how many mesh surfaces that take part in GI have the clay
## material and how many keep another one, by material file. Independent of clay_scene.gd's own check.
##     godot --headless --path <project> --script clay_audit.gd -- res://<scene>_clay.tscn
extends SceneTree


func _initialize() -> void:
	var scene := (load(OS.get_cmdline_user_args()[0]) as PackedScene).instantiate()
	var clay_color := Color(0.5, 0.5, 0.5).linear_to_srgb()
	var clay := 0
	var other := {}
	for mesh_instance: MeshInstance3D in scene.find_children("*", "MeshInstance3D", true, false):
		if mesh_instance.mesh == null or mesh_instance.gi_mode == GeometryInstance3D.GI_MODE_DISABLED:
			continue
		for surface in mesh_instance.mesh.get_surface_count():
			var material := mesh_instance.get_active_material(surface)
			var standard := material as StandardMaterial3D
			if standard != null and standard.albedo_texture == null and standard.albedo_color.is_equal_approx(clay_color):
				clay += 1
			elif not AaaClayOverride.is_see_through(material):
				var key := material.resource_path.get_file() if material != null else "none"
				other[key] = other.get(key, 0) + 1
	print("AUDIT " + JSON.stringify({"clay": clay, "other": other}))
	scene.free()
	quit()
