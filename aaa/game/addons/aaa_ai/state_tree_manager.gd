class_name AaaStateTreeManager
extends Node
## Ticks every agent that decides with a state tree. Put one in the scene and `add` agents to it.
##
## Agents take turns, so those with the same interval are spread evenly over the frames. After a long frame each still
## thinks only once, with the whole time as its delta. The node does not process while it has no agents.

## Seconds between two ticks of one agent, unless it is given its own.
@export_range(0.01, 5.0, 0.01, "suffix:s") var default_interval := 0.1
## Each agent's random numbers follow from this and the order of adding, or from the seed it is added with.
@export var random_seed := 0
## Tick in physics frames. Their fixed length makes a run repeat exactly.
@export var in_physics := false:
	set(value):
		in_physics = value
		_wake_or_sleep()

## Ticks done in the last step.
var last_ticks := 0

var _groups: Dictionary[float, Group] = {}
var _count := 0
var _added := 0
var _clock := 0.0
var _is_stepping := false
var _needs_sorting := false


## Agents with the same interval, taking turns.
class Group:
	var runs: Array[AaaStateTreeRunner] = []
	var next := 0
	var owed := 0.0  # ticks due, with the fraction carried over


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	_wake_or_sleep()


func _process(delta: float) -> void:
	step(delta)


func _physics_process(delta: float) -> void:
	step(delta)


## Starts `agent` on `tree` and returns its runner, or null when the tree has a fatal problem. The agent enters its
## first state when its turn comes, within one interval. It is dropped by itself once it is freed.
func add(agent: Object, tree: AaaStateTree, interval := 0.0, agent_seed := -1,
		shared: AaaAiBlackboard = null) -> AaaStateTreeRunner:
	if not tree.can_run():
		for problem in tree.plan().problems:
			if problem["fatal"]:
				push_error("State tree not started. " + problem["message"])
		return null
	var run := AaaStateTreeRunner.new(agent, tree, agent_seed if agent_seed >= 0 else hash([random_seed, _added]), shared)
	_added += 1
	run.interval = _tidy(interval if interval > 0.0 else default_interval)
	run.ticked_at = _clock
	_group(run.interval).runs.append(run)
	_count += 1
	_wake_or_sleep()
	return run


## Stops `run`; its tasks get `exit`.
func remove(run: AaaStateTreeRunner) -> void:
	run.stop()
	_sort_out()


## Lets one agent think more or less often, for example less when far away. Kept to steps of 0.01 s.
func set_interval(run: AaaStateTreeRunner, interval: float) -> void:
	interval = _tidy(interval)
	if run.interval != interval:
		run.interval = interval
		_sort_out()


func agent_count() -> int:
	return _count


## Moves time on by `delta` and ticks whoever is due. The node calls this itself.
func step(delta: float) -> void:
	_clock += delta
	last_ticks = 0
	_is_stepping = true
	for group: Group in _groups.values():
		var runs := group.runs
		var size := runs.size()
		if size == 0:
			continue
		group.owed += size * delta / runs[0].interval if runs[0].interval > 0.0 else float(size)
		var due := int(group.owed + AaaStateTreeRunner.TIME_SLACK)
		group.owed = maxf(group.owed - due, 0.0)
		due = mini(due, size)
		var looked_at := 0
		while due > 0 and looked_at < size:
			if group.next >= size:
				group.next = 0
			var run := runs[group.next]
			group.next += 1
			looked_at += 1
			if run.tick(_clock - run.ticked_at):
				due -= 1
				last_ticks += 1
			else:
				_needs_sorting = true  # it is done, which uses up nobody's turn
			run.ticked_at = _clock
	_is_stepping = false
	if _needs_sorting:
		_sort_out()


## Drops agents that are done and moves those with a new interval, keeping everyone else's turn.
func _sort_out() -> void:
	_needs_sorting = _is_stepping
	if _is_stepping:
		return  # the lists are in use; `step` calls this when it is through
	for key: float in _groups.keys():
		var group := _groups[key]
		var kept: Array[AaaStateTreeRunner] = []
		var next := 0
		for i in group.runs.size():
			var run := group.runs[i]
			if not run.is_running:
				_count -= 1
			elif run.interval != key:
				_group(run.interval).runs.append(run)
			else:
				if i < group.next:
					next += 1
				kept.append(run)
		group.runs = kept
		group.next = next
		if kept.is_empty():
			_groups.erase(key)
	_wake_or_sleep()


func _group(interval: float) -> Group:
	if not _groups.has(interval):
		_groups[interval] = Group.new()
	return _groups[interval]


func _wake_or_sleep() -> void:
	set_process(_count > 0 and not in_physics)
	set_physics_process(_count > 0 and in_physics)


static func _tidy(interval: float) -> float:
	return maxf(snappedf(interval, 0.01), 0.01)
