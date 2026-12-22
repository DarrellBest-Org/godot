class_name AaaPcgGridSource
extends "res://addons/aaa_pcg/pcg_node.gd"
## Places one point per world-aligned grid cell of size `spacing` metres, shifted within its cell by `jitter`
## (0 = exact cell centres, 1 = anywhere inside the cell). Cell indices `(gx, gz)` anchor each point's stable id,
## so evaluating a region cell by cell yields the exact same points as evaluating it whole.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")

## Grid cell width in metres (must be > 0).
@export var spacing := 4.0
## Fraction of the cell width each point may jitter from the cell centre (0..1).
@export_range(0.0, 1.0) var jitter := 0.5
## Priority passed downstream to self-pruning (higher wins).
@export var priority := 0.0
## Optional initial footprint radius in metres (0 = use the pruner's default radius).
@export var radius := 0.0


func validate_params() -> Array[String]:
	if spacing <= 0.0:
		return ["Node '%s': spacing must be > 0 m (got %s)." % [node_name, spacing]]
	return []


func max_point_radius(_upstream_max: float) -> float:
	return maxf(radius, 0.0)


func evaluate(region: Rect2, ctx: Dictionary, _eval_input: Callable) -> PcgPoints:
	var out := PcgPoints.new()
	if region.size.x <= 0.0 or region.size.y <= 0.0:
		return out
	var ground: PcgGround = ctx["ground"]
	var node_hash := PcgHash.hash_name(node_name)
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var gx0 := floori(region.position.x / spacing) - 1
	var gx1 := ceili(region.end.x / spacing)
	var gz0 := floori(region.position.y / spacing) - 1
	var gz1 := ceili(region.end.y / spacing)
	var cap := maxi((gx1 - gx0 + 1) * (gz1 - gz0 + 1), 0)
	out.reserve(cap)
	var j := clampf(jitter, 0.0, 1.0)
	var flat := ground._kind == PcgGround.Kind.FLAT
	var flat_y := ground._height
	var flat_n := ground._normal
	var count := 0
	for gz in range(gz0, gz1 + 1):
		for gx in range(gx0, gx1 + 1):
			var id := PcgHash.point_id(node_hash, gx, gz, 0)
			var ux := PcgHash.draw(seed_node, id, 0)
			var uz := PcgHash.draw(seed_node, id, 1)
			var p2 := Vector2((float(gx) + 0.5 + (ux - 0.5) * j) * spacing, (float(gz) + 0.5 + (uz - 0.5) * j) * spacing)
			if not region.has_point(p2):
				continue
			var y := flat_y
			var n := flat_n
			if not flat:
				var g := ground.sample_vec4(p2.x, p2.y)
				if is_nan(g.w):
					continue
				y = g.w
				n = Vector3(g.x, g.y, g.z)
			out.set_point(count, id, Vector3(p2.x, y, p2.y), n, 0.0, 0.0, Vector3.ONE, priority, radius)
			count += 1
	out.reserve(count)
	return out
