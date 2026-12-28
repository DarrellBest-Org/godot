class_name AaaAbilityOwner
extends Node
## Per-actor owner of attributes, active effects, reference-counted tags, abilities and cooldowns.
##
## Efficiency:
## - No autoload; `_process` is disabled whenever there are no timed/repeating effects, active
##   timed abilities or cooldowns (`is_processing() == false` while idle or holding infinite buffs).
## - When timers exist, `step(delta)` uses a single `_next_wake_time` guard (`O(1)` and zero
##   allocations on frames where nothing expires or ticks) and a chronological discrete-event loop
##   with zero temporary array allocations on wake frames.
## - Re-entrant listeners modifying effects, attributes or abilities mid-signal are safe: internal
##   state mutates before signals emit, active ability/cooldown tags are snapshotted, and validity
##   is re-checked after every signal.
## - State saves/loads atomically as plain JSON-safe Dictionaries and records/replays deterministic
##   co-op event lists.

const AttributeSet := preload("res://addons/aaa_abilities/attribute_set.gd")
const Effect := preload("res://addons/aaa_abilities/effect.gd")
const Ability := preload("res://addons/aaa_abilities/ability.gd")

const INVALID_HANDLE := 0
const INSTANT_HANDLE := -1
const STATE_SCHEMA := 1
const TIME_EPS := 1.0e-9
# Limit work per call without dropping the rest of a long frame.
const MAX_TICKS_PER_STEP := 4096

signal effect_applied(handle: int, effect_id: StringName, stacks: int)
signal effect_stacked(handle: int, effect_id: StringName, old_stacks: int, new_stacks: int)
signal effect_ticked(handle: int, effect_id: StringName, tick_count: int)
signal effect_removed(handle: int, effect_id: StringName, expired: bool)
signal ability_activated(ability_id: StringName, target: Node)
signal ability_canceled(ability_id: StringName)
signal ability_ended(ability_id: StringName)
signal tag_changed(tag: StringName, count: int)
signal state_changed()

@export var owner_id: StringName = &""
## Record state-mutating commands for co-op replay (off by default: zero allocation when unused).
@export var record_events: bool = false
## Optional cap on the internal `_event_log` size (`0` = unlimited for full session replay).
@export_range(0, 100000, 1) var max_event_log_size: int = 0

var attributes: AttributeSet = AttributeSet.new()

var _sim_time: float = 0.0
var _next_wake_time: float = INF
var _pending_delta := 0.0
var _next_handle: int = 1
var _next_seq: int = 1
var _suppress_record_depth: int = 0
var _event_log: Array[Dictionary] = []
var _event_sink: Array = []
var _use_external_sink: bool = false

var _effect_catalog: Dictionary = {}  # StringName -> Effect
var _abilities: Dictionary = {}  # StringName -> Ability
var _effects: Array[_ActiveEffect] = []
var _effect_by_handle: Dictionary = {}  # int -> _ActiveEffect
var _cooldowns: Dictionary = {}  # StringName -> _CooldownEntry
var _active_abilities: Dictionary = {}  # StringName -> _ActiveAbility
var _tag_counts: Dictionary = {}  # StringName -> int
var _loose_tags: Dictionary = {}  # StringName -> int (explicit add_tag counts)
var _blocked_ability_tag_counts: Dictionary = {}  # StringName -> int


class _ActiveEffect extends RefCounted:
	var handle: int = 0
	var effect: Effect
	var effect_id: StringName = &""
	var source_id: StringName = &""
	var source_ref: WeakRef = null
	var stacks: int = 1
	var applied_at: float = 0.0
	var expire_at: float = INF
	var period: float = 0.0
	var tick_origin: float = 0.0
	var ticks_done: int = 0
	var next_tick_at: float = INF
	var slot: int = -1
	var mod_handles: Array[int] = []
	var granted_tags: Array[StringName] = []


class _ActiveAbility extends RefCounted:
	var ability_id: StringName = &""
	var end_at: float = 0.0
	var granted_tags: Array[StringName] = []
	var blocked_tags: Array[StringName] = []


class _CooldownEntry extends RefCounted:
	var ability_id: StringName = &""
	var end_at: float = 0.0
	var cooldown_tag: StringName = &""


func _init() -> void:
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_physics_process(false)
	_sync_processing()


func _enter_tree() -> void:
	_sync_processing()


func _exit_tree() -> void:
	set_process(false)


func _process(delta: float) -> void:
	step(delta)


func get_owner_id() -> StringName:
	return owner_id


func get_sim_time() -> float:
	return _sim_time


func has_active_timers() -> bool:
	return is_finite(_next_wake_time)


func set_event_sink(sink: Array) -> void:
	_event_sink = sink
	_use_external_sink = true


func clear_event_sink() -> void:
	_event_sink = []
	_use_external_sink = false


func get_event_log() -> Array[Dictionary]:
	var copy: Array[Dictionary] = []
	for ev: Dictionary in _event_log:
		copy.append(ev.duplicate(true))
	return copy


## Returns copies of only the last `limit` recorded events in O(limit) time.
func get_recent_events(limit: int) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if limit <= 0 or _event_log.is_empty():
		return out
	var start_idx := maxi(0, _event_log.size() - limit)
	for idx in range(start_idx, _event_log.size()):
		out.append(_event_log[idx].duplicate(true))
	return out


func clear_event_log() -> void:
	_event_log.clear()


## Registers an effect definition so `load_state` and event replay can resolve it by `effect_id`.
func register_effect(effect: Effect) -> bool:
	if effect == null or not effect.validate().is_empty():
		return false
	_effect_catalog[effect.effect_id] = effect
	return true


## Grants an ability and registers its effects for save/load and replay.
func grant_ability(ability: Ability) -> bool:
	if ability == null or not ability.validate().is_empty():
		return false
	_abilities[ability.ability_id] = ability
	for res: Resource in ability.effects_on_activate:
		var eff := res as Effect
		if eff != null:
			_effect_catalog[eff.effect_id] = eff
	return true


func revoke_ability(ability_id: StringName) -> bool:
	if not _abilities.has(ability_id):
		return false
	_record("revoke_ability", {"ability_id": String(ability_id)})
	_abilities.erase(ability_id)
	if _active_abilities.has(ability_id):
		_end_active_ability(ability_id, true)
		if not is_instance_valid(self):
			return true
	if _cooldowns.has(ability_id):
		_end_cooldown(ability_id)
		if not is_instance_valid(self):
			return true
	_recompute_next_wake()
	state_changed.emit()
	return true


func has_ability(ability_id: StringName) -> bool:
	return _abilities.has(ability_id)


func set_attribute_base(attr_name: StringName, value: float) -> bool:
	if not attributes.set_base(attr_name, value):
		return false
	if not is_instance_valid(self):
		return true
	_record("set_base", {"attr": String(attr_name), "value": value})
	state_changed.emit()
	return true


# --- Reference-counted tags -------------------------------------------------------------------

func add_tag(tag: StringName) -> bool:
	if tag == &"":
		return false
	_loose_tags[tag] = int(_loose_tags.get(tag, 0)) + 1
	_record("add_tag", {"tag": String(tag)})
	_inc_tag(tag)
	if not is_instance_valid(self):
		return true
	state_changed.emit()
	return true


func remove_tag(tag: StringName) -> bool:
	if tag == &"" or not _loose_tags.has(tag):
		return false
	var rem := int(_loose_tags[tag]) - 1
	if rem <= 0:
		_loose_tags.erase(tag)
	else:
		_loose_tags[tag] = rem
	_record("remove_tag", {"tag": String(tag)})
	_dec_tag(tag)
	if not is_instance_valid(self):
		return true
	state_changed.emit()
	return true


func has_tag(tag: StringName) -> bool:
	return int(_tag_counts.get(tag, 0)) > 0


func has_all_tags(tags: Array[StringName]) -> bool:
	for tag: StringName in tags:
		if int(_tag_counts.get(tag, 0)) <= 0:
			return false
	return true


func has_any_tag(tags: Array[StringName]) -> bool:
	for tag: StringName in tags:
		if int(_tag_counts.get(tag, 0)) > 0:
			return true
	return false


func get_tags() -> Array[StringName]:
	var out: Array[StringName] = []
	for raw_key: Variant in _tag_counts:
		if int(_tag_counts[raw_key]) > 0:
			out.append(StringName(raw_key))
	out.sort_custom(_sort_string_name)
	return out


# --- Effects ----------------------------------------------------------------------------------

## Applies `effect` to this owner. Returns a handle (`>= 1`) for active effects, `INSTANT_HANDLE`
## (`-1`) for applied instant effects, or `INVALID_HANDLE` (`0`) if invalid, blocked or rejected.
func apply_effect(effect: Effect, source: Variant = null, source_id: StringName = &"") -> int:
	if effect == null or not effect.validate().is_empty():
		return INVALID_HANDLE
	var resolved_source_id := source_id
	var source_ref: WeakRef = null
	if typeof(source) != TYPE_NIL:
		if not is_instance_valid(source) or not (source is Node):
			return INVALID_HANDLE
		var source_node := source as Node
		source_ref = weakref(source_node)
		if resolved_source_id == &"":
			if source_node.has_method(&"get_owner_id"):
				var sid: Variant = source_node.call(&"get_owner_id")
				if sid is StringName or sid is String:
					resolved_source_id = StringName(sid)
			if resolved_source_id == &"":
				resolved_source_id = StringName(source_node.name)
	if not has_all_tags(effect.required_tags) or has_any_tag(effect.blocked_tags):
		return INVALID_HANDLE
	# Check REJECT stack overflow BEFORE running cancel_effects_with_tags so rejected calls have no side effects.
	var existing: _ActiveEffect = null
	if effect.duration_policy != Effect.DurationPolicy.INSTANT:
		existing = _find_stack_target(effect, resolved_source_id)
		if existing != null and existing.stacks >= effect.max_stacks and effect.stack_overflow_policy == Effect.StackOverflowPolicy.REJECT:
			return INVALID_HANDLE
	_effect_catalog[effect.effect_id] = effect
	if not effect.cancel_effects_with_tags.is_empty():
		_suppress_record_depth += 1
		for cancel_tag: StringName in effect.cancel_effects_with_tags:
			remove_effects_with_tag(cancel_tag)
			if not is_instance_valid(self):
				return INVALID_HANDLE
		_suppress_record_depth -= 1
	if effect.duration_policy == Effect.DurationPolicy.INSTANT:
		_apply_instant_modifiers(effect.modifiers, 1)
		if not is_instance_valid(self):
			return INSTANT_HANDLE
		_record("apply_effect", {"effect_id": String(effect.effect_id), "source_id": String(resolved_source_id)})
		effect_applied.emit(INSTANT_HANDLE, effect.effect_id, 1)
		if is_instance_valid(self):
			state_changed.emit()
		return INSTANT_HANDLE
	# Re-verify stack target in case cancel_effects_with_tags removed it.
	existing = _find_stack_target(effect, resolved_source_id)
	if existing != null:
		return _stack_into(existing, effect, resolved_source_id)
	var inst := _ActiveEffect.new()
	inst.handle = _next_handle
	_next_handle += 1
	inst.effect = effect
	inst.effect_id = effect.effect_id
	inst.source_id = resolved_source_id
	inst.source_ref = source_ref
	inst.stacks = 1
	inst.applied_at = _sim_time
	inst.expire_at = _sim_time + effect.duration if effect.duration_policy == Effect.DurationPolicy.TIMED else INF
	inst.period = effect.period
	inst.tick_origin = _sim_time
	inst.ticks_done = 0
	inst.next_tick_at = _sim_time + effect.period if effect.period > 0.0 else INF
	inst.slot = _effects.size()
	_effects.append(inst)
	_effect_by_handle[inst.handle] = inst
	_attach_effect_modifiers(inst)
	if not is_instance_valid(self) or _effect_by_handle.get(inst.handle) != inst:
		return inst.handle
	for g_tag: StringName in effect.granted_tags:
		inst.granted_tags.append(g_tag)
		_inc_tag(g_tag)
		if not is_instance_valid(self) or _effect_by_handle.get(inst.handle) != inst:
			return inst.handle
	var inst_wake := minf(inst.expire_at, inst.next_tick_at)
	if inst_wake < _next_wake_time:
		_next_wake_time = inst_wake
		_sync_processing()
	_record("apply_effect", {"effect_id": String(effect.effect_id), "source_id": String(resolved_source_id)})
	if effect.period > 0.0 and effect.execute_periodic_on_apply and not effect.periodic_modifiers.is_empty():
		_apply_instant_modifiers(effect.periodic_modifiers, inst.stacks)
		if not is_instance_valid(self) or _effect_by_handle.get(inst.handle) != inst:
			return inst.handle
		effect_ticked.emit(inst.handle, inst.effect_id, 0)
		if not is_instance_valid(self) or _effect_by_handle.get(inst.handle) != inst:
			return inst.handle
	effect_applied.emit(inst.handle, inst.effect_id, inst.stacks)
	if is_instance_valid(self):
		state_changed.emit()
	return inst.handle


func remove_effect(handle: int) -> bool:
	if not _effect_by_handle.has(handle):
		return false
	_record("remove_effect", {"handle": handle})
	return _remove_effect_internal(handle, false)


func remove_effects_with_tag(tag: StringName) -> int:
	if tag == &"":
		return 0
	var handles: Array[int] = []
	for inst: _ActiveEffect in _effects:
		if inst.granted_tags.has(tag):
			handles.append(inst.handle)
	if handles.is_empty():
		return 0
	_record("remove_by_tag", {"tag": String(tag)})
	var removed := 0
	for h: int in handles:
		if not is_instance_valid(self):
			break
		if _remove_effect_internal(h, false):
			removed += 1
	return removed


func active_effect_count() -> int:
	return _effects.size()


func get_effect_stacks(handle: int) -> int:
	if not _effect_by_handle.has(handle):
		return 0
	return (_effect_by_handle[handle] as _ActiveEffect).stacks


func get_effect_remaining(handle: int) -> float:
	if not _effect_by_handle.has(handle):
		return 0.0
	var inst: _ActiveEffect = _effect_by_handle[handle]
	if is_inf(inst.expire_at):
		return INF
	return maxf(0.0, inst.expire_at - _sim_time)


func get_effect_source_node(handle: int) -> Node:
	if not _effect_by_handle.has(handle):
		return null
	var inst: _ActiveEffect = _effect_by_handle[handle]
	if inst.source_ref == null:
		return null
	var obj: Variant = inst.source_ref.get_ref()
	if typeof(obj) == TYPE_NIL or not is_instance_valid(obj):
		return null
	return obj as Node


func get_active_effects_summary() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for inst: _ActiveEffect in _effects:
		out.append({
			"handle": inst.handle,
			"effect_id": String(inst.effect_id),
			"source_id": String(inst.source_id),
			"stacks": inst.stacks,
			"remaining": null if is_inf(inst.expire_at) else maxf(0.0, inst.expire_at - _sim_time),
			"period": inst.period,
		})
	return out


# --- Abilities --------------------------------------------------------------------------------

func can_activate_ability(ability_id: StringName, target: Variant = null) -> Dictionary:
	if ability_id == &"" or not _abilities.has(ability_id):
		return {"ok": false, "code": "unknown_ability"}
	if typeof(target) != TYPE_NIL and (
		not is_instance_valid(target) or not (target is Node) or not (target as Node).has_method(&"apply_effect")
	):
		return {"ok": false, "code": "invalid_target"}
	var ab: Ability = _abilities[ability_id]
	if get_cooldown_remaining(ability_id) > 0.0:
		return {"ok": false, "code": "on_cooldown"}
	if not has_all_tags(ab.activation_required_tags):
		return {"ok": false, "code": "missing_required_tags"}
	if has_any_tag(ab.activation_blocked_tags):
		return {"ok": false, "code": "blocked_by_tag"}
	for tag: StringName in ab.ability_tags:
		if int(_blocked_ability_tag_counts.get(tag, 0)) > 0:
			return {"ok": false, "code": "blocked_by_active_ability"}
	# Sum costs per attribute and verify against `base` (what activate_ability deducts).
	var cost_totals: Dictionary = {}
	for entry: Dictionary in ab.costs:
		var attr_name := StringName(entry["attribute"])
		cost_totals[attr_name] = float(cost_totals.get(attr_name, 0.0)) + float(entry["amount"])
	for raw_attr: Variant in cost_totals:
		var a_name := StringName(raw_attr)
		var total_amt := float(cost_totals[raw_attr])
		if not attributes.has_attribute(a_name):
			return {"ok": false, "code": "insufficient_cost", "attribute": String(a_name)}
		var base_v := attributes.get_base(a_name)
		var min_v := attributes.get_min(a_name)
		if base_v + TIME_EPS < total_amt:
			return {"ok": false, "code": "insufficient_cost", "attribute": String(a_name)}
		if attributes.is_base_clamped(a_name) and is_finite(min_v) and (base_v - total_amt) + TIME_EPS < min_v:
			return {"ok": false, "code": "insufficient_cost", "attribute": String(a_name)}
	return {"ok": true}


func activate_ability(ability_id: StringName, target: Variant = null) -> Dictionary:
	var check := can_activate_ability(ability_id, target)
	if not check["ok"]:
		return check
	var ab: Ability = _abilities[ability_id]
	var target_node: Node = self if typeof(target) == TYPE_NIL else (target as Node)
	var target_id := ""
	if target_node != self:
		if target_node.has_method(&"get_owner_id"):
			var raw_tid: Variant = target_node.call(&"get_owner_id")
			if raw_tid is StringName or raw_tid is String:
				target_id = String(raw_tid)
		if target_id.is_empty():
			target_id = String(target_node.name)
	_record("activate_ability", {"ability_id": String(ability_id), "target_id": target_id})
	_suppress_record_depth += 1
	var target_suppressed := false
	if target_node != self and target_node.has_method(&"_push_suppress_record"):
		target_node.call(&"_push_suppress_record")
		target_suppressed = true
	if not ab.cancel_abilities_with_tags.is_empty():
		cancel_abilities_with_tags(ab.cancel_abilities_with_tags)
		if not is_instance_valid(self):
			if target_suppressed and is_instance_valid(target_node):
				target_node.call(&"_pop_suppress_record")
			return {"ok": true, "applied_handles": []}
	attributes.begin_batch()
	for entry: Dictionary in ab.costs:
		attributes.modify_base(StringName(entry["attribute"]), -float(entry["amount"]))
	attributes.end_batch()
	if not is_instance_valid(self):
		if target_suppressed and is_instance_valid(target_node):
			target_node.call(&"_pop_suppress_record")
		return {"ok": true, "applied_handles": []}
	if ab.cooldown > 0.0:
		if _cooldowns.has(ability_id):
			_end_cooldown(ability_id)
			if not is_instance_valid(self):
				if target_suppressed and is_instance_valid(target_node):
					target_node.call(&"_pop_suppress_record")
				return {"ok": true, "applied_handles": []}
		var cd_entry := _CooldownEntry.new()
		cd_entry.ability_id = ability_id
		cd_entry.end_at = _sim_time + ab.cooldown
		cd_entry.cooldown_tag = ab.cooldown_tag
		_cooldowns[ability_id] = cd_entry
		if cd_entry.cooldown_tag != &"":
			_inc_tag(cd_entry.cooldown_tag)
			if not is_instance_valid(self):
				if target_suppressed and is_instance_valid(target_node):
					target_node.call(&"_pop_suppress_record")
				return {"ok": true, "applied_handles": []}
	if ab.active_duration > 0.0:
		if _active_abilities.has(ability_id):
			_end_active_ability(ability_id, true)
			if not is_instance_valid(self):
				if target_suppressed and is_instance_valid(target_node):
					target_node.call(&"_pop_suppress_record")
				return {"ok": true, "applied_handles": []}
		var act := _ActiveAbility.new()
		act.ability_id = ability_id
		act.end_at = _sim_time + ab.active_duration
		for b_tag: StringName in ab.block_abilities_with_tags:
			act.blocked_tags.append(b_tag)
			_blocked_ability_tag_counts[b_tag] = int(_blocked_ability_tag_counts.get(b_tag, 0)) + 1
		_active_abilities[ability_id] = act
		for g_tag: StringName in ab.ability_tags:
			# Cancellation may run synchronously. Only undo tags granted so far.
			act.granted_tags.append(g_tag)
			_inc_tag(g_tag)
			if not is_instance_valid(self) or _active_abilities.get(ability_id) != act:
				if is_instance_valid(self):
					_suppress_record_depth -= 1
				if target_suppressed and is_instance_valid(target_node):
					target_node.call(&"_pop_suppress_record")
				return {"ok": true, "applied_handles": []}
	_recompute_next_wake()
	var applied_handles: Array[int] = []
	for res: Resource in ab.effects_on_activate:
		if not is_instance_valid(self) or not is_instance_valid(target_node):
			break
		var eff := res as Effect
		if eff != null:
			var h: int = int(target_node.call(&"apply_effect", eff, self, owner_id))
			applied_handles.append(h)
	if target_suppressed and is_instance_valid(target_node):
		target_node.call(&"_pop_suppress_record")
	if is_instance_valid(self):
		_suppress_record_depth -= 1
		ability_activated.emit(ability_id, target_node if is_instance_valid(target_node) else null)
		if is_instance_valid(self):
			state_changed.emit()
	return {"ok": true, "applied_handles": applied_handles}


func cancel_ability(ability_id: StringName) -> bool:
	if not _active_abilities.has(ability_id):
		return false
	_record("cancel_ability", {"ability_id": String(ability_id)})
	_end_active_ability(ability_id, true)
	if is_instance_valid(self):
		_recompute_next_wake()
		state_changed.emit()
	return true


func cancel_abilities_with_tags(tags: Array[StringName]) -> int:
	if tags.is_empty() or _active_abilities.is_empty():
		return 0
	var to_cancel: Array[StringName] = []
	for raw_id: Variant in _active_abilities:
		var ab_id := StringName(raw_id)
		var act: _ActiveAbility = _active_abilities[ab_id]
		var matched := false
		for tag: StringName in act.granted_tags:
			if tags.has(tag):
				matched = true
				break
		if matched:
			to_cancel.append(ab_id)
	if to_cancel.is_empty():
		return 0
	var tag_strs: Array[String] = []
	for t: StringName in tags:
		tag_strs.append(String(t))
	_record("cancel_abilities_by_tags", {"tags": tag_strs})
	var canceled := 0
	for ab_id: StringName in to_cancel:
		if not is_instance_valid(self):
			break
		if _active_abilities.has(ab_id):
			_end_active_ability(ab_id, true)
			canceled += 1
	if canceled > 0 and is_instance_valid(self):
		_recompute_next_wake()
		state_changed.emit()
	return canceled


func stop_all_abilities() -> void:
	if _active_abilities.is_empty():
		return
	_record("stop_all_abilities", {})
	var ids: Array[StringName] = []
	for raw_id: Variant in _active_abilities:
		ids.append(StringName(raw_id))
	for ab_id: StringName in ids:
		if not is_instance_valid(self):
			break
		if _active_abilities.has(ab_id):
			_end_active_ability(ab_id, true)
	if is_instance_valid(self):
		_recompute_next_wake()
		state_changed.emit()


func is_ability_active(ability_id: StringName) -> bool:
	return _active_abilities.has(ability_id)


func get_cooldown_remaining(ability_id: StringName) -> float:
	if not _cooldowns.has(ability_id):
		return 0.0
	return maxf(0.0, (_cooldowns[ability_id] as _CooldownEntry).end_at - _sim_time)


func get_abilities_summary() -> Array[Dictionary]:
	var ids: Array[StringName] = []
	for raw_id: Variant in _abilities:
		ids.append(StringName(raw_id))
	ids.sort_custom(_sort_string_name)
	var out: Array[Dictionary] = []
	for ab_id: StringName in ids:
		var act_rem := 0.0
		if _active_abilities.has(ab_id):
			act_rem = maxf(0.0, (_active_abilities[ab_id] as _ActiveAbility).end_at - _sim_time)
		out.append({
			"ability_id": String(ab_id),
			"active": _active_abilities.has(ab_id),
			"active_remaining": act_rem,
			"cooldown_remaining": get_cooldown_remaining(ab_id),
		})
	return out


## Removes all active effects, active abilities, cooldowns and loose tags; puts node to sleep.
func clear_all() -> void:
	_record("clear_all", {})
	_suppress_record_depth += 1
	var eff_handles: Array[int] = []
	for inst: _ActiveEffect in _effects:
		eff_handles.append(inst.handle)
	for h: int in eff_handles:
		if not is_instance_valid(self):
			return
		_remove_effect_internal(h, false)
	if not is_instance_valid(self):
		return
	stop_all_abilities()
	if not is_instance_valid(self):
		return
	var cd_ids: Array[StringName] = []
	for raw_id: Variant in _cooldowns:
		cd_ids.append(StringName(raw_id))
	for cd_id: StringName in cd_ids:
		if not is_instance_valid(self):
			return
		_end_cooldown(cd_id)
	var loose_keys: Array[StringName] = []
	for raw_tag: Variant in _loose_tags:
		loose_keys.append(StringName(raw_tag))
	for lt: StringName in loose_keys:
		if not is_instance_valid(self):
			return
		var cnt := int(_loose_tags[lt])
		_loose_tags.erase(lt)
		for _k in range(cnt):
			_dec_tag(lt)
			if not is_instance_valid(self):
				return
	_suppress_record_depth -= 1
	_recompute_next_wake()
	state_changed.emit()


# --- Simulation step (O(1) fast path + chronological zero-alloc event loop) -------------------

## Advances simulation time by `delta` seconds in exact chronological event order.
## Ignores non-finite or `<= 0.0` deltas.
func step(delta: float) -> void:
	if not is_finite(delta) or delta <= 0.0:
		return
	var target_time := _sim_time + delta + _pending_delta
	if not is_finite(target_time):
		return
	if target_time + TIME_EPS < _next_wake_time:
		if _pending_delta > 0.0:
			_pending_delta = 0.0
			_sync_processing()
		_sim_time = target_time
		return
	_advance_to(target_time)


func _advance_to(target_time: float) -> void:
	_pending_delta = 0.0
	if target_time + TIME_EPS < _next_wake_time:
		_sync_processing()
		_sim_time = target_time
		return
	var changed := false
	var events_processed := 0
	while events_processed < MAX_TICKS_PER_STEP:
		if not is_instance_valid(self):
			return
		var best_t := INF
		var best_kind := -1
		var best_handle := 0
		var best_id := &""
		for inst: _ActiveEffect in _effects:
			if (
				inst.period > 0.0
				and inst.next_tick_at <= inst.expire_at + TIME_EPS
				and inst.next_tick_at <= target_time + TIME_EPS
			):
				if best_kind == -1 or _is_earlier_event(inst.next_tick_at, 0, inst.handle, &"", best_t, best_kind, best_handle, best_id):
					best_t = inst.next_tick_at
					best_kind = 0
					best_handle = inst.handle
					best_id = &""
			if inst.expire_at <= target_time + TIME_EPS:
				if best_kind == -1 or _is_earlier_event(inst.expire_at, 1, inst.handle, &"", best_t, best_kind, best_handle, best_id):
					best_t = inst.expire_at
					best_kind = 1
					best_handle = inst.handle
					best_id = &""
		if not _active_abilities.is_empty():
			for raw_ab: Variant in _active_abilities:
				var ab_end := (_active_abilities[raw_ab] as _ActiveAbility).end_at
				if ab_end <= target_time + TIME_EPS:
					var ab_id := StringName(raw_ab)
					if best_kind == -1 or _is_earlier_event(ab_end, 2, 0, ab_id, best_t, best_kind, best_handle, best_id):
						best_t = ab_end
						best_kind = 2
						best_handle = 0
						best_id = ab_id
		if not _cooldowns.is_empty():
			for raw_cd: Variant in _cooldowns:
				var cd_end := (_cooldowns[raw_cd] as _CooldownEntry).end_at
				if cd_end <= target_time + TIME_EPS:
					var cd_id := StringName(raw_cd)
					if best_kind == -1 or _is_earlier_event(cd_end, 3, 0, cd_id, best_t, best_kind, best_handle, best_id):
						best_t = cd_end
						best_kind = 3
						best_handle = 0
						best_id = cd_id
		if best_kind == -1:
			break
		if best_t > _sim_time:
			_sim_time = minf(best_t, target_time)
		events_processed += 1
		changed = true
		match best_kind:
			0:
				if _effect_by_handle.has(best_handle):
					var t_inst: _ActiveEffect = _effect_by_handle[best_handle]
					t_inst.ticks_done += 1
					t_inst.next_tick_at = t_inst.tick_origin + float(t_inst.ticks_done + 1) * t_inst.period
					if not t_inst.effect.periodic_modifiers.is_empty():
						_apply_instant_modifiers(t_inst.effect.periodic_modifiers, t_inst.stacks)
					if not is_instance_valid(self):
						return
					effect_ticked.emit(t_inst.handle, t_inst.effect_id, t_inst.ticks_done)
			1:
				if _effect_by_handle.has(best_handle):
					var e_inst: _ActiveEffect = _effect_by_handle[best_handle]
					if e_inst.effect.stack_expiration_policy == Effect.StackExpirationPolicy.REMOVE_SINGLE and e_inst.stacks > 1:
						var old_s := e_inst.stacks
						e_inst.stacks -= 1
						e_inst.expire_at += e_inst.effect.duration
						_update_effect_modifiers(e_inst)
						if not is_instance_valid(self):
							return
						effect_stacked.emit(e_inst.handle, e_inst.effect_id, old_s, e_inst.stacks)
					else:
						_remove_effect_internal(best_handle, true, true)
			2:
				if _active_abilities.has(best_id):
					_end_active_ability(best_id, false)
			3:
				if _cooldowns.has(best_id):
					_end_cooldown(best_id)
	if not is_instance_valid(self):
		return
	_recompute_next_wake()
	if events_processed == MAX_TICKS_PER_STEP and _next_wake_time <= target_time + TIME_EPS:
		_pending_delta = maxf(0.0, target_time - _sim_time)
	elif target_time > _sim_time:
		_sim_time = target_time
	if changed:
		state_changed.emit()


# --- Persistence and co-op event replay -------------------------------------------------------

func save_state() -> Dictionary:
	var eff_rows: Array[Dictionary] = []
	for inst: _ActiveEffect in _effects:
		eff_rows.append({
			"handle": inst.handle,
			"effect_id": String(inst.effect_id),
			"source_id": String(inst.source_id),
			"stacks": inst.stacks,
			"applied_at": inst.applied_at,
			"expire_at": null if is_inf(inst.expire_at) else inst.expire_at,
			"period": inst.period,
			"tick_origin": inst.tick_origin,
			"ticks_done": inst.ticks_done,
		})
	eff_rows.sort_custom(_sort_effect_row_by_handle)
	var cd_map := {}
	var cd_keys: Array[StringName] = []
	for raw_cd: Variant in _cooldowns:
		cd_keys.append(StringName(raw_cd))
	cd_keys.sort_custom(_sort_string_name)
	for cd_id: StringName in cd_keys:
		cd_map[String(cd_id)] = (_cooldowns[cd_id] as _CooldownEntry).end_at
	var act_rows: Array[Dictionary] = []
	var act_keys: Array[StringName] = []
	for raw_act: Variant in _active_abilities:
		act_keys.append(StringName(raw_act))
	act_keys.sort_custom(_sort_string_name)
	for ab_id: StringName in act_keys:
		act_rows.append({"ability_id": String(ab_id), "end_at": (_active_abilities[ab_id] as _ActiveAbility).end_at})
	var loose_map := {}
	var loose_keys: Array[StringName] = []
	for raw_lt: Variant in _loose_tags:
		loose_keys.append(StringName(raw_lt))
	loose_keys.sort_custom(_sort_string_name)
	for lt: StringName in loose_keys:
		loose_map[String(lt)] = int(_loose_tags[lt])
	return {
		"schema": STATE_SCHEMA,
		"owner_id": String(owner_id),
		"sim_time": _sim_time,
		"pending_delta": _pending_delta,
		"next_handle": _next_handle,
		"next_seq": _next_seq,
		"attributes": attributes.save_state(),
		"loose_tags": loose_map,
		"active_effects": eff_rows,
		"cooldowns": cd_map,
		"active_abilities": act_rows,
	}


## Validates `data` completely before mutating state. Effects and abilities must be registered.
func load_state(data: Dictionary) -> Dictionary:
	var raw_schema: Variant = data.get("schema", null)
	if not _is_whole_num(raw_schema) or int(raw_schema) != STATE_SCHEMA:
		return {"ok": false, "error": "unsupported ability state schema"}
	var raw_oid: Variant = data.get("owner_id", String(owner_id))
	if typeof(raw_oid) != TYPE_STRING:
		return {"ok": false, "error": "owner_id must be String"}
	var pending: Variant = data.get("pending_delta", 0.0)
	if not _is_finite_num(pending) or float(pending) < 0.0:
		return {"ok": false, "error": "invalid pending time"}
	var raw_time: Variant = data.get("sim_time", null)
	if not _is_finite_num(raw_time) or float(raw_time) < 0.0:
		return {"ok": false, "error": "sim_time must be finite and >= 0"}
	var raw_nh: Variant = data.get("next_handle", null)
	var raw_ns: Variant = data.get("next_seq", null)
	if not _is_whole_num(raw_nh) or int(raw_nh) < 1 or not _is_whole_num(raw_ns) or int(raw_ns) < 1:
		return {"ok": false, "error": "invalid handle or sequence counter"}
	var raw_attrs: Variant = data.get("attributes", null)
	if typeof(raw_attrs) != TYPE_DICTIONARY:
		return {"ok": false, "error": "missing attributes dictionary"}
	var raw_loose: Variant = data.get("loose_tags", {})
	if typeof(raw_loose) != TYPE_DICTIONARY:
		return {"ok": false, "error": "loose_tags must be Dictionary"}
	for lt_k: Variant in (raw_loose as Dictionary):
		if typeof(lt_k) != TYPE_STRING or String(lt_k).is_empty():
			return {"ok": false, "error": "loose_tags keys must be non-empty String"}
		var lt_v: Variant = (raw_loose as Dictionary)[lt_k]
		if not _is_whole_num(lt_v) or int(lt_v) < 0:
			return {"ok": false, "error": "loose_tags counts must be non-negative int"}
	var raw_effects: Variant = data.get("active_effects", [])
	if typeof(raw_effects) != TYPE_ARRAY:
		return {"ok": false, "error": "active_effects must be Array"}
	var seen_handles: Dictionary = {}
	for row_v: Variant in (raw_effects as Array):
		if typeof(row_v) != TYPE_DICTIONARY:
			return {"ok": false, "error": "effect entry must be Dictionary"}
		var row := row_v as Dictionary
		var raw_eid: Variant = row.get("effect_id", null)
		if typeof(raw_eid) != TYPE_STRING or String(raw_eid).is_empty():
			return {"ok": false, "error": "effect_id must be non-empty String"}
		var eid := StringName(String(raw_eid))
		if not _effect_catalog.has(eid):
			return {"ok": false, "error": "unknown effect_id '%s'" % String(eid)}
		var eff_def: Effect = _effect_catalog[eid]
		if eff_def.duration_policy == Effect.DurationPolicy.INSTANT:
			return {"ok": false, "error": "instant effect '%s' cannot appear in active_effects" % String(eid)}
		var raw_sid: Variant = row.get("source_id", "")
		if typeof(raw_sid) != TYPE_STRING:
			return {"ok": false, "error": "source_id must be String"}
		var raw_h: Variant = row.get("handle", null)
		var raw_st: Variant = row.get("stacks", null)
		if not _is_whole_num(raw_h) or not _is_whole_num(raw_st):
			return {"ok": false, "error": "effect handle and stacks must be int"}
		var row_h := int(raw_h)
		var row_st := int(raw_st)
		if row_h < 1 or row_st < 1 or row_st > eff_def.max_stacks or seen_handles.has(row_h):
			return {"ok": false, "error": "invalid or duplicate effect handle or stacks"}
		seen_handles[row_h] = true
		var exp_v: Variant = row.get("expire_at", null)
		if typeof(exp_v) == TYPE_NIL:
			if eff_def.duration_policy == Effect.DurationPolicy.TIMED:
				return {"ok": false, "error": "timed effect '%s' requires finite expire_at" % String(eid)}
		elif not _is_finite_num(exp_v):
			return {"ok": false, "error": "invalid expire_at"}
		var per_v: Variant = row.get("period", eff_def.period)
		if not _is_finite_num(per_v) or float(per_v) < 0.0 or (float(per_v) > 0.0 and float(per_v) < Effect.MIN_PERIOD):
			return {"ok": false, "error": "invalid period"}
		var app_v: Variant = row.get("applied_at", float(raw_time))
		var orig_v: Variant = row.get("tick_origin", float(raw_time))
		if not _is_finite_num(app_v) or not _is_finite_num(orig_v):
			return {"ok": false, "error": "invalid applied_at or tick_origin"}
		var td_v: Variant = row.get("ticks_done", 0)
		if not _is_whole_num(td_v) or int(td_v) < 0:
			return {"ok": false, "error": "invalid ticks_done"}
	var raw_cds: Variant = data.get("cooldowns", {})
	if typeof(raw_cds) != TYPE_DICTIONARY:
		return {"ok": false, "error": "cooldowns must be Dictionary"}
	for cd_k: Variant in (raw_cds as Dictionary):
		if typeof(cd_k) != TYPE_STRING or String(cd_k).is_empty():
			return {"ok": false, "error": "cooldown key must be non-empty String"}
		var cd_v: Variant = (raw_cds as Dictionary)[cd_k]
		if not _is_finite_num(cd_v):
			return {"ok": false, "error": "invalid cooldown timestamp"}
	var raw_acts: Variant = data.get("active_abilities", [])
	if typeof(raw_acts) != TYPE_ARRAY:
		return {"ok": false, "error": "active_abilities must be Array"}
	var seen_abilities: Dictionary = {}
	for act_v: Variant in (raw_acts as Array):
		if typeof(act_v) != TYPE_DICTIONARY:
			return {"ok": false, "error": "active_abilities entry must be Dictionary"}
		var raw_aid: Variant = (act_v as Dictionary).get("ability_id", null)
		if typeof(raw_aid) != TYPE_STRING or String(raw_aid).is_empty():
			return {"ok": false, "error": "active ability_id must be non-empty String"}
		var aid := StringName(String(raw_aid))
		if not _abilities.has(aid) or seen_abilities.has(aid):
			return {"ok": false, "error": "unknown or duplicate active ability '%s'" % String(aid)}
		seen_abilities[aid] = true
		var end_v: Variant = (act_v as Dictionary).get("end_at", null)
		if not _is_finite_num(end_v):
			return {"ok": false, "error": "invalid active ability end_at"}
	var probe_attrs := AttributeSet.new()
	var attr_res := probe_attrs.load_state(raw_attrs as Dictionary, true)
	if not bool(attr_res["ok"]):
		return attr_res

	# All checks passed: apply atomically.
	attributes.load_state(raw_attrs as Dictionary, true)
	_effects.clear()
	_effect_by_handle.clear()
	_cooldowns.clear()
	_active_abilities.clear()
	_tag_counts.clear()
	_loose_tags.clear()
	_blocked_ability_tag_counts.clear()
	owner_id = StringName(String(raw_oid))
	_sim_time = float(raw_time)
	_pending_delta = float(pending)
	_next_handle = int(raw_nh)
	_next_seq = int(raw_ns)
	for lt_k2: Variant in (raw_loose as Dictionary):
		var lt_name := StringName(String(lt_k2))
		var lt_cnt := int((raw_loose as Dictionary)[lt_k2])
		if lt_cnt > 0:
			_loose_tags[lt_name] = lt_cnt
			_tag_counts[lt_name] = int(_tag_counts.get(lt_name, 0)) + lt_cnt
	attributes.begin_batch()
	for row_v2: Variant in (raw_effects as Array):
		var row2 := row_v2 as Dictionary
		var eff: Effect = _effect_catalog[StringName(String(row2["effect_id"]))]
		var inst := _ActiveEffect.new()
		inst.handle = int(row2["handle"])
		inst.effect = eff
		inst.effect_id = eff.effect_id
		inst.source_id = StringName(String(row2.get("source_id", "")))
		inst.stacks = int(row2["stacks"])
		inst.applied_at = float(row2.get("applied_at", _sim_time))
		var exp2: Variant = row2.get("expire_at", null)
		inst.expire_at = INF if typeof(exp2) == TYPE_NIL else float(exp2)
		inst.period = float(row2.get("period", eff.period))
		inst.tick_origin = float(row2.get("tick_origin", inst.applied_at))
		inst.ticks_done = int(row2.get("ticks_done", 0))
		inst.next_tick_at = inst.tick_origin + float(inst.ticks_done + 1) * inst.period if inst.period > 0.0 else INF
		inst.slot = _effects.size()
		_effects.append(inst)
		_effect_by_handle[inst.handle] = inst
		if inst.handle >= _next_handle:
			_next_handle = inst.handle + 1
		_attach_effect_modifiers(inst)
		for g_tag: StringName in eff.granted_tags:
			inst.granted_tags.append(g_tag)
			_tag_counts[g_tag] = int(_tag_counts.get(g_tag, 0)) + 1
	attributes.end_batch()
	# Clamp derived values only. A temporary cap must not destroy a saved, recoverable base.
	attributes.finalize_clamps(false)
	for cd_k2: Variant in (raw_cds as Dictionary):
		var cd_name := StringName(String(cd_k2))
		var cd_entry := _CooldownEntry.new()
		cd_entry.ability_id = cd_name
		cd_entry.end_at = float((raw_cds as Dictionary)[cd_k2])
		if _abilities.has(cd_name):
			cd_entry.cooldown_tag = (_abilities[cd_name] as Ability).cooldown_tag
		_cooldowns[cd_name] = cd_entry
		if cd_entry.cooldown_tag != &"":
			_tag_counts[cd_entry.cooldown_tag] = int(_tag_counts.get(cd_entry.cooldown_tag, 0)) + 1
	for act_v2: Variant in (raw_acts as Array):
		var act2 := act_v2 as Dictionary
		var aid2 := StringName(String(act2["ability_id"]))
		var ab2: Ability = _abilities[aid2]
		var act_entry := _ActiveAbility.new()
		act_entry.ability_id = aid2
		act_entry.end_at = float(act2["end_at"])
		for a_tag2: StringName in ab2.ability_tags:
			act_entry.granted_tags.append(a_tag2)
			_tag_counts[a_tag2] = int(_tag_counts.get(a_tag2, 0)) + 1
		for b_tag2: StringName in ab2.block_abilities_with_tags:
			act_entry.blocked_tags.append(b_tag2)
			_blocked_ability_tag_counts[b_tag2] = int(_blocked_ability_tag_counts.get(b_tag2, 0)) + 1
		_active_abilities[aid2] = act_entry
	_recompute_next_wake()
	state_changed.emit()
	return {"ok": true}


func aaa_save_state() -> Dictionary:
	return save_state()


func aaa_load_state(state: Dictionary) -> void:
	load_state(state)


func replay_events_on_self(events: Array, end_time: float = -1.0) -> Dictionary:
	var key := String(owner_id)
	return replay_events({key: self}, events, end_time)


# Replay timestamps are absolute. A saved step may already include part of this interval.
func _replay_until(target: float) -> bool:
	if target + TIME_EPS < _sim_time:
		return false
	_advance_to(maxf(_sim_time, target))
	return is_instance_valid(self) and absf(_sim_time - target) <= TIME_EPS and _next_wake_time > target + TIME_EPS


## Replays a co-op event list across `owners` (`owner_id String -> AaaAbilityOwner`) up to `end_time`.
static func replay_events(owners: Dictionary, events: Array, end_time: float = -1.0) -> Dictionary:
	if owners.is_empty():
		return {"ok": false, "error": "owners dictionary is empty"}
	if not is_finite(end_time):
		return {"ok": false, "error": "end_time must be finite"}
	var owner_keys: Array[String] = []
	for raw_k: Variant in owners:
		if typeof(raw_k) != TYPE_STRING:
			return {"ok": false, "error": "owners keys must be String"}
		var k := String(raw_k)
		var candidate: Variant = owners[raw_k]
		if typeof(candidate) == TYPE_NIL or not is_instance_valid(candidate) or not (candidate is Node) or not (candidate as Node).has_method(&"_replay_until"):
			return {"ok": false, "error": "invalid owner '%s'" % k}
		owner_keys.append(k)
	owner_keys.sort()
	var prev_time := -1.0
	var applied := 0
	for ev_v: Variant in events:
		if typeof(ev_v) != TYPE_DICTIONARY:
			return {"ok": false, "error": "event entry must be Dictionary"}
		var ev := ev_v as Dictionary
		var raw_t: Variant = ev.get("time", null)
		if not _is_finite_num(raw_t) or float(raw_t) < 0.0:
			return {"ok": false, "error": "event time must be finite and >= 0"}
		var ev_time := float(raw_t)
		if prev_time >= 0.0 and ev_time + TIME_EPS < prev_time:
			return {"ok": false, "error": "event timestamps must be non-decreasing"}
		if end_time >= 0.0 and ev_time > end_time + TIME_EPS:
			break
		prev_time = ev_time
		var raw_oid: Variant = ev.get("owner_id", null)
		if typeof(raw_oid) != TYPE_STRING or not owners.has(String(raw_oid)):
			return {"ok": false, "error": "unknown or invalid owner_id in event"}
		var oid := String(raw_oid)
		for ok_key: String in owner_keys:
			var o_v: Variant = owners[ok_key]
			if typeof(o_v) == TYPE_NIL or not is_instance_valid(o_v):
				return {"ok": false, "error": "owner '%s' was freed during replay" % ok_key}
			var o_node := o_v as Node
			if not bool(o_node.call(&"_replay_until", ev_time)):
				return {"ok": false, "error": "owner could not complete replay step"}
		var actor_v: Variant = owners[oid]
		if typeof(actor_v) == TYPE_NIL or not is_instance_valid(actor_v):
			return {"ok": false, "error": "owner '%s' was freed before event" % oid}
		var exec_res: Dictionary = (actor_v as Node).call(&"_replay_single_event", ev, owners)
		if not bool(exec_res["ok"]):
			return exec_res
		applied += 1
	if end_time >= 0.0:
		for ok_key2: String in owner_keys:
			var o_v2: Variant = owners[ok_key2]
			if typeof(o_v2) == TYPE_NIL or not is_instance_valid(o_v2):
				return {"ok": false, "error": "owner '%s' was freed before end_time" % ok_key2}
			var o_node2 := o_v2 as Node
			if not bool(o_node2.call(&"_replay_until", end_time)):
				return {"ok": false, "error": "owner could not complete replay step"}
	return {"ok": true, "events_replayed": applied}


# --- Internal helpers -------------------------------------------------------------------------

func _replay_single_event(ev: Dictionary, owners: Dictionary) -> Dictionary:
	var raw_kind: Variant = ev.get("kind", null)
	if typeof(raw_kind) != TYPE_STRING:
		return {"ok": false, "error": "event kind must be String"}
	var kind := String(raw_kind)
	_suppress_record_depth += 1
	var res := {"ok": true}
	match kind:
		"set_base":
			var raw_attr: Variant = ev.get("attr", null)
			var raw_v: Variant = ev.get("value", null)
			if typeof(raw_attr) != TYPE_STRING or not _is_finite_num(raw_v) or not set_attribute_base(StringName(String(raw_attr)), float(raw_v)):
				res = {"ok": false, "error": "replay set_base failed"}
		"apply_effect":
			var raw_eid: Variant = ev.get("effect_id", null)
			var raw_sid: Variant = ev.get("source_id", "")
			if typeof(raw_eid) != TYPE_STRING or typeof(raw_sid) != TYPE_STRING:
				res = {"ok": false, "error": "replay apply_effect invalid fields"}
			else:
				var eid := StringName(String(raw_eid))
				if not _effect_catalog.has(eid):
					res = {"ok": false, "error": "replay unknown effect_id '%s'" % String(eid)}
				else:
					var sid_str := String(raw_sid)
					var src_node: Variant = null
					if not sid_str.is_empty() and owners.has(sid_str):
						src_node = owners[sid_str]
					if apply_effect(_effect_catalog[eid] as Effect, src_node, StringName(sid_str)) == INVALID_HANDLE:
						res = {"ok": false, "error": "replay apply_effect '%s' failed" % String(eid)}
		"remove_effect":
			var raw_h: Variant = ev.get("handle", null)
			if not _is_whole_num(raw_h) or not remove_effect(int(raw_h)):
				res = {"ok": false, "error": "replay remove_effect failed"}
		"remove_by_tag":
			var raw_t: Variant = ev.get("tag", null)
			if typeof(raw_t) != TYPE_STRING or String(raw_t).is_empty():
				res = {"ok": false, "error": "replay remove_by_tag invalid tag"}
			else:
				remove_effects_with_tag(StringName(String(raw_t)))
		"activate_ability":
			var raw_aid: Variant = ev.get("ability_id", null)
			var raw_tid: Variant = ev.get("target_id", "")
			if typeof(raw_aid) != TYPE_STRING or typeof(raw_tid) != TYPE_STRING:
				res = {"ok": false, "error": "replay activate_ability invalid fields"}
			else:
				var aid := StringName(String(raw_aid))
				var tid_str := String(raw_tid)
				var tgt_node: Variant = null
				if not tid_str.is_empty():
					if not owners.has(tid_str):
						res = {"ok": false, "error": "replay unknown target_id '%s'" % tid_str}
					else:
						tgt_node = owners[tid_str]
				if bool(res["ok"]):
					var act_res := activate_ability(aid, tgt_node)
					if not bool(act_res["ok"]):
						res = {"ok": false, "error": "replay activate_ability '%s' failed: %s" % [String(aid), String(act_res.get("code", ""))]}
		"cancel_ability":
			var raw_cid: Variant = ev.get("ability_id", null)
			if typeof(raw_cid) != TYPE_STRING or not cancel_ability(StringName(String(raw_cid))):
				res = {"ok": false, "error": "replay cancel_ability failed"}
		"cancel_abilities_by_tags":
			var raw_tags: Variant = ev.get("tags", null)
			if typeof(raw_tags) != TYPE_ARRAY:
				res = {"ok": false, "error": "replay cancel_abilities_by_tags invalid tags"}
			else:
				var parsed_tags: Array[StringName] = []
				for tv: Variant in (raw_tags as Array):
					if typeof(tv) != TYPE_STRING or String(tv).is_empty():
						res = {"ok": false, "error": "replay cancel_abilities_by_tags non-string tag"}
						break
					parsed_tags.append(StringName(String(tv)))
				if bool(res["ok"]):
					cancel_abilities_with_tags(parsed_tags)
		"stop_all_abilities":
			stop_all_abilities()
		"clear_all":
			clear_all()
		"revoke_ability":
			var raw_rid: Variant = ev.get("ability_id", null)
			if typeof(raw_rid) != TYPE_STRING or not revoke_ability(StringName(String(raw_rid))):
				res = {"ok": false, "error": "replay revoke_ability failed"}
		"add_tag":
			var raw_at: Variant = ev.get("tag", null)
			if typeof(raw_at) != TYPE_STRING or not add_tag(StringName(String(raw_at))):
				res = {"ok": false, "error": "replay add_tag failed"}
		"remove_tag":
			var raw_rt: Variant = ev.get("tag", null)
			if typeof(raw_rt) != TYPE_STRING or not remove_tag(StringName(String(raw_rt))):
				res = {"ok": false, "error": "replay remove_tag failed"}
		_:
			res = {"ok": false, "error": "unknown replay event kind '%s'" % kind}
	if is_instance_valid(self) and _suppress_record_depth > 0:
		_suppress_record_depth -= 1
	return res


func _push_suppress_record() -> void:
	_suppress_record_depth += 1


func _pop_suppress_record() -> void:
	if _suppress_record_depth > 0:
		_suppress_record_depth -= 1


func _record(kind: String, fields: Dictionary) -> void:
	if not record_events or _suppress_record_depth > 0:
		return
	var ev := {"seq": _next_seq, "time": _sim_time, "owner_id": String(owner_id), "kind": kind}
	_next_seq += 1
	for k: Variant in fields:
		ev[k] = fields[k]
	if _use_external_sink:
		_event_sink.append(ev)
	else:
		if max_event_log_size > 0 and _event_log.size() >= max_event_log_size:
			_event_log.pop_front()
		_event_log.append(ev)


func _find_stack_target(effect: Effect, resolved_source_id: StringName) -> _ActiveEffect:
	if effect.stacking_policy == Effect.StackingPolicy.NONE:
		return null
	for inst: _ActiveEffect in _effects:
		if inst.effect_id != effect.effect_id:
			continue
		if effect.stacking_policy == Effect.StackingPolicy.AGGREGATE_BY_TARGET:
			return inst
		if effect.stacking_policy == Effect.StackingPolicy.AGGREGATE_BY_SOURCE and inst.source_id == resolved_source_id:
			return inst
	return null


func _stack_into(inst: _ActiveEffect, effect: Effect, resolved_source_id: StringName) -> int:
	if inst.stacks >= effect.max_stacks and effect.stack_overflow_policy == Effect.StackOverflowPolicy.REJECT:
		return INVALID_HANDLE
	var old_stacks := inst.stacks
	if inst.stacks < effect.max_stacks:
		inst.stacks += 1
		_update_effect_modifiers(inst)
		if not is_instance_valid(self):
			return inst.handle
	if effect.duration_policy == Effect.DurationPolicy.TIMED:
		match effect.stack_duration_policy:
			Effect.StackDurationPolicy.REFRESH_ON_STACK:
				inst.expire_at = _sim_time + effect.duration
			Effect.StackDurationPolicy.EXTEND_ON_STACK:
				var cap := _sim_time + effect.duration * float(effect.max_stacks)
				inst.expire_at = minf(inst.expire_at + effect.duration, cap)
			Effect.StackDurationPolicy.NEVER_REFRESH:
				pass
	_recompute_next_wake()
	_record("apply_effect", {"effect_id": String(effect.effect_id), "source_id": String(resolved_source_id)})
	effect_stacked.emit(inst.handle, inst.effect_id, old_stacks, inst.stacks)
	if is_instance_valid(self):
		state_changed.emit()
	return inst.handle


func _attach_effect_modifiers(inst: _ActiveEffect) -> void:
	var count := inst.effect.modifiers.size()
	if count == 0:
		return
	# Store every handle before a change listener can remove the effect, even for one modifier.
	attributes.begin_batch()
	for entry: Dictionary in inst.effect.modifiers:
		var attr_name := StringName(entry["attribute"])
		var op := int(entry["op"])
		var val := Effect.scaled_value(op, float(entry["value"]), inst.stacks)
		var prio := int(entry.get("priority", 0))
		var mh := attributes.add_modifier(attr_name, op, val, prio, inst.handle)
		inst.mod_handles.append(mh)
	attributes.end_batch()


func _update_effect_modifiers(inst: _ActiveEffect) -> void:
	var count := inst.mod_handles.size()
	if count == 0:
		return
	if count > 1:
		attributes.begin_batch()
	var idx := 0
	for entry: Dictionary in inst.effect.modifiers:
		if idx >= count:
			break
		var mh := inst.mod_handles[idx]
		if mh != AttributeSet.INVALID_HANDLE:
			var op := int(entry["op"])
			var val := Effect.scaled_value(op, float(entry["value"]), inst.stacks)
			attributes.update_modifier_value(mh, val)
		idx += 1
	if count > 1:
		attributes.end_batch()


func _apply_instant_modifiers(mods: Array[Dictionary], stacks: int) -> void:
	var count := mods.size()
	if count == 0:
		return
	if count > 1:
		attributes.begin_batch()
	for entry: Dictionary in mods:
		var attr_name := StringName(entry["attribute"])
		if not attributes.has_attribute(attr_name):
			continue
		var op := int(entry["op"])
		var scaled := Effect.scaled_value(op, float(entry["value"]), stacks)
		var cur_base := attributes.get_base(attr_name)
		match op:
			AttributeSet.ModifierOp.ADD:
				attributes.set_base(attr_name, cur_base + scaled)
			AttributeSet.ModifierOp.PERCENT_ADD:
				attributes.set_base(attr_name, cur_base * (1.0 + scaled))
			AttributeSet.ModifierOp.MULTIPLY:
				attributes.set_base(attr_name, cur_base * scaled)
			AttributeSet.ModifierOp.OVERRIDE:
				attributes.set_base(attr_name, scaled)
	if count > 1:
		attributes.end_batch()


func _remove_effect_internal(handle: int, expired: bool, defer_sync: bool = false) -> bool:
	if not _effect_by_handle.has(handle):
		return false
	var inst: _ActiveEffect = _effect_by_handle[handle]
	_effect_by_handle.erase(handle)
	var last_idx := _effects.size() - 1
	if inst.slot >= 0 and inst.slot <= last_idx and _effects[inst.slot] == inst:
		if inst.slot != last_idx:
			var moved := _effects[last_idx]
			_effects[inst.slot] = moved
			moved.slot = inst.slot
		_effects.pop_back()
	else:
		_effects.erase(inst)
	inst.slot = -1
	var mh_count := inst.mod_handles.size()
	if mh_count > 0:
		if mh_count > 1:
			attributes.begin_batch()
		for mh: int in inst.mod_handles:
			if mh != AttributeSet.INVALID_HANDLE:
				attributes.remove_modifier(mh)
		if mh_count > 1:
			attributes.end_batch()
		inst.mod_handles.clear()
		if not is_instance_valid(self):
			return true
	for g_tag: StringName in inst.granted_tags:
		_dec_tag(g_tag)
		if not is_instance_valid(self):
			return true
	if not defer_sync:
		_recompute_next_wake()
	effect_removed.emit(handle, inst.effect_id, expired)
	if not defer_sync and is_instance_valid(self):
		state_changed.emit()
	return true


func _end_active_ability(ability_id: StringName, canceled: bool) -> void:
	if not _active_abilities.has(ability_id):
		return
	var act: _ActiveAbility = _active_abilities[ability_id]
	_active_abilities.erase(ability_id)
	for b_tag: StringName in act.blocked_tags:
		var next_b := int(_blocked_ability_tag_counts.get(b_tag, 0)) - 1
		if next_b <= 0:
			_blocked_ability_tag_counts.erase(b_tag)
		else:
			_blocked_ability_tag_counts[b_tag] = next_b
	for a_tag: StringName in act.granted_tags:
		_dec_tag(a_tag)
		if not is_instance_valid(self):
			return
	if canceled:
		ability_canceled.emit(ability_id)
	else:
		ability_ended.emit(ability_id)


func _end_cooldown(ability_id: StringName) -> void:
	if not _cooldowns.has(ability_id):
		return
	var cd_entry: _CooldownEntry = _cooldowns[ability_id]
	_cooldowns.erase(ability_id)
	if cd_entry.cooldown_tag != &"":
		_dec_tag(cd_entry.cooldown_tag)


func _inc_tag(tag: StringName) -> void:
	var next_c := int(_tag_counts.get(tag, 0)) + 1
	_tag_counts[tag] = next_c
	tag_changed.emit(tag, next_c)


func _dec_tag(tag: StringName) -> void:
	var cur_c := int(_tag_counts.get(tag, 0))
	if cur_c <= 0:
		return
	var next_c := cur_c - 1
	if next_c == 0:
		_tag_counts.erase(tag)
	else:
		_tag_counts[tag] = next_c
	tag_changed.emit(tag, next_c)


func _recompute_next_wake() -> void:
	var wake := INF
	for inst: _ActiveEffect in _effects:
		if inst.expire_at < wake:
			wake = inst.expire_at
		if inst.next_tick_at < wake:
			wake = inst.next_tick_at
	if not _cooldowns.is_empty():
		for cd_k: Variant in _cooldowns:
			var cd_end := (_cooldowns[cd_k] as _CooldownEntry).end_at
			if cd_end < wake:
				wake = cd_end
	if not _active_abilities.is_empty():
		for ab_k: Variant in _active_abilities:
			var act_end := (_active_abilities[ab_k] as _ActiveAbility).end_at
			if act_end < wake:
				wake = act_end
	_next_wake_time = wake
	_sync_processing()


func _sync_processing() -> void:
	var want := is_inside_tree() and (is_finite(_next_wake_time) or _pending_delta > 0.0)
	if is_processing() != want:
		set_process(want)


static func _is_earlier_event(
	t_a: float, kind_a: int, handle_a: int, id_a: StringName,
	t_b: float, kind_b: int, handle_b: int, id_b: StringName
) -> bool:
	if kind_b == -1:
		return true
	if t_a + TIME_EPS < t_b:
		return true
	if t_b + TIME_EPS < t_a:
		return false
	if kind_a != kind_b:
		return kind_a < kind_b
	if handle_a != handle_b:
		return handle_a < handle_b
	return String(id_a) < String(id_b)


static func _is_finite_num(v: Variant) -> bool:
	var t := typeof(v)
	return (t == TYPE_FLOAT or t == TYPE_INT) and is_finite(float(v))


static func _is_whole_num(v: Variant) -> bool:
	var t := typeof(v)
	if t == TYPE_INT:
		return true
	if t == TYPE_FLOAT:
		var f := float(v)
		return is_finite(f) and f == floor(f)
	return false


static func _sort_string_name(a: StringName, b: StringName) -> bool:
	return String(a) < String(b)


static func _sort_effect_row_by_handle(a: Dictionary, b: Dictionary) -> bool:
	return int(a["handle"]) < int(b["handle"])
