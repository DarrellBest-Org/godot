## Test helper: how a kit piece is split for the light bake by kit_post_import.gd.
##     godot --headless --path <project> --script baked_triangles.gd -- res://<piece>.glb
## Prints "SPLIT <json>": triangles by gi_mode ("static" is baked, "dynamic" is lit by probes, "disabled" is glass),
## the material files each holds, how many triangles are marked as inside a crack (crack_shade.gd), and how many are
## marked in part.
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
		result[mode] = {"triangles": 0, "materials": [], "in_cracks": 0, "part_marked": 0}
	for node: MeshInstance3D in piece.find_children("*", "MeshInstance3D", true, false):
		var entry: Dictionary = result[MODES[node.gi_mode]]
		for surface in node.mesh.get_surface_count():
			var arrays := node.mesh.surface_get_arrays(surface)
			entry["triangles"] += arrays[Mesh.ARRAY_INDEX].size() / 3
			_count_marks(arrays, entry)
			entry["materials"].append(node.mesh.surface_get_material(surface).resource_path.get_file().get_basename())
	print("SPLIT " + JSON.stringify(result))
	piece.free()
	quit()


func _count_marks(arrays: Array, entry: Dictionary) -> void:
	if arrays[Mesh.ARRAY_COLOR] == null:
		return
	var colors: PackedColorArray = arrays[Mesh.ARRAY_COLOR]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	for first in range(0, indices.size(), 3):
		var black := 0
		for place in range(first, first + 3):
			black += int(colors[indices[place]] == Color.BLACK)
		entry["in_cracks"] += int(black == 3)
		entry["part_marked"] += int(black == 1 or black == 2)
