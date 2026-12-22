@tool
class_name AaaWearVolume
extends Node3D
## Geometry-driven wear for every surface inside a box: grime settles in crevices, outside edges chip, water runs
## down from openings and leaks, rust bleeds below metal. The box's shape is baked by `aaa wear <scene>` (the
## platform's wear.py) into a small 3D texture; this node hands that texture to the materials that read it.
##
## Receivers: every ShaderMaterial under this node's parent whose shader includes
## `res://addons/aaa_render/shaders/wear.gdshaderinc` (it declares `wear_volume`). Materials are shared resources,
## so one volume per scene: a second volume naming the same material replaces the first's values.
##
## The box is centred on this node (no rotation or scale), `size` meters. The bake reads `size` and `voxel_size`
## from here (the first node in the "aaa_wear_volume" group); re-run `aaa wear` after changing either.

## Size of the box (meters), centred on this node.
@export var size := Vector3(24.0, 9.0, 12.0)
## Voxel edge of the bake (meters). 0.1 resolves wall-floor junctions and sills; smaller costs memory fast.
@export_range(0.03, 1.0, 0.01, "suffix:m") var voxel_size := 0.1
## The baked volume (the `.png` that `aaa wear` writes next to the scene, imported as a Texture3D).
@export var volume: Texture3D
## Overall strength handed to the receivers (0 turns geometry-driven wear off).
@export_range(0.0, 2.0, 0.01) var strength := 1.0:
	set(value):
		strength = value
		if is_inside_tree():
			apply()

var receivers: Array[ShaderMaterial] = []


func _ready() -> void:
	add_to_group(&"aaa_wear_volume")
	add_to_group(&"aaa_state")
	apply.call_deferred()  # after siblings that build their meshes in _ready


## Finds the receivers under the parent and sets the volume's uniforms on each. Returns how many it set.
func apply() -> int:
	receivers.clear()
	var scope := get_parent() if get_parent() != null else self
	var seen := {}
	for node in scope.find_children("*", "GeometryInstance3D", true, false):
		for material in _materials_of(node as GeometryInstance3D):
			if material is ShaderMaterial and not seen.has(material) and _reads_wear(material as ShaderMaterial):
				seen[material] = true
				receivers.append(material as ShaderMaterial)
	var origin := global_position - size * 0.5
	# The bake rounds the box up to whole voxels; the texture covers that grid (X columns, Z rows, Y slices).
	var extent := size
	if volume != null:
		extent = Vector3(volume.get_width(), volume.get_depth(), volume.get_height()) * voxel_size
	for material in receivers:
		material.set_shader_parameter(&"wear_volume", volume)
		material.set_shader_parameter(&"wear_origin", origin)
		material.set_shader_parameter(&"wear_extent", extent)
		material.set_shader_parameter(&"wear_voxel", voxel_size)
		material.set_shader_parameter(&"wear_strength", strength if volume != null else 0.0)
	return receivers.size()


func aaa_get_state() -> Dictionary:
	return {"wear": {String(name): {
		"receivers": receivers.size(), "has_volume": volume != null, "strength": strength,
		"size": [size.x, size.y, size.z], "voxel": voxel_size,
	}}}


static func _reads_wear(material: ShaderMaterial) -> bool:
	if material.shader == null:
		return false
	for uniform in material.shader.get_shader_uniform_list(true):
		if uniform["name"] == "wear_volume":
			return true
	return false


static func _materials_of(node: GeometryInstance3D) -> Array[Material]:
	var found: Array[Material] = []
	if node.material_override != null:
		found.append(node.material_override)
	var mesh: Mesh = null
	if node is MeshInstance3D:
		mesh = (node as MeshInstance3D).mesh
		for surface in (node as MeshInstance3D).get_surface_override_material_count():
			var override := (node as MeshInstance3D).get_surface_override_material(surface)
			if override != null:
				found.append(override)
	elif node is MultiMeshInstance3D and (node as MultiMeshInstance3D).multimesh != null:
		mesh = (node as MultiMeshInstance3D).multimesh.mesh
	if mesh != null:
		for surface in mesh.get_surface_count():
			if mesh.surface_get_material(surface) != null:
				found.append(mesh.surface_get_material(surface))
	return found
