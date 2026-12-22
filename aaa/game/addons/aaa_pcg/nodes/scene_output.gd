class_name AaaPcgSceneOutput
extends "res://addons/aaa_pcg/pcg_node.gd"
## Output sink that instantiates a `PackedScene` (chosen deterministically by `weights`) per point, after applying
## manual edits.

const PcgHash := preload("res://addons/aaa_pcg/pcg_hash.gd")
const PcgEdits := preload("res://addons/aaa_pcg/pcg_edits.gd")

@export var input: StringName = &""
## PackedScenes to instantiate (every entry must be a non-null `PackedScene`).
@export var scenes: Array[Resource] = []
## Relative selection weights matching `scenes` (empty = equal weight for each scene).
@export var weights := PackedFloat32Array()


func output_type() -> StringName:
	return &"output"


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func validate_params() -> Array[String]:
	var errs: Array[String] = []
	if scenes.is_empty():
		errs.append("Node '%s': scene output requires at least one PackedScene." % node_name)
	for i in scenes.size():
		if scenes[i] == null or not (scenes[i] is PackedScene):
			errs.append("Node '%s': scenes[%d] has wrong type (expected PackedScene, got %s)." % [node_name, i, scenes[i]])
	errs.append_array(PcgHash.validate_weights(node_name, scenes.size(), weights))
	return errs


func evaluate_output(region: Rect2, ctx: Dictionary, eval_input: Callable, edits: PcgEdits) -> Dictionary:
	var pts: PcgPoints = eval_input.call(input, region)
	var cdf := PcgHash.build_cdf(scenes.size(), weights)
	var seed_node := PcgHash.node_seed(int(ctx["seed"]), node_name)
	var single := bool(ctx.get("single_output", true))
	var batch := PcgEdits.finalize_output(pts, cdf, seed_node, edits, node_name, region, single)
	batch["node"] = self
	return batch


## Instantiates each point's chosen `PackedScene` under `parent` at its world transform.
func spawn_batch(parent: Node, batch: Dictionary) -> Array[Node]:
	var ids: PackedInt64Array = batch["ids"]
	var choices: PackedInt32Array = batch["choices"]
	var xforms: PackedFloat32Array = batch["transforms"]
	var spawned: Array[Node] = []
	for i in ids.size():
		var scene := scenes[choices[i]] as PackedScene
		var inst := scene.instantiate()
		inst.name = ("%s_%d" % [node_name, ids[i]]).validate_node_name()
		if inst is Node3D:
			(inst as Node3D).transform = PcgEdits.read_xform(xforms, i * 12)
		parent.add_child(inst)
		spawned.append(inst)
	return spawned
