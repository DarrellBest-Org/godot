class_name AaaStateTree
extends Resource
## How one kind of character decides: states nested in states, saved as a Resource and shared by every agent of that
## kind. It holds nothing about a single agent; that is in an `AaaStateTreeRunner`, made by `AaaStateTreeManager.add`.

@export var root: AaaStateTreeState
## Run first in each tick, in this order, whatever state is active.
@export var evaluators: Array[AaaStateTreeEvaluator] = []
## Every blackboard key the tree uses with the value it starts with. Each agent gets its own copy.
@export var blackboard: Dictionary[StringName, Variant] = {}

var _plan: AaaStateTreePlan


## Everything wrong with the tree, each as {"code", "path", "message", "fatal"}. A tree with a fatal problem does
## not run. Codes: no_root, empty_state, bad_name, state_inside_itself, missing_target, ambiguous_target,
## no_event, endless_loop, bad_setting (fatal); unreachable, never_taken, unknown_key (not).
func validate() -> Array[Dictionary]:
	rebuild()
	return plan().problems


## The tree as the flat tables agents run on, made on first use.
func plan() -> AaaStateTreePlan:
	if _plan == null:
		_plan = AaaStateTreePlan.new(self)
	return _plan


## Call after changing the tree in code. Agents already running keep the old version.
func rebuild() -> void:
	_plan = null


func can_run() -> bool:
	return not plan().problems.any(func(problem: Dictionary) -> bool: return problem["fatal"])
