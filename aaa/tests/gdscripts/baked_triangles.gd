## Test helper: how a kit piece is split for the light bake by kit_post_import.gd.
##     godot --headless --path <project> --script baked_triangles.gd -- res://<piece>.glb
## Prints "SPLIT <json>": triangles by gi_mode ("static" is baked, "dynamic" is lit by probes, "disabled" is glass)
## the material files each holds, and how many vertices are marked as inside a crack (crack_shade.gd).
extends SceneTree

const MODES := {
	GeometryInstance3D.GI_MODE_STATIC: "static",
	GeometryInstance3D.GI_MODE_DYNAMIC: "dynamic",
	GeometryInstance3D.GI_MODE_DISABLED: "disabled",
}


func _initialize() -> void:
	var piece := (load(OS.get_cmdline_user_args()[0]) as PackedScene).instantiate()
	var result := {}
	for mode: String in MODES.values():
		result[mode] = {"triangles": 0, "materials": [], "in_cracks": 0}
	for node: MeshInstance3D in piece.find_children("*", "MeshInstance3D", true, false):
		var entry: Dictionary = result[MODES[node.gi_mode]]
		for surface in node.mesh.get_surface_count():
			var arrays := node.mesh.surface_get_arrays(surface)
			entry["triangles"] += arrays[Mesh.ARRAY_INDEX].size() / 3
			if arrays[Mesh.ARRAY_COLOR] != null:
				entry["in_cracks"] += (arrays[Mesh.ARRAY_COLOR] as PackedColorArray).count(Color.BLACK)
			entry["materials"].append(node.mesh.surface_get_material(surface).resource_path.get_file().get_basename())
	print("SPLIT " + JSON.stringify(result))
	piece.free()
	quit()
