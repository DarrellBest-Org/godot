class_name AaaPerceiver
extends Node3D
## Creature sight, hearing and fading target memory. Looks down `-Z` from `global_transform * eye_offset` in a cone
## of `fov_degrees` out to `sight_range_m`, plus an all-round close zone of `near_radius_m`. Notice rate is:
##
##     rate = (1 / base_notice_seconds) * visibility * (1 - d / sight_range_m)^distance_falloff_power
##            * angle_factor * illumination
##
## where `angle_factor` is 1 inside `near_radius_m` or dead ahead, falling linearly to `peripheral_factor` at
## `fov_degrees / 2`. Hearing responds to budgeted noise events attenuated by `20 * log10(max(path_m, 1)) + walls *
## wall_loss_db`, taking the louder of the `navigation_map` path (when valid and connected) and the straight line
## through walls. Memory keeps last known position, time and linearly fading certainty per target in fixed-capacity
## packed arrays (zero per-frame allocations). Debug drawing is off by default and creates no nodes or work while off.

const DebugView := preload("res://addons/aaa_perception/perception_debug.gd")
const GROUP := &"aaa_perceiver"
const MANAGER_GROUP := &"aaa_perception_manager"
const _F_ACTIVE := 1
const _F_NOTICED := 2
const _F_VISIBLE := 4
const _F_SEEN_TICK := 8
const _F_HEARING := 16
const _F_PENDING_LOST := 32

signal noticed(target: Node3D, position: Vector3)
signal lost(target: Node3D, last_position: Vector3)
signal heard(position: Vector3, perceived_db: float, tag: StringName, source: Node3D)

@export var enabled := true
@export var eye_offset := Vector3.ZERO  # local metres

@export_group("Sight")
@export_range(0.5, 200.0, 0.5) var sight_range_m := 25.0
@export_range(1.0, 360.0, 1.0) var fov_degrees := 90.0
@export_range(0.0, 50.0, 0.1) var near_radius_m := 2.5
@export_range(0.01, 30.0, 0.05) var base_notice_seconds := 0.5
@export_range(0.25, 4.0, 0.05) var distance_falloff_power := 1.0
@export_range(0.0, 1.0, 0.05) var peripheral_factor := 0.25
@export_range(0.0, 10.0, 0.05) var awareness_decay_per_second := 0.5
@export_range(0.0, 10.0, 0.05) var lose_sight_seconds := 0.0
@export_flags_3d_physics var sight_mask := 1

@export_group("Hearing")
@export var hearing_enabled := true
@export_range(-20.0, 120.0, 1.0) var hearing_threshold_db := 20.0
@export_range(0.0, 60.0, 0.5) var wall_loss_db := 18.0
@export_range(1, 16) var max_wall_checks := 6
@export_range(0.0, 3.0, 0.05) var hearing_ray_height_m := 0.5
@export_range(0.1, 10.0, 0.1) var nav_connect_tolerance_m := 1.5
@export_range(1.0, 80.0, 1.0) var hearing_certainty_span_db := 30.0
@export_flags_3d_physics var hearing_mask := 1

@export_group("Memory")
@export_range(0.5, 300.0, 0.5) var memory_duration_seconds := 10.0
@export_range(1, 64) var max_memories := 16
@export var ignore_bodies: Array[NodePath] = []
## Off by default and strictly free when off: debug nodes exist only while true.
@export var debug_draw := false:
	set(value):
		if debug_draw != value:
			debug_draw = value
			if is_inside_tree():
				_sync_debug_node()

## Optional navigation map RID for sound path length (overrides manager's map when valid).
var navigation_map := RID()

var _last_look_time := 0.0
var _last_look_tick := 0
var _sweep_start_time := 0.0
var _exclude_rids: Array[RID] = []
var _manager: Node = null
var _debug: DebugView = null
var _mem_ready := false
var _mem_targets: Array[Node3D] = []
var _mem_pos := PackedVector3Array()
var _mem_time := PackedFloat64Array()
var _mem_certainty := PackedFloat32Array()
var _mem_awareness := PackedFloat32Array()
var _mem_unseen := PackedFloat32Array()
var _mem_flags := PackedByteArray()
var _heard_pos := Vector3.ZERO
var _heard_time := -1.0
var _heard_certainty := 0.0


func _enter_tree() -> void:
	add_to_group(GROUP)
	_ensure_memory()
	_bind_manager()
	if debug_draw:
		_sync_debug_node()


func _ready() -> void:
	_ensure_memory()
	_exclude_rids.clear()
	if get_parent() is CollisionObject3D:
		_exclude_rids.append((get_parent() as CollisionObject3D).get_rid())
	for path in ignore_bodies:
		var body := get_node_or_null(path) as CollisionObject3D
		if body != null and not _exclude_rids.has(body.get_rid()):
			_exclude_rids.append(body.get_rid())
	if debug_draw:
		_sync_debug_node()


func _exit_tree() -> void:
	if _manager != null and is_instance_valid(_manager):
		_manager.call(&"unregister_perceiver", self)
	_manager = null
	if _debug != null and is_instance_valid(_debug):
		_debug.queue_free()
		_debug = null


func eye_position() -> Vector3:
	return global_transform * eye_offset


func forward_direction() -> Vector3:
	return -global_basis.z.normalized()


func is_noticed(target: Node3D) -> bool:
	var i := _find_slot(target)
	return i >= 0 and (_mem_flags[i] & _F_NOTICED) != 0


func awareness_of(target: Node3D) -> float:
	var i := _find_slot(target)
	return _mem_awareness[i] if i >= 0 else 0.0


func has_memory(target: Node3D) -> bool:
	var i := _find_slot(target)
	return i >= 0 and _mem_certainty[i] > 0.0


func memory_certainty(target: Node3D) -> float:
	var i := _find_slot(target)
	return _mem_certainty[i] if i >= 0 else 0.0


func memory_time(target: Node3D) -> float:
	var i := _find_slot(target)
	return _mem_time[i] if i >= 0 else -1.0


func state_name() -> String:
	var suspicious := _heard_certainty > 0.0
	for i in _mem_flags.size():
		var f := _mem_flags[i]
		if (f & _F_ACTIVE) == 0 or not is_instance_valid(_mem_targets[i]):
			continue
		if (f & _F_NOTICED) != 0:
			return "ALERT"
		if _mem_awareness[i] > 0.0 or _mem_certainty[i] > 0.0:
			suspicious = true
	return "SUSPICIOUS" if suspicious else "UNAWARE"


## Snapshot dictionary for `target` (position, time, certainty, awareness, noticed, visible, sense) or `{}`.
func get_memory(target: Node3D) -> Dictionary:
	var i := _find_slot(target)
	if i < 0:
		return {}
	var f := _mem_flags[i]
	return {
		"position": _mem_pos[i], "time": _mem_time[i], "certainty": _mem_certainty[i],
		"awareness": _mem_awareness[i], "noticed": (f & _F_NOTICED) != 0,
		"visible": (f & _F_VISIBLE) != 0, "sense": &"hearing" if (f & _F_HEARING) != 0 else &"sight",
	}


func _ensure_memory() -> void:
	if _mem_ready:
		return
	var cap := maxi(max_memories, 1)
	_mem_targets.resize(cap)
	_mem_pos.resize(cap)
	_mem_time.resize(cap)
	_mem_certainty.resize(cap)
	_mem_awareness.resize(cap)
	_mem_unseen.resize(cap)
	_mem_flags.resize(cap)
	for i in cap:
		_mem_targets[i] = null
		_mem_flags[i] = 0
	_mem_ready = true


## Keeps memory timestamps at or below `sim_time` when moving to a manager with a smaller clock.
func _rebase_memory_times(sim_time: float) -> void:
	if not _mem_ready:
		return
	if _heard_time > sim_time:
		_heard_time = sim_time
	for i in _mem_flags.size():
		if (_mem_flags[i] & _F_ACTIVE) != 0 and _mem_time[i] > sim_time:
			_mem_time[i] = sim_time


func _begin_sight_look() -> void:
	_ensure_memory()
	for i in _mem_flags.size():
		_mem_flags[i] &= ~_F_SEEN_TICK
	if _debug != null:
		_debug.clear_rays()


## Integrates sight awareness; returns true when `target` newly crosses into noticed state.
func _record_sight(target: Node3D, center: Vector3, rate: float, look_dt: float, sim_time: float) -> bool:
	var i := _acquire_slot(target)
	var f := (_mem_flags[i] | _F_ACTIVE | _F_VISIBLE | _F_SEEN_TICK) & (~_F_HEARING)
	_mem_unseen[i] = 0.0
	var aw := minf(1.0, _mem_awareness[i] + rate * look_dt)
	_mem_awareness[i] = aw
	_mem_pos[i] = center
	_mem_time[i] = sim_time
	var newly := false
	if aw >= 1.0 - 1e-6:
		_mem_awareness[i] = 1.0
		_mem_certainty[i] = 1.0
		if (f & _F_NOTICED) == 0:
			f |= _F_NOTICED
			newly = true
	else:
		_mem_certainty[i] = maxf(_mem_certainty[i], aw)
	_mem_flags[i] = f
	return newly


func _finish_sight_look() -> void:
	for i in _mem_flags.size():
		if (_mem_flags[i] & _F_ACTIVE) != 0 and (_mem_flags[i] & _F_SEEN_TICK) == 0:
			_mem_flags[i] &= ~_F_VISIBLE


func _on_heard(pos: Vector3, db: float, source: Node3D, sim_time: float) -> void:
	_ensure_memory()
	var cert := clampf((db - hearing_threshold_db) / maxf(hearing_certainty_span_db, 1.0), 0.2, 1.0)
	if is_instance_valid(source):
		var i := _acquire_slot(source)
		var f := _mem_flags[i] | _F_ACTIVE
		_mem_flags[i] = f | _F_HEARING if (f & _F_VISIBLE) == 0 else f
		_mem_pos[i] = pos
		_mem_time[i] = sim_time
		_mem_certainty[i] = maxf(_mem_certainty[i], cert)
	else:
		_heard_pos = pos
		_heard_time = sim_time
		_heard_certainty = maxf(_heard_certainty, cert)


## Fades memory certainty and awareness; returns true if any slot transitioned to pending `lost`.
func _tick_memory(dt: float, sim_time: float) -> bool:
	_ensure_memory()
	var any_lost := false
	var inv_dur := 1.0 / maxf(memory_duration_seconds, 0.01)
	if _heard_certainty > 0.0 and _heard_time < sim_time:
		_heard_certainty = maxf(0.0, _heard_certainty - dt * inv_dur)
		if _heard_certainty <= 1e-5:
			_heard_certainty = 0.0
	for i in _mem_flags.size():
		var f := _mem_flags[i]
		if (f & _F_ACTIVE) == 0:
			continue
		var tgt := _mem_targets[i]
		if not is_instance_valid(tgt):
			_clear_slot(i)
			continue
		if (f & _F_VISIBLE) != 0:
			continue
		if (f & _F_NOTICED) != 0:
			_mem_unseen[i] += dt
			if _mem_unseen[i] >= lose_sight_seconds:
				f = (f & (~_F_NOTICED)) | _F_PENDING_LOST
				_mem_flags[i] = f
				any_lost = true
		if _mem_time[i] < sim_time:
			var cert := maxf(0.0, _mem_certainty[i] - dt * inv_dur)
			var aw := maxf(0.0, _mem_awareness[i] - awareness_decay_per_second * dt)
			_mem_certainty[i] = 0.0 if cert <= 1e-5 else cert
			_mem_awareness[i] = 0.0 if aw <= 1e-5 else aw
		if _mem_certainty[i] <= 0.0 and _mem_awareness[i] <= 0.0 and (f & (_F_NOTICED | _F_PENDING_LOST)) == 0:
			_clear_slot(i)
	return any_lost


func _refresh_debug() -> void:
	if _debug == null:
		return
	var top := _heard_certainty
	for i in _mem_flags.size():
		if (_mem_flags[i] & _F_ACTIVE) != 0:
			top = maxf(top, maxf(_mem_certainty[i], _mem_awareness[i]))
	_debug.redraw(eye_position(), global_basis, sight_range_m, fov_degrees, near_radius_m,
			state_name(), top, _mem_pos, _mem_certainty, _mem_flags, _heard_pos, _heard_certainty)


func _sync_debug_node() -> void:
	if debug_draw and _debug == null:
		_debug = DebugView.new()
		add_child(_debug, false, Node.INTERNAL_MODE_BACK)
		_refresh_debug()
	elif not debug_draw and _debug != null:
		remove_child(_debug)
		_debug.free()
		_debug = null


func _find_slot(target: Node3D) -> int:
	if not is_instance_valid(target) or not _mem_ready:
		return -1
	for i in _mem_flags.size():
		if (_mem_flags[i] & _F_ACTIVE) != 0 and is_instance_valid(_mem_targets[i]) and _mem_targets[i] == target:
			return i
	return -1


func _acquire_slot(target: Node3D) -> int:
	var idx := _find_slot(target)
	if idx >= 0:
		return idx
	var evict := 0
	var lowest := INF
	for i in _mem_flags.size():
		if (_mem_flags[i] & _F_ACTIVE) == 0 or not is_instance_valid(_mem_targets[i]):
			evict = i
			break
		var score := _mem_certainty[i] + (2.0 if (_mem_flags[i] & _F_NOTICED) != 0 else 0.0)
		if score < lowest:
			lowest = score
			evict = i
	_mem_targets[evict] = target
	_mem_pos[evict] = target.global_position
	_mem_time[evict] = 0.0
	_mem_certainty[evict] = 0.0
	_mem_awareness[evict] = 0.0
	_mem_unseen[evict] = 0.0
	_mem_flags[evict] = _F_ACTIVE
	return evict


func _clear_slot(i: int) -> void:
	_mem_targets[i] = null
	_mem_certainty[i] = 0.0
	_mem_awareness[i] = 0.0
	_mem_unseen[i] = 0.0
	_mem_flags[i] = 0


func _bind_manager() -> void:
	if is_inside_tree():
		var mgr := get_tree().get_first_node_in_group(MANAGER_GROUP)
		if mgr != null and mgr != _manager:
			_manager = mgr
			_manager.call(&"register_perceiver", self)


func _record_harness_event(cat: String, target: Node3D, pos: Vector3, db: float, tag: StringName) -> void:
	var harness := get_node_or_null(^"/root/Harness")
	if harness != null:
		var t_name := String(target.name) if is_instance_valid(target) else ""
		harness.call(&"record_event", cat, {
			"perceiver": String(name), "target": t_name, "tag": String(tag), "db": snappedf(db, 0.01),
			"position": [snappedf(pos.x, 0.01), snappedf(pos.y, 0.01), snappedf(pos.z, 0.01)],
		})
