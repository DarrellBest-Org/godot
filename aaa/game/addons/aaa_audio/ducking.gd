class_name AaaAudioDucking
extends RefCounted
## Smooth, frame-rate-independent bus ducking (G17).
##
## Rules map a trigger tag (a bus name or custom event tag) to a target AudioServer bus with
## attack, hold and release durations in seconds and an attenuation depth in dB (<= 0).
## Attenuation is applied through a dedicated `AudioEffectAmplify` owned by this instance so
## existing bus base volumes (such as Master trim or user volume sliders) are never overwritten
## and multiple instances stack cleanly. Zero per-frame allocation during `step(delta)`.

const MIN_DB := -80.0
const EPS_DB := 0.0005
const MAX_TIME_SEC := 60.0
const EFFECT_NAME := &"AaaAudioDucking"

## When true, pushes non-zero attenuation onto existing AudioServer buses via AudioEffectAmplify.
var sync_audio_server: bool = true

var _rule_ids: Array[StringName] = []
var _rule_trig_idx := PackedInt32Array()
var _rule_bus_idx := PackedInt32Array()
var _rule_duck_db := PackedFloat32Array()
var _rule_attack_sec := PackedFloat32Array()
var _rule_hold_sec := PackedFloat32Array()
var _rule_release_sec := PackedFloat32Array()
var _rule_cur_db := PackedFloat32Array()
var _rule_hold_rem := PackedFloat32Array()

var _trig_tags: Array[StringName] = []
var _trig_map: Dictionary = {}  # StringName -> int
var _trig_refcount := PackedInt32Array()
var _trig_pulse_rem := PackedFloat32Array()
var _trig_forced := PackedByteArray()

var _bus_names: Array[StringName] = []
var _bus_map: Dictionary = {}  # StringName -> int
var _bus_cur_db := PackedFloat32Array()
var _bus_applied_db := PackedFloat32Array()
var _bus_effects: Array[AudioEffectAmplify] = []


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		# RefCounted cannot re-reference `self` once refcount reaches 0 (`self` is null inside
		# PREDELETE in GDScript), so detach owned effects directly from member storage.
		for b: int in range(_bus_names.size()):
			var fx: AudioEffectAmplify = _bus_effects[b]
			if fx != null:
				var bus_idx: int = AudioServer.get_bus_index(_bus_names[b])
				if bus_idx >= 0:
					for i: int in range(AudioServer.get_bus_effect_count(bus_idx) - 1, -1, -1):
						if AudioServer.get_bus_effect(bus_idx, i) == fx:
							AudioServer.remove_bus_effect(bus_idx, i)
							break
				_bus_effects[b] = null
			_bus_applied_db[b] = 0.0


## Registers or replaces a ducking rule. Returns false when inputs are empty or non-finite.
func add_rule(
	rule_id: StringName,
	trigger_tag: StringName,
	target_bus: StringName,
	duck_db: float,
	attack_sec: float = 0.05,
	hold_sec: float = 0.15,
	release_sec: float = 0.4
) -> bool:
	if String(rule_id).is_empty() or String(trigger_tag).is_empty() or String(target_bus).is_empty():
		return false
	if not (is_finite(duck_db) and is_finite(attack_sec) and is_finite(hold_sec) and is_finite(release_sec)):
		return false
	var clamped_db: float = clampf(duck_db, MIN_DB, 0.0)
	var clamped_att: float = clampf(attack_sec, 0.0, MAX_TIME_SEC)
	var clamped_hold: float = clampf(hold_sec, 0.0, MAX_TIME_SEC)
	var clamped_rel: float = clampf(release_sec, 0.0, MAX_TIME_SEC)
	var ti: int = _ensure_trigger(trigger_tag)
	var bi: int = _ensure_bus(target_bus)
	var existing: int = _rule_ids.find(rule_id)
	if existing >= 0:
		_rule_trig_idx[existing] = ti
		_rule_bus_idx[existing] = bi
		_rule_duck_db[existing] = clamped_db
		_rule_attack_sec[existing] = clamped_att
		_rule_hold_sec[existing] = clamped_hold
		_rule_release_sec[existing] = clamped_rel
		return true
	_rule_ids.append(rule_id)
	_rule_trig_idx.append(ti)
	_rule_bus_idx.append(bi)
	_rule_duck_db.append(clamped_db)
	_rule_attack_sec.append(clamped_att)
	_rule_hold_sec.append(clamped_hold)
	_rule_release_sec.append(clamped_rel)
	_rule_cur_db.append(0.0)
	_rule_hold_rem.append(0.0)
	return true


## Removes a rule by ID and recomputes bus gains.
func remove_rule(rule_id: StringName) -> bool:
	var idx: int = _rule_ids.find(rule_id)
	if idx < 0:
		return false
	var last: int = _rule_ids.size() - 1
	if idx != last:
		_rule_ids[idx] = _rule_ids[last]
		_rule_trig_idx[idx] = _rule_trig_idx[last]
		_rule_bus_idx[idx] = _rule_bus_idx[last]
		_rule_duck_db[idx] = _rule_duck_db[last]
		_rule_attack_sec[idx] = _rule_attack_sec[last]
		_rule_hold_sec[idx] = _rule_hold_sec[last]
		_rule_release_sec[idx] = _rule_release_sec[last]
		_rule_cur_db[idx] = _rule_cur_db[last]
		_rule_hold_rem[idx] = _rule_hold_rem[last]
	_rule_ids.resize(last)
	_rule_trig_idx.resize(last)
	_rule_bus_idx.resize(last)
	_rule_duck_db.resize(last)
	_rule_attack_sec.resize(last)
	_rule_hold_sec.resize(last)
	_rule_release_sec.resize(last)
	_rule_cur_db.resize(last)
	_rule_hold_rem.resize(last)
	_recompute_buses()
	return true


## Clears all rules and detaches any AudioEffectAmplify instances from AudioServer.
func clear_rules() -> void:
	detach_audio_server()
	_rule_ids.clear()
	_rule_trig_idx.resize(0)
	_rule_bus_idx.resize(0)
	_rule_duck_db.resize(0)
	_rule_attack_sec.resize(0)
	_rule_hold_sec.resize(0)
	_rule_release_sec.resize(0)
	_rule_cur_db.resize(0)
	_rule_hold_rem.resize(0)
	for b: int in range(_bus_cur_db.size()):
		_bus_cur_db[b] = 0.0
		_bus_applied_db[b] = 0.0


## Increments the active voice refcount for `trigger_tag`.
func acquire_trigger(trigger_tag: StringName) -> void:
	if String(trigger_tag).is_empty():
		return
	var ti: int = _ensure_trigger(trigger_tag)
	_trig_refcount[ti] += 1


## Decrements the active voice refcount for `trigger_tag` (clamped at 0).
func release_trigger(trigger_tag: StringName) -> void:
	if not _trig_map.has(trigger_tag):
		return
	var ti: int = int(_trig_map[trigger_tag])
	if _trig_refcount[ti] > 0:
		_trig_refcount[ti] -= 1


## Triggers `trigger_tag` for `duration_sec` seconds without needing a matching release.
func pulse_trigger(trigger_tag: StringName, duration_sec: float) -> void:
	if String(trigger_tag).is_empty() or not is_finite(duration_sec) or duration_sec <= 0.0:
		return
	var ti: int = _ensure_trigger(trigger_tag)
	_trig_pulse_rem[ti] = maxf(_trig_pulse_rem[ti], minf(duration_sec, MAX_TIME_SEC))


## Sets a manual boolean override on `trigger_tag`.
func set_trigger_active(trigger_tag: StringName, active: bool) -> void:
	if String(trigger_tag).is_empty():
		return
	var ti: int = _ensure_trigger(trigger_tag)
	_trig_forced[ti] = 1 if active else 0


## Advances all ducking envelopes by `delta` seconds. Returns true while any rule is active
## or still recovering back to 0 dB, and false once fully idle.
func step(delta: float) -> bool:
	if not is_finite(delta) or delta <= 0.0:
		return is_active()
	var n_rules: int = _rule_ids.size()
	var n_buses: int = _bus_names.size()
	for b: int in range(n_buses):
		_bus_cur_db[b] = 0.0
	var any_active: bool = false
	for r: int in range(n_rules):
		var ti: int = _rule_trig_idx[r]
		var sustained: bool = _trig_refcount[ti] > 0 or _trig_forced[ti] != 0
		var pulse_rem: float = _trig_pulse_rem[ti]
		var active_dt: float = delta if sustained else minf(delta, pulse_rem)
		var inactive_dt: float = delta - active_dt
		var target_db: float = _rule_duck_db[r]
		var cur: float = _rule_cur_db[r]
		if active_dt > 0.0:
			_rule_hold_rem[r] = _rule_hold_sec[r]
			var att: float = _rule_attack_sec[r]
			if att <= 0.0:
				cur = target_db
			else:
				cur = move_toward(cur, target_db, (absf(target_db) / att) * active_dt)
		if inactive_dt > 0.0:
			var rem_dt: float = inactive_dt
			var hold: float = _rule_hold_rem[r]
			if hold > 0.0:
				if rem_dt <= hold:
					_rule_hold_rem[r] = hold - rem_dt
					rem_dt = 0.0
				else:
					rem_dt -= hold
					_rule_hold_rem[r] = 0.0
			if rem_dt > 0.0 and cur < 0.0:
				var rel: float = _rule_release_sec[r]
				if rel <= 0.0:
					cur = 0.0
				else:
					cur = move_toward(cur, 0.0, (maxf(absf(target_db), 1.0) / rel) * rem_dt)
		if active_dt <= 0.0 and absf(cur) < EPS_DB:
			cur = 0.0
		_rule_cur_db[r] = cur
		var bi: int = _rule_bus_idx[r]
		if cur < _bus_cur_db[bi]:
			_bus_cur_db[bi] = cur
		if sustained or pulse_rem > delta or cur < 0.0 or _rule_hold_rem[r] > 0.0:
			any_active = true
	for t: int in range(_trig_pulse_rem.size()):
		if _trig_pulse_rem[t] > 0.0:
			_trig_pulse_rem[t] = maxf(0.0, _trig_pulse_rem[t] - delta)
			if _trig_pulse_rem[t] > 0.0:
				any_active = true
		elif _trig_refcount[t] > 0 or _trig_forced[t] != 0:
			any_active = true
	if sync_audio_server:
		for b: int in range(n_buses):
			var db: float = _bus_cur_db[b]
			if absf(db - _bus_applied_db[b]) >= EPS_DB:
				_apply_bus_db(b, db)
				_bus_applied_db[b] = db
	return any_active


## Returns the current attenuation in dB (<= 0.0) for `target_bus`, or 0.0 when unaffected.
func get_bus_attenuation_db(target_bus: StringName) -> float:
	if not _bus_map.has(target_bus):
		return 0.0
	return _bus_cur_db[int(_bus_map[target_bus])]


## Returns the current attenuation in dB (<= 0.0) for a specific rule ID.
func get_rule_attenuation_db(rule_id: StringName) -> float:
	var idx: int = _rule_ids.find(rule_id)
	return _rule_cur_db[idx] if idx >= 0 else 0.0


## Returns the deepest attenuation currently applied across all managed buses (<= 0.0 dB).
func get_min_attenuation_db() -> float:
	var deepest: float = 0.0
	for b: int in range(_bus_cur_db.size()):
		if _bus_cur_db[b] < deepest:
			deepest = _bus_cur_db[b]
	return deepest


## Returns true if any trigger is held/pulsing or any rule has non-zero attenuation or hold left.
func is_active() -> bool:
	for t: int in range(_trig_tags.size()):
		if _trig_refcount[t] > 0 or _trig_pulse_rem[t] > 0.0 or _trig_forced[t] != 0:
			return true
	for r: int in range(_rule_ids.size()):
		if _rule_cur_db[r] < 0.0 or _rule_hold_rem[r] > 0.0:
			return true
	return false


## Immediately clears all active triggers and restores every envelope and bus gain to 0 dB.
func reset() -> void:
	for t: int in range(_trig_tags.size()):
		_trig_refcount[t] = 0
		_trig_pulse_rem[t] = 0.0
		_trig_forced[t] = 0
	for r: int in range(_rule_ids.size()):
		_rule_cur_db[r] = 0.0
		_rule_hold_rem[r] = 0.0
	for b: int in range(_bus_names.size()):
		_bus_cur_db[b] = 0.0
		if sync_audio_server and absf(_bus_applied_db[b]) >= EPS_DB:
			_apply_bus_db(b, 0.0)
		_bus_applied_db[b] = 0.0


## Removes every AudioEffectAmplify attached by this instance from AudioServer buses.
func detach_audio_server() -> void:
	for b: int in range(_bus_names.size()):
		var fx: AudioEffectAmplify = _bus_effects[b]
		if fx != null:
			var bus_idx: int = AudioServer.get_bus_index(_bus_names[b])
			if bus_idx >= 0:
				for i: int in range(AudioServer.get_bus_effect_count(bus_idx) - 1, -1, -1):
					if AudioServer.get_bus_effect(bus_idx, i) == fx:
						AudioServer.remove_bus_effect(bus_idx, i)
						break
			_bus_effects[b] = null
		_bus_applied_db[b] = 0.0


## Re-pushes any non-zero bus attenuation onto AudioServer (called when re-entering the tree).
func sync_now() -> void:
	if not sync_audio_server:
		return
	for b: int in range(_bus_names.size()):
		var db: float = _bus_cur_db[b]
		if absf(db) >= EPS_DB or _bus_effects[b] != null:
			_apply_bus_db(b, db)
			_bus_applied_db[b] = db


func _ensure_trigger(tag: StringName) -> int:
	if _trig_map.has(tag):
		return int(_trig_map[tag])
	var idx: int = _trig_tags.size()
	_trig_tags.append(tag)
	_trig_map[tag] = idx
	_trig_refcount.append(0)
	_trig_pulse_rem.append(0.0)
	_trig_forced.append(0)
	return idx


func _ensure_bus(bus_name: StringName) -> int:
	if _bus_map.has(bus_name):
		return int(_bus_map[bus_name])
	var idx: int = _bus_names.size()
	_bus_names.append(bus_name)
	_bus_map[bus_name] = idx
	_bus_cur_db.append(0.0)
	_bus_applied_db.append(0.0)
	_bus_effects.append(null)
	return idx


func _recompute_buses() -> void:
	for b: int in range(_bus_names.size()):
		_bus_cur_db[b] = 0.0
	for r: int in range(_rule_ids.size()):
		var bi: int = _rule_bus_idx[r]
		if _rule_cur_db[r] < _bus_cur_db[bi]:
			_bus_cur_db[bi] = _rule_cur_db[r]
	sync_now()


func _apply_bus_db(local_bus_idx: int, db: float) -> void:
	var bus_idx: int = AudioServer.get_bus_index(_bus_names[local_bus_idx])
	if bus_idx < 0:
		return
	var fx: AudioEffectAmplify = _bus_effects[local_bus_idx]
	if fx == null:
		if absf(db) < EPS_DB:
			return
		fx = AudioEffectAmplify.new()
		fx.resource_name = EFFECT_NAME
		AudioServer.add_bus_effect(bus_idx, fx)
		_bus_effects[local_bus_idx] = fx
	fx.volume_db = db
