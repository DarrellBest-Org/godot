class_name AaaStateTreeExampleGuard
extends Node3D
## Example agent: a guard who patrols, looks into noises, chases what it sees, searches where it lost it and goes back.
##
## Its tree has 15 states and uses only the ready-made tasks and conditions, so it can be saved as a `.tres`. The sight
## here is a stand-in (range, angle and boxes in the way), not a perception system.

const Status := AaaStateTreeTask.Status
const Choice := AaaStateTreeState.Choice
const Trigger := AaaStateTreeTransition.Trigger

const WALK_SPEED := 1.6
const RUN_SPEED := 4.2
const SIGHT_RANGE := 9.0
const SIGHT_COSINE := 0.45

var target: Node3D
var walls: Array[AABB] = []
var beat: Array[Vector3] = [Vector3.ZERO]
var run: AaaStateTreeRunner

var _goal := Vector3.ZERO
var _speed := 0.0
var _turn := 0.0
var _next_post := 0


static func build_tree() -> AaaStateTree:
	var sees := AaaStateTreeCompare.is_true(&"sees_target")
	var blind := AaaStateTreeCompare.is_false(&"sees_target")
	var near := AaaStateTreeCompare.is_true(&"is_near")
	var far := AaaStateTreeCompare.is_false(&"is_near")

	var alarmed := AaaStateTreeState.group("alarmed", [
		AaaStateTreeState.make("notice", [AaaStateTreeWait.make(0.4), AaaStateTreeCall.make(&"", &"stand")],
				[AaaStateTreeTransition.on_succeeded("chase")]),
		AaaStateTreeState.make("chase", [AaaStateTreeCall.make(&"run_to_target")],
				[AaaStateTreeTransition.when(near, "corner")]),
		AaaStateTreeState.make("corner", [AaaStateTreeCall.make(&"", &"stand")],
				[AaaStateTreeTransition.when(far, "chase", 0, 0.3)]),
	], Choice.IN_ORDER, [AaaStateTreeTransition.when(blind, "search", 0, 0.5)], [sees])
	alarmed.children[0].finish = AaaStateTreeState.Finish.ANY_TASK

	var patrol := AaaStateTreeState.group("patrol", [
		AaaStateTreeState.make("walk", [AaaStateTreeCall.make(&"walk_beat")]),
		AaaStateTreeState.make("rest", [AaaStateTreeCall.make(&"", &"stand")]),
	], Choice.BEST_SCORE)
	patrol.switch_margin = 0.3
	patrol.children[0].scores = [AaaStateTreeScore.make(&"energy")]
	patrol.children[1].scores = [AaaStateTreeScore.make(&"energy", 1.0, 0.0)]

	var search := AaaStateTreeState.group("search", [
		AaaStateTreeState.make("last_seen", [AaaStateTreeCall.make(&"run_to_goal", &"goal_last_seen")],
				[AaaStateTreeTransition.on_finished("sweep")]),
		AaaStateTreeState.make("sweep", [AaaStateTreeWait.make(2.5, 3.5), AaaStateTreeCall.make(&"", &"look_round", &"stand")],
				[AaaStateTreeTransition.on_finished("return")]),
	])
	search.children[1].finish = AaaStateTreeState.Finish.ANY_TASK

	var investigate := AaaStateTreeState.group("investigate", [
		AaaStateTreeState.make("go", [AaaStateTreeCall.make(&"walk_to_goal", &"goal_noise")],
				[AaaStateTreeTransition.on_finished("inspect")]),
		AaaStateTreeState.make("inspect", [AaaStateTreeWait.make(1.5, 2.5), AaaStateTreeCall.make(&"", &"look_round", &"stand")],
				[AaaStateTreeTransition.on_finished("return")]),
	])
	investigate.children[1].finish = AaaStateTreeState.Finish.ANY_TASK

	var going_back := AaaStateTreeState.make("return", [AaaStateTreeCall.make(&"walk_to_goal", &"goal_beat")],
			[AaaStateTreeTransition.on_finished("patrol")])

	var hears := AaaStateTreeTransition.on_event(&"noise", "investigate", 5)
	hears.conditions = [blind]
	var tree := AaaStateTree.new()
	tree.root = AaaStateTreeState.group("guard", [alarmed, patrol, search, investigate, going_back], Choice.IN_ORDER,
			[AaaStateTreeTransition.when(sees, "alarmed", 10), hears])
	tree.evaluators = [AaaStateTreeCallEvaluator.make(&"look")]
	tree.blackboard = {
		&"sees_target": false, &"is_near": false, &"last_seen": Vector3.ZERO, &"noise_at": Vector3.ZERO, &"energy": 1.0,
	}
	return tree


## Something was heard at `at`.
func hear(at: Vector3) -> void:
	run.blackboard.set_value(&"noise_at", at)
	run.send_event(&"noise")


## Moves the body, every frame; the tree only sets where to and how fast.
func advance(delta: float) -> void:
	rotation.y += _turn * delta
	if _speed <= 0.0:
		return
	var way := _goal - position
	way.y = 0.0
	if way.length_squared() > 0.0001:
		rotation.y = rotate_toward(rotation.y, atan2(way.x, way.z), 7.0 * delta)
		position += way.limit_length(_speed * delta)


# --- called by the tree ----------------------------------------------------------------------------------------------

func look(of: AaaStateTreeRunner, delta: float) -> void:
	var known := of.values
	var tiredness := 0.06 if _speed > 0.0 else -0.15
	known[&"energy"] = clampf(known[&"energy"] - tiredness * delta, 0.0, 1.0)
	var sees := false
	if is_instance_valid(target):
		var to := target.position - position
		var distance := to.length()
		sees = distance < SIGHT_RANGE and (distance < 1.0 or basis.z.dot(to) > SIGHT_COSINE * distance) and _is_clear()
		if sees:
			known[&"last_seen"] = target.position
			known[&"is_near"] = distance < 1.6
	known[&"sees_target"] = sees


func _is_clear() -> bool:
	for wall in walls:
		if wall.intersects_segment(position + Vector3.UP, target.position + Vector3.UP):
			return false
	return true


func stand(_of: AaaStateTreeRunner) -> void:
	_speed = 0.0
	_turn = 0.0


func look_round(_of: AaaStateTreeRunner) -> void:
	_speed = 0.0
	_turn = 1.6


func goal_last_seen(of: AaaStateTreeRunner) -> void:
	_goal = of.values[&"last_seen"]


func goal_noise(of: AaaStateTreeRunner) -> void:
	_goal = of.values[&"noise_at"]


func goal_beat(_of: AaaStateTreeRunner) -> void:
	_goal = beat[_next_post]


func run_to_target(of: AaaStateTreeRunner, _delta: float) -> Status:
	_goal = of.values[&"last_seen"]
	return _move(RUN_SPEED)


func run_to_goal(_of: AaaStateTreeRunner, _delta: float) -> Status:
	return _move(RUN_SPEED)


func walk_to_goal(_of: AaaStateTreeRunner, _delta: float) -> Status:
	return _move(WALK_SPEED)


func walk_beat(_of: AaaStateTreeRunner, _delta: float) -> Status:
	_goal = beat[_next_post]
	if _move(WALK_SPEED) == Status.SUCCEEDED:
		_next_post = (_next_post + 1) % beat.size()
	return Status.RUNNING


func _move(speed: float) -> Status:
	if Vector2(_goal.x - position.x, _goal.z - position.z).length_squared() < 0.04:
		_speed = 0.0
		return Status.SUCCEEDED
	_speed = speed
	return Status.RUNNING
