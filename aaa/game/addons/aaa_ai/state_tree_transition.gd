class_name AaaStateTreeTransition
extends Resource
## A way out of a state, open while that state or anything inside it is active.
##
## When several could be taken in one tick the highest `priority` wins, then the one on the deepest state, then the
## first in the list.

enum Trigger {
	## The state's tasks succeeded, or those of the innermost active state did.
	SUCCEEDED,
	## The same for a failure.
	FAILED,
	## The same for either.
	FINISHED,
	## `event` was sent to the agent.
	EVENT,
	## The conditions hold. Ignored while the target is already active, so it does not restart it over and over.
	CONDITION,
}

@export var trigger := Trigger.FINISHED
@export var event: StringName = &""
## All must hold when the transition is taken; for an event also when it arrives.
@export var conditions: Array[AaaStateTreeCondition] = []
## Name of the state to go to, or the end of its path ("search/look") when the name alone fits several.
@export var target := ""
@export var priority := 0
## Seconds between the trigger and the change. The conditions of a CONDITION transition must hold all that time.
@export_range(0.0, 60.0, 0.01, "or_greater", "suffix:s") var delay := 0.0


static func make(p_trigger: Trigger, p_target: String, p_conditions: Array[AaaStateTreeCondition] = [],
		p_priority := 0, p_delay := 0.0) -> AaaStateTreeTransition:
	var made := AaaStateTreeTransition.new()
	made.trigger = p_trigger
	made.target = p_target
	made.conditions = p_conditions
	made.priority = p_priority
	made.delay = p_delay
	return made


static func on_finished(p_target: String, p_priority := 0, p_delay := 0.0) -> AaaStateTreeTransition:
	return make(Trigger.FINISHED, p_target, [], p_priority, p_delay)


static func on_succeeded(p_target: String, p_priority := 0, p_delay := 0.0) -> AaaStateTreeTransition:
	return make(Trigger.SUCCEEDED, p_target, [], p_priority, p_delay)


static func on_failed(p_target: String, p_priority := 0, p_delay := 0.0) -> AaaStateTreeTransition:
	return make(Trigger.FAILED, p_target, [], p_priority, p_delay)


static func on_event(p_event: StringName, p_target: String, p_priority := 0, p_delay := 0.0) -> AaaStateTreeTransition:
	var made := make(Trigger.EVENT, p_target, [], p_priority, p_delay)
	made.event = p_event
	return made


static func when(p_condition: AaaStateTreeCondition, p_target: String, p_priority := 0,
		p_delay := 0.0) -> AaaStateTreeTransition:
	return make(Trigger.CONDITION, p_target, [p_condition], p_priority, p_delay)


## Words for the debug view and the transition history.
func describe() -> String:
	var words: Array[String] = []
	for condition in conditions:
		if condition != null:
			words.append(condition.describe())
	var asked := " and ".join(words)
	var text := ""
	match trigger:
		Trigger.SUCCEEDED:
			text = "succeeded"
		Trigger.FAILED:
			text = "failed"
		Trigger.FINISHED:
			text = "finished"
		Trigger.EVENT:
			text = "event '%s'" % event
		Trigger.CONDITION:
			text = asked if asked != "" else "always"
	if delay > 0.0:
		text += (" for %s s" if trigger == Trigger.CONDITION else ", %s s later") % String.num(delay, 2)
	if trigger != Trigger.CONDITION and asked != "":
		text += ", if " + asked
	return text
