extends Node
## Walks the player through the hall by itself, slowly and without a sudden turn, for a recording. It moves through the
## same input actions as a person, so it collides, climbs the steps and makes footsteps; only the view is set directly.

signal finished

## x and z of the spot, heading (degrees: 0 looks along +X, 90 along +Z), pitch, walking speed there (m/s).
const STOPS: Array[Array] = [
	[-15.3, -1.0, 0.0, 3.0, 0.5], [-13.2, -1.0, 0.0, 2.0, 0.9], [-11.2, -1.1, 4.0, 8.0, 0.4],
	[-10.3, -2.8, 12.0, 6.0, 0.7], [-8.6, -4.55, 28.0, 5.0, 0.8],
	[-7.2, -4.3, 32.0, 5.0, 0.7], [-5.9, -3.6, 34.0, 5.0, 0.7], [-4.6, -4.3, 36.0, 5.0, 0.8], [-3.0, -4.45, 34.0, 5.0, 0.9],
	[2.0, -4.4, 20.0, 2.0, 0.9], [7.5, -4.4, 35.0, 4.0, 0.9], [10.4, -3.6, 78.0, 6.0, 0.6], [11.2, -1.0, 130.0, 6.0, 0.5],
	[11.2, 1.8, 165.0, 4.0, 0.6], [10.0, 3.6, 185.0, 2.0, 0.8], [6.0, 3.75, 200.0, 7.0, 0.9], [0.0, 3.75, 212.0, 13.0, 0.9],
	[-5.0, 3.75, 190.0, -8.0, 0.8], [-9.2, 3.2, 225.0, -2.0, 0.7], [-10.2, 1.0, 285.0, 4.0, 0.6],
	[-10.0, -1.0, 335.0, -4.0, 0.6], [-9.2, -2.0, 360.0, -12.0, 0.6], [-6.9, -2.0, 362.0, -8.0, 0.6],
	[-4.6, -2.0, 364.0, 0.0, 0.7], [-1.5, -0.8, 372.0, 4.0, 0.8], [1.5, 0.6, 366.0, 3.0, 0.7], [4.0, 1.0, 335.0, 4.0, 0.5],
	[5.6, 0.4, 285.0, 6.0, 0.4], [5.0, -0.4, 225.0, 6.0, 0.4], [2.0, 0.3, 190.0, 5.0, 0.7], [-1.5, -0.8, 184.0, 6.0, 0.8],
	[-4.6, -2.0, 180.0, 5.0, 0.7], [-6.9, -2.0, 180.0, 6.0, 0.6], [-9.2, -2.0, 182.0, 2.0, 0.6],
	[-10.6, -3.2, 184.0, -2.0, 0.5], [-10.95, -4.0, 180.0, -4.0, 0.25], [-10.9, -3.85, 190.0, -3.0, 0.05],
	[-10.5, -3.0, 290.0, 4.0, 0.2], [-10.2, -2.6, 368.0, 8.0, 0.15], [-10.0, -2.5, 372.0, 9.0, 0.05],
]
## Where the lamp switch is used.
const SWITCH_AT := 36
const CATCH_UP := 3.0

var _player: Player
var _times := PackedFloat32Array([0.0])
var _time := 0.0
var _switched := false
var _worst := 0.0


func _init(player: Player) -> void:
	_player = player
	_player.bob_height *= 0.3
	for i in range(1, STOPS.size()):
		var length := _spot(i).distance_to(_spot(i - 1))
		var turn := absf(float(STOPS[i][2]) - float(STOPS[i - 1][2]))
		var speed := (float(STOPS[i][4]) + float(STOPS[i - 1][4])) * 0.5
		# Never turn faster than 20 degrees a second.
		_times.append(_times[i - 1] + maxf(length / speed, turn / 20.0))


func seconds() -> float:
	return _times[-1]


func _physics_process(delta: float) -> void:
	_time += delta
	if _time >= _times[-1]:
		for action: StringName in [&"move_forward", &"move_back", &"move_left", &"move_right"]:
			Input.action_release(action)
		set_physics_process(false)
		print("Tour: %.0f s, at most %.2f m off its path" % [_time, _worst])
		finished.emit()
		return
	if not _switched and _time >= _times[SWITCH_AT]:
		_switched = true
		var press := InputEventAction.new()
		press.action = &"interact"
		press.pressed = true
		Input.parse_input_event(press)
	var now := _at(_time)
	var here := Vector2(_player.global_position.x, _player.global_position.z)
	var there := Vector2(now[0], now[1])
	_worst = maxf(_worst, here.distance_to(there))
	var ahead := _at(minf(_time + 0.05, _times[-1]))
	var velocity := (Vector2(ahead[0], ahead[1]) - there) / 0.05 + (there - here) * CATCH_UP
	_player.rotation.y = deg_to_rad(-90.0 - now[2])
	_player.look(0.0, deg_to_rad(now[3]) - (_player.get_node("Head") as Node3D).rotation.x)
	var local := _player.global_basis.inverse() * Vector3(velocity.x, 0.0, velocity.y) / _player.walk_speed
	_push(&"move_left", &"move_right", local.x)
	_push(&"move_forward", &"move_back", local.z)


func _push(negative: StringName, positive: StringName, amount: float) -> void:
	Input.action_press(positive, clampf(amount, 0.0, 1.0))
	Input.action_press(negative, clampf(-amount, 0.0, 1.0))


func _spot(i: int) -> Vector2:
	return Vector2(STOPS[i][0], STOPS[i][1])


## Place and view at a time: a cubic through the stops, so neither the walk nor the turn has a corner.
func _at(time: float) -> PackedFloat32Array:
	var i := clampi(_times.bsearch(time, false) - 1, 0, _times.size() - 2)
	var before := maxi(i - 1, 0)
	var after := mini(i + 2, _times.size() - 1)
	var span := _times[i + 1] - _times[i]
	var weight := (time - _times[i]) / span
	var result := PackedFloat32Array()
	for column in 4:
		result.append(cubic_interpolate_in_time(STOPS[i][column], STOPS[i + 1][column], STOPS[before][column],
			STOPS[after][column], weight, span, _times[before] - _times[i], _times[after] - _times[i]))
	return result
