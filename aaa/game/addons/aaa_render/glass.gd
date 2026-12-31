class_name AaaGlass
extends RefCounted
## Turns the screen reads of glass_surface.gdshader panes on or off. Reading the screen costs a copy of the frame with
## its mip chain whenever any such pane is visible, plus the blur's taps per pixel; off, a pane is plain sorted alpha
## with the same dirt, reflection and opacity. Material parameters are shared by both shaders and stay as they are.
##
##     AaaGlass.set_screen_reads(get_tree().current_scene, false)

const FULL: Shader = preload("res://addons/aaa_render/shaders/glass_surface.gdshader")
const PLAIN: Shader = preload("res://addons/aaa_render/shaders/glass_surface_plain.gdshader")


## Switches every glass material used at or below `node` and returns how many it changed. Materials are shared
## resources: every other user of one changes with it.
static func set_screen_reads(node: Node, enabled: bool) -> int:
	var changed := 0
	for material: ShaderMaterial in _materials(node):
		var wanted := FULL if enabled else PLAIN
		if (material.shader == FULL or material.shader == PLAIN) and material.shader != wanted:
			material.shader = wanted
			changed += 1
	return changed


## The mesh instances at or below `node` that show one of the two glass shaders.
static func panes(node: Node) -> Array[MeshInstance3D]:
	var found: Array[MeshInstance3D] = []
	var nodes: Array[Node] = [node]
	nodes.append_array(node.find_children("*", "MeshInstance3D", true, false))
	for each: Node in nodes:
		var instance := each as MeshInstance3D
		if instance == null or instance.mesh == null:
			continue
		for i in instance.mesh.get_surface_count():
			var material := instance.get_active_material(i) as ShaderMaterial
			if material != null and (material.shader == FULL or material.shader == PLAIN):
				found.append(instance)
				break
	return found


static func _materials(node: Node) -> Array[ShaderMaterial]:
	var found: Array[ShaderMaterial] = []
	var nodes: Array[Node] = [node]
	nodes.append_array(node.find_children("*", "GeometryInstance3D", true, false))
	for each: Node in nodes:
		var candidates: Array[Material] = []
		if each is GeometryInstance3D:
			candidates.append((each as GeometryInstance3D).material_override)
			candidates.append((each as GeometryInstance3D).material_overlay)
		if each is MeshInstance3D and (each as MeshInstance3D).mesh != null:
			for i in (each as MeshInstance3D).mesh.get_surface_count():
				candidates.append((each as MeshInstance3D).get_active_material(i))
		elif each is MultiMeshInstance3D and (each as MultiMeshInstance3D).multimesh != null:
			var mesh := (each as MultiMeshInstance3D).multimesh.mesh
			for i in mesh.get_surface_count() if mesh != null else 0:
				candidates.append(mesh.surface_get_material(i))
		for material: Material in candidates:
			if material is ShaderMaterial and material not in found:
				found.append(material)
	return found
