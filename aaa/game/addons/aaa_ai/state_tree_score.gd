class_name AaaStateTreeScore
extends Resource
## How much an agent wants a state, from 0 (not at all) to 1. A state's scores are multiplied together.
##
## As it stands it maps a blackboard number from `low`..`high` onto 0..1, through `curve` when there is one. For
## anything else, subclass it and override `score`. Shared by all agents: keep nothing about one of them here.

@export var key: StringName = &""
## The value that scores 0.
@export var low := 0.0
## The value that scores 1. Lower than `low` turns the scale round.
@export var high := 1.0
## Optional shape: 0..1 in, 0..1 out.
@export var curve: Curve


static func make(p_key: StringName, p_low := 0.0, p_high := 1.0) -> AaaStateTreeScore:
	var made := AaaStateTreeScore.new()
	made.key = p_key
	made.low = p_low
	made.high = p_high
	return made


func score(run: AaaStateTreeRunner) -> float:
	var have: Variant = run.values.get(key)
	if typeof(have) != TYPE_FLOAT and typeof(have) != TYPE_INT:
		return 0.0
	var at := clampf(inverse_lerp(low, high, have), 0.0, 1.0)
	return curve.sample_baked(at) if curve != null else at


func read_keys() -> Array[StringName]:
	var keys: Array[StringName] = []
	if key != &"":
		keys.append(key)
	return keys


func problems() -> Array[String]:
	if key != &"" and is_equal_approx(low, high):
		return ["scores '%s' with the same low and high (%s)" % [key, low]]
	return []
