class_name AaaAbilityOwner
extends Node
## Per-actor owner of attributes, active effects, reference-counted tags, abilities and cooldowns.
##
## Efficiency:
## - No autoload; `_process` is disabled whenever there are no timed/repeating effects, active
##   timed abilities or cooldowns (`is_processing() == false` while idle or holding infinite buffs).
## - When timers exist, `step(delta)` uses a single `_next_wake_time` guard (`O(1)` and zero
##   allocations on every frame where nothing expires or ticks).
## - Re-entrant listeners modifying effects, attributes or abilities mid-signal are safe: internal
##   state mutates before signals emit and multi-item loops iterate over handle snapshots.
## - State saves/loads as plain JSON-safe Dictionaries and records/replays deterministic co-op
##   event lists.

const AttributeSet := preload("res://addons/aaa_abilities/attribute_set.gd")
const Effect := preload("res://addons/aaa_abilities/effect.gd")
const Ability := preload("res://addons/aaa_abilities/ability.gd")

const INVALID_HANDLE := 0
const INSTANT_HANDLE := -1
const STATE_SCHEMA := 1
const TIME_EPS := 1.0e-9
const MAX_TICKS_PER_STEP := 1024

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

var attributes: AttributeSet = AttributeSet.new()

var _sim_time: float = 0.0
var _next_wake_time: float = INF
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
var _cooldowns: Dictionary = {}  # StringName -> float (end_at)
var _active_abilities: Dictionary = {}  # StringName -> float (end_at)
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
	var mod_handles: Array[int] = []
	var granted_tags: Array[StringName] = []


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
	if _active_abilities.has(ability_id):
		_end_active_ability(ability_id, true)
	if _cooldowns.has(ability_id):
		var ab: Ability = _abilities[ability_id]
		_cooldowns.erase(ability_id)
		if ab.cooldown_tag != &"":
			_dec_tag(ab.cooldown_tag)
	_abilities.erase(ability_id)
	_recompute_next_wake()
	state_changed.emit()
	return true


func has_ability(ability_id: StringName) -> bool:
	return _abilities.has(ability_id)


func set_attribute_base(attr_name: StringName, value: float) -> bool:
	if not attributes.set_base(attr_name, value):
		return false
	_record("set_base", {"attr": String(attr_name), "value": value})
	state_changed.emit()
	return true


# --- Reference-counted tags -------------------------------------------------------------------

func add_tag(tag: StringName) -> bool:
	if tag == &"":
		return false
	_loose_tags[tag] = int(_loose_tags.get(tag, 0)) + 1
	_inc_tag(tag)
	_record("add_tag", {"tag": String(tag)})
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
	_dec_tag(tag)
	_record("remove_tag", {"tag": String(tag)})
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
	for raw_key: Variant in _tag_counts.keys():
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
	if source != null:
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
	_effect_catalog[effect.effect_id] = effect
	if not effect.cancel_effects_with_tags.is_empty():
		_suppress_record_depth += 1
		for cancel_tag: StringName in effect.cancel_effects_with_tags:
			remove_effects_with_tag(cancel_tag)
		_suppress_record_depth -= 1
		if not is_instance_valid(self):
			return INVALID_HANDLE
	if effect.duration_policy == Effect.DurationPolicy.INSTANT:
		_apply_instant_modifiers(effect.modifiers, 1)
		_record("apply_effect", {"effect_id": String(effect.effect_id), "source_id": String(resolved_source_id)})
		effect_applied.emit(INSTANT_HANDLE, effect.effect_id, 1)
		state_changed.emit()
		return INSTANT_HANDLE
	var existing := _find_stack_target(effect, resolved_source_id)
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
	_effects.append(inst)
	_effect_by_handle[inst.handle] = inst
	_attach_effect_modifiers(inst)
	for g_tag: StringName in effect.granted_tags:
		inst.granted_tags.append(g_tag)
		_inc_tag(g_tag)
	_recompute_next_wake()
	_record("apply_effect", {"effect_id": String(effect.effect_id), "source_id": String(resolved_source_id)})
	if effect.period > 0.0 and effect.execute_periodic_on_apply and not effect.periodic_modifiers.is_empty():
		_apply_instant_modifiers(effect.periodic_modifiers, inst.stacks)
		effect_ticked.emit(inst.handle, inst.effect_id, 0)
		if not is_instance_valid(self):
			return inst.handle
	effect_applied.emit(inst.handle, inst.effect_id, inst.stacks)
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
	if obj == null or not is_instance_valid(obj):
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
	if target != null and (not is_instance_valid(target) or not (target is Node) or not (target as Node).has_method(&"apply_effect")):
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
	for entry: Dictionary in ab.costs:
		var attr_name := StringName(entry["attribute"])
		var amount := float(entry["amount"])
		if not attributes.has_attribute(attr_name) or attributes.get_value(attr_name) < amount:
			return {"ok": false, "code": "insufficient_cost", "attribute": String(attr_name)}
	return {"ok": true}


func activate_ability(ability_id: StringName, target: Variant = null) -> Dictionary:
	var check := can_activate_ability(ability_id, target)
	if not check["ok"]:
		return check
	var ab: Ability = _abilities[ability_id]
	var target_node: Node = self if target == null else (target as Node)
	var target_id := ""
	if target_node != self:
		if target_node.has_method(&"get_owner_id"):
			target_id = String(target_node.call(&"get_owner_id"))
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
	attributes.begin_batch()
	for entry: Dictionary in ab.costs:
		attributes.modify_base(StringName(entry["attribute"]), -float(entry["amount"]))
	attributes.end_batch()
	if ab.cooldown > 0.0:
		var had_cd := _cooldowns.has(ability_id)
		_cooldowns[ability_id] = _sim_time + ab.cooldown
		if not had_cd and ab.cooldown_tag != &"":
			_inc_tag(ab.cooldown_tag)
	if ab.active_duration > 0.0:
		if _active_abilities.has(ability_id):
			_end_active_ability(ability_id, true)
		_active_abilities[ability_id] = _sim_time + ab.active_duration
		for a_tag: StringName in ab.ability_tags:
			_inc_tag(a_tag)
		for b_tag: StringName in ab.block_abilities_with_tags:
			_blocked_ability_tag_counts[b_tag] = int(_blocked_ability_tag_counts.get(b_tag, 0)) + 1
	_recompute_next_wake()
	var applied_handles: Array[int] = []
	for res: Resource in ab.effects_on_activate:
		if not is_instance_valid(target_node):
			break
		var eff := res as Effect
		if eff != null:
			var h: int = int(target_node.call(&"apply_effect", eff, self, owner_id))
			applied_handles.append(h)
	if target_suppressed and is_instance_valid(target_node):
		target_node.call(&"_pop_suppress_record")
	_suppress_record_depth -= 1
	if is_instance_valid(self):
		ability_activated.emit(ability_id, target_node if is_instance_valid(target_node) else null)
		state_changed.emit()
	return {"ok": true, "applied_handles": applied_handles}


func cancel_ability(ability_id: StringName) -> bool:
	if not _active_abilities.has(ability_id):
		return false
	_record("cancel_ability", {"ability_id": String(ability_id)})
	_end_active_ability(ability_id, true)
	_recompute_next_wake()
	state_changed.emit()
	return true


func cancel_abilities_with_tags(tags: Array[StringName]) -> int:
	if tags.is_empty() or _active_abilities.is_empty():
		return 0
	var to_cancel: Array[StringName] = []
	for raw_id: Variant in _active_abilities.keys():
		var ab_id := StringName(raw_id)
		var ab: Ability = _abilities[ab_id]
		var matched := false
		for tag: StringName in ab.ability_tags:
			if tags.has(tag):
				matched = true
				break
		if matched:
			to_cancel.append(ab_id)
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
	var ids: Array[StringName] = []
	for raw_id: Variant in _active_abilities.keys():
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
	return maxf(0.0, float(_cooldowns[ability_id]) - _sim_time)


func get_abilities_summary() -> Array[Dictionary]:
	var ids: Array[StringName] = []
	for raw_id: Variant in _abilities.keys():
		ids.append(StringName(raw_id))
	ids.sort_custom(_sort_string_name)
	var out: Array[Dictionary] = []
	for ab_id: StringName in ids:
		var act_rem := 0.0
		if _active_abilities.has(ab_id):
			act_rem = maxf(0.0, float(_active_abilities[ab_id]) - _sim_time)
		out.append({
			"ability_id": String(ab_id),
			"active": _active_abilities.has(ab_id),
			"active_remaining": act_rem,
			"cooldown_remaining": get_cooldown_remaining(ab_id),
		})
	return out


## Removes all active effects, active abilities, cooldowns and loose tags; puts node to sleep.
func clear_all() -> void:
	var eff_handles: Array[int] = []
	for inst: _ActiveEffect in _effects:
		eff_handles.append(inst.handle)
	for h: int in eff_handles:
		if not is_instance_valid(self):
			return
		_remove_effect_internal(h, false)
	stop_all_abilities()
	if not is_instance_valid(self):
		return
	for raw_id: Variant in _cooldowns.keys():
		var ab_id := StringName(raw_id)
		if _abilities.has(ab_id):
			var ab: Ability = _abilities[ab_id]
			if ab.cooldown_tag != &"":
				_dec_tag(ab.cooldown_tag)
	_cooldowns.clear()
	var loose_keys: Array[StringName] = []
	for raw_tag: Variant in _loose_tags.keys():
		loose_keys.append(StringName(raw_tag))
	for lt: StringName in loose_keys:
		var cnt := int(_loose_tags[lt])
		_loose_tags.erase(lt)
		for _k in range(cnt):
			_dec_tag(lt)
	_recompute_next_wake()
	state_changed.emit()


# --- Simulation step (O(1) fast path when nothing is due) -------------------------------------

## Advances simulation time by `delta` seconds. Ignores non-finite or `<= 0.0` deltas.
func step(delta: float) -> void:
	if not is_finite(delta) or delta <= 0.0:
		return
	_sim_time += delta
	if _sim_time + TIME_EPS < _next_wake_time:
		return
	var changed := false
	# 1. Periodic ticks and effect expirations (snapshot handles for re-entrancy safety).
	var due_effects: Array[int] = []
	for inst: _ActiveEffect in _effects:
		if inst.next_tick_at <= _sim_time + TIME_EPS or inst.expire_at <= _sim_time + TIME_EPS:
			due_effects.append(inst.handle)
	for h: int in due_effects:
		if not is_instance_valid(self):
			return
		if not _effect_by_handle.has(h):
			continue
		var inst: _ActiveEffect = _effect_by_handle[h]
		if inst.period > 0.0:
			var tick_limit := minf(_sim_time, inst.expire_at)
			var ticks_this_step := 0
			while inst.next_tick_at <= tick_limit + TIME_EPS and ticks_this_step < MAX_TICKS_PER_STEP:
				inst.ticks_done += 1
				inst.next_tick_at = inst.tick_origin + float(inst.ticks_done + 1) * inst.period
				ticks_this_step += 1
				if not inst.effect.periodic_modifiers.is_empty():
					_apply_instant_modifiers(inst.effect.periodic_modifiers, inst.stacks)
				changed = true
				effect_ticked.emit(inst.handle, inst.effect_id, inst.ticks_done)
				if not is_instance_valid(self):
					return
				if not _effect_by_handle.has(h):
					break
				tick_limit = minf(_sim_time, inst.expire_at)
		if not _effect_by_handle.has(h):
			continue
		inst = _effect_by_handle[h]
		var exp_guard := 0
		while inst.expire_at <= _sim_time + TIME_EPS and exp_guard < MAX_TICKS_PER_STEP:
			exp_guard += 1
			if inst.effect.stack_expiration_policy == Effect.StackExpirationPolicy.REMOVE_SINGLE and inst.stacks > 1:
				var old_s := inst.stacks
				inst.stacks -= 1
				inst.expire_at += inst.effect.duration
				_update_effect_modifiers(inst)
				changed = true
				effect_stacked.emit(inst.handle, inst.effect_id, old_s, inst.stacks)
				if not is_instance_valid(self):
					return
				if not _effect_by_handle.has(h):
					break
				inst = _effect_by_handle[h]
			else:
				_remove_effect_internal(h, true)
				changed = true
				if not is_instance_valid(self):
					return
				break
	# 2. Active timed abilities finishing.
	if not _active_abilities.is_empty():
		var due_abs: Array[StringName] = []
		for raw_ab: Variant in _active_abilities.keys():
			if float(_active_abilities[raw_ab]) <= _sim_time + TIME_EPS:
				due_abs.append(StringName(raw_ab))
		for ab_id: StringName in due_abs:
			if not is_instance_valid(self):
				return
			if _active_abilities.has(ab_id) and float(_active_abilities[ab_id]) <= _sim_time + TIME_EPS:
				_end_active_ability(ab_id, false)
				changed = true
	# 3. Cooldowns finishing.
	if not _cooldowns.is_empty():
		var due_cds: Array[StringName] = []
		for raw_cd: Variant in _cooldowns.keys():
			if float(_cooldowns[raw_cd]) <= _sim_time + TIME_EPS:
				due_cds.append(StringName(raw_cd))
		for cd_id: StringName in due_cds:
			if not is_instance_valid(self):
				return
			if _cooldowns.has(cd_id) and float(_cooldowns[cd_id]) <= _sim_time + TIME_EPS:
				_cooldowns.erase(cd_id)
				if _abilities.has(cd_id):
					var ab: Ability = _abilities[cd_id]
					if ab.cooldown_tag != &"":
						_dec_tag(ab.cooldown_tag)
				changed = true
	if is_instance_valid(self):
		_recompute_next_wake()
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
	var cd_map := {}
	var cd_keys: Array[StringName] = []
	for raw_cd: Variant in _cooldowns.keys():
		cd_keys.append(StringName(raw_cd))
	cd_keys.sort_custom(_sort_string_name)
	for cd_id: StringName in cd_keys:
		cd_map[String(cd_id)] = float(_cooldowns[cd_id])
	var act_rows: Array[Dictionary] = []
	var act_keys: Array[StringName] = []
	for raw_act: Variant in _active_abilities.keys():
		act_keys.append(StringName(raw_act))
	act_keys.sort_custom(_sort_string_name)
	for ab_id: StringName in act_keys:
		act_rows.append({"ability_id": String(ab_id), "end_at": float(_active_abilities[ab_id])})
	var loose_map := {}
	var loose_keys: Array[StringName] = []
	for raw_lt: Variant in _loose_tags.keys():
		loose_keys.append(StringName(raw_lt))
	loose_keys.sort_custom(_sort_string_name)
	for lt: StringName in loose_keys:
		loose_map[String(lt)] = int(_loose_tags[lt])
	return {
		"schema": STATE_SCHEMA,
		"owner_id": String(owner_id),
		"sim_time": _sim_time,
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
	if int(data.get("schema", 0)) != STATE_SCHEMA:
		return {"ok": false, "error": "unsupported ability state schema"}
	var raw_time: Variant = data.get("sim_time", NAN)
	if not (raw_time is float or raw_time is int) or not is_finite(float(raw_time)) or float(raw_time) < 0.0:
		return {"ok": false, "error": "sim_time must be finite and >= 0"}
	var raw_nh: Variant = data.get("next_handle", 0)
	var raw_ns: Variant = data.get("next_seq", 0)
	if not (raw_nh is int or raw_nh is float) or int(raw_nh) < 1 or not (raw_ns is int or raw_ns is float) or int(raw_ns) < 1:
		return {"ok": false, "error": "invalid handle or sequence counter"}
	var raw_attrs: Variant = data.get("attributes", null)
	if not (raw_attrs is Dictionary):
		return {"ok": false, "error": "missing attributes dictionary"}
	var raw_effects: Variant = data.get("active_effects", [])
	if not (raw_effects is Array):
		return {"ok": false, "error": "active_effects must be Array"}
	var seen_handles: Dictionary = {}
	for row_v: Variant in (raw_effects as Array):
		if not (row_v is Dictionary):
			return {"ok": false, "error": "effect entry must be Dictionary"}
		var row := row_v as Dictionary
		var eid := StringName(String(row.get("effect_id", "")))
		if eid == &"" or not _effect_catalog.has(eid):
			return {"ok": false, "error": "unknown effect_id '%s'" % String(eid)}
		var row_h := int(row.get("handle", 0))
		if row_h < 1 or int(row.get("stacks", 0)) < 1 or seen_handles.has(row_h):
			return {"ok": false, "error": "invalid or duplicate effect handle or stacks"}
		seen_handles[row_h] = true
		var exp_v: Variant = row.get("expire_at", null)
		if exp_v != null and (not (exp_v is float or exp_v is int) or not is_finite(float(exp_v))):
			return {"ok": false, "error": "invalid expire_at"}
		var per_v: Variant = row.get("period", 0.0)
		if not (per_v is float or per_v is int) or not is_finite(float(per_v)) or float(per_v) < 0.0:
			return {"ok": false, "error": "invalid period"}
		var app_v: Variant = row.get("applied_at", _sim_time)
		var orig_v: Variant = row.get("tick_origin", _sim_time)
		if not (app_v is float or app_v is int) or not is_finite(float(app_v)):
			return {"ok": false, "error": "invalid applied_at"}
		if not (orig_v is float or orig_v is int) or not is_finite(float(orig_v)):
			return {"ok": false, "error": "invalid tick_origin"}
		if int(row.get("ticks_done", 0)) < 0:
			return {"ok": false, "error": "invalid ticks_done"}
	var raw_cds: Variant = data.get("cooldowns", {})
	if not (raw_cds is Dictionary):
		return {"ok": false, "error": "cooldowns must be Dictionary"}
	for cd_k: Variant in (raw_cds as Dictionary).keys():
		var cd_v: Variant = (raw_cds as Dictionary)[cd_k]
		if not (cd_v is float or cd_v is int) or not is_finite(float(cd_v)):
			return {"ok": false, "error": "invalid cooldown timestamp"}
	var raw_acts: Variant = data.get("active_abilities", [])
	if not (raw_acts is Array):
		return {"ok": false, "error": "active_abilities must be Array"}
	for act_v: Variant in (raw_acts as Array):
		if not (act_v is Dictionary):
			return {"ok": false, "error": "active_abilities entry must be Dictionary"}
		var aid := StringName(String((act_v as Dictionary).get("ability_id", "")))
		if not _abilities.has(aid):
			return {"ok": false, "error": "unknown active ability '%s'" % String(aid)}
		var end_v: Variant = (act_v as Dictionary).get("end_at", NAN)
		if not (end_v is float or end_v is int) or not is_finite(float(end_v)):
			return {"ok": false, "error": "invalid active ability end_at"}
	var raw_loose: Variant = data.get("loose_tags", {})
	if not (raw_loose is Dictionary):
		return {"ok": false, "error": "loose_tags must be Dictionary"}
	var probe_attrs := AttributeSet.new()
	var attr_res := probe_attrs.load_state(raw_attrs as Dictionary)
	if not attr_res["ok"]:
		return attr_res

	# All checks passed: apply cleanly.
	attributes.load_state(raw_attrs as Dictionary)
	_effects.clear()
	_effect_by_handle.clear()
	_cooldowns.clear()
	_active_abilities.clear()
	_tag_counts.clear()
	_loose_tags.clear()
	_blocked_ability_tag_counts.clear()
	owner_id = StringName(String(data.get("owner_id", String(owner_id))))
	_sim_time = float(raw_time)
	_next_handle = int(raw_nh)
	_next_seq = int(raw_ns)
	for lt_k: Variant in (raw_loose as Dictionary).keys():
		var lt_name := StringName(String(lt_k))
		var lt_cnt := int((raw_loose as Dictionary)[lt_k])
		if lt_name != &"" and lt_cnt > 0:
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
		inst.expire_at = INF if exp2 == null else float(exp2)
		inst.period = float(row2.get("period", eff.period))
		inst.tick_origin = float(row2.get("tick_origin", inst.applied_at))
		inst.ticks_done = int(row2.get("ticks_done", 0))
		inst.next_tick_at = inst.tick_origin + float(inst.ticks_done + 1) * inst.period if inst.period > 0.0 else INF
		_effects.append(inst)
		_effect_by_handle[inst.handle] = inst
		if inst.handle >= _next_handle:
			_next_handle = inst.handle + 1
		_attach_effect_modifiers(inst)
		for g_tag: StringName in eff.granted_tags:
			inst.granted_tags.append(g_tag)
			_tag_counts[g_tag] = int(_tag_counts.get(g_tag, 0)) + 1
	attributes.end_batch()
	for cd_k2: Variant in (raw_cds as Dictionary).keys():
		var cd_name := StringName(String(cd_k2))
		_cooldowns[cd_name] = float((raw_cds as Dictionary)[cd_k2])
		if _abilities.has(cd_name):
			var cd_ab: Ability = _abilities[cd_name]
			if cd_ab.cooldown_tag != &"":
				_tag_counts[cd_ab.cooldown_tag] = int(_tag_counts.get(cd_ab.cooldown_tag, 0)) + 1
	for act_v2: Variant in (raw_acts as Array):
		var act2 := act_v2 as Dictionary
		var aid2 := StringName(String(act2["ability_id"]))
		var ab2: Ability = _abilities[aid2]
		_active_abilities[aid2] = float(act2["end_at"])
		for a_tag2: StringName in ab2.ability_tags:
			_tag_counts[a_tag2] = int(_tag_counts.get(a_tag2, 0)) + 1
		for b_tag2: StringName in ab2.block_abilities_with_tags:
			_blocked_ability_tag_counts[b_tag2] = int(_blocked_ability_tag_counts.get(b_tag2, 0)) + 1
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


## Replays a co-op event list across `owners` (`owner_id String -> AaaAbilityOwner`) up to `end_time`.
static func replay_events(owners: Dictionary, events: Array, end_time: float = -1.0) -> Dictionary:
	if owners.is_empty():
		return {"ok": false, "error": "owners dictionary is empty"}
	if not is_finite(end_time):
		return {"ok": false, "error": "end_time must be finite"}
	var owner_keys: Array[String] = []
	for raw_k: Variant in owners.keys():
		var k := String(raw_k)
		var candidate: Variant = owners[raw_k]
		if not is_instance_valid(candidate) or not (candidate is Node) or not (candidate as Node).has_method(&"step"):
			return {"ok": false, "error": "invalid owner '%s'" % k}
		owner_keys.append(k)
	owner_keys.sort()
	var prev_time := -1.0
	var applied := 0
	for ev_v: Variant in events:
		if not (ev_v is Dictionary):
			return {"ok": false, "error": "event entry must be Dictionary"}
		var ev := ev_v as Dictionary
		var raw_t: Variant = ev.get("time", NAN)
		if not (raw_t is float or raw_t is int) or not is_finite(float(raw_t)) or float(raw_t) < 0.0:
			return {"ok": false, "error": "event time must be finite and >= 0"}
		var ev_time := float(raw_t)
		if prev_time >= 0.0 and ev_time + TIME_EPS < prev_time:
			return {"ok": false, "error": "event timestamps must be non-decreasing"}
		prev_time = ev_time
		var oid := String(ev.get("owner_id", ""))
		if not owners.has(oid):
			return {"ok": false, "error": "unknown owner_id '%s' in event" % oid}
		for ok_key: String in owner_keys:
			var o_node: Node = owners[ok_key]
			var o_t: float = float(o_node.call(&"get_sim_time"))
			if ev_time > o_t:
				o_node.call(&"step", ev_time - o_t)
		var actor: Node = owners[oid]
		var exec_res: Dictionary = actor.call(&"_replay_single_event", ev, owners)
		if not exec_res["ok"]:
			return exec_res
		applied += 1
	if end_time >= 0.0:
		for ok_key2: String in owner_keys:
			var o_node2: Node = owners[ok_key2]
			var o_t2: float = float(o_node2.call(&"get_sim_time"))
			if end_time > o_t2:
				o_node2.call(&"step", end_time - o_t2)
	return {"ok": true, "events_replayed": applied}


# --- Internal helpers -------------------------------------------------------------------------

func _replay_single_event(ev: Dictionary, owners: Dictionary) -> Dictionary:
	var kind := String(ev.get("kind", ""))
	_suppress_record_depth += 1
	var res := {"ok": true}
	match kind:
		"set_base":
			var raw_v: Variant = ev.get("value", null)
			if not (raw_v is float or raw_v is int) or not set_attribute_base(StringName(String(ev.get("attr", ""))), float(raw_v)):
				res = {"ok": false, "error": "replay set_base failed"}
		"apply_effect":
			var eid := StringName(String(ev.get("effect_id", "")))
			if not _effect_catalog.has(eid):
				res = {"ok": false, "error": "replay unknown effect_id '%s'" % String(eid)}
			else:
				var sid_str := String(ev.get("source_id", ""))
				var src_node: Node = owners[sid_str] if (not sid_str.is_empty() and owners.has(sid_str)) else null
				apply_effect(_effect_catalog[eid] as Effect, src_node, StringName(sid_str))
		"remove_effect":
			var raw_h: Variant = ev.get("handle", null)
			if not (raw_h is int or raw_h is float):
				res = {"ok": false, "error": "replay remove_effect missing handle"}
			else:
				remove_effect(int(raw_h))
		"remove_by_tag":
			remove_effects_with_tag(StringName(String(ev.get("tag", ""))))
		"activate_ability":
			var aid := StringName(String(ev.get("ability_id", "")))
			var tid_str := String(ev.get("target_id", ""))
			var tgt_node: Node = null
			if not tid_str.is_empty():
				if not owners.has(tid_str):
					res = {"ok": false, "error": "replay unknown target_id '%s'" % tid_str}
				else:
					tgt_node = owners[tid_str] as Node
			if res["ok"]:
				activate_ability(aid, tgt_node)
		"cancel_ability":
			cancel_ability(StringName(String(ev.get("ability_id", ""))))
		"add_tag":
			add_tag(StringName(String(ev.get("tag", ""))))
		"remove_tag":
			remove_tag(StringName(String(ev.get("tag", ""))))
		_:
			res = {"ok": false, "error": "unknown replay event kind '%s'" % kind}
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
	for k: Variant in fields.keys():
		ev[k] = fields[k]
	if _use_external_sink:
		_event_sink.append(ev)
	else:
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
	state_changed.emit()
	return inst.handle


func _attach_effect_modifiers(inst: _ActiveEffect) -> void:
	if inst.effect.modifiers.is_empty():
		return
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
	if inst.mod_handles.is_empty():
		return
	attributes.begin_batch()
	var idx := 0
	for entry: Dictionary in inst.effect.modifiers:
		if idx >= inst.mod_handles.size():
			break
		var mh := inst.mod_handles[idx]
		if mh != AttributeSet.INVALID_HANDLE:
			var op := int(entry["op"])
			var val := Effect.scaled_value(op, float(entry["value"]), inst.stacks)
			attributes.update_modifier_value(mh, val)
		idx += 1
	attributes.end_batch()


func _apply_instant_modifiers(mods: Array[Dictionary], stacks: int) -> void:
	if mods.is_empty():
		return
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
	attributes.end_batch()


func _remove_effect_internal(handle: int, expired: bool) -> bool:
	if not _effect_by_handle.has(handle):
		return false
	var inst: _ActiveEffect = _effect_by_handle[handle]
	_effect_by_handle.erase(handle)
	_effects.erase(inst)
	if not inst.mod_handles.is_empty():
		attributes.begin_batch()
		for mh: int in inst.mod_handles:
			if mh != AttributeSet.INVALID_HANDLE:
				attributes.remove_modifier(mh)
		attributes.end_batch()
		inst.mod_handles.clear()
	for g_tag: StringName in inst.granted_tags:
		_dec_tag(g_tag)
	_recompute_next_wake()
	effect_removed.emit(handle, inst.effect_id, expired)
	if is_instance_valid(self):
		state_changed.emit()
	return true


func _end_active_ability(ability_id: StringName, canceled: bool) -> void:
	if not _active_abilities.has(ability_id):
		return
	_active_abilities.erase(ability_id)
	if _abilities.has(ability_id):
		var ab: Ability = _abilities[ability_id]
		for a_tag: StringName in ab.ability_tags:
			_dec_tag(a_tag)
		for b_tag: StringName in ab.block_abilities_with_tags:
			var next_b := int(_blocked_ability_tag_counts.get(b_tag, 0)) - 1
			if next_b <= 0:
				_blocked_ability_tag_counts.erase(b_tag)
			else:
				_blocked_ability_tag_counts[b_tag] = next_b
	if canceled:
		ability_canceled.emit(ability_id)
	else:
		ability_ended.emit(ability_id)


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
	for raw_cd: Variant in _cooldowns.values():
		var cd_end := float(raw_cd)
		if cd_end < wake:
			wake = cd_end
	for raw_act: Variant in _active_abilities.values():
		var act_end := float(raw_act)
		if act_end < wake:
			wake = act_end
	_next_wake_time = wake
	_sync_processing()


func _sync_processing() -> void:
	var want := is_inside_tree() and is_finite(_next_wake_time)
	if is_processing() != want:
		set_process(want)


static func _sort_string_name(a: StringName, b: StringName) -> bool:
	return String(a) < String(b)
