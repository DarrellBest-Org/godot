extends SceneTree
## Headless verification of the state trees in `addons/aaa_ai/`, for `tests/test_state_tree.py`:
##
##     godot --headless --path game --script res://addons/aaa_ai/state_tree_check.gd -- <work dir>
##
## Prints one JSON line "BUILD STATE_TREE {json}".

const Status := AaaStateTreeTask.Status
const State := preload("res://addons/aaa_ai/state_tree_state.gd")
const Way := preload("res://addons/aaa_ai/state_tree_transition.gd")
const Compare := preload("res://addons/aaa_ai/state_tree_compare.gd")
const Guard := preload("res://addons/aaa_ai/state_tree_example_guard.gd")

const TICK := 0.1
const FRAME := 1.0 / 60.0


## Test agent: writes down what its tasks are told.
class Agent:
	extends Node
	var told: Array[String] = []
	var victim: Object


## Ends with `ends_as` in its `after`-th tick (0: never), or does `deed` in the callback named by `at`.
class Probe:
	extends AaaStateTreeTask
	var name := ""
	var after := 0
	var ends_as := Status.SUCCEEDED
	var at := ""
	var deed := ""

	static func make(p_name: String, p_after := 0, p_ends_as := Status.SUCCEEDED) -> Probe:
		var made := Probe.new()
		made.name = p_name
		made.after = p_after
		made.ends_as = p_ends_as
		return made

	static func acting(p_name: String, p_at: String, p_deed: String) -> Probe:
		var made := make(p_name)
		made.at = p_at
		made.deed = p_deed
		return made

	func enter(run: AaaStateTreeRunner, slot: int) -> void:
		run.memory[slot] = 0
		(run.agent as Agent).told.append("+" + name)
		_act(run, "enter")

	func tick(run: AaaStateTreeRunner, slot: int, _delta: float) -> Status:
		run.memory[slot] += 1
		var ended: bool = after > 0 and run.memory[slot] >= after
		_act(run, "tick")
		return ends_as if ended else Status.RUNNING

	func exit(run: AaaStateTreeRunner, _slot: int) -> void:
		(run.agent as Agent).told.append("-" + name)
		_act(run, "exit")

	func _act(run: AaaStateTreeRunner, now: String) -> void:
		if now != at:
			return
		match deed:
			"free_self":
				run.agent.free()
			"queue_free_self":
				(run.agent as Agent).queue_free()
			"free_victim":
				if is_instance_valid((run.agent as Agent).victim):
					(run.agent as Agent).victim.free()
			"stop":
				run.stop()
			"send":
				run.send_event(&"told")


## Always holds, and nothing tells the validator so.
class Always:
	extends AaaStateTreeCondition


## Frees its agent while the blackboard is being filled.
class DeadlySense:
	extends AaaStateTreeEvaluator

	func update(run: AaaStateTreeRunner, _slot: int, _delta: float) -> void:
		run.agent.free()


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: state_tree_check.gd -- <work dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	await _check_freed()
	var objects_before := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var freed := await _check_freed()
	freed["objects_leaked"] = int(Performance.get_monitor(Performance.OBJECT_COUNT)) - objects_before
	var report := {
		"transitions": _check_transitions(),
		"order": _check_order(),
		"tasks": _check_tasks(),
		"choice": _check_choice(),
		"compare": _check_compare(),
		"freed": freed,
		"manager": await _check_manager(),
		"bad_trees": _check_bad_trees(),
		"reload": _check_reload(args[0]),
		"determinism": _check_determinism(),
		"memory": _check_memory(),
		"cost": {"100": _measure(100), "1000": _measure(1000)},
	}
	print("BUILD STATE_TREE " + JSON.stringify(report))
	await process_frame
	quit(0)


# --- helpers ---------------------------------------------------------------------------------------------------------

func _tree(children: Array[AaaStateTreeState], transitions: Array[AaaStateTreeTransition] = [],
		values: Dictionary[StringName, Variant] = {}) -> AaaStateTree:
	var tree := AaaStateTree.new()
	tree.root = State.group("top", children, State.Choice.IN_ORDER, transitions)
	tree.blackboard = values
	return tree


func _start(tree: AaaStateTree, agent_seed := 0) -> AaaStateTreeRunner:
	var problems := tree.validate().filter(func(p: Dictionary) -> bool: return p["fatal"])
	if not problems.is_empty():
		push_error("the check's own tree is bad: %s" % [problems])
	return AaaStateTreeRunner.new(Agent.new(), tree, agent_seed)


## Ticks `run` until it is in `state` and returns how many ticks that took, or -1 after 50.
func _ticks_until(run: AaaStateTreeRunner, state: String) -> int:
	for i in 51:
		if run.is_in(state):
			return i
		run.tick(TICK)
	return -1


func _tick(run: AaaStateTreeRunner, times: int) -> String:
	for i in times:
		run.tick(TICK)
	return run.active_path()


func _done(run: AaaStateTreeRunner) -> void:
	if is_instance_valid(run.agent):
		run.agent.free()


func _last_reason(run: AaaStateTreeRunner) -> String:
	return run.history(1)[0]["reason"]


# --- behaviour -------------------------------------------------------------------------------------------------------

func _check_transitions() -> Dictionary:
	var out := {}
	# On completion: each ending with a transition for each. Entered in tick 1, ended in tick 2 of the task = tick 3.
	for case: Array in [["succeeded", Status.SUCCEEDED, Way.Trigger.SUCCEEDED], ["failed", Status.FAILED, Way.Trigger.FAILED],
			["finished_ok", Status.SUCCEEDED, Way.Trigger.FINISHED], ["finished_bad", Status.FAILED, Way.Trigger.FINISHED]]:
		var other: Way.Trigger = Way.Trigger.FAILED if case[1] == Status.SUCCEEDED else Way.Trigger.SUCCEEDED
		var run := _start(_tree([
			State.make("work", [Probe.make("work", 2, case[1])], [Way.make(other, "wrong"), Way.make(case[2], "next")]),
			State.make("next"), State.make("wrong"),
		]))
		out[case[0]] = {"ticks": _ticks_until(run, "next"), "reason": _last_reason(run)}
		_done(run)

	# On an event: only the named one, seen by one tick, used once.
	var hop := _start(_tree([State.make("a", [], [Way.on_event(&"go", "b")]), State.make("b", [], [Way.on_event(&"go", "a")])]))
	hop.send_event(&"go")  # before the first tick: kept until there is a state
	var first := _tick(hop, 1)
	var early := _tick(hop, 1)
	hop.send_event(&"other")
	var other := _tick(hop, 1)
	hop.send_event(&"go")
	hop.send_event(&"go")
	var used_once := _tick(hop, 1)
	out["event"] = {"first": first, "early": early, "other": other, "used_once": used_once, "later": _tick(hop, 3),
			"reason": _last_reason(hop)}
	_done(hop)

	# On a condition, from the state around; not again while there.
	var alert := _start(_tree([State.make("calm"), State.make("alert", [Probe.make("alert")], [], [])],
			[Way.when(Compare.make(&"noise", Compare.Op.GREATER, 0.5), "alert")], {&"noise": 0.0}))
	var quiet := _tick(alert, 3)
	alert.blackboard.set_value(&"noise", 1)
	out["condition"] = {"quiet": quiet, "loud": _tick(alert, 5), "changes": alert.changes, "reason": _last_reason(alert)}
	_done(alert)

	# A finished state that nothing follows starts again from the top, without leaving the top itself.
	var again := _tree([State.make("work", [Probe.make("work", 1)])])
	again.root.tasks = [Probe.make("top")]
	var over := _start(again)
	_tick(over, 3)
	out["start_over"] = {"told": (over.agent as Agent).told.duplicate(), "reason": _last_reason(over)}
	_done(over)

	# The states around a finished one may answer for it.
	var nested := _start(_tree([
		State.group("job", [State.make("step", [Probe.make("step", 1)])], State.Choice.IN_ORDER, [Way.on_succeeded("next")]),
		State.make("next"),
	]))
	out["answered_above"] = {"ticks": _ticks_until(nested, "next"), "reason": _last_reason(nested)}
	_done(nested)

	# A state's own task ending leads inside it: once, not in every tick.
	var inside := State.group("job", [State.make("one"), State.make("two")], State.Choice.IN_ORDER, [Way.on_succeeded("two")])
	inside.tasks = [Probe.make("job", 1)]
	var within := _start(_tree([inside]))
	out["leads_inside"] = {"state": _tick(within, 6), "changes": within.changes, "told": (within.agent as Agent).told.duplicate()}
	_done(within)

	# Delays. The condition must hold throughout; an event is remembered; a completion waits.
	var slow := _start(_tree([State.make("a", [], [Way.when(Compare.is_true(&"on"), "b", 0, 0.5)]), State.make("b")], [],
			{&"on": false}))
	_tick(slow, 1)
	slow.blackboard.set_value(&"on", true)
	var held_4 := _tick(slow, 4)
	slow.blackboard.set_value(&"on", false)
	_tick(slow, 1)
	slow.blackboard.set_value(&"on", true)
	out["delay_condition"] = {"after_4": held_4, "ticks_after_break": _ticks_until(slow, "b"), "reason": _last_reason(slow)}
	_done(slow)
	var late := _start(_tree([State.make("a", [], [Way.on_event(&"go", "b", 0, 0.3)]), State.make("b")]))
	_tick(late, 1)
	late.send_event(&"go")
	out["delay_event"] = {"ticks": _ticks_until(late, "b"), "reason": _last_reason(late)}
	_done(late)
	var pause := _start(_tree([State.group("job", [
		State.make("a", [Probe.make("a", 1)], [Way.on_finished("b", 0, 0.3)]), State.make("b"),
	], State.Choice.IN_ORDER, [Way.on_finished("c")]), State.make("c")]))
	_tick(pause, 1)
	out["delay_finished"] = {"ticks": _ticks_until(pause, "b"), "went_to_c": pause.is_in("c")}
	_done(pause)
	# A delayed way at the top counts afresh after it has been used.
	var rearm := _start(_tree([State.make("a"), State.make("b", [Probe.make("b", 2)])],
			[Way.when(Compare.is_true(&"on"), "b", 0, 0.3)], {&"on": true}))
	var visits: Array[int] = []
	for i in 14:
		rearm.tick(TICK)
		if rearm.is_in("b") and rearm.time_in_state() == 0.0:
			visits.append(i)
	out["delay_again"] = visits
	_done(rearm)

	# A ring only the running tree shows is cut off (with a warning), and a tree nothing can be entered in waits.
	var ring := _start(_tree([State.make("a", [], [Way.when(Always.new(), "b")]), State.make("b", [], [Way.when(Always.new(), "a")])]))
	_tick(ring, 2)
	out["ring_cut_off"] = ring.changes  # the start and the most one tick allows
	_done(ring)
	var shut := _start(_tree([State.make("a", [], [], [Compare.is_true(&"on")])], [], {&"on": false}))
	var closed := _tick(shut, 3)
	shut.blackboard.set_value(&"on", true)
	out["waits_to_start"] = [closed, _tick(shut, 1)]
	_done(shut)
	return out


## Which of several open transitions is taken.
func _check_order() -> Dictionary:
	var out := {}
	var on := Compare.is_true(&"on")
	var cases := {
		"first_listed": [[Way.when(on, "x"), Way.when(on, "y")], []],
		"priority": [[Way.when(on, "x"), Way.when(on, "y", 1)], []],
		"deepest": [[Way.when(on, "x")], [Way.when(on, "y")]],
		"priority_above": [[Way.when(on, "x")], [Way.when(on, "y", 1)]],
		"refused": [[Way.when(on, "closed", 9), Way.when(on, "y")], []],
	}
	for key: String in cases:
		var own: Array[AaaStateTreeTransition] = []
		own.assign(cases[key][0])
		var above: Array[AaaStateTreeTransition] = []
		above.assign(cases[key][1])
		var run := _start(_tree([State.make("a", [], own), State.make("x"), State.make("y"),
				State.make("closed", [], [], [Compare.is_true(&"off")])], above, {&"on": false, &"off": false}))
		_tick(run, 1)
		run.blackboard.set_value(&"on", true)
		out[key] = _tick(run, 1)
		_done(run)
	# An event of low priority against a finished task of high priority, in one tick.
	var mixed := _start(_tree([State.make("a", [Probe.make("a", 1)], [Way.on_event(&"go", "x"), Way.on_finished("y", 1)]),
			State.make("x"), State.make("y")]))
	_tick(mixed, 1)
	mixed.send_event(&"go")
	out["across_kinds"] = _tick(mixed, 1)
	_done(mixed)
	return out


func _check_tasks() -> Dictionary:
	var out := {}
	# Tasks around and inside; only what changes is left and entered, inside first out, outside first in.
	var tree := _tree([
		State.group("job", [State.make("a", [Probe.make("a1"), Probe.make("a2")], [Way.on_event(&"go", "b")]),
				State.make("b", [Probe.make("b")], [Way.on_event(&"go", "job")])]),
	])
	tree.root.children[0].tasks = [Probe.make("job")]
	var run := _start(tree)
	_tick(run, 1)
	run.send_event(&"go")
	_tick(run, 1)
	run.send_event(&"go")
	_tick(run, 1)
	run.stop()
	out["order"] = (run.agent as Agent).told.duplicate()
	out["stopped"] = {"running": run.is_running, "path": run.active_path(), "ticks": run.tick(TICK),
			"memory_empty": run.memory.all(func(v: Variant) -> bool: return v == null)}
	_done(run)
	# When a state with several tasks is finished.
	for finish: State.Finish in [State.Finish.ALL_TASKS, State.Finish.ANY_TASK]:
		for bad: bool in [false, true]:
			var both := State.make("both", [Probe.make("slow", 5), Probe.make("quick", 2, Status.FAILED if bad else Status.SUCCEEDED)],
					[Way.on_succeeded("good"), Way.on_failed("bad")])
			both.finish = finish
			var pair := _start(_tree([both, State.make("good"), State.make("bad")]))
			_tick(pair, 1)
			var ticks := 0
			while pair.is_in("both") and ticks < 20:
				ticks += 1
				pair.tick(TICK)
			out["%s_%s" % ["any" if finish == State.Finish.ANY_TASK else "all", "bad" if bad else "good"]] = \
					[ticks, pair.active_path()]
			_done(pair)
	# An event sent by a task inside a tick is seen in the next one.
	var talk := _start(_tree([State.make("a", [Probe.acting("a", "enter", "send")], [Way.on_event(&"told", "b")]), State.make("b")]))
	out["event_from_task"] = [_tick(talk, 1), _tick(talk, 1)]
	_done(talk)
	return out


func _check_choice() -> Dictionary:
	var out := {}
	var values: Dictionary[StringName, Variant] = {&"hunger": 0.2, &"fear": 0.5, &"door": true, &"on": false}
	var eat := State.make("eat")
	eat.scores = [AaaStateTreeScore.make(&"hunger")]
	var hide := State.make("hide", [], [], [Compare.is_true(&"door")])
	hide.scores = [AaaStateTreeScore.make(&"fear")]
	var idle := State.make("idle")
	idle.weight = 0.1
	var wish := State.group("wish", [eat, hide, idle], State.Choice.BEST_SCORE)
	var tree := _tree([wish])
	tree.blackboard = values
	var pick := func(changed: Dictionary, choice: State.Choice, agent_seed: int) -> String:
		wish.choice = choice
		var run := _start(tree, agent_seed)
		for key: StringName in changed:
			run.blackboard.set_value(key, changed[key])
		run.tick(TICK)
		var path := run.active_path()
		_done(run)
		return path.get_file()
	out["best"] = pick.call({}, State.Choice.BEST_SCORE, 0)
	out["other_best"] = pick.call({&"hunger": 0.9}, State.Choice.BEST_SCORE, 0)
	out["best_refused"] = pick.call({&"door": false}, State.Choice.BEST_SCORE, 0)
	out["nothing_wanted"] = pick.call({&"hunger": 0.0, &"fear": 0.0}, State.Choice.BEST_SCORE, 0)
	out["in_order"] = pick.call({}, State.Choice.IN_ORDER, 0)
	var counts := {"eat": 0, "hide": 0, "idle": 0}
	for i in 2000:
		counts[pick.call({}, State.Choice.RANDOM_BY_SCORE, i)] += 1
	out["random_shares"] = counts
	# Looking again: only when another wins by more than the margin.
	wish.choice = State.Choice.BEST_SCORE
	for margin: float in [-1.0, 0.2]:
		wish.switch_margin = margin
		var run := _start(tree)
		_tick(run, 1)
		run.blackboard.set_value(&"hunger", 0.65)
		var little := _tick(run, 2).get_file()
		run.blackboard.set_value(&"hunger", 0.95)
		out["margin" if margin > 0.0 else "no_margin"] = [little, _tick(run, 2).get_file(), run.changes, _last_reason(run)]
		_done(run)
	# A scored state whose children were taken out stays active and keeps its task.
	var alone := State.group("alone", [], State.Choice.BEST_SCORE)
	alone.switch_margin = 0.0
	alone.tasks = [Probe.make("alone")]
	var childless := _start(_tree([alone]))
	out["childless"] = {"path": _tick(childless, 5), "changes": childless.changes, "told": (childless.agent as Agent).told}
	_done(childless)
	return out


func _check_compare() -> Dictionary:
	var run := _start(_tree([State.make("a")]))
	var gone := Node.new()
	run.values.merge({&"i": 2, &"f": 2.0, &"s": "x", &"n": null, &"gone": gone, &"here": run.agent})
	gone.free()
	var ask := func(key: StringName, op: Compare.Op, value: Variant) -> bool: return Compare.make(key, op, value).test(run)
	var out := {
		"int_float": ask.call(&"i", Compare.Op.EQUAL, 2.0) and ask.call(&"f", Compare.Op.LESS_OR_EQUAL, 2)
				and not ask.call(&"f", Compare.Op.LESS, 2) and ask.call(&"i", Compare.Op.GREATER, 1.5)
				and ask.call(&"i", Compare.Op.GREATER_OR_EQUAL, 2),
		"other_type": not ask.call(&"s", Compare.Op.LESS, 3) and not ask.call(&"s", Compare.Op.EQUAL, 3)
				and ask.call(&"s", Compare.Op.NOT_EQUAL, 3),
		"missing": not ask.call(&"nope", Compare.Op.GREATER, 0) and ask.call(&"nope", Compare.Op.IS_NOT_SET, null),
		"freed_is_not_set": ask.call(&"gone", Compare.Op.IS_NOT_SET, null) and not ask.call(&"gone", Compare.Op.IS_SET, null)
				and run.blackboard.get_object(&"gone") == null,
		"object_is_set": ask.call(&"here", Compare.Op.IS_SET, null) and run.blackboard.get_object(&"here") == run.agent,
	}
	_done(run)
	return out


# --- agents that go away ---------------------------------------------------------------------------------------------

func _check_freed() -> Dictionary:
	var out := {}
	for deed: String in ["free_self", "queue_free_self", "stop"]:
		for at: String in ["enter", "tick", "exit"]:
			var tree := _tree([
				State.make("a", [Probe.make("a0"), Probe.acting("a", at, deed), Probe.make("a2")], [Way.on_event(&"go", "b")]),
				State.make("b", [Probe.make("b")]),
			])
			var manager := AaaStateTreeManager.new()
			root.add_child(manager)
			var agent := Agent.new()
			root.add_child(agent)
			var told := agent.told  # outlives the agent
			var run := manager.add(agent, tree)
			for i in 2:
				manager.step(TICK)
			run.send_event(&"go")
			manager.step(TICK)
			await process_frame
			for i in 3:
				manager.step(TICK)
			out["%s_in_%s" % [deed, at]] = {"alive": is_instance_valid(agent), "running": run.is_running,
					"told": " ".join(told), "left": manager.agent_count(), "asleep": not manager.is_processing()}
			if is_instance_valid(agent):
				agent.free()
			manager.free()

	_check_freed_by_others(out)
	return out


## Freed by an evaluator, and freed by another agent whose turn is before or after, in the same step.
func _check_freed_by_others(out: Dictionary) -> void:
	var deadly := _tree([State.make("a")])
	deadly.evaluators = [DeadlySense.new()]
	var sensed := _start(deadly)
	out["free_in_evaluator"] = [sensed.tick(TICK), sensed.is_running]
	for killer_first: bool in [true, false]:
		var manager := AaaStateTreeManager.new()
		root.add_child(manager)
		var killer := Agent.new()
		var victim := Agent.new()
		var bystander := Agent.new()
		killer.victim = victim
		var plain := _tree([State.make("a", [Probe.make("a")])])
		var kills := _tree([State.make("k", [Probe.acting("k", "tick", "free_victim")])])
		if killer_first:
			manager.add(killer, kills)
		manager.add(victim, plain)
		if not killer_first:
			manager.add(killer, kills)
		var calm := manager.add(bystander, plain)
		for i in 5:
			manager.step(TICK)
		out["killed_by_" + ("earlier" if killer_first else "later")] = {"left": manager.agent_count(),
				"bystander_time": snappedf(calm.time, 0.001)}
		killer.free()
		bystander.free()
		manager.free()


func _check_manager() -> Dictionary:
	var out := {}
	var manager := AaaStateTreeManager.new()
	root.add_child(manager)
	out["asleep_when_new"] = not manager.is_processing()
	var tree := _tree([State.make("a", [Probe.make("a")])])
	var agents: Array[Agent] = []
	var runs: Array[AaaStateTreeRunner] = []
	for i in 100:
		agents.append(Agent.new())
		runs.append(manager.add(agents[i], tree))
	out["awake"] = manager.is_processing()
	# Spread: 100 agents at 10 Hz over 60 frames a second is 16 or 17 a frame.
	var least := 1000
	var most := 0
	for i in 600:
		manager.step(FRAME)
		least = mini(least, manager.last_ticks)
		most = maxi(most, manager.last_ticks)
	out["ticks_per_frame"] = [least, most]
	var times := runs.map(func(r: AaaStateTreeRunner) -> float: return r.time)
	out["agent_seconds"] = [snappedf(times.min(), 0.001), snappedf(times.max(), 0.001)]
	manager.step(3.0)
	out["after_long_frame"] = manager.last_ticks
	# Half of them at 2 Hz.
	for i in 50:
		manager.set_interval(runs[i], 0.5)
	var total := 0
	for i in 600:
		manager.step(FRAME)
		total += manager.last_ticks
	out["ticks_mixed"] = total  # 50 x 10 x 10 s + 50 x 2 x 10 s
	manager.in_physics = true
	out["in_physics"] = manager.is_physics_processing() and not manager.is_processing()
	manager.in_physics = false
	for i in 100:
		if i % 2 == 0:
			agents[i].free()
		else:
			manager.remove(runs[i])
	for i in 60:
		manager.step(FRAME)
	out["left"] = manager.agent_count()
	out["asleep_again"] = not manager.is_processing()
	for i in range(1, 100, 2):
		agents[i].free()
	# It ticks by itself, too.
	var alone := Agent.new()
	var run := manager.add(alone, tree, 0.01)
	var give_up := Time.get_ticks_msec() + 5000
	while run.active_path() == "" and Time.get_ticks_msec() < give_up:
		await process_frame
	out["ticks_by_itself"] = run.active_path()
	alone.free()
	manager.free()
	return out


# --- bad trees -------------------------------------------------------------------------------------------------------

func _check_bad_trees() -> Dictionary:
	var on := Compare.is_true(&"on")
	var off := Compare.is_false(&"on")
	var flags: Dictionary[StringName, Variant] = {&"on": false, &"n": 1.0}
	var itself := State.make("itself")
	itself.children = [itself]
	var not_scored := State.group("pick", [State.make("never"), State.make("ok")], State.Choice.BEST_SCORE)
	not_scored.children[0].weight = 0.0
	var trees := {
		"good": _tree([State.make("a", [Probe.make("a", 1)], [Way.when(on, "b")]), State.make("b", [], [Way.when(off, "a")])], [], flags),
		"no_root": AaaStateTree.new(),
		"missing_target": _tree([State.group("job", [State.make("a", [Probe.make("a")], [Way.on_finished("nowhere")])])]),
		"no_target": _tree([State.make("a", [Probe.make("a")], [Way.on_finished("")])]),
		"ambiguous_target": _tree([State.group("p", [State.make("a")]), State.group("q", [State.make("a")])],
				[Way.on_event(&"go", "a")]),
		"empty_state": _tree([State.make("a"), null]),
		"same_name": _tree([State.make("a", [], [], [on]), State.make("a")], [], flags),
		"no_name": _tree([State.make("")]),
		"itself": _tree([itself]),
		"no_event": _tree([State.make("a", [], [Way.on_event(&"", "a")])]),
		"wait_backwards": _tree([State.make("a", [_bad_wait()])]),
		"wrong_type": _tree([State.make("a", [], [], [Compare.make(&"n", Compare.Op.LESS, "x")]), State.make("b")], [], flags),
		"loop_always": _tree([State.make("a", [], [Way.make(Way.Trigger.CONDITION, "b")]),
				State.make("b", [], [Way.make(Way.Trigger.CONDITION, "a")])]),
		"loop_when_on": _tree([State.group("job", [State.make("a", [], [Way.when(on, "b")]),
				State.make("b", [], [Way.make(Way.Trigger.CONDITION, "c")])]), State.make("c", [], [Way.when(Compare.is_true(&"on"), "a")])],
				[], flags),
		"no_loop_with_delay": _tree([State.make("a", [], [Way.when(on, "b")]), State.make("b", [], [Way.when(on, "a", 0, 0.1)])],
				[], flags),
		"unreachable": _tree([State.make("a"), State.group("lost", [State.make("inner")])]),
		"never_chosen": _tree([not_scored]),
		"never_taken": _tree([State.make("a", [], [Way.on_finished("b")]), State.make("b", [], [Way.when(on, "top")])], [], flags),
		"nothing_to_choose": _tree([State.group("alone", [], State.Choice.BEST_SCORE)]),
		"unknown_key": _tree([State.make("a", [], [], [Compare.is_true(&"onn")]), State.make("b")], [], flags),
	}
	var out := {}
	for key: String in trees:
		var tree: AaaStateTree = trees[key]
		var problems := tree.validate()
		out[key] = {"can_run": tree.can_run(), "codes": problems.map(func(p: Dictionary) -> String: return p["code"]),
				"messages": problems.map(func(p: Dictionary) -> String: return p["message"])}
	itself.children = []  # it held itself in memory
	return out


func _bad_wait() -> AaaStateTreeWait:
	var wait := AaaStateTreeWait.new()
	wait.least = 3.0
	return wait


# --- repeatable, on disk, over time ----------------------------------------------------------------------------------

## Guards on one tree with things happening to them, the same for the same `world_seed`.
class Crowd:
	var manager := AaaStateTreeManager.new()
	var guards: Array[AaaStateTreeExampleGuard] = []
	var targets: Array[Node3D] = []
	var time := 0.0

	func _init(parent: Node, tree: AaaStateTree, count: int, world_seed: int) -> void:
		manager.random_seed = world_seed
		parent.add_child(manager)
		for i in count:
			var guard := AaaStateTreeExampleGuard.new()
			var target := Node3D.new()
			guard.target = target
			guard.beat = [Vector3(0, 0, 0), Vector3(6, 0, 0), Vector3(6, 0, 6)]
			guard.walls = [AABB(Vector3(2, 0, 3), Vector3(0.3, 2, 3)), AABB(Vector3(-4, 0, -4), Vector3(3, 2, 0.3))]
			parent.add_child(guard)
			parent.add_child(target)
			guard.run = manager.add(guard, tree)
			guards.append(guard)
			targets.append(target)
		_move_world(0.0)

	## Everything but the trees: bodies walk, targets come by every 20 s, something falls over every 15 s.
	func _move_world(delta: float) -> void:
		var frame := roundi(time * 60.0)
		for i in guards.size():
			var at := time + i * 0.37
			targets[i].position = Vector3(sin(at * 0.4) * 8.0, 0.0, 4.0 if fmod(at, 20.0) < 8.0 else 60.0)
			guards[i].advance(delta)
			if (frame + i * 7) % 900 == 899:
				guards[i].hear(Vector3(3.0, 0.0, -3.0))

	## One frame. Returns the microseconds the trees took.
	func step(delta: float) -> int:
		time += delta
		_move_world(delta)
		var start := Time.get_ticks_usec()
		manager.step(delta)
		return Time.get_ticks_usec() - start

	func fingerprint() -> int:
		return hash(guards.map(func(g: AaaStateTreeExampleGuard) -> Array:
			var known := g.run.values
			return [g.run.history(), g.position, known[&"energy"], known[&"last_seen"], known[&"sees_target"], g.run.random()]))

	func free_all() -> void:
		for i in guards.size():
			guards[i].free()
			targets[i].free()
		manager.free()


func _play(tree: AaaStateTree, world_seed: int) -> int:
	var crowd := Crowd.new(root, tree, 20, world_seed)
	for i in 3600:
		crowd.step(FRAME)
	var result := crowd.fingerprint()
	crowd.free_all()
	return result


func _check_determinism() -> Dictionary:
	var tree := Guard.build_tree()
	var first := _play(tree, 5)
	return {"same_seed": first == _play(tree, 5), "same_new_tree": first == _play(Guard.build_tree(), 5),
			"other_seed_differs": first != _play(tree, 6)}


func _check_reload(work_dir: String) -> Dictionary:
	var tree := Guard.build_tree()
	var path := work_dir.path_join("guard.tres")
	var saved := ResourceSaver.save(tree, path)
	var loaded := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE_DEEP) as AaaStateTree
	var again := work_dir.path_join("guard_again.tres")
	ResourceSaver.save(loaded, again)
	return {"saved": saved == OK, "is_another": loaded != tree and loaded.root != tree.root,
			"problems": tree.validate() + loaded.validate(), "states": loaded.plan().states.size(),
			"same_paths": tree.plan().states.map(_path_of) == loaded.plan().states.map(_path_of),
			"same_decisions": _play(tree, 3) == _play(loaded, 3)}


func _path_of(state: AaaStateTreePlan.State) -> String:
	return state.path


## Static memory before and after 10,000 ticks of each of 50 busy agents.
func _check_memory() -> Dictionary:
	var tree := Guard.build_tree()
	tree.can_run()
	var bare: Array[AaaStateTreeRunner] = []
	bare.resize(1000)
	var anyone := Node.new()
	var before := OS.get_static_memory_usage()
	for i in 1000:
		bare[i] = AaaStateTreeRunner.new(anyone, tree, i)
		bare[i]._note(-1, 0, AaaStateTreeRunner.WHY_START)  # with room for its history
	var each := (OS.get_static_memory_usage() - before) / 1000.0
	bare.clear()
	anyone.free()

	var crowd := Crowd.new(root, tree, 50, 1)
	var objects := 0
	var changes := 0
	var marks: Array[int] = []
	for i in 12001:
		if i >= 2000 and (i - 2000) % 2500 == 0:
			if i == 2000:
				objects = int(Performance.get_monitor(Performance.OBJECT_COUNT))
				changes = _changes_of(crowd)
			marks.append(OS.get_static_memory_usage())
		crowd.step(TICK)
	var out := {"bytes_per_agent": each, "ticks": 10000, "agents": 50, "changes": _changes_of(crowd) - changes,
			"marks": marks.map(func(m: int) -> int: return m - marks[0]),
			"objects_grown": int(Performance.get_monitor(Performance.OBJECT_COUNT)) - objects}
	crowd.free_all()
	return out


func _changes_of(crowd: Crowd) -> int:
	return crowd.guards.reduce(func(sum: int, g: AaaStateTreeExampleGuard) -> int: return sum + g.run.changes, 0)


# --- cost ------------------------------------------------------------------------------------------------------------

## Milliseconds a frame at 60 frames a second for `count` guards at 10 Hz, over five runs of 900 frames.
func _measure(count: int) -> Dictionary:
	var crowd := Crowd.new(root, Guard.build_tree(), count, 1)
	for i in 120:
		crowd.step(FRAME)
	var runs: Array[Dictionary] = []
	var changes := _changes_of(crowd)
	for r in 5:
		var spent := PackedFloat64Array()
		var total := 0.0
		for i in 900:
			var ms := crowd.step(FRAME) / 1000.0
			spent.append(ms)
			total += ms
		spent.sort()
		runs.append({"mean": total / spent.size(), "p50": spent[450], "p99": spent[890], "max": spent[899]})
	var out := {"runs": runs, "changes_per_agent_second": (_changes_of(crowd) - changes) / (count * 75.0),
			"states": crowd.guards[0].run._plan.states.size()}
	for key: String in ["mean", "p50", "p99", "max"]:
		var all := runs.map(func(run: Dictionary) -> float: return run[key])
		all.sort()
		out[key] = all[2]  # the middle one of the five
	crowd.free_all()
	return out
