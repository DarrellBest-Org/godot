class_name AaaStateTreePlan
extends RefCounted
## An `AaaStateTree` laid out flat for running: states by number, targets looked up, transitions sorted, and for each
## state the full list of tasks on its path. Built once per tree, checked by `AaaStateTreeValidator`, never changed.

const Trigger := AaaStateTreeTransition.Trigger


class Exit:
	var source: AaaStateTreeTransition
	var number := 0  # among all of the tree's
	var trigger := Trigger.FINISHED
	var event: StringName
	var conditions: Array[AaaStateTreeCondition]
	var target := -1
	var priority := 0
	var delay := 0.0
	var owner := 0
	var owner_depth := 0
	var slot := 0  # where a running agent keeps this exit's timer
	var label := ""  # "transition 2 (event 'noise')", for reports


class State:
	var source: AaaStateTreeState
	var number := 0
	var parent := -1
	var depth := 0
	var path := ""
	var children := PackedInt32Array()
	var chain := PackedInt32Array()  # numbers from the root down to this state
	var enter_conditions: Array[AaaStateTreeCondition]
	var scores: Array[AaaStateTreeScore]
	var exits: Array[Exit] = []  # its own
	var path_tasks: Array[AaaStateTreeTask] = []  # of the whole chain, root first; the index is the memory slot
	var path_task_depths := PackedInt32Array()
	var first_task := PackedInt32Array()  # by depth, plus one past the end
	var path_exit_count := 0
	var path_exits: Array[Exit] = []  # of the whole chain, in the order they are tried
	var reconsider := PackedInt32Array()  # states of the chain that choose again each tick


var states: Array[State] = []
var exits: Array[Exit] = []
var evaluators: Array[AaaStateTreeEvaluator] = []
var defaults: Dictionary[StringName, Variant] = {}
var problems: Array[Dictionary] = []
var task_slots := 0  # most tasks on any one path; evaluators' memory comes after them
var exit_slots := 0
var depths := 0


func _init(tree: AaaStateTree) -> void:
	defaults = tree.blackboard
	for evaluator in tree.evaluators:
		if evaluator != null:
			evaluators.append(evaluator)
		else:
			report("empty_state", "", "has an empty evaluator")
	if tree.root == null:
		report("no_root", "", "has no root state")
		return
	_add_state(tree.root, -1, [])
	for state in states:
		_resolve_exits(state)
	for state in states:
		state.path_exits.sort_custom(_tried_before)
	AaaStateTreeValidator.check(self)


func report(code: String, path: String, message: String, fatal := true) -> void:
	problems.append({"code": code, "path": path, "message": "%s: %s" % [path if path != "" else "tree", message],
			"fatal": fatal})


## The states whose path ends in `target`.
func find(target: String) -> Array[State]:
	var found: Array[State] = []
	for state in states:
		if target != "" and (state.path == target or state.path.ends_with("/" + target)):
			found.append(state)
	return found


func _add_state(source: AaaStateTreeState, parent: int, around: Array[AaaStateTreeState]) -> void:
	var state := State.new()
	state.source = source
	state.number = states.size()
	state.parent = parent
	state.path = source.name
	if parent >= 0:
		var above := states[parent]
		state.path = above.path + "/" + source.name
		state.depth = above.depth + 1
		state.chain = above.chain.duplicate()
		state.path_tasks = above.path_tasks.duplicate()
		state.path_task_depths = above.path_task_depths.duplicate()
		state.first_task = above.first_task.duplicate()
		state.path_exit_count = above.path_exit_count
		state.path_exits = above.path_exits.duplicate()
		state.reconsider = above.reconsider.duplicate()
		above.children.append(state.number)
	else:
		state.first_task.append(0)
	state.chain.append(state.number)
	states.append(state)
	depths = maxi(depths, state.depth + 1)

	state.enter_conditions = _without_empty(state, source.enter_conditions, "enter condition")
	state.scores = _without_empty(state, source.scores, "score")
	for task: AaaStateTreeTask in _without_empty(state, source.tasks, "task"):
		state.path_tasks.append(task)
		state.path_task_depths.append(state.depth)
	state.first_task.append(state.path_tasks.size())
	task_slots = maxi(task_slots, state.path_tasks.size())
	var can_choose := source.children.any(func(child: AaaStateTreeState) -> bool: return child != null)
	if can_choose and source.choice == AaaStateTreeState.Choice.BEST_SCORE and source.switch_margin >= 0.0:
		state.reconsider.append(state.number)

	for i in source.transitions.size():
		var transition := source.transitions[i]
		if transition == null:
			report("empty_state", state.path, "transition %d is empty" % (i + 1))
			continue
		var way := Exit.new()
		way.source = transition
		way.number = exits.size()
		way.trigger = transition.trigger
		way.event = transition.event
		way.priority = transition.priority
		way.delay = transition.delay
		way.owner = state.number
		way.owner_depth = state.depth
		way.slot = state.path_exit_count
		way.label = "transition %d (%s)" % [i + 1, transition.describe()]
		way.conditions = _without_empty(state, transition.conditions, "condition in " + way.label)
		state.path_exit_count += 1
		state.exits.append(way)
		state.path_exits.append(way)
		exits.append(way)
	exit_slots = maxi(exit_slots, state.path_exit_count)

	var inside := around.duplicate()
	inside.append(source)
	for child: AaaStateTreeState in _without_empty(state, source.children, "child"):
		if child in inside:
			report("state_inside_itself", state.path, "contains '%s', which it is itself inside of" % child.name)
			continue
		_add_state(child, state.number, inside)


## Copies `items` (typed as the caller's variable is), reporting and leaving out the empty ones.
func _without_empty(state: State, items: Variant, what: String) -> Variant:
	var kept: Variant = items.duplicate()
	for i in range(kept.size() - 1, -1, -1):
		if kept[i] == null:
			report("empty_state", state.path, "%s %d is empty" % [what, i + 1])
			kept.remove_at(i)
	return kept


func _resolve_exits(state: State) -> void:
	for way in state.exits:
		var target := way.source.target
		var found := find(target)
		if found.is_empty():
			report("missing_target", state.path, "%s goes to '%s', which does not exist" % [way.label, target])
		elif found.size() > 1:
			var paths := ", ".join(found.map(func(s: State) -> String: return s.path))
			report("ambiguous_target", state.path,
					"%s goes to '%s', which could be any of %s" % [way.label, target, paths])
		else:
			way.target = found[0].number


static func _tried_before(a: Exit, b: Exit) -> bool:
	if a.priority != b.priority:
		return a.priority > b.priority
	if a.owner_depth != b.owner_depth:
		return a.owner_depth > b.owner_depth
	return a.number < b.number
