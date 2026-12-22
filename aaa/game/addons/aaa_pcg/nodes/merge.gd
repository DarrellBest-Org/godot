class_name AaaPcgMerge
extends "res://addons/aaa_pcg/pcg_node.gd"
## Combines two or more point streams into one, preserving each point's stable id, priority and footprint radius.
## If a diamond DAG merges branches from the same source node, duplicate ids are deterministically disambiguated.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")

## Names of point-producing nodes to concatenate.
@export var inputs: Array[StringName] = []


func input_specs() -> Dictionary:
	var specs := {}
	for i in inputs.size():
		specs["inputs[%d]" % i] = [inputs[i], &"points"]
	return specs


func validate_params() -> Array[String]:
	if inputs.is_empty():
		return ["Node '%s': merge requires at least one input." % node_name]
	return []


func evaluate(region: Rect2, ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var out := PcgPoints.new()
	var overlaps: Dictionary = ctx["overlap_merges"]
	var dedup := overlaps.has(node_name)
	var seen := {}
	var merge_hash := PcgHash.hash_name(node_name) if dedup else 0
	for idx in inputs.size():
		var part: PcgPoints = eval_input.call(inputs[idx], region)
		if part.is_empty():
			continue
		if not dedup:
			out.append_all(part)
		else:
			var copy := part.duplicate_batch()
			for i in copy.size():
				var id := copy.ids[i]
				if seen.has(id):
					id = PcgHash.point_id(merge_hash, id, idx, 1)
					copy.ids[i] = id
				seen[id] = true
			out.append_all(copy)
	return out
