class_name AaaEffect
extends Resource
## Data definition for an instant, timed, infinite or repeating attribute and tag effect.
##
## - `INSTANT`: applies `modifiers` once directly to attribute `base` values.
## - `TIMED`: stays active for `duration` seconds, applying ongoing `modifiers` and `granted_tags`.
## - `INFINITE`: stays active until explicitly removed (zero per-frame cost when `period == 0.0`).
## - Any `TIMED` or `INFINITE` effect with `period > 0.0` repeats `periodic_modifiers` on attribute
##   `base` values every `period` seconds on a phase-drift-free schedule.

const AttributeSet := preload("res://addons/aaa_abilities/attribute_set.gd")
const MIN_PERIOD := 1.0e-4

enum DurationPolicy {
	INSTANT = 0,
	TIMED = 1,
	INFINITE = 2,
}

enum StackingPolicy {
	NONE = 0,
	AGGREGATE_BY_SOURCE = 1,
	AGGREGATE_BY_TARGET = 2,
}

enum StackDurationPolicy {
	REFRESH_ON_STACK = 0,
	NEVER_REFRESH = 1,
	EXTEND_ON_STACK = 2,
}

enum StackExpirationPolicy {
	CLEAR_ALL = 0,
	REMOVE_SINGLE = 1,
}

enum StackOverflowPolicy {
	KEEP_MAX = 0,
	REJECT = 1,
}

@export var effect_id: StringName = &""
@export var duration_policy: DurationPolicy = DurationPolicy.INSTANT
@export var duration: float = 0.0
@export var period: float = 0.0
@export var execute_periodic_on_apply: bool = false
@export var max_stacks: int = 1
@export var stacking_policy: StackingPolicy = StackingPolicy.NONE
@export var stack_duration_policy: StackDurationPolicy = StackDurationPolicy.REFRESH_ON_STACK
@export var stack_expiration_policy: StackExpirationPolicy = StackExpirationPolicy.CLEAR_ALL
@export var stack_overflow_policy: StackOverflowPolicy = StackOverflowPolicy.KEEP_MAX
## Each entry: `{"attribute": StringName, "op": ModifierOp, "value": float, "priority": int}`.
@export var modifiers: Array[Dictionary] = []
## Applied to attribute `base` values every `period` seconds while active.
@export var periodic_modifiers: Array[Dictionary] = []
@export var granted_tags: Array[StringName] = []
@export var required_tags: Array[StringName] = []
@export var blocked_tags: Array[StringName] = []
@export var cancel_effects_with_tags: Array[StringName] = []


## Appends an ongoing (or instant) attribute modifier. Returns `false` on invalid input.
func add_modifier(attr: StringName, op: int, value: float, priority: int = 0) -> bool:
	if attr == &"" or not is_finite(value):
		return false
	if op < AttributeSet.ModifierOp.ADD or op > AttributeSet.ModifierOp.OVERRIDE:
		return false
	modifiers.append({"attribute": attr, "op": op, "value": value, "priority": priority})
	return true


## Appends a repeating modifier applied to `base` on each `period` tick.
func add_periodic_modifier(attr: StringName, op: int, value: float) -> bool:
	if attr == &"" or not is_finite(value):
		return false
	if op < AttributeSet.ModifierOp.ADD or op > AttributeSet.ModifierOp.OVERRIDE:
		return false
	periodic_modifiers.append({"attribute": attr, "op": op, "value": value, "priority": 0})
	return true


## Returns `""` if valid, or an error description if any field is invalid, NaN, INF or empty.
func validate() -> String:
	if effect_id == &"":
		return "effect_id must not be empty"
	if not is_finite(duration) or duration < 0.0:
		return "duration must be finite and >= 0"
	if duration_policy == DurationPolicy.TIMED and duration <= 0.0:
		return "timed effect requires duration > 0"
	if not is_finite(period) or period < 0.0 or (period > 0.0 and period < MIN_PERIOD):
		return "period must be 0 or finite and >= %s" % str(MIN_PERIOD)
	if max_stacks < 1:
		return "max_stacks must be >= 1"
	var mod_err := _validate_mod_list(modifiers, "modifiers")
	if not mod_err.is_empty():
		return mod_err
	var per_err := _validate_mod_list(periodic_modifiers, "periodic_modifiers")
	if not per_err.is_empty():
		return per_err
	if _has_empty_tag(granted_tags) or _has_empty_tag(required_tags) or _has_empty_tag(blocked_tags) or _has_empty_tag(cancel_effects_with_tags):
		return "effect tags must not contain empty StringName"
	return ""


static func _has_empty_tag(tags: Array[StringName]) -> bool:
	for tag: StringName in tags:
		if tag == &"":
			return true
	return false


## Scales a modifier's value by `stacks` using exact integer multiplication for `MULTIPLY`.
static func scaled_value(op: int, value: float, stacks: int) -> float:
	if stacks <= 1:
		return value
	match op:
		AttributeSet.ModifierOp.ADD, AttributeSet.ModifierOp.PERCENT_ADD:
			return value * float(stacks)
		AttributeSet.ModifierOp.MULTIPLY:
			var prod := 1.0
			for _idx in range(stacks):
				prod *= value
			return prod
		AttributeSet.ModifierOp.OVERRIDE:
			return value
	return value


static func _validate_mod_list(list: Array[Dictionary], label: String) -> String:
	for entry: Dictionary in list:
		var raw_attr: Variant = entry.get("attribute", &"")
		if not (raw_attr is StringName or raw_attr is String) or String(raw_attr).is_empty():
			return "%s contains empty attribute name" % label
		var raw_op: Variant = entry.get("op", -1)
		if typeof(raw_op) != TYPE_INT:
			return "%s op must be int" % label
		var op_val := int(raw_op)
		if op_val < AttributeSet.ModifierOp.ADD or op_val > AttributeSet.ModifierOp.OVERRIDE:
			return "%s contains out-of-range op %d" % [label, op_val]
		var raw_val: Variant = entry.get("value", NAN)
		if not (raw_val is float or raw_val is int) or not is_finite(float(raw_val)):
			return "%s contains non-finite value" % label
		var raw_prio: Variant = entry.get("priority", 0)
		if typeof(raw_prio) != TYPE_INT:
			return "%s priority must be int" % label
	return ""
