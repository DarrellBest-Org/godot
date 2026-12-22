class_name AaaPcgMultiMeshOutput
extends "res://addons/aaa_pcg/pcg_node.gd"
## Output sink that assigns each point to one of `meshes` by deterministic weighted choice (`weights`), applies
## manual edits, and spawns one `MultiMeshInstance3D` per mesh using a single packed `MultiMesh.buffer` upload.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgEdits := preload("res://addons/aaa_pcg/pcg_edits.gd")

@export var input: StringName = &""
## Meshes to instance (every entry must be a non-null `Mesh`).
@export var meshes: Array[Resource] = []
## Relative selection weights matching `meshes` (empty = equal weight for each mesh).
@export var weights := PackedFloat32Array()
@export var cast_shadow := GeometryInstance3D.SHADOW_CASTING_SETTING_ON
## Optional material applied to every spawned MultiMeshInstance3D (e.g. an alpha-cut plant shader).
@export var material_override: Material


func output_type() -> StringName:
	return &"output"


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func validate_params() -> Array[String]:
	var errs: Array[String] = []
	if meshes.is_empty():
		errs.append("Node '%s': MultiMesh output requires at least one Mesh." % node_name)
	for i in meshes.size():
		if meshes[i] == null or not (meshes[i] is Mesh):
			errs.append("Node '%s': meshes[%d] has wrong type (expected Mesh, got %s)." % [node_name, i, meshes[i]])
	errs.append_array(PcgHash.validate_weights(node_name, meshes.size(), weights))
	return errs


func evaluate_output(region: Rect2, ctx: Dictionary, eval_input: Callable, edits: PcgEdits) -> Dictionary:
	var pts: PcgPoints = eval_input.call(input, region)
	var cdf := PcgHash.build_cdf(meshes.size(), weights)
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var single := bool(ctx.get("single_output", true))
	var batch := PcgEdits.finalize_output(pts, cdf, seed_node, edits, node_name, region, single)
	batch["node"] = self
	return batch


## Spawns one `MultiMeshInstance3D` under `parent` for each mesh with at least one instance.
func spawn_batch(parent: Node, batch: Dictionary) -> Array[Node]:
	var choices: PackedInt32Array = batch["choices"]
	var xforms: PackedFloat32Array = batch["transforms"]
	var counts := PackedInt32Array()
	counts.resize(meshes.size())
	for c in choices:
		counts[c] += 1
	var buckets: Array[PackedFloat32Array] = []
	var offsets := PackedInt32Array()
	offsets.resize(meshes.size())
	for i in meshes.size():
		var buf := PackedFloat32Array()
		buf.resize(counts[i] * 12)
		buckets.append(buf)
	for i in choices.size():
		var c := choices[i]
		var dst := offsets[c]
		var src := i * 12
		var buf := buckets[c]
		for m in 12:
			buf[dst + m] = xforms[src + m]
		buckets[c] = buf
		offsets[c] = dst + 12
	var spawned: Array[Node] = []
	for i in meshes.size():
		var buf := buckets[i]
		if buf.is_empty():
			continue
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = meshes[i] as Mesh
		@warning_ignore("integer_division")
		mm.instance_count = buf.size() / 12
		mm.buffer = buf
		var inst := MultiMeshInstance3D.new()
		inst.name = ("%s_%d" % [node_name, i]).validate_node_name()
		inst.multimesh = mm
		inst.cast_shadow = cast_shadow
		if material_override != null:
			inst.material_override = material_override
		parent.add_child(inst)
		spawned.append(inst)
	return spawned
