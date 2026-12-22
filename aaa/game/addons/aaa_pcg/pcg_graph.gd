class_name AaaPcgGraph
extends Resource
## Rule-based procedural placement graph: a Resource holding typed `AaaPcgNode` Resources wired by `node_name`.
## Validates cycles, missing inputs, wrong types and invalid parameters with clear errors naming the node.
## Evaluates demand-driven over any XZ `Rect2` with automatic cross-border halos so tiling a world cell by cell
## reproduces evaluating the whole region bit-for-bit.

const PcgNode := preload("res://addons/aaa_pcg/pcg_node.gd")
const PcgPoints := preload("res://addons/aaa_pcg/pcg_points.gd")
const PcgGround := preload("res://addons/aaa_pcg/pcg_ground.gd")
const PcgEdits := preload("res://addons/aaa_pcg/pcg_edits.gd")

## Seed combined with each node's name and point id for every random draw.
@export var graph_seed := 1
## Typed `AaaPcgNode` Resources wired by `node_name`.
@export var nodes: Array[Resource] = []


## Result of evaluating an `AaaPcgGraph`: validation status, per-output batches, canonical SHA-256 and spawning.
class Result:
	var ok := true
	var errors: Array[String] = []
	var error := ""
	## True when a spatial node (such as self-pruning) exhausted its exact halo budget and fell back to a bounded
	## local pass, so cell-boundary exactness is no longer guaranteed.
	var inexact := false
	## Names of nodes that fell back to an inexact boundary pass during this evaluation.
	var inexact_nodes: Array[StringName] = []
	## Maps output node_name (StringName) -> {"node", "ids", "choices", "transforms"}.
	var outputs := {}

	## Total placed points across all outputs (or across `names` when non-empty).
	func point_count(names: Array[StringName] = []) -> int:
		var total := 0
		var keys: Array = names if not names.is_empty() else outputs.keys()
		for k in keys:
			if outputs.has(k):
				total += (outputs[k]["ids"] as PackedInt64Array).size()
		return total

	## Canonical SHA-256 hex digest over sorted outputs and points sorted by 64-bit stable id (order-independent
	## across cell partitions; normalizes -0.0 to +0.0).
	func sha256(names: Array[StringName] = []) -> String:
		var selected: Array[String] = []
		var source_keys: Array = names if not names.is_empty() else outputs.keys()
		for k in source_keys:
			if outputs.has(k):
				selected.append(String(k))
		selected.sort()
		var digest := HashingContext.new()
		digest.start(HashingContext.HASH_SHA256)
		for key_str in selected:
			var batch: Dictionary = outputs[StringName(key_str)]
			var ids: PackedInt64Array = batch["ids"]
			var choices: PackedInt32Array = batch["choices"]
			var xforms: PackedFloat32Array = batch["transforms"]
			digest.update(key_str.to_utf8_buffer())
			digest.update(PackedInt64Array([ids.size()]).to_byte_array())
			var order := PcgPoints.canonical_order(ids)
			var n := order.size()
			var s_ids := PackedInt64Array()
			var s_choices := PackedInt32Array()
			var s_xforms := PackedFloat32Array()
			s_ids.resize(n)
			s_choices.resize(n)
			s_xforms.resize(n * 12)
			for k in n:
				var i := order[k]
				s_ids[k] = ids[i]
				s_choices[k] = choices[i]
				var s := i * 12
				var d := k * 12
				for m in 12:
					var v := xforms[s + m]
					s_xforms[d + m] = 0.0 if v == 0.0 else v
			digest.update(s_ids.to_byte_array())
			digest.update(s_choices.to_byte_array())
			digest.update(s_xforms.to_byte_array())
		return digest.finish().hex_encode()

	## Spawns every output batch under `parent` and returns the created nodes.
	func spawn(parent: Node) -> Array[Node]:
		var created: Array[Node] = []
		for k in outputs:
			var batch: Dictionary = outputs[k]
			var built: Array[Node] = batch["node"].call(&"spawn_batch", parent, batch)
			created.append_array(built)
		return created


## Cycle-free per-evaluation memoizing runner (avoids self-referential closures that leak RefCounted graphs).
class _Evaluator:
	var by_name: Dictionary
	var ctx: Dictionary
	var cache := {}

	func _init(p_by_name: Dictionary, p_ctx: Dictionary) -> void:
		by_name = p_by_name
		ctx = p_ctx

	func eval(label: StringName, req: Rect2) -> PcgPoints:
		var by_rect: Dictionary = cache.get(label, {})
		if by_rect.has(req):
			return by_rect[req]
		var pts: PcgPoints = (by_name[label] as PcgNode).evaluate(req, ctx, eval)
		by_rect[req] = pts
		cache[label] = by_rect
		return pts


## Validates node types, unique names, parameters, missing inputs, port types and cycles. Empty array = valid.
func validate() -> Array[String]:
	var errs: Array[String] = []
	var by_name := {}
	for i in nodes.size():
		var item := nodes[i]
		if item == null or not (item is PcgNode):
			var label := item.resource_name if (item != null and item.resource_name != "") else "#%d" % i
			errs.append("Node '%s': wrong type (expected AaaPcgNode, got %s)." % [label, item])
			continue
		var node := item as PcgNode
		if node.node_name == &"":
			errs.append("Node #%d: empty node_name." % i)
			continue
		if by_name.has(node.node_name):
			errs.append("Node '%s': duplicate node_name." % node.node_name)
			continue
		by_name[node.node_name] = node
	for label: StringName in by_name:
		var node: PcgNode = by_name[label]
		errs.append_array(node.validate_params())
		var specs := node.input_specs()
		for port: String in specs:
			var spec: Array = specs[port]
			var target: StringName = spec[0]
			var expected: StringName = spec[1]
			if target == &"" or not by_name.has(target):
				errs.append("Node '%s': missing input '%s' for port '%s'." % [label, target, port])
				continue
			var src_type: StringName = (by_name[target] as PcgNode).output_type()
			if src_type != expected:
				errs.append("Node '%s': wrong type on port '%s' from '%s' (got '%s', expected '%s')." % [
					label, port, target, src_type, expected
				])
	if errs.is_empty():
		errs.append_array(_find_cycles(by_name))
	return errs


## Evaluates every output node in the graph over the half-open XZ `region` and applies optional manual `edits`.
func evaluate(region: Rect2, ground: PcgGround = null, edits: PcgEdits = null) -> Result:
	return _eval_outputs(region, ground, edits, true)


func _eval_outputs(region: Rect2, ground: PcgGround, edits: PcgEdits, warn_inexact: bool) -> Result:
	var res := Result.new()
	var errs := validate()
	if not errs.is_empty():
		res.ok = false
		res.errors = errs
		res.error = errs[0]
		return res
	var ev := _make_evaluator(ground)
	for item in nodes:
		var node := item as PcgNode
		if node.output_type() == &"output":
			res.outputs[node.node_name] = node.call(&"evaluate_output", region, ev.ctx, ev.eval, edits)
	var inexact_list: Array[StringName] = ev.ctx["inexact_nodes"]
	if not inexact_list.is_empty():
		res.inexact = true
		res.inexact_nodes = inexact_list.duplicate()
		if warn_inexact:
			_warn_inexact(res.inexact_nodes)
	return res


## Evaluates a single point-producing node by name over `region` (useful for tests and inspection).
func evaluate_node(target: StringName, region: Rect2, ground: PcgGround = null) -> Dictionary:
	var errs := validate()
	if not errs.is_empty():
		return {"ok": false, "error": errs[0], "errors": errs, "inexact": false, "inexact_nodes": [], "points": PcgPoints.new()}
	var ev := _make_evaluator(ground)
	if not ev.by_name.has(target):
		var msg := "Node '%s': not found in graph." % target
		return {"ok": false, "error": msg, "errors": [msg], "inexact": false, "inexact_nodes": [], "points": PcgPoints.new()}
	var node: PcgNode = ev.by_name[target]
	if node.output_type() != &"points":
		var msg := "Node '%s': wrong type (expected 'points', got '%s')." % [target, node.output_type()]
		return {"ok": false, "error": msg, "errors": [msg], "inexact": false, "inexact_nodes": [], "points": PcgPoints.new()}
	var pts := ev.eval(target, region)
	var inexact_list: Array[StringName] = ev.ctx["inexact_nodes"]
	if not inexact_list.is_empty():
		_warn_inexact(inexact_list)
	return {"ok": true, "error": "", "errors": [], "inexact": not inexact_list.is_empty(),
		"inexact_nodes": inexact_list.duplicate(), "points": pts}


## Evaluates the graph independently over each cell in `cells` and combines their output batches into one Result.
func evaluate_cells(cells: Array[Rect2], ground: PcgGround = null, edits: PcgEdits = null) -> Result:
	var combined := Result.new()
	var errs := validate()
	if not errs.is_empty():
		combined.ok = false
		combined.errors = errs
		combined.error = errs[0]
		return combined
	for cell in cells:
		var part := _eval_outputs(cell, ground, edits, false)
		if not part.ok:
			return part
		if part.inexact:
			combined.inexact = true
			for n in part.inexact_nodes:
				if not combined.inexact_nodes.has(n):
					combined.inexact_nodes.append(n)
		for k in part.outputs:
			var pb: Dictionary = part.outputs[k]
			if not combined.outputs.has(k):
				combined.outputs[k] = {
					"node": pb["node"],
					"ids": (pb["ids"] as PackedInt64Array).duplicate(),
					"choices": (pb["choices"] as PackedInt32Array).duplicate(),
					"transforms": (pb["transforms"] as PackedFloat32Array).duplicate(),
				}
			else:
				var cb: Dictionary = combined.outputs[k]
				var c_ids: PackedInt64Array = cb["ids"]
				var c_choices: PackedInt32Array = cb["choices"]
				var c_xforms: PackedFloat32Array = cb["transforms"]
				c_ids.append_array(pb["ids"])
				c_choices.append_array(pb["choices"])
				c_xforms.append_array(pb["transforms"])
				cb["ids"] = c_ids
				cb["choices"] = c_choices
				cb["transforms"] = c_xforms
	if combined.inexact:
		_warn_inexact(combined.inexact_nodes)
	return combined


## Partitions `region` into contiguous float32 cells along interior metre offsets `x_offsets` and `z_offsets`,
## snapping each interior cut once to float32 so adjacent edges agree bit-for-bit even kilometres from the origin.
static func tile_region(region: Rect2, x_offsets: PackedFloat32Array, z_offsets: PackedFloat32Array) -> Array[Rect2]:
	var xs := _axis_edges(region.position.x, region.end.x, x_offsets)
	var zs := _axis_edges(region.position.y, region.end.y, z_offsets)
	var cells: Array[Rect2] = []
	for iz in zs.size() - 1:
		for ix in xs.size() - 1:
			var w := xs[ix + 1] - xs[ix]
			var h := zs[iz + 1] - zs[iz]
			if w > 0.0 and h > 0.0:
				cells.append(Rect2(xs[ix], zs[iz], w, h))
	return cells


static func _axis_edges(lo: float, hi: float, offsets: PackedFloat32Array) -> PackedFloat32Array:
	var raw := PackedFloat32Array([lo, hi])
	for off in offsets:
		var v := Vector2(lo + off, 0.0).x
		if v > lo and v < hi:
			raw.append(v)
	raw.sort()
	var out := PackedFloat32Array()
	for v in raw:
		if out.is_empty() or v > out[out.size() - 1]:
			out.append(v)
	return out


static func _warn_inexact(names: Array[StringName]) -> void:
	var labels := PackedStringArray()
	for n in names:
		labels.append(String(n))
	push_warning("AaaPcgGraph: self-pruning exceeded round budget on %s; cell-boundary exactness is not guaranteed."
		% ", ".join(labels))


func _make_evaluator(ground: PcgGround) -> _Evaluator:
	var by_name := {}
	var output_count := 0
	for item in nodes:
		var node := item as PcgNode
		by_name[node.node_name] = node
		if node.output_type() == &"output":
			output_count += 1
	var max_radii := {}
	var ancestors := {}
	var overlap_merges := {}
	for label: StringName in _topo_order(by_name):
		var node: PcgNode = by_name[label]
		var up_r := 0.0
		var anc := {}
		var specs := node.input_specs()
		for port in specs:
			var src: StringName = specs[port][0]
			if port != "other":
				up_r = maxf(up_r, float(max_radii.get(src, 0.0)))
			var src_anc: Dictionary = ancestors.get(src, {})
			if specs.size() > 1 and port.begins_with("inputs["):
				for a in src_anc:
					if anc.has(a):
						overlap_merges[label] = true
			for a in src_anc:
				anc[a] = true
		if specs.is_empty():
			anc[label] = true
		ancestors[label] = anc
		max_radii[label] = node.max_point_radius(up_r)
	return _Evaluator.new(by_name, {
		"seed": graph_seed,
		"ground": ground if ground != null else PcgGround.flat(),
		"max_radii": max_radii,
		"overlap_merges": overlap_merges,
		"inexact_nodes": [] as Array[StringName],
		"single_output": output_count == 1,
	})


static func _find_cycles(by_name: Dictionary) -> Array[String]:
	var color := {}  # 0 unvisited, 1 visiting, 2 done
	var stack: Array[StringName] = []
	var errs: Array[String] = []
	for start: StringName in by_name:
		if int(color.get(start, 0)) == 0:
			_dfs_cycle(start, by_name, color, stack, errs)
			if not errs.is_empty():
				break
	return errs


static func _dfs_cycle(u: StringName, by_name: Dictionary, color: Dictionary,
		stack: Array[StringName], errs: Array[String]) -> void:
	color[u] = 1
	stack.append(u)
	var specs := (by_name[u] as PcgNode).input_specs()
	for port in specs:
		var v: StringName = specs[port][0]
		var st := int(color.get(v, 0))
		if st == 1:
			var chain := PackedStringArray()
			for k in range(stack.find(v), stack.size()):
				chain.append(String(stack[k]))
			chain.append(String(v))
			errs.append("Cycle detected involving node '%s': %s." % [v, " -> ".join(chain)])
			return
		if st == 0:
			_dfs_cycle(v, by_name, color, stack, errs)
			if not errs.is_empty():
				return
	stack.pop_back()
	color[u] = 2


static func _topo_order(by_name: Dictionary) -> Array[StringName]:
	var visited := {}
	var order: Array[StringName] = []
	for label: StringName in by_name:
		_topo_visit(label, by_name, visited, order)
	return order


static func _topo_visit(u: StringName, by_name: Dictionary, visited: Dictionary, order: Array[StringName]) -> void:
	if visited.has(u):
		return
	visited[u] = true
	var specs := (by_name[u] as PcgNode).input_specs()
	for port in specs:
		_topo_visit(specs[port][0], by_name, visited, order)
	order.append(u)
