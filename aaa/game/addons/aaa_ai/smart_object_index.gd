class_name AaaSmartObjectIndex
extends RefCounted
## Flat XZ spatial-hash index, exclusive slot claim manager and debug view for `AaaSmartObject` nodes (G15).
##
## Slots live in packed arrays addressed by generational 32-bit handles (`(gen << 20) | slot_idx`), hashed on XZ with
## O(1) doubly-linked bucket updates and lazy dirty-transform flushing on query. Queries are deterministic: ascending
## squared 3D distance, ties broken by registration order (`stable_id`). No autoload, no `_process`, and zero
## per-frame allocation via `query_into()` or `query_nearest()`. Agents are tracked by `Object.get_instance_id()`
## (no strong ref), so freed `Node` or `RefCounted` agents release automatically; timeouts run on `advance(delta_sec)`.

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

var _objects: Array[SmartObject] = []
var _obj_alive := PackedByteArray()
var _obj_dirty := PackedByteArray()
var _obj_slots: Array[PackedInt32Array] = []
var _free_obj_ids := PackedInt32Array()
var _alive_obj_count: int = 0
var _dirty_objects := PackedInt32Array()
var _dirty_count: int = 0

var _slot_count: int = 0
var _alive_slot_count: int = 0
var _free_slot_ids := PackedInt32Array()
var _slot_alive := PackedByteArray()
var _slot_gen := PackedInt32Array()
var _slot_handle := PackedInt32Array()
var _slot_stable_id := PackedInt32Array()
var _slot_obj := PackedInt32Array()
var _slot_local := PackedInt32Array()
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
		if alive[oid] == 1 and objs[oid] != null and is_instance_valid(objs[oid]):
			objs[oid]._detach_index(index_id)


## Registers `obj` and all of its slots (adding one default identity slot if empty). Idempotent per index.
func register(obj: SmartObject) -> PackedInt32Array:
	if obj == null or not is_instance_valid(obj):
		push_error("AaaSmartObjectIndex: cannot register null or freed object.")
		return PackedInt32Array()
	var my_id := _self_id
	if obj._index_id == my_id and obj._index_obj_id >= 0 and obj._index_obj_id < _objects.size() and _obj_alive[obj._index_obj_id] == 1:
		return handles_for(obj)
	if obj._index_id != 0 and obj._index_id != my_id and is_instance_id_valid(obj._index_id):
		push_error("AaaSmartObjectIndex: object '%s' is already registered in another index." % obj.name)
		return PackedInt32Array()
	if obj.slot_count() == 0:
		obj.add_slot()
	var oid: int
	if not _free_obj_ids.is_empty():
		var last := _free_obj_ids.size() - 1
		oid = _free_obj_ids[last]
		_free_obj_ids.resize(last)
		_objects[oid] = obj
		_obj_alive[oid] = 1
		_obj_dirty[oid] = 0
		_obj_slots[oid] = PackedInt32Array()
	else:
		oid = _objects.size()
		_objects.append(obj)
		_obj_alive.append(1)
		_obj_dirty.append(0)
		_obj_slots.append(PackedInt32Array())
	_alive_obj_count += 1
	obj._attach_index(my_id, oid)
	var xf := obj.world_transform()
	var count := obj.slot_count()
	var handles := PackedInt32Array()
	var sids := PackedInt32Array()
	handles.resize(count)
	sids.resize(count)
	for local_idx in count:
		var s := _alloc_slot(oid, local_idx, obj, xf)
		sids[local_idx] = s
		handles[local_idx] = _slot_handle[s]
	_obj_slots[oid] = sids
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
	if oid < 0 or oid >= _objects.size() or _obj_alive[oid] == 0:
		return PackedInt32Array()
	var sids := _obj_slots[oid]
	var out := PackedInt32Array()
	out.resize(sids.size())
	for i in sids.size():
		out[i] = _slot_handle[sids[i]]
	return out


func object_count() -> int:
	return _alive_obj_count


func slot_count() -> int:
	return _alive_slot_count


func active_claim_count() -> int:
	return _active_claim_count


## Flushes dirty moved objects into their current spatial hash cells (called automatically by queries).
func sync_transforms() -> int:
	if _dirty_count == 0:
		return 0
	var flushed := 0
	var count := _dirty_count
	_dirty_count = 0
	var pending: Variant = null
	for k in count:
		var oid := _dirty_objects[k]
		if oid < 0 or oid >= _objects.size():
			continue
		_obj_dirty[oid] = 0
		if _obj_alive[oid] == 0:
			continue
		var obj := _objects[oid]
		if obj == null or not is_instance_valid(obj):
			if pending == null:
				pending = []
			_unregister_obj_id_no_emit(oid, true, pending as Array)
			continue
		var xf := obj.world_transform()
		var sids := _obj_slots[oid]
		for i in sids.size():
			var s := sids[i]
			var slot := obj.get_slot(_slot_local[s])
			if slot != null:
				_update_slot_position(s, (xf * slot.pose).origin)
		flushed += 1
	if pending != null and not (pending as Array).is_empty():
		_emit_pending_releases(pending as Array)
	return flushed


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


## Exclusively reserves `slot_handle` for `agent` (`timeout_sec < 0` uses default; `0` disables timeout).
func claim(slot_handle: int, agent: Object, timeout_sec: float = -1.0) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1 or agent == null or not is_instance_valid(agent) or not is_finite(timeout_sec):
		return false
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
		return false
	if _slot_state[s] != STATE_FREE:
		return false
	var eff := default_claim_timeout if timeout_sec < 0.0 else timeout_sec
	_slot_state[s] = STATE_CLAIMED
	_slot_claimer_id[s] = agent.get_instance_id()
	_slot_deadline[s] = (_now_sec + eff) if eff > 0.0 else 0.0
	_add_active_claim(s)
	slot_claimed.emit(slot_handle, _objects[_slot_obj[s]], _slot_local[s], agent)
	return true


func renew_claim(slot_handle: int, agent: Object, timeout_sec: float = -1.0) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1 or agent == null or not is_instance_valid(agent) or not is_finite(timeout_sec):
		return false
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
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
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
		return false
	if _slot_state[s] != STATE_CLAIMED or _slot_claimer_id[s] != agent.get_instance_id():
		return false
	_slot_state[s] = STATE_USED
	_slot_deadline[s] = (_now_sec + use_timeout_sec) if use_timeout_sec > 0.0 else 0.0
	slot_used.emit(slot_handle, _objects[_slot_obj[s]], _slot_local[s], agent)
	return true


## Releases a claimed or used slot (when `agent` is given, only the owning agent may release it).
func release(slot_handle: int, agent: Object = null) -> bool:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return false
	if _check_slot_stale(s) and _decode_handle(slot_handle) != s:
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
	return _objects[_slot_obj[s]] if s != -1 else null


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
	var obj := _objects[_slot_obj[s]]
	return obj.world_pose(_slot_local[s]) if obj != null and is_instance_valid(obj) else Transform3D.IDENTITY


func slot_world_enter_pose(slot_handle: int) -> Transform3D:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return Transform3D.IDENTITY
	var obj := _objects[_slot_obj[s]]
	return obj.world_enter_pose(_slot_local[s]) if obj != null and is_instance_valid(obj) else Transform3D.IDENTITY


func slot_world_exit_pose(slot_handle: int) -> Transform3D:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return Transform3D.IDENTITY
	var obj := _objects[_slot_obj[s]]
	return obj.world_exit_pose(_slot_local[s]) if obj != null and is_instance_valid(obj) else Transform3D.IDENTITY


func slot_tags(slot_handle: int) -> PackedStringArray:
	var s := _decode_handle(slot_handle)
	if s == -1:
		return PackedStringArray()
	var obj := _objects[_slot_obj[s]]
	return obj.effective_tags(_slot_local[s]) if obj != null and is_instance_valid(obj) else PackedStringArray()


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
		var obj := _objects[_slot_obj[s]]
		if obj == null or not is_instance_valid(obj):
			continue
		var xf := obj.world_transform()
		var slot := obj.get_slot(_slot_local[s])
		var pose := xf * slot.pose
		var enter_p := xf * slot.enter_pose
		var exit_p := xf * slot.exit_pose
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


func _query_core(
	origin: Vector3, radius: float, single_tag: String, multi_tags: PackedStringArray, max_results: int
) -> int:
	if not is_finite(radius) or radius < 0.0 or not origin.is_finite():
		return 0
	var limit := max_results if max_results > 0 else 0
	var passes := 0
	while passes < 8:
		passes += 1
		if _dirty_count > 0:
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
		var span_x_f: float = ceilf((qx + radius) * inv) - floorf((qx - radius) * inv) + 1.0
		var span_z_f: float = ceilf((qz + radius) * inv) - floorf((qz - radius) * inv) + 1.0
		var use_linear: bool = (
			span_x_f * span_z_f > float(_slot_count)
			or (absf(qx) + radius) * inv > 2.0e9
			or (absf(qz) + radius) * inv > 2.0e9
		)
		var states := _slot_state
		var masks := _slot_tag_mask
		var px := _slot_x
		var py := _slot_y
		var pz := _slot_z
		var sids := _slot_stable_id
		var handles := _slot_handle
		var claimers := _slot_claimer_id
		var deadlines := _slot_deadline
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
						if not is_instance_id_valid(claimers[s]):
							_record_stale(s, &"freed")
						elif deadlines[s] > 0.0 and now >= deadlines[s]:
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
			var min_cx := floori((qx - radius) * inv)
			var max_cx := floori((qx + radius) * inv)
			var min_cz := floori((qz - radius) * inv)
			var max_cz := floori((qz + radius) * inv)
			var head := _bucket_head
			var nxt := _slot_next
			var keys := _slot_cell_key
			var mask := _bucket_mask
			for cx in range(min_cx, max_cx + 1):
				var hx := cx * _PRIME_X
				var cx_hi := cx << 32
				for cz in range(min_cz, max_cz + 1):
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
										if not is_instance_id_valid(claimers[s]):
											_record_stale(s, &"freed")
										elif deadlines[s] > 0.0 and now >= deadlines[s]:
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
		if _stale_count == 0:
			return found
		# Release stale slots first without CoW aliasing, emit signals, then re-scan so listeners can safely claim/query.
		states = PackedByteArray()
		claimers = PackedInt64Array()
		deadlines = PackedFloat64Array()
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


func _alloc_slot(oid: int, local_idx: int, obj: SmartObject, xf: Transform3D) -> int:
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
	_slot_claimer_id[s] = 0
	_slot_deadline[s] = 0.0
	_slot_active_pos[s] = -1
	_slot_state[s] = STATE_FREE if obj.is_slot_enabled(local_idx) else STATE_DISABLED
	_apply_slot_tags(s, obj.effective_tags(local_idx))
	var pos := (xf * obj.get_slot(local_idx).pose).origin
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
	_slot_gen[s] = 1 if _slot_gen[s] >= _MAX_GEN else _slot_gen[s] + 1
	_slot_handle[s] = INVALID_HANDLE
	_slot_obj[s] = -1
	_slot_local[s] = -1
	_free_slot_ids.append(s)
	_alive_slot_count -= 1


func _unregister_obj_id(oid: int, from_predelete: bool) -> bool:
	var pending: Array = []
	var ok := _unregister_obj_id_no_emit(oid, from_predelete, pending)
	if not pending.is_empty():
		_emit_pending_releases(pending)
	return ok


func _unregister_obj_id_no_emit(oid: int, from_predelete: bool, pending: Array) -> bool:
	if oid < 0 or oid >= _objects.size() or _obj_alive[oid] == 0:
		return false
	var obj := _objects[oid]
	var sids := _obj_slots[oid]
	_objects[oid] = null
	_obj_alive[oid] = 0
	_obj_dirty[oid] = 0
	_obj_slots[oid] = PackedInt32Array()
	_free_obj_ids.append(oid)
	_alive_obj_count -= 1
	if not from_predelete and obj != null and is_instance_valid(obj):
		obj._detach_index(_self_id)
	for s in sids:
		_free_slot_no_emit(s, obj, pending)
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
	var obj: SmartObject = obj_override
	if obj == null and oid >= 0 and oid < _objects.size():
		obj = _objects[oid]
	var local_idx := _slot_local[s]
	var keep := reason != &"disabled" and reason != &"unregistered" and obj != null and is_instance_valid(obj) and obj.is_slot_enabled(local_idx)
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


func _apply_slot_tags(s: int, tags: PackedStringArray) -> void:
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
	_slot_tag_mask[s] = mask
	if overflow.is_empty():
		_slot_overflow_tags.erase(s)
	else:
		_slot_overflow_tags[s] = overflow


func _slot_has_all_overflow_tags(s: int, required: PackedStringArray) -> bool:
	var ov: Variant = _slot_overflow_tags.get(s)
	if ov is not PackedStringArray:
		return false
	var arr := ov as PackedStringArray
	for tag in required:
		if not arr.has(tag):
			return false
	return true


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


func _mark_object_dirty(oid: int) -> void:
	if oid < 0 or oid >= _objects.size() or _obj_alive[oid] == 0 or _obj_dirty[oid] == 1:
		return
	_obj_dirty[oid] = 1
	if _dirty_count >= _dirty_objects.size():
		_dirty_objects.resize(maxi(_dirty_objects.size() * 2, 64))
	_dirty_objects[_dirty_count] = oid
	_dirty_count += 1


func _on_object_predelete(oid: int) -> void:
	_unregister_obj_id(oid, true)


func _on_object_tags_changed(oid: int) -> void:
	if oid < 0 or oid >= _objects.size() or _obj_alive[oid] == 0 or not is_instance_valid(_objects[oid]):
		return
	for s in _obj_slots[oid]:
		_apply_slot_tags(s, _objects[oid].effective_tags(_slot_local[s]))


func _on_object_enabled_changed(oid: int) -> void:
	if oid < 0 or oid >= _objects.size() or _obj_alive[oid] == 0 or not is_instance_valid(_objects[oid]):
		return
	var obj := _objects[oid]
	var pending: Array = []
	for s in _obj_slots[oid]:
		if not obj.is_slot_enabled(_slot_local[s]):
			if _slot_state[s] == STATE_CLAIMED or _slot_state[s] == STATE_USED:
				_release_slot_no_emit(s, &"disabled", pending, obj)
			_slot_state[s] = STATE_DISABLED
		elif _slot_state[s] == STATE_DISABLED:
			_slot_state[s] = STATE_FREE
	if not pending.is_empty():
		_emit_pending_releases(pending)


func _on_object_slot_added(oid: int, local_idx: int) -> void:
	if oid < 0 or oid >= _objects.size() or _obj_alive[oid] == 0 or not is_instance_valid(_objects[oid]):
		return
	var s := _alloc_slot(oid, local_idx, _objects[oid], _objects[oid].world_transform())
	var sids := _obj_slots[oid]
	sids.append(s)
	_obj_slots[oid] = sids
	_maybe_grow_buckets()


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
