class_name AaaStateTreeLabel
extends Label3D
## Debug view: shows over an agent which states are active, for how long, and why it changed last. Add it as a child of
## the agent and give it the agent's runner. Without one it does nothing.

## Also list these blackboard values.
@export var show_values: Array[StringName] = []
@export var show_reason := true

var run: AaaStateTreeRunner:
	set(value):
		run = value
		_seen = -1
		text = ""
		set_process(run != null)

var _seen := -1


func _init() -> void:
	billboard = BaseMaterial3D.BILLBOARD_ENABLED
	no_depth_test = true
	fixed_size = true
	pixel_size = 0.0012
	font_size = 32
	outline_size = 10
	vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	position.y = 2.2
	set_process(false)


func _process(_delta: float) -> void:
	if run.changes == _seen and show_values.is_empty():
		return
	_seen = run.changes
	text = describe(run, show_values, show_reason)


## The label's text: the active path, one line for why, one for each asked value.
static func describe(of: AaaStateTreeRunner, keys: Array[StringName] = [], with_reason := true) -> String:
	var path := of.active_path()
	var lines: Array[String] = [path.replace("/", " > ") if path != "" else "(no state)"]
	if with_reason:
		for last in of.history(1):
			lines.append("because: %s" % last["reason"])
	for key in keys:
		var value: Variant = of.blackboard.get_value(key)
		lines.append("%s: %s" % [key, "%.2f" % value if value is float else str(value)])
	return "\n".join(lines)
