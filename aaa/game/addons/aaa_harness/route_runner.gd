extends Node
## Walks the player along a route using the same input actions a person has: it turns with mouse motion
## events, holds `move_forward`, and presses the action a checkpoint asks for. It never moves the body
## itself, so a route that passes proves the controls, the collision and the level together.
##
## A route is a node in group `aaa_route`; its Node3D children, in order, are the checkpoints. A checkpoint
## may carry metadata: `aaa_action` (an input action to press on arrival), `aaa_face` (a world position to
## turn to first) and `aaa_expect` (a Dictionary of state paths such as "breaker.on" to their expected
## values, asserted after the action).

signal finished(result: Dictionary)

const ARRIVE_RADIUS := 0.45
## Less than a storey, more than the gap between a marker on the floor and a body measured at its middle or eyes.
const ARRIVE_HEIGHT := 2.0
const CHECKPOINT_TIMEOUT := 25.0
const STUCK_SECONDS := 3.0
const TURN_PIXELS_PER_DEGREE := 6.0
const MAX_TURN_PIXELS := 90.0

var _harness: Node
var _player: Node3D
var _points: Array[Node3D] = []
var _index := 0
var _elapsed := 0.0
var _total := 0.0
var _stuck := 0.0
var _last_position := Vector3.ZERO
var _busy := false
var _report: Array[Dictionary] = []
var _route_name := ""
var _frame_at_send := -1


func begin(harness: Node, route: Node, player: Node3D) -> void:
	_harness = harness
	_player = player
	_route_name = route.name
	for child in route.get_children():
		if child is Node3D:
			_points.append(child)
	_last_position = player.global_position
	if _points.is_empty():
		_finish(false, "route %s has no checkpoints" % route.name)


func _physics_process(delta: float) -> void:
	if _busy or _index >= _points.size() or get_tree().paused:
		return
	_elapsed += delta
	_total += delta
	var target := _points[_index]
	var offset := target.global_position - _player.global_position
	var above := offset.y
	offset.y = 0.0
	var beside := offset.length() <= ARRIVE_RADIUS
	if beside and absf(above) <= ARRIVE_HEIGHT:
		_arrive(target)
		return
	var moved := _player.global_position.distance_to(_last_position)
	_stuck = 0.0 if moved > 0.2 * delta else _stuck + delta
	_last_position = _player.global_position
	if _elapsed > CHECKPOINT_TIMEOUT or _stuck > STUCK_SECONDS:
		var why := "stuck" if _stuck > STUCK_SECONDS else "timed out"
		var height := "" if absf(above) <= ARRIVE_HEIGHT else ", %.1f m %s it" % [absf(above), "below" if above > 0.0 else "above"]
		_finish(false, "%s before checkpoint %s, %.2f m away%s at %s" % [
			why, target.name, offset.length(), height, _player.global_position])
		return
	if beside:  # on another floor, or still falling: wait here
		Input.action_release(&"move_forward")
		return
	var error := _turn_towards(target.global_position)
	if absf(error) < 30.0:
		Input.action_press(&"move_forward")
	else:
		Input.action_release(&"move_forward")


## Sends one mouse-motion event towards `world_target` and returns the yaw error in degrees before it.
## Parsed input reaches the game once per rendered frame, while this runs every physics tick: at a low
## frame rate several ticks pass per frame. So it sends at most one turn per rendered frame, else the
## stacked turns overshoot and the walker spins.
func _turn_towards(world_target: Vector3) -> float:
	var forward := -_player.global_basis.z
	var wanted := world_target - _player.global_position
	var error := rad_to_deg(Vector2(forward.x, forward.z).angle_to(Vector2(wanted.x, wanted.z)))
	if Engine.get_process_frames() == _frame_at_send:
		return error
	_frame_at_send = Engine.get_process_frames()
	var event := InputEventMouseMotion.new()
	event.relative = Vector2(clampf(error * TURN_PIXELS_PER_DEGREE, -MAX_TURN_PIXELS, MAX_TURN_PIXELS), 0.0)
	event.screen_relative = event.relative  # what the player reads: unscaled by the window's stretch
	Input.parse_input_event(event)
	return error


func _arrive(point: Node3D) -> void:
	_busy = true
	Input.action_release(&"move_forward")
	var entry := {"checkpoint": String(point.name), "seconds": snappedf(_elapsed, 0.01), "ok": true}
	if point.has_meta(&"aaa_face"):
		var face: Vector3 = point.get_meta(&"aaa_face")
		for _i in 240:
			if absf(_turn_towards(face)) < 1.0:
				break
			await get_tree().physics_frame
	if point.has_meta(&"aaa_action"):
		var action: StringName = point.get_meta(&"aaa_action")
		entry["action"] = String(action)
		if not InputMap.has_action(action):  # Godot takes the press without a word, and nothing happens
			_report.append(entry.merged({"ok": false}, true))
			_finish(false, "checkpoint %s: no input action '%s'" % [point.name, action])
			return
		await _harness.tap_action(action, 0.1)
		await get_tree().create_timer(0.3).timeout
	if point.has_meta(&"aaa_expect"):
		var state: Dictionary = _harness.collect_state()
		var expect: Dictionary = point.get_meta(&"aaa_expect")
		for path: String in expect:
			var actual: Variant = _dig(state, path)
			if actual != expect[path]:
				entry["ok"] = false
				entry["failed"] = "%s is %s, expected %s" % [path, actual, expect[path]]
	_report.append(entry)
	if not entry["ok"]:
		_finish(false, "checkpoint %s: %s" % [point.name, entry["failed"]])
		return
	_index += 1
	_elapsed = 0.0
	_stuck = 0.0
	_busy = false
	if _index >= _points.size():
		_finish(true, "")


func _finish(ok: bool, reason: String) -> void:
	Input.action_release(&"move_forward")
	_index = _points.size()
	set_physics_process(false)
	finished.emit({
		"route": _route_name, "ok": ok, "reason": reason, "seconds": snappedf(_total, 0.01),
		"checkpoints": _report, "checkpoint_count": _points.size(),
	})
	queue_free()


static func _dig(state: Dictionary, path: String) -> Variant:
	var value: Variant = state
	for key in path.split("."):
		if value is Dictionary and (value as Dictionary).has(key):
			value = value[key]
		else:
			return null
	return value
