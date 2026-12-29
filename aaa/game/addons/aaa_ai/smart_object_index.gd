class_name AaaSmartObjectIndex
extends RefCounted
## Flat XZ spatial-hash index, exclusive slot claim manager and debug view for smart objects (G15).
##
## Supports both `AaaSmartObject` (`Node3D`) instances and node-less packed places (`define_kind()` +
## `register_place()`), sharing one `AaaSmartObject.Kind` record per kind and storing per-place/per-slot state in
## flat packed arrays addressed by generational 32-bit handles (`(gen << 20) | slot_idx`). Queries are deterministic
## (ascending squared 3D distance, ties broken by registration order), reject non-finite inputs, fall back to a
## bounded O(N) scan on huge radii, and allocate zero heap memory on the hot path of `query_into()`/`query_nearest()`.
##
## Moving `AaaSmartObject` nodes update in the same frame via synchronous `NOTIFICATION_LOCAL_TRANSFORM_CHANGED` and a
## deduplicated watched-parent table for moving ancestors, with lazy flushing on query and zero idle `_process` cost.
## Agents are tracked by `Object.get_instance_id()` (no strong ref), and all state mutations complete before emitting
## `slot_released` so re-entrant listeners are safe.

signal slot_claimed(slot_handle: int, object: Node3D, slot_index: int, agent: Object)
signal slot_used(slot_handle: int, object: Node3D, slot_index: int, agent: Object)
signal slot_released(slot_handle: int, object: Node3D, slot_index: int, reason: StringName)

const SmartObject := preload("res://addons/aaa_ai/smart_object.gd")

const INVALID_HANDLE := -1
const STATE_FREE := 0
const STATE_CLAIMED := 1
const STATE_USED := 2
const STATE_DISABLED := 3

const DEFAULT_CELL_SIZE := 12.0  # metres
const DEFAULT_CLAIM_TIMEOUT := 10.0  # seconds

const _GEN_SHIFT := 20
const _IDX_MASK := 0xFFFFF
const _MAX_GEN := 0x7FF
const _PRIME_X := 73856093
const _PRIME_Z := 19349663
const _INIT_BUCKETS := 256
const _MAX_BIT_TAGS := 63

const COLOR_FREE := Color(0.12, 0.85, 0.28, 1.0)
const COLOR_CLAIMED := Color(0.98, 0.72, 0.08, 1.0)
const COLOR_USED := Color(0.92, 0.16, 0.20, 1.0)
const COLOR_DISABLED := Color(0.42, 0.45, 0.50, 1.0)
const COLOR_ENTER := Color(0.20, 0.75, 0.95, 1.0)
const COLOR_EXIT := Color(0.76, 0.48, 0.96, 1.0)

var cell_size: float = DEFAULT_CELL_SIZE:
	set(value):
		var clamped := maxf(value, 0.5) if is_finite(value) else DEFAULT_CELL_SIZE
		if is_equal_approx(cell_size, clamped):
			return
		cell_size = clamped
		_inv_cell_size = 1.0 / cell_size
		if not _bucket_head.is_empty():
			_rehash_all_buckets()

var default_claim_timeout: float = DEFAULT_CLAIM_TIMEOUT

var _inv_cell_size: float = 1.0 / DEFAULT_CELL_SIZE
var _self_id: int = 0
var _now_sec: float = 0.0
var _next_stable_id: int = 1

# Shared Kind records (one record per object kind) and pre-interned per-slot tag bitmasks.
var _kinds: Array[SmartObject.Kind] = []
var _kind_masks: Array[PackedInt64Array] = []
var _kind_overflow: Dictionary = {}  # (kind_id << 16 | local_idx) -> PackedStringArray

# Per-object / per-place flat storage (intrusive slot linked list via _obj_first_slot / _slot_obj_next).
var _obj_count: int = 0
var _alive_obj_count: int = 0
var _free_obj_ids := PackedInt32Array()
var _obj_alive := PackedByteArray()
var _obj_dirty := PackedByteArray()
var _obj_is_place := PackedByteArray()
var _place_generation := PackedInt32Array()
var _obj_place_enabled := PackedByteArray()
var _obj_kind := PackedInt32Array()
var _obj_first_slot := PackedInt32Array()
var _obj_watch_idx := PackedInt32Array()
var _obj_watch_prev := PackedInt32Array()
var _obj_watch_next := PackedInt32Array()
var _objects: Array[SmartObject] = []  # lazily grown only for Node3D smart objects
var _place_pos := PackedVector3Array()  # lazily grown only for node-less packed places
var _place_bx := PackedVector3Array()
var _place_by := PackedVector3Array()
var _place_bz := PackedVector3Array()
var _dirty_objects := PackedInt32Array()
var _dirty_count: int = 0

# Deduplicated watched parent Node3Ds for same-frame ancestor move detection (zero allocs per query).
var _watch_pids := PackedInt64Array()
var _watch_xforms: Array[Transform3D] = []
var _watch_first_oid := PackedInt32Array()
var _watch_by_pid: Dictionary[int, int] = {}
var _watch_count: int = 0

# Flat per-slot arrays addressed by generational 32-bit handles.
var _slot_count: int = 0
var _alive_slot_count: int = 0
var _free_slot_ids := PackedInt32Array()
var _slot_alive := PackedByteArray()
var _slot_gen := PackedInt32Array()
var _slot_handle := PackedInt32Array()
var _slot_stable_id := PackedInt32Array()
var _slot_obj := PackedInt32Array()
var _slot_local := PackedInt32Array()
var _slot_obj_next := PackedInt32Array()
var _slot_x := PackedFloat32Array()
var _slot_y := PackedFloat32Array()
var _slot_z := PackedFloat32Array()
var _slot_tag_mask := PackedInt64Array()
var _slot_state := PackedByteArray()
var _slot_claimer_id := PackedInt64Array()
var _slot_deadline := PackedFloat64Array()
var _slot_active_pos := PackedInt32Array()

var _bucket_head := PackedInt32Array()
var _bucket_mask: int = 0
var _slot_bucket := PackedInt32Array()
var _slot_prev := PackedInt32Array()
var _slot_next := PackedInt32Array()
var _slot_cell_key := PackedInt64Array()

var _active_claims := PackedInt32Array()
var _active_claim_count: int = 0
var _tag_bits: Dictionary[String, int] = {}
var _next_tag_bit: int = 0
var _slot_overflow_tags: Dictionary = {}

var _q_handles := PackedInt32Array()
var _q_dists := PackedFloat64Array()
var _q_ids := PackedInt32Array()
var _q_cap: int = 64
var _empty_tags := PackedStringArray()
var _q_overflow := PackedStringArray()
var _stale_s := PackedInt32Array()
var _stale_r: Array[StringName] = []
var _stale_count: int = 0


class _DebugBuf extends RefCounted:
	var verts := PackedVector3Array()
	var cols := PackedColorArray()


func _init(p_cell_size: float = DEFAULT_CELL_SIZE, p_default_timeout: float = DEFAULT_CLAIM_TIMEOUT) -> void:
	_self_id = get_instance_id()
	cell_size = maxf(p_cell_size, 0.5) if is_finite(p_cell_size) else DEFAULT_CELL_SIZE
	_inv_cell_size = 1.0 / cell_size
	default_claim_timeout = maxf(p_default_timeout, 0.0) if is_finite(p_default_timeout) else DEFAULT_CLAIM_TIMEOUT
	_bucket_head.resize(_INIT_BUCKETS)
	_bucket_head.fill(-1)
	_bucket_mask = _INIT_BUCKETS - 1
	_q_handles.resize(_q_cap)
	_q_dists.resize(_q_cap)
	_q_ids.resize(_q_cap)
	_dirty_objects.resize(64)
	_active_claims.resize(64)
	_stale_s.resize(16)
	_stale_r.resize(16)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		_detach_all_objects(_objects, _obj_alive, _self_id)


static func _detach_all_objects(objs: Array[SmartObject], alive: PackedByteArray, index_id: int) -> void:
	for oid in objs.size():
		if oid < alive.size() and alive[oid] == 1 and objs[oid] != null and is_instance_valid(objs[oid]):
			objs[oid]._detach_index(index_id)


# --- Shared kinds, packed places and Node3D smart object registration ---------------------------------------


## Snapshots a shared `AaaSmartObject.Kind` record once and returns its integer `kind_id` for `register_place()`.
func define_kind(kind: SmartObject.Kind) -> int:
	if kind == null:
		push_error("AaaSmartObjectIndex: cannot define null Kind.")
		return -1
	var kind_id := _kinds.size()
	var count := kind.slot_count()
	# Keep poses and tags consistent with the cached masks if the caller edits its template.
	var frozen := SmartObject.Kind.new()
	for i in count:
		frozen.add_slot(kind.slot_pose(i), kind.effective_tags(i),
			kind.slot_enter_pose(i), kind.slot_exit_pose(i), kind.slot_metadata(i))
	_kinds.append(frozen)
	var masks := PackedInt64Array()
	masks.resize(count)
	for local_idx in count:
		var res := _intern_tags(frozen.effective_tags(local_idx))
		masks[local_idx] = int(res["mask"])
		var ov: PackedStringArray = res["overflow"]
		if not ov.is_empty():
			_kind_overflow[(kind_id << 16) | local_idx] = ov
	_kind_masks.append(masks)
	return kind_id


## Registers a lightweight place backed by packed arrays and shared `kind_id` (zero `Node3D` overhead).
func register_place(kind_id: int, world_xform: Transform3D, is_enabled: bool = true) -> PackedInt32Array:
	if kind_id < 0 or kind_id >= _kinds.size():
		push_error("AaaSmartObjectIndex: invalid kind_id %d." % kind_id)
		return PackedInt32Array()
	var kind := _kinds[kind_id]
	if not _can_allocate_slots(kind.slot_count()):
		return PackedInt32Array()
	var oid := _alloc_obj_id()
	_obj_is_place[oid] = 1
	_obj_place_enabled[oid] = 1 if is_enabled else 0
	_obj_kind[oid] = kind_id
	if _place_pos.size() <= oid:
		var next_cap := maxi(_place_pos.size() * 2, oid + 1)
		_place_generation.resize(next_cap)
		_place_pos.resize(next_cap)
		_place_bx.resize(next_cap)
		_place_by.resize(next_cap)
		_place_bz.resize(next_cap)
	_place_generation[oid] += 1
	_place_pos[oid] = world_xform.origin
	_place_bx[oid] = world_xform.basis.x
	_place_by[oid] = world_xform.basis.y
	_place_bz[oid] = world_xform.basis.z
	var count := kind.slot_count()
	var masks := _kind_masks[kind_id]
	var handles := PackedInt32Array()
	handles.resize(count)
	var prev_s := -1
	for local_idx in count:
		var ov_v: Variant = _kind_overflow.get((kind_id << 16) | local_idx)
		var pos := (world_xform * kind.slot_pose(local_idx)).origin
		var s := _alloc_slot_raw(oid, local_idx, pos, is_enabled, masks[local_idx], ov_v)
		if prev_s == -1:
			_obj_first_slot[oid] = s
		else:
			_slot_obj_next[prev_s] = s
		prev_s = s
		handles[local_idx] = _slot_handle[s]
	_maybe_grow_buckets()
	return handles


## Returns the `place_id` for a slot handle created by `register_place()`, or `-1` otherwise.
func place_id_of(slot_handle: int) -> int:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return -1
	var oid := _slot_obj[s]
	if oid < 0 or _obj_is_place[oid] == 0:
		return -1
	return (_place_generation[oid] << 32) | oid


func _decode_place(token: int) -> int:
	var oid := token & 0xffffffff
	if token < 0 or oid >= _obj_count or not _obj_alive[oid] or not _obj_is_place[oid]:
		return -1
	return oid if token >> 32 == _place_generation[oid] else -1


## Moves a packed place registered via `register_place()` to `world_xform` and updates its hash cells immediately.
func move_place(place_id: int, world_xform: Transform3D) -> bool:
	place_id = _decode_place(place_id)
	if place_id == -1:
		return false
	_place_pos[place_id] = world_xform.origin
	_place_bx[place_id] = world_xform.basis.x
	_place_by[place_id] = world_xform.basis.y
	_place_bz[place_id] = world_xform.basis.z
	var kind := _kinds[_obj_kind[place_id]]
	var s := _obj_first_slot[place_id]
	while s != -1:
		_update_slot_position(s, (world_xform * kind.slot_pose(_slot_local[s])).origin)
		s = _slot_obj_next[s]
	return true


func unregister_place(place_id: int) -> bool:
	place_id = _decode_place(place_id)
	if place_id == -1:
		return false
	return _unregister_obj_id(place_id, false)


## Registers an `AaaSmartObject` (`Node3D`) and all of its slots (implicit identity slot if none added). Idempotent.
func register(obj: SmartObject) -> PackedInt32Array:
	if obj == null or not is_instance_valid(obj):
		push_error("AaaSmartObjectIndex: cannot register null or freed object.")
		return PackedInt32Array()
	var my_id := _self_id
	if obj._index_id == my_id and obj._index_obj_id >= 0 and obj._index_obj_id < _obj_count and _obj_alive[obj._index_obj_id] == 1:
		return handles_for(obj)
	if obj._index_id != 0 and obj._index_id != my_id and is_instance_id_valid(obj._index_id):
		push_error("AaaSmartObjectIndex: object '%s' is already registered in another index." % obj.name)
		return PackedInt32Array()
	if not _can_allocate_slots(obj.effective_slot_count()):
		return PackedInt32Array()
	var oid := _alloc_obj_id()
	_obj_is_place[oid] = 0
	_obj_kind[oid] = -1
	if _objects.size() <= oid:
		_objects.resize(maxi(_objects.size() * 2, oid + 1))
	_objects[oid] = obj
	obj._attach_index(my_id, oid)
	if obj.is_inside_tree():
		_watch_attach(oid, obj)
	var xf := obj.world_transform()
	var count := obj.effective_slot_count()
	var handles := PackedInt32Array()
	handles.resize(count)
	var prev_s := -1
	for local_idx in count:
		var s := _alloc_slot_for_node(oid, local_idx, obj, xf)
		if prev_s == -1:
			_obj_first_slot[oid] = s
		else:
			_slot_obj_next[prev_s] = s
		prev_s = s
		handles[local_idx] = _slot_handle[s]
	_maybe_grow_buckets()
	return handles


func unregister(obj: SmartObject) -> bool:
	if obj == null or not is_instance_valid(obj) or obj._index_id != _self_id:
		return false
	return _unregister_obj_id(obj._index_obj_id, false)


func handles_for(obj: SmartObject) -> PackedInt32Array:
	if obj == null or not is_instance_valid(obj) or obj._index_id != _self_id:
		return PackedInt32Array()
	var oid := obj._index_obj_id
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return PackedInt32Array()
	var out := PackedInt32Array()
	var s := _obj_first_slot[oid]
	while s != -1:
		out.append(_slot_handle[s])
		s = _slot_obj_next[s]
	return out


func object_count() -> int:
	return _alive_obj_count


func slot_count() -> int:
	return _alive_slot_count


func active_claim_count() -> int:
	return _active_claim_count


## Flushes watched ancestor moves and dirty moved objects into their current spatial hash cells.
func sync_transforms() -> int:
	if _watch_count > 0:
		_check_watched_parents()
	if _dirty_count == 0:
		return 0
	var flushed := 0
	var count := _dirty_count
	_dirty_count = 0
	var pending: Variant = null
	for k in count:
		var oid := _dirty_objects[k]
		if oid < 0 or oid >= _obj_count:
			continue
		_obj_dirty[oid] = 0
		if _obj_alive[oid] == 0 or _obj_is_place[oid] == 1:
			continue
		var obj: SmartObject = _objects[oid] if oid < _objects.size() else null
		if obj == null or not is_instance_valid(obj):
			if pending == null:
				pending = []
			_unregister_obj_id_no_emit(oid, true, pending as Array)
			continue
		var xf := obj.world_transform()
		var s := _obj_first_slot[oid]
		while s != -1:
			_update_slot_position(s, (xf * obj.slot_pose(_slot_local[s])).origin)
			s = _slot_obj_next[s]
		flushed += 1
	if pending != null and not (pending as Array).is_empty():
		_emit_pending_releases(pending as Array)
	return flushed


# --- Deterministic spatial queries --------------------------------------------------------------------------


## Free slot handles within `radius` m of `origin` matching `required_tag` (empty = any), deterministic order.
func query(origin: Vector3, radius: float, required_tag: String = "", max_results: int = 0) -> PackedInt32Array:
	var found := _query_core(origin, radius, required_tag, _empty_tags, max_results)
	return _q_handles.slice(0, found) if found > 0 else PackedInt32Array()


## Free slot handles within `radius` m of `origin` carrying every tag in `required_tags`.
func query_tags(
	origin: Vector3, radius: float, required_tags: PackedStringArray, max_results: int = 0
) -> PackedInt32Array:
	var found := _query_core(origin, radius, "", required_tags, max_results)
	return _q_handles.slice(0, found) if found > 0 else PackedInt32Array()


## Writes matching free slot handles into caller-owned `out_slots` and returns count. Zero allocation on hot path.
func query_into(
	origin: Vector3, radius: float, out_slots: Array[int], required_tag: String = "", max_results: int = 0
) -> int:
	var found := _query_core(origin, radius, required_tag, _empty_tags, max_results)
	out_slots.resize(found)
	for i in found:
		out_slots[i] = _q_handles[i]
	return found


## Nearest free matching slot handle within `radius` m, or `INVALID_HANDLE`. Zero allocation on hot path.
func query_nearest(origin: Vector3, radius: float, required_tag: String = "") -> int:
	var found := _query_core(origin, radius, required_tag, _empty_tags, 1)
	return _q_handles[0] if found > 0 else INVALID_HANDLE


# --- Exclusive claims, usage, release and deterministic timeouts --------------------------------------------


## Exclusively reserves `slot_handle` for `agent` (`timeout_sec < 0` uses default; `0` disables timeout).
func claim(slot_handle: int, agent: Object, timeout_sec: float = -1.0) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1 or agent == null or not is_instance_valid(agent) or not is_finite(timeout_sec):
		return false
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
		return false
	if _slot_state[s] != STATE_FREE or not is_instance_valid(agent):
		return false
	var eff := default_claim_timeout if timeout_sec < 0.0 else timeout_sec
	_slot_state[s] = STATE_CLAIMED
	_slot_claimer_id[s] = agent.get_instance_id()
	_slot_deadline[s] = (_now_sec + eff) if eff > 0.0 else 0.0
	_add_active_claim(s)
	slot_claimed.emit(slot_handle, _node_for_oid(_slot_obj[s]), _slot_local[s], agent)
	return true


func renew_claim(slot_handle: int, agent: Object, timeout_sec: float = -1.0) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1 or agent == null or not is_instance_valid(agent) or not is_finite(timeout_sec):
		return false
	if _check_slot_stale(s):
		return false
	if _slot_state[s] != STATE_CLAIMED or _slot_claimer_id[s] != agent.get_instance_id():
		return false
	var eff := default_claim_timeout if timeout_sec < 0.0 else timeout_sec
	_slot_deadline[s] = (_now_sec + eff) if eff > 0.0 else 0.0
	return true


## Transitions a claimed slot to `STATE_USED` (clears travel timeout unless `use_timeout_sec > 0`).
func begin_use(slot_handle: int, agent: Object, use_timeout_sec: float = 0.0) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1 or agent == null or not is_instance_valid(agent) or not is_finite(use_timeout_sec):
		return false
	if _check_slot_stale(s):
		return false
	if _slot_state[s] != STATE_CLAIMED or _slot_claimer_id[s] != agent.get_instance_id():
		return false
	_slot_state[s] = STATE_USED
	_slot_deadline[s] = (_now_sec + use_timeout_sec) if use_timeout_sec > 0.0 else 0.0
	slot_used.emit(slot_handle, _node_for_oid(_slot_obj[s]), _slot_local[s], agent)
	return true


## Releases a claimed or used slot (when `agent` is given, only the owning agent may release it).
func release(slot_handle: int, agent: Object = null) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return false
	if _check_slot_stale(s):
		return false
	var st := _slot_state[s]
	if st != STATE_CLAIMED and st != STATE_USED:
		return false
	if agent != null and (not is_instance_valid(agent) or _slot_claimer_id[s] != agent.get_instance_id()):
		return false
	_release_internal(s, &"released")
	return true


func release_all_for_agent(agent: Object) -> int:
	if agent == null or not is_instance_valid(agent) or _active_claim_count == 0:
		return 0
	var aid := agent.get_instance_id()
	var pending: Variant = null
	var i := _active_claim_count - 1
	while i >= 0:
		var s := _active_claims[i]
		if _slot_claimer_id[s] == aid:
			if pending == null:
				pending = []
			_release_slot_no_emit(s, &"released", pending as Array)
		i -= 1
	if pending == null:
		return 0
	var list := pending as Array
	var released := list.size()
	_emit_pending_releases(list)
	return released


## Advances the deterministic simulation clock by `delta_sec` s and releases expired or freed-agent claims.
func advance(delta_sec: float) -> int:
	if is_finite(delta_sec) and delta_sec > 0.0:
		_now_sec += delta_sec
	return prune() if _active_claim_count > 0 else 0


## Sweeps active claims in O(active_claims), releasing freed agents and expired timeouts.
func prune() -> int:
	if _active_claim_count == 0:
		return 0
	var now := _now_sec
	var pending: Variant = null
	var i := _active_claim_count - 1
	while i >= 0:
		var s := _active_claims[i]
		if not is_instance_id_valid(_slot_claimer_id[s]):
			if pending == null:
				pending = []
			_release_slot_no_emit(s, &"freed", pending as Array)
		elif _slot_deadline[s] > 0.0 and now >= _slot_deadline[s]:
			if pending == null:
				pending = []
			_release_slot_no_emit(s, &"timeout", pending as Array)
		i -= 1
	if pending == null:
		return 0
	var list := pending as Array
	var released := list.size()
	_emit_pending_releases(list)
	return released


# --- Introspection and debug view ---------------------------------------------------------------------------


func is_valid_handle(slot_handle: int) -> bool:
	return _decode_handle(slot_handle) != -1


func slot_state(slot_handle: int) -> int:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return -1
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
		return -1
	return _slot_state[s]


func slot_object(slot_handle: int) -> SmartObject:
	var s := _decode_handle(slot_handle)
	return _node_for_oid(_slot_obj[s]) if s != -1 else null


func slot_local_index(slot_handle: int) -> int:
	var s := _decode_handle(slot_handle)
	return _slot_local[s] if s != -1 else -1


func slot_claimer(slot_handle: int) -> Object:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return null
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
		return null
	var cid := _slot_claimer_id[s]
	return instance_from_id(cid) if cid != 0 and is_instance_id_valid(cid) else null


func slot_world_pose(slot_handle: int) -> Transform3D:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return Transform3D.IDENTITY
	var oid := _slot_obj[s]
	return _obj_world_xform(oid) * _slot_local_pose(oid, _slot_local[s])


func slot_world_enter_pose(slot_handle: int) -> Transform3D:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return Transform3D.IDENTITY
	var oid := _slot_obj[s]
	return _obj_world_xform(oid) * _slot_local_enter_pose(oid, _slot_local[s])


func slot_world_exit_pose(slot_handle: int) -> Transform3D:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return Transform3D.IDENTITY
	var oid := _slot_obj[s]
	return _obj_world_xform(oid) * _slot_local_exit_pose(oid, _slot_local[s])


func slot_tags(slot_handle: int) -> PackedStringArray:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return PackedStringArray()
	var oid := _slot_obj[s]
	if _obj_is_place[oid] == 1:
		return _kinds[_obj_kind[oid]].effective_tags(_slot_local[s]).duplicate()
	var obj := _node_for_oid(oid)
	return obj.effective_tags(_slot_local[s]) if obj != null else PackedStringArray()


func stats() -> Dictionary:
	sync_transforms()
	prune()
	var c := [0, 0, 0, 0]
	for s in _slot_count:
		if _slot_alive[s] == 1:
			c[_slot_state[s]] += 1
	return {
		"objects": _alive_obj_count, "slots": _alive_slot_count, "free": c[0], "claimed": c[1],
		"used": c[2], "disabled": c[3], "buckets": _bucket_head.size(), "dirty": _dirty_count,
	}


## Creates an on-demand, single-draw-call `MeshInstance3D` showing free (green), claimed (amber), used (red) and
## disabled (grey) slots, `-Z` facing arrows, state beacons, and cyan/violet enter/exit pose markers.
func build_debug_mesh() -> MeshInstance3D:
	var inst := MeshInstance3D.new()
	inst.name = "AaaSmartObjectDebugView"
	inst.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.vertex_color_use_as_albedo = true
	mat.vertex_color_is_srgb = true
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	inst.material_override = mat
	inst.mesh = ArrayMesh.new()
	update_debug_mesh(inst)
	return inst


func update_debug_mesh(target: MeshInstance3D) -> Dictionary:
	sync_transforms()
	prune()
	var buf := _DebugBuf.new()
	var counts := {"free": 0, "claimed": 0, "used": 0, "disabled": 0, "triangles": 0}
	for s in _slot_count:
		if _slot_alive[s] == 0:
			continue
		var oid := _slot_obj[s]
		if oid < 0 or _obj_alive[oid] == 0:
			continue
		var local_idx := _slot_local[s]
		var xf := _obj_world_xform(oid)
		var pose := xf * _slot_local_pose(oid, local_idx)
		var enter_p := xf * _slot_local_enter_pose(oid, local_idx)
		var exit_p := xf * _slot_local_exit_pose(oid, local_idx)
		var col := COLOR_FREE
		var beacon_h := 0.38
		match _slot_state[s]:
			STATE_FREE:
				counts["free"] += 1
			STATE_CLAIMED:
				col = COLOR_CLAIMED
				beacon_h = 0.68
				counts["claimed"] += 1
			STATE_USED:
				col = COLOR_USED
				beacon_h = 0.98
				counts["used"] += 1
			STATE_DISABLED:
				col = COLOR_DISABLED
				beacon_h = 0.20
				counts["disabled"] += 1
		var up := pose.basis.y.normalized() if pose.basis.y.length_squared() > 1e-6 else Vector3.UP
		var fwd := (-pose.basis.z).normalized() if pose.basis.z.length_squared() > 1e-6 else Vector3.FORWARD
		var right := fwd.cross(up).normalized()
		if right.length_squared() < 1e-6:
			right = Vector3.RIGHT
		var lift := up * 0.03
		var center := pose.origin + lift
		_emit_disc(buf, center, right, fwd, 0.32, 8, col)
		_emit_tri(buf, center + up * 0.005 + fwd * 0.56, center + up * 0.005 + fwd * 0.25 - right * 0.22,
				center + up * 0.005 + fwd * 0.25 + right * 0.22, col)
		for axis: Vector3 in [right, fwd]:
			var a := center - axis * 0.055
			var b := center + axis * 0.055
			var c := b + up * beacon_h
			var d := a + up * beacon_h
			_emit_tri(buf, a, b, c, col)
			_emit_tri(buf, a, c, d, col)
		if enter_p.origin.distance_squared_to(pose.origin) > 1e-4:
			var ep := enter_p.origin + lift
			_emit_disc(buf, ep, right, fwd, 0.16, 4, COLOR_ENTER)
			_emit_ribbon(buf, ep, center, up, 0.05, COLOR_ENTER)
		if exit_p.origin.distance_squared_to(pose.origin) > 1e-4:
			var xp := exit_p.origin + lift + up * 0.008
			_emit_disc(buf, xp, right, fwd, 0.14, 4, COLOR_EXIT)
			_emit_ribbon(buf, center + up * 0.008, xp, up, 0.04, COLOR_EXIT)
	var mesh := target.mesh as ArrayMesh
	if mesh == null:
		mesh = ArrayMesh.new()
		target.mesh = mesh
	mesh.clear_surfaces()
	if not buf.verts.is_empty():
		var arrays: Array = []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = buf.verts
		arrays[Mesh.ARRAY_COLOR] = buf.cols
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	counts["triangles"] = buf.verts.size() / 3
	return counts


# --- Core query loop and internals --------------------------------------------------------------------------


func _query_core(
	origin: Vector3, radius: float, single_tag: String, multi_tags: PackedStringArray, max_results: int
) -> int:
	if not is_finite(radius) or radius < 0.0 or not origin.is_finite():
		return 0
	var limit := max_results if max_results > 0 else 0
	var passes := 0
	while passes < 8:
		passes += 1
		if _watch_count > 0 or _dirty_count > 0:
			sync_transforms()
		if _alive_slot_count == 0:
			return 0
		var req_mask: int = 0
		if not _q_overflow.is_empty():
			_q_overflow.clear()
		if not single_tag.is_empty():
			if not _tag_bits.has(single_tag):
				return 0
			var bit: int = _tag_bits[single_tag]
			if bit >= 0:
				req_mask = 1 << bit
			else:
				_q_overflow.append(single_tag)
		elif not multi_tags.is_empty():
			for tag in multi_tags:
				if tag.is_empty():
					continue
				if not _tag_bits.has(tag):
					return 0
				var bit: int = _tag_bits[tag]
				if bit >= 0:
					req_mask |= (1 << bit)
				else:
					_q_overflow.append(tag)
		var has_ov := not _q_overflow.is_empty()
		var qx := origin.x
		var qy := origin.y
		var qz := origin.z
		var r2 := radius * radius
		var inv := _inv_cell_size
		var min_cx_f: float = floorf((qx - radius) * inv)
		var max_cx_f: float = floorf((qx + radius) * inv)
		var min_cz_f: float = floorf((qz - radius) * inv)
		var max_cz_f: float = floorf((qz + radius) * inv)
		var use_linear: bool = (
			(max_cx_f - min_cx_f + 1.0) * (max_cz_f - min_cz_f + 1.0) > float(_slot_count)
			or maxf(absf(min_cx_f), absf(max_cx_f)) > 2.0e9
			or maxf(absf(min_cz_f), absf(max_cz_f)) > 2.0e9
		)
		var states := _slot_state
		var masks := _slot_tag_mask
		var px := _slot_x
		var py := _slot_y
		var pz := _slot_z
		var sids := _slot_stable_id
		var handles := _slot_handle
		var now := _now_sec
		var found := 0
		_stale_count = 0
		if use_linear:
			var alive := _slot_alive
			for s in _slot_count:
				if alive[s] == 0 or (masks[s] & req_mask) != req_mask:
					continue
				var st := states[s]
				if st == STATE_DISABLED:
					continue
				var dx := px[s] - qx
				var dy := py[s] - qy
				var dz := pz[s] - qz
				var d2 := dx * dx + dy * dy + dz * dz
				if d2 <= r2:
					if st != STATE_FREE:
						if not is_instance_id_valid(_slot_claimer_id[s]):
							_record_stale(s, &"freed")
						elif _slot_deadline[s] > 0.0 and now >= _slot_deadline[s]:
							_record_stale(s, &"timeout")
						continue
					if has_ov and not _slot_has_all_overflow_tags(s, _q_overflow):
						continue
					var sid := sids[s]
					if limit > 0 and found == limit:
						var ld2 := _q_dists[found - 1]
						if d2 > ld2 or (d2 == ld2 and sid >= _q_ids[found - 1]):
							continue
					else:
						if found >= _q_cap:
							_grow_q_scratch()
						found += 1
					var pos := found - 1
					while pos > 0:
						var pd2 := _q_dists[pos - 1]
						if d2 < pd2 or (d2 == pd2 and sid < _q_ids[pos - 1]):
							_q_dists[pos] = pd2
							_q_ids[pos] = _q_ids[pos - 1]
							_q_handles[pos] = _q_handles[pos - 1]
							pos -= 1
						else:
							break
					_q_dists[pos] = d2
					_q_ids[pos] = sid
					_q_handles[pos] = handles[s]
		else:
			var min_cx := int(min_cx_f)
			var max_cx := int(max_cx_f)
			var min_cz := int(min_cz_f)
			var max_cz := int(max_cz_f)
			var head := _bucket_head
			var nxt := _slot_next
			var keys := _slot_cell_key
			var mask := _bucket_mask
			var cx := min_cx
			while cx <= max_cx:
				var hx := cx * _PRIME_X
				var cx_hi := cx << 32
				var cz := min_cz
				while cz <= max_cz:
					var ckey := cx_hi | (cz & 0xFFFFFFFF)
					var s := head[(hx ^ (cz * _PRIME_Z)) & mask]
					while s != -1:
						if (masks[s] & req_mask) == req_mask and keys[s] == ckey:
							var st := states[s]
							if st != STATE_DISABLED:
								var dx := px[s] - qx
								var dy := py[s] - qy
								var dz := pz[s] - qz
								var d2 := dx * dx + dy * dy + dz * dz
								if d2 <= r2:
									if st != STATE_FREE:
										if not is_instance_id_valid(_slot_claimer_id[s]):
											_record_stale(s, &"freed")
										elif _slot_deadline[s] > 0.0 and now >= _slot_deadline[s]:
											_record_stale(s, &"timeout")
									elif not has_ov or _slot_has_all_overflow_tags(s, _q_overflow):
										var sid := sids[s]
										if limit > 0 and found == limit:
											var ld2 := _q_dists[found - 1]
											if d2 > ld2 or (d2 == ld2 and sid >= _q_ids[found - 1]):
												s = nxt[s]
												continue
										else:
											if found >= _q_cap:
												_grow_q_scratch()
											found += 1
										var pos := found - 1
										while pos > 0:
											var pd2 := _q_dists[pos - 1]
											if d2 < pd2 or (d2 == pd2 and sid < _q_ids[pos - 1]):
												_q_dists[pos] = pd2
												_q_ids[pos] = _q_ids[pos - 1]
												_q_handles[pos] = _q_handles[pos - 1]
												pos -= 1
											else:
												break
										_q_dists[pos] = d2
										_q_ids[pos] = sid
										_q_handles[pos] = handles[s]
						s = nxt[s]
					cz += 1
				cx += 1
		if _stale_count == 0:
			return found
		states = PackedByteArray()
		var n_stale := _stale_count
		_stale_count = 0
		var pending: Array = []
		for i in n_stale:
			_release_slot_no_emit(_stale_s[i], _stale_r[i], pending)
		_emit_pending_releases(pending)
	return 0


func _grow_q_scratch() -> void:
	_q_cap *= 2
	_q_handles.resize(_q_cap)
	_q_dists.resize(_q_cap)
	_q_ids.resize(_q_cap)


func _record_stale(s: int, reason: StringName) -> void:
	if _stale_count >= _stale_s.size():
		var next_cap := maxi(_stale_s.size() * 2, 16)
		_stale_s.resize(next_cap)
		_stale_r.resize(next_cap)
	_stale_s[_stale_count] = s
	_stale_r[_stale_count] = reason
	_stale_count += 1


func _alloc_obj_id() -> int:
	var oid: int
	if not _free_obj_ids.is_empty():
		var last := _free_obj_ids.size() - 1
		oid = _free_obj_ids[last]
		_free_obj_ids.resize(last)
		_obj_alive[oid] = 1
		_obj_dirty[oid] = 0
		_obj_is_place[oid] = 0
		_obj_place_enabled[oid] = 1
		_obj_kind[oid] = -1
		_obj_first_slot[oid] = -1
		_obj_watch_idx[oid] = -1
		_obj_watch_prev[oid] = -1
		_obj_watch_next[oid] = -1
	else:
		oid = _obj_count
		_obj_count += 1
		_obj_alive.append(1)
		_obj_dirty.append(0)
		_obj_is_place.append(0)
		_obj_place_enabled.append(1)
		_obj_kind.append(-1)
		_obj_first_slot.append(-1)
		_obj_watch_idx.append(-1)
		_obj_watch_prev.append(-1)
		_obj_watch_next.append(-1)
	_alive_obj_count += 1
	return oid


# A packed handle has 20 index bits. Check the entire allocation before linking any slots.
func _can_allocate_slots(count: int) -> bool:
	return count <= _free_slot_ids.size() + (_IDX_MASK + 1 - _slot_count)


func _alloc_slot_for_node(oid: int, local_idx: int, obj: SmartObject, xf: Transform3D) -> int:
	var res := _intern_tags(obj.effective_tags(local_idx))
	var ov: PackedStringArray = res["overflow"]
	var pos := (xf * obj.slot_pose(local_idx)).origin
	return _alloc_slot_raw(oid, local_idx, pos, obj.is_slot_enabled(local_idx), int(res["mask"]),
			ov if not ov.is_empty() else null)


func _alloc_slot_raw(
	oid: int, local_idx: int, pos: Vector3, is_enabled: bool, tag_mask: int, ov_v: Variant
) -> int:
	var s: int
	if not _free_slot_ids.is_empty():
		var last := _free_slot_ids.size() - 1
		s = _free_slot_ids[last]
		_free_slot_ids.resize(last)
	else:
		s = _slot_count
		_slot_count += 1
		_slot_alive.append(0)
		_slot_gen.append(1)
		_slot_handle.append(INVALID_HANDLE)
		_slot_stable_id.append(0)
		_slot_obj.append(-1)
		_slot_local.append(-1)
		_slot_obj_next.append(-1)
		_slot_x.append(0.0)
		_slot_y.append(0.0)
		_slot_z.append(0.0)
		_slot_tag_mask.append(0)
		_slot_state.append(STATE_FREE)
		_slot_claimer_id.append(0)
		_slot_deadline.append(0.0)
		_slot_active_pos.append(-1)
		_slot_bucket.append(-1)
		_slot_prev.append(-1)
		_slot_next.append(-1)
		_slot_cell_key.append(0)
	_slot_alive[s] = 1
	_slot_handle[s] = (_slot_gen[s] << _GEN_SHIFT) | s
	_slot_stable_id[s] = _next_stable_id
	_next_stable_id += 1
	_slot_obj[s] = oid
	_slot_local[s] = local_idx
	_slot_obj_next[s] = -1
	_slot_claimer_id[s] = 0
	_slot_deadline[s] = 0.0
	_slot_active_pos[s] = -1
	_slot_state[s] = STATE_FREE if is_enabled else STATE_DISABLED
	_slot_tag_mask[s] = tag_mask
	if ov_v is PackedStringArray:
		_slot_overflow_tags[s] = ov_v
	else:
		_slot_overflow_tags.erase(s)
	if pos.is_finite():
		_slot_x[s] = pos.x
		_slot_y[s] = pos.y
		_slot_z[s] = pos.z
		var cx := floori(pos.x * _inv_cell_size)
		var cz := floori(pos.z * _inv_cell_size)
		_link_bucket(s, cx, cz, (cx << 32) | (cz & 0xFFFFFFFF))
	else:
		_slot_x[s] = NAN
		_slot_y[s] = NAN
		_slot_z[s] = NAN
	_alive_slot_count += 1
	return s


func _free_slot_no_emit(s: int, obj: SmartObject, pending: Array) -> void:
	if _slot_state[s] == STATE_CLAIMED or _slot_state[s] == STATE_USED:
		_release_slot_no_emit(s, &"unregistered", pending, obj)
	_unlink_bucket(s)
	_slot_overflow_tags.erase(s)
	_slot_alive[s] = 0
	_slot_handle[s] = INVALID_HANDLE
	_slot_obj[s] = -1
	_slot_local[s] = -1
	_slot_obj_next[s] = -1
	# Never wrap a generation. An old handle must stay invalid for the life of this index.
	if _slot_gen[s] < _MAX_GEN:
		_slot_gen[s] += 1
		_free_slot_ids.append(s)
	_alive_slot_count -= 1


func _unregister_obj_id(oid: int, from_predelete: bool) -> bool:
	var pending: Array = []
	var ok := _unregister_obj_id_no_emit(oid, from_predelete, pending)
	if not pending.is_empty():
		_emit_pending_releases(pending)
	return ok


func _unregister_obj_id_no_emit(oid: int, from_predelete: bool, pending: Array) -> bool:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return false
	var obj := _node_for_oid(oid)
	var first_s := _obj_first_slot[oid]
	_watch_detach(oid)
	if oid < _objects.size():
		_objects[oid] = null
	_obj_alive[oid] = 0
	_obj_dirty[oid] = 0
	_obj_is_place[oid] = 0
	_obj_kind[oid] = -1
	_obj_first_slot[oid] = -1
	# Retire the entry rather than wrap a public token back to an old identity.
	if oid >= _place_generation.size() or _place_generation[oid] < 0x7fffffff:
		_free_obj_ids.append(oid)
	_alive_obj_count -= 1
	if not from_predelete and obj != null:
		obj._detach_index(_self_id)
	var s := first_s
	while s != -1:
		var next_s := _slot_obj_next[s]
		_free_slot_no_emit(s, obj, pending)
		s = next_s
	return true


func _decode_handle(slot_handle: int) -> int:
	if slot_handle <= 0:
		return -1
	var s := slot_handle & _IDX_MASK
	if s >= _slot_count or _slot_alive[s] == 0 or _slot_gen[s] != (slot_handle >> _GEN_SHIFT):
		return -1
	return s


func _check_slot_stale(s: int) -> bool:
	var st := _slot_state[s]
	if st != STATE_CLAIMED and st != STATE_USED:
		return false
	if not is_instance_id_valid(_slot_claimer_id[s]):
		_release_internal(s, &"freed")
		return true
	if _slot_deadline[s] > 0.0 and _now_sec >= _slot_deadline[s]:
		_release_internal(s, &"timeout")
		return true
	return false


func _release_internal(s: int, reason: StringName) -> void:
	var pending: Array = []
	if _release_slot_no_emit(s, reason, pending):
		_emit_pending_releases(pending)


func _release_slot_no_emit(s: int, reason: StringName, pending: Array, obj_override: SmartObject = null) -> bool:
	if _slot_state[s] != STATE_CLAIMED and _slot_state[s] != STATE_USED:
		return false
	var handle := _slot_handle[s]
	var oid := _slot_obj[s]
	var obj: SmartObject = obj_override if obj_override != null else _node_for_oid(oid)
	var local_idx := _slot_local[s]
	var keep := false
	if reason != &"disabled" and reason != &"unregistered" and oid >= 0 and oid < _obj_count and _obj_alive[oid] == 1:
		if _obj_is_place[oid] == 1:
			keep = _obj_place_enabled[oid] == 1
		elif obj != null:
			keep = obj.is_slot_enabled(local_idx)
	_slot_state[s] = STATE_FREE if keep else STATE_DISABLED
	_slot_claimer_id[s] = 0
	_slot_deadline[s] = 0.0
	_remove_active_claim(s)
	pending.append([handle, obj if is_instance_valid(obj) else null, local_idx, reason])
	return true


func _emit_pending_releases(pending: Array) -> void:
	for ev: Array in pending:
		var obj: Node3D = (ev[1] as Node3D) if ev[1] != null and is_instance_valid(ev[1]) else null
		slot_released.emit(int(ev[0]), obj, int(ev[2]), ev[3] as StringName)


func _add_active_claim(s: int) -> void:
	if _slot_active_pos[s] != -1:
		return
	if _active_claim_count >= _active_claims.size():
		_active_claims.resize(maxi(_active_claims.size() * 2, 64))
	_active_claims[_active_claim_count] = s
	_slot_active_pos[s] = _active_claim_count
	_active_claim_count += 1


func _remove_active_claim(s: int) -> void:
	var pos := _slot_active_pos[s]
	if pos == -1:
		return
	_active_claim_count -= 1
	if pos != _active_claim_count:
		var last_s := _active_claims[_active_claim_count]
		_active_claims[pos] = last_s
		_slot_active_pos[last_s] = pos
	_slot_active_pos[s] = -1


func _intern_tags(tags: PackedStringArray) -> Dictionary:
	var mask: int = 0
	var overflow := PackedStringArray()
	for tag in tags:
		if tag.is_empty():
			continue
		var bit: int
		if _tag_bits.has(tag):
			bit = _tag_bits[tag]
		elif _next_tag_bit < _MAX_BIT_TAGS:
			bit = _next_tag_bit
			_next_tag_bit += 1
			_tag_bits[tag] = bit
		else:
			bit = -2
			_tag_bits[tag] = bit
		if bit >= 0:
			mask |= (1 << bit)
		else:
			overflow.append(tag)
	return {"mask": mask, "overflow": overflow}


func _apply_slot_tags(s: int, tags: PackedStringArray) -> void:
	var res := _intern_tags(tags)
	_slot_tag_mask[s] = int(res["mask"])
	var ov: PackedStringArray = res["overflow"]
	if ov.is_empty():
		_slot_overflow_tags.erase(s)
	else:
		_slot_overflow_tags[s] = ov


func _slot_has_all_overflow_tags(s: int, required: PackedStringArray) -> bool:
	var ov: Variant = _slot_overflow_tags.get(s)
	if ov is not PackedStringArray:
		return false
	var arr := ov as PackedStringArray
	for tag in required:
		if not arr.has(tag):
			return false
	return true


func _node_for_oid(oid: int) -> SmartObject:
	if oid < 0 or oid >= _objects.size():
		return null
	var obj := _objects[oid]
	return obj if obj != null and is_instance_valid(obj) else null


func _obj_world_xform(oid: int) -> Transform3D:
	if _obj_is_place[oid] == 1:
		return Transform3D(Basis(_place_bx[oid], _place_by[oid], _place_bz[oid]), _place_pos[oid])
	var obj := _node_for_oid(oid)
	return obj.world_transform() if obj != null else Transform3D.IDENTITY


func _slot_local_pose(oid: int, local_idx: int) -> Transform3D:
	if _obj_is_place[oid] == 1:
		return _kinds[_obj_kind[oid]].slot_pose(local_idx)
	var obj := _node_for_oid(oid)
	return obj.slot_pose(local_idx) if obj != null else Transform3D.IDENTITY


func _slot_local_enter_pose(oid: int, local_idx: int) -> Transform3D:
	if _obj_is_place[oid] == 1:
		return _kinds[_obj_kind[oid]].slot_enter_pose(local_idx)
	var obj := _node_for_oid(oid)
	return obj.slot_enter_pose(local_idx) if obj != null else Transform3D.IDENTITY


func _slot_local_exit_pose(oid: int, local_idx: int) -> Transform3D:
	if _obj_is_place[oid] == 1:
		return _kinds[_obj_kind[oid]].slot_exit_pose(local_idx)
	var obj := _node_for_oid(oid)
	return obj.slot_exit_pose(local_idx) if obj != null else Transform3D.IDENTITY


func _update_slot_position(s: int, pos: Vector3) -> void:
	if not pos.is_finite():
		_unlink_bucket(s)
		_slot_x[s] = NAN
		_slot_y[s] = NAN
		_slot_z[s] = NAN
		return
	_slot_x[s] = pos.x
	_slot_y[s] = pos.y
	_slot_z[s] = pos.z
	var cx := floori(pos.x * _inv_cell_size)
	var cz := floori(pos.z * _inv_cell_size)
	var new_key := (cx << 32) | (cz & 0xFFFFFFFF)
	if _slot_bucket[s] == -1 or new_key != _slot_cell_key[s]:
		_unlink_bucket(s)
		_link_bucket(s, cx, cz, new_key)


func _link_bucket(s: int, cx: int, cz: int, cell_key: int) -> void:
	var b := ((cx * _PRIME_X) ^ (cz * _PRIME_Z)) & _bucket_mask
	var old_head := _bucket_head[b]
	_slot_prev[s] = -1
	_slot_next[s] = old_head
	if old_head != -1:
		_slot_prev[old_head] = s
	_bucket_head[b] = s
	_slot_bucket[s] = b
	_slot_cell_key[s] = cell_key


func _unlink_bucket(s: int) -> void:
	var b := _slot_bucket[s]
	if b == -1:
		return
	var p := _slot_prev[s]
	var n := _slot_next[s]
	if p != -1:
		_slot_next[p] = n
	else:
		_bucket_head[b] = n
	if n != -1:
		_slot_prev[n] = p
	_slot_prev[s] = -1
	_slot_next[s] = -1
	_slot_bucket[s] = -1


func _maybe_grow_buckets() -> void:
	if _alive_slot_count * 2 <= _bucket_head.size():
		return
	var target := _bucket_head.size()
	while _alive_slot_count * 2 > target:
		target *= 2
	_bucket_head.resize(target)
	_bucket_mask = target - 1
	_rehash_all_buckets()


func _rehash_all_buckets() -> void:
	_bucket_head.fill(-1)
	for s in _slot_count:
		if _slot_alive[s] == 1 and is_finite(_slot_x[s]) and is_finite(_slot_z[s]):
			var cx := floori(_slot_x[s] * _inv_cell_size)
			var cz := floori(_slot_z[s] * _inv_cell_size)
			_link_bucket(s, cx, cz, (cx << 32) | (cz & 0xFFFFFFFF))
		elif _slot_alive[s] == 1:
			_slot_prev[s] = -1
			_slot_next[s] = -1
			_slot_bucket[s] = -1


# --- Deduplicated parent watch for same-frame ancestor moves ------------------------------------------------


func _watch_attach(oid: int, obj: SmartObject) -> void:
	_watch_detach(oid)
	var parent := obj.get_parent() as Node3D
	if parent == null or not parent.is_inside_tree():
		return
	var pid := parent.get_instance_id()
	var w_idx: int
	if _watch_by_pid.has(pid):
		w_idx = _watch_by_pid[pid]
	else:
		w_idx = _watch_count
		_watch_count += 1
		if _watch_pids.size() < _watch_count:
			_watch_pids.resize(_watch_count)
			_watch_xforms.resize(_watch_count)
			_watch_first_oid.resize(_watch_count)
		_watch_pids[w_idx] = pid
		_watch_xforms[w_idx] = parent.global_transform
		_watch_first_oid[w_idx] = -1
		_watch_by_pid[pid] = w_idx
	var old_head := _watch_first_oid[w_idx]
	_obj_watch_idx[oid] = w_idx
	_obj_watch_prev[oid] = -1
	_obj_watch_next[oid] = old_head
	if old_head != -1:
		_obj_watch_prev[old_head] = oid
	_watch_first_oid[w_idx] = oid


func _watch_detach(oid: int) -> void:
	var w_idx := _obj_watch_idx[oid]
	if w_idx == -1:
		return
	var p := _obj_watch_prev[oid]
	var n := _obj_watch_next[oid]
	if p != -1:
		_obj_watch_next[p] = n
	else:
		_watch_first_oid[w_idx] = n
	if n != -1:
		_obj_watch_prev[n] = p
	_obj_watch_idx[oid] = -1
	_obj_watch_prev[oid] = -1
	_obj_watch_next[oid] = -1
	if _watch_first_oid[w_idx] == -1:
		_remove_watch_entry(w_idx)


func _remove_watch_entry(w_idx: int) -> void:
	var pid := _watch_pids[w_idx]
	_watch_by_pid.erase(pid)
	var cur := _watch_first_oid[w_idx]
	while cur != -1:
		var nxt := _obj_watch_next[cur]
		_obj_watch_idx[cur] = -1
		_obj_watch_prev[cur] = -1
		_obj_watch_next[cur] = -1
		cur = nxt
	_watch_count -= 1
	if w_idx != _watch_count:
		var moved_pid := _watch_pids[_watch_count]
		_watch_pids[w_idx] = moved_pid
		_watch_xforms[w_idx] = _watch_xforms[_watch_count]
		_watch_first_oid[w_idx] = _watch_first_oid[_watch_count]
		_watch_by_pid[moved_pid] = w_idx
		var child := _watch_first_oid[w_idx]
		while child != -1:
			_obj_watch_idx[child] = w_idx
			child = _obj_watch_next[child]
	_watch_first_oid[_watch_count] = -1


func _check_watched_parents() -> void:
	var i := _watch_count - 1
	while i >= 0:
		var pid := _watch_pids[i]
		if not is_instance_id_valid(pid):
			_remove_watch_entry(i)
			i -= 1
			continue
		var p := instance_from_id(pid) as Node3D
		if p != null and p.is_inside_tree():
			var xf := p.global_transform
			if xf != _watch_xforms[i]:
				_watch_xforms[i] = xf
				var oid := _watch_first_oid[i]
				while oid != -1:
					_mark_object_dirty(oid)
					oid = _obj_watch_next[oid]
		i -= 1


# --- Callbacks from AaaSmartObject --------------------------------------------------------------------------


func _mark_object_dirty(oid: int) -> void:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0 or _obj_dirty[oid] == 1:
		return
	_obj_dirty[oid] = 1
	if _dirty_count >= _dirty_objects.size():
		_dirty_objects.resize(maxi(_dirty_objects.size() * 2, 64))
	_dirty_objects[_dirty_count] = oid
	_dirty_count += 1


func _on_object_enter_tree(oid: int) -> void:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return
	var obj := _node_for_oid(oid)
	if obj != null:
		_watch_attach(oid, obj)
	_mark_object_dirty(oid)


func _on_object_exit_tree(oid: int) -> void:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return
	_watch_detach(oid)
	_mark_object_dirty(oid)


func _on_object_predelete(oid: int) -> void:
	_unregister_obj_id(oid, true)


func _on_object_tags_changed(oid: int) -> void:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return
	var obj := _node_for_oid(oid)
	if obj == null:
		return
	var s := _obj_first_slot[oid]
	while s != -1:
		_apply_slot_tags(s, obj.effective_tags(_slot_local[s]))
		s = _slot_obj_next[s]


func _on_object_enabled_changed(oid: int) -> void:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return
	var obj := _node_for_oid(oid)
	if obj == null:
		return
	var pending: Variant = null
	var s := _obj_first_slot[oid]
	while s != -1:
		if not obj.is_slot_enabled(_slot_local[s]):
			if _slot_state[s] == STATE_CLAIMED or _slot_state[s] == STATE_USED:
				if pending == null:
					pending = []
				_release_slot_no_emit(s, &"disabled", pending as Array, obj)
			_slot_state[s] = STATE_DISABLED
		elif _slot_state[s] == STATE_DISABLED:
			_slot_state[s] = STATE_FREE
		s = _slot_obj_next[s]
	if pending != null:
		_emit_pending_releases(pending as Array)


func _on_object_slot_added(oid: int, local_idx: int) -> void:
	if oid < 0 or oid >= _obj_count or _obj_alive[oid] == 0:
		return
	var obj := _node_for_oid(oid)
	if obj == null:
		return
	var cur := _obj_first_slot[oid]
	var tail := -1
	while cur != -1:
		if _slot_local[cur] == local_idx:
			_apply_slot_tags(cur, obj.effective_tags(local_idx))
			_update_slot_position(cur, (obj.world_transform() * obj.slot_pose(local_idx)).origin)
			return
		tail = cur
		cur = _slot_obj_next[cur]
	var s := _alloc_slot_for_node(oid, local_idx, obj, obj.world_transform())
	if tail == -1:
		_obj_first_slot[oid] = s
	else:
		_slot_obj_next[tail] = s
	_maybe_grow_buckets()


# --- Debug mesh geometry emitters ---------------------------------------------------------------------------


static func _emit_tri(buf: _DebugBuf, a: Vector3, b: Vector3, c: Vector3, col: Color) -> void:
	buf.verts.append(a)
	buf.verts.append(b)
	buf.verts.append(c)
	buf.cols.append(col)
	buf.cols.append(col)
	buf.cols.append(col)


static func _emit_disc(
	buf: _DebugBuf, center: Vector3, right: Vector3, fwd: Vector3, radius: float, sides: int, col: Color
) -> void:
	var step := TAU / float(sides)
	for i in sides:
		var a0 := step * float(i)
		var a1 := step * float(i + 1)
		_emit_tri(buf, center, center + (right * cos(a0) + fwd * sin(a0)) * radius,
				center + (right * cos(a1) + fwd * sin(a1)) * radius, col)


static func _emit_ribbon(buf: _DebugBuf, from: Vector3, to: Vector3, up: Vector3, half_w: float, col: Color) -> void:
	var dir := to - from
	if dir.length_squared() < 1e-6:
		return
	var side := dir.cross(up).normalized() * half_w
	if side.length_squared() < 1e-6:
		side = Vector3.RIGHT * half_w
	_emit_tri(buf, from - side, from + side, to + side, col)
	_emit_tri(buf, from - side, to + side, to - side, col)
