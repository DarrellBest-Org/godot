class_name AaaAttributeSet
extends RefCounted
## Named numeric attributes with base values, bounds and order-independent modifiers.
##
## Each attribute stores a permanent `base` value and a derived `current` value computed from
## `base` plus all active modifiers:
##   - If any `OVERRIDE` modifier is active, the one with highest `(priority, value)` wins.
##   - Otherwise `((base + sum(ADD)) * (1.0 + sum(PERCENT_ADD)) * prod(MULTIPLY))`.
## Active modifier values are sorted before accumulation so floating-point results are identical
## regardless of the order in which effects were applied or removed; removing all modifiers
## returns the exact `base` value clamped to `[min_value, max_value]`.

enum ModifierOp {
	ADD = 0,
	PERCENT_ADD = 1,
	MULTIPLY = 2,
	OVERRIDE = 3,
}

## Emitted after `current` changes for `attr_name`.
signal attribute_changed(attr_name: StringName, old_value: float, new_value: float)
## Emitted after `base` changes for `attr_name`.
signal base_changed(attr_name: StringName, old_base: float, new_base: float)

const INVALID_HANDLE := 0

var _attrs: Dictionary = {}  # StringName -> _Attr
var _attr_mods: Dictionary = {}  # StringName -> Array[_ModEntry]
var _mod_by_handle: Dictionary = {}  # int -> _ModEntry
var _dependents: Dictionary = {}  # max_attr StringName -> Array[StringName]
var _next_handle: int = 1
var _batch_depth: int = 0
var _recalc_depth: int = 0
var _dirty_attrs: Array[StringName] = []
var _dirty_set: Dictionary = {}  # StringName -> true
var _scratch_adds: Array[float] = []
var _scratch_pcts: Array[float] = []
var _scratch_mults: Array[float] = []


class _Attr extends RefCounted:
	var name: StringName
	var base: float = 0.0
	var current: float = 0.0
	var min_value: float = -INF
	var max_value: float = INF
	var max_attribute: StringName = &""
	var clamp_base: bool = true


class _ModEntry extends RefCounted:
	var handle: int = 0
	var attr: StringName = &""
	var op: int = ModifierOp.ADD
	var value: float = 0.0
	var priority: int = 0
	var source_handle: int = 0
	var slot: int = -1


## Defines or resets an attribute. Rejects empty names, NaN/INF bases, invalid bounds or cycles.
func define(
	attr_name: StringName,
	initial_base: float,
	min_val: float = -INF,
	max_val: float = INF,
	max_attr: StringName = &"",
	clamp_base_value: bool = true
) -> bool:
	if attr_name == &"" or not is_finite(initial_base):
		return false
	if is_nan(min_val) or is_nan(max_val) or min_val == INF or max_val == -INF or min_val > max_val:
		return false
	if max_attr == attr_name or (max_attr != &"" and _would_cycle(attr_name, max_attr)):
		return false
	if _attrs.has(attr_name):
		var old_attr: _Attr = _attrs[attr_name]
		if old_attr.max_attribute != &"":
			_remove_dependent(old_attr.max_attribute, attr_name)
	var attr := _Attr.new()
	attr.name = attr_name
	attr.min_value = min_val
	attr.max_value = max_val
	attr.max_attribute = max_attr
	attr.clamp_base = clamp_base_value
	attr.base = _clamp_base(attr, initial_base)
	attr.current = attr.base
	_attrs[attr_name] = attr
	if not _attr_mods.has(attr_name):
		var empty_mods: Array[_ModEntry] = []
		_attr_mods[attr_name] = empty_mods
	if max_attr != &"":
		_add_dependent(max_attr, attr_name)
	_recalculate(attr_name, false)
	return true


func has_attribute(attr_name: StringName) -> bool:
	return _attrs.has(attr_name)


func attribute_names() -> Array[StringName]:
	var names: Array[StringName] = []
	for key: Variant in _attrs.keys():
		names.append(StringName(key))
	names.sort_custom(_sort_string_name)
	return names


func get_base(attr_name: StringName, default_value: float = 0.0) -> float:
	if not _attrs.has(attr_name):
		return default_value
	return (_attrs[attr_name] as _Attr).base


func get_value(attr_name: StringName, default_value: float = 0.0) -> float:
	if not _attrs.has(attr_name):
		return default_value
	return (_attrs[attr_name] as _Attr).current


func get_min(attr_name: StringName) -> float:
	if not _attrs.has(attr_name):
		return -INF
	return (_attrs[attr_name] as _Attr).min_value


func is_base_clamped(attr_name: StringName) -> bool:
	if not _attrs.has(attr_name):
		return false
	return (_attrs[attr_name] as _Attr).clamp_base


func set_base(attr_name: StringName, value: float) -> bool:
	if not _attrs.has(attr_name) or not is_finite(value):
		return false
	var attr: _Attr = _attrs[attr_name]
	var old_base := attr.base
	var next_base := _clamp_base(attr, value)
	if not is_finite(next_base):
		return false
	attr.base = next_base
	if next_base != old_base:
		base_changed.emit(attr_name, old_base, next_base)
	_mark_or_recalc(attr_name)
	return true


func modify_base(attr_name: StringName, delta_value: float) -> bool:
	if not _attrs.has(attr_name) or not is_finite(delta_value):
		return false
	var attr: _Attr = _attrs[attr_name]
	var candidate := attr.base + delta_value
	if not is_finite(candidate):
		return false
	return set_base(attr_name, candidate)


## Adds an active modifier and returns its handle (`INVALID_HANDLE` on invalid input).
func add_modifier(
	attr_name: StringName,
	op: int,
	value: float,
	priority: int = 0,
	source_handle: int = 0
) -> int:
	if not _attrs.has(attr_name) or not is_finite(value):
		return INVALID_HANDLE
	if op < ModifierOp.ADD or op > ModifierOp.OVERRIDE:
		return INVALID_HANDLE
	var entry := _ModEntry.new()
	entry.handle = _next_handle
	_next_handle += 1
	entry.attr = attr_name
	entry.op = op
	entry.value = value
	entry.priority = priority
	entry.source_handle = source_handle
	var mods: Array[_ModEntry] = _attr_mods[attr_name]
	entry.slot = mods.size()
	mods.append(entry)
	_mod_by_handle[entry.handle] = entry
	_mark_or_recalc(attr_name)
	return entry.handle


## Updates an existing modifier's value in place (used when effect stack count changes).
func update_modifier_value(handle: int, value: float) -> bool:
	if not _mod_by_handle.has(handle) or not is_finite(value):
		return false
	var entry: _ModEntry = _mod_by_handle[handle]
	if entry.value == value:
		return true
	entry.value = value
	_mark_or_recalc(entry.attr)
	return true


## Removes a modifier in O(1) via swap-with-last and recalculates its attribute.
func remove_modifier(handle: int) -> bool:
	if not _mod_by_handle.has(handle):
		return false
	var entry: _ModEntry = _mod_by_handle[handle]
	_mod_by_handle.erase(handle)
	var mods: Array[_ModEntry] = _attr_mods[entry.attr]
	var last_idx := mods.size() - 1
	if entry.slot != last_idx:
		var moved: _ModEntry = mods[last_idx]
		mods[entry.slot] = moved
		moved.slot = entry.slot
	mods.pop_back()
	entry.slot = -1
	_mark_or_recalc(entry.attr)
	return true


func active_modifier_count() -> int:
	return _mod_by_handle.size()


func clear_modifiers() -> void:
	if _mod_by_handle.is_empty():
		return
	var touched: Array[StringName] = []
	for key: Variant in _attr_mods.keys():
		var mods: Array[_ModEntry] = _attr_mods[key]
		if not mods.is_empty():
			mods.clear()
			touched.append(StringName(key))
	_mod_by_handle.clear()
	touched.sort_custom(_sort_string_name)
	for attr_name: StringName in touched:
		_mark_or_recalc(attr_name)


func begin_batch() -> void:
	_batch_depth += 1


func end_batch() -> void:
	if _batch_depth <= 0:
		_batch_depth = 0
		return
	_batch_depth -= 1
	if _batch_depth == 0 and not _dirty_attrs.is_empty():
		if _dirty_attrs.size() == 1:
			var only_attr := _dirty_attrs[0]
			_dirty_attrs.clear()
			_dirty_set.clear()
			_recalculate(only_attr, true)
			return
		var to_flush: Array[StringName] = []
		for a: StringName in _dirty_attrs:
			to_flush.append(a)
		_dirty_attrs.clear()
		_dirty_set.clear()
		for attr_name: StringName in to_flush:
			_recalculate(attr_name, true)


## Recomputes attributes in topological order (parents before `max_attribute` dependents),
## optionally clamping `base` against the resolved `max_attribute.current` bounds.
func finalize_clamps(clamp_bases: bool = true) -> void:
	var order := _topological_order()
	for attr_name: StringName in order:
		var attr: _Attr = _attrs[attr_name]
		if clamp_bases:
			attr.base = _clamp_base(attr, attr.base)
		_recalculate(attr_name, false)


## Serializes attribute definitions and base values into a plain JSON-safe Dictionary.
func save_state() -> Dictionary:
	var out := {}
	for attr_name: StringName in attribute_names():
		var attr: _Attr = _attrs[attr_name]
		out[String(attr_name)] = {
			"base": attr.base,
			"min": null if is_inf(attr.min_value) else attr.min_value,
			"max": null if is_inf(attr.max_value) else attr.max_value,
			"max_attr": String(attr.max_attribute),
			"clamp_base": attr.clamp_base,
		}
	return out


## Validates and restores attribute definitions and base values atomically (clears modifiers).
## Pass `defer_max_attr_clamp = true` when the caller will attach modifiers before calling
## `finalize_clamps(true)`, preserving bases healed above unbuffed `max_attribute` values.
func load_state(data: Dictionary, defer_max_attr_clamp: bool = false) -> Dictionary:
	var parsed: Array[Dictionary] = []
	var keys: Array[String] = []
	for raw_key: Variant in data.keys():
		if typeof(raw_key) != TYPE_STRING:
			return {"ok": false, "error": "attribute key must be String"}
		var k := String(raw_key)
		if k.is_empty():
			return {"ok": false, "error": "attribute key must not be empty"}
		keys.append(k)
	keys.sort()
	for k: String in keys:
		var raw_entry: Variant = data[k]
		if typeof(raw_entry) != TYPE_DICTIONARY:
			return {"ok": false, "error": "attribute '%s' entry must be Dictionary" % k}
		var entry := raw_entry as Dictionary
		var raw_base: Variant = entry.get("base", null)
		if not _is_finite_number(raw_base):
			return {"ok": false, "error": "attribute '%s' base must be a finite number" % k}
		var raw_min: Variant = entry.get("min", null)
		var min_val := -INF
		if typeof(raw_min) != TYPE_NIL:
			if not _is_finite_number(raw_min):
				return {"ok": false, "error": "attribute '%s' min must be null or finite" % k}
			min_val = float(raw_min)
		var raw_max: Variant = entry.get("max", null)
		var max_val := INF
		if typeof(raw_max) != TYPE_NIL:
			if not _is_finite_number(raw_max):
				return {"ok": false, "error": "attribute '%s' max must be null or finite" % k}
			max_val = float(raw_max)
		if min_val > max_val:
			return {"ok": false, "error": "attribute '%s' min > max" % k}
		var raw_max_attr: Variant = entry.get("max_attr", "")
		if typeof(raw_max_attr) != TYPE_STRING:
			return {"ok": false, "error": "attribute '%s' max_attr must be String" % k}
		var raw_clamp_b: Variant = entry.get("clamp_base", true)
		if typeof(raw_clamp_b) != TYPE_BOOL:
			return {"ok": false, "error": "attribute '%s' clamp_base must be bool" % k}
		parsed.append({
			"name": StringName(k),
			"base": float(raw_base),
			"min": min_val,
			"max": max_val,
			"max_attr": StringName(String(raw_max_attr)),
			"clamp_base": bool(raw_clamp_b),
		})
	var max_links: Dictionary = {}
	for item_v: Dictionary in parsed:
		var n_key: StringName = item_v["name"]
		var m_key: StringName = item_v["max_attr"]
		if m_key == n_key:
			return {"ok": false, "error": "self-referential max_attr on '%s'" % String(n_key)}
		if m_key != &"":
			max_links[n_key] = m_key
	for start_k: Variant in max_links.keys():
		var cur_k := StringName(start_k)
		var hops := 0
		while max_links.has(cur_k):
			cur_k = max_links[cur_k]
			hops += 1
			if cur_k == StringName(start_k) or hops > max_links.size():
				return {"ok": false, "error": "cyclic max_attr involving '%s'" % String(start_k)}
	_attrs.clear()
	_attr_mods.clear()
	_mod_by_handle.clear()
	_dependents.clear()
	_dirty_attrs.clear()
	_dirty_set.clear()
	_next_handle = 1
	for item: Dictionary in parsed:
		var a_name: StringName = item["name"]
		define(a_name, float(item["base"]), float(item["min"]), float(item["max"]), &"", bool(item["clamp_base"]))
	for item_link: Dictionary in parsed:
		var l_name: StringName = item_link["name"]
		var m_attr: StringName = item_link["max_attr"]
		if m_attr != &"":
			(_attrs[l_name] as _Attr).max_attribute = m_attr
			_add_dependent(m_attr, l_name)
	if not defer_max_attr_clamp:
		finalize_clamps(true)
	return {"ok": true}


func _mark_or_recalc(attr_name: StringName) -> void:
	if _batch_depth > 0:
		if not _dirty_set.has(attr_name):
			_dirty_set[attr_name] = true
			_dirty_attrs.append(attr_name)
		return
	_recalculate(attr_name, true)


func _recalculate(attr_name: StringName, emit_signal: bool) -> void:
	if not _attrs.has(attr_name):
		return
	var attr: _Attr = _attrs[attr_name]
	var old_val := attr.current
	var lo := _effective_min(attr)
	var hi := _effective_max(attr, lo)
	var mods: Array[_ModEntry] = _attr_mods[attr_name]
	var new_val: float
	if mods.is_empty():
		new_val = clampf(attr.base, lo, hi)
	else:
		var use_scratch := _recalc_depth == 0
		_recalc_depth += 1
		var adds: Array[float] = _scratch_adds
		var pcts: Array[float] = _scratch_pcts
		var mults: Array[float] = _scratch_mults
		if use_scratch:
			adds.clear()
			pcts.clear()
			mults.clear()
		else:
			adds = []
			pcts = []
			mults = []
		var has_override := false
		var best_prio := 0
		var best_override := 0.0
		for entry: _ModEntry in mods:
			match entry.op:
				ModifierOp.ADD:
					adds.append(entry.value)
				ModifierOp.PERCENT_ADD:
					pcts.append(entry.value)
				ModifierOp.MULTIPLY:
					mults.append(entry.value)
				ModifierOp.OVERRIDE:
					if not has_override or entry.priority > best_prio or (
						entry.priority == best_prio and entry.value > best_override
					):
						has_override = true
						best_prio = entry.priority
						best_override = entry.value
		var raw: float
		if has_override:
			raw = best_override
		else:
			if adds.size() > 1:
				adds.sort()
			if pcts.size() > 1:
				pcts.sort()
			if mults.size() > 1:
				mults.sort()
			var sum_add := 0.0
			for v_add: float in adds:
				sum_add += v_add
			var sum_pct := 0.0
			for v_pct: float in pcts:
				sum_pct += v_pct
			var prod_mult := 1.0
			for v_mul: float in mults:
				prod_mult *= v_mul
			raw = (attr.base + sum_add) * (1.0 + sum_pct) * prod_mult
		_recalc_depth -= 1
		if is_nan(raw):
			raw = attr.base
		new_val = clampf(raw, lo, hi)
		if not is_finite(new_val):
			new_val = clampf(attr.base, lo, hi)
	attr.current = new_val
	if emit_signal and new_val != old_val:
		attribute_changed.emit(attr_name, old_val, new_val)
	if _dependents.has(attr_name):
		var deps: Array[StringName] = _dependents[attr_name]
		if deps.size() == 1:
			_recalculate(deps[0], emit_signal)
		elif deps.size() > 1:
			var dep_snapshot: Array[StringName] = []
			for dep: StringName in deps:
				dep_snapshot.append(dep)
			for dep_name: StringName in dep_snapshot:
				_recalculate(dep_name, emit_signal)


func _topological_order() -> Array[StringName]:
	var names := attribute_names()
	var in_deg: Dictionary = {}
	for n: StringName in names:
		var attr: _Attr = _attrs[n]
		in_deg[n] = 1 if (attr.max_attribute != &"" and _attrs.has(attr.max_attribute)) else 0
	var queue: Array[StringName] = []
	for n2: StringName in names:
		if int(in_deg[n2]) == 0:
			queue.append(n2)
	var out: Array[StringName] = []
	var head := 0
	while head < queue.size():
		var cur := queue[head]
		head += 1
		out.append(cur)
		if _dependents.has(cur):
			for dep: StringName in (_dependents[cur] as Array[StringName]):
				if in_deg.has(dep):
					var rem := int(in_deg[dep]) - 1
					in_deg[dep] = rem
					if rem == 0:
						queue.append(dep)
	return out


func _effective_min(attr: _Attr) -> float:
	return attr.min_value


func _effective_max(attr: _Attr, lo: float) -> float:
	var hi := attr.max_value
	if attr.max_attribute != &"" and _attrs.has(attr.max_attribute):
		hi = minf(hi, (_attrs[attr.max_attribute] as _Attr).current)
	return lo if hi < lo else hi


func _clamp_base(attr: _Attr, value: float) -> float:
	if not attr.clamp_base:
		return value
	var lo := _effective_min(attr)
	return clampf(value, lo, _effective_max(attr, lo))


func _would_cycle(from_attr: StringName, max_attr: StringName) -> bool:
	var cursor := max_attr
	var steps := 0
	while cursor != &"" and _attrs.has(cursor) and steps <= _attrs.size() + 1:
		if cursor == from_attr:
			return true
		cursor = (_attrs[cursor] as _Attr).max_attribute
		steps += 1
	return false


func _add_dependent(max_attr: StringName, dep_attr: StringName) -> void:
	if not _dependents.has(max_attr):
		var list: Array[StringName] = []
		_dependents[max_attr] = list
	var arr: Array[StringName] = _dependents[max_attr]
	if not arr.has(dep_attr):
		arr.append(dep_attr)


func _remove_dependent(max_attr: StringName, dep_attr: StringName) -> void:
	if not _dependents.has(max_attr):
		return
	var arr: Array[StringName] = _dependents[max_attr]
	arr.erase(dep_attr)


static func _is_finite_number(v: Variant) -> bool:
	var t := typeof(v)
	return (t == TYPE_FLOAT or t == TYPE_INT) and is_finite(float(v))


static func _sort_string_name(a: StringName, b: StringName) -> bool:
	return String(a) < String(b)
