class_name AaaNetSim
extends RefCounted
## Deterministic in-memory unreliable packet transport for tests, plus a `MultiplayerPeer` adapter.
##
## Models one-way latency (ms), uniform +/- jitter (ms), packet loss (0..1), packet duplication
## (0..1), per-packet channel tags, and natural out-of-order delivery from jitter under a fixed RNG
## seed. Calling `create_peer(peer_id)` returns a `MultiplayerPeerExtension` backed by this
## simulator so `AaaReplicator.bind_multiplayer_peer()` is tested against Godot's real
## `MultiplayerPeer` API without opening OS sockets.

var latency_ms := 0.0
var jitter_ms := 0.0
var loss_rate := 0.0
var duplicate_rate := 0.0
var time_sec := 0.0

var sent_count := 0
var dropped_count := 0
var duplicated_count := 0
var delivered_count := 0
var reordered_count := 0

var _rng := RandomNumberGenerator.new()
var _next_order := 1
var _peers: Dictionary = {}  # peer_id -> _PeerBox
var _last_order: Dictionary = {}  # Vector2i(from, to) -> last delivered send_order
var _flight_time := PackedFloat64Array()
var _flight_order := PackedInt32Array()
var _flight_from := PackedInt32Array()
var _flight_to := PackedInt32Array()
var _flight_channel := PackedInt32Array()
var _flight_data: Array[PackedByteArray] = []
var _flight_count := 0
var _due := PackedInt32Array()


func _init(seed_value: int = 1) -> void:
	set_seed(seed_value)


func set_seed(seed_value: int) -> void:
	_rng.seed = seed_value


func add_peer(peer_id: int) -> void:
	if not _peers.has(peer_id):
		_peers[peer_id] = _PeerBox.new()


func remove_peer(peer_id: int) -> void:
	_peers.erase(peer_id)


func peer_ids() -> PackedInt32Array:
	var out := PackedInt32Array()
	for pid: int in _peers:
		out.append(pid)
	out.sort()
	return out


func send(from_id: int, to_id: int, packet: PackedByteArray, channel: int = 0) -> void:
	if not _peers.has(to_id):
		return
	sent_count += 1
	if loss_rate > 0.0 and _rng.randf() < loss_rate:
		dropped_count += 1
		return
	var order := _next_order
	_next_order += 1
	_enqueue(from_id, to_id, channel, order, packet)
	if duplicate_rate > 0.0 and _rng.randf() < duplicate_rate:
		duplicated_count += 1
		_enqueue(from_id, to_id, channel, order, packet)


func _enqueue(from_id: int, to_id: int, channel: int, order: int, packet: PackedByteArray) -> void:
	var j := _rng.randf_range(-jitter_ms, jitter_ms) if jitter_ms > 0.0 else 0.0
	var deliver_at := time_sec + maxf(0.0, (latency_ms + j) * 0.001)
	var idx := _flight_count
	if idx >= _flight_time.size():
		var new_cap := maxi(64, _flight_time.size() * 2)
		_flight_time.resize(new_cap)
		_flight_order.resize(new_cap)
		_flight_from.resize(new_cap)
		_flight_to.resize(new_cap)
		_flight_channel.resize(new_cap)
		_flight_data.resize(new_cap)
	_flight_time[idx] = deliver_at
	_flight_order[idx] = order
	_flight_from[idx] = from_id
	_flight_to[idx] = to_id
	_flight_channel[idx] = channel
	_flight_data[idx] = packet
	_flight_count += 1


## Advances simulated network time by `dt_sec` seconds and delivers every due packet in
## deterministic `(deliver_time, send_order)` order.
func step(dt_sec: float) -> void:
	time_sec += dt_sec
	_due.clear()
	for i in range(_flight_count):
		if _flight_time[i] <= time_sec:
			_due.append(i)
	if _due.is_empty():
		return
	# Insertion sort due indices by (deliver_time, send_order) — typically <= 32 packets/tick.
	for i in range(1, _due.size()):
		var cur := _due[i]
		var cur_t := _flight_time[cur]
		var cur_o := _flight_order[cur]
		var k := i - 1
		while k >= 0:
			var prev := _due[k]
			var pt := _flight_time[prev]
			if pt < cur_t or (pt == cur_t and _flight_order[prev] <= cur_o):
				break
			_due[k + 1] = prev
			k -= 1
		_due[k + 1] = cur
	for i in range(_due.size()):
		var idx := _due[i]
		var to_id := _flight_to[idx]
		if _peers.has(to_id):
			var from_id := _flight_from[idx]
			var order := _flight_order[idx]
			var link := Vector2i(from_id, to_id)
			var prev_ord: int = _last_order.get(link, 0)
			if order < prev_ord:
				reordered_count += 1
			elif order > prev_ord:
				_last_order[link] = order
			var box: _PeerBox = _peers[to_id]
			box.senders.append(from_id)
			box.channels.append(_flight_channel[idx])
			box.packets.append(_flight_data[idx])
			delivered_count += 1
	# Compact remaining in-flight packets in one linear pass (preserving pre-allocated capacity).
	var write := 0
	for i in range(_flight_count):
		if _flight_time[i] > time_sec:
			if write != i:
				_flight_time[write] = _flight_time[i]
				_flight_order[write] = _flight_order[i]
				_flight_from[write] = _flight_from[i]
				_flight_to[write] = _flight_to[i]
				_flight_channel[write] = _flight_channel[i]
				_flight_data[write] = _flight_data[i]
			write += 1
	_flight_count = write


func get_available_packet_count(peer_id: int) -> int:
	if not _peers.has(peer_id):
		return 0
	var box: _PeerBox = _peers[peer_id]
	return box.packets.size() - box.head


func peek_packet_sender(peer_id: int) -> int:
	var box: _PeerBox = _peers[peer_id]
	return box.senders[box.head]


func peek_packet_channel(peer_id: int) -> int:
	var box: _PeerBox = _peers[peer_id]
	return box.channels[box.head]


func pop_packet(peer_id: int) -> PackedByteArray:
	var box: _PeerBox = _peers[peer_id]
	var data := box.packets[box.head]
	box.head += 1
	if box.head >= box.packets.size():
		box.senders.clear()
		box.channels.clear()
		box.packets.clear()
		box.head = 0
	return data


## Returns a Godot `MultiplayerPeer` backed by this in-memory simulator.
func create_peer(peer_id: int) -> MultiplayerPeer:
	add_peer(peer_id)
	return _SimMultiplayerPeer.new(self, peer_id)


class _PeerBox extends RefCounted:
	var senders := PackedInt32Array()
	var channels := PackedInt32Array()
	var packets: Array[PackedByteArray] = []
	var head := 0


class _SimMultiplayerPeer extends MultiplayerPeerExtension:
	var _sim: AaaNetSim
	var _peer_id := 1
	var _target_peer := 0
	var _channel := 0
	var _mode: MultiplayerPeer.TransferMode = MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	var _refuse := false
	var _status: MultiplayerPeer.ConnectionStatus = MultiplayerPeer.CONNECTION_CONNECTED

	func _init(sim: AaaNetSim, peer_id: int) -> void:
		_sim = sim
		_peer_id = peer_id

	func _get_available_packet_count() -> int:
		return _sim.get_available_packet_count(_peer_id)

	func _get_max_packet_size() -> int:
		return 65535

	func _get_packet_script() -> PackedByteArray:
		return _sim.pop_packet(_peer_id)

	func _put_packet_script(p_buffer: PackedByteArray) -> Error:
		if _status != MultiplayerPeer.CONNECTION_CONNECTED:
			return ERR_UNCONFIGURED
		if _target_peer > 0:
			_sim.send(_peer_id, _target_peer, p_buffer, _channel)
		else:
			for pid: int in _sim.peer_ids():
				if pid != _peer_id and (_target_peer == 0 or pid != -_target_peer):
					_sim.send(_peer_id, pid, p_buffer, _channel)
		return OK

	func _get_packet_channel() -> int:
		if _sim.get_available_packet_count(_peer_id) <= 0:
			return _channel
		return _sim.peek_packet_channel(_peer_id)

	func _get_packet_mode() -> MultiplayerPeer.TransferMode:
		return _mode

	func _get_packet_peer() -> int:
		return _sim.peek_packet_sender(_peer_id)

	func _set_transfer_channel(p_channel: int) -> void:
		_channel = p_channel

	func _get_transfer_channel() -> int:
		return _channel

	func _set_transfer_mode(p_mode: MultiplayerPeer.TransferMode) -> void:
		_mode = p_mode

	func _get_transfer_mode() -> MultiplayerPeer.TransferMode:
		return _mode

	func _set_target_peer(p_peer: int) -> void:
		_target_peer = p_peer

	func _get_unique_id() -> int:
		return _peer_id

	func _is_server() -> bool:
		return _peer_id == 1

	func _is_server_relay_supported() -> bool:
		return false

	func _set_refuse_new_connections(p_enable: bool) -> void:
		_refuse = p_enable

	func _is_refusing_new_connections() -> bool:
		return _refuse

	func _poll() -> void:
		pass

	func _close() -> void:
		_status = MultiplayerPeer.CONNECTION_DISCONNECTED

	func _disconnect_peer(p_peer: int, _p_force: bool) -> void:
		peer_disconnected.emit(p_peer)

	func _get_connection_status() -> MultiplayerPeer.ConnectionStatus:
		return _status
