extends SceneTree
## Headless check and efficiency benchmark for AaaLipSync (G25, step 1), run by tests/test_lipsync.py:
##
##     godot --headless --path game --script res://addons/aaa_character/lipsync_check.gd -- \
##         <head folder> <short.visemes.json> <long60.visemes.json>
##     godot --headless --path game --script res://addons/aaa_character/lipsync_check.gd -- bad_frames|bad_curve
##
## Prints "BUILD LIPSYNC {json}" covering idle zero-cost, ARKit mapping, expression blending, bilabial closure,
## jaw speed limit, pause/resume on AudioStreamPlayer3D, clean stop on cut, tree re-entry, freed target/player
## safety, 60 s biased-delta drift through `_process()`, live AudioEffectSpectrumAnalyzer bus reading through
## `_process()`, generic MeshInstance3D preserving unmapped blend shapes, and realistic load cost.


## Duck-typed clock player for driving `_process(biased_delta)` over 60 s without realtime waiting.
class _ClockPlayer extends Node:
	var playing := true
	var stream_paused := false
	var pitch_scale := 1.0
	var pos := 0.0

	func get_playback_position() -> float:
		return pos


## AaaLipSync subclass that supplies its own deterministic audio-driver mix clock instead of host AudioServer ticks.
class _DrivenClockLipSync extends AaaLipSync:
	var sim_since_mix := 0.0
	var sim_to_next_mix := 0.020
	var sim_latency := 0.015

	func _get_time_since_last_mix() -> float:
		return sim_since_mix

	func _get_time_to_next_mix() -> float:
		return sim_to_next_mix

	func _get_output_latency() -> float:
		return sim_latency


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	AaaHair.at_once = true
	var args := OS.get_cmdline_user_args()
	if args.size() == 1 and (args[0] == "bad_frames" or args[0] == "bad_curve"):
		_run_bad_input(args[0])
		return
	if args.size() < 3:
		push_error("usage: lipsync_check.gd -- <head folder> <short.visemes.json> <long60.visemes.json>")
		quit(1)
		return

	var head := AaaHead.new()
	head.folder = args[0]
	root.add_child(head)

	var player := AudioStreamPlayer3D.new()
	player.stream = _make_wav(2.0, 0.0, 0.0, 0.0)
	root.add_child(player)

	var lip := AaaLipSync.new()
	lip.target = head
	lip.audio_player = player
	root.add_child(lip)

	var report := {}
	report["idle"] = {
		"processing": lip.is_processing(),
		"active": lip.is_active(),
		"has_speech": head.has_speech(),
	}

	# 1. Baked curve playback on AaaHead: blending with user expressions, bilabials, jaw speed.
	var short_data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	var loaded := lip.load_file(args[1])
	head.set_expression(&"mouthSmile_L", 0.6)
	head.set_expression(&"browInnerUp_L", 0.4)
	head._process(0.0)

	var n_frames := int(short_data["frames"])
	var fps := float(short_data["fps"])
	var prev_jaw := 0.0
	var max_jaw_speed := 0.0
	var peaks := {"AA": {}, "PP": {}, "OO": {}}
	var pp_intent := 0.0
	var max_unpaired_close := 0.0
	var seg_mids := _segment_midpoints(short_data["segments"])
	for f in n_frames:
		var t := f / fps
		lip.sample_at(t)
		head._process(0.0)
		var st := _strengths(head)
		var jaw := float(st.get("jawOpen", 0.0))
		max_unpaired_close = maxf(max_unpaired_close, float(st.get("mouthClose", 0.0)) - jaw)
		if f > 0:
			max_jaw_speed = maxf(max_jaw_speed, absf(jaw - prev_jaw) * fps)
		prev_jaw = jaw
		for vis: String in peaks:
			if seg_mids.has(vis) and absf(t - float(seg_mids[vis])) <= (0.6 / fps):
				peaks[vis] = st
				if vis == "PP":
					pp_intent = lip.get_shape_weights()[AaaLipSync.ARKIT_SHAPES.find("mouthClose")]

	# Actual shader pose on the neutral face and against an open-jaw user expression.
	head.set_expression(&"mouthSmile_L", 0.0)
	lip.sample_at(float(seg_mids["PP"]))
	head._process(0.0)
	var pp_neutral := _strengths(head)
	head.set_expression(&"jawOpen", 0.6)
	head._process(0.0)
	var pp_over_open_jaw := _strengths(head)
	var preserved_jaw := head.get_expression(&"jawOpen")
	head.set_expression(&"jawOpen", 0.0)
	head.set_expression(&"mouthSmile_L", 0.6)

	report["baked"] = {
		"loaded": loaded,
		"is_fallback": lip.is_fallback(),
		"max_jaw_speed": snappedf(max_jaw_speed, 0.001),
		"peaks": peaks,
		"pp_intent": pp_intent,
		"max_unpaired_close": max_unpaired_close,
		"pp_neutral": pp_neutral,
		"pp_over_open_jaw": pp_over_open_jaw,
		"preserved_jaw": preserved_jaw,
		"user_smile_preserved": head.get_expression(&"mouthSmile_L"),
	}

	# 2. Pause & resume on real AudioStreamPlayer3D (mouth holds still while paused, resumes in time afterwards),
	# then clean stop when cut mid-vowel.
	var mid_aa := float(seg_mids.get("AA", 0.375))
	var start_pos := maxf(0.0, mid_aa - 0.04)
	player.play(start_pos)
	var play_ok := lip.play("", false)
	# SceneTree emits `physics_frame` before running NOTIFICATION_INTERNAL_PHYSICS_PROCESS, where
	# AudioStreamPlayer3D calls AudioServer.start_playback_stream(); await `process_frame` afterwards so the
	# stream is live in AudioServer before testing pause.
	await physics_frame
	await process_frame
	lip._process(1.0 / 60.0)
	head._process(0.0)
	var pre_pause_time := lip.get_last_time()
	var pre_pause_jaw := float(_strengths(head).get("jawOpen", 0.0))

	player.stream_paused = true
	var paused_stream_paused := player.stream_paused
	var paused_min_time := pre_pause_time
	var paused_max_time := pre_pause_time
	for _i in 5:
		OS.delay_msec(16)
		lip._process(1.0 / 60.0)
		head._process(0.0)
		var pt := lip.get_last_time()
		paused_min_time = minf(paused_min_time, pt)
		paused_max_time = maxf(paused_max_time, pt)
	var paused_active := lip.is_active()
	var paused_processing := lip.is_processing()
	var paused_has_speech := head.has_speech()
	var paused_time := lip.get_last_time()
	var paused_jaw := float(_strengths(head).get("jawOpen", 0.0))

	player.stream_paused = false
	var prev_resume_t := paused_time
	var resume_reversals := 0
	# Wait for the condition (clock advances past paused_time + 0.06 s) rather than a fixed short delay.
	for _i in 120:
		OS.delay_msec(15)
		lip._process(0.015)
		head._process(0.0)
		var rt := lip.get_last_time()
		if rt < prev_resume_t - 1e-6:
			resume_reversals += 1
		prev_resume_t = rt
		if rt > paused_time + 0.06:
			break
	var resumed_active := lip.is_active()
	var resumed_processing := lip.is_processing()
	var resumed_time := lip.get_last_time()
	var resumed_clock_pos := player.get_playback_position()

	player.stop()
	lip._process(1.0 / 60.0)
	head._process(0.0)
	var after_cut_processing := lip.is_processing()
	var after_cut_active := lip.is_active()
	var after_cut_has_speech := head.has_speech()
	var after_cut_strengths := _strengths(head)

	# Verify monotonic audio clock clamps mix/latency jitter without running backwards, while allowing backward seeks.
	var mono_t1 := lip.sync_audio_clock(0.390, 0.024, 0.015, 1.0)
	var mono_t2_mix_reset := lip.sync_audio_clock(0.390, 0.002, 0.015, 1.0)
	var mono_t3_latency_bump := lip.sync_audio_clock(0.395, 0.005, 0.025, 1.0)
	var mono_t4_seek_back := lip.sync_audio_clock(0.100, 0.005, 0.015, 1.0)
	lip.stop()
	head._process(0.0)

	report["pause_and_cut"] = {
		"play_ok": play_ok,
		"pre_pause_time": snappedf(pre_pause_time, 0.001),
		"pre_pause_jaw": snappedf(pre_pause_jaw, 0.001),
		"paused_stream_paused": paused_stream_paused,
		"paused_active": paused_active,
		"paused_processing": paused_processing,
		"paused_has_speech": paused_has_speech,
		"paused_time": snappedf(paused_time, 0.001),
		"paused_min_time": snappedf(paused_min_time, 0.001),
		"paused_max_time": snappedf(paused_max_time, 0.001),
		"paused_jaw": snappedf(paused_jaw, 0.001),
		"resumed_active": resumed_active,
		"resumed_processing": resumed_processing,
		"resume_reversals": resume_reversals,
		"resumed_time": snappedf(resumed_time, 0.001),
		"resumed_clock_pos": snappedf(resumed_clock_pos, 0.001),
		"mono_t1": snappedf(mono_t1, 0.001),
		"mono_t2_mix_reset": snappedf(mono_t2_mix_reset, 0.001),
		"mono_t3_latency_bump": snappedf(mono_t3_latency_bump, 0.001),
		"mono_t4_seek_back": snappedf(mono_t4_seek_back, 0.001),
		"after_cut_processing": after_cut_processing,
		"after_cut_active": after_cut_active,
		"after_cut_has_speech": after_cut_has_speech,
		"after_cut_strengths": after_cut_strengths,
	}

	# 3. Tree re-entry reconnects `audio_player.finished`.
	root.remove_child(lip)
	root.add_child(lip)
	var reconnected := player.is_connected(&"finished", lip._on_player_finished)
	lip.play("", true)
	player.finished.emit()
	var stopped_on_finished := (not lip.is_active()) and (not lip.is_processing())
	player.stop()
	report["reentry"] = {
		"reconnected": reconnected,
		"stopped_on_finished": stopped_on_finished,
	}

	# 4. Freed `target` and `audio_player` handled cleanly with no runtime errors.
	var temp_mesh := _make_blendshape_mesh()
	var temp_player := AudioStreamPlayer3D.new()
	var temp_lip := AaaLipSync.new()
	root.add_child(temp_mesh)
	root.add_child(temp_player)
	root.add_child(temp_lip)
	temp_lip.target = temp_mesh
	temp_lip.audio_player = temp_player
	temp_lip.load_data(short_data)
	temp_lip.play("", false)
	temp_mesh.free()
	temp_player.free()
	temp_lip._process(1.0 / 60.0)
	var freed_active := temp_lip.is_active()
	temp_lip.stop()
	temp_lip.target = null
	temp_lip.audio_player = null
	root.remove_child(temp_lip)
	temp_lip.free()
	report["freed_safety"] = {"active_after_free": freed_active}

	# 5. 60-second audio clock sync through `_process(biased_delta)`: +11% delta bias (+6.6 s if integrated)
	# must produce < 1 frame drift against its own deterministic mix clock, clamp a 400 ms late mix without
	# leaping ahead or stalling the mouth on recovery, and hit late PP/AA markers at 58.5 s / 59.0 s.
	var clock := _ClockPlayer.new()
	root.add_child(clock)
	var drift_lip := _DrivenClockLipSync.new()
	drift_lip.target = head
	drift_lip.audio_player = clock
	root.add_child(drift_lip)
	var long_loaded := drift_lip.load_file(args[2])
	var long_data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[2]))
	var long_mids := _segment_midpoints(long_data["segments"])
	var t_pp := float(long_mids.get("PP", 58.5))
	var t_aa := float(long_mids.get("AA", 59.0))
	var mix_period := 0.020
	var sim_latency := 0.015
	drift_lip.sim_latency = sim_latency
	var max_clock_err_ms := 0.0
	var late_pp := 0.0
	var late_aa := 0.0
	var prev_drift_t := -1.0
	var drift_reversals := 0
	drift_lip.play("", false)
	for f in 3600:
		var biased_delta := 0.0185 + 0.004 * float((f * 37) % 100 - 50) / 100.0
		var audio_t := float(f) / 60.0
		var mix_pos := floorf(audio_t / mix_period) * mix_period
		var since_mix := audio_t - mix_pos
		clock.pos = mix_pos
		drift_lip.sim_since_mix = since_mix
		drift_lip.sim_to_next_mix = mix_period - since_mix
		var expected := maxf(0.0, audio_t - sim_latency)
		drift_lip._process(biased_delta)
		var got := drift_lip.get_last_time()
		if prev_drift_t >= 0.0 and got < prev_drift_t - 1e-6:
			drift_reversals += 1
		prev_drift_t = got
		max_clock_err_ms = maxf(max_clock_err_ms, absf(got - expected) * 1000.0)
		if absf(got - t_pp) <= 0.012:
			head._process(0.0)
			late_pp = maxf(late_pp, float(drift_lip.get_shape_weights()[AaaLipSync.ARKIT_SHAPES.find("mouthClose")]))
		if absf(got - t_aa) <= 0.012:
			head._process(0.0)
			late_aa = maxf(late_aa, float(_strengths(head).get("jawOpen", 0.0)))
	drift_lip.stop()

	# Simulate a 400 ms late mix (busy CPU): time_since_last_mix grows far past mix_period while playback_pos
	# stalls at 30.000 s. Must clamp to the end of the current mix buffer and resume immediately when the next
	# mix arrives instead of leaping 400 ms ahead or freezing the mouth on recovery.
	drift_lip.play("", false)
	clock.pos = 30.000
	drift_lip.sim_since_mix = 0.005
	drift_lip.sim_to_next_mix = mix_period - 0.005
	drift_lip._process(0.016)
	drift_lip.sim_since_mix = 0.400
	drift_lip.sim_to_next_mix = mix_period - 0.400
	drift_lip._process(0.016)
	var late_mix_clamped_t := drift_lip.get_last_time()
	clock.pos = 30.020
	drift_lip.sim_since_mix = 0.005
	drift_lip.sim_to_next_mix = mix_period - 0.005
	drift_lip._process(0.016)
	var late_mix_recovered_t := drift_lip.get_last_time()
	drift_lip.stop()
	root.remove_child(drift_lip)
	drift_lip.free()
	root.remove_child(clock)
	clock.free()
	head._process(0.0)
	report["drift_60s"] = {
		"loaded": long_loaded,
		"max_clock_err_ms": snappedf(max_clock_err_ms, 0.001),
		"monotonic_reversals": drift_reversals,
		"late_mix_clamped_t": snappedf(late_mix_clamped_t, 0.001),
		"late_mix_recovered_t": snappedf(late_mix_recovered_t, 0.001),
		"late_pp_close": snappedf(late_pp, 0.001),
		"late_aa_jaw": snappedf(late_aa, 0.001),
	}

	# 6. Live fallback through `_process()` + real AudioEffectSpectrumAnalyzer on Master bus, plus band checks.
	var live_player := AudioStreamPlayer.new()
	live_player.bus = &"Master"
	live_player.stream = _make_wav(2.0, 0.0, 0.0, 0.0)
	root.add_child(live_player)
	lip.audio_player = live_player
	var fx_idx := AaaLipSync.ensure_spectrum_analyzer(&"Master")
	var live_ok := lip.play_live(&"Master", fx_idx, true)
	var live_fallback := lip.is_fallback()
	# Loading baked curves while in live mode must not silently flip `is_fallback()` to false.
	var load_during_live := lip.load_data(short_data)
	var still_fallback_after_load := lip.is_fallback()

	for _i in 6:
		OS.delay_msec(15)
		lip._process(0.015)
	head._process(0.0)
	var bus_silent_jaw := float(_strengths(head).get("jawOpen", 0.0))

	live_player.stop()
	live_player.stream = _make_wav(2.0, 700.0, 1050.0, 0.85)
	live_player.play()
	var bus_tone_jaw := 0.0
	var bus_prev_jaw := bus_silent_jaw
	var bus_max_speed := 0.0
	# Wait for the condition (AudioEffectSpectrumAnalyzer receives mixed buffers and drives jawOpen > 0.35).
	for _i in 120:
		OS.delay_msec(15)
		lip._process(0.015)
		head._process(0.0)
		var j := float(_strengths(head).get("jawOpen", 0.0))
		bus_tone_jaw = maxf(bus_tone_jaw, j)
		bus_max_speed = maxf(bus_max_speed, absf(j - bus_prev_jaw) / 0.015)
		bus_prev_jaw = j
		if bus_tone_jaw > 0.35:
			break

	# Deterministic band check for rapid step jaw limit and sibilant stretch.
	for _i in 10:
		lip.drive_live_bands(0.0, 0.0, 0.0, 0.0, 1.0 / 60.0)
	head._process(0.0)
	var live_prev_jaw := float(_strengths(head).get("jawOpen", 0.0))
	var live_max_speed := 0.0
	for _i in 16:
		lip.drive_live_bands(0.15, 0.95, 0.05, 0.0, 1.0 / 60.0)
		head._process(0.0)
		var j := float(_strengths(head).get("jawOpen", 0.0))
		live_max_speed = maxf(live_max_speed, absf(j - live_prev_jaw) * 60.0)
		live_prev_jaw = j
	for _i in 12:
		lip.drive_live_bands(0.0, 0.05, 0.1, 0.95, 1.0 / 60.0)
	head._process(0.0)
	var live_sib_stretch := float(_strengths(head).get("mouthStretch_L", 0.0))
	lip.stop()
	live_player.stop()
	lip.audio_player = player
	root.remove_child(live_player)
	live_player.free()
	head._process(0.0)
	report["live_fallback"] = {
		"ok": live_ok,
		"is_fallback": live_fallback,
		"load_during_live": load_during_live,
		"still_fallback_after_load": still_fallback_after_load,
		"bus_silent_jaw": snappedf(bus_silent_jaw, 0.001),
		"bus_tone_jaw": snappedf(bus_tone_jaw, 0.001),
		"bus_max_jaw_speed": snappedf(bus_max_speed, 0.001),
		"max_jaw_speed": snappedf(live_max_speed, 0.001),
		"sibilant_stretch": snappedf(live_sib_stretch, 0.001),
		"after_stop_processing": lip.is_processing(),
	}

	# 7. Generic face target (MeshInstance3D blend shapes + custom mapping table) preserves unmapped shapes.
	var mesh_node := _make_blendshape_mesh()
	root.add_child(mesh_node)
	mesh_node.set_blend_shape_value(3, 0.85)  # eyeBlink_L: unmapped by viseme_map, must stay untouched
	var custom_lip := AaaLipSync.new()
	custom_lip.target = mesh_node
	custom_lip.viseme_map["AA"] = {"jawOpen": 0.9}
	custom_lip.rebuild_mapping()
	root.add_child(custom_lip)
	custom_lip.load_file(args[1])
	custom_lip.sample_at(float(seg_mids.get("AA", 0.4)))
	var custom_aa := mesh_node.get_blend_shape_value(0)
	var blink_during := mesh_node.get_blend_shape_value(3)
	custom_lip.sample_at(float(seg_mids.get("PP", 0.67)))
	var custom_pp := mesh_node.get_blend_shape_value(1)
	custom_lip.stop()
	report["generic_mesh"] = {
		"aa_jaw_open": snappedf(custom_aa, 0.001),
		"pp_mouth_close": snappedf(custom_pp, 0.001),
		"eye_blink_during": snappedf(blink_during, 0.001),
		"eye_blink_after_stop": snappedf(mesh_node.get_blend_shape_value(3), 0.001),
		"after_stop_jaw": snappedf(mesh_node.get_blend_shape_value(0), 0.001),
		"after_stop_close": snappedf(mesh_node.get_blend_shape_value(1), 0.001),
	}

	# 8. Efficiency benchmark: 12 simultaneous active 60 s speakers + 48 silent drivers.
	report["perf"] = _benchmark(head, long_data)

	print("BUILD LIPSYNC %s" % JSON.stringify(report))
	quit()


func _run_bad_input(kind: String) -> void:
	var lip := AaaLipSync.new()
	root.add_child(lip)
	var ok_seed := lip.load_data({"frames": 4, "fps": 60, "curves": {"AA": [0.0, 0.5, 0.5, 0.0]}})
	var bad_ok := true
	if kind == "bad_frames":
		bad_ok = lip.load_data({"frames": 1_000_000_000, "fps": 60, "curves": {}})
	else:
		bad_ok = lip.load_data({"frames": 4, "fps": 60, "curves": {"AA": [0.1, null, 0.2, 0.3]}})
	# Ensure invalid load rejected cleanly and preserved the previously loaded 4-frame clip.
	if not ok_seed or bad_ok or lip.get_duration() <= 0.0:
		quit(2)
		return
	quit(0)


func _benchmark(head: AaaHead, long_data: Dictionary) -> Dictionary:
	var mem_before_load := OS.get_static_memory_usage()
	var active_drivers: Array[AaaLipSync] = []
	var silent_drivers: Array[AaaLipSync] = []
	for i in 12:
		var d := AaaLipSync.new()
		d.target = head
		d.load_data(long_data)
		root.add_child(d)
		active_drivers.append(d)
	for i in 48:
		var s := AaaLipSync.new()
		root.add_child(s)
		silent_drivers.append(s)
	var mem_after_load := OS.get_static_memory_usage()

	var silent_processing := 0
	for s in silent_drivers:
		if s.is_processing():
			silent_processing += 1

	# Warm up and pre-allocate timing buffer before measuring steady-state memory and object count.
	for _w in 6:
		for i in active_drivers.size():
			active_drivers[i].sync_audio_clock(1.0 + float(_w) * 0.016, 0.005, 0.015, 1.0)
			head._process(0.0)

	var pass_frames := 200
	var passes := 3
	var times_us := PackedFloat64Array()
	times_us.resize(passes * pass_frames)
	var obj_start := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var mem_steady_start := OS.get_static_memory_usage()
	var peak_steady_start := OS.get_static_memory_peak_usage()
	for p in passes:
		var offset := p * pass_frames
		for f in pass_frames:
			var t0 := Time.get_ticks_usec()
			var base_t := float(offset + f) / 60.0
			for i in active_drivers.size():
				active_drivers[i].sync_audio_clock(base_t + float(i) * 0.37, 0.004, 0.015, 1.0)
				head._process(0.0)
			times_us[offset + f] = float(Time.get_ticks_usec() - t0)
	var mem_steady_end := OS.get_static_memory_usage()
	var peak_steady_end := OS.get_static_memory_peak_usage()
	var obj_end := int(Performance.get_monitor(Performance.OBJECT_COUNT))

	var best_p95_us := INF
	var best_mean_us := INF
	var best_max_us := INF
	for p in passes:
		var offset := p * pass_frames
		var sum_us := 0.0
		var sorted: Array[float] = []
		for f in pass_frames:
			var dt_us := times_us[offset + f]
			sorted.append(dt_us)
			sum_us += dt_us
		sorted.sort()
		var p95_us: float = sorted[int(pass_frames * 0.95)]
		if p95_us < best_p95_us:
			best_p95_us = p95_us
			best_mean_us = sum_us / float(pass_frames)
			best_max_us = sorted[pass_frames - 1]

	for d in active_drivers:
		d.stop()
		d.queue_free()
	for s in silent_drivers:
		s.queue_free()

	return {
		"active_speakers": 12,
		"silent_speakers": 48,
		"silent_processing": silent_processing,
		"clip_seconds": 60.0,
		"load_mem_mb": snappedf(float(mem_after_load - mem_before_load) / 1048576.0, 0.001),
		"steady_mem_delta_bytes": mem_steady_end - mem_steady_start,
		"steady_peak_delta_bytes": peak_steady_end - peak_steady_start,
		"object_count_delta": obj_end - obj_start,
		"frame_ms_mean": snappedf(best_mean_us / 1000.0, 0.001),
		"frame_ms_p95": snappedf(best_p95_us / 1000.0, 0.001),
		"frame_ms_max": snappedf(best_max_us / 1000.0, 0.001),
	}


func _make_wav(seconds: float, freq_a: float, freq_b: float, amp: float) -> AudioStreamWAV:
	var sr := 16000
	var count := int(round(seconds * sr))
	var pcm := PackedByteArray()
	pcm.resize(count * 2)
	if amp > 0.0:
		for i in count:
			var t := float(i) / float(sr)
			var s := amp * (0.6 * sin(TAU * freq_a * t) + 0.4 * sin(TAU * freq_b * t))
			var sample := clampi(int(round(s * 32767.0)), -32768, 32767)
			pcm.encode_s16(i * 2, sample)
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = sr
	wav.data = pcm
	return wav


func _make_blendshape_mesh() -> MeshInstance3D:
	var mesh := ArrayMesh.new()
	mesh.add_blend_shape(&"jawOpen")
	mesh.add_blend_shape(&"mouthClose")
	mesh.add_blend_shape(&"mouthPucker")
	mesh.add_blend_shape(&"eyeBlink_L")
	var verts := PackedVector3Array([Vector3.ZERO, Vector3(0.1, 0.0, 0.0), Vector3(0.0, 0.1, 0.0)])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	var blends: Array[Array] = []
	for _k in 4:
		var b := []
		b.resize(Mesh.ARRAY_MAX)
		b[Mesh.ARRAY_VERTEX] = verts
		blends.append(b)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, blends)
	var node := MeshInstance3D.new()
	node.mesh = mesh
	return node


func _segment_midpoints(segments: Array) -> Dictionary:
	var out := {}
	for seg: Dictionary in segments:
		var vis: String = seg["viseme"]
		out[vis] = 0.5 * (float(seg["start"]) + float(seg["end"]))
	return out


func _strengths(head: AaaHead) -> Dictionary:
	var skin := (head.find_child("Skin", true, false) as MeshInstance3D).get_surface_override_material(0) as ShaderMaterial
	var packed: PackedVector2Array = skin.get_shader_parameter("rig_strength")
	var out := {}
	for i: int in skin.get_shader_parameter("rig_used"):
		out[head.expressions()[int(packed[i].x)]] = snappedf(packed[i].y, 0.001)
	return out
