@tool
extends Node3D
## A sequence of shots: its camera path children (camera_path.gd), in order. Each shot plays on its own camera
## and the next one starts on the frame after the last ends: a hard cut. The harness plays a sequence wherever it
## plays a path (`aaa playtest --camera-path NAME`; with `--record` that is the trailer).
##
## Takes: a camera path child with the metadata `take_of` (a shot's name) is another version of that shot and
## does not play in its own right. A shot's metadata `take` names the version that plays in its place; without it
## (or "") the shot itself plays. `--aaa-set=PATH/TO/SHOT:metadata/take=NAME` picks one for a run.


func _enter_tree() -> void:
	add_to_group(&"aaa_camera_path")


func shots() -> Array[Node3D]:
	var found: Array[Node3D] = []
	for child in get_children():
		if child.has_method(&"pose_camera") and not child.has_meta(&"take_of"):
			var chosen := _take(child)
			found.append(chosen if chosen != null else child)
	return found


## The takes of shot `shot_name`: the names of the camera path children whose `take_of` is that shot.
func takes(shot_name: String) -> PackedStringArray:
	var found := PackedStringArray()
	for child in get_children():
		if child.has_method(&"pose_camera") and str(child.get_meta(&"take_of", "")) == shot_name:
			found.append(child.name)
	return found


## The path that plays for `shot`: itself, or the take its `take` metadata names (null when there is no such take).
func _take(shot: Node) -> Node3D:
	var wanted := str(shot.get_meta(&"take", ""))  # str: a run may set it to a number (a take named 2)
	if wanted.is_empty():
		return shot
	return get_node(NodePath(wanted)) as Node3D if wanted in takes(shot.name) else null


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
	for child in get_children():
		if child.has_method(&"pose_camera") and child.has_meta(&"take_of"):
			var of := get_node_or_null(NodePath(str(child.get_meta(&"take_of"))))
			# A shot of this sequence: a path elsewhere in the scene would leave the take belonging to nothing.
			if of == null or of.get_parent() != self or not of.has_method(&"pose_camera") or of.has_meta(&"take_of"):
				return "take %s: there is no shot %s" % [child.name, child.get_meta(&"take_of")]
		elif child.has_method(&"pose_camera") and _take(child) == null:
			return "shot %s: no take %s (its takes: %s)" % [child.name, child.get_meta(&"take"),
					", ".join(takes(child.name)) if not takes(child.name).is_empty() else "none"]
	for shot in shots():
		var cannot: String = shot.call(&"problem")
		if not cannot.is_empty() and shot.has_meta(&"take_of"):
			return "shot %s (take %s): %s" % [shot.get_meta(&"take_of"), shot.name, cannot]
		if not cannot.is_empty():
			return "shot %s: %s" % [shot.name, cannot]
	return ""
