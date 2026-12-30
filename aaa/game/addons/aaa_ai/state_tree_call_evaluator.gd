class_name AaaStateTreeCallEvaluator
extends AaaStateTreeEvaluator
## Calls `method(run, delta)` on the agent each tick, which writes what it knows into `run.blackboard`.

@export var method: StringName = &""
@export var writes: Array[StringName] = []


static func make(p_method: StringName, p_writes: Array[StringName] = []) -> AaaStateTreeCallEvaluator:
	var made := AaaStateTreeCallEvaluator.new()
	made.method = p_method
	made.writes = p_writes
	return made


func update(run: AaaStateTreeRunner, _slot: int, delta: float) -> void:
	run.agent.call(method, run, delta)


func written_keys() -> Array[StringName]:
	return writes
