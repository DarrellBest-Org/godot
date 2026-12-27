@tool
extends Node3D
## Adds a ProbeGIVolume of this size at this node. The class exists only in the fork's engine (`aaa/4.7`): naming it in
## the scene made stock Godot fail the whole project's export, so it is made here and stock gets a warning instead.

const VOLUME := &"ProbeGIVolume"

@export var size := Vector3(10, 4, 10)
@export var probe_counts := Vector3i(8, 4, 8)


func _ready() -> void:
	if not ClassDB.class_exists(VOLUME):
		push_warning("pool_probe_gi: this engine has no ProbeGIVolume (build the fork's aaa/4.7); no probe GI")
		return
	var volume: Node3D = ClassDB.instantiate(VOLUME)
	volume.set("size", size)
	volume.set("probe_counts", probe_counts)
	# It reads the meshes under its own parent unless told otherwise, and that is this node, which has none.
	volume.set("scene_root", NodePath("../.."))
	add_child(volume)
