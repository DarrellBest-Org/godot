class_name AaaStateTreeRunner
extends RefCounted
## One agent's place in an `AaaStateTree`: what it knows, which states are active, and nothing of the tree itself.
##
## `AaaStateTreeManager.add` makes and ticks these. Without a manager, call `tick(delta)` yourself.

const Status := AaaStateTreeTask.Status
const Trigger := AaaStateTreeTransition.Trigger
const Choice := AaaStateTreeState.Choice

## Transitions one agent may take in one tick. More means a ring the validator could not see.
const MOST_CHANGES := 8
## Transitions remembered for `history`.
const REMEMBERED := 16
## Forgives rounding when ticks add up to a delay.
const TIME_SLACK := 0.00001

const WHY_START := -1
const WHY_START_OVER := -2
const WHY_BETTER_SCORE := -3
const WHY_STOP := -4

## The character. Tasks may free it at any time; it is not kept alive by this.
var agent: Object
var blackboard: AaaAiBlackboard
## The blackboard's values, for quick reading.
var values: Dictionary[StringName, Variant]
## One place for each active task and each evaluator to remember something for this agent, by slot.
var memory: Array = []
## Seconds this agent has been ticked for.
var time := 0.0
## False once stopped, or once the agent is gone.
var is_running := true
## Counts changes of state, so a view knows when to look again.
var changes := 0
## Seconds between ticks; change it with `AaaStateTreeManager.set_interval`.
var interval := 0.1
## The manager's clock at the last tick.
var ticked_at := 0.0

var _plan: AaaStateTreePlan
var _leaf := -1
var _leaf_since := 0.0
var _random_state := 0
var _is_ticking := false
var _is_started := false
var _stop_asked := false
var _entered := 0  # tasks entered, counted from the root
var _task_status := PackedByteArray()
var _result := PackedByteArray()  # by depth: how that state's own tasks ended
var _result_time := PackedFloat64Array()
var _armed := PackedFloat64Array()  # by exit slot: when its delay began, or -1
var _events: Array[StringName] = []
var _events_now := 0
var _past := PackedInt32Array()  # ring of (from, to, why)
var _past_time := PackedFloat64Array()

static var _random := RandomNumberGenerator.new()


## `tree` must be able to run (`AaaStateTree.can_run`). Pass a `shared` blackboard to let several agents know the
## same things.
func _init(p_agent: Object, tree: AaaStateTree, random_seed := 0, shared: AaaAiBlackboard = null) -> void:
	agent = p_agent
	_plan = tree.plan()
	blackboard = shared if shared != null else AaaAiBlackboard.new(_plan.defaults)
	values = blackboard.values
	memory.resize(_plan.task_slots + _plan.evaluators.size())
	_task_status.resize(_plan.task_slots)
	_result.resize(_plan.depths)
	_result_time.resize(_plan.depths)
	_armed.resize(_plan.exit_slots)
	_random.seed = random_seed
	_random_state = _random.state


# --- for tasks, evaluators and game code -----------------------------------------------------------------------------

## Tells the agent that something happened. Transitions see it in its next tick only, and the first one that is taken
## uses it up. Put details on the blackboard first.
func send_event(event: StringName) -> void:
	if is_running and _events.find(event, _events_now) < 0:  # those before it belong to the tick going on now
		_events.append(event)


## A number from 0 to 1 from this agent's own seeded row. Use this, not `randf`, to keep runs repeatable.
func random() -> float:
	_random.state = _random_state
	var drawn := _random.randf()
	_random_state = _random.state
	return drawn


## Leaves all states (their tasks get `exit`) for good. Asked for during a tick, it happens as that tick ends.
func stop() -> void:
	if not is_running:
		return
	if _is_ticking:
		_stop_asked = true
		return
	is_running = false
	if not is_instance_valid(agent):
		return
	_is_ticking = true
	var from := _leaf
	if _leave(0) and _is_started:
		for i in _plan.evaluators.size():
			_plan.evaluators[i].stop(self, _plan.task_slots + i)
			if not is_instance_valid(agent):
				break
	_is_ticking = false
	_leaf = -1
	_note(from, -1, WHY_STOP)


# --- looking inside --------------------------------------------------------------------------------------------------

## Path of the innermost active state, such as "guard/search/sweep"; empty before the first tick and after `stop`.
func active_path() -> String:
	return _plan.states[_leaf].path if _leaf >= 0 else ""


## Whether this state is active, given as a name or the end of a path.
func is_in(state: String) -> bool:
	if _leaf >= 0:
		for number in _plan.states[_leaf].chain:
			var path := _plan.states[number].path
			if path == state or path.ends_with("/" + state):
				return true
	return false


## Seconds since the innermost state was entered.
func time_in_state() -> float:
	return time - _leaf_since if _leaf >= 0 else 0.0


## The last `most` changes of state, oldest first, each as {"time", "from", "to", "reason"}. Remembers `REMEMBERED`.
func history(most := REMEMBERED) -> Array[Dictionary]:
	var told: Array[Dictionary] = []
	var kept := mini(changes, REMEMBERED)
	for i in range(changes - mini(kept, maxi(most, 0)), changes):
		var at := i % REMEMBERED
		var from := _past[at * 3]
		var to := _past[at * 3 + 1]
		told.append({
			"time": _past_time[at],
			"from": _plan.states[from].path if from >= 0 else "",
			"to": _plan.states[to].path if to >= 0 else "",
			"reason": _reason(from, _past[at * 3 + 2]),
		})
	return told


func _reason(from: int, why: int) -> String:
	match why:
		WHY_START:
			return "started"
		WHY_START_OVER:
			return "finished, nothing follows: chose again from the top"
		WHY_BETTER_SCORE:
			return "another scores higher"
		WHY_STOP:
			return "stopped"
	var way := _plan.exits[why]
	var text := way.source.describe()
	return text if way.owner == from else "%s (from %s)" % [text, _plan.states[way.owner].path]


# --- a tick ----------------------------------------------------------------------------------------------------------

## Lets the agent think once, `delta` seconds after the last time. Returns false when it is done for good: stopped, or
## the agent was freed, before or during this tick.
func tick(delta: float) -> bool:
	if not is_running or _is_ticking:
		return is_running
	if not is_instance_valid(agent):
		is_running = false
		return false
	_is_ticking = true
	time += delta
	_events_now = _events.size()
	_think(delta)
	_is_ticking = false
	if _events_now == _events.size():
		if _events_now > 0:
			_events.clear()
	else:
		_events = _events.slice(_events_now)
	_events_now = 0
	if not is_instance_valid(agent):
		is_running = false
	elif _stop_asked:
		stop()
	return is_running


## True when a callback freed the agent or asked to stop: nothing more may be called in this tick.
func _is_cut_short() -> bool:
	return _stop_asked or not is_instance_valid(agent)


func _think(delta: float) -> void:
	var evaluators := _plan.evaluators
	var slot := _plan.task_slots
	if not _is_started:
		_is_started = true
		for evaluator in evaluators:
			evaluator.start(self, slot)
			slot += 1
			if _is_cut_short():
				return
		slot = _plan.task_slots
	for evaluator in evaluators:
		evaluator.update(self, slot, delta)
		slot += 1
		if _is_cut_short():
			return

	if _leaf < 0:
		_events_now = 0  # keep them until there is a state to hear them
		var first := _choose(0)
		if first >= 0:
			_change(first, 0, WHY_START)
		return

	var leaf := _plan.states[_leaf]
	var tasks := leaf.path_tasks
	for i in tasks.size():
		if _task_status[i] == Status.RUNNING:
			var status := tasks[i].tick(self, i, delta)
			if _is_cut_short():
				return
			if status != Status.RUNNING:
				_task_status[i] = status
				_finish_state(leaf, leaf.path_task_depths[i], status)

	for i in MOST_CHANGES:
		if not _take_an_exit():
			return
		if _is_cut_short():
			return
	push_warning("State tree: %d changes in one tick, going on in the next. Now in %s." % [MOST_CHANGES, active_path()])


## A task of the state at `depth` ended with `status`: works out whether that ends the state.
func _finish_state(leaf: AaaStateTreePlan.State, depth: int, status: int) -> void:
	if status == Status.SUCCEEDED \
			and _plan.states[leaf.chain[depth]].source.finish == AaaStateTreeState.Finish.ALL_TASKS:
		for i in range(leaf.first_task[depth], leaf.first_task[depth + 1]):
			if _task_status[i] != Status.SUCCEEDED:
				return
	if _result[depth] == Status.RUNNING:
		_result[depth] = status
		_result_time[depth] = time


## Makes the first change that is due. Returns whether there was one.
func _take_an_exit() -> bool:
	var leaf := _plan.states[_leaf]
	var leaf_result := _result[leaf.depth]
	var is_waiting := false  # a finished state is only waiting for its delay, so nothing else follows it
	for way in leaf.path_exits:
		var depth := way.owner_depth
		var trigger := way.trigger
		if trigger == Trigger.CONDITION:
			if leaf.chain.has(way.target):
				_armed[way.slot] = -1.0
				continue
			if not _all_hold(way.conditions):
				_armed[way.slot] = -1.0
				continue
			if way.delay > 0.0:
				if _armed[way.slot] < 0.0:
					_armed[way.slot] = time
				if time - _armed[way.slot] + TIME_SLACK < way.delay:
					continue
		elif trigger == Trigger.EVENT:
			if _armed[way.slot] < 0.0:
				if _events_now == 0 or not _has_event(way.event) or not _all_hold(way.conditions):
					continue
				if way.delay > 0.0:
					_armed[way.slot] = time
					continue
			else:
				if time - _armed[way.slot] + TIME_SLACK < way.delay:
					continue
				_armed[way.slot] = -1.0
				if not _all_hold(way.conditions):
					continue
		else:
			var result := _result[depth]
			var since := depth
			if result == Status.RUNNING:
				result = leaf_result
				since = leaf.depth
			if result == Status.RUNNING or is_waiting or not _all_hold(way.conditions) \
					or (trigger == Trigger.SUCCEEDED and result != Status.SUCCEEDED) \
					or (trigger == Trigger.FAILED and result != Status.FAILED):
				continue
			if time - _result_time[since] + TIME_SLACK < way.delay:
				is_waiting = true
				continue

		var to := _choose_way_in(leaf, way.target)
		if to < 0:
			continue
		if trigger == Trigger.EVENT and way.delay <= 0.0:
			_events[_events.find(way.event)] = &""
		if trigger <= Trigger.FINISHED:
			_result[depth] = Status.RUNNING  # it stays active when the target is inside it: do not go again
		_change(to, _plan.states[way.target].depth, way.number)
		return true

	if leaf_result != Status.RUNNING and not is_waiting:
		var again := _choose(0)
		if again >= 0:
			_change(again, 1, WHY_START_OVER)
			return true
	for number in leaf.reconsider:
		var better := _choose_better(_plan.states[number], leaf)
		if better >= 0:
			_change(better, _plan.states[number].depth + 1, WHY_BETTER_SCORE)
			return true
	return false


func _has_event(event: StringName) -> bool:
	var at := _events.find(event)
	return at >= 0 and at < _events_now


func _all_hold(conditions: Array[AaaStateTreeCondition]) -> bool:
	for condition in conditions:
		if not condition.test(self):
			return false
	return true


# --- choosing where to go ------------------------------------------------------------------------------------------

## The innermost state that going to `target` leads to, or -1 when it or a state newly entered around it refuses.
func _choose_way_in(from: AaaStateTreePlan.State, target: int) -> int:
	for around in _plan.states[target].chain:
		if around != target and not from.chain.has(around) \
				and not _all_hold(_plan.states[around].enter_conditions):
			return -1
	return _choose(target)


func _choose(number: int) -> int:
	var state := _plan.states[number]
	if not _all_hold(state.enter_conditions):
		return -1
	if state.children.is_empty():
		return number
	if state.source.choice == Choice.IN_ORDER:
		for child in state.children:
			var found := _choose(child)
			if found >= 0:
				return found
		return -1
	var wanted := PackedFloat64Array()
	for child in state.children:
		wanted.append(_score(child))
	while true:
		var pick := _heaviest(wanted) if state.source.choice == Choice.BEST_SCORE else _draw(wanted)
		if pick < 0:
			return -1
		var found := _choose(state.children[pick])
		if found >= 0:
			return found
		wanted[pick] = 0.0  # it may not be entered: try the others
	return -1


func _score(number: int) -> float:
	var state := _plan.states[number]
	var total := state.source.weight
	for score in state.scores:
		total *= score.score(self)
	return total


func _heaviest(wanted: PackedFloat64Array) -> int:
	var best := -1
	var most := 0.0
	for i in wanted.size():
		if wanted[i] > most:
			most = wanted[i]
			best = i
	return best


func _draw(wanted: PackedFloat64Array) -> int:
	var total := 0.0
	var last := -1
	for i in wanted.size():
		if wanted[i] > 0.0:
			total += wanted[i]
			last = i
	if last < 0:
		return -1
	var at := random() * total
	for i in last:
		if wanted[i] > 0.0:
			at -= wanted[i]
			if at < 0.0:
				return i
	return last


## The innermost state of a child of `state` that beats the active one by more than the margin, or -1.
func _choose_better(state: AaaStateTreePlan.State, leaf: AaaStateTreePlan.State) -> int:
	var active := leaf.chain[state.depth + 1]
	var to_beat := maxf(_score(active), 0.0) + state.source.switch_margin
	var best := -1
	for child in state.children:
		if child == active:
			continue
		var score := _score(child)
		if score > to_beat:
			var found := _choose(child)
			if found >= 0:
				best = found
				to_beat = score
	return best


# --- changing --------------------------------------------------------------------------------------------------------

## Leaves states down to what the old and new path share, at most the outer `most_kept`, and enters the rest.
func _change(to: int, most_kept: int, why: int) -> void:
	var from := _leaf
	var next := _plan.states[to]
	var kept := 0
	if from >= 0:
		var old := _plan.states[from]
		var limit := mini(mini(old.chain.size(), next.chain.size()), most_kept)
		while kept < limit and old.chain[kept] == next.chain[kept]:
			kept += 1
		if not _leave(kept):
			return
	_leaf = to
	_leaf_since = time
	_note(from, to, why)
	for depth in range(kept, next.chain.size()):
		_result[depth] = Status.RUNNING
	for i in range(_plan.states[next.chain[kept - 1]].path_exit_count if kept > 0 else 0, next.path_exit_count):
		_armed[i] = -1.0
	for i in range(next.first_task[kept], next.path_tasks.size()):
		if _is_cut_short():
			return
		_task_status[i] = Status.RUNNING
		_entered = i + 1
		next.path_tasks[i].enter(self, i)


## Exits the tasks of all active states but the outer `kept`, innermost first. Returns false when that freed the agent.
func _leave(kept: int) -> bool:
	if _leaf < 0:
		return true
	var old := _plan.states[_leaf]
	var first := old.first_task[kept]
	while _entered > first:
		_entered -= 1
		old.path_tasks[_entered].exit(self, _entered)
		memory[_entered] = null
		if not is_instance_valid(agent):
			return false
	return true


func _note(from: int, to: int, why: int) -> void:
	if _past.is_empty():
		_past.resize(REMEMBERED * 3)
		_past_time.resize(REMEMBERED)
	var at := changes % REMEMBERED
	_past[at * 3] = from
	_past[at * 3 + 1] = to
	_past[at * 3 + 2] = why
	_past_time[at] = time
	changes += 1
