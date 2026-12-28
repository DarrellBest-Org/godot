class_name AaaAiBlackboard
extends RefCounted
## What one agent (or one group sharing it) knows: named values that senses and evaluators write and decisions read.
##
## Anything may write here: a state tree's evaluators, a perception node, a game script. A writer needs no reference
## to a state tree, only this object.

## The values themselves. Hot code may read this directly; keys are StringNames.
var values: Dictionary[StringName, Variant] = {}


func _init(defaults: Dictionary[StringName, Variant] = {}) -> void:
	values = defaults.duplicate(true)


func set_value(key: StringName, value: Variant) -> void:
	values[key] = value


func get_value(key: StringName, fallback: Variant = null) -> Variant:
	return values.get(key, fallback)


## The object under `key`, or null when there is none or it has been freed.
func get_object(key: StringName) -> Object:
	var value: Variant = values.get(key)
	return value if typeof(value) == TYPE_OBJECT and is_instance_valid(value) else null
