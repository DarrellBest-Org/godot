class_name AaaPcgTransform
extends "res://addons/aaa_pcg/pcg_node.gd"
## Transforms incoming points deterministically per `(graph_seed, node_name, point_id)`: optional alignment to the
## ground normal, random yaw addition (degrees), uniform scale multiplier, and world or local offset (metres).
## Requests upstream points over `region.grow(horizontal_margin)` and clips back to `region`, so points shifted
## across a cell border land in the exact same cell as whole-region evaluation.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")

@export var input: StringName = &""
## When true, tilts each point's +Y axis toward its ground normal by `align_strength`.
@export var align_to_normal := false
## Blend factor from world +Y (0) to ground normal (1) when `align_to_normal` is true.
@export_range(0.0, 1.0) var align_strength := 1.0
## Random yaw range added around up, degrees (`[min_deg, max_deg]`).
@export var yaw_range := Vector2(0.0, 0.0)
## Uniform random scale multiplier range (`[min_scale, max_scale]`).
@export var scale_range := Vector2(1.0, 1.0)
## Position offset in metres (world space by default, or point-local when `local_offset` is true).
@export var offset := Vector3.ZERO
## When true, rotates `offset` by each point's oriented basis before adding it to position.
@export var local_offset := false


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func max_point_radius(upstream_max: float) -> float:
	return upstream_max * maxf(absf(scale_range.x), absf(scale_range.y))


func evaluate(region: Rect2, ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var margin := offset.length() if local_offset else Vector2(offset.x, offset.z).length()
	var src: PcgPoints = eval_input.call(input, region.grow(margin + PcgPoints.coord_eps(region)) if margin > 0.0 else region)
	if src.is_empty():
		return src
	var pts := src.duplicate_batch()
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var yaw_min := deg_to_rad(yaw_range.x)
	var yaw_span := deg_to_rad(yaw_range.y - yaw_range.x)
	var s_min := scale_range.x
	var s_span := scale_range.y - scale_range.x
	var vary_yaw := not is_zero_approx(yaw_min) or not is_zero_approx(yaw_span)
	var vary_scale := not is_equal_approx(s_min, 1.0) or not is_zero_approx(s_span)
	var has_offset := offset != Vector3.ZERO
	var keep := PackedInt32Array()
	for i in pts.size():
		var id := pts.ids[i]
		if align_to_normal:
			pts.aligns[i] = clampf(align_strength, 0.0, 1.0)
		if vary_yaw:
			pts.yaws[i] += yaw_min + PcgHash.draw(seed_node, id, 0) * yaw_span
		if vary_scale:
			pts.scales[i] *= s_min + PcgHash.draw(seed_node, id, 1) * s_span
		if has_offset:
			if local_offset:
				var xf := pts.transform_of(i)
				pts.positions[i] += xf.basis.orthonormalized() * offset
			else:
				pts.positions[i] += offset
		if margin > 0.0:
			var p := pts.positions[i]
			if region.has_point(Vector2(p.x, p.z)):
				keep.append(i)
	return pts.subset(keep) if margin > 0.0 else pts
