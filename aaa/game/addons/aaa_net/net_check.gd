extends SceneTree
## Headless verification harness for `addons/aaa_net/` (`tests/test_net.py`):
##
##     godot --headless --path game --script res://addons/aaa_net/net_check.gd
##
## Prints one JSON line "BUILD NET {json}".

const BitStream := preload("res://addons/aaa_net/bit_stream.gd")
const NetSim := preload("res://addons/aaa_net/net_sim.gd")
const Replicator := preload("res://addons/aaa_net/replicator.gd")

const BMIN := Vector3(-250.0, -20.0, -250.0)
const BMAX := Vector3(250.0, 80.0, 250.0)
const STEP_M := 0.01
const QUAT_BITS := 10


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var report := {
		"quantisation": _check_quantisation(),
		"priority": _check_priority_order(),
		"jitter_interp": _check_jitter_and_interpolation(),
		"lifecycle": _check_lifecycle(),
		"multiplayer_peer": _check_multiplayer_peer(),
		"scale": _check_scale_acceptance(),
	}
	print("BUILD NET " + JSON.stringify(report))
	await process_frame
	quit(0)


func _std_fields() -> Array[Dictionary]:
	return [
		BitStream.field_pos3(&"pos", BMIN, BMAX, STEP_M, true),
		BitStream.field_quat(&"rot", QUAT_BITS, true),
		BitStream.field_int(&"health", 0, 100),
		BitStream.field_bool(&"active"),
	]


func _check_quantisation() -> Dictionary:
	# 1. Non-byte-aligned bit packing round-trip and overflow guard.
	var ws := BitStream.new(64)
	ws.reset_write(64)
	var samples := [[1, 1], [5, 3], [100, 7], [1371, 11], [98301, 17], [0xDEADBEEF, 32], [0x2A5A5A5A5A5, 46]]
	for pair: Array in samples:
		ws.write_bits(int(pair[0]), int(pair[1]))
	var raw := ws.to_bytes()
	var rs := BitStream.new(64)
	rs.reset_read(raw)
	var bit_ok := not ws.overflow and ws.bits_used() == 117 and raw.size() == 15
	for pair: Array in samples:
		if rs.read_bits(int(pair[1])) != int(pair[0]):
			bit_ok = false
	rs.read_bits(32)  # past end -> must set overflow cleanly
	var overflow_caught := rs.overflow

	# 2. Position grid bit counts and worst-case error bounds (random + exact half-step midpoints).
	var pbits := BitStream.pos3_bits(BMIN, BMAX, STEP_M)
	var rng := RandomNumberGenerator.new()
	rng.seed = 42
	var max_axis_err := 0.0
	var max_3d_err := 0.0
	for i in range(500):
		var p: Vector3
		if i < 20:
			# Exact cell midpoints hit the analytical worst-case error (step/2 per axis).
			var k := float(i * 137 + 5)
			p = BMIN + Vector3((k + 0.5) * STEP_M, (float(i * 17) + 0.5) * STEP_M, (k + 0.5) * STEP_M)
		else:
			p = Vector3(rng.randf_range(BMIN.x, BMAX.x), rng.randf_range(BMIN.y, BMAX.y), rng.randf_range(BMIN.z, BMAX.z))
		var q := BitStream.quantize_pos3(p, BMIN, BMAX, STEP_M)
		var d := BitStream.dequantize_pos3(q, BMIN, STEP_M)
		var diff := (d - p).abs()
		max_axis_err = maxf(max_axis_err, maxf(diff.x, maxf(diff.y, diff.z)))
		max_3d_err = maxf(max_3d_err, d.distance_to(p))

	# 3. Smallest-three quaternion bit count, double-cover canonicalisation, and worst-case angle error.
	var max_quat_err := 0.0
	var double_cover_ok := true
	var worst_candidates: Array[Quaternion] = [
		Quaternion(0.5, 0.5, 0.5, 0.5),
		Quaternion(-0.5, 0.5, -0.5, 0.5),
		Quaternion(0.5, -0.5, 0.5, -0.5),
		Quaternion.IDENTITY,
		Quaternion(Vector3.UP, PI * 0.5),
	]
	for i in range(500):
		var q: Quaternion
		if i < worst_candidates.size():
			q = worst_candidates[i].normalized()
		else:
			var axis := Vector3(rng.randf_range(-1.0, 1.0), rng.randf_range(-1.0, 1.0), rng.randf_range(-1.0, 1.0))
			if axis.length_squared() < 1e-4:
				axis = Vector3.UP
			q = Quaternion(axis.normalized(), rng.randf_range(-PI, PI)).normalized()
		var p_pos := BitStream.quantize_quat(q, QUAT_BITS)
		var p_neg := BitStream.quantize_quat(Quaternion(-q.x, -q.y, -q.z, -q.w), QUAT_BITS)
		if p_pos != p_neg:
			double_cover_ok = false
		var dq := BitStream.dequantize_quat(p_pos, QUAT_BITS)
		var dot := clampf(absf(q.dot(dq)), 0.0, 1.0)
		var ang := 2.0 * acos(dot)
		max_quat_err = maxf(max_quat_err, ang)

	# 4. Int ranges and bools.
	var int_ok := (
		BitStream.bits_for_range(100) == 7
		and BitStream.bits_for_range(60) == 6
		and BitStream.bits_for_range(3) == 2
		and BitStream.bits_for_range(0) == 0
	)
	for v in range(-10, 51):
		if BitStream.dequantize_int(BitStream.quantize_int(v, -10, 50), -10) != v:
			int_ok = false

	return {
		"bit_pack_ok": bit_ok,
		"overflow_caught": overflow_caught,
		"pos3_bits": [pbits.x, pbits.y, pbits.z],
		"pos3_total_bits": pbits.x + pbits.y + pbits.z,
		"pos3_max_axis_err_m": max_axis_err,
		"pos3_max_3d_err_m": max_3d_err,
		"pos3_bound_m": BitStream.pos3_max_error_m(STEP_M),
		"quat_bits": 2 + 3 * QUAT_BITS,
		"quat_max_err_rad": max_quat_err,
		"quat_bound_rad": BitStream.quat_max_error_rad(QUAT_BITS),
		"double_cover_ok": double_cover_ok,
		"int_ok": int_ok,
	}


func _check_priority_order() -> Dictionary:
	# Three objects at fixed distances 0 m, 25 m, 175 m with priority_half_distance_m = 25 m ->
	# exact binary weights 1.0, 0.5, 0.125 (identical in float32 and float64). Changing only `health`
	# (7 bits) makes each update 2 + 16 + 2 + 7 = 27 bits; with 104-bit header, budget 18 B (144 bits)
	# fits exactly 1 update/tick (131 <= 144 < 158).
	var sim := NetSim.new(101)
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var fields: Array[Dictionary] = [
		BitStream.field_pos3(&"pos", BMIN, BMAX, STEP_M, false),
		BitStream.field_int(&"health", 0, 100),
	]
	srv.register_type(&"p", fields)
	cli.register_type(&"p", fields)
	srv.bind_sim(sim, 1)
	cli.bind_sim(sim, 2)
	srv.relevance_radius_m = 0.0
	srv.priority_half_distance_m = 25.0
	srv.add_client(2, Vector3.ZERO)

	var id_near := srv.spawn_object(0, Vector3(0.0, 0.0, 0.0))
	var id_mid := srv.spawn_object(0, Vector3(25.0, 0.0, 0.0))
	var id_far := srv.spawn_object(0, Vector3(175.0, 0.0, 0.0))
	for _t in range(4):
		srv.tick_server_once()
		sim.step(0.05)
		cli.step_client(0.05)
		sim.step(0.05)

	srv.bytes_per_tick_budget = 18
	var counts := {id_near: 0, id_mid: 0, id_far: 0}
	var prev_h := {
		id_near: int(cli.get_field_authoritative(id_near, 1)),
		id_mid: int(cli.get_field_authoritative(id_mid, 1)),
		id_far: int(cli.get_field_authoritative(id_far, 1)),
	}
	for t in range(1, 61):
		var h := t % 101
		srv.set_field(id_near, 1, h)
		srv.set_field(id_mid, 1, h)
		srv.set_field(id_far, 1, h)
		srv.tick_server_once()
		sim.step(0.05)
		cli.step_client(0.05)
		sim.step(0.05)
		for nid: int in [id_near, id_mid, id_far]:
			var cur := int(cli.get_field_authoritative(nid, 1))
			if cur != int(prev_h[nid]):
				counts[nid] = int(counts[nid]) + 1
				prev_h[nid] = cur

	return {"near": counts[id_near], "mid": counts[id_mid], "far": counts[id_far], "ticks": 60}


func _check_jitter_and_interpolation() -> Dictionary:
	var sim := NetSim.new(202)
	sim.latency_ms = 20.0
	sim.jitter_ms = 0.0
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var fields := _std_fields()
	srv.register_type(&"runner", fields)
	cli.register_type(&"runner", fields)
	srv.bind_sim(sim, 1)
	cli.bind_sim(sim, 2)
	srv.add_client(2, Vector3.ZERO)
	var nid := srv.spawn_object(0, Vector3.ZERO)

	var srv_t := 0.0
	var speed := 10.0
	var dt_sub := 0.01  # 100 Hz client render vs 20 Hz server snapshots
	var max_interp_err := 0.0
	var backwards_steps := 0
	var prev_x := -1.0

	# Phase A: 0 ms jitter (3.0 s) — measure interpolation smoothness & baseline buffer delay.
	for step_i in range(300):
		if step_i % 5 == 0:
			srv_t += 0.05
			srv.set_field(nid, 0, Vector3(speed * srv_t, 0.0, 0.0))
			srv.set_field(nid, 1, Quaternion(Vector3.UP, srv_t))
			srv.tick_server_once()
		sim.step(dt_sub)
		cli.step_client(dt_sub)
		if step_i >= 50 and cli.has_object(nid):
			var p: Vector3 = cli.get_field_interpolated(nid, 0)
			var expected_x := speed * cli.render_time_sec
			max_interp_err = maxf(max_interp_err, absf(p.x - expected_x))
			if prev_x >= 0.0 and p.x < prev_x - 1e-4:
				backwards_steps += 1
			prev_x = p.x
	var delay_low_ms := cli.buffer_delay_sec * 1000.0

	# Phase B: high jitter (80 ms +/- 40 ms, 4.0 s) — buffer must expand automatically.
	sim.latency_ms = 80.0
	sim.jitter_ms = 40.0
	for step_i in range(400):
		if step_i % 5 == 0:
			srv_t += 0.05
			srv.set_field(nid, 0, Vector3(minf(240.0, speed * srv_t), 0.0, 0.0))
			srv.tick_server_once()
		sim.step(dt_sub)
		cli.step_client(dt_sub)
	var delay_high_ms := cli.buffer_delay_sec * 1000.0

	# Phase C: jitter returns to 0 ms (5.0 s) — buffer must shrink back down smoothly.
	sim.latency_ms = 20.0
	sim.jitter_ms = 0.0
	for step_i in range(500):
		if step_i % 5 == 0:
			srv_t += 0.05
			srv.set_field(nid, 0, Vector3(240.0 - float(step_i % 20) * 0.1, 0.0, 0.0))
			srv.tick_server_once()
		sim.step(dt_sub)
		cli.step_client(dt_sub)
	var delay_recovered_ms := cli.buffer_delay_sec * 1000.0

	return {
		"max_interp_err_m": max_interp_err,
		"backwards_steps": backwards_steps,
		"delay_low_ms": delay_low_ms,
		"delay_high_ms": delay_high_ms,
		"delay_recovered_ms": delay_recovered_ms,
	}


func _check_lifecycle() -> Dictionary:
	# 1. Entering / leaving distance relevance with hysteresis + re-entry.
	var sim := NetSim.new(303)
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var fields := _std_fields()
	srv.register_type(&"item", fields)
	cli.register_type(&"item", fields)
	srv.bind_sim(sim, 1)
	cli.bind_sim(sim, 2)
	srv.relevance_radius_m = 50.0
	srv.leave_radius_m = 60.0
	srv.add_client(2, Vector3.ZERO)

	var ev := {"entered": 0, "left": 0, "destroyed": 0}
	cli.object_entered.connect(func(_id: int, _t: int) -> void: ev["entered"] = int(ev["entered"]) + 1)
	cli.object_left.connect(func(_id: int, _t: int) -> void: ev["left"] = int(ev["left"]) + 1)
	cli.object_destroyed.connect(func(_id: int, _t: int) -> void: ev["destroyed"] = int(ev["destroyed"]) + 1)

	var oid := srv.spawn_object(0, Vector3(80.0, 0.0, 0.0))
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var outside_absent := not cli.has_object(oid)

	srv.set_field(oid, 0, Vector3(45.0, 0.0, 0.0))  # enter (< 50 m)
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var entered_ok := cli.has_object(oid) and ev["entered"] == 1

	srv.set_field(oid, 0, Vector3(55.0, 0.0, 0.0))  # hysteresis band (50..60 m): must stay
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var hysteresis_held := cli.has_object(oid) and ev["left"] == 0

	srv.set_field(oid, 0, Vector3(65.0, 0.0, 0.0))  # leave (> 60 m)
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var left_ok := not cli.has_object(oid) and ev["left"] == 1

	srv.set_field(oid, 0, Vector3(30.0, 2.0, 0.0))  # re-enter
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var reentered_ok := (
		cli.has_object(oid)
		and ev["entered"] == 2
		and (cli.get_field_authoritative(oid, 0) as Vector3).distance_to(Vector3(30.0, 2.0, 0.0)) < 0.02
	)

	# 2. Callback relevance: hide odd net_ids from client 2, allow all for client 3.
	var sim_cb := NetSim.new(304)
	var srv_cb := Replicator.new(true)
	var c2 := Replicator.new(false)
	var c3 := Replicator.new(false)
	for r: Replicator in [srv_cb, c2, c3]:
		r.register_type(&"item", fields)
	srv_cb.bind_sim(sim_cb, 1)
	c2.bind_sim(sim_cb, 2)
	c3.bind_sim(sim_cb, 3)
	srv_cb.relevance_callback = func(peer_id: int, net_id: int) -> bool:
		return peer_id != 2 or (net_id % 2) == 0
	srv_cb.add_client(2, Vector3.ZERO)
	srv_cb.add_client(3, Vector3.ZERO)
	for i in range(10):
		srv_cb.spawn_object(0, Vector3(float(i), 0.0, 0.0))
	for _t in range(10):
		srv_cb.tick_server_once(); sim_cb.step(0.05); c2.step_client(0.05); c3.step_client(0.05); sim_cb.step(0.05)
	var cb_ok := c2.client_object_count() == 5 and c3.client_object_count() == 10

	# 3. Late joiner + destruction never lost under 30% packet loss + jitter + duplicates.
	var sim_lj := NetSim.new(305)
	sim_lj.latency_ms = 80.0
	sim_lj.jitter_ms = 25.0
	sim_lj.loss_rate = 0.30
	sim_lj.duplicate_rate = 0.10
	var srv_lj := Replicator.new(true)
	var early := Replicator.new(false)
	var late := Replicator.new(false)
	for r: Replicator in [srv_lj, early, late]:
		r.register_type(&"item", fields)
	srv_lj.bytes_per_tick_budget = 256
	srv_lj.bind_sim(sim_lj, 1)
	early.bind_sim(sim_lj, 2)
	srv_lj.add_client(2, Vector3.ZERO)
	var ids: Array[int] = []
	for i in range(60):
		var nid := srv_lj.spawn_object(0, Vector3(float(i) - 30.0, 1.0, 0.0))
		srv_lj.set_field(nid, 2, i)
		ids.append(nid)
	for _t in range(50):
		srv_lj.tick_server_once(); sim_lj.step(0.05); early.step_client(0.05)
	# Client 3 joins late!
	late.bind_sim(sim_lj, 3)
	srv_lj.add_client(3, Vector3.ZERO)
	for _t in range(80):
		srv_lj.tick_server_once(); sim_lj.step(0.05); early.step_client(0.05); late.step_client(0.05)
	var late_joined_all := late.client_object_count() == 60

	# Destroy 25 objects under 30% loss and verify destruction is never lost on either client.
	var dcount := {"early": 0, "late": 0}
	early.object_destroyed.connect(func(_id: int, _t: int) -> void: dcount["early"] = int(dcount["early"]) + 1)
	late.object_destroyed.connect(func(_id: int, _t: int) -> void: dcount["late"] = int(dcount["late"]) + 1)
	for i in range(25):
		srv_lj.destroy_object(ids[i])
	for _t in range(80):
		srv_lj.tick_server_once(); sim_lj.step(0.05); early.step_client(0.05); late.step_client(0.05)
	var destroy_exact := (
		int(dcount["early"]) == 25
		and int(dcount["late"]) == 25
		and early.client_object_count() == 35
		and late.client_object_count() == 35
	)

	# 4. Malformed / truncated packet handling.
	sim_lj.loss_rate = 0.0
	sim_lj.latency_ms = 0.0
	sim_lj.jitter_ms = 0.0
	var before_mal := late.malformed_packets
	sim_lj.send(1, 3, PackedByteArray([1, 2, 3, 4]))  # truncated header
	sim_lj.step(0.05)
	late.step_client(0.05)
	var malformed_caught := late.malformed_packets == before_mal + 1

	return {
		"outside_absent": outside_absent,
		"entered_ok": entered_ok,
		"hysteresis_held": hysteresis_held,
		"left_ok": left_ok,
		"reentered_ok": reentered_ok,
		"callback_ok": cb_ok,
		"late_joined_all": late_joined_all,
		"destroy_exact": destroy_exact,
		"malformed_caught": malformed_caught,
		"sim_dropped": sim_lj.dropped_count,
		"sim_reordered": sim_lj.reordered_count,
		"sim_duplicated": sim_lj.duplicated_count,
	}


func _check_multiplayer_peer() -> Dictionary:
	var sim := NetSim.new(404)
	sim.latency_ms = 50.0
	sim.jitter_ms = 15.0
	sim.loss_rate = 0.10
	sim.duplicate_rate = 0.05
	var srv_peer := sim.create_peer(1)
	var cli_peer := sim.create_peer(2)
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var fields := _std_fields()
	srv.register_type(&"unit", fields)
	cli.register_type(&"unit", fields)
	srv.bind_multiplayer_peer(srv_peer, 2)
	cli.bind_multiplayer_peer(cli_peer, 2)
	srv_peer.peer_connected.emit(2)

	var ids: Array[int] = []
	for i in range(20):
		ids.append(srv.spawn_object(0, Vector3(float(i), 0.0, 0.0)))
	for t in range(40):
		for i in range(20):
			srv.set_field(ids[i], 0, Vector3(float(i) + float(t) * 0.2, 0.5, -float(t) * 0.1))
			srv.set_field(ids[i], 2, (i + t) % 101)
		srv.tick_server_once()
		sim.step(0.05)
		cli.step_client(0.05)
	for _t in range(40):
		srv.tick_server_once()
		sim.step(0.05)
		cli.step_client(0.05)
	var matched := 0
	for nid: int in ids:
		if cli.has_object(nid):
			var sp: Vector3 = srv.get_server_field_quantised(nid, 0)
			var cp: Vector3 = cli.get_field_interpolated(nid, 0)
			var sh: int = srv.get_server_field_quantised(nid, 2)
			var ch: int = cli.get_field_authoritative(nid, 2)
			if sp.distance_to(cp) < 1e-4 and sh == ch:
				matched += 1
	var mode_ok := srv_peer.transfer_mode == MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	var chan_ok := srv_peer.transfer_channel == 2
	srv_peer.peer_disconnected.emit(2)
	return {"matched": matched, "total": ids.size(), "mode_ok": mode_ok, "chan_ok": chan_ok}


func _check_scale_acceptance() -> Dictionary:
	# Acceptance load: 8 clients, 1,000 objects (200 moving, 800 static), 20 Hz, 320 B/tick (< 64 kbit/s),
	# 10% packet loss, 100 ms +/- 25 ms jittered latency, 5% duplicates.
	var mem_before := OS.get_static_memory_usage()
	var sim := NetSim.new(2026)
	sim.latency_ms = 100.0
	sim.jitter_ms = 25.0
	sim.loss_rate = 0.10
	sim.duplicate_rate = 0.05

	var srv := Replicator.new(true)
	srv.tick_rate_hz = 20.0
	srv.bytes_per_tick_budget = 320
	srv.relevance_radius_m = 400.0
	var fields := _std_fields()
	var t_mover := srv.register_type(&"mover", fields)
	var t_prop := srv.register_type(&"prop", fields)
	srv.reserve(1024)
	srv.bind_sim(sim, 1)

	var clients: Array[Replicator] = []
	for c_idx in range(8):
		var pid := c_idx + 2
		var cli := Replicator.new(false)
		cli.tick_rate_hz = 20.0
		cli.register_type(&"mover", fields)
		cli.register_type(&"prop", fields)
		cli.bind_sim(sim, pid)
		var ang := TAU * float(c_idx) / 8.0
		srv.add_client(pid, Vector3(cos(ang) * 45.0, 0.0, sin(ang) * 45.0))
		clients.append(cli)

	var rng := RandomNumberGenerator.new()
	rng.seed = 9001
	var mover_ids: Array[int] = []
	var all_ids: Array[int] = []
	var mover_phase := PackedFloat32Array()
	var mover_base: Array[Vector3] = []
	for i in range(1000):
		var p := Vector3(rng.randf_range(-140.0, 140.0), rng.randf_range(0.0, 10.0), rng.randf_range(-140.0, 140.0))
		var tid := t_mover if i < 200 else t_prop
		var nid := srv.spawn_object(tid, p)
		srv.set_field(nid, 1, Quaternion(Vector3.UP, rng.randf_range(-PI, PI)))
		srv.set_field(nid, 2, i % 101)
		srv.set_field(nid, 3, (i % 2) == 0)
		all_ids.append(nid)
		if i < 200:
			mover_ids.append(nid)
			mover_phase.append(rng.randf_range(0.0, TAU))
			mover_base.append(p)

	# Warm up: stream initial 1,000 objects to all 8 clients under 10% loss + jitter.
	for _t in range(100):
		srv.tick_server_once()
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)

	srv.reset_bandwidth_stats()
	var mem_after_setup := OS.get_static_memory_usage()

	# Steady-state active load: 80 ticks (4.0 s) with 200 objects moving every tick.
	var tick_ms: Array[float] = []
	for t in range(80):
		var time_s := float(t) * 0.05
		for i in range(200):
			var nid := mover_ids[i]
			var ph := mover_phase[i] + time_s * 1.4
			var bp := mover_base[i]
			var np := Vector3(
				clampf(bp.x + cos(ph) * 8.0, -240.0, 240.0),
				bp.y,
				clampf(bp.z + sin(ph) * 8.0, -240.0, 240.0),
			)
			srv.set_field(nid, 0, np)
			srv.set_field(nid, 1, Quaternion(Vector3.UP, ph))
			if (i + t) % 25 == 0:
				srv.set_field(nid, 2, (i + t) % 101)
				srv.set_field(nid, 3, ((i + t) % 2) == 0)
		var t0 := Time.get_ticks_usec()
		srv.tick_server_once()
		tick_ms.append(float(Time.get_ticks_usec() - t0) * 0.001)
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)

	var mem_after_steady := OS.get_static_memory_usage()
	var bw := srv.get_bandwidth_report()

	# Movement stops: drain under 10% loss + 100 ms +/- 25 ms jitter + 5% duplicates.
	for _t in range(120):
		srv.tick_server_once()
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)

	# Verify exact convergence across all 8 clients x 1,000 objects (authoritative & interpolated).
	var total_pairs := 8 * all_ids.size()
	var exact_auth := 0
	var exact_interp := 0
	var max_pos_err := 0.0
	var max_rot_err := 0.0
	for cli: Replicator in clients:
		for nid: int in all_ids:
			if not cli.has_object(nid):
				continue
			var sp: Vector3 = srv.get_server_field_quantised(nid, 0)
			var sq: Quaternion = srv.get_server_field_quantised(nid, 1)
			var sh: int = srv.get_server_field_quantised(nid, 2)
			var sa: bool = srv.get_server_field_quantised(nid, 3)

			var ap: Vector3 = cli.get_field_authoritative(nid, 0)
			var aq: Quaternion = cli.get_field_authoritative(nid, 1)
			var ah: int = cli.get_field_authoritative(nid, 2)
			var aa: bool = cli.get_field_authoritative(nid, 3)
			if ap.distance_to(sp) < 1e-4 and absf(aq.dot(sq)) > 0.99999 and ah == sh and aa == sa:
				exact_auth += 1

			var ip: Vector3 = cli.get_field_interpolated(nid, 0)
			var iq: Quaternion = cli.get_field_interpolated(nid, 1)
			var perr := ip.distance_to(sp)
			var rerr := 2.0 * acos(clampf(absf(iq.dot(sq)), 0.0, 1.0))
			max_pos_err = maxf(max_pos_err, perr)
			max_rot_err = maxf(max_rot_err, rerr)
			if perr < 1e-4 and rerr < 1e-3 and ah == sh and aa == sa:
				exact_interp += 1

	tick_ms.sort()
	var sum_ms := 0.0
	for v in tick_ms:
		sum_ms += v
	var mean_ms := sum_ms / float(tick_ms.size())
	var p95_ms := tick_ms[int(floor(float(tick_ms.size() - 1) * 0.95))]
	var max_ms := tick_ms[tick_ms.size() - 1]
	var dup_ignored := 0
	var mal_total := 0
	for cli: Replicator in clients:
		dup_ignored += cli.duplicates_ignored
		mal_total += cli.malformed_packets

	return {
		"clients": clients.size(),
		"objects": all_ids.size(),
		"movers": mover_ids.size(),
		"total_pairs": total_pairs,
		"exact_auth": exact_auth,
		"exact_interp": exact_interp,
		"max_pos_err_m": max_pos_err,
		"max_rot_err_rad": max_rot_err,
		"server_tick_ms": {"mean": mean_ms, "p95": p95_ms, "max": max_ms},
		"memory_mb": {
			"footprint": float(mem_after_setup - mem_before) / (1024.0 * 1024.0),
			"steady_delta": float(mem_after_steady - mem_after_setup) / (1024.0 * 1024.0),
		},
		"sim": {
			"sent": sim.sent_count,
			"dropped": sim.dropped_count,
			"duplicated": sim.duplicated_count,
			"reordered": sim.reordered_count,
			"delivered": sim.delivered_count,
			"client_duplicates_ignored": dup_ignored,
			"malformed_packets": mal_total,
		},
		"bandwidth": bw,
	}
