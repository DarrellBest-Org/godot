@tool
extends EditorScenePostImport
## Assigns project materials to an imported kit module by material slot name.
##
## A surface whose glTF material is called `tile_wall` gets `<material_dir>/tile_wall.tres`, where
## `material_dir` is the project setting `aaa/assets/material_dir`. Slots with no matching file keep the
## imported material and are reported, so a typo in Blender shows up at import instead of in a screenshot.
##
## Surfaces named `glass` are taken out of baked lighting and shadow casting. Those are per node in Godot, so a
## mesh that mixes glass with solid surfaces (a window, a roof with a skylight) is split: the glass surfaces
## move to a child "<name>_glass" node and the solid ones keep casting shadows and taking the lightmap.
## Turning the whole node off instead let sunlight straight through the pool's timber roof.

const MATERIAL_DIR_SETTING := "aaa/assets/material_dir"
const NO_GI_SLOTS: PackedStringArray = ["glass"]


func _post_import(scene: Node) -> Object:
	var material_dir: String = ProjectSettings.get_setting(MATERIAL_DIR_SETTING, "res://materials")
	var missing: PackedStringArray = []
	_assign(scene, scene, material_dir, missing)
	if not missing.is_empty():
		push_warning("aaa_assets: %s has slots with no material in %s: %s" % [
			get_source_file(), material_dir, ", ".join(missing)])
	return scene


func _assign(node: Node, root: Node, material_dir: String, missing: PackedStringArray) -> void:
	# Children first: a glass node added below is not walked again.
	for child in node.get_children():
		_assign(child, root, material_dir, missing)
	var instance := node as MeshInstance3D
	if instance == null or instance.mesh == null:
		return
	var see_through: Array[int] = []
	for surface in instance.mesh.get_surface_count():
		var imported := instance.mesh.surface_get_material(surface)
		var slot := imported.resource_name if imported != null else ""
		if NO_GI_SLOTS.has(slot):
			see_through.append(surface)
		var path := "%s/%s.tres" % [material_dir, slot]
		if slot.is_empty() or not ResourceLoader.exists(path):
			if not missing.has(slot):
				missing.append(slot)
			continue
		instance.mesh.surface_set_material(surface, load(path))
	if see_through.is_empty():
		return
	if see_through.size() == instance.mesh.get_surface_count():
		_no_baked_light(instance)
		return
	var solid: Array[int] = []
	for surface in instance.mesh.get_surface_count():
		if not see_through.has(surface):
			solid.append(surface)
	var glass := MeshInstance3D.new()
	glass.name = "%s_glass" % instance.name
	glass.mesh = _subset(instance.mesh, see_through)
	_no_baked_light(glass)
	instance.mesh = _subset(instance.mesh, solid)
	instance.add_child(glass)
	glass.owner = root


## A new mesh with only the given surfaces (arrays, lightmap UV2, materials and names kept).
static func _subset(mesh: Mesh, surfaces: Array[int]) -> ArrayMesh:
	var out := ArrayMesh.new()
	out.resource_name = mesh.resource_name
	for surface in surfaces:
		out.add_surface_from_arrays(mesh.surface_get_primitive_type(surface), mesh.surface_get_arrays(surface))
		var index := out.get_surface_count() - 1
		out.surface_set_material(index, mesh.surface_get_material(surface))
		if mesh is ArrayMesh:
			out.surface_set_name(index, (mesh as ArrayMesh).surface_get_name(surface))
	if mesh is ArrayMesh:
		out.lightmap_size_hint = (mesh as ArrayMesh).lightmap_size_hint
	return out


static func _no_baked_light(instance: GeometryInstance3D) -> void:
	instance.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
