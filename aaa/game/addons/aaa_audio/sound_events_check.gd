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
		"robustness": _check_robustness(),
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
		"playhead": float(info["playhead"]),
		"last_seek": float(info["last_seek"]),
		"expected_playhead": expected_body_pos,
		"error_ms": err_ms,
		"seek_error_ms": seek_err_ms,
		"phase_in_outro": phase_in_outro,
		"finished_after_outro": finished_after_outro,
	}


func _check_virtual_expire_and_3d() -> Dictionary:
	var pool := VoicePool.new()
	pool.max_voices = 1
	pool.auto_process = false
	pool.preallocate_3d = true
	root.add_child(pool)

	var ev_short := SoundEvent.new()
	ev_short.event_name = &"short_oneshot"
	ev_short.priority = 10
	ev_short.virtualize = true
	ev_short.takes.append(_make_wav(0.30, 500.0, 0.2, false))
	pool.register_event(ev_short)

	var ev_block := SoundEvent.new()
	ev_block.event_name = &"hold_block"
	ev_block.priority = 90
	ev_block.looping = true
	ev_block.takes.append(_make_wav(2.0, 300.0, 0.2, true))
	pool.register_event(ev_block)

	var h_short: int = pool.play(&"short_oneshot")
	var h_blk: int = pool.play(&"hold_block")
	var was_virt: bool = pool.is_virtual(h_short)
	for _i: int in range(25):
		pool.step(0.02)  # 0.50 s > 0.30 s short_oneshot duration
	pool.stop(h_blk, false)
	var expired_while_virtual: bool = not pool.is_playing(h_short)

	var ev_3d := SoundEvent.new()
	ev_3d.event_name = &"beacon_3d"
	ev_3d.priority = 50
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
		pool.step(0.02)  # 0.40 s while out of range
	pool.set_listener_position(Vector3(25.0, 0.0, 0.0))  # now 5 m away (< 15 m)
	pool.step(0.02)  # 0.42 s total
	var near_is_physical: bool = pool.is_physical(h_3d)
	var rejoin_3d_pos: float = pool.get_playhead(h_3d)

	pool.stop_all(false)
	pool.free()
	return {
		"was_virtual": was_virt,
		"expired_while_virtual": expired_while_virtual,
		"far_is_virtual": far_is_virtual,
		"near_is_physical": near_is_physical,
		"rejoin_3d_pos": rejoin_3d_pos,
		"rejoin_3d_err_ms": absf(rejoin_3d_pos - 0.42) * 1000.0,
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
				samples[key] = {"t": t, "db": duck.get_bus_attenuation_db(&"Ambience")}

	var active_at_end: bool = duck.is_active()
	var vol_preserved: bool = amb_idx < 0 or absf(AudioServer.get_bus_volume_db(amb_idx) - base_vol_db) < 0.001
	duck.detach_audio_server()
	var fx_after: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else -1
	return {
		"fps": fps,
		"samples": samples,
		"active_at_end": active_at_end,
		"vol_preserved": vol_preserved,
		"base_fx_count": base_fx_count,
		"fx_during": fx_during,
		"fx_after": fx_after,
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

	var tone: AudioStreamWAV = _make_wav(10.0, 440.0, 0.1, true)
	for e: int in range(10):
		var ev := SoundEvent.new()
		ev.event_name = StringName("perf_%d" % e)
		ev.priority = 10 + e * 10
		ev.max_voices = 16
		ev.looping = true
		ev.virtualize = true
		ev.takes.append(tone)
		pool.register_event(ev)

	var children_before: int = pool.get_child_count(true)
	var mem_before: int = OS.get_static_memory_usage()
	for i: int in range(500):
		pool.play_at(StringName("perf_%d" % (i % 10)), Vector3.ZERO, (i * 17) % 100)
	var mem_after_spawn: int = OS.get_static_memory_usage()
	var dt: float = 1.0 / 60.0
	for _w: int in range(10):
		pool.step(dt)
	var mem_before_loop: int = OS.get_static_memory_usage()
	var times_ms: Array[float] = []
	for _f: int in range(120):
		var t0: int = Time.get_ticks_usec()
		pool.step(dt)
		times_ms.append(float(Time.get_ticks_usec() - t0) / 1000.0)
	var mem_after_loop: int = OS.get_static_memory_usage()
	var children_after: int = pool.get_child_count(true)
	var phys_during: int = pool.get_physical_count()
	var active_during: int = pool.get_active_count()
	var created_during: int = pool.get_players_created_during_play()

	times_ms.sort()
	var median_ms: float = times_ms[times_ms.size() / 2]
	var p95_ms: float = times_ms[int(floor(float(times_ms.size() - 1) * 0.95))]
	var max_ms: float = times_ms[times_ms.size() - 1]

	pool.stop_all(false)
	var idle_processing: bool = pool.is_processing()
	var active_after: int = pool.get_active_count()
	var phys_after: int = pool.get_physical_count()
	pool.free()

	return {
		"requested": 500,
		"playing": phys_during,
		"active": active_during,
		"median_ms": median_ms,
		"p95_ms": p95_ms,
		"max_ms": max_ms,
		"mem_delta_bytes": maxi(mem_after_spawn - mem_before, 0),
		"loop_mem_delta_bytes": maxi(mem_after_loop - mem_before_loop, 0),
		"children_before": children_before,
		"children_after": children_after,
		"players_created_during_play": created_during,
		"idle_processing": idle_processing,
		"active_after_stop": active_after,
		"physical_after_stop": phys_after,
	}


func _check_robustness() -> Dictionary:
	var tone: AudioStreamWAV = _make_wav(2.0, 440.0, 0.2, true)
	var short_tone: AudioStreamWAV = _make_wav(0.10, 520.0, 0.2, false)

	# 1. Pause/resume, exit & re-enter tree, freed target & listener, NaN/Inf/empty inputs.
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

	# Exit & re-enter tree without recreating player nodes or leaking processing.
	var children_pre_exit: int = pool.get_child_count(true)
	root.remove_child(pool)
	var processing_out_of_tree: bool = pool.is_processing()
	root.add_child(pool)
	var children_post_reenter: int = pool.get_child_count(true)
	var still_playing_after_reenter: bool = pool.is_playing(h_pause)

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

	# NaN / Inf / empty inputs.
	pool.step(NAN)
	pool.step(INF)
	pool.step(-1.0)
	var h_bad_empty: int = pool.play(&"")
	var h_bad_missing: int = pool.play(&"does_not_exist")
	var h_nan_opts: int = pool.play(&"follow_3d", {"position": Vector3(NAN, INF, 0.0), "volume_db": NAN, "pitch_scale": INF})
	var nan_info: Dictionary = pool.get_voice_info(h_nan_opts)
	var nan_sanitized: bool = is_finite(float(nan_info["pitch"])) and is_finite(float(nan_info["volume_db"]))
	var bad_duck_refused: bool = not pool.get_ducking().add_rule(&"bad", &"a", &"b", NAN)
	var stop_missing_false: bool = not pool.stop(999999)

	# Re-entrant signal callback mutating pool mid-step.
	_reentrant_pool = pool
	_reentrant_spawned = 0
	_reentrant_child_handle = 0
	pool.voice_stopped.connect(_on_reentrant_stopped)
	pool.play(&"reentrant_trigger")
	pool.step(0.15)
	var reentrant_ok: bool = _reentrant_spawned == 1 and pool.is_playing(_reentrant_child_handle)
	pool.voice_stopped.disconnect(_on_reentrant_stopped)
	_reentrant_pool = null

	# Debug view idle when hidden, disables when pool freed.
	var tl := VoiceTimeline.new()
	tl.visible = false
	root.add_child(tl)
	tl.bind_pool(pool, 32)
	var tl_idle_hidden: bool = not tl.is_processing()
	tl.visible = true
	var tl_active_shown: bool = tl.is_processing()
	tl.visible = false
	var tl_idle_hidden_again: bool = not tl.is_processing()
	tl.visible = true
	pool.stop_all(false)
	var idle_after_stop_auto: bool = not pool.is_processing()
	pool.free()
	tl._process(0.016)
	var tl_idle_after_pool_freed: bool = not tl.is_processing()
	tl.free()

	# 2. Two simultaneous instances sharing the same AaaSoundEvent resource and ducking the same bus.
	var amb_idx: int = AudioServer.get_bus_index(&"Ambience")
	var base_amb_fx: int = AudioServer.get_bus_effect_count(amb_idx) if amb_idx >= 0 else 0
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
		"idle_initial": idle_initial,
		"active_processing": active_processing,
		"idle_after_stop_auto": idle_after_stop_auto,
		"empty_reg_refused": empty_reg_refused,
		"pause_froze": absf(pos_while_paused - pos_before_pause) < 0.0001,
		"resume_advanced": pos_after_resume > pos_while_paused + 0.05,
		"processing_out_of_tree": processing_out_of_tree,
		"children_unchanged_on_reenter": children_pre_exit == children_post_reenter,
		"still_playing_after_reenter": still_playing_after_reenter,
		"freed_keep_alive": freed_keep_alive,
		"freed_stop_gone": freed_stop_gone,
		"bad_handles_zero": h_bad_empty == 0 and h_bad_missing == 0,
		"nan_sanitized": nan_sanitized,
		"bad_duck_refused": bad_duck_refused,
		"stop_missing_false": stop_missing_false,
		"reentrant_ok": reentrant_ok,
		"tl_idle_hidden": tl_idle_hidden,
		"tl_active_shown": tl_active_shown,
		"tl_idle_hidden_again": tl_idle_hidden_again,
		"tl_idle_after_pool_freed": tl_idle_after_pool_freed,
		"two_instances_identical_takes": takes_1 == takes_2,
		"two_instances_fx_stacked": amb_idx < 0 or two_inst_fx_during == base_amb_fx + 2,
		"two_instances_fx_cleaned": amb_idx < 0 or two_inst_fx_after == base_amb_fx,
	}


func _on_reentrant_stopped(_handle: int, ev_name: StringName) -> void:
	if ev_name == &"reentrant_trigger" and _reentrant_pool != null and _reentrant_spawned == 0:
		_reentrant_spawned += 1
		_reentrant_child_handle = _reentrant_pool.play(&"reentrant_child")
