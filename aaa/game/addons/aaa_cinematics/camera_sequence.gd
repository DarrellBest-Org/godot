@tool
extends Node3D
## A sequence of shots: its camera path children (camera_path.gd), in order. Each shot plays on its own camera
## and the next one starts on the frame after the last ends: a hard cut. The harness plays a sequence wherever it
## plays a path (`aaa playtest --camera-path NAME`; with `--record` that is the trailer).


func _enter_tree() -> void:
	add_to_group(&"aaa_camera_path")


func shots() -> Array[Node3D]:
	var found: Array[Node3D] = []
	for child in get_children():
		if child.has_method(&"pose_camera"):
			found.append(child)
	return found


func duration() -> float:
	var total := 0.0
	for shot in shots():
		total += shot.call(&"duration")
	return total


## Why the sequence cannot play, or "" when it can.
func problem() -> String:
	if shots().is_empty():
		return "a sequence needs at least 1 camera path child"
	for child in get_children():
		if child.has_method(&"shots"):
			return "%s is a sequence: a sequence's children must be camera paths" % child.name
	for shot in shots():
		var cannot: String = shot.call(&"problem")
		if not cannot.is_empty():
			return "shot %s: %s" % [shot.name, cannot]
	return ""
