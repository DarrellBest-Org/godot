class_name AaaReplicator
extends RefCounted
## Budgeted, delta-compressed, priority-accumulating state replicator for `addons/aaa_net` (G19).
##
## Free when unused: `RefCounted` with no autoload and no `_process()` loop — zero work until
## `step_server()` / `tick_server_once()` or `step_client()` is called. Server object state,
## per-client acknowledged baselines, candidate buffers, the per-client sent-packet ring, and the
## client's atomic packet-validation scratch buffers live in pre-allocated packed arrays so
## steady-state ticks perform no heap growth.
##
## Wire packet layout (little-endian bit-packed via `AaaBitStream`, unreliable transport):
##   Header (104 bits = 13 bytes):
##     [8b flags|type][16b seq][16b ack][32b ack_bits][32b server_tick]
##   Snapshot body (repeated while `bits_remaining >= 18`; trailing byte padding is at most 7 bits):
##     OP_UPDATE  (00): [16b net_id][F-bit dirty_mask][dirty quantised fields...]
##     OP_SPAWN   (01): [16b net_id][8b type_id][all F quantised fields...]
##     OP_DESPAWN (10): [16b net_id]  (left client relevance; may re-enter later)
##     OP_DESTROY (11): [16b net_id]  (permanently destroyed; resent until acknowledged)
##
## Sequence numbers are 16-bit on the wire and unwrapped to monotonic 64-bit integers internally so
## static objects and unchanged fields never break across 32,768-packet half-window wraps.
## Authoritative client snapshots carry `server_tick` and are kept separate from interpolated
## display values (`get_field_authoritative` vs `get_field_interpolated`, plus `snapshot_applied`),
## giving future client-side prediction and rollback a clean boundary without modifying replication.

const BitStream := preload("res://addons/aaa_net/bit_stream.gd")
const NetSim := preload("res://addons/aaa_net/net_sim.gd")

const PKT_SNAPSHOT := 1
const PKT_ACK := 2
const FLAG_HAS_ACK := 0x80
const HEADER_BITS := 104

const OP_UPDATE := 0
const OP_SPAWN := 1
const OP_DESPAWN := 2
const OP_DESTROY := 3
const MIN_ENTRY_BITS := 18  # 2b op + 16b net_id

const MAX_TYPES := 256  # 8-bit type_id on the wire
const MAX_FIELDS := 56  # fits in non-negative signed 64-bit mask and AaaBitStream 56-bit I/O

const CSTATE_ABSENT := 0
const CSTATE_ACTIVE := 1
const CSTATE_LEAVE_PENDING := 2
const CSTATE_DESTROY_PENDING := 3

const SENT_RING_PKTS := 64  # power of 2; covers > 3 s at 20 Hz
const SENT_RING_ENTRIES := 2048  # power of 2; circular entry history per client (64 pkts * 32 entries)
const INTERP_RING := 8  # timestamped snapshots retained per replicated client object
const TOMBSTONE_PRUNE_WINDOW := 128  # > 4x the 32-packet client reorder/ACK window

const DESTROY_PRIORITY := 10000.0
const DESPAWN_PRIORITY := 5000.0
const SEQ_MOD := 65536
const SEQ_HALF := 32768

signal object_entered(net_id: int, type_id: int)
signal object_left(net_id: int, type_id: int)
signal object_destroyed(net_id: int, type_id: int)
signal snapshot_applied(server_tick: int)

## Shared configuration (units noted per field).
var tick_rate_hz := 20.0
var bytes_per_tick_budget := 320  # 320 B * 20 Hz = 51.2 kbit/s (< 64 kbit/s)
var relevance_radius_m := 250.0  # <= 0 disables distance culling
var leave_radius_m := 0.0  # <= 0 uses relevance_radius_m + 5.0 m hysteresis
var priority_half_distance_m := 25.0  # distance at which priority weight halves
var spawn_priority_mult := 2.0
var resend_timeout_ticks := 6  # fallback resend interval in server ticks (300 ms at 20 Hz)
var fast_nack_gap := 3  # newer acks past reorder window before immediate resend
var relevance_callback := Callable()  # optional: func(peer_id: int, net_id: int) -> bool
var server_peer_id := 1
var history_ticks := 120

## Client jitter-buffer tuning (seconds / ticks).
var base_buffer_ticks := 1.5
var jitter_multiplier := 2.5
var min_buffer_sec := 0.05
var max_buffer_sec := 0.5
var ack_heartbeat_sec := 0.2

## Diagnostics and clock (read-only from callers).
var is_server := false
var last_server_tick := 0
var render_time_sec := 0.0
var buffer_delay_sec := 0.075
var jitter_sec := 0.0
var duplicates_ignored := 0
var malformed_packets := 0
var oversized_entries := 0
var ignored_sender_packets := 0

# Transport binding (either in-memory AaaNetSim or Godot MultiplayerPeer).
var _sim: NetSim = null
var _local_peer_id := 1
var _mp_peer: MultiplayerPeer = null
var _mp_channel := 0

# Schemas (declared once before spawning or adding clients).
var _schemas: Array[Dictionary] = []
var _stride := 1
var _max_fields := 1

# Reusable bit streams (zero allocation per packet).
var _wstream := BitStream.new(1500)
var _rstream := BitStream.new(1500)

# Server SoA object table.
var _slot_cap := 0
var _slot_count := 0
var _dead_slot_count := 0
var _next_net_id := 1
var _id_to_slot: Dictionary = {}
var _tombstone_ids: Dictionary = {}  # net_id -> true while any client still needs OP_DESTROY
var _obj_id := PackedInt32Array()
var _obj_type := PackedInt32Array()
var _obj_alive := PackedByteArray()
var _obj_pos := PackedVector3Array()
var _obj_base_prio := PackedFloat32Array()
var _obj_version := PackedInt32Array()
var _obj_pending_destroys := PackedInt32Array()
var _obj_values := PackedInt64Array()

# Reusable candidate scratch buffers for server tick selection (zero allocation).
var _cand_slots := PackedInt32Array()
var _cand_op := PackedByteArray()
var _cand_prio := PackedFloat32Array()

# Server clients and clock.
var _clients: Dictionary = {}  # peer_id -> _ClientState
var _client_ids := PackedInt32Array()
var _server_tick := 0
var _tick_accum := 0.0
var _reported_oversized := false

# Server bandwidth accounting (bits, exact to the bit).
var _stat_ticks := 0
var _stat_total_bits := 0
var _stat_pkt_hdr_bits := 0
var _stat_entry_hdr_bits := 0
var _stat_pad_bits := 0
var _stat_client_bits: Dictionary = {}  # peer_id -> total bits
var _stat_client_peak_kbps: Dictionary = {}  # peer_id -> highest tick-normalized payload rate
var _stat_peak_client_kbps := 0.0
var _stat_peak_mean_tick_kbps := 0.0
var _stat_type_bits := PackedInt64Array()
var _stat_type_entries := PackedInt64Array()
var _stat_field_bits: Array[PackedInt64Array] = []
var _stat_series_tick := PackedInt32Array()
var _stat_series_total_kbps := PackedFloat32Array()
var _stat_series_type_kbps: Array[PackedFloat32Array] = []
var _stat_series_head := 0
var _stat_series_count := 0
var _stat_tick_bits := 0
var _stat_tick_type_bits := PackedInt64Array()

# Client-side replicated objects (flat SoA packed arrays: zero Godot Objects per entity),
# atomic-parse scratch buffers, and ack / jitter state.
var _cobj_cap := 0
var _cobj_count := 0
var _cobj_free := PackedInt32Array()
var _cobj_id_to_slot: Dictionary = {}  # net_id -> dense slot
var _cobj_id := PackedInt32Array()
var _cobj_type := PackedInt32Array()
var _cobj_last_seq := PackedInt64Array()
var _cobj_sample_count := PackedByteArray()
var _cobj_auth_values := PackedInt64Array()  # cap * _stride
var _cobj_sample_times := PackedFloat64Array()  # cap * INTERP_RING
var _cobj_sample_values := PackedInt64Array()  # cap * INTERP_RING * _stride
var _known_type: Dictionary = {}  # recently despawned/destroyed net_id -> type_id (pruned)
var _despawned_seq: Dictionary = {}  # net_id -> latest monotonic 64-bit despawn seq
var _destroyed_seq: Dictionary = {}  # net_id -> latest monotonic 64-bit destroy seq
var _rx_op := PackedByteArray()
var _rx_id := PackedInt32Array()
var _rx_type := PackedInt32Array()
var _rx_mask := PackedInt64Array()
var _rx_val_off := PackedInt32Array()
var _rx_vals := PackedInt64Array()
var _client_next_seq := 0
var _has_remote_seq := false
var _remote_seq := 0  # monotonic 64-bit unwrapped sequence number
var _remote_ack_bits := 0
var _last_prune_seq := 0
var _ack_dirty := false
var _local_time := 0.0
var _last_ack_sent_time := -1.0
var _clock_synced := false
var _est_offset := 0.0


func _init(as_server: bool = false) -> void:
	is_server = as_server
	if not is_server:
		_ensure_rx_entry_cap(64)
		_rx_vals.resize(512)


static func seq_diff(a: int, b: int) -> int:
	var d := (a - b) & 0xFFFF
	return d - SEQ_MOD if d >= SEQ_HALF else d


static func seq_newer(a: int, b: int) -> bool:
	return seq_diff(a, b) > 0


# --- Schema & transport setup ---------------------------------------------------------------------------------------


## Registers an object schema once. Must be called in the same order on server and clients before
## `reserve()`, `add_client()`, or `spawn_object()`. Returns the assigned `type_id` or `-1` if invalid.
func register_type(type_name: StringName, fields: Array[Dictionary]) -> int:
	if _slot_count > 0 or _cobj_count > 0 or not _clients.is_empty():
		push_error("AaaReplicator.register_type: register all types before spawning objects or adding clients")
		return -1
	if _schemas.size() >= MAX_TYPES:
		push_error("AaaReplicator.register_type: max %d types exceeded" % MAX_TYPES)
		return -1
	if fields.is_empty() or fields.size() > MAX_FIELDS:
		push_error("AaaReplicator.register_type: field count %d outside 1..%d" % [fields.size(), MAX_FIELDS])
		return -1
	var type_id := _schemas.size()
	var copied: Array[Dictionary] = []
	var slot_off := 0
	var all_bits := 0
	var pos_idx := -1
	for i in range(fields.size()):
		var f: Dictionary = fields[i].duplicate()
		f["slot_offset"] = slot_off
		slot_off += int(f["slots"])
		all_bits += int(f["bits"])
		if pos_idx < 0 and int(f["kind"]) == BitStream.KIND_POS3:
			pos_idx = i
		copied.append(f)
	_schemas.append({
		"id": type_id,
		"name": type_name,
		"fields": copied,
		"field_count": copied.size(),
		"total_slots": maxi(1, slot_off),
		"all_field_bits": all_bits,
		"pos_field_idx": pos_idx,
	})
	_stride = maxi(_stride, maxi(1, slot_off))
	_max_fields = maxi(_max_fields, maxi(1, copied.size()))
	_stat_type_bits.append(0)
	_stat_type_entries.append(0)
	_stat_tick_type_bits.append(0)
	var fb := PackedInt64Array()
	fb.resize(copied.size())
	_stat_field_bits.append(fb)
	var series := PackedFloat32Array()
	series.resize(maxi(1, history_ticks))
	_stat_series_type_kbps.append(series)
	return type_id


## Minimum `bytes_per_tick_budget` required so an `OP_SPAWN` of `type_id` fits in one packet.
func min_budget_bytes_for_type(type_id: int) -> int:
	if type_id < 0 or type_id >= _schemas.size():
		return 0
	return ceili(float(HEADER_BITS + 26 + int(_schemas[type_id]["all_field_bits"])) / 8.0)


## Pre-allocates storage for `max_objects` so runtime ticks perform zero allocations.
func reserve(max_objects: int) -> void:
	if is_server:
		_ensure_slot_capacity(maxi(16, max_objects))
		_ensure_series_capacity()
	else:
		_ensure_cobj_capacity(maxi(16, max_objects))


## Detaches any bound transport and disconnects previous `MultiplayerPeer` signals.
func unbind() -> void:
	if _mp_peer != null:
		if _mp_peer.peer_connected.is_connected(_on_mp_peer_connected):
			_mp_peer.peer_connected.disconnect(_on_mp_peer_connected)
		if _mp_peer.peer_disconnected.is_connected(_on_mp_peer_disconnected):
			_mp_peer.peer_disconnected.disconnect(_on_mp_peer_disconnected)
	_mp_peer = null
	_mp_channel = 0
	_sim = null


## Binds this replicator to an in-memory `AaaNetSim` endpoint.
func bind_sim(sim: NetSim, peer_id: int) -> void:
	unbind()
	_sim = sim
	_local_peer_id = peer_id
	sim.add_peer(peer_id)


## Binds this replicator to a Godot `MultiplayerPeer` on `channel`. Only packets arriving on
## `channel` are consumed; packets on other channels are left untouched for the application.
func bind_multiplayer_peer(peer: MultiplayerPeer, channel: int = 0) -> void:
	unbind()
	_mp_peer = peer
	_mp_channel = channel
	_local_peer_id = peer.get_unique_id()
	if is_server:
		if not peer.peer_connected.is_connected(_on_mp_peer_connected):
			peer.peer_connected.connect(_on_mp_peer_connected)
		if not peer.peer_disconnected.is_connected(_on_mp_peer_disconnected):
			peer.peer_disconnected.connect(_on_mp_peer_disconnected)


## Feeds a packet externally (for callers multiplexing channels on a shared `MultiplayerPeer`).
func receive_packet(sender_id: int, data: PackedByteArray) -> void:
	if is_server:
		_handle_server_packet(sender_id, data)
	else:
		if sender_id != server_peer_id:
			ignored_sender_packets += 1
			return
		_handle_client_packet(data)


func _on_mp_peer_connected(peer_id: int) -> void:
	add_client(peer_id)


func _on_mp_peer_disconnected(peer_id: int) -> void:
	remove_client(peer_id)


# --- Server object and client management ----------------------------------------------------------------------------


func add_client(peer_id: int, view_pos: Vector3 = Vector3.ZERO) -> void:
	if _clients.has(peer_id):
		return
	var cap := maxi(_slot_cap, 16)
	if _slot_cap == 0:
		_ensure_slot_capacity(cap)
	var c := _ClientState.new(peer_id, view_pos, _slot_cap, _stride, _max_fields)
	_clients[peer_id] = c
	_stat_client_bits[peer_id] = 0
	_stat_client_peak_kbps[peer_id] = 0.0
	_rebuild_client_id_list()


func remove_client(peer_id: int) -> void:
	if not _clients.has(peer_id):
		return
	var c: _ClientState = _clients[peer_id]
	for s in range(_slot_count):
		if c.obj_state[s] == CSTATE_DESTROY_PENDING:
			_obj_pending_destroys[s] = maxi(0, _obj_pending_destroys[s] - 1)
			if _obj_pending_destroys[s] == 0:
				_tombstone_ids.erase(_obj_id[s])
	_clients.erase(peer_id)
	_rebuild_client_id_list()


func client_count() -> int:
	return _clients.size()


func set_client_view(peer_id: int, view_pos: Vector3) -> void:
	if _clients.has(peer_id):
		(_clients[peer_id] as _ClientState).view_pos = view_pos


func spawn_object(type_id: int, initial_pos: Vector3 = Vector3.ZERO, base_priority: float = 1.0) -> int:
	if type_id < 0 or type_id >= _schemas.size():
		push_error("AaaReplicator.spawn_object: unknown type_id %d" % type_id)
		return 0
	if _id_to_slot.size() + _tombstone_ids.size() >= 65535:
		push_error("AaaReplicator.spawn_object: all 65,535 net_ids are currently live or pending destroy")
		return 0
	var net_id := _alloc_net_id()
	var s := _alloc_slot()
	_obj_id[s] = net_id
	_obj_type[s] = type_id
	_obj_alive[s] = 1
	_obj_pos[s] = initial_pos
	_obj_base_prio[s] = maxf(0.01, base_priority)
	_obj_version[s] = 1
	_obj_pending_destroys[s] = 0
	_id_to_slot[net_id] = s
	# Initialise quantised defaults for every field in the schema.
	var schema: Dictionary = _schemas[type_id]
	var fields: Array = schema["fields"]
	var vbase := s * _stride
	for f_idx in range(fields.size()):
		var f: Dictionary = fields[f_idx]
		var off := vbase + int(f["slot_offset"])
		match int(f["kind"]):
			BitStream.KIND_POS3:
				var p := initial_pos if f_idx == int(schema["pos_field_idx"]) else Vector3.ZERO
				var q := BitStream.quantize_pos3(p, f["bounds_min"] as Vector3, f["bounds_max"] as Vector3, float(f["step_m"]))
				_obj_values[off] = q.x
				_obj_values[off + 1] = q.y
				_obj_values[off + 2] = q.z
			BitStream.KIND_QUAT:
				_obj_values[off] = BitStream.quantize_quat(Quaternion.IDENTITY, int(f["comp_bits"]))
			_:
				_obj_values[off] = 0
	for i in range(_client_ids.size()):
		var c: _ClientState = _clients[_client_ids[i]]
		c.obj_state[s] = CSTATE_ABSENT
		c.obj_spawn_acked[s] = 0
		c.obj_acked_ver[s] = -1
		c.obj_last_sent_seq[s] = -1
		c.obj_last_sent_ver[s] = -1
		c.obj_min_valid_seq[s] = c.next_seq
		c.obj_priority[s] = 0.0
	return net_id


func _alloc_net_id() -> int:
	while _id_to_slot.has(_next_net_id) or _tombstone_ids.has(_next_net_id):
		_next_net_id = 1 if _next_net_id >= 65535 else _next_net_id + 1
	var net_id := _next_net_id
	_next_net_id = 1 if _next_net_id >= 65535 else _next_net_id + 1
	return net_id


func destroy_object(net_id: int) -> void:
	var s: int = _id_to_slot.get(net_id, -1)
	if s < 0 or _obj_alive[s] == 0:
		return
	_obj_alive[s] = 0
	_dead_slot_count += 1
	_id_to_slot.erase(net_id)
	for i in range(_client_ids.size()):
		var c: _ClientState = _clients[_client_ids[i]]
		var st := c.obj_state[s]
		if st == CSTATE_ACTIVE or st == CSTATE_LEAVE_PENDING:
			if c.obj_spawn_acked[s] == 0 and c.obj_last_sent_seq[s] < 0:
				c.obj_state[s] = CSTATE_ABSENT
				c.obj_priority[s] = 0.0
			else:
				c.obj_state[s] = CSTATE_DESTROY_PENDING
				c.obj_min_valid_seq[s] = c.next_seq
				c.obj_last_sent_seq[s] = -1
				c.obj_last_sent_tick[s] = -1000000
				_obj_pending_destroys[s] += 1
	if _obj_pending_destroys[s] > 0:
		_tombstone_ids[net_id] = true


func set_field(net_id: int, field_idx: int, value: Variant) -> void:
	var s: int = _id_to_slot.get(net_id, -1)
	if s < 0 or _obj_alive[s] == 0:
		return
	var schema: Dictionary = _schemas[_obj_type[s]]
	var f: Dictionary = (schema["fields"] as Array)[field_idx]
	var off := s * _stride + int(f["slot_offset"])
	var changed := false
	match int(f["kind"]):
		BitStream.KIND_POS3:
			var v: Vector3 = value
			if field_idx == int(schema["pos_field_idx"]):
				_obj_pos[s] = v
			var bmin: Vector3 = f["bounds_min"]
			var inv := float(f["inv_step"])
			var mq: Vector3i = f["max_q"]
			var qx := clampi(roundi((v.x - bmin.x) * inv), 0, mq.x)
			var qy := clampi(roundi((v.y - bmin.y) * inv), 0, mq.y)
			var qz := clampi(roundi((v.z - bmin.z) * inv), 0, mq.z)
			if _obj_values[off] != qx or _obj_values[off + 1] != qy or _obj_values[off + 2] != qz:
				_obj_values[off] = qx
				_obj_values[off + 1] = qy
				_obj_values[off + 2] = qz
				changed = true
		BitStream.KIND_QUAT:
			var q_pack := BitStream.quantize_quat(value as Quaternion, int(f["comp_bits"]))
			if _obj_values[off] != q_pack:
				_obj_values[off] = q_pack
				changed = true
		BitStream.KIND_INT:
			var qi := BitStream.quantize_int(int(value), int(f["min_val"]), int(f["max_val"]))
			if _obj_values[off] != qi:
				_obj_values[off] = qi
				changed = true
		BitStream.KIND_BOOL:
			var qb := 1 if bool(value) else 0
			if _obj_values[off] != qb:
				_obj_values[off] = qb
				changed = true
	if changed:
		_obj_version[s] += 1


func set_object_position(net_id: int, pos: Vector3) -> void:
	var s: int = _id_to_slot.get(net_id, -1)
	if s < 0 or _obj_alive[s] == 0:
		return
	var p_idx := int(_schemas[_obj_type[s]]["pos_field_idx"])
	if p_idx >= 0:
		set_field(net_id, p_idx, pos)
	else:
		_obj_pos[s] = pos


func set_object_priority(net_id: int, base_priority: float) -> void:
	var s: int = _id_to_slot.get(net_id, -1)
	if s >= 0:
		_obj_base_prio[s] = maxf(0.01, base_priority)


## Returns the quantised server-side value of `field_idx` (useful for exact convergence checks).
func get_server_field_quantised(net_id: int, field_idx: int) -> Variant:
	var s: int = _id_to_slot.get(net_id, -1)
	if s < 0:
		return null
	var f: Dictionary = (_schemas[_obj_type[s]]["fields"] as Array)[field_idx]
	return _decode_field(f, _obj_values, s * _stride + int(f["slot_offset"]))


# --- Server tick, relevance, priority accumulator, delta packing ----------------------------------------------------


func step_server(dt_sec: float) -> int:
	_poll_server_packets()
	var tick_dt := 1.0 / maxf(tick_rate_hz, 1.0)
	_tick_accum += dt_sec
	var ticks := 0
	while _tick_accum >= tick_dt - 1e-9:
		_tick_accum -= tick_dt
		tick_server_once()
		ticks += 1
	return ticks


## Advances the server by one replication tick (processes ACKs, packs and sends one packet per client).
func tick_server_once() -> void:
	_poll_server_packets()
	_server_tick += 1
	_ensure_series_capacity()
	_stat_tick_bits = 0
	for t in range(_schemas.size()):
		_stat_tick_type_bits[t] = 0
	for i in range(_client_ids.size()):
		_build_and_send_client_packet(_clients[_client_ids[i]] as _ClientState)
	_record_tick_series()


func _build_and_send_client_packet(c: _ClientState) -> void:
	var slot_count := _slot_count
	if slot_count == 0:
		return
	var use_dist := relevance_radius_m > 0.0
	var enter_r2 := relevance_radius_m * relevance_radius_m
	var leave_r := leave_radius_m if leave_radius_m > 0.0 else (relevance_radius_m + 5.0)
	var leave_r2 := leave_r * leave_r
	var inv_half_d := 1.0 / maxf(priority_half_distance_m, 1e-3)
	var has_cb := relevance_callback.is_valid()
	var view_pos := c.view_pos
	var peer_id := c.peer_id
	var max_payload_bits := maxi(0, bytes_per_tick_budget * 8 - HEADER_BITS)

	var alive := _obj_alive
	var obj_pos := _obj_pos
	var obj_ver := _obj_version
	var obj_ids := _obj_id
	var obj_types := _obj_type
	var obj_base := _obj_base_prio
	var c_state := c.obj_state
	var c_spawn := c.obj_spawn_acked
	var c_acked_ver := c.obj_acked_ver
	var c_sent_ver := c.obj_last_sent_ver
	var c_prio := c.obj_priority
	var cand_count := 0

	for s in range(slot_count):
		var st := c_state[s]
		if alive[s] == 0:
			if st == CSTATE_DESTROY_PENDING and _should_send_unacked(c, s):
				_cand_slots[cand_count] = s
				_cand_op[cand_count] = OP_DESTROY
				_cand_prio[cand_count] = DESTROY_PRIORITY
				cand_count += 1
			continue

		var d2 := obj_pos[s].distance_squared_to(view_pos)
		var rel := true
		if use_dist:
			rel = (d2 <= leave_r2) if st == CSTATE_ACTIVE else (d2 <= enter_r2)
		if rel and has_cb:
			rel = bool(relevance_callback.call(peer_id, obj_ids[s]))

		if not rel:
			if st == CSTATE_ACTIVE:
				if c_spawn[s] == 0 and c.obj_last_sent_seq[s] < 0:
					c_state[s] = CSTATE_ABSENT
					c_prio[s] = 0.0
					st = CSTATE_ABSENT
				else:
					c_state[s] = CSTATE_LEAVE_PENDING
					c.obj_min_valid_seq[s] = c.next_seq
					c.obj_last_sent_seq[s] = -1
					c.obj_last_sent_tick[s] = -1000000
					st = CSTATE_LEAVE_PENDING
			if st == CSTATE_LEAVE_PENDING and _should_send_unacked(c, s):
				_cand_slots[cand_count] = s
				_cand_op[cand_count] = OP_DESPAWN
				_cand_prio[cand_count] = DESPAWN_PRIORITY
				cand_count += 1
			continue

		if st == CSTATE_ABSENT:
			_reset_client_slot_for_spawn(c, s)
		elif st == CSTATE_LEAVE_PENDING:
			if c.obj_last_sent_seq[s] < 0:
				c_state[s] = CSTATE_ACTIVE
			else:
				_reset_client_slot_for_spawn(c, s)

		var v := obj_ver[s]
		if c_spawn[s] == 1 and c_acked_ver[s] == v:
			continue  # Static / already acknowledged at current version.
		if c_sent_ver[s] == v and not _should_send_unacked(c, s):
			continue  # In flight within normal RTT.

		var weight := obj_base[s] / (1.0 + sqrt(d2) * inv_half_d)
		var op := OP_UPDATE
		if c_spawn[s] == 0:
			op = OP_SPAWN
			weight *= spawn_priority_mult

		var p := c_prio[s] + weight
		c_prio[s] = p
		_cand_slots[cand_count] = s
		_cand_op[cand_count] = op
		_cand_prio[cand_count] = p
		cand_count += 1

	if cand_count == 0:
		return

	_wstream.reset_write(bytes_per_tick_budget)
	var pkt_seq := c.next_seq
	var hdr_flags := PKT_SNAPSHOT | (FLAG_HAS_ACK if c.has_remote_seq else 0)
	_wstream.write_bits(hdr_flags, 8)
	_wstream.write_bits(pkt_seq & 0xFFFF, 16)
	_wstream.write_bits((c.remote_seq & 0xFFFF) if c.has_remote_seq else 0, 16)
	_wstream.write_bits(c.remote_ack_bits, 32)
	_wstream.write_bits(_server_tick & 0xFFFFFFFF, 32)

	var ring_pkt := pkt_seq & (SENT_RING_PKTS - 1)
	var start_entry := c.ring_head
	var entry_count := 0
	var picked := 0
	var skips := 0

	while picked < cand_count and _wstream.bits_remaining() >= MIN_ENTRY_BITS:
		# Deterministic partial selection: highest priority, tie-break by smaller net_id.
		var best := picked
		var best_p := _cand_prio[picked]
		var best_id := obj_ids[_cand_slots[picked]]
		for j in range(picked + 1, cand_count):
			var pj := _cand_prio[j]
			if pj > best_p or (pj == best_p and obj_ids[_cand_slots[j]] < best_id):
				best = j
				best_p = pj
				best_id = obj_ids[_cand_slots[j]]
		if best != picked:
			var ts := _cand_slots[picked]
			_cand_slots[picked] = _cand_slots[best]
			_cand_slots[best] = ts
			var to := _cand_op[picked]
			_cand_op[picked] = _cand_op[best]
			_cand_op[best] = to
			var tp := _cand_prio[picked]
			_cand_prio[picked] = _cand_prio[best]
			_cand_prio[best] = tp

		var s := _cand_slots[picked]
		var op := _cand_op[picked]
		picked += 1

		var tid := obj_types[s]
		var schema: Dictionary = _schemas[tid]
		var mask := 0
		if op == OP_SPAWN:
			mask = (1 << int(schema["field_count"])) - 1
		elif op == OP_UPDATE:
			mask = _compute_dirty_mask(c, s, tid)
			if mask == 0:
				c_acked_ver[s] = obj_ver[s]
				c_prio[s] = 0.0
				continue
		var need_bits := _entry_bit_cost(schema, op, mask)
		if need_bits > max_payload_bits:
			oversized_entries += 1
			if not _reported_oversized:
				_reported_oversized = true
				push_error(
					"AaaReplicator: entry for type '%s' needs %d bits, exceeding packet payload budget %d bits"
					% [String(schema["name"]), need_bits, max_payload_bits]
				)
			continue
		if need_bits > _wstream.bits_remaining():
			skips += 1
			if skips >= 8:
				break
			continue

		var bits_before := _wstream.bits_used()
		_write_entry(s, tid, schema, op, mask)
		var written_bits := _wstream.bits_used() - bits_before
		_stat_type_bits[tid] += written_bits
		_stat_type_entries[tid] += 1
		_stat_tick_type_bits[tid] += written_bits

		# Record entry in client's zero-allocation circular history ring.
		var ridx := c.ring_head & (SENT_RING_ENTRIES - 1)
		c.ring_head += 1
		c.ring_slot[ridx] = s
		c.ring_obj_id[ridx] = obj_ids[s]
		c.ring_op[ridx] = op
		c.ring_mask[ridx] = mask
		if op == OP_SPAWN or op == OP_UPDATE:
			var src_base := s * _stride
			var dst_base := ridx * _stride
			for k in range(_stride):
				c.ring_values[dst_base + k] = _obj_values[src_base + k]

		c_prio[s] = 0.0
		c.obj_last_sent_seq[s] = pkt_seq
		c.obj_last_sent_tick[s] = _server_tick
		c_sent_ver[s] = obj_ver[s]
		entry_count += 1

	if entry_count == 0:
		return

	c.next_seq = pkt_seq + 1
	c.pkt_seq[ring_pkt] = pkt_seq
	c.pkt_acked[ring_pkt] = 0
	c.pkt_entry_start[ring_pkt] = start_entry
	c.pkt_entry_count[ring_pkt] = entry_count

	var wire_bytes := _wstream.bytes_used()
	var wire_bits := wire_bytes * 8
	var pad_bits := wire_bits - _wstream.bits_used()
	_stat_pkt_hdr_bits += HEADER_BITS
	_stat_pad_bits += pad_bits
	_stat_total_bits += wire_bits
	_stat_tick_bits += wire_bits
	_stat_client_bits[peer_id] = int(_stat_client_bits.get(peer_id, 0)) + wire_bits
	# Exactly one snapshot max per peer per replication tick. Keep true per-peer
	# peaks across the full measurement, independently of the graph ring.
	var rate_kbps := float(wire_bits) * tick_rate_hz / 1000.0
	_stat_client_peak_kbps[peer_id] = maxf(float(_stat_client_peak_kbps.get(peer_id, 0.0)), rate_kbps)
	_stat_peak_client_kbps = maxf(_stat_peak_client_kbps, rate_kbps)
	_send_packet(peer_id, _wstream.to_bytes())


func _write_entry(slot: int, type_id: int, schema: Dictionary, op: int, mask: int) -> void:
	_wstream.write_bits(op, 2)
	_wstream.write_bits(_obj_id[slot], 16)
	if op == OP_DESPAWN or op == OP_DESTROY:
		_stat_entry_hdr_bits += 18
		return
	var fields: Array = schema["fields"]
	var fcount := fields.size()
	if op == OP_SPAWN:
		_wstream.write_bits(type_id, 8)
		_stat_entry_hdr_bits += 26
	else:
		_wstream.write_bits(mask, fcount)
		_stat_entry_hdr_bits += 18 + fcount
	var vbase := slot * _stride
	var fb := _stat_field_bits[type_id]
	for i in range(fcount):
		if op == OP_UPDATE and (mask & (1 << i)) == 0:
			continue
		var f: Dictionary = fields[i]
		var off := vbase + int(f["slot_offset"])
		var b := int(f["bits"])
		match int(f["kind"]):
			BitStream.KIND_POS3:
				var bxyz: Vector3i = f["bits_xyz"]
				_wstream.write_bits(_obj_values[off], bxyz.x)
				_wstream.write_bits(_obj_values[off + 1], bxyz.y)
				_wstream.write_bits(_obj_values[off + 2], bxyz.z)
			_:
				_wstream.write_bits(_obj_values[off], b)
		fb[i] += b


func _entry_bit_cost(schema: Dictionary, op: int, mask: int) -> int:
	if op == OP_DESPAWN or op == OP_DESTROY:
		return 18
	if op == OP_SPAWN:
		return 26 + int(schema["all_field_bits"])
	var fields: Array = schema["fields"]
	var bits := 18 + fields.size()
	for i in range(fields.size()):
		if (mask & (1 << i)) != 0:
			bits += int((fields[i] as Dictionary)["bits"])
	return bits


func _compute_dirty_mask(c: _ClientState, slot: int, type_id: int) -> int:
	var fields: Array = _schemas[type_id]["fields"]
	var base := slot * _stride
	var mask := 0
	for i in range(fields.size()):
		var f: Dictionary = fields[i]
		var off := base + int(f["slot_offset"])
		var nslots := int(f["slots"])
		var diff := false
		for k in range(nslots):
			if _obj_values[off + k] != c.obj_acked_values[off + k]:
				diff = true
				break
		if diff:
			mask |= 1 << i
	return mask


func _should_send_unacked(c: _ClientState, slot: int) -> bool:
	var last_seq := c.obj_last_sent_seq[slot]
	if last_seq < 0:
		return true
	if (_server_tick - c.obj_last_sent_tick[slot]) >= resend_timeout_ticks:
		return true
	if c.has_acked_seq and (c.last_acked_seq - last_seq) >= fast_nack_gap:
		return true
	return false


func _reset_client_slot_for_spawn(c: _ClientState, slot: int) -> void:
	c.obj_state[slot] = CSTATE_ACTIVE
	c.obj_spawn_acked[slot] = 0
	c.obj_acked_ver[slot] = -1
	c.obj_last_sent_ver[slot] = -1
	c.obj_last_sent_seq[slot] = -1
	c.obj_last_sent_tick[slot] = -1000000
	c.obj_min_valid_seq[slot] = c.next_seq
	c.obj_priority[slot] = 0.0
	var fbase := slot * _max_fields
	for f in range(_max_fields):
		c.obj_field_ack_seq[fbase + f] = -1


func _process_client_ack(c: _ClientState, ack16: int, ack_bits: int) -> void:
	if c.next_seq <= 0:
		return
	var last_sent := c.next_seq - 1
	var d := seq_diff(ack16, last_sent & 0xFFFF)
	if d > 0:
		return  # Future or stale > 32,768 packets behind.
	var full_ack := last_sent + d
	if full_ack < 0:
		return
	if not c.has_acked_seq or full_ack > c.last_acked_seq:
		c.last_acked_seq = full_ack
		c.has_acked_seq = true
	for i in range(31, -1, -1):
		if (ack_bits & (1 << i)) != 0:
			var s_seq := full_ack - 1 - i
			if s_seq >= 0:
				_apply_packet_ack(c, s_seq)
	_apply_packet_ack(c, full_ack)


func _apply_packet_ack(c: _ClientState, full_seq: int) -> void:
	var r := full_seq & (SENT_RING_PKTS - 1)
	if c.pkt_seq[r] != full_seq or c.pkt_acked[r] == 1:
		return
	c.pkt_acked[r] = 1
	var start := c.pkt_entry_start[r]
	var count := c.pkt_entry_count[r]
	if c.ring_head - start > SENT_RING_ENTRIES:
		return
	for k in range(count):
		var idx := (start + k) & (SENT_RING_ENTRIES - 1)
		var s := c.ring_slot[idx]
		if s < 0 or s >= _slot_count or _obj_id[s] != c.ring_obj_id[idx]:
			continue
		if full_seq < c.obj_min_valid_seq[s]:
			continue  # Delayed ACK from a superseded relevance / spawn epoch.
		var op := c.ring_op[idx]
		if op == OP_DESTROY:
			if c.obj_state[s] == CSTATE_DESTROY_PENDING:
				c.obj_state[s] = CSTATE_ABSENT
				c.obj_spawn_acked[s] = 0
				c.obj_priority[s] = 0.0
				_obj_pending_destroys[s] = maxi(0, _obj_pending_destroys[s] - 1)
				if _obj_pending_destroys[s] == 0:
					_tombstone_ids.erase(_obj_id[s])
		elif op == OP_DESPAWN:
			if c.obj_state[s] == CSTATE_LEAVE_PENDING:
				c.obj_state[s] = CSTATE_ABSENT
				c.obj_spawn_acked[s] = 0
				c.obj_priority[s] = 0.0
		elif c.obj_state[s] == CSTATE_ACTIVE:
			if op == OP_SPAWN:
				c.obj_spawn_acked[s] = 1
			var mask := c.ring_mask[idx]
			var fields: Array = _schemas[_obj_type[s]]["fields"]
			var fbase := s * _max_fields
			var dst_base := s * _stride
			var src_base := idx * _stride
			for fi in range(fields.size()):
				if (mask & (1 << fi)) == 0:
					continue
				var prev := c.obj_field_ack_seq[fbase + fi]
				if full_seq > prev:
					c.obj_field_ack_seq[fbase + fi] = full_seq
					var f: Dictionary = fields[fi]
					var off := int(f["slot_offset"])
					var nslots := int(f["slots"])
					for j in range(nslots):
						c.obj_acked_values[dst_base + off + j] = c.ring_values[src_base + off + j]
			if c.obj_spawn_acked[s] == 1 and _compute_dirty_mask(c, s, _obj_type[s]) == 0:
				c.obj_acked_ver[s] = _obj_version[s]
			else:
				c.obj_acked_ver[s] = -1


# --- Client tick, adaptive jitter buffer, atomic packet validation, and interpolation -------------------------------


func step_client(dt_sec: float) -> void:
	_local_time += dt_sec
	_poll_client_packets()
	var tick_dt := 1.0 / maxf(tick_rate_hz, 1.0)
	var target_delay := clampf(base_buffer_ticks * tick_dt + jitter_multiplier * jitter_sec, min_buffer_sec, max_buffer_sec)
	var slew := 4.0 * dt_sec if target_delay > buffer_delay_sec else 0.8 * dt_sec
	buffer_delay_sec = move_toward(buffer_delay_sec, target_delay, slew)
	if _clock_synced:
		var desired := _local_time + _est_offset - buffer_delay_sec
		render_time_sec = maxf(render_time_sec, desired)
	if _has_remote_seq and (_ack_dirty or (_local_time - _last_ack_sent_time) >= ack_heartbeat_sec):
		_send_client_ack()


func _send_client_ack() -> void:
	_wstream.reset_write(16)
	_wstream.write_bits(PKT_ACK | FLAG_HAS_ACK, 8)
	_wstream.write_bits(_client_next_seq & 0xFFFF, 16)
	_wstream.write_bits(_remote_seq & 0xFFFF, 16)
	_wstream.write_bits(_remote_ack_bits, 32)
	_wstream.write_bits(last_server_tick & 0xFFFFFFFF, 32)
	_client_next_seq += 1
	_ack_dirty = false
	_last_ack_sent_time = _local_time
	_send_packet(server_peer_id, _wstream.to_bytes())


func _handle_client_packet(data: PackedByteArray) -> void:
	_rstream.reset_read(data)
	if _rstream.bits_remaining() < HEADER_BITS:
		malformed_packets += 1
		return
	var hdr := _rstream.read_bits(8)
	var pkt_seq16 := _rstream.read_bits(16)
	var _ack := _rstream.read_bits(16)
	var _ack_bits := _rstream.read_bits(32)
	var srv_tick := _rstream.read_bits(32)
	if (hdr & 0x7F) != PKT_SNAPSHOT:
		return

	# Phase 1a: check duplicate/window and unwrap 16-bit wire seq WITHOUT mutating state yet.
	var full_seq := pkt_seq16
	var new_remote_seq := pkt_seq16
	var new_ack_bits := 0
	if _has_remote_seq:
		var d := seq_diff(pkt_seq16, _remote_seq & 0xFFFF)
		if d == 0:
			duplicates_ignored += 1
			return
		full_seq = _remote_seq + d
		if d > 0:
			new_remote_seq = full_seq
			new_ack_bits = ((_remote_ack_bits << d) | (1 << (d - 1))) & 0xFFFFFFFF if d <= 32 else 0
		else:
			var age := -d
			if age > 32 or full_seq < 0:
				duplicates_ignored += 1
				return
			var bit := 1 << (age - 1)
			if (_remote_ack_bits & bit) != 0:
				duplicates_ignored += 1
				return
			new_remote_seq = _remote_seq
			new_ack_bits = _remote_ack_bits | bit

	# Phase 1b: validate and parse the entire packet body into reusable scratch buffers.
	var rx_count := 0
	var val_cursor := 0
	while _rstream.bits_remaining() >= MIN_ENTRY_BITS:
		var op := _rstream.read_bits(2)
		var net_id := _rstream.read_bits(16)
		if _rstream.overflow or net_id == 0:
			malformed_packets += 1
			return
		if rx_count >= _rx_op.size():
			_ensure_rx_entry_cap(_rx_op.size() * 2)
		_rx_op[rx_count] = op
		_rx_id[rx_count] = net_id
		_rx_val_off[rx_count] = val_cursor

		if op == OP_DESTROY or op == OP_DESPAWN:
			_rx_type[rx_count] = -1
			_rx_mask[rx_count] = 0
		elif op == OP_SPAWN:
			var type_id := _rstream.read_bits(8)
			if _rstream.overflow or type_id >= _schemas.size():
				malformed_packets += 1
				return
			var schema: Dictionary = _schemas[type_id]
			var fields: Array = schema["fields"]
			var all_mask := (1 << fields.size()) - 1
			var total_slots := int(schema["total_slots"])
			_ensure_rx_val_cap(val_cursor + total_slots)
			if not _read_fields_clamped(fields, all_mask, _rx_vals, val_cursor):
				malformed_packets += 1
				return
			_rx_type[rx_count] = type_id
			_rx_mask[rx_count] = all_mask
			val_cursor += total_slots
		else:  # OP_UPDATE
			var type_id := _resolve_client_type(net_id, rx_count)
			if type_id < 0:
				malformed_packets += 1
				return
			var schema: Dictionary = _schemas[type_id]
			var fields: Array = schema["fields"]
			var mask := _rstream.read_bits(fields.size())
			if _rstream.overflow:
				malformed_packets += 1
				return
			var total_slots := int(schema["total_slots"])
			_ensure_rx_val_cap(val_cursor + total_slots)
			if not _read_fields_clamped(fields, mask, _rx_vals, val_cursor):
				malformed_packets += 1
				return
			_rx_type[rx_count] = type_id
			_rx_mask[rx_count] = mask
			val_cursor += total_slots
		rx_count += 1

	# Phase 2: packet is 100% valid — commit ACK window, clock, and state transitions atomically.
	_has_remote_seq = true
	_remote_seq = new_remote_seq
	_remote_ack_bits = new_ack_bits
	_ack_dirty = true

	var tick_dt := 1.0 / maxf(tick_rate_hz, 1.0)
	var t_srv := float(srv_tick) * tick_dt
	_update_jitter_clock(t_srv)
	if srv_tick > last_server_tick:
		last_server_tick = srv_tick

	for e in range(rx_count):
		var op := _rx_op[e]
		var net_id := _rx_id[e]
		if op == OP_DESTROY:
			if not _destroyed_seq.has(net_id) or full_seq > int(_destroyed_seq[net_id]):
				_destroyed_seq[net_id] = full_seq
			var cs: int = _cobj_id_to_slot.get(net_id, -1)
			if cs >= 0 and full_seq > _cobj_last_seq[cs]:
				var tid := _cobj_type[cs]
				_free_cobj_slot(net_id, cs)
				object_destroyed.emit(net_id, tid)
		elif op == OP_DESPAWN:
			if not _despawned_seq.has(net_id) or full_seq > int(_despawned_seq[net_id]):
				_despawned_seq[net_id] = full_seq
			var cs: int = _cobj_id_to_slot.get(net_id, -1)
			if cs >= 0 and full_seq > _cobj_last_seq[cs]:
				var tid := _cobj_type[cs]
				_free_cobj_slot(net_id, cs)
				object_left.emit(net_id, tid)
		elif op == OP_SPAWN:
			var type_id := _rx_type[e]
			if _destroyed_seq.has(net_id) and full_seq <= int(_destroyed_seq[net_id]):
				_known_type[net_id] = type_id
				continue
			if _despawned_seq.has(net_id) and full_seq <= int(_despawned_seq[net_id]):
				_known_type[net_id] = type_id
				continue
			var total_slots := int(_schemas[type_id]["total_slots"])
			var voff := _rx_val_off[e]
			var cs: int = _cobj_id_to_slot.get(net_id, -1)
			if cs >= 0:
				if full_seq > _cobj_last_seq[cs]:
					_cobj_last_seq[cs] = full_seq
					var abase := cs * _stride
					for k in range(total_slots):
						_cobj_auth_values[abase + k] = _rx_vals[voff + k]
					_push_cobj_sample(cs, t_srv)
			else:
				_known_type.erase(net_id)
				var ns := _alloc_cobj_slot()
				_cobj_id[ns] = net_id
				_cobj_type[ns] = type_id
				_cobj_last_seq[ns] = full_seq
				_cobj_sample_count[ns] = 0
				var abase := ns * _stride
				for k in range(total_slots):
					_cobj_auth_values[abase + k] = _rx_vals[voff + k]
				_cobj_id_to_slot[net_id] = ns
				_push_cobj_sample(ns, t_srv)
				object_entered.emit(net_id, type_id)
		else:  # OP_UPDATE
			var cs: int = _cobj_id_to_slot.get(net_id, -1)
			if cs < 0 or full_seq <= _cobj_last_seq[cs]:
				continue  # Known recently-despawned/destroyed or stale packet; already validated.
			var fields: Array = _schemas[_cobj_type[cs]]["fields"]
			var mask := _rx_mask[e]
			var voff := _rx_val_off[e]
			var abase := cs * _stride
			for fi in range(fields.size()):
				if (mask & (1 << fi)) == 0:
					continue
				var f: Dictionary = fields[fi]
				var foff := int(f["slot_offset"])
				var nslots := int(f["slots"])
				for k in range(nslots):
					_cobj_auth_values[abase + foff + k] = _rx_vals[voff + foff + k]
			_cobj_last_seq[cs] = full_seq
			_push_cobj_sample(cs, t_srv)

	if _remote_seq - _last_prune_seq >= 64:
		_prune_client_tombstones()
	snapshot_applied.emit(srv_tick)


func _resolve_client_type(net_id: int, rx_count: int) -> int:
	var cs: int = _cobj_id_to_slot.get(net_id, -1)
	if cs >= 0:
		return _cobj_type[cs]
	if _known_type.has(net_id):
		return int(_known_type[net_id])
	for i in range(rx_count - 1, -1, -1):
		if _rx_op[i] == OP_SPAWN and _rx_id[i] == net_id:
			return _rx_type[i]
	return -1


func _ensure_cobj_capacity(new_cap: int) -> void:
	if new_cap <= _cobj_cap:
		return
	_cobj_cap = new_cap
	_cobj_id.resize(new_cap)
	_cobj_type.resize(new_cap)
	_cobj_last_seq.resize(new_cap)
	_cobj_sample_count.resize(new_cap)
	_cobj_auth_values.resize(new_cap * _stride)
	_cobj_sample_times.resize(new_cap * INTERP_RING)
	_cobj_sample_values.resize(new_cap * INTERP_RING * _stride)


func _alloc_cobj_slot() -> int:
	if not _cobj_free.is_empty():
		var last := _cobj_free.size() - 1
		var s := _cobj_free[last]
		_cobj_free.resize(last)
		return s
	if _cobj_count >= _cobj_cap:
		_ensure_cobj_capacity(maxi(32, _cobj_cap * 2))
	var idx := _cobj_count
	_cobj_count += 1
	return idx


func _free_cobj_slot(net_id: int, slot: int) -> void:
	_known_type[net_id] = _cobj_type[slot]
	_cobj_id_to_slot.erase(net_id)
	_cobj_sample_count[slot] = 0
	_cobj_last_seq[slot] = -1
	_cobj_free.append(slot)


func _push_cobj_sample(slot: int, t_srv: float) -> void:
	var n := _cobj_sample_count[slot]
	var tbase := slot * INTERP_RING
	var sbase := slot * INTERP_RING * _stride
	var abase := slot * _stride
	if n > 0 and is_equal_approx(_cobj_sample_times[tbase + n - 1], t_srv):
		var dst := sbase + (n - 1) * _stride
		for k in range(_stride):
			_cobj_sample_values[dst + k] = _cobj_auth_values[abase + k]
		return
	if n == INTERP_RING:
		for i in range(INTERP_RING - 1):
			_cobj_sample_times[tbase + i] = _cobj_sample_times[tbase + i + 1]
		var shift_len := (INTERP_RING - 1) * _stride
		for k in range(shift_len):
			_cobj_sample_values[sbase + k] = _cobj_sample_values[sbase + k + _stride]
		n = INTERP_RING - 1
	_cobj_sample_times[tbase + n] = t_srv
	var dst := sbase + n * _stride
	for k in range(_stride):
		_cobj_sample_values[dst + k] = _cobj_auth_values[abase + k]
	_cobj_sample_count[slot] = n + 1


func _read_fields_clamped(fields: Array, mask: int, dst: PackedInt64Array, base: int) -> bool:
	for i in range(fields.size()):
		if (mask & (1 << i)) == 0:
			continue
		var f: Dictionary = fields[i]
		var off := base + int(f["slot_offset"])
		match int(f["kind"]):
			BitStream.KIND_POS3:
				var bxyz: Vector3i = f["bits_xyz"]
				var mq: Vector3i = f["max_q"]
				dst[off] = clampi(_rstream.read_bits(bxyz.x), 0, mq.x)
				dst[off + 1] = clampi(_rstream.read_bits(bxyz.y), 0, mq.y)
				dst[off + 2] = clampi(_rstream.read_bits(bxyz.z), 0, mq.z)
			BitStream.KIND_INT:
				var span := maxi(0, int(f["max_val"]) - int(f["min_val"]))
				dst[off] = clampi(_rstream.read_bits(int(f["bits"])), 0, span)
			_:
				dst[off] = _rstream.read_bits(int(f["bits"]))
		if _rstream.overflow:
			return false
	return true


func _prune_client_tombstones() -> void:
	_last_prune_seq = _remote_seq
	var cutoff := _remote_seq - TOMBSTONE_PRUNE_WINDOW
	if cutoff <= 0:
		return
	var drop_d: Array[int] = []
	for nid: int in _destroyed_seq:
		if int(_destroyed_seq[nid]) < cutoff:
			drop_d.append(nid)
	for nid: int in drop_d:
		_destroyed_seq.erase(nid)
		if not _cobj_id_to_slot.has(nid) and not _despawned_seq.has(nid):
			_known_type.erase(nid)
	var drop_l: Array[int] = []
	for nid: int in _despawned_seq:
		if int(_despawned_seq[nid]) < cutoff:
			drop_l.append(nid)
	for nid: int in drop_l:
		_despawned_seq.erase(nid)
		if not _cobj_id_to_slot.has(nid) and not _destroyed_seq.has(nid):
			_known_type.erase(nid)


func client_tombstone_count() -> int:
	return _destroyed_seq.size() + _despawned_seq.size()


func _update_jitter_clock(t_srv: float) -> void:
	var sample_offset := t_srv - _local_time
	if not _clock_synced:
		_clock_synced = true
		_est_offset = sample_offset
		jitter_sec = 0.0
		var tick_dt := 1.0 / maxf(tick_rate_hz, 1.0)
		buffer_delay_sec = clampf(base_buffer_ticks * tick_dt, min_buffer_sec, max_buffer_sec)
		render_time_sec = _local_time + _est_offset - buffer_delay_sec
		return
	var err := absf(sample_offset - _est_offset)
	jitter_sec += (err - jitter_sec) * 0.125
	var alpha := 0.15 if sample_offset > _est_offset else 0.06
	_est_offset += (sample_offset - _est_offset) * alpha


# --- Client queries (authoritative vs interpolated) -----------------------------------------------------------------


func has_object(net_id: int) -> bool:
	return _cobj_id_to_slot.has(net_id)


func client_object_count() -> int:
	return _cobj_id_to_slot.size()


func get_object_type(net_id: int) -> int:
	var cs: int = _cobj_id_to_slot.get(net_id, -1)
	return _cobj_type[cs] if cs >= 0 else -1


## Latest authoritative (uninterpolated) quantised value received from the server.
func get_field_authoritative(net_id: int, field_idx: int) -> Variant:
	var cs: int = _cobj_id_to_slot.get(net_id, -1)
	if cs < 0:
		return null
	var f: Dictionary = (_schemas[_cobj_type[cs]]["fields"] as Array)[field_idx]
	return _decode_field(f, _cobj_auth_values, cs * _stride + int(f["slot_offset"]))


## Interpolated display value at `render_time_sec` (lerp for pos3, slerp for quat, hold for int/bool).
func get_field_interpolated(net_id: int, field_idx: int) -> Variant:
	var cs: int = _cobj_id_to_slot.get(net_id, -1)
	if cs < 0:
		return null
	var f: Dictionary = (_schemas[_cobj_type[cs]]["fields"] as Array)[field_idx]
	var n := _cobj_sample_count[cs]
	var off := int(f["slot_offset"])
	if n <= 1 or not bool(f["interpolated"]):
		return _decode_field(f, _cobj_auth_values, cs * _stride + off)
	var rt := render_time_sec
	var tbase := cs * INTERP_RING
	var sbase := cs * INTERP_RING * _stride
	if rt <= _cobj_sample_times[tbase]:
		return _decode_field(f, _cobj_sample_values, sbase + off)
	if rt >= _cobj_sample_times[tbase + n - 1]:
		return _decode_field(f, _cobj_sample_values, sbase + (n - 1) * _stride + off)
	for i in range(n - 1):
		var t0 := _cobj_sample_times[tbase + i]
		var t1 := _cobj_sample_times[tbase + i + 1]
		if rt >= t0 and rt <= t1:
			var alpha := clampf((rt - t0) / maxf(t1 - t0, 1e-6), 0.0, 1.0)
			var v0: Variant = _decode_field(f, _cobj_sample_values, sbase + i * _stride + off)
			var v1: Variant = _decode_field(f, _cobj_sample_values, sbase + (i + 1) * _stride + off)
			match int(f["kind"]):
				BitStream.KIND_POS3:
					return (v0 as Vector3).lerp(v1 as Vector3, alpha)
				BitStream.KIND_QUAT:
					return (v0 as Quaternion).slerp(v1 as Quaternion, alpha)
				_:
					return v1 if alpha >= 1.0 else v0
	return _decode_field(f, _cobj_auth_values, cs * _stride + off)


static func _decode_field(f: Dictionary, values: PackedInt64Array, off: int) -> Variant:
	match int(f["kind"]):
		BitStream.KIND_POS3:
			var mq: Vector3i = f["max_q"]
			var q := Vector3i(
				clampi(values[off], 0, mq.x),
				clampi(values[off + 1], 0, mq.y),
				clampi(values[off + 2], 0, mq.z),
			)
			return BitStream.dequantize_pos3(q, f["bounds_min"] as Vector3, float(f["step_m"]), f["bounds_max"] as Vector3)
		BitStream.KIND_QUAT:
			return BitStream.dequantize_quat(values[off], int(f["comp_bits"]))
		BitStream.KIND_INT:
			return BitStream.dequantize_int(values[off], int(f["min_val"]), int(f["max_val"]))
		_:
			return values[off] != 0


# --- Bandwidth report (graph data by object type and field) ---------------------------------------------------------


func reset_bandwidth_stats() -> void:
	_stat_ticks = 0
	_stat_total_bits = 0
	_stat_pkt_hdr_bits = 0
	_stat_entry_hdr_bits = 0
	_stat_pad_bits = 0
	_stat_series_head = 0
	_stat_series_count = 0
	_stat_peak_client_kbps = 0.0
	_stat_peak_mean_tick_kbps = 0.0
	for pid: int in _stat_client_bits:
		_stat_client_bits[pid] = 0
		_stat_client_peak_kbps[pid] = 0.0
	for t in range(_schemas.size()):
		_stat_type_bits[t] = 0
		_stat_type_entries[t] = 0
		var fb := _stat_field_bits[t]
		for fi in range(fb.size()):
			fb[fi] = 0


## Returns exact bit-level bandwidth totals, per-type and per-field shares, and a per-tick series
## ready to plot as a stacked bandwidth graph.
func get_bandwidth_report() -> Dictionary:
	var dur := float(_stat_ticks) / maxf(tick_rate_hz, 1.0)
	var n_clients := maxi(1, _client_ids.size())
	var kbps_div := maxf(dur * 1000.0, 1e-9)
	var per_client_kbps := {}
	var per_client_peak_kbps := {}
	var peak_client_mean_kbps := 0.0
	for i in range(_client_ids.size()):
		var pid := _client_ids[i]
		var kbps := float(_stat_client_bits.get(pid, 0)) / kbps_div
		per_client_kbps[str(pid)] = kbps
		peak_client_mean_kbps = maxf(peak_client_mean_kbps, kbps)
		per_client_peak_kbps[str(pid)] = float(_stat_client_peak_kbps.get(pid, 0.0))
	var by_type := {}
	var by_field := {}
	var total_f := maxf(float(_stat_total_bits), 1.0)
	for t in range(_schemas.size()):
		var sc: Dictionary = _schemas[t]
		var tname := String(sc["name"])
		var tbits := _stat_type_bits[t]
		by_type[tname] = {
			"bits": tbits,
			"kbps_per_client": float(tbits) / (kbps_div * float(n_clients)),
			"share": float(tbits) / total_f,
			"entries": _stat_type_entries[t],
		}
		var fields: Array = sc["fields"]
		var fb := _stat_field_bits[t]
		for fi in range(fields.size()):
			var fname := "%s.%s" % [tname, String((fields[fi] as Dictionary)["name"])]
			var bits := fb[fi]
			by_field[fname] = {
				"bits": bits,
				"kbps_per_client": float(bits) / (kbps_div * float(n_clients)),
				"share": float(bits) / total_f,
			}
	# Extract chronological graph series from circular ring (no `as Array[float]` cast on dict lookup).
	var cap := maxi(1, history_ticks)
	var ticks_out: Array[int] = []
	var total_kbps_out: Array[float] = []
	var start := (_stat_series_head - _stat_series_count + cap) % cap
	for i in range(_stat_series_count):
		var idx := (start + i) % cap
		ticks_out.append(_stat_series_tick[idx])
		var tk := _stat_series_total_kbps[idx]
		total_kbps_out.append(tk)
	var type_series := {}
	for t in range(_schemas.size()):
		var t_arr: Array[float] = []
		var src := _stat_series_type_kbps[t]
		for i in range(_stat_series_count):
			t_arr.append(src[(start + i) % cap])
		type_series[String(_schemas[t]["name"])] = t_arr
	return {
		"duration_sec": dur,
		"ticks": _stat_ticks,
		"client_count": _client_ids.size(),
		"total_bits": _stat_total_bits,
		"mean_kbps_per_client": float(_stat_total_bits) / (kbps_div * float(n_clients)),
		"peak_client_kbps": _stat_peak_client_kbps,
		"peak_client_mean_kbps": peak_client_mean_kbps,
		"per_client_peak_kbps": per_client_peak_kbps,
		"peak_tick_kbps_per_client": _stat_peak_mean_tick_kbps,
		"per_client_kbps": per_client_kbps,
		"by_type": by_type,
		"by_field": by_field,
		"overhead_bits": {
			"packet_header": _stat_pkt_hdr_bits,
			"entry_header": _stat_entry_hdr_bits,
			"byte_padding": _stat_pad_bits,
		},
		"series": {
			"tick": ticks_out,
			"total_kbps_per_client": total_kbps_out,
			"by_type_kbps": type_series,
		},
	}


# --- Transport I/O and internal pool helpers ------------------------------------------------------------------------


func _send_packet(to_peer_id: int, data: PackedByteArray) -> void:
	if _sim != null:
		_sim.send(_local_peer_id, to_peer_id, data, _mp_channel)
	elif _mp_peer != null:
		_mp_peer.transfer_mode = MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
		_mp_peer.transfer_channel = _mp_channel
		_mp_peer.set_target_peer(to_peer_id)
		_mp_peer.put_packet(data)


func _poll_server_packets() -> void:
	if _sim != null:
		while _sim.get_available_packet_count(_local_peer_id) > 0:
			if _sim.peek_packet_channel(_local_peer_id) != _mp_channel:
				break
			var sender := _sim.peek_packet_sender(_local_peer_id)
			_handle_server_packet(sender, _sim.pop_packet(_local_peer_id))
	elif _mp_peer != null:
		_mp_peer.poll()
		while _mp_peer.get_available_packet_count() > 0:
			if _mp_peer.get_packet_channel() != _mp_channel:
				break
			var sender := _mp_peer.get_packet_peer()
			_handle_server_packet(sender, _mp_peer.get_packet())


func _handle_server_packet(sender_id: int, data: PackedByteArray) -> void:
	if not _clients.has(sender_id):
		return
	_rstream.reset_read(data)
	if _rstream.bits_remaining() < HEADER_BITS:
		malformed_packets += 1
		return
	var hdr := _rstream.read_bits(8)
	var _seq := _rstream.read_bits(16)
	var ack := _rstream.read_bits(16)
	var ack_bits := _rstream.read_bits(32)
	var _srv_tick := _rstream.read_bits(32)
	if (hdr & FLAG_HAS_ACK) != 0:
		_process_client_ack(_clients[sender_id] as _ClientState, ack, ack_bits)


func _poll_client_packets() -> void:
	if _sim != null:
		while _sim.get_available_packet_count(_local_peer_id) > 0:
			if _sim.peek_packet_channel(_local_peer_id) != _mp_channel:
				break
			var sender := _sim.peek_packet_sender(_local_peer_id)
			var pkt := _sim.pop_packet(_local_peer_id)
			if sender != server_peer_id:
				ignored_sender_packets += 1
				continue
			_handle_client_packet(pkt)
	elif _mp_peer != null:
		_mp_peer.poll()
		while _mp_peer.get_available_packet_count() > 0:
			if _mp_peer.get_packet_channel() != _mp_channel:
				break
			var sender := _mp_peer.get_packet_peer()
			var pkt := _mp_peer.get_packet()
			if sender != server_peer_id:
				ignored_sender_packets += 1
				continue
			_handle_client_packet(pkt)


func _alloc_slot() -> int:
	if _dead_slot_count > 0:
		for s in range(_slot_count):
			if _obj_alive[s] == 0 and _obj_pending_destroys[s] == 0:
				_dead_slot_count -= 1
				return s
	if _slot_count >= _slot_cap:
		_ensure_slot_capacity(maxi(32, _slot_cap * 2))
	var idx := _slot_count
	_slot_count += 1
	return idx


func _ensure_slot_capacity(new_cap: int) -> void:
	if new_cap <= _slot_cap:
		return
	var old_cap := _slot_cap
	_slot_cap = new_cap
	_obj_id.resize(new_cap)
	_obj_type.resize(new_cap)
	_obj_alive.resize(new_cap)
	_obj_pos.resize(new_cap)
	_obj_base_prio.resize(new_cap)
	_obj_version.resize(new_cap)
	_obj_pending_destroys.resize(new_cap)
	_obj_values.resize(new_cap * _stride)
	_cand_slots.resize(new_cap)
	_cand_op.resize(new_cap)
	_cand_prio.resize(new_cap)
	for i in range(_client_ids.size()):
		(_clients[_client_ids[i]] as _ClientState).grow(old_cap, new_cap, _stride, _max_fields)


func _ensure_rx_entry_cap(new_cap: int) -> void:
	if new_cap <= _rx_op.size():
		return
	_rx_op.resize(new_cap)
	_rx_id.resize(new_cap)
	_rx_type.resize(new_cap)
	_rx_mask.resize(new_cap)
	_rx_val_off.resize(new_cap)


func _ensure_rx_val_cap(needed: int) -> void:
	if needed <= _rx_vals.size():
		return
	var cap := maxi(512, _rx_vals.size())
	while cap < needed:
		cap *= 2
	_rx_vals.resize(cap)


func _rebuild_client_id_list() -> void:
	_client_ids.clear()
	for pid: int in _clients:
		_client_ids.append(pid)
	_client_ids.sort()


func _ensure_series_capacity() -> void:
	var cap := maxi(1, history_ticks)
	if _stat_series_tick.size() != cap:
		_stat_series_tick.resize(cap)
		_stat_series_total_kbps.resize(cap)
		for t in range(_stat_series_type_kbps.size()):
			_stat_series_type_kbps[t].resize(cap)


func _record_tick_series() -> void:
	_stat_ticks += 1
	var cap := maxi(1, history_ticks)
	var n_clients := maxi(1, _client_ids.size())
	var scale := tick_rate_hz / (1000.0 * float(n_clients))
	var idx := _stat_series_head
	_stat_series_tick[idx] = _server_tick
	_stat_series_total_kbps[idx] = float(_stat_tick_bits) * scale
	_stat_peak_mean_tick_kbps = maxf(_stat_peak_mean_tick_kbps, _stat_series_total_kbps[idx])
	for t in range(_schemas.size()):
		_stat_series_type_kbps[t][idx] = float(_stat_tick_type_bits[t]) * scale
	_stat_series_head = (idx + 1) % cap
	_stat_series_count = mini(_stat_series_count + 1, cap)


class _ClientState extends RefCounted:
	var peer_id := 0
	var view_pos := Vector3.ZERO
	var next_seq := 0  # monotonic 64-bit
	var has_acked_seq := false
	var last_acked_seq := 0  # monotonic 64-bit
	var has_remote_seq := false
	var remote_seq := 0
	var remote_ack_bits := 0

	var obj_state := PackedByteArray()
	var obj_spawn_acked := PackedByteArray()
	var obj_acked_ver := PackedInt32Array()
	var obj_last_sent_ver := PackedInt32Array()
	var obj_last_sent_seq := PackedInt64Array()
	var obj_last_sent_tick := PackedInt32Array()
	var obj_min_valid_seq := PackedInt64Array()
	var obj_priority := PackedFloat32Array()
	var obj_acked_values := PackedInt64Array()
	var obj_field_ack_seq := PackedInt64Array()

	var pkt_seq := PackedInt64Array()
	var pkt_acked := PackedByteArray()
	var pkt_entry_start := PackedInt32Array()
	var pkt_entry_count := PackedInt32Array()
	var ring_head := 0
	var ring_slot := PackedInt32Array()
	var ring_obj_id := PackedInt32Array()
	var ring_op := PackedByteArray()
	var ring_mask := PackedInt64Array()
	var ring_values := PackedInt64Array()

	func _init(p_id: int, v_pos: Vector3, cap: int, stride: int, max_fields: int) -> void:
		peer_id = p_id
		view_pos = v_pos
		pkt_seq.resize(SENT_RING_PKTS)
		pkt_seq.fill(-1)
		pkt_acked.resize(SENT_RING_PKTS)
		pkt_entry_start.resize(SENT_RING_PKTS)
		pkt_entry_count.resize(SENT_RING_PKTS)
		ring_slot.resize(SENT_RING_ENTRIES)
		ring_slot.fill(-1)
		ring_obj_id.resize(SENT_RING_ENTRIES)
		ring_op.resize(SENT_RING_ENTRIES)
		ring_mask.resize(SENT_RING_ENTRIES)
		ring_values.resize(SENT_RING_ENTRIES * stride)
		grow(0, cap, stride, max_fields)

	func grow(old_cap: int, new_cap: int, stride: int, max_fields: int) -> void:
		obj_state.resize(new_cap)
		obj_spawn_acked.resize(new_cap)
		obj_acked_ver.resize(new_cap)
		obj_last_sent_ver.resize(new_cap)
		obj_last_sent_seq.resize(new_cap)
		obj_last_sent_tick.resize(new_cap)
		obj_min_valid_seq.resize(new_cap)
		obj_priority.resize(new_cap)
		obj_acked_values.resize(new_cap * stride)
		obj_field_ack_seq.resize(new_cap * max_fields)
		for s in range(old_cap, new_cap):
			obj_state[s] = CSTATE_ABSENT
			obj_spawn_acked[s] = 0
			obj_acked_ver[s] = -1
			obj_last_sent_ver[s] = -1
			obj_last_sent_seq[s] = -1
			obj_last_sent_tick[s] = -1000000
			obj_min_valid_seq[s] = next_seq
			obj_priority[s] = 0.0
		for f in range(old_cap * max_fields, new_cap * max_fields):
			obj_field_ack_seq[f] = -1
