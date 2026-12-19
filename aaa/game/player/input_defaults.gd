extends Node
## Registers the default input actions in code, so bindings stay readable in Git and can be remapped at
## runtime through InputMap. An action that already exists (set in the project or by a remap) is left alone.

const KEYS: Dictionary[StringName, Array] = {
	&"move_forward": [KEY_W, KEY_UP],
	&"move_back": [KEY_S, KEY_DOWN],
	&"move_left": [KEY_A, KEY_LEFT],
	&"move_right": [KEY_D, KEY_RIGHT],
	&"sprint": [KEY_SHIFT],
	&"jump": [KEY_SPACE],
	&"interact": [KEY_E],
	&"flashlight": [KEY_F],
	&"pause": [KEY_ESCAPE],
}
const PAD_BUTTONS: Dictionary[StringName, JoyButton] = {
	&"sprint": JOY_BUTTON_LEFT_STICK,
	&"jump": JOY_BUTTON_A,
	&"interact": JOY_BUTTON_X,
	&"flashlight": JOY_BUTTON_Y,
	&"pause": JOY_BUTTON_START,
}
## Stick axes: action -> [axis, direction]. Look actions are pad-only; the mouse looks directly.
const PAD_AXES: Dictionary[StringName, Array] = {
	&"move_forward": [JOY_AXIS_LEFT_Y, -1.0],
	&"move_back": [JOY_AXIS_LEFT_Y, 1.0],
	&"move_left": [JOY_AXIS_LEFT_X, -1.0],
	&"move_right": [JOY_AXIS_LEFT_X, 1.0],
	&"look_up": [JOY_AXIS_RIGHT_Y, -1.0],
	&"look_down": [JOY_AXIS_RIGHT_Y, 1.0],
	&"look_left": [JOY_AXIS_RIGHT_X, -1.0],
	&"look_right": [JOY_AXIS_RIGHT_X, 1.0],
}


func _enter_tree() -> void:
	var actions: Array[StringName] = []
	actions.assign(KEYS.keys())
	for action: StringName in PAD_AXES:
		if not actions.has(action):
			actions.append(action)
	for action in actions:
		if InputMap.has_action(action):
			continue
		InputMap.add_action(action, 0.2)
		for key: Key in KEYS.get(action, []):
			var event := InputEventKey.new()
			event.physical_keycode = key
			InputMap.action_add_event(action, event)
		if PAD_BUTTONS.has(action):
			var button := InputEventJoypadButton.new()
			button.button_index = PAD_BUTTONS[action]
			InputMap.action_add_event(action, button)
		if PAD_AXES.has(action):
			var motion := InputEventJoypadMotion.new()
			motion.axis = PAD_AXES[action][0]
			motion.axis_value = PAD_AXES[action][1]
			InputMap.action_add_event(action, motion)
