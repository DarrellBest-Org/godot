class_name AaaPcgHeightFilter
extends "res://addons/aaa_pcg/pcg_node.gd"
## Keeps points whose world Y elevation lies in `[min_height, max_height]` metres.

@export var input: StringName = &""
## Lowest accepted Y height, metres.
@export var min_height := -INF
## Highest accepted Y height, metres.
@export var max_height := INF


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func validate_params() -> Array[String]:
	if max_height < min_height:
		return ["Node '%s': max_height (%s) < min_height (%s)." % [node_name, max_height, min_height]]
	return []


func evaluate(region: Rect2, _ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var pts: PcgPoints = eval_input.call(input, region)
	var keep := PackedInt32Array()
	for i in pts.size():
		var y := pts.positions[i].y
		if y >= min_height and y <= max_height:
			keep.append(i)
	return pts.subset(keep)
