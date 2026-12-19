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


## Reports what a player would see, not only the switch: a lamp counts as lit when it is visible and gives
## light, so a broken lamp fails a test even though the breaker flipped.
func aaa_get_state() -> Dictionary:
	var lit := 0
	for path in lamps:
		var lamp := get_node_or_null(path) as Light3D
		if lamp != null and lamp.is_visible_in_tree() and lamp.light_energy > 0.0:
			lit += 1
	return {"breaker": {"on": on, "lamps": lamps.size(), "lamps_lit": lit}}


func _apply() -> void:
	for path in lamps:
		var lamp := get_node_or_null(path) as Node3D
		if lamp != null:
			lamp.visible = on
