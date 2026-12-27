class_name AaaStateTreeEvaluator
extends Resource
## Base of something that keeps the blackboard up to date: it runs first in every tick, whatever state is active.
##
## This is where a sense plugs in: override `update` and copy what it knows into `run.blackboard`. A sense that has
## its own timing can instead write to the blackboard itself and needs no evaluator.
##
## Shared by every agent using the tree. What it has to remember for one agent goes in `run.memory[slot]`.


func start(_run: AaaStateTreeRunner, _slot: int) -> void:
	pass


func update(_run: AaaStateTreeRunner, _slot: int, _delta: float) -> void:
	pass


func stop(_run: AaaStateTreeRunner, _slot: int) -> void:
	pass


## Blackboard keys this writes that are not among the tree's defaults, so validation knows them.
func written_keys() -> Array[StringName]:
	return []
