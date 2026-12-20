@tool
extends EditorScenePostImport
## Assigns project materials to an imported kit module by material slot name.
##
## A surface whose glTF material is called `tile_wall` gets `<material_dir>/tile_wall.tres`, where
## `material_dir` is the project setting `aaa/assets/material_dir`. Slots with no matching file keep the
## imported material and are reported, so a typo in Blender shows up at import instead of in a screenshot.
## Surfaces named `glass` are taken out of baked lighting and shadow casting.

const MATERIAL_DIR_SETTING := "aaa/assets/material_dir"
const NO_GI_SLOTS: PackedStringArray = ["glass"]


func _post_import(scene: Node) -> Object:
	var material_dir: String = ProjectSettings.get_setting(MATERIAL_DIR_SETTING, "res://materials")
	var missing: PackedStringArray = []
	_assign(scene, material_dir, missing)
	if not missing.is_empty():
		push_warning("aaa_assets: %s has slots with no material in %s: %s" % [
			get_source_file(), material_dir, ", ".join(missing)])
	return scene


func _assign(node: Node, material_dir: String, missing: PackedStringArray) -> void:
	var instance := node as MeshInstance3D
	if instance != null and instance.mesh != null:
		for surface in instance.mesh.get_surface_count():
			var imported := instance.mesh.surface_get_material(surface)
			var slot := imported.resource_name if imported != null else ""
			var path := "%s/%s.tres" % [material_dir, slot]
			if slot.is_empty() or not ResourceLoader.exists(path):
				if not missing.has(slot):
					missing.append(slot)
				continue
			instance.mesh.surface_set_material(surface, load(path))
			if NO_GI_SLOTS.has(slot):
				instance.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
				instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	for child in node.get_children():
		_assign(child, material_dir, missing)
