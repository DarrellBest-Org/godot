class_name AaaAbility
extends Resource
## Data definition for an activatable ability with attribute costs, cooldown and tag rules.
##
## On activation, `AaaAbilityOwner` checks granted status, cooldown, `activation_required_tags`,
## `activation_blocked_tags`, active abilities' `block_abilities_with_tags` and attribute `costs`.
## When activated, costs are deducted from attribute `base` values, active abilities matching
## `cancel_abilities_with_tags` are canceled, `effects_on_activate` are applied and cooldown starts.

const Effect := preload("res://addons/aaa_abilities/effect.gd")

@export var ability_id: StringName = &""
## Each entry: `{"attribute": StringName, "amount": float}` (amount >= 0, finite).
@export var costs: Array[Dictionary] = []
@export var cooldown: float = 0.0
## Optional tag granted on the owner while this ability is on cooldown.
@export var cooldown_tag: StringName = &""
## Duration in seconds the ability stays active (`0.0` = instant fire-and-forget).
@export var active_duration: float = 0.0
## Tags identifying this ability (checked by other abilities' block/cancel rules and held while active).
@export var ability_tags: Array[StringName] = []
@export var activation_required_tags: Array[StringName] = []
@export var activation_blocked_tags: Array[StringName] = []
@export var cancel_abilities_with_tags: Array[StringName] = []
@export var block_abilities_with_tags: Array[StringName] = []
## Effects (`AaaEffect`) applied to the target (or self if target is null) when activated.
@export var effects_on_activate: Array[Resource] = []


func add_cost(attr: StringName, amount: float) -> bool:
	if attr == &"" or not is_finite(amount) or amount < 0.0:
		return false
	costs.append({"attribute": attr, "amount": amount})
	return true


func add_effect(effect: Effect) -> bool:
	if effect == null or not effect.validate().is_empty():
		return false
	effects_on_activate.append(effect)
	return true


## Returns `""` if valid, or an error description if any field is invalid, NaN, INF or empty.
func validate() -> String:
	if ability_id == &"":
		return "ability_id must not be empty"
	if not is_finite(cooldown) or cooldown < 0.0:
		return "cooldown must be finite and >= 0"
	if not is_finite(active_duration) or active_duration < 0.0:
		return "active_duration must be finite and >= 0"
	for entry: Dictionary in costs:
		var raw_attr: Variant = entry.get("attribute", &"")
		if not (raw_attr is StringName or raw_attr is String) or String(raw_attr).is_empty():
			return "cost attribute must not be empty"
		var raw_amt: Variant = entry.get("amount", NAN)
		if not (raw_amt is float or raw_amt is int) or not is_finite(float(raw_amt)) or float(raw_amt) < 0.0:
			return "cost amount must be finite and >= 0"
	if (
		_has_empty_tag(ability_tags)
		or _has_empty_tag(activation_required_tags)
		or _has_empty_tag(activation_blocked_tags)
		or _has_empty_tag(cancel_abilities_with_tags)
		or _has_empty_tag(block_abilities_with_tags)
	):
		return "ability tags must not contain empty StringName"
	for res: Resource in effects_on_activate:
		if not (res is Effect):
			return "effects_on_activate must contain only AaaEffect resources"
		var eff_err := (res as Effect).validate()
		if not eff_err.is_empty():
			return "invalid effect in ability '%s': %s" % [String(ability_id), eff_err]
	return ""


static func _has_empty_tag(tags: Array[StringName]) -> bool:
	for tag: StringName in tags:
		if tag == &"":
			return true
	return false
