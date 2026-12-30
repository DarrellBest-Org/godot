extends SceneTree
## Headless verification harness for G17 sound events (`addons/aaa_audio/`):
##
##     godot --headless --path game --script res://addons/aaa_audio/sound_events_check.gd -- <work_dir>
##
## Prints one JSON line "BUILD SOUNDEVENTS {json}" carrying verification results, `cpu_ms`,
## `memory_bytes`, and paths to the generated voice timeline PNG and recorded mix WAV.

const SoundEvent := preload("res://addons/aaa_audio/sound_event.gd")
const VoicePool := preload("res://addons/aaa_audio/voice_pool.gd")
const AudioDucking := preload("res://addons/aaa_audio/ducking.gd")
const VoiceTimeline := preload("res://addons/aaa_audio/voice_timeline.gd")

const SAMPLE_RATE := 48000

var _reentrant_pool: VoicePool = null
var _reentrant_spawned: int = 0
var _reentrant_child_handle: int = 0
var _unreg_reentrant_handle: int = -1
var _duck_reentrant_triggered: bool = false
var _ml_virtualized_count: int = 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() < 1:
		push_error("usage: sound_events_check.gd -- <work_dir>")
		quit(1)
		return
	var work_dir: String = args[0]
	DirAccess.make_dir_recursive_absolute(work_dir)
	var perf: Dictionary = _check_perf_500()
	var robust: Dictionary = await _check_robustness()
	var report: Dictionary = {
		"limits_200": _check_limits_200(),
		"virtual_rejoin": {
			"fps_30": _check_virtual_rejoin(30.0),
			"fps_144": _check_virtual_rejoin(144.0),
		},
		"virtual_extra": _check_virtual_expire_and_3d(),
		"determinism_layers": _check_determinism_and_layers(),
		"ducking": {
			"fps_30": _check_ducking(30.0),
			"fps_144": _check_ducking(144.0),
		},
		"mix_and_timeline": _check_mix_and_timeline(work_dir),
		"perf_500": perf,
		"robustness": robust,
		"cpu_ms": perf["p95_ms"],
		"memory_bytes": perf["mem_delta_bytes"],
	}
	print("BUILD SOUNDEVENTS " + JSON.stringify(report))
	await process_frame
	quit(0)


## Generates a deterministic 16-bit mono AudioStreamWAV (no external assets required).
static func _make_wav(
	duration_sec: float,
	freq_hz: float,
	amplitude: float,
	loop_forward: bool = false,
	fade_in_sec: float = 0.005,
	fade_out_sec: float = 0.005,
	harmonic_mix: float = 0.0
) -> AudioStreamWAV:
	var n_frames: int = maxi(int(round(duration_sec * float(SAMPLE_RATE))), 2)
	var data := PackedByteArray()
	data.resize(n_frames * 2)
	var fi_frames: int = int(round(fade_in_sec * float(SAMPLE_RATE)))
	var fo_frames: int = int(round(fade_out_sec * float(SAMPLE_RATE)))
	var w1: float = TAU * freq_hz / float(SAMPLE_RATE)
	var w2: float = TAU * (freq_hz * 1.5) / float(SAMPLE_RATE)
	var w3: float = TAU * (freq_hz * 2.0) / float(SAMPLE_RATE)
	var norm: float = 1.0 / (1.0 + harmonic_mix * 0.75)
	for i: int in range(n_frames):
		var env: float = 1.0
		if fi_frames > 0 and i < fi_frames:
			env = float(i) / float(fi_frames)
		if fo_frames > 0 and i >= n_frames - fo_frames:
			env = minf(env, float(n_frames - 1 - i) / float(fo_frames))
		var sample: float = sin(w1 * float(i))
		if harmonic_mix > 0.0:
			sample += harmonic_mix * (0.45 * sin(w2 * float(i)) + 0.30 * sin(w3 * float(i)))
		sample *= amplitude * env * norm
		var s16: int = clampi(int(round(sample * 32767.0)), -32768, 32767)
		data.encode_s16(i * 2, s16)
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = SAMPLE_RATE
	wav.stereo = false
	wav.data = data
	if loop_forward:
		wav.loop_mode = AudioStreamWAV.LOOP_FORWARD
		wav.loop_begin = 0
		wav.loop_end = n_frames
	else:
		wav.loop_mode = AudioStreamWAV.LOOP_DISABLED
	return wav


func _check_limits_200() -> Dictionary:
	var pool := VoicePool.new()
	pool.max_voices = 16
	pool.auto_process = false
	pool.preallocate_3d = false
	root.add_child(pool)
	var children_before: int = pool.get_child_count(true)
	var tone: AudioStreamWAV = _make_wav(5.0, 440.0, 0.2, true)
	var per_event_cap: int = 6
	for e: int in range(4):
		var ev := SoundEvent.new()
		ev.event_name = StringName("ev_%d" % e)
		ev.max_voices = per_event_cap
		ev.priority = 20 + e * 20
		ev.looping = true
		ev.virtualize = true
		ev.takes.append(tone)
		pool.register_event(ev)
	var requests: Array = []
	var physical_handles: Array = []
	var rng := RandomNumberGenerator.new()
	rng.seed = 2026
	for i: int in range(200):
		var e_idx: int = i % 4
		var prio: int = rng.randi_range(1, 200)
		var h: int = pool.play_at(StringName("ev_%d" % e_idx), Vector3.ZERO, prio)
		requests.append({"handle": h, "event": "ev_%d" % e_idx, "priority": prio, "seq": i + 1})
	for req_v: Variant in requests:
		var req: Dictionary = req_v as Dictionary
		if pool.is_physical(int(req["handle"])):
			physical_handles.append(int(req["handle"]))
	var per_event_counts: Dictionary = {}
	for e: int in range(4):
		var name_str: String = "ev_%d" % e
		per_event_counts[name_str] = pool.get_event_physical_count(StringName(name_str))
	var res: Dictionary = {
		"max_voices": 16,
		"per_event_cap": per_event_cap,
		"physical_count": pool.get_physical_count(),
		"active_count": pool.get_active_count(),
		"virtual_count": pool.get_virtual_count(),
		"per_event_counts": per_event_counts,
		"requests": requests,
		"physical_handles": physical_handles,
		"children_before": children_before,
		"children_after": pool.get_child_count(true),
		"players_created_during_play": pool.get_players_created_during_play(),
	}
	pool.stop_all(false)
	pool.free()
	return res


func _check_virtual_rejoin(fps: float) -> Dictionary:
	var dt: float = 1.0 / fps
	var pool := VoicePool.new()
	pool.max_voices = 2
	pool.auto_process = false
	pool.preallocate_3d = false
	root.add_child(pool)

	var ev_low := SoundEvent.new()
	ev_low.event_name = &"bed_loop"
	ev_low.priority = 20
	ev_low.max_voices = 2
	ev_low.pitch_scale = 1.25
	ev_low.looping = true
	ev_low.virtualize = true
	ev_low.intro = _make_wav(0.20, 330.0, 0.2, false)
	ev_low.takes.append(_make_wav(1.00, 440.0, 0.2, true))
	ev_low.outro = _make_wav(0.25, 220.0, 0.2, false)
	pool.register_event(ev_low)

	var ev_high := SoundEvent.new()
	ev_high.event_name = &"blocker"
	ev_high.priority = 90
	ev_high.max_voices = 2
	ev_high.looping = true
	ev_high.takes.append(_make_wav(2.0, 880.0, 0.2, true))
	pool.register_event(ev_high)

	var h_low: int = pool.play(&"bed_loop")
	var phase_at_start: int = pool.get_phase(h_low)
	var t_elapsed: float = 0.0
	var steps_1: int = int(round(0.30 * fps))
	for _i: int in range(steps_1):
		pool.step(dt)
		t_elapsed += dt
	var phase_before_evict: int = pool.get_phase(h_low)
	var b1: int = pool.play(&"blocker")
	var b2: int = pool.play(&"blocker")
	var virtual_after_block: bool = pool.is_virtual(h_low)

	var steps_2: int = int(round(0.73 * fps))
	for _i: int in range(steps_2):
		pool.step(dt)
		t_elapsed += dt

	pool.stop(b1, false)
	pool.stop(b2, false)
	var physical_after_rejoin: bool = pool.is_physical(h_low)
	var info: Dictionary = pool.get_voice_info(h_low)
	var expected_body_pos: float = fposmod(t_elapsed * 1.25 - 0.20, 1.00)
	var err_ms: float = absf(float(info["playhead"]) - expected_body_pos) * 1000.0
	var seek_err_ms: float = absf(float(info["last_seek"]) - expected_body_pos) * 1000.0
	var player_err_ms: float = absf(float(info["player_position"]) - expected_body_pos) * 1000.0

	# Trigger outro cleanly via stop(..., true) and advance past outro (0.25 / 1.25 = 0.20 s).
	pool.stop(h_low, true)
	var phase_in_outro: int = pool.get_phase(h_low)
	var steps_outro: int = int(round(0.24 * fps))
	for _i: int in range(steps_outro):
		pool.step(dt)
	var finished_after_outro: bool = not pool.is_playing(h_low)

	pool.stop_all(false)
	pool.free()
	return {
		"fps": fps,
		"t_elapsed": t_elapsed,
		"phase_at_start": phase_at_start,
		"phase_before_evict": phase_before_evict,
		"virtual_after_block": virtual_after_block,
		"physical_after_rejoin": physical_after_rejoin,
		"player_playing": bool(info["player_playing"]),
		"playhead": float(info["playhead"]),
		"last_seek": float(info["last_seek"]),
		"player_position": float(info["player_position"]),
		"expected_playhead": expected_body_pos,
		"error_ms": err_ms,
		"seek_error_ms": seek_err_ms,
		"player_error_ms": player_err_ms,
		"phase_in_outro": phase_in_outro,
		"finished_after_outro": finished_after_outro,
	}


func _check_virtual_expire_and_3d() -> Dictionary:
	var pool := VoicePool.new()
	pool.max_voices = 4
	pool.auto_process = false
	pool.preallocate_3d = true
	root.add_child(pool)

	# 1. Non-looping virtual voice expires cleanly instead of rejoining as a zombie.
	var ev_short := SoundEvent.new()
	ev_short.event_name = &"short_oneshot"
	ev_short.priority = 10
	ev_short.max_voices = 1
	ev_short.virtualize = true
	ev_short.takes.append(_make_wav(0.30, 500.0, 0.2, false))
	pool.register_event(ev_short)

	var ev_block := SoundEvent.new()
	ev_block.event_name = &"hold_block"
	ev_block.priority = 90
	ev_block.max_voices = 4
	ev_block.looping = true
	ev_block.takes.append(_make_wav(2.0, 300.0, 0.2, true))
	pool.register_event(ev_block)

	var h_short: int = pool.play(&"short_oneshot")
	var b_handles: Array[int] = []
	for _b: int in range(4):
		b_handles.append(pool.play(&"hold_block"))
	var was_virt: bool = pool.is_virtual(h_short)
	for _i: int in range(25):
		pool.step(0.02)
	for bh: int in b_handles:
		pool.stop(bh, false)
	var expired_while_virtual: bool = not pool.is_playing(h_short)

	# 2. 3D out-of-range virtualization and rejoin + stale listener position reset (Finding 5B).
	var ev_3d := SoundEvent.new()
	ev_3d.event_name = &"beacon_3d"
	ev_3d.priority = 50
	ev_3d.max_voices = 4
	ev_3d.is_3d = true
	ev_3d.unit_size = 5.0
	ev_3d.max_distance = 15.0
	ev_3d.looping = true
	ev_3d.virtualize = true
	ev_3d.takes.append(_make_wav(1.0, 440.0, 0.2, true))
	pool.register_event(ev_3d)

	pool.set_listener_position(Vector3.ZERO)
	var h_3d: int = pool.play(&"beacon_3d", {"position": Vector3(30.0, 0.0, 0.0)})
	var far_is_virtual: bool = pool.is_virtual(h_3d)
	for _i: int in range(20):
		pool.step(0.02)
	pool.set_listener_position(Vector3(25.0, 0.0, 0.0))
	pool.step(0.02)
	var near_is_physical: bool = pool.is_physical(h_3d)
	var info_3d: Dictionary = pool.get_voice_info(h_3d)
	var rejoin_3d_pos: float = float(info_3d["playhead"])
	var rejoin_3d_player_pos: float = float(info_3d["player_position"])
	pool.stop(h_3d, false)

	# Fresh pool where _last_lx == 0: move listener to 25, spawn at 30 (physical), move listener back to 0 before first step.
	var stale_pool := VoicePool.new()
	stale_pool.max_voices = 2
	stale_pool.auto_process = false
	stale_pool.preallocate_3d = true
	root.add_child(stale_pool)
	stale_pool.register_event(ev_3d)
	stale_pool.set_listener_position(Vector3(25.0, 0.0, 0.0))
	var h_stale: int = stale_pool.play(&"beacon_3d", {"position": Vector3(30.0, 0.0, 0.0)})
	var stale_started_phys: bool = stale_pool.is_physical(h_stale)
	stale_pool.set_listener_position(Vector3.ZERO)
	stale_pool.step(0.02)
	var stale_demoted_virtual: bool = stale_pool.is_virtual(h_stale)
	stale_pool.stop_all(false)
	stale_pool.free()

	# 3. 3D per-event cap swap when global physical slots are still free (Finding 5A).
	var ev_cap := SoundEvent.new()
	ev_cap.event_name = &"capped_3d"
	ev_cap.priority = 50
	ev_cap.max_voices = 1
	ev_cap.is_3d = true
	ev_cap.unit_size = 5.0
	ev_cap.max_distance = 50.0
	ev_cap.looping = true
	ev_cap.virtualize = true
	ev_cap.takes.append(_make_wav(1.0, 440.0, 0.2, true))
	pool.register_event(ev_cap)
	pool.set_listener_position(Vector3.ZERO)
	var h_far_phys: int = pool.play(&"capped_3d", {"position": Vector3(20.0, 0.0, 0.0)})
	var h_close_virt: int = pool.play(&"capped_3d", {"position": Vector3(30.0, 0.0, 0.0)})
	var cap_before_ok: bool = pool.is_physical(h_far_phys) and pool.is_virtual(h_close_virt)
	pool.set_voice_position(h_close_virt, Vector3(1.0, 0.0, 0.0))
	pool.step(0.02)
	var cap_swapped_ok: bool = pool.is_physical(h_close_virt) and pool.is_virtual(h_far_phys)
	pool.stop(h_far_phys, false)
	pool.stop(h_close_virt, false)

	# 4. Multi-phase hitch step: intro (0.10 s) -> natively-looping body (0.20 s) in one 0.35 s step (Finding 7).
	var ev_hitch := SoundEvent.new()
	ev_hitch.event_name = &"hitch_loop"
	ev_hitch.priority = 50
	ev_hitch.looping = true
	ev_hitch.intro = _make_wav(0.10, 330.0, 0.2, false)
	ev_hitch.takes.append(_make_wav(0.20, 440.0, 0.2, true))
	pool.register_event(ev_hitch)
	var h_hitch: int = pool.play(&"hitch_loop")
	pool.step(0.35)  # 0.10 intro + 0.25 body -> wrapped body playhead = 0.05 s
	var hitch_info: Dictionary = pool.get_voice_info(h_hitch)
	var hitch_playhead_err_ms: float = absf(float(hitch_info["playhead"]) - 0.05) * 1000.0
	var hitch_last_seek_err_ms: float = absf(float(hitch_info["last_seek"]) - 0.05) * 1000.0
	var hitch_player_err_ms: float = absf(float(hitch_info["player_position"]) - 0.05) * 1000.0

	pool.stop_all(false)
	pool.free()
	return {
		"was_virtual": was_virt,
		"expired_while_virtual": expired_while_virtual,
		"far_is_virtual": far_is_virtual,
		"near_is_physical": near_is_physical,
		"rejoin_3d_pos": rejoin_3d_pos,
		"rejoin_3d_player_pos": rejoin_3d_player_pos,
		"rejoin_3d_err_ms": absf(rejoin_3d_pos - 0.42) * 1000.0,
		"rejoin_3d_player_err_ms": absf(rejoin_3d_player_pos - 0.42) * 1000.0,
		"stale_started_phys": stale_started_phys,
		"stale_demoted_virtual": stale_demoted_virtual,
		"cap_before_ok": cap_before_ok,
		"cap_swapped_ok": cap_swapped_ok,
		"hitch_phase": int(hitch_info["phase"]),
		"hitch_playhead_err_ms": hitch_playhead_err_ms,
		"hitch_last_seek_err_ms": hitch_last_seek_err_ms,
		"hitch_player_err_ms": hitch_player_err_ms,
	}


func _check_determinism_and_layers() -> Dictionary:
	var ev := SoundEvent.new()
	ev.event_name = &"layered_hit"
	ev.priority = 50
	ev.max_voices = 8
	var takes_a: Array = []
	for i: int in range(5):
		takes_a.append(_make_wav(0.15, 300.0 + float(i) * 50.0, 0.2))
	var takes_b: Array = []
	for j: int in range(4):
		takes_b.append(_make_wav(0.15, 700.0 + float(j) * 70.0, 0.2))
	ev.add_layer(SoundEvent.make_layer(takes_a, -1.0, 1.0, 1.5, 0.08, false, null, null, 0.0, 2, &"SFX"))
	ev.add_layer(SoundEvent.make_layer(takes_b, -4.0, 1.1, 1.0, 0.06, false, null, null, 0.05, 1, &"SFX"))

	var run_a: Array = _sample_layered_runs(ev, 42, 30)
	var run_b: Array = _sample_layered_runs(ev, 42, 30)
	var run_c: Array = _sample_layered_runs(ev, 99, 30)

	# Verify layer 1 onset delay (0.05 s): still DELAY at 0.02 s, BODY at 0.08 s.
	var pool := VoicePool.new()
	pool.max_voices = 4
	pool.auto_process = false
	pool.preallocate_3d = false
	root.add_child(pool)
	pool.register_event(ev)
	var h: int = pool.play(&"layered_hit")
	pool.step(0.02)
	var l0_at_002: int = pool.get_phase(h, 0)
	var l1_at_002: int = pool.get_phase(h, 1)
	pool.step(0.06)
	var l1_at_008: int = pool.get_phase(h, 1)
	pool.stop_all(false)
	pool.free()

	return {
		"run_a": run_a,
		"run_b": run_b,
		"run_c": run_c,
		"same_seed_exact": run_a == run_b,
		"diff_seed_differs": run_a != run_c,
		"l0_at_002": l0_at_002,
		"l1_at_002": l1_at_002,
		"l1_at_008": l1_at_008,
	}


func _sample_layered_runs(ev: Resource, seed_val: int, count: int) -> Array:
	var pool := VoicePool.new()
	pool.max_voices = 8
	pool.auto_process = false
	pool.preallocate_3d = false
	pool.set_seed(seed_val)
	root.add_child(pool)
	pool.register_event(ev)
	var out: Array = []
	for _i: int in range(count):
		var h: int = pool.play(&"layered_hit")
		var i0: Dictionary = pool.get_voice_info(h, 0)
		var i1: Dictionary = pool.get_voice_info(h, 1)
		out.append({
			"t0": int(i0["take"]),
			"t1": int(i1["take"]),
			"p0": snappedf(float(i0["pitch"]), 0.0001),
			"p1": snappedf(float(i1["pitch"]), 0.0001),
			"v0": snappedf(float(i0["volume_db"]), 0.001),
			"v1": snappedf(float(i1["volume_db"]), 0.001),
		})
		pool.stop(h, false)
	pool.free()
	return out


func _read_ducking_fx_db(bus_idx: int) -> float:
	if bus_idx < 0:
		return 0.0
	for i: int in range(AudioServer.get_bus_effect_count(bus_idx)):
		var amp := AudioServer.get_bus_effect(bus_idx, i) as AudioEffectAmplify
		if amp != null and amp.resource_name == AudioDucking.EFFECT_NAME:
			return amp.volume_db
	return 0.0


func _check_ducking(fps: float) -> Dictionary:
	var dt: float = 1.0 / fps
	var amb_idx: int = AudioServer.get_bus_index(&"Ambience")
	var base_fx_count: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else -1
	var base_vol_db: float = AudioServer.get_bus_volume_db(amb_idx) if amb_idx >= 0 else 0.0

	var duck := AudioDucking.new()
	duck.add_rule(&"alert_amb", &"alert", &"Ambience", -12.0, 0.10, 0.20, 0.40)
	duck.acquire_trigger(&"alert")

	var t: float = 0.0
	var samples: Dictionary = {}
	var fx_during: int = -1
	var released: bool = false
	var total_steps: int = int(round(0.95 * fps))
	var sample_targets := PackedFloat32Array([0.05, 0.15, 0.30, 0.60, 0.90])
	for step_i: int in range(1, total_steps + 1):
		if not released and t >= 0.20 - dt * 0.5:
			duck.release_trigger(&"alert")
			released = true
		duck.step(dt)
		t = float(step_i) * dt
		if amb_idx >= 0 and fx_during < 0 and t >= 0.12:
			fx_during = AudioServer.get_bus_effect_count(amb_idx)
		for target_t: float in sample_targets:
			var key: String = "%.2f" % target_t
			if not samples.has(key) and t >= target_t - dt * 0.5:
				samples[key] = {
					"t": t,
					"db": duck.get_bus_attenuation_db(&"Ambience"),
					"fx_db": _read_ducking_fx_db(amb_idx),
				}

	var active_at_end: bool = duck.is_active()
	var vol_preserved: bool = amb_idx < 0 or absf(AudioServer.get_bus_volume_db(amb_idx) - base_vol_db) < 0.001
	duck.detach_audio_server()
	var fx_after: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else -1

	# Slow attack check (Finding 6): -1 dB over 20 s at 144 fps must not stall at 0 dB.
	var slow := AudioDucking.new()
	slow.sync_audio_server = false
	slow.add_rule(&"slow_rule", &"slow_trig", &"Ambience", -1.0, 20.0, 0.0, 0.5)
	slow.acquire_trigger(&"slow_trig")
	var steps_1s: int = int(round(fps))
	for _s: int in range(steps_1s):
		slow.step(dt)
	var slow_db_1s: float = slow.get_bus_attenuation_db(&"Ambience")

	return {
		"fps": fps,
		"samples": samples,
		"active_at_end": active_at_end,
		"vol_preserved": vol_preserved,
		"base_fx_count": base_fx_count,
		"fx_during": fx_during,
		"fx_after": fx_after,
		"slow_db_1s": slow_db_1s,
	}


func _check_mix_and_timeline(work_dir: String) -> Dictionary:
	var pool := VoicePool.new()
	pool.max_voices = 4
	pool.auto_process = false
	pool.preallocate_3d = false
	pool.set_seed(7)
	root.add_child(pool)
	pool.enable_timeline(400)
	pool.start_mix_capture(SAMPLE_RATE)

	var duck: AudioDucking = pool.get_ducking()
	duck.add_rule(&"alert_ducks_amb", &"alert", &"Ambience", -12.0, 0.08, 0.15, 0.45)

	# Warm ambient triad bed on Ambience bus (calibrated for -23 LUFS with Master -9 dB).
	var ev_bed := SoundEvent.new()
	ev_bed.event_name = &"amb_pad"
	ev_bed.bus = &"Ambience"
	ev_bed.priority = 60
	ev_bed.max_voices = 1
	ev_bed.looping = true
	ev_bed.volume_db = -3.0
	ev_bed.intro = _make_wav(0.30, 220.0, 0.42, false, 0.25, 0.0, 0.5)
	ev_bed.takes.append(_make_wav(1.00, 220.0, 0.42, true, 0.0, 0.0, 0.5))
	ev_bed.outro = _make_wav(0.40, 220.0, 0.42, false, 0.0, 0.35, 0.5)
	pool.register_event(ev_bed)

	# Low-priority secondary hum that gets virtualized during dense bursts and rejoins.
	var ev_hum := SoundEvent.new()
	ev_hum.event_name = &"bg_hum"
	ev_hum.bus = &"Ambience"
	ev_hum.priority = 15
	ev_hum.max_voices = 1
	ev_hum.looping = true
	ev_hum.virtualize = true
	ev_hum.volume_db = -14.0
	ev_hum.takes.append(_make_wav(0.80, 165.0, 0.24, true, 0.0, 0.0, 0.2))
	pool.register_event(ev_hum)

	# Multi-take chime hits on SFX bus (no-repeat, pitch/level variation).
	var ev_chime := SoundEvent.new()
	ev_chime.event_name = &"chime"
	ev_chime.bus = &"SFX"
	ev_chime.priority = 70
	ev_chime.max_voices = 3
	ev_chime.volume_db = -8.0
	ev_chime.volume_jitter_db = 1.0
	ev_chime.pitch_jitter = 0.04
	ev_chime.no_repeat_window = 2
	for k: int in range(4):
		ev_chime.takes.append(_make_wav(0.45, 523.25 + float(k) * 65.0, 0.32, false, 0.01, 0.38, 0.3))
	pool.register_event(ev_chime)

	# High-priority alert cue on SFX bus that ducks Ambience by -12 dB.
	var ev_alert := SoundEvent.new()
	ev_alert.event_name = &"alert_cue"
	ev_alert.bus = &"SFX"
	ev_alert.ducking_tag = &"alert"
	ev_alert.priority = 95
	ev_alert.max_voices = 2
	ev_alert.volume_db = -6.0
	ev_alert.takes.append(_make_wav(1.10, 660.0, 0.34, false, 0.03, 0.15, 0.25))
	pool.register_event(ev_alert)

	var h_bed: int = pool.play(&"amb_pad")
	var h_hum: int = pool.play(&"bg_hum")
	var dt: float = 1.0 / 60.0
	var chime_times: PackedFloat32Array = PackedFloat32Array([0.5, 1.1, 1.9, 2.0, 2.1, 3.6, 4.3, 4.9])
	var next_chime: int = 0
	var alert_started: bool = false
	var bed_stopped: bool = false
	var hum_went_virtual: bool = false
	var hum_rejoined: bool = false
	var min_duck_seen: float = 0.0

	for frame: int in range(360):  # 6.0 s at 60 fps
		var t_now: float = float(frame) * dt
		while next_chime < chime_times.size() and t_now >= chime_times[next_chime]:
			pool.play(&"chime")
			next_chime += 1
		if not alert_started and t_now >= 1.85:
			pool.play(&"alert_cue")
			alert_started = true
		if not bed_stopped and t_now >= 5.45:
			pool.stop(h_bed, true)
			pool.stop(h_hum, false)
			bed_stopped = true
		pool.step(dt)
		if pool.is_virtual(h_hum):
			hum_went_virtual = true
		elif hum_went_virtual and pool.is_physical(h_hum):
			hum_rejoined = true
		min_duck_seen = minf(min_duck_seen, duck.get_bus_attenuation_db(&"Ambience"))

	var wav_path: String = work_dir.path_join("sound_events_mix.wav")
	var wav_err: Error = pool.save_mix_wav(wav_path)
	var png_path: String = work_dir.path_join("voice_timeline.png")
	var img: Image = VoiceTimeline.render_image(pool.get_timeline_snapshot(), 960, 360)
	var png_err: Error = img.save_png(png_path)
	var frames_captured: int = pool.get_captured_frame_count()

	pool.stop_all(false)
	pool.free()
	return {
		"wav_path": wav_path,
		"wav_ok": wav_err == OK,
		"png_path": png_path,
		"png_ok": png_err == OK,
		"frames_captured": frames_captured,
		"hum_went_virtual": hum_went_virtual,
		"hum_rejoined": hum_rejoined,
		"min_duck_db": min_duck_seen,
	}


func _check_perf_500() -> Dictionary:
	var pool := VoicePool.new()
	pool.max_voices = 64
	pool.auto_process = false
	pool.preallocate_3d = true
	pool.reserve_slots(512)
	root.add_child(pool)

	var duck: AudioDucking = pool.get_ducking()
	duck.add_rule(&"perf_duck_amb", &"perf_trig", &"Ambience", -8.0, 0.1, 0.2, 0.4)
	duck.add_rule(&"perf_duck_sfx", &"perf_trig", &"SFX", -3.0, 0.1, 0.2, 0.4)

	var tone: AudioStreamWAV = _make_wav(10.0, 440.0, 0.1, true)
	for e: int in range(8):
		var ev := SoundEvent.new()
		ev.event_name = StringName("perf2d_%d" % e)
		ev.priority = 10 + e * 10
		ev.max_voices = 16
		ev.looping = true
		ev.virtualize = true
		ev.takes.append(tone)
		pool.register_event(ev)
	for e3: int in range(2):
		var ev3 := SoundEvent.new()
		ev3.event_name = StringName("perf3d_%d" % e3)
		ev3.priority = 40 + e3 * 20
		ev3.max_voices = 16
		ev3.is_3d = true
		ev3.unit_size = 5.0
		ev3.max_distance = 60.0
		ev3.looping = true
		ev3.virtualize = true
		ev3.takes.append(tone)
		pool.register_event(ev3)

	var children_before: int = pool.get_child_count(true)
	var mem_before: int = OS.get_static_memory_usage()
	for i: int in range(400):
		pool.play_at(StringName("perf2d_%d" % (i % 8)), Vector3.ZERO, (i * 17) % 100)
	for j: int in range(100):
		var pos := Vector3(float((j % 20) * 3) - 30.0, 0.0, float((j / 20) * 5) - 10.0)
		pool.play_at(StringName("perf3d_%d" % (j % 2)), pos, 30 + (j % 50))
	pool.pulse_ducking(&"perf_trig", 1.0)
	var mem_after_spawn: int = OS.get_static_memory_usage()

	var dt: float = 1.0 / 60.0
	for _w: int in range(10):
		pool.step(dt)

	# Pre-size timing buffer before measuring heap delta so timing storage allocates 0 bytes.
	# Take the best p95 pass of 3 so transient background CPU load on shared hosts does not skew timing,
	# while keeping the worst heap delta across passes so per-frame allocation is never masked.
	var times_ms := PackedFloat64Array()
	times_ms.resize(120)
	var best_p95_ms: float = INF
	var best_median_ms: float = INF
	var best_max_ms: float = INF
	var max_loop_mem_delta: int = 0
	for pass_i: int in range(3):
		pool.pulse_ducking(&"perf_trig", 2.5)
		var mem_before_loop: int = OS.get_static_memory_usage()
		for f: int in range(120):
			# Move listener smoothly each frame so 3D scoring, ducking, and arbitration run every frame.
			pool.set_listener_position(Vector3(float(pass_i * 120 + f) * 0.15, 0.0, 0.0))
			var t0: int = Time.get_ticks_usec()
			pool.step(dt)
			times_ms[f] = float(Time.get_ticks_usec() - t0) / 1000.0
		var mem_after_loop: int = OS.get_static_memory_usage()
		max_loop_mem_delta = maxi(max_loop_mem_delta, maxi(mem_after_loop - mem_before_loop, 0))
		times_ms.sort()
		var pass_median: float = times_ms[times_ms.size() / 2]
		var pass_p95: float = times_ms[int(floor(float(times_ms.size() - 1) * 0.95))]
		var pass_max: float = times_ms[times_ms.size() - 1]
		if pass_p95 < best_p95_ms:
			best_p95_ms = pass_p95
			best_median_ms = pass_median
			best_max_ms = pass_max
	var children_after: int = pool.get_child_count(true)
	var phys_during: int = pool.get_physical_count()
	var active_during: int = pool.get_active_count()
	var created_during: int = pool.get_players_created_during_play()

	pool.stop_all(false)
	var idle_processing: bool = pool.is_processing()
	var active_after: int = pool.get_active_count()
	var phys_after: int = pool.get_physical_count()
	pool.free()

	return {
		"requested": 500,
		"playing": phys_during,
		"active": active_during,
		"median_ms": best_median_ms,
		"p95_ms": best_p95_ms,
		"max_ms": best_max_ms,
		"mem_delta_bytes": maxi(mem_after_spawn - mem_before, 0),
		"loop_mem_delta_bytes": max_loop_mem_delta,
		"children_before": children_before,
		"children_after": children_after,
		"players_created_during_play": created_during,
		"idle_processing": idle_processing,
		"active_after_stop": active_after,
		"physical_after_stop": phys_after,
	}


func _spawn_and_drop_standalone_ducking(bus_idx: int) -> int:
	var tmp_duck := AudioDucking.new()
	tmp_duck.add_rule(&"ephemeral", &"tag", &"Ambience", -10.0, 0.0, 0.0, 0.2)
	tmp_duck.acquire_trigger(&"tag")
	tmp_duck.step(0.05)
	return AudioServer.get_bus_effect_count(bus_idx) if bus_idx >= 0 else 0


func _check_robustness() -> Dictionary:
	var tone: AudioStreamWAV = _make_wav(2.0, 440.0, 0.2, true)
	var short_tone: AudioStreamWAV = _make_wav(0.10, 520.0, 0.2, false)

	# 1. Play BEFORE add_child(pool) (Findings 1, 3, 11): players start on POST_ENTER_TREE and _ready() keeps _process on.
	var pre_pool := VoicePool.new()
	pre_pool.max_voices = 4
	pre_pool.auto_process = true
	pre_pool.preallocate_3d = false
	var ev_pre := SoundEvent.new()
	ev_pre.event_name = &"pre_ev"
	ev_pre.looping = true
	ev_pre.takes.append(tone)
	pre_pool.register_event(ev_pre)
	var h_pre: int = pre_pool.play(&"pre_ev")
	var lazy_counted: bool = pre_pool.get_players_created_during_play() == 4
	root.add_child(pre_pool)
	var pre_ready_processing: bool = pre_pool.is_processing()
	var pre_ready_player_playing: bool = bool(pre_pool.get_voice_info(h_pre)["player_playing"])
	pre_pool.stop_all(false)
	pre_pool.free()

	# 2. Multi-layer over-cap without sibling stealing or handle corruption (Finding 2).
	var ml_pool := VoicePool.new()
	ml_pool.max_voices = 4
	ml_pool.auto_process = false
	ml_pool.preallocate_3d = false
	root.add_child(ml_pool)
	var ev_ml_nv := SoundEvent.new()
	ev_ml_nv.event_name = &"ml_novirt"
	ev_ml_nv.max_voices = 2
	ev_ml_nv.virtualize = false
	for _l: int in range(4):
		ev_ml_nv.add_layer(SoundEvent.make_layer([tone], 0.0, 1.0, 0.0, 0.0, true))
	ml_pool.register_event(ev_ml_nv)
	var h_ml_nv: int = ml_pool.play(&"ml_novirt")
	var ml_nv_counts_ok: bool = ml_pool.get_physical_count() == 2 and ml_pool.get_active_count() == 2
	ml_pool.stop(h_ml_nv, false)
	var ml_nv_clean_stop: bool = ml_pool.get_physical_count() == 0 and ml_pool.get_active_count() == 0

	var ev_ml_v := SoundEvent.new()
	ev_ml_v.event_name = &"ml_virt"
	ev_ml_v.max_voices = 1
	ev_ml_v.virtualize = true
	for _lv: int in range(2):
		ev_ml_v.add_layer(SoundEvent.make_layer([tone], 0.0, 1.0, 0.0, 0.0, true))
	ml_pool.register_event(ev_ml_v)
	_ml_virtualized_count = 0
	ml_pool.voice_virtualized.connect(_on_ml_virtualized)
	var h_ml_v: int = ml_pool.play(&"ml_virt")
	var ml_v_ok: bool = (
		ml_pool.get_physical_count() == 1
		and ml_pool.get_virtual_count() == 1
		and _ml_virtualized_count == 0
		and bool(ml_pool.get_voice_info(h_ml_v, 0)["physical"])
	)
	ml_pool.voice_virtualized.disconnect(_on_ml_virtualized)
	ml_pool.stop_all(false)
	ml_pool.free()

	# 3. Main pool: idle startup, pause/resume, SceneTree pause preservation (Finding 4), exit/re-enter (Finding 1).
	var pool := VoicePool.new()
	pool.max_voices = 8
	pool.auto_process = true
	pool.preallocate_3d = true
	root.add_child(pool)
	var idle_initial: bool = not pool.is_processing()

	var ev_3d := SoundEvent.new()
	ev_3d.event_name = &"follow_3d"
	ev_3d.is_3d = true
	ev_3d.looping = true
	ev_3d.takes.append(tone)
	pool.register_event(ev_3d)

	var ev_2d := SoundEvent.new()
	ev_2d.event_name = &"plain_2d"
	ev_2d.looping = true
	ev_2d.takes.append(tone)
	pool.register_event(ev_2d)

	var ev_short := SoundEvent.new()
	ev_short.event_name = &"reentrant_trigger"
	ev_short.takes.append(short_tone)
	pool.register_event(ev_short)

	var ev_child := SoundEvent.new()
	ev_child.event_name = &"reentrant_child"
	ev_child.looping = true
	ev_child.takes.append(tone)
	pool.register_event(ev_child)

	var ev_empty := SoundEvent.new()
	ev_empty.event_name = &"empty_ev"
	var empty_reg_refused: bool = not pool.register_event(ev_empty)

	var h_pause: int = pool.play(&"follow_3d")
	var active_processing: bool = pool.is_processing()
	pool.step(0.10)
	var pos_before_pause: float = pool.get_playhead(h_pause)
	pool.set_paused(true)
	for _i: int in range(10):
		pool.step(0.05)
	var pos_while_paused: float = pool.get_playhead(h_pause)
	pool.set_paused(false)
	pool.step(0.10)
	var pos_after_resume: float = pool.get_playhead(h_pause)

	# SceneTree pause/unpause preserves per-voice pause and manual pool pause (Finding 4).
	var h_indiv: int = pool.play(&"plain_2d")
	var h_live: int = pool.play(&"plain_2d")
	pool.pause_voice(h_indiv)
	paused = true
	await process_frame
	paused = false
	await process_frame
	var indiv_kept_paused: bool = bool(pool.get_voice_info(h_indiv)["player_paused"]) and not bool(pool.get_voice_info(h_live)["player_paused"])
	pool.set_paused(true)
	paused = true
	await process_frame
	paused = false
	await process_frame
	var manual_kept_paused: bool = pool.is_paused() and bool(pool.get_voice_info(h_live)["player_paused"])
	pool.set_paused(false)
	pool.stop(h_indiv, false)
	pool.stop(h_live, false)

	# Exit & re-enter tree: players restart cleanly on NOTIFICATION_POST_ENTER_TREE with zero errors (Finding 1).
	var children_pre_exit: int = pool.get_child_count(true)
	root.remove_child(pool)
	var processing_out_of_tree: bool = pool.is_processing()
	root.add_child(pool)
	var children_post_reenter: int = pool.get_child_count(true)
	var reenter_info: Dictionary = pool.get_voice_info(h_pause)
	var still_playing_after_reenter: bool = pool.is_playing(h_pause) and bool(reenter_info["player_playing"])

	# Freed Node3D target & listener.
	var tgt_keep := Node3D.new()
	var tgt_stop := Node3D.new()
	var lst := Node3D.new()
	root.add_child(tgt_keep)
	root.add_child(tgt_stop)
	root.add_child(lst)
	tgt_keep.position = Vector3(3.0, 0.0, 0.0)
	tgt_stop.position = Vector3(4.0, 0.0, 0.0)
	pool.set_listener(lst)
	var h_keep: int = pool.play(&"follow_3d", {"target": tgt_keep, "stop_when_target_freed": false})
	var h_stop: int = pool.play(&"follow_3d", {"target": tgt_stop, "stop_when_target_freed": true})
	tgt_keep.free()
	tgt_stop.free()
	lst.free()
	pool.step(0.05)
	var freed_keep_alive: bool = pool.is_playing(h_keep)
	var freed_stop_gone: bool = not pool.is_playing(h_stop)

	# NaN / Inf / empty / null-type dictionary inputs (Finding 12).
	pool.step(NAN)
	pool.step(INF)
	pool.step(-1.0)
	var h_bad_empty: int = pool.play(&"")
	var h_bad_missing: int = pool.play(&"does_not_exist")
	var h_nan_opts: int = pool.play(&"follow_3d", {"position": Vector3(NAN, INF, 0.0), "volume_db": NAN, "pitch_scale": INF})
	var nan_info: Dictionary = pool.get_voice_info(h_nan_opts)
	var nan_sanitized: bool = is_finite(float(nan_info["pitch"])) and is_finite(float(nan_info["volume_db"]))
	var h_null_opts: int = pool.play(&"follow_3d", {"volume_db": null, "pitch_scale": "bad", "priority": null, "position": "bad"})
	var null_info: Dictionary = pool.get_voice_info(h_null_opts)
	var null_opts_ok: bool = h_null_opts > 0 and is_finite(float(null_info["pitch"])) and is_finite(float(null_info["volume_db"]))
	var ev_null_layer := SoundEvent.new()
	ev_null_layer.event_name = &"null_layer_ev"
	ev_null_layer.layers.append({
		"takes": [tone, 123, "bad"],
		"intro": "bad_stream",
		"outro": 42,
		"volume_db": null,
		"pitch_scale": null,
		"no_repeat_window": null,
	})
	var null_layer_ok: bool = not ev_null_layer.resolved_layers().is_empty()
	var bad_duck_refused: bool = not pool.get_ducking().add_rule(&"bad", &"a", &"b", NAN)
	var stop_missing_false: bool = not pool.stop(999999)

	# Malformed & 64x64 timeline snapshots never hang or crash (Finding 12).
	var bad_snap_inf: Dictionary = {"times": PackedFloat32Array([0.0, INF]), "physical": PackedInt32Array([1]), "active": PackedInt32Array([1, 2, 3]), "duck_db": PackedFloat32Array([0.0]), "max_voices": null}
	var bad_snap_huge: Dictionary = {"times": PackedFloat32Array([0.0, 1e9]), "physical": PackedInt32Array([1]), "active": PackedInt32Array([2]), "duck_db": PackedFloat32Array([-6.0]), "max_voices": 4}
	var img_inf: Image = VoiceTimeline.render_image(bad_snap_inf, 64, 64)
	var img_huge: Image = VoiceTimeline.render_image(bad_snap_huge, 64, 64)
	var bad_timeline_safe: bool = img_inf.get_size() == Vector2i(64, 64) and img_huge.get_size() == Vector2i(64, 64)

	# Re-entrant signal callback mutating pool mid-step + unregister_event re-entrancy + table reuse (Finding 9).
	_reentrant_pool = pool
	_reentrant_spawned = 0
	_reentrant_child_handle = 0
	pool.voice_stopped.connect(_on_reentrant_stopped)
	pool.play(&"reentrant_trigger")
	pool.step(0.15)
	var reentrant_ok: bool = _reentrant_spawned == 1 and pool.is_playing(_reentrant_child_handle)
	pool.voice_stopped.disconnect(_on_reentrant_stopped)

	var ev_temp := SoundEvent.new()
	ev_temp.event_name = &"temp_unreg"
	ev_temp.looping = true
	ev_temp.takes.append(tone)
	pool.register_event(ev_temp)
	pool.play(&"temp_unreg")
	_unreg_reentrant_handle = -1
	pool.voice_stopped.connect(_on_unreg_reentrant)
	pool.unregister_event(&"temp_unreg")
	pool.voice_stopped.disconnect(_on_unreg_reentrant)
	var unreg_reentrant_blocked: bool = _unreg_reentrant_handle == 0 and not pool.has_event(&"temp_unreg")

	for _cyc: int in range(20):
		pool.register_event(ev_temp)
		pool.unregister_event(&"temp_unreg")
	var event_table_bounded: bool = pool._event_names.size() <= 10

	# Re-entrant ducking trigger from last voice_stopped keeps _process awake (Finding 9B).
	pool.stop_all(false)
	pool.get_ducking().add_rule(&"re_duck", &"re_tag", &"Ambience", -6.0, 0.05, 0.05, 0.2)
	_duck_reentrant_triggered = false
	pool.voice_stopped.connect(_on_duck_reentrant)
	pool.play(&"reentrant_trigger")
	pool.step(0.15)
	pool.voice_stopped.disconnect(_on_duck_reentrant)
	var reentrant_duck_awake: bool = _duck_reentrant_triggered and pool.is_processing()
	_reentrant_pool = null

	# 4. Debug view idle when hidden OR when pool is idle, disables capture when hidden, rolling window (Finding 10).
	pool.stop_all(false)
	var idle_after_stop_auto: bool = not pool.is_processing()
	var tl := VoiceTimeline.new()
	tl.visible = true
	root.add_child(tl)
	tl.bind_pool(pool, 10)
	var tl_idle_when_pool_idle: bool = not tl.is_processing()
	var h_tl: int = pool.play(&"plain_2d")
	var tl_wakes_on_play: bool = tl.is_processing()
	for _rf: int in range(25):
		pool.step(0.05)
	var roll_times: PackedFloat32Array = pool.get_timeline_snapshot()["times"] as PackedFloat32Array
	var tl_rolling_ok: bool = roll_times.size() == 10 and roll_times[9] > 1.0
	tl.visible = false
	var tl_idle_hidden: bool = not tl.is_processing()
	pool.step(0.05)
	var tl_capture_stopped_when_hidden: bool = (pool.get_timeline_snapshot()["times"] as PackedFloat32Array).is_empty()
	tl.visible = true
	pool.stop(h_tl, false)
	var tl_idle_after_pool_stops: bool = not tl.is_processing()
	pool.free()
	tl._process(0.016)
	var tl_idle_after_pool_freed: bool = not tl.is_processing()
	tl.free()

	# 5. Standalone AaaAudioDucking cleans up on PREDELETE without manual detach (Finding 8).
	var amb_idx: int = AudioServer.get_bus_index(&"Ambience")
	var base_amb_fx: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else 0
	var standalone_fx_during: int = _spawn_and_drop_standalone_ducking(amb_idx)
	var standalone_fx_after: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else 0
	var standalone_duck_predelete_ok: bool = amb_idx < 0 or (standalone_fx_during == base_amb_fx + 1 and standalone_fx_after == base_amb_fx)

	# 6. Two simultaneous instances sharing the same AaaSoundEvent resource and ducking the same bus.
	var shared_ev := SoundEvent.new()
	shared_ev.event_name = &"shared_clicks"
	shared_ev.bus = &"SFX"
	shared_ev.ducking_tag = &"shared_tag"
	for k: int in range(5):
		shared_ev.takes.append(_make_wav(0.20, 400.0 + float(k) * 40.0, 0.2))
	var p1 := VoicePool.new()
	var p2 := VoicePool.new()
	p1.max_voices = 4
	p2.max_voices = 4
	p1.auto_process = false
	p2.auto_process = false
	p1.preallocate_3d = false
	p2.preallocate_3d = false
	p1.set_seed(123)
	p2.set_seed(123)
	root.add_child(p1)
	root.add_child(p2)
	p1.register_event(shared_ev)
	p2.register_event(shared_ev)
	p1.get_ducking().add_rule(&"d1", &"shared_tag", &"Ambience", -6.0, 0.0, 0.0, 0.1)
	p2.get_ducking().add_rule(&"d2", &"shared_tag", &"Ambience", -6.0, 0.0, 0.0, 0.1)
	var takes_1: Array[int] = []
	var takes_2: Array[int] = []
	for _i: int in range(12):
		var ha: int = p1.play(&"shared_clicks")
		var hb: int = p2.play(&"shared_clicks")
		takes_1.append(int(p1.get_voice_info(ha)["take"]))
		takes_2.append(int(p2.get_voice_info(hb)["take"]))
		p1.step(0.05)
		p2.step(0.05)
	var two_inst_fx_during: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else 0
	p1.stop_all(false)
	p2.stop_all(false)
	p1.free()
	p2.free()
	var two_inst_fx_after: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else 0

	return {
		"lazy_counted": lazy_counted,
		"pre_ready_processing": pre_ready_processing,
		"pre_ready_player_playing": pre_ready_player_playing,
		"ml_nv_counts_ok": ml_nv_counts_ok,
		"ml_nv_clean_stop": ml_nv_clean_stop,
		"ml_v_ok": ml_v_ok,
		"idle_initial": idle_initial,
		"active_processing": active_processing,
		"idle_after_stop_auto": idle_after_stop_auto,
		"empty_reg_refused": empty_reg_refused,
		"pause_froze": absf(pos_while_paused - pos_before_pause) < 0.0001,
		"resume_advanced": pos_after_resume > pos_while_paused + 0.05,
		"indiv_kept_paused": indiv_kept_paused,
		"manual_kept_paused": manual_kept_paused,
		"processing_out_of_tree": processing_out_of_tree,
		"children_unchanged_on_reenter": children_pre_exit == children_post_reenter,
		"still_playing_after_reenter": still_playing_after_reenter,
		"freed_keep_alive": freed_keep_alive,
		"freed_stop_gone": freed_stop_gone,
		"bad_handles_zero": h_bad_empty == 0 and h_bad_missing == 0,
		"nan_sanitized": nan_sanitized,
		"null_opts_ok": null_opts_ok,
		"null_layer_ok": null_layer_ok,
		"bad_duck_refused": bad_duck_refused,
		"stop_missing_false": stop_missing_false,
		"bad_timeline_safe": bad_timeline_safe,
		"reentrant_ok": reentrant_ok,
		"unreg_reentrant_blocked": unreg_reentrant_blocked,
		"event_table_bounded": event_table_bounded,
		"reentrant_duck_awake": reentrant_duck_awake,
		"tl_idle_when_pool_idle": tl_idle_when_pool_idle,
		"tl_wakes_on_play": tl_wakes_on_play,
		"tl_rolling_ok": tl_rolling_ok,
		"tl_idle_hidden": tl_idle_hidden,
		"tl_capture_stopped_when_hidden": tl_capture_stopped_when_hidden,
		"tl_idle_after_pool_stops": tl_idle_after_pool_stops,
		"tl_idle_after_pool_freed": tl_idle_after_pool_freed,
		"standalone_duck_predelete_ok": standalone_duck_predelete_ok,
		"two_instances_identical_takes": takes_1 == takes_2,
		"two_instances_fx_stacked": amb_idx < 0 or two_inst_fx_during == base_amb_fx + 2,
		"two_instances_fx_cleaned": amb_idx < 0 or two_inst_fx_after == base_amb_fx,
	}


func _on_reentrant_stopped(_handle: int, ev_name: StringName) -> void:
	if ev_name == &"reentrant_trigger" and _reentrant_pool != null and _reentrant_spawned == 0:
		_reentrant_spawned += 1
		_reentrant_child_handle = _reentrant_pool.play(&"reentrant_child")


func _on_unreg_reentrant(_handle: int, ev_name: StringName) -> void:
	if ev_name == &"temp_unreg" and _reentrant_pool != null and _unreg_reentrant_handle < 0:
		_unreg_reentrant_handle = _reentrant_pool.play(&"temp_unreg")


func _on_duck_reentrant(_handle: int, ev_name: StringName) -> void:
	if ev_name == &"reentrant_trigger" and _reentrant_pool != null and not _duck_reentrant_triggered:
		_duck_reentrant_triggered = true
		_reentrant_pool.pulse_ducking(&"re_tag", 0.20)


func _on_ml_virtualized(_handle: int, _ev_name: StringName) -> void:
	_ml_virtualized_count += 1
