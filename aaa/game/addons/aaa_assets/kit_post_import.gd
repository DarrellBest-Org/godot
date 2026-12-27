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
##
## Slots listed in the project setting `aaa/assets/probe_lit_slots` (carved stone, glazing bars, railings) move to a
## child "<name>_detail" node in the same way: it casts shadows but is lit by the bake's probes. Fine detail holds most
## of an ornate piece's triangles, and a lightmap bake slows with every one of them without showing it.
##
## Slots listed in the project setting `aaa/assets/crack_slots` (boards laid side by side) get the faces in their cracks
## marked when the piece is split, so they are not lit like open surfaces (see crack_shade.gd). Only those: on a railing or
## a clock a narrow face close to another one is often in plain view.

const CrackShade := preload("res://addons/aaa_assets/crack_shade.gd")
const MATERIAL_DIR_SETTING := "aaa/assets/material_dir"
const PROBE_LIT_SETTING := "aaa/assets/probe_lit_slots"
const CRACK_SETTING := "aaa/assets/crack_slots"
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
	var probe_lit: PackedStringArray = ProjectSettings.get_setting(PROBE_LIT_SETTING, PackedStringArray())
	var see_through: Array[int] = []
	var detail: Array[int] = []
	var solid: Array[int] = []
	for surface in instance.mesh.get_surface_count():
		var imported := instance.mesh.surface_get_material(surface)
		var slot := imported.resource_name if imported != null else ""
		if NO_GI_SLOTS.has(slot):
			see_through.append(surface)
		elif probe_lit.has(slot):
			detail.append(surface)
		else:
			solid.append(surface)
		var path := "%s/%s.tres" % [material_dir, slot]
		if slot.is_empty() or not ResourceLoader.exists(path):
			if not missing.has(slot):
				missing.append(slot)
			continue
		instance.mesh.surface_set_material(surface, load(path))
	if see_through.size() == instance.mesh.get_surface_count():
		_no_baked_light(instance)
		return
	if solid.is_empty():  # a piece that is all detail (a railing) keeps its one node
		solid = detail
		detail = []
		instance.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	if see_through.is_empty() and detail.is_empty():
		return
	var whole := instance.mesh
	instance.mesh = _subset(whole, solid)
	if not detail.is_empty():
		_split_off(instance, "detail", _subset(whole, detail), root).gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
	if not see_through.is_empty():
		_no_baked_light(_split_off(instance, "glass", _subset(whole, see_through), root))


static func _split_off(instance: MeshInstance3D, part: String, mesh: Mesh, root: Node) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.name = "%s_%s" % [instance.name, part]
	node.mesh = mesh
	instance.add_child(node)
	node.owner = root
	return node


## A new mesh with only the given surfaces (arrays, lightmap UV2, materials and names kept).
static func _subset(mesh: Mesh, surfaces: Array[int]) -> ArrayMesh:
	var out := ArrayMesh.new()
	out.resource_name = mesh.resource_name
	var crack_slots: PackedStringArray = ProjectSettings.get_setting(CRACK_SETTING, PackedStringArray())
	for surface in surfaces:
		var material := mesh.surface_get_material(surface)
		var arrays := mesh.surface_get_arrays(surface)
		if material != null and crack_slots.has(material.resource_path.get_file().get_basename()):
			arrays = CrackShade.marked(arrays, mesh.generate_triangle_mesh())
		out.add_surface_from_arrays(mesh.surface_get_primitive_type(surface), arrays)
		var index := out.get_surface_count() - 1
		out.surface_set_material(index, material)
		if mesh is ArrayMesh:
			out.surface_set_name(index, (mesh as ArrayMesh).surface_get_name(surface))
	if mesh is ArrayMesh:
		out.lightmap_size_hint = (mesh as ArrayMesh).lightmap_size_hint
	return out


static func _no_baked_light(instance: GeometryInstance3D) -> void:
	instance.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	instance.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
