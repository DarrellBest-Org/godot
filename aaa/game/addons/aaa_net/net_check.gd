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
	var args := OS.get_cmdline_user_args()
	if not args.is_empty():
		_run_refusal_mode(args[0])
		await process_frame
		quit(0)
		return
	var report := {
		"quantisation": _check_quantisation(),
		"priority": _check_priority_order(),
		"bandwidth_peak": _check_bandwidth_peak(),
		"jitter_interp": _check_jitter_and_interpolation(),
		"lifecycle": _check_lifecycle(),
		"leave_reenter_ack": _check_leave_reenter_delayed_ack(),
		"seq_wrap_and_id": _check_seq_wrap_and_id_reuse(),
		"malformed_clamp": _check_malformed_and_clamping(),
		"schema_limits": _check_schema_limits(),
		"multiplayer_peer": _check_multiplayer_peer(),
		"scale": _check_scale_acceptance(),
	}
	print("BUILD NET " + JSON.stringify(report))
	await process_frame
	quit(0)


func _run_refusal_mode(mode: String) -> void:
	var srv := Replicator.new(true)
	if mode == "bad_empty":
		var r := srv.register_type(&"empty", [])
		print("BUILD NETREFUSE %d" % r)
	elif mode == "bad_fields":
		var too_many: Array[Dictionary] = []
		for i in range(57):
			too_many.append(BitStream.field_bool(StringName("b%d" % i)))
		var r := srv.register_type(&"big", too_many)
		print("BUILD NETREFUSE %d" % r)
	elif mode == "bad_oversized":
		var wide_fields: Array[Dictionary] = []
		for i in range(36):
			wide_fields.append(BitStream.field_int(StringName("f%d" % i), 0, 15))
		var sim := NetSim.new(310)
		var tid := srv.register_type(&"wide", wide_fields)
		srv.bytes_per_tick_budget = 20  # smaller than 35 B OP_SPAWN
		srv.bind_sim(sim, 1)
		srv.add_client(2, Vector3.ZERO)
		srv.spawn_object(tid, Vector3.ZERO)
		srv.tick_server_once()
		print("BUILD NETREFUSE %d" % srv.oversized_entries)


func _std_fields() -> Array[Dictionary]:
	return [
		BitStream.field_pos3(&"pos", BMIN, BMAX, STEP_M, true),
		BitStream.field_quat(&"rot", QUAT_BITS, true),
		BitStream.field_int(&"health", 0, 100),
		BitStream.field_bool(&"active"),
	]


func _check_bandwidth_peak() -> Dictionary:
	var sim := NetSim.new(812)
	var srv := Replicator.new(true)
	srv.history_ticks = 1
	srv.relevance_radius_m = 10.0
	var tid := srv.register_type(&"body", _std_fields())
	srv.bind_sim(sim, 1)
	sim.add_peer(2)
	sim.add_peer(3)
	srv.add_client(2, Vector3.ZERO)
	srv.add_client(3, Vector3(100.0, 0.0, 0.0))
	srv.spawn_object(tid, Vector3.ZERO)
	srv.tick_server_once()
	sim.step(0.05)
	var sent_bits := sim.pop_packet(2).size() * 8
	# Remove all traffic afterwards, including from the history ring.
	srv.tick_server_once()
	sim.step(0.05)
	var peak := float(sent_bits) * srv.tick_rate_hz / 1000.0
	var before := srv.get_bandwidth_report()
	srv.reset_bandwidth_stats()
	var after := srv.get_bandwidth_report()
	return {"expected_peak": peak, "report": before, "reset": after}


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
			var k := float(i * 137 + 5)
			p = BMIN + Vector3((k + 0.5) * STEP_M, (float(i * 17) + 0.5) * STEP_M, (k + 0.5) * STEP_M)
		else:
			p = Vector3(rng.randf_range(BMIN.x, BMAX.x), rng.randf_range(BMIN.y, BMAX.y), rng.randf_range(BMIN.z, BMAX.z))
		var q := BitStream.quantize_pos3(p, BMIN, BMAX, STEP_M)
		var d := BitStream.dequantize_pos3(q, BMIN, STEP_M, BMAX)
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
		if BitStream.dequantize_int(BitStream.quantize_int(v, -10, 50), -10, 50) != v:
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

	srv.set_field(oid, 0, Vector3(45.0, 0.0, 0.0))
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var entered_ok: bool = cli.has_object(oid) and int(ev["entered"]) == 1

	srv.set_field(oid, 0, Vector3(55.0, 0.0, 0.0))  # hysteresis band (50..60 m)
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var hysteresis_held: bool = cli.has_object(oid) and int(ev["left"]) == 0

	srv.set_field(oid, 0, Vector3(65.0, 0.0, 0.0))
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var left_ok: bool = not cli.has_object(oid) and int(ev["left"]) == 1

	srv.set_field(oid, 0, Vector3(30.0, 2.0, 0.0))
	for _t in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var reentered_ok: bool = (
		cli.has_object(oid)
		and int(ev["entered"]) == 2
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

	# 3. Late joiner + destruction never lost under 30% packet loss + jitter (> tick_dt/2) + duplicates.
	var sim_lj := NetSim.new(305)
	sim_lj.latency_ms = 80.0
	sim_lj.jitter_ms = 35.0  # 2 * 35 ms = 70 ms > 50 ms tick_dt -> genuine packet reordering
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
	var t_lim := 0
	while early.client_object_count() < 60 and t_lim < 200:
		srv_lj.tick_server_once(); sim_lj.step(0.05); early.step_client(0.05)
		t_lim += 1
	late.bind_sim(sim_lj, 3)
	srv_lj.add_client(3, Vector3.ZERO)
	t_lim = 0
	while late.client_object_count() < 60 and t_lim < 200:
		srv_lj.tick_server_once(); sim_lj.step(0.05); early.step_client(0.05); late.step_client(0.05)
		t_lim += 1
	var late_joined_all := late.client_object_count() == 60

	var dcount := {"early": 0, "late": 0}
	early.object_destroyed.connect(func(_id: int, _t: int) -> void: dcount["early"] = int(dcount["early"]) + 1)
	late.object_destroyed.connect(func(_id: int, _t: int) -> void: dcount["late"] = int(dcount["late"]) + 1)
	for i in range(25):
		srv_lj.destroy_object(ids[i])
	t_lim = 0
	while (early.client_object_count() > 35 or late.client_object_count() > 35) and t_lim < 200:
		srv_lj.tick_server_once(); sim_lj.step(0.05); early.step_client(0.05); late.step_client(0.05)
		t_lim += 1
	var destroy_exact := (
		int(dcount["early"]) == 25
		and int(dcount["late"]) == 25
		and early.client_object_count() == 35
		and late.client_object_count() == 35
	)

	return {
		"outside_absent": outside_absent,
		"entered_ok": entered_ok,
		"hysteresis_held": hysteresis_held,
		"left_ok": left_ok,
		"reentered_ok": reentered_ok,
		"callback_ok": cb_ok,
		"late_joined_all": late_joined_all,
		"destroy_exact": destroy_exact,
		"sim_dropped": sim_lj.dropped_count,
		"sim_reordered": sim_lj.reordered_count,
		"sim_duplicated": sim_lj.duplicated_count,
	}


func _check_leave_reenter_delayed_ack() -> Dictionary:
	# Reproduces Finding 2: enter (seq 0) -> leave (seq 1) -> re-enter BEFORE ACKs for seq 0 & 1
	# arrive in one ACK bundle. Old code marked the re-entered spawn as ACKed from stale seq 0 and
	# left the object permanently invisible on the client.
	var sim := NetSim.new(306)
	sim.latency_ms = 120.0
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var fields := _std_fields()
	srv.register_type(&"item", fields)
	cli.register_type(&"item", fields)
	srv.bind_sim(sim, 1)
	cli.bind_sim(sim, 2)
	srv.relevance_radius_m = 50.0
	srv.leave_radius_m = 55.0
	srv.add_client(2, Vector3.ZERO)

	# Tick 1: enters relevance -> sends OP_SPAWN (seq 0).
	var oid := srv.spawn_object(0, Vector3(10.0, 0.0, 0.0))
	srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05)
	# Tick 2: leaves relevance -> sends OP_DESPAWN (seq 1) while seq 0 is still in flight.
	srv.set_field(oid, 0, Vector3(80.0, 0.0, 0.0))
	srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05)
	# Tick 3: re-enters relevance before client ACKs reach server, AND the initial re-spawn (seq 2)
	# is dropped in transit. When the bundled ACK(1, bits=0b1) for seq 0 and seq 1 arrives, the old
	# code mistakenly marked the new spawn cycle as ACKed from stale seq 0 and never resent OP_SPAWN,
	# leaving the object permanently invisible on the client.
	srv.set_field(oid, 0, Vector3(12.0, 3.0, 0.0))
	srv.set_field(oid, 2, 77)
	sim.loss_rate = 1.0
	srv.tick_server_once()  # seq 2 OP_SPAWN dropped
	sim.loss_rate = 0.0
	sim.step(0.05); cli.step_client(0.05)
	for _t in range(25):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05)
	var present := cli.has_object(oid)
	var pos_ok := present and (cli.get_field_authoritative(oid, 0) as Vector3).distance_to(Vector3(12.0, 3.0, 0.0)) < 0.02
	var hp_ok := present and int(cli.get_field_authoritative(oid, 2)) == 77
	return {"present": present, "pos_ok": pos_ok, "hp_ok": hp_ok}


func _check_seq_wrap_and_id_reuse() -> Dictionary:
	# Reproduces Finding 3:
	# 1. Static object spawned at seq 0 must still update and destroy cleanly after > 32,768 packets.
	var sim := NetSim.new(307)
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var fields: Array[Dictionary] = [
		BitStream.field_pos3(&"pos", BMIN, BMAX, STEP_M, false),
		BitStream.field_int(&"health", 0, 100),
	]
	srv.register_type(&"unit", fields)
	cli.register_type(&"unit", fields)
	srv.bind_sim(sim, 1)
	cli.bind_sim(sim, 2)
	srv.relevance_radius_m = 0.0
	srv.add_client(2, Vector3.ZERO)

	var id_static := srv.spawn_object(0, Vector3(5.0, 0.0, 0.0))
	srv.set_field(id_static, 1, 10)
	var id_beat := srv.spawn_object(0, Vector3(1.0, 0.0, 0.0))
	for _i in range(3):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)

	# Advance past the 16-bit half-window (32,768) with genuine wire packets.
	for t in range(33000):
		srv.set_field(id_beat, 1, (t % 100) + 1)
		srv.tick_server_once()
		sim.step(0.05)
		cli.step_client(0.05)

	# Now update the static object that has been untouched for 33,000 packets.
	srv.set_field(id_static, 0, Vector3(42.0, 4.0, -8.0))
	srv.set_field(id_static, 1, 88)
	for _i in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var updated_after_wrap := (
		cli.has_object(id_static)
		and (cli.get_field_authoritative(id_static, 0) as Vector3).distance_to(Vector3(42.0, 4.0, -8.0)) < 0.02
		and int(cli.get_field_authoritative(id_static, 1)) == 88
	)

	# Destroy the static object after the wrap; must emit object_destroyed and disappear.
	var d_flag := {"destroyed": false}
	cli.object_destroyed.connect(func(nid: int, _t: int) -> void:
		if nid == id_static:
			d_flag["destroyed"] = true
	)
	srv.destroy_object(id_static)
	for _i in range(5):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var destroyed_after_wrap := bool(d_flag["destroyed"]) and not cli.has_object(id_static)

	# 2. Client tombstone pruning: spawn & destroy 200 transient objects over 200 ticks.
	for _i in range(200):
		var tmp := srv.spawn_object(0, Vector3.ZERO)
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
		srv.destroy_object(tmp)
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var tombstones_bounded := cli.client_tombstone_count() < 160

	# 3. net_id wraparound must never overwrite an existing live object's net_id.
	var srv_id := Replicator.new(true)
	srv_id.register_type(&"unit", fields)
	var live_id := srv_id.spawn_object(0, Vector3(11.0, 2.0, 3.0))
	srv_id.set_field(live_id, 1, 99)
	for _i in range(65535):
		var tr := srv_id.spawn_object(0, Vector3.ZERO)
		srv_id.destroy_object(tr)
	var wrapped_id := srv_id.spawn_object(0, Vector3(99.0, 0.0, 0.0))
	var live_intact := (
		wrapped_id != live_id
		and wrapped_id > 0
		and int(srv_id.get_server_field_quantised(live_id, 1)) == 99
		and (srv_id.get_server_field_quantised(live_id, 0) as Vector3).distance_to(Vector3(11.0, 2.0, 3.0)) < 0.02
	)

	return {
		"updated_after_wrap": updated_after_wrap,
		"destroyed_after_wrap": destroyed_after_wrap,
		"tombstones_bounded": tombstones_bounded,
		"tombstone_count": cli.client_tombstone_count(),
		"live_intact": live_intact,
	}


func _check_malformed_and_clamping() -> Dictionary:
	# Reproduces Finding 4:
	# 1. Mid-body truncated packet must be rejected atomically (no partial spawn, no ACK of seq 0).
	var sim := NetSim.new(308)
	var cli := Replicator.new(false)
	var fields := _std_fields()
	cli.register_type(&"item", fields)
	cli.bind_sim(sim, 2)
	sim.add_peer(1)

	var ws := BitStream.new(128)
	ws.reset_write(128)
	ws.write_bits(Replicator.PKT_SNAPSHOT, 8)
	ws.write_bits(0, 16)  # seq 0
	ws.write_bits(0, 16)
	ws.write_bits(0, 32)
	ws.write_bits(1, 32)
	# Entry 1: valid OP_SPAWN for net_id 10
	ws.write_bits(Replicator.OP_SPAWN, 2)
	ws.write_bits(10, 16)
	ws.write_bits(0, 8)
	ws.write_bits(25000, 16); ws.write_bits(2000, 14); ws.write_bits(25000, 16)
	ws.write_bits(BitStream.quantize_quat(Quaternion.IDENTITY, QUAT_BITS), 32)
	ws.write_bits(50, 7)
	ws.write_bits(1, 1)
	# Entry 2: truncated OP_SPAWN for net_id 11 (cuts off after only 12 bits of pos3)
	ws.write_bits(Replicator.OP_SPAWN, 2)
	ws.write_bits(11, 16)
	ws.write_bits(0, 8)
	ws.write_bits(123, 12)
	sim.send(1, 2, ws.to_bytes())
	sim.step(0.05)
	cli.step_client(0.05)
	sim.step(0.05)
	var rejected_atomically := (
		cli.malformed_packets == 1
		and not cli.has_object(10)
		and not cli.has_object(11)
		and sim.get_available_packet_count(1) == 0  # seq 0 was NOT ACKed
	)

	# 2. Sending a valid packet with the SAME seq 0 and out-of-range raw quantised bits:
	#    pos3=(65535, 16383, 65535) > max_q=(50000, 10000, 50000), health=127 > 100.
	#    Must be accepted (proving seq 0 was never recorded) AND clamped strictly to schema bounds.
	ws.reset_write(128)
	ws.write_bits(Replicator.PKT_SNAPSHOT, 8)
	ws.write_bits(0, 16)
	ws.write_bits(0, 16)
	ws.write_bits(0, 32)
	ws.write_bits(2, 32)
	ws.write_bits(Replicator.OP_SPAWN, 2)
	ws.write_bits(10, 16)
	ws.write_bits(0, 8)
	ws.write_bits(65535, 16); ws.write_bits(16383, 14); ws.write_bits(65535, 16)
	ws.write_bits(BitStream.quantize_quat(Quaternion.IDENTITY, QUAT_BITS), 32)
	ws.write_bits(127, 7)
	ws.write_bits(1, 1)
	sim.send(1, 2, ws.to_bytes())
	sim.step(0.05)
	cli.step_client(0.05)
	var accepted_valid := cli.has_object(10)
	var pos_clamped := false
	var hp_clamped := false
	if accepted_valid:
		var p: Vector3 = cli.get_field_authoritative(10, 0)
		pos_clamped = (
			p.x <= BMAX.x + 1e-5 and p.y <= BMAX.y + 1e-5 and p.z <= BMAX.z + 1e-5
			and is_equal_approx(p.x, BMAX.x) and is_equal_approx(p.y, BMAX.y) and is_equal_approx(p.z, BMAX.z)
		)
		hp_clamped = int(cli.get_field_authoritative(10, 2)) == 100
	return {
		"rejected_atomically": rejected_atomically,
		"accepted_valid": accepted_valid,
		"pos_clamped": pos_clamped,
		"hp_clamped": hp_clamped,
	}


func _check_schema_limits() -> Dictionary:
	# Reproduces Finding 6:
	# 1. Schema with 36 fields (> 31, <= 56) must replicate field index 35 without 32-bit mask overflow.
	var sim := NetSim.new(309)
	var srv := Replicator.new(true)
	var cli := Replicator.new(false)
	var wide_fields: Array[Dictionary] = []
	for i in range(36):
		wide_fields.append(BitStream.field_int(StringName("f%d" % i), 0, 15))
	var tid := srv.register_type(&"wide", wide_fields)
	cli.register_type(&"wide", wide_fields)
	srv.bind_sim(sim, 1)
	cli.bind_sim(sim, 2)
	srv.add_client(2, Vector3.ZERO)
	var nid := srv.spawn_object(tid, Vector3.ZERO)
	for _t in range(4):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	srv.set_field(nid, 35, 13)
	for _t in range(4):
		srv.tick_server_once(); sim.step(0.05); cli.step_client(0.05); sim.step(0.05)
	var wide_field35_ok := cli.has_object(nid) and int(cli.get_field_authoritative(nid, 35)) == 13
	var min_b := srv.min_budget_bytes_for_type(tid)  # (104 + 26 + 36*4) / 8 = 274/8 = 35 B
	return {"wide_field35_ok": wide_field35_ok, "min_budget_bytes": min_b}


func _check_multiplayer_peer() -> Dictionary:
	var sim := NetSim.new(404)
	sim.latency_ms = 50.0
	sim.jitter_ms = 15.0
	sim.loss_rate = 0.10
	sim.duplicate_rate = 0.05
	var srv_peer := sim.create_peer(1)
	var cli_peer := sim.create_peer(2)
	var rogue_peer := sim.create_peer(99)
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

	# Finding 5 checks:
	# a) Client ignores packets from a non-server peer on the replication channel.
	sim.loss_rate = 0.0
	sim.latency_ms = 0.0
	sim.jitter_ms = 0.0
	rogue_peer.transfer_channel = 2
	rogue_peer.set_target_peer(2)
	rogue_peer.put_packet(PackedByteArray([1, 2, 3, 4]))
	sim.step(0.05)
	cli.step_client(0.05)
	var rogue_ignored := cli.ignored_sender_packets == 1 and cli.malformed_packets == 0

	# b) Packets on another channel (channel 0 chat/RPC) are NOT consumed by replicator on channel 2.
	var chat_payload := PackedByteArray([0xCA, 0xFE, 0xBA, 0xBE])
	srv_peer.transfer_channel = 0
	srv_peer.set_target_peer(2)
	srv_peer.put_packet(chat_payload)
	sim.step(0.05)
	cli.step_client(0.05)
	var other_channel_preserved := (
		cli_peer.get_available_packet_count() == 1
		and cli_peer.get_packet_channel() == 0
		and cli_peer.get_packet() == chat_payload
		and cli.malformed_packets == 0
	)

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

	# c) Rebinding disconnects previous peer's signals.
	var srv_peer_2 := sim.create_peer(100)
	srv.bind_multiplayer_peer(srv_peer_2, 2)
	var count_before := srv.client_count()
	srv_peer.peer_connected.emit(77)  # old peer — must NOT add client 77
	var rebind_disconnected := srv.client_count() == count_before
	srv_peer_2.peer_disconnected.emit(2)

	return {
		"matched": matched,
		"total": ids.size(),
		"mode_ok": mode_ok,
		"rogue_ignored": rogue_ignored,
		"other_channel_preserved": other_channel_preserved,
		"rebind_disconnected": rebind_disconnected,
	}


func _all_clients_converged(srv: Replicator, clients: Array[Replicator], all_ids: Array[int]) -> bool:
	for cli: Replicator in clients:
		if cli.client_object_count() != all_ids.size():
			return false
	for cli: Replicator in clients:
		for nid: int in all_ids:
			var sp: Vector3 = srv.get_server_field_quantised(nid, 0)
			var sq: Quaternion = srv.get_server_field_quantised(nid, 1)
			var sh: int = srv.get_server_field_quantised(nid, 2)
			var sa: bool = srv.get_server_field_quantised(nid, 3)
			if (cli.get_field_authoritative(nid, 0) as Vector3).distance_to(sp) >= 1e-4:
				return false
			if (cli.get_field_interpolated(nid, 0) as Vector3).distance_to(sp) >= 1e-4:
				return false
			if absf((cli.get_field_interpolated(nid, 1) as Quaternion).dot(sq)) <= 0.99999:
				return false
			if int(cli.get_field_authoritative(nid, 2)) != sh or bool(cli.get_field_authoritative(nid, 3)) != sa:
				return false
	return true


func _check_scale_acceptance() -> Dictionary:
	# Acceptance load: 8 clients, 1,000 objects (200 moving, 800 static), 20 Hz, 320 B/tick (< 64 kbit/s),
	# 10% packet loss, 100 ms +/- 35 ms jittered latency (2 * 35 ms > 50 ms tick_dt -> real reordering),
	# 5% duplicates.
	var mem_before := OS.get_static_memory_usage()
	var sim := NetSim.new(2026)
	sim.latency_ms = 100.0
	sim.jitter_ms = 35.0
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
	var client_views: Array[Vector3] = []
	for c_idx in range(8):
		var pid := c_idx + 2
		var cli := Replicator.new(false)
		cli.tick_rate_hz = 20.0
		cli.register_type(&"mover", fields)
		cli.register_type(&"prop", fields)
		cli.bind_sim(sim, pid)
		var ang := TAU * float(c_idx) / 8.0
		var vpos := Vector3(cos(ang) * 45.0, 0.0, sin(ang) * 45.0)
		srv.add_client(pid, vpos)
		clients.append(cli)
		client_views.append(vpos)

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

	# Condition-driven warm up: wait until all 8 clients have all 1,000 objects and ACKs settle.
	var warmup_ticks := 0
	var settled_extra := 0
	while warmup_ticks < 300:
		srv.tick_server_once()
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)
		warmup_ticks += 1
		var all_spawned := true
		for cli: Replicator in clients:
			if cli.client_object_count() < 1000:
				all_spawned = false
				break
		if all_spawned:
			settled_extra += 1
			if settled_extra >= 12:  # let final spawn ACKs return (~2 RTT)
				break

	srv.reset_bandwidth_stats()
	var mem_after_setup := OS.get_static_memory_usage()

	# Steady-state active load: 3 passes of 40 ticks (120 ticks = 6.0 s; best pass reported for CPU
	# timing so unrelated background host load does not skew results).
	var motion_start_srv_t := float(warmup_ticks + 1) * 0.05
	var pass_means: Array[float] = []
	var best_mean := INF
	var best_p95 := INF
	var best_max := INF
	var near_err_sum := 0.0
	var near_err_n := 0
	var far_err_sum := 0.0
	var far_err_n := 0
	var mover_seen_updates: Array[PackedByteArray] = []
	var mover_init_pos: Array[PackedVector3Array] = []
	for c_idx in range(8):
		var seen := PackedByteArray()
		seen.resize(200)
		mover_seen_updates.append(seen)
		var ipos := PackedVector3Array()
		ipos.resize(200)
		for i in range(200):
			ipos[i] = clients[c_idx].get_field_authoritative(mover_ids[i], 0) as Vector3
		mover_init_pos.append(ipos)

	var total_active_ticks := 120
	for pass_i in range(3):
		var tick_ms: Array[float] = []
		for local_t in range(40):
			var t := pass_i * 40 + local_t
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
			for c_idx in range(8):
				var cli := clients[c_idx]
				cli.step_client(0.05)
				var seen := mover_seen_updates[c_idx]
				var ipos := mover_init_pos[c_idx]
				for i in range(200):
					var nid := mover_ids[i]
					if seen[i] == 0:
						var ap: Vector3 = cli.get_field_authoritative(nid, 0)
						if ap.distance_to(ipos[i]) > 0.05:
							seen[i] = 1
				if t >= 25 and (t % 5) == 0:
					var mt := clampf(cli.render_time_sec - motion_start_srv_t, 0.0, float(total_active_ticks - 1) * 0.05)
					var vpos := client_views[c_idx]
					for i in range(200):
						var ph := mover_phase[i] + mt * 1.4
						var bp := mover_base[i]
						var truth := Vector3(
							clampf(bp.x + cos(ph) * 8.0, -240.0, 240.0),
							bp.y,
							clampf(bp.z + sin(ph) * 8.0, -240.0, 240.0),
						)
						var got: Vector3 = cli.get_field_interpolated(mover_ids[i], 0)
						var err := got.distance_to(truth)
						var dist := truth.distance_to(vpos)
						if dist < 40.0:
							near_err_sum += err
							near_err_n += 1
						elif dist > 100.0:
							far_err_sum += err
							far_err_n += 1
		tick_ms.sort()
		var sum_ms := 0.0
		for v in tick_ms:
			sum_ms += v
		var m := sum_ms / float(tick_ms.size())
		var p95 := tick_ms[int(floor(float(tick_ms.size() - 1) * 0.95))]
		var mx := tick_ms[tick_ms.size() - 1]
		pass_means.append(m)
		if m < best_mean:
			best_mean = m
			best_p95 = p95
			best_max = mx

	var mem_after_steady := OS.get_static_memory_usage()
	var bw := srv.get_bandwidth_report()

	var min_movers_updated := 200
	for c_idx in range(8):
		var seen := mover_seen_updates[c_idx]
		var cnt := 0
		for i in range(200):
			cnt += seen[i]
		min_movers_updated = mini(min_movers_updated, cnt)

	# Condition-driven drain: stop movement and step until all 8,000 pairs converge (with safety cap).
	var drain_ticks := 0
	var converged := false
	while drain_ticks < 300:
		srv.tick_server_once()
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)
		drain_ticks += 1
		if drain_ticks >= 10 and (drain_ticks % 5) == 0 and _all_clients_converged(srv, clients, all_ids):
			converged = true
			break
	# Let final ACKs reach the server so idle delta compression can be verified cleanly.
	for _t in range(12):
		srv.tick_server_once()
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)

	# Idle phase after drain: delta compression must emit 0 bits when all 1,000 objects are clean.
	srv.reset_bandwidth_stats()
	for _t in range(20):
		srv.tick_server_once()
		sim.step(0.05)
		for cli: Replicator in clients:
			cli.step_client(0.05)
	var idle_bw := srv.get_bandwidth_report()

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

	var dup_ignored := 0
	var mal_total := 0
	for cli: Replicator in clients:
		dup_ignored += cli.duplicates_ignored
		mal_total += cli.malformed_packets

	return {
		"clients": clients.size(),
		"objects": all_ids.size(),
		"movers": mover_ids.size(),
		"warmup_ticks": warmup_ticks,
		"drain_ticks": drain_ticks,
		"converged": converged,
		"total_pairs": total_pairs,
		"exact_auth": exact_auth,
		"exact_interp": exact_interp,
		"max_pos_err_m": max_pos_err,
		"max_rot_err_rad": max_rot_err,
		"active_motion": {
			"min_movers_updated": min_movers_updated,
			"near_mean_err_m": near_err_sum / float(maxi(1, near_err_n)),
			"far_mean_err_m": far_err_sum / float(maxi(1, far_err_n)),
			"near_samples": near_err_n,
			"far_samples": far_err_n,
		},
		"idle_total_bits": idle_bw["total_bits"],
		"server_tick_ms": {"mean": best_mean, "p95": best_p95, "max": best_max, "pass_means": pass_means},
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
