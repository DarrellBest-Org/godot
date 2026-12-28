class_name AaaStateTreeCondition
extends Resource
## Base of a yes/no question about an agent, used to enter a state or take a transition.
##
## Subclass it and override `test`. The Resource is shared by every agent using the tree, so it must not keep
## anything about one of them, and `test` must only look, never change something.


func test(_run: AaaStateTreeRunner) -> bool:
	return true


## Words for the debug view and the transition history.
func describe() -> String:
	return resource_name if resource_name != "" else "condition"


## Blackboard keys this reads, so validation can find a misspelt one.
func read_keys() -> Array[StringName]:
	return []


## Two conditions with the same signature are always true or false together; validation uses it to find loops.
func signature() -> String:
	return "#%d" % get_instance_id()


## What is wrong with this condition's own settings; empty when nothing is.
func problems(_defaults: Dictionary[StringName, Variant]) -> Array[String]:
	return []
