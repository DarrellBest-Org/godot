class_name AaaStateTreeValidator
## Finds what is wrong with a tree without running it. `AaaStateTree.validate` is the way in.

const Plan := preload("res://addons/aaa_ai/state_tree_plan.gd")
const Trigger := AaaStateTreeTransition.Trigger
const Choice := AaaStateTreeState.Choice


static func check(plan: AaaStateTreePlan) -> void:
	_check_settings(plan)
	if plan.problems.any(func(problem: Dictionary) -> bool: return problem["fatal"]):
		return  # the rest follows the transitions, which need their targets
	_check_never_taken(plan)
	_check_reachable(plan)
	_check_loops(plan)


static func _check_settings(plan: AaaStateTreePlan) -> void:
	var known: Dictionary[StringName, bool] = {}
	for key in plan.defaults:
		known[key] = true
	for evaluator in plan.evaluators:
		for key in evaluator.written_keys():
			known[key] = true
	for state in plan.states:
		var source := state.source
		if source.name == "" or source.name.contains("/"):
			plan.report("bad_name", state.path, "a state is named '%s'; it needs a name without '/'" % source.name)
		if state.parent >= 0:
			for other in plan.states[state.parent].children:
				if other < state.number and plan.states[other].source.name == source.name:
					plan.report("bad_name", state.path, "two states here have this name")
		if source.choice != Choice.IN_ORDER and state.children.is_empty():
			plan.report("nothing_to_choose", state.path, "chooses among its children, but has none", false)
		for i in range(state.first_task[state.depth], state.path_tasks.size()):
			for problem in state.path_tasks[i].problems():
				plan.report("bad_setting", state.path, "task %d %s" % [i - state.first_task[state.depth] + 1, problem])
		for score in state.scores:
			for problem in score.problems():
				plan.report("bad_setting", state.path, problem)
			_check_keys(plan, state, score.read_keys(), known)
		for condition in state.enter_conditions:
			_check_condition(plan, state, condition, "enter condition", known)
		for way in state.exits:
			if way.trigger == Trigger.EVENT and way.event == &"":
				plan.report("no_event", state.path, "%s waits for an event without a name" % way.label)
			if way.delay < 0.0:
				plan.report("bad_setting", state.path, "%s has a delay below 0" % way.label)
			for condition in way.conditions:
				_check_condition(plan, state, condition, way.label, known)


static func _check_condition(plan: AaaStateTreePlan, state: Plan.State, condition: AaaStateTreeCondition, where: String,
		known: Dictionary[StringName, bool]) -> void:
	for problem in condition.problems(plan.defaults):
		plan.report("bad_setting", state.path, "%s %s" % [where, problem])
	_check_keys(plan, state, condition.read_keys(), known)


static func _check_keys(plan: AaaStateTreePlan, state: Plan.State, keys: Array[StringName],
		known: Dictionary[StringName, bool]) -> void:
	for key in keys:
		if key != &"" and not known.has(key):
			plan.report("unknown_key", state.path,
					"reads '%s', which is not in the tree's blackboard and no evaluator writes" % key, false)


static func _check_never_taken(plan: AaaStateTreePlan) -> void:
	for state in plan.states:
		for way in state.exits:
			if way.trigger == Trigger.CONDITION and state.chain.has(way.target):
				plan.report("never_taken", state.path,
						"%s goes to '%s', which is always active here" % [way.label, plan.states[way.target].path], false)
			elif way.trigger <= Trigger.FINISHED and not _can_finish(plan, state):
				plan.report("never_taken", state.path, "%s waits for tasks, but there are none" % way.label, false)


static func _can_finish(plan: AaaStateTreePlan, state: Plan.State) -> bool:
	if not state.source.tasks.is_empty():
		return true
	for child in state.children:
		if _can_finish(plan, plan.states[child]):
			return true
	return false


# --- reaching every state --------------------------------------------------------------------------------------------

static func _check_reachable(plan: AaaStateTreePlan) -> void:
	var active: Dictionary[int, bool] = {}
	var chosen: Dictionary[int, bool] = {}
	_reach(plan, 0, active, chosen)
	for state in plan.states:
		if not active.has(state.number) and active.has(state.parent):  # those inside it go without saying
			plan.report("unreachable", state.path,
					"can never be active: no transition leads here and its parent always chooses another", false)


## Marks what can become active once `number` is chosen, following transitions from there.
static func _reach(plan: AaaStateTreePlan, number: int, active: Dictionary[int, bool],
		chosen: Dictionary[int, bool]) -> void:
	if chosen.has(number):
		return
	chosen[number] = true
	var state := plan.states[number]
	for around in state.chain:
		if active.has(around):
			continue
		active[around] = true
		for way in plan.states[around].exits:
			_reach(plan, way.target, active, chosen)
	for child in state.children:
		if state.source.choice != Choice.IN_ORDER and plan.states[child].source.weight <= 0.0:
			continue
		_reach(plan, child, active, chosen)
		if state.source.choice == Choice.IN_ORDER and _always_enterable(plan, child):
			break


static func _always_enterable(plan: AaaStateTreePlan, number: int) -> bool:
	var state := plan.states[number]
	if not state.enter_conditions.is_empty():
		return false
	if state.children.is_empty():
		return true
	for child in state.children:
		var source := plan.states[child].source
		var in_play := state.source.choice == Choice.IN_ORDER or (source.scores.is_empty() and source.weight > 0.0)
		if in_play and _always_enterable(plan, child):
			return true
	return false


# --- going round for ever in one tick --------------------------------------------------------------------------------

## A transition on a condition without a delay is taken at once, so a ring of them never ends if all can hold
## together. For the conditions of each such transition: suppose they hold and no others do, and follow the tree.
static func _check_loops(plan: AaaStateTreePlan) -> void:
	var tried: Dictionary[String, bool] = {}
	var reported: Dictionary[String, bool] = {}
	for way in plan.exits:
		if not _is_instant(way):
			continue
		var holding: Dictionary[String, bool] = {}
		for condition in way.conditions:
			holding[condition.signature()] = true
		var names := holding.keys()
		names.sort()
		var id := "\n".join(names)
		if tried.has(id):
			continue
		tried[id] = true
		var finished: Dictionary[int, bool] = {}
		for state in plan.states:
			if not state.children.is_empty():
				continue
			var ring := _find_ring(plan, state.number, holding, [], finished)
			if ring.is_empty():
				continue
			var members := ring.duplicate()
			members.sort()
			if reported.has(str(members)):
				continue
			reported[str(members)] = true
			ring.append(ring[0])
			var paths := " > ".join(ring.map(func(number: int) -> String: return plan.states[number].path))
			var words := " and ".join(way.conditions.map(func(c: AaaStateTreeCondition) -> String: return c.describe()))
			plan.report("endless_loop", plan.states[ring[0]].path, "goes round in one tick%s: %s"
					% [" when " + words if words != "" else "", paths])


static func _is_instant(way: Plan.Exit) -> bool:
	return way.trigger == Trigger.CONDITION and way.delay <= 0.0


static func _find_ring(plan: AaaStateTreePlan, leaf: int, holding: Dictionary[String, bool], trail: Array[int],
		finished: Dictionary[int, bool]) -> Array[int]:
	var seen_at := trail.find(leaf)
	if seen_at >= 0:
		return trail.slice(seen_at)
	if finished.has(leaf):
		return []
	trail.append(leaf)
	var from := plan.states[leaf]
	for way in from.path_exits:
		if not _is_instant(way) or from.chain.has(way.target) or not _all_hold(way.conditions, holding):
			continue
		var landings: Array[int] = []
		if _way_in_holds(plan, from, way.target, holding):
			_landings(plan, way.target, holding, landings)
		for landing in landings:
			var ring := _find_ring(plan, landing, holding, trail, finished)
			if not ring.is_empty():
				return ring
		if not landings.is_empty():
			break  # this one is taken, so those after it are not
	trail.pop_back()
	finished[leaf] = true
	return []


static func _way_in_holds(plan: AaaStateTreePlan, from: Plan.State, target: int,
		holding: Dictionary[String, bool]) -> bool:
	for around in plan.states[target].chain:
		if around != target and not from.chain.has(around) \
				and not _all_hold(plan.states[around].enter_conditions, holding):
			return false
	return true


## The innermost states that entering `number` can end in.
static func _landings(plan: AaaStateTreePlan, number: int, holding: Dictionary[String, bool], into: Array[int]) -> void:
	var state := plan.states[number]
	if not _all_hold(state.enter_conditions, holding):
		return
	if state.children.is_empty():
		into.append(number)
		return
	for child in state.children:
		var before := into.size()
		if state.source.choice == Choice.IN_ORDER or plan.states[child].source.weight > 0.0:
			_landings(plan, child, holding, into)
		if state.source.choice == Choice.IN_ORDER and into.size() > before:
			return


static func _all_hold(conditions: Array[AaaStateTreeCondition], holding: Dictionary[String, bool]) -> bool:
	for condition in conditions:
		if not holding.has(condition.signature()):
			return false
	return true
