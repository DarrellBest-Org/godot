class_name AaaPcgEdits
extends Resource
## Manual placement overrides keyed by stable point id, applied after the PCG graph evaluates so edits survive
## regeneration and parameter tweaks. `removed` deletes procedural points; `moved` replaces a point's world
## `Transform3D` (working cell by cell: a point moved across a cell border is omitted from its old cell and
## emitted once in the cell holding its new origin); `added` appends extra placements. On multi-output graphs,
## pass `target` to `move_point` / `add_point` so cross-cell moves and additions belong to one output node.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgPoints := preload("res://addons/aaa_pcg/pcg_points.gd")

## Stable ids of procedural points to omit from outputs.
@export var removed := PackedInt64Array()
## Maps stable id (int) -> replacement Transform3D.
@export var moved := {}
## Optional map of moved stable id (int) -> output node_name (StringName). Required for cross-cell moves when
## a graph has multiple output nodes.
@export var moved_targets := {}
## Maps stable id (int) -> Transform3D for manually added placements.
@export var added := {}
## Optional map of added stable id (int) -> output node_name (StringName). Unlisted ids apply to every output.
@export var added_targets := {}


func remove_point(id: int) -> void:
	if not removed.has(id):
		removed.append(id)


func move_point(id: int, xform: Transform3D, target: StringName = &"") -> void:
	moved[id] = xform
	if target != &"":
		moved_targets[id] = target


func add_point(id: int, xform: Transform3D, target: StringName = &"") -> void:
	added[id] = xform
	if target != &"":
		added_targets[id] = target


## Finalizes an output's point stream: turns points into transforms, applies manual edits (routing moved points
## to the cell holding their new origin and filtering added points to `region`) and picks weighted asset indices.
static func finalize_output(pts: PcgPoints, cdf: PackedFloat32Array, seed_node: int,
		edits: AaaPcgEdits, output_name: StringName, region: Rect2, single_output: bool = true) -> Dictionary:
	var skip := {}
	if edits != null:
		for rid in edits.removed:
			skip[rid] = true
	var out_ids := PackedInt64Array()
	var out_choices := PackedInt32Array()
	var out_xforms := PackedFloat32Array()
	var n := pts.size()
	out_ids.resize(n)
	out_choices.resize(n)
	out_xforms.resize(n * 12)
	var seen_moved := {}
	var count := 0
	for i in n:
		var id := pts.ids[i]
		if skip.has(id):
			continue
		var xf: Transform3D
		if edits != null and edits.moved.has(id):
			seen_moved[id] = true
			xf = edits.moved[id]
			if not region.has_point(Vector2(xf.origin.x, xf.origin.z)):
				continue  # moved out of this cell into another cell
		else:
			xf = pts.transform_of(i)
		out_ids[count] = id
		out_choices[count] = PcgHash.weighted_pick(cdf, PcgHash.draw(seed_node, id, 0))
		var at := count * 12
		out_xforms[at] = xf.basis.x.x
		out_xforms[at + 1] = xf.basis.y.x
		out_xforms[at + 2] = xf.basis.z.x
		out_xforms[at + 3] = xf.origin.x
		out_xforms[at + 4] = xf.basis.x.y
		out_xforms[at + 5] = xf.basis.y.y
		out_xforms[at + 6] = xf.basis.z.y
		out_xforms[at + 7] = xf.origin.y
		out_xforms[at + 8] = xf.basis.x.z
		out_xforms[at + 9] = xf.basis.y.z
		out_xforms[at + 10] = xf.basis.z.z
		out_xforms[at + 11] = xf.origin.z
		count += 1
	out_ids.resize(count)
	out_choices.resize(count)
	out_xforms.resize(count * 12)
	if edits != null:
		var extras := PackedInt64Array()
		var extra_xforms := {}
		for raw_id in edits.moved.keys():
			var mid := int(raw_id)
			if skip.has(mid) or seen_moved.has(mid):
				continue
			var mtgt := StringName(edits.moved_targets.get(raw_id, &""))
			if mtgt != output_name and not (mtgt == &"" and single_output):
				continue
			var mxf: Transform3D = edits.moved[raw_id]
			if region.has_point(Vector2(mxf.origin.x, mxf.origin.z)):
				extras.append(mid)
				extra_xforms[mid] = mxf
		for raw_id in edits.added.keys():
			var aid := int(raw_id)
			if skip.has(aid) or extra_xforms.has(aid):
				continue
			var atgt := StringName(edits.added_targets.get(raw_id, &""))
			if atgt != &"" and atgt != output_name:
				continue
			var axf: Transform3D = edits.added[raw_id]
			if region.has_point(Vector2(axf.origin.x, axf.origin.z)):
				extras.append(aid)
				extra_xforms[aid] = axf
		if not extras.is_empty():
			extras.sort()
			var base := count
			out_ids.resize(base + extras.size())
			out_choices.resize(base + extras.size())
			out_xforms.resize((base + extras.size()) * 12)
			for k in extras.size():
				var eid := extras[k]
				var exf: Transform3D = extra_xforms[eid]
				out_ids[base + k] = eid
				out_choices[base + k] = PcgHash.weighted_pick(cdf, PcgHash.draw(seed_node, eid, 0))
				var at := (base + k) * 12
				out_xforms[at] = exf.basis.x.x
				out_xforms[at + 1] = exf.basis.y.x
				out_xforms[at + 2] = exf.basis.z.x
				out_xforms[at + 3] = exf.origin.x
				out_xforms[at + 4] = exf.basis.x.y
				out_xforms[at + 5] = exf.basis.y.y
				out_xforms[at + 6] = exf.basis.z.y
				out_xforms[at + 7] = exf.origin.y
				out_xforms[at + 8] = exf.basis.x.z
				out_xforms[at + 9] = exf.basis.y.z
				out_xforms[at + 10] = exf.basis.z.z
				out_xforms[at + 11] = exf.origin.z
	return {"ids": out_ids, "choices": out_choices, "transforms": out_xforms}


static func read_xform(buf: PackedFloat32Array, at: int) -> Transform3D:
	return Transform3D(
		Basis(
			Vector3(buf[at], buf[at + 4], buf[at + 8]),
			Vector3(buf[at + 1], buf[at + 5], buf[at + 9]),
			Vector3(buf[at + 2], buf[at + 6], buf[at + 10]),
		),
		Vector3(buf[at + 3], buf[at + 7], buf[at + 11]),
	)
