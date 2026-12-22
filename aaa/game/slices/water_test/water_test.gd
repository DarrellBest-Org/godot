extends Node3D
## The water test slice: tells the harness the water's state.


func _ready() -> void:
	add_to_group(&"aaa_state")


func aaa_get_state() -> Dictionary:
	var water := $Water as AaaWaterSurface
	return {"water": {"receivers": water.receiver_count(), "mirror": water.mirror() != null, "rms_slope": water.rms_slope()}}
