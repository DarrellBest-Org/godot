class_name AaaStateTreeState
extends Resource
## One state of an `AaaStateTree`, with the states nested in it. While a state is active so are all the states around
## it, and their tasks run too. A state with children always has exactly one of them active.

enum Choice {
	## The first child that may be entered.
	IN_ORDER,
	## The child with the highest score that may be entered; the earlier one when equal.
	BEST_SCORE,
	## A random child, each as likely as its score is high. Drawn from the agent's own seeded numbers.
	RANDOM_BY_SCORE,
}

enum Finish {
	## Succeeds when all tasks have; fails with the first that fails.
	ALL_TASKS,
	## Ends with the first task that ends, the same way.
	ANY_TASK,
}

## Unique among its siblings, without a "/".
@export var name := ""
## All must hold for the state to be entered.
@export var enter_conditions: Array[AaaStateTreeCondition] = []
@export var tasks: Array[AaaStateTreeTask] = []
@export var finish := Finish.ALL_TASKS
@export var transitions: Array[AaaStateTreeTransition] = []
@export_group("As a choice")
## Multiplied together and by `weight` when the parent chooses by score. A result of 0 or less is never chosen.
@export var scores: Array[AaaStateTreeScore] = []
@export var weight := 1.0
@export_group("Children")
@export var children: Array[AaaStateTreeState] = []
@export var choice := Choice.IN_ORDER
## With BEST_SCORE: look again each tick and change to a child that scores higher by more than this. Below 0: choose
## only on entering.
@export var switch_margin := -1.0


static func make(p_name: String, p_tasks: Array[AaaStateTreeTask] = [],
		p_transitions: Array[AaaStateTreeTransition] = [],
		p_enter: Array[AaaStateTreeCondition] = []) -> AaaStateTreeState:
	var made := AaaStateTreeState.new()
	made.name = p_name
	made.tasks = p_tasks
	made.transitions = p_transitions
	made.enter_conditions = p_enter
	return made


## Same as `make` for a state with states in it.
static func group(p_name: String, p_children: Array[AaaStateTreeState], p_choice := Choice.IN_ORDER,
		p_transitions: Array[AaaStateTreeTransition] = [],
		p_enter: Array[AaaStateTreeCondition] = []) -> AaaStateTreeState:
	var made := make(p_name, [], p_transitions, p_enter)
	made.children = p_children
	made.choice = p_choice
	return made
