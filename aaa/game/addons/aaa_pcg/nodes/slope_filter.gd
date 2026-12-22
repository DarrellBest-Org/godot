class_name AaaPcgSlopeFilter
extends "res://addons/aaa_pcg/pcg_node.gd"
## Keeps points whose ground slope (angle between ground normal and +Y) lies in `[min_degrees, max_degrees]`.

@export var input: StringName = &""
## Least slope angle from horizontal, degrees (0 = flat).
@export_range(0.0, 90.0) var min_degrees := 0.0
## Greatest slope angle from horizontal, degrees.
@export_range(0.0, 90.0) var max_degrees := 30.0


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func validate_params() -> Array[String]:
	if max_degrees < min_degrees:
		return ["Node '%s': max_degrees (%s) < min_degrees (%s)." % [node_name, max_degrees, min_degrees]]
	return []


func evaluate(region: Rect2, _ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var pts: PcgPoints = eval_input.call(input, region)
	var keep := PackedInt32Array()
	for i in pts.size():
		var deg := rad_to_deg(acos(clampf(pts.normals[i].normalized().y, -1.0, 1.0)))
		if deg >= min_degrees and deg <= max_degrees:
			keep.append(i)
	return pts.subset(keep)
