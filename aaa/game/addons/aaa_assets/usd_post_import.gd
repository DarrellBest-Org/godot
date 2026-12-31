@tool
extends EditorScenePostImport
## What Godot 4.7.2 leaves undone in a model `aaa usd-import` wrote: a surface with vertex colours has to show them.
##
## The glTF importer sets the flag for that only from a mesh's second surface on (it looks at the surface before; fixed
## on master since), so a one-material mesh comes in white. The USD importer writes colours only for materials that
## read them, which makes "has colours" and "shows colours" the same thing here. It is not so for any other glTF.


func _post_import(scene: Node) -> Object:
	for instance: MeshInstance3D in scene.find_children("*", "MeshInstance3D", true, false):
		var mesh := instance.mesh as ArrayMesh
		if mesh == null:
			continue
		for surface in mesh.get_surface_count():
			var material := mesh.surface_get_material(surface) as BaseMaterial3D
			if material != null and mesh.surface_get_format(surface) & Mesh.ARRAY_FORMAT_COLOR:
				material.vertex_color_use_as_albedo = true
	return scene
