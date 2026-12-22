class_name AaaPcgDensityFilter
extends "res://addons/aaa_pcg/pcg_node.gd"
## Keeps a deterministic fraction `density` (0..1) of incoming points by hashing `(graph_seed, node_name, id)`.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")

@export var input: StringName = &""
## Probability each point survives (0 = drop all, 1 = keep all).
@export_range(0.0, 1.0) var density := 0.5


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func evaluate(region: Rect2, ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var pts: PcgPoints = eval_input.call(input, region)
	if density >= 1.0:
		return pts
	if density <= 0.0:
		return PcgPoints.new()
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var keep := PackedInt32Array()
	for i in pts.size():
		if PcgHash.draw(seed_node, pts.ids[i], 0) < density:
			keep.append(i)
	return pts.subset(keep)
