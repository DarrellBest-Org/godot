extends SceneTree
## Reports how an imported kit scene's meshes cast shadows and take baked light, for tests:
##
##     godot --headless --path game --script res://addons/aaa_assets/split_check.gd -- res://kit/x.glb
##
## Prints "BUILD SPLIT <json>": one entry per MeshInstance3D with its surface materials, shadow casting and
## GI mode.


func _initialize() -> void:
	var instance := (load(OS.get_cmdline_user_args()[0]) as PackedScene).instantiate()
	var meshes := []
	for mesh: MeshInstance3D in instance.find_children("*", "MeshInstance3D", true, false):
		var slots := []
		for surface in mesh.mesh.get_surface_count():
			var material := mesh.mesh.surface_get_material(surface)
			slots.append(material.resource_path.get_file().get_basename() if material != null else "")
		meshes.append({
			"name": String(mesh.name), "slots": slots, "has_uv2": _has_uv2(mesh.mesh),
			"casts_shadow": mesh.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF,
			"baked": mesh.gi_mode == GeometryInstance3D.GI_MODE_STATIC,
		})
	instance.free()
	print("BUILD SPLIT " + JSON.stringify(meshes))
	quit()


func _has_uv2(mesh: Mesh) -> bool:
	return mesh.get_surface_count() > 0 and (mesh.surface_get_format(0) & Mesh.ARRAY_FORMAT_TEX_UV2) != 0
