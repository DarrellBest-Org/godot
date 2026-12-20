extends Node3D
## The pool slice's own rules: where the player starts and the pause screen. Runs while paused so the
## pause action can resume.

@onready var _player: Node3D = $Player  # player.gd; untyped calls keep it working before an import
@onready var _spawn: Marker3D = $Spawn
@onready var _pause_screen: CanvasLayer = $PauseScreen


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	add_to_group(&"aaa_state")
	_player.process_mode = Node.PROCESS_MODE_PAUSABLE
	_player.call(&"place", _spawn.global_position, _spawn.rotation_degrees.y)
	_pause_screen.visible = false


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed(&"pause"):
		get_tree().paused = not get_tree().paused
		_pause_screen.visible = get_tree().paused
		get_viewport().set_input_as_handled()


func aaa_get_state() -> Dictionary:
	return {"pause_screen": _pause_screen.visible}
