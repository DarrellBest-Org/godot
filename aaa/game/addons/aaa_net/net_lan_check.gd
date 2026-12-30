extends SceneTree
## Real ENet LAN check. Run one server and one client process (eight separate ENet peers).
## --headless --path game --script res://addons/aaa_net/net_lan_check.gd -- server BIND_IP PORT
## --headless --path game --script res://addons/aaa_net/net_lan_check.gd -- client SERVER_IP PORT
const Replicator := preload("res://addons/aaa_net/replicator.gd")
const BitStream := preload("res://addons/aaa_net/bit_stream.gd")
const CLIENTS := 8
const OBJECTS := 1000
const MOVERS := 200

func _initialize() -> void:
	_run.call_deferred()

func _schema() -> Array[Dictionary]:
	return [BitStream.field_pos3(&"pos", Vector3(-250, -20, -250), Vector3(250, 80, 250), 0.01, true),
		BitStream.field_quat(&"rot", 10, true), BitStream.field_int(&"value", 0, 100), BitStream.field_bool(&"active")]

func _pos(i: int) -> Vector3:
	return Vector3(float(i % 50), 0.0, float(i / 50))

func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 3 or args[0] not in ["server", "client"]:
		push_error("Expected server|client IP PORT")
		quit(2)
		return
	var port := int(args[2])
	if args[0] == "server":
		await _server(args[1], port)
	else:
		await _client(args[1], port)

func _server(ip: String, port: int) -> void:
	var peer := ENetMultiplayerPeer.new()
	peer.set_bind_ip(ip)
	if peer.create_server(port, CLIENTS) != OK:
		push_error("ENet server bind failed")
		quit(2)
		return
	var srv := Replicator.new(true)
	srv.relevance_radius_m = 400.0
	srv.register_type(&"object", _schema())
	srv.reserve(OBJECTS)
	srv.bind_multiplayer_peer(peer)
	var ids := PackedInt32Array()
	for i in range(OBJECTS):
		var nid := srv.spawn_object(0, _pos(i))
		srv.set_field(nid, 1, Quaternion.IDENTITY)
		srv.set_field(nid, 2, 0)
		srv.set_field(nid, 3, true)
		ids.append(nid)
	print("LAN_SERVER_READY ", ip, ":", port)
	var start := Time.get_ticks_msec()
	var last := start
	var active_start := -1
	var active_finished := false
	var bandwidth := {}
	var cpu_samples: Array[float] = []
	while Time.get_ticks_msec() - start < 50000:
		await process_frame
		var now := Time.get_ticks_msec()
		var dt := float(now - last) / 1000.0
		last = now
		if active_start < 0 and srv.client_count() == CLIENTS:
			active_start = now + 12000
			print("LAN_ALL_CONNECTED")
		if active_start >= 0 and now >= active_start and not active_finished:
			if cpu_samples.is_empty():
				srv.reset_bandwidth_stats()
			var t := float(now - active_start) / 1000.0
			if t < 6.0:
				for i in range(MOVERS):
					srv.set_field(ids[i], 0, _pos(i) + Vector3(sin(t * 3.0 + i) * 2.0, 0, 0))
					srv.set_field(ids[i], 2, 50)
			else:
				bandwidth = srv.get_bandwidth_report()
				for i in range(OBJECTS):
					srv.set_field(ids[i], 0, _pos(i))
					srv.set_field(ids[i], 2, 100)
				active_finished = true
				print("LAN_FINAL_STATE_SENT")
		var before := Time.get_ticks_usec()
		var ticks := srv.step_server(dt)
		if ticks > 0 and active_start >= 0 and now >= active_start and not active_finished:
			cpu_samples.append(float(Time.get_ticks_usec() - before) / 1000.0 / float(ticks))
		if active_finished and now >= active_start + 14000:
			break
	cpu_samples.sort()
	var mean := 0.0
	for ms: float in cpu_samples:
		mean += ms
	mean /= maxi(1, cpu_samples.size())
	var p95 := cpu_samples[int((cpu_samples.size() - 1) * 0.95)] if not cpu_samples.is_empty() else -1.0
	var success := active_finished and srv.client_count() == CLIENTS
	print("LAN_SERVER " + JSON.stringify({"ok": success, "clients": srv.client_count(), "bandwidth": bandwidth,
		"cpu_mean_ms": mean, "cpu_p95_ms": p95, "cpu_samples": cpu_samples.size()}))
	peer.close()
	quit(0 if success else 1)

func _client(ip: String, port: int) -> void:
	var peers: Array[ENetMultiplayerPeer] = []
	var clients: Array[Replicator] = []
	for i in range(CLIENTS):
		var peer := ENetMultiplayerPeer.new()
		if peer.create_client(ip, port) != OK:
			push_error("ENet client creation failed")
			quit(2)
			return
		var cli := Replicator.new(false)
		cli.register_type(&"object", _schema())
		cli.bind_multiplayer_peer(peer)
		peers.append(peer)
		clients.append(cli)
	var start := Time.get_ticks_msec()
	var last := start
	var final_seen := -1
	var first_final := -1
	var exact := 0
	var movers_seen := PackedByteArray()
	movers_seen.resize(CLIENTS)
	var min_objects := 0
	while Time.get_ticks_msec() - start < 45000:
		await process_frame
		var now := Time.get_ticks_msec()
		var dt := float(now - last) / 1000.0
		last = now
		for i in range(CLIENTS):
			if peers[i].get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED:
				clients[i].step_client(dt)
				if clients[i].has_object(1):
					if clients[i].get_field_authoritative(1, 2) == 50:
						movers_seen[i] = 1
					if clients[i].get_field_authoritative(1, 2) == 100 and first_final < 0:
						first_final = now
			elif peers[i].get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTING:
				peers[i].poll()
		if first_final >= 0 and final_seen < 0:
			exact = 0
			min_objects = OBJECTS
			for cli: Replicator in clients:
				min_objects = mini(min_objects, cli.client_object_count())
				for nid in range(1, OBJECTS + 1):
					if not cli.has_object(nid):
						continue
					var p: Vector3 = cli.get_field_authoritative(nid, 0)
					var q: Quaternion = cli.get_field_authoritative(nid, 1)
					if p.distance_to(_pos(nid - 1)) < 0.015 and absf(q.dot(Quaternion.IDENTITY)) > 0.99999 and cli.get_field_authoritative(nid, 2) == 100 and cli.get_field_authoritative(nid, 3):
						exact += 1
			if exact == CLIENTS * OBJECTS:
				final_seen = now
				print("LAN_CLIENT_CONVERGED ", exact)
		if final_seen >= 0 and now - final_seen >= 8500:
			break
	var movement_clients := 0
	for observed: int in movers_seen:
		movement_clients += observed
	var success := exact == CLIENTS * OBJECTS and movement_clients == CLIENTS
	print("LAN_CLIENT " + JSON.stringify({"ok": success, "exact": exact,
		"min_objects": min_objects, "movement_clients": movement_clients,
		"final_convergence_after_first_ms": final_seen - first_final}))
	for peer: ENetMultiplayerPeer in peers:
		peer.close()
	quit(0 if success else 1)
