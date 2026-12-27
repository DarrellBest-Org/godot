class_name AaaStateTreeWait
extends AaaStateTreeTask
## Succeeds after a time between `least` and `most` seconds, drawn from the agent's own seeded numbers.

@export_range(0.0, 60.0, 0.01, "or_greater", "suffix:s") var least := 1.0
@export_range(0.0, 60.0, 0.01, "or_greater", "suffix:s") var most := 1.0


static func make(p_least: float, p_most := -1.0) -> AaaStateTreeWait:
	var made := AaaStateTreeWait.new()
	made.least = p_least
	made.most = maxf(p_least, p_most)
	return made


func enter(run: AaaStateTreeRunner, slot: int) -> void:
	run.memory[slot] = run.time + (lerpf(least, most, run.random()) if most > least else least)


func tick(run: AaaStateTreeRunner, slot: int, _delta: float) -> Status:
	return Status.SUCCEEDED if run.time + AaaStateTreeRunner.TIME_SLACK >= run.memory[slot] else Status.RUNNING


func problems() -> Array[String]:
	return ["waits at most %s s but at least %s s" % [most, least]] if most < least else []
