class_name Player
extends CharacterBody3D
## First-person walker: mouse or right-stick look, walk and sprint with eased acceleration, a jump, a
## flashlight and a use ray. Everything it does goes through input actions, so a test can drive it the way a
## person does. It reports its state to the harness through the `aaa_state` group.

signal interacted(target: Node)

@export var walk_speed := 2.4
@export var sprint_speed := 4.8
@export var acceleration := 14.0
@export var air_control := 3.0
@export var jump_speed := 4.2
@export var mouse_sensitivity := 0.0022
@export var stick_look_speed := 2.6
@export var reach := 2.2
## Head bob from the distance actually walked, one dip per step (the footstep stride), so it stops when a
## wall stops the body. Off for players who get motion sick.
@export var bob_enabled := true
@export var bob_height := 0.035
@export var bob_stride := 0.8

var _pitch := 0.0
var _gravity: float = ProjectSettings.get_setting("physics/3d/default_gravity")
var _head_base := 0.0
var _bob_from := Vector3.ZERO
var _bob_distance := 0.0
var _bob_offset := 0.0

@onready var _head: Node3D = $Head
@onready var _camera: Camera3D = $Head/Camera
@onready var _flashlight: SpotLight3D = $Head/Flashlight
@onready var _use_ray: RayCast3D = $Head/UseRay


func _ready() -> void:
	add_to_group(&"aaa_state")
	add_to_group(&"aaa_player")
	_use_ray.target_position = Vector3(0.0, 0.0, -reach)
	_head_base = _head.position.y
	_bob_from = global_position
	if DisplayServer.get_name() != "headless" and not Harness.is_automated():
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _unhandled_input(event: InputEvent) -> void:
	var motion := event as InputEventMouseMotion
	if motion != null and (Input.mouse_mode == Input.MOUSE_MODE_CAPTURED or Harness.is_automated()):
		# screen_relative: the mouse's own pixels. relative is scaled by a stretched window (a 4K render in a smaller
		# window turned 1.5x faster).
		look(-motion.screen_relative.x * mouse_sensitivity, -motion.screen_relative.y * mouse_sensitivity)
	elif event.is_action_pressed(&"flashlight"):
		_flashlight.visible = not _flashlight.visible
	elif event.is_action_pressed(&"interact"):
		_interact()


func _physics_process(delta: float) -> void:
	var stick := Input.get_vector(&"look_left", &"look_right", &"look_up", &"look_down")
	if stick != Vector2.ZERO:
		look(-stick.x * stick_look_speed * delta, -stick.y * stick_look_speed * delta)

	var input := Input.get_vector(&"move_left", &"move_right", &"move_forward", &"move_back")
	var wish := (global_basis * Vector3(input.x, 0.0, input.y)).limit_length(1.0)
	var speed := sprint_speed if Input.is_action_pressed(&"sprint") else walk_speed
	var horizontal := Vector3(velocity.x, 0.0, velocity.z)
	var rate := acceleration if is_on_floor() else air_control
	horizontal = horizontal.move_toward(wish * speed, rate * delta)
	velocity.x = horizontal.x
	velocity.z = horizontal.z
	if is_on_floor():
		if Input.is_action_just_pressed(&"jump"):
			velocity.y = jump_speed
	else:
		velocity.y -= _gravity * delta
	move_and_slide()
	_bob(delta)


func _bob(delta: float) -> void:
	var moved := Vector2(global_position.x - _bob_from.x, global_position.z - _bob_from.z).length()
	_bob_from = global_position
	var walking := bob_enabled and is_on_floor() and moved > 0.0005 and moved < 1.0
	if walking:
		_bob_distance += moved
		# Lowest at each footstep (every stride walked), level halfway between; eased in over the first stride so
		# starting to walk does not drop the view at once.
		var ease_in := clampf(_bob_distance / bob_stride, 0.0, 1.0)
		_bob_offset = -bob_height * ease_in * 0.5 * (1.0 + cos(TAU * _bob_distance / bob_stride))
	else:
		_bob_offset = move_toward(_bob_offset, 0.0, bob_height * 4.0 * delta)
		if _bob_offset == 0.0:
			_bob_distance = 0.0
	_head.position.y = _head_base + _bob_offset


## Turns by `yaw` and tilts by `pitch` radians, the pitch clamped just short of straight up and down.
func look(yaw: float, pitch: float) -> void:
	rotate_y(yaw)
	_pitch = clampf(_pitch + pitch, -1.5, 1.5)
	_head.rotation.x = _pitch


## Places the player facing `yaw_degrees` (0 looks down -Z) with level eyes. For spawns, resets and tests.
func place(at: Vector3, yaw_degrees: float) -> void:
	global_position = at
	rotation = Vector3(0.0, deg_to_rad(yaw_degrees), 0.0)
	_pitch = 0.0
	_head.rotation.x = 0.0
	velocity = Vector3.ZERO
	_bob_from = at
	_bob_distance = 0.0
	_bob_offset = 0.0
	_head.position.y = _head_base


func aaa_get_state() -> Dictionary:
	return {
		"player": {
			"position": [global_position.x, global_position.y, global_position.z],
			"yaw_degrees": rad_to_deg(rotation.y),
			"pitch_degrees": rad_to_deg(_pitch),
			"speed": Vector2(velocity.x, velocity.z).length(),
			"on_floor": is_on_floor(),
			"flashlight": _flashlight.visible,
			"head_bob": _bob_offset,
		}
	}


func get_camera() -> Camera3D:
	return _camera


func _interact() -> void:
	_use_ray.force_raycast_update()
	var hit := _use_ray.get_collider() as Node
	while hit != null and not hit.has_method(&"interact"):
		hit = hit.get_parent()
	if hit != null:
		hit.call(&"interact", self)
		interacted.emit(hit)
