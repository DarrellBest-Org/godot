extends Node3D
## The breaker box by the entrance: using it switches the hall's two work lamps.

@export var lamps: Array[NodePath] = []

var on := false


func _ready() -> void:
	add_to_group(&"aaa_state")
	_apply()


func interact(_by: Node) -> void:
	on = not on
	_apply()


func aaa_get_state() -> Dictionary:
	return {"breaker": {"on": on}}


func _apply() -> void:
	for path in lamps:
		var lamp := get_node_or_null(path) as Node3D
		if lamp != null:
			lamp.visible = on
