class_name AaaStateTreeCall
extends AaaStateTreeTask
## Runs methods of the agent, so its own script can hold what it does and the tree only when.
##
## - `on_enter(run)` and `on_exit(run)`, each if named;
## - `on_tick(run, delta) -> AaaStateTreeTask.Status` if named; without it the task keeps running.

@export var on_enter: StringName = &""
@export var on_tick: StringName = &""
@export var on_exit: StringName = &""


static func make(p_tick: StringName, p_enter: StringName = &"", p_exit: StringName = &"") -> AaaStateTreeCall:
	var made := AaaStateTreeCall.new()
	made.on_tick = p_tick
	made.on_enter = p_enter
	made.on_exit = p_exit
	return made


func enter(run: AaaStateTreeRunner, _slot: int) -> void:
	if on_enter != &"":
		run.agent.call(on_enter, run)


func tick(run: AaaStateTreeRunner, _slot: int, delta: float) -> Status:
	return run.agent.call(on_tick, run, delta) if on_tick != &"" else Status.RUNNING


func exit(run: AaaStateTreeRunner, _slot: int) -> void:
	if on_exit != &"":
		run.agent.call(on_exit, run)


func problems() -> Array[String]:
	return ["calls no method"] if on_enter == &"" and on_tick == &"" and on_exit == &"" else []
