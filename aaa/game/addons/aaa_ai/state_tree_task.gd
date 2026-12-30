class_name AaaStateTreeTask
extends Resource
## Base of something an agent does while a state is active.
##
## The Resource is shared by every agent using the tree. What a task has to remember for one agent goes in
## `run.memory[slot]`, which is null on `enter` and emptied after `exit`.
##
## Any of these may free the agent or stop the run; nothing more is called for that agent then. `exit` comes exactly
## once for each `enter`, except when the agent itself is gone.

enum Status { RUNNING, SUCCEEDED, FAILED }


func enter(_run: AaaStateTreeRunner, _slot: int) -> void:
	pass


## Called each tick until it returns something else than RUNNING. `delta` is the time since the agent's last tick.
func tick(_run: AaaStateTreeRunner, _slot: int, _delta: float) -> Status:
	return Status.RUNNING


func exit(_run: AaaStateTreeRunner, _slot: int) -> void:
	pass


## What is wrong with this task's own settings; empty when nothing is.
func problems() -> Array[String]:
	return []
