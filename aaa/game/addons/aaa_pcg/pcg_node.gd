class_name AaaPcgNode
extends Resource
## Base Resource for every node in an `AaaPcgGraph`. Nodes are wired by `node_name`, advertise their input ports
## and output data type (`&"points"` or `&"output"`) for graph validation, and evaluate deterministically for any
## requested XZ `Rect2` region.

const PcgPoints := preload("res://addons/aaa_pcg/pcg_points.gd")

## Unique name within the graph used for wiring and deterministic hashing.
@export var node_name: StringName = &""


## Output data type produced by this node (`&"points"` or `&"output"`).
func output_type() -> StringName:
	return &"points"


## Input ports as `port_label -> [source_node_name, expected_type]`.
func input_specs() -> Dictionary:
	return {}


## Node-local parameter validation. Returns error strings naming `node_name` when invalid.
func validate_params() -> Array[String]:
	return []


## Conservative upper bound on footprint radius (metres) emitted by this node, given upstream bounds.
func max_point_radius(upstream_max: float) -> float:
	return upstream_max


## Evaluates this node for the half-open XZ `region`. `eval_input` is `Callable(node_name, rect) -> AaaPcgPoints`.
func evaluate(_region: Rect2, _ctx: Dictionary, _eval_input: Callable) -> PcgPoints:
	return PcgPoints.new()
