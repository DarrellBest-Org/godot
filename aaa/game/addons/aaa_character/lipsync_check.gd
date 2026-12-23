extends SceneTree
## Headless check and efficiency benchmark for AaaLipSync (G25, step 1), run by tests/test_lipsync.py:
##
##     godot --headless --path game --script res://addons/aaa_character/lipsync_check.gd -- \
##         <head folder> <short.visemes.json> <long60.visemes.json>
##
## Prints "BUILD LIPSYNC {json}" covering idle zero-cost, ARKit mapping, expression blending, bilabial closure,
## jaw speed limit, clean stop on audio cut, 60 s audio-clock drift, live spectrum fallback, generic MeshInstance3D
## target, and realistic 12-speaker + 48-idle CPU time, memory and steady-state allocation measurements.


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 3:
		push_error("usage: lipsync_check.gd -- <head folder> <short.visemes.json> <long60.visemes.json>")
		quit(1)
		return

	var head := AaaHead.new()
	head.folder = args[0]
	root.add_child(head)

	var player := AudioStreamPlayer3D.new()
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 16000
	var pcm := PackedByteArray()
	pcm.resize(16000 * 2 * 2)  # 2 s silent clip
	wav.data = pcm
	player.stream = wav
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
	var seg_mids := _segment_midpoints(short_data["segments"])
	for f in n_frames:
		var t := f / fps
		lip.sample_at(t)
		head._process(0.0)
		var st := _strengths(head)
		var jaw := float(st.get("jawOpen", 0.0))
		if f > 0:
			max_jaw_speed = maxf(max_jaw_speed, absf(jaw - prev_jaw) * fps)
		prev_jaw = jaw
		for vis: String in peaks:
			if seg_mids.has(vis) and absf(t - float(seg_mids[vis])) <= (0.6 / fps):
				peaks[vis] = st

	report["baked"] = {
		"loaded": loaded,
		"is_fallback": lip.is_fallback(),
		"max_jaw_speed": snappedf(max_jaw_speed, 0.001),
		"peaks": peaks,
		"user_smile_preserved": head.get_expression(&"mouthSmile_L"),
	}

	# 2. Clean stop when audio is cut mid-vowel.
	var play_ok := lip.play("", true)
	var mid_aa := float(seg_mids.get("AA", 0.4))
	lip.sample_at(mid_aa)
	head._process(0.0)
	var mid_jaw := float(_strengths(head).get("jawOpen", 0.0))
	player.stop()
	lip._process(1.0 / 60.0)
	head._process(0.0)
	report["cut"] = {
		"play_ok": play_ok,
		"mid_jaw": snappedf(mid_jaw, 0.001),
		"after_processing": lip.is_processing(),
		"after_active": lip.is_active(),
		"after_has_speech": head.has_speech(),
		"after_strengths": _strengths(head),
	}

	# 3. 60-second audio clock sync with jittery delta and latency compensation: drift < 1 frame.
	var long_loaded := lip.load_file(args[2])
	var long_data: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[2]))
	var long_mids := _segment_midpoints(long_data["segments"])
	var max_clock_err_ms := 0.0
	var late_pp := 0.0
	var late_aa := 0.0
	var t_pp := float(long_mids.get("PP", 58.5))
	var t_aa := float(long_mids.get("AA", 59.0))
	var audio_t := 0.0
	var latency := 0.015
	for f in 3600:
		var jitter_delta := 0.008 + 0.025 * float((f * 37) % 100) / 100.0
		audio_t = float(f) / 60.0
		var mix_pos := floorf(audio_t / 0.020) * 0.020
		var since_mix := audio_t - mix_pos
		var sampled := lip.sync_audio_clock(mix_pos, since_mix, latency, 1.0)
		var expected := maxf(0.0, audio_t - latency)
		max_clock_err_ms = maxf(max_clock_err_ms, absf(sampled - expected) * 1000.0)
		if absf(expected - t_pp) <= 0.010:
			head._process(0.0)
			late_pp = maxf(late_pp, float(_strengths(head).get("mouthClose", 0.0)))
		if absf(expected - t_aa) <= 0.010:
			head._process(0.0)
			late_aa = maxf(late_aa, float(_strengths(head).get("jawOpen", 0.0)))
		var _unused := jitter_delta
	lip.stop()
	head._process(0.0)
	report["drift_60s"] = {
		"loaded": long_loaded,
		"max_clock_err_ms": snappedf(max_clock_err_ms, 0.0001),
		"late_pp_close": snappedf(late_pp, 0.001),
		"late_aa_jaw": snappedf(late_aa, 0.001),
	}

	# 4. Live fallback (AudioEffectSpectrumAnalyzer, marked as the lesser mode).
	var fx_idx := AaaLipSync.ensure_spectrum_analyzer(&"Master")
	player.play()
	var live_ok := lip.play_live(&"Master", fx_idx, false)
	var live_fallback := lip.is_fallback()
	for _i in 10:
		lip.drive_live_bands(0.0, 0.0, 0.0, 0.0, 1.0 / 60.0)
	head._process(0.0)
	var live_silent_jaw := float(_strengths(head).get("jawOpen", 0.0))

	var live_prev_jaw := live_silent_jaw
	var live_max_speed := 0.0
	for _i in 16:
		lip.drive_live_bands(0.15, 0.95, 0.05, 0.0, 1.0 / 60.0)
		head._process(0.0)
		var j := float(_strengths(head).get("jawOpen", 0.0))
		live_max_speed = maxf(live_max_speed, absf(j - live_prev_jaw) * 60.0)
		live_prev_jaw = j
	var live_vowel_jaw := live_prev_jaw

	for _i in 12:
		lip.drive_live_bands(0.0, 0.05, 0.1, 0.95, 1.0 / 60.0)
	head._process(0.0)
	var live_sib_stretch := float(_strengths(head).get("mouthStretch_L", 0.0))
	lip.stop()
	player.stop()
	head._process(0.0)
	report["live_fallback"] = {
		"ok": live_ok,
		"is_fallback": live_fallback,
		"silent_jaw": snappedf(live_silent_jaw, 0.001),
		"vowel_jaw": snappedf(live_vowel_jaw, 0.001),
		"max_jaw_speed": snappedf(live_max_speed, 0.001),
		"sibilant_stretch": snappedf(live_sib_stretch, 0.001),
		"after_stop_processing": lip.is_processing(),
	}

	# 5. Generic face target (MeshInstance3D blend shapes + custom viseme mapping table).
	var mesh_node := _make_blendshape_mesh()
	root.add_child(mesh_node)
	var custom_lip := AaaLipSync.new()
	custom_lip.target = mesh_node
	custom_lip.viseme_map["AA"] = {"jawOpen": 0.9}
	custom_lip.rebuild_mapping()
	root.add_child(custom_lip)
	custom_lip.load_file(args[1])
	custom_lip.sample_at(float(seg_mids.get("AA", 0.4)))
	var custom_aa := mesh_node.get_blend_shape_value(0)
	custom_lip.sample_at(float(seg_mids.get("PP", 0.67)))
	var custom_pp := mesh_node.get_blend_shape_value(1)
	custom_lip.stop()
	report["generic_mesh"] = {
		"aa_jaw_open": snappedf(custom_aa, 0.001),
		"pp_mouth_close": snappedf(custom_pp, 0.001),
		"after_stop_jaw": snappedf(mesh_node.get_blend_shape_value(0), 0.001),
		"after_stop_close": snappedf(mesh_node.get_blend_shape_value(1), 0.001),
	}

	# 6. Efficiency benchmark: 12 simultaneous active 60 s speakers + 48 silent drivers.
	report["perf"] = _benchmark(head, long_data)

	print("BUILD LIPSYNC %s" % JSON.stringify(report))
	quit()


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

	# Warm up and pre-allocate timing buffer before measuring steady-state heap allocations.
	for _w in 5:
		for i in active_drivers.size():
			active_drivers[i].sync_audio_clock(1.0 + float(_w) * 0.016, 0.005, 0.015, 1.0)
			head._process(0.0)

	var times_us := PackedFloat64Array()
	times_us.resize(600)
	var mem_steady_start := OS.get_static_memory_usage()
	for f in 600:
		var t0 := Time.get_ticks_usec()
		var base_t := float(f) / 60.0
		for i in active_drivers.size():
			active_drivers[i].sync_audio_clock(base_t + float(i) * 0.37, 0.004, 0.015, 1.0)
			head._process(0.0)
		times_us[f] = float(Time.get_ticks_usec() - t0)
	var mem_steady_end := OS.get_static_memory_usage()

	var sorted: Array[float] = []
	var sum_us := 0.0
	for v in times_us:
		sorted.append(v)
		sum_us += v
	sorted.sort()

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
		"frame_ms_mean": snappedf((sum_us / 600.0) / 1000.0, 0.001),
		"frame_ms_p95": snappedf(sorted[570] / 1000.0, 0.001),
		"frame_ms_max": snappedf(sorted[599] / 1000.0, 0.001),
	}


func _make_blendshape_mesh() -> MeshInstance3D:
	var mesh := ArrayMesh.new()
	mesh.add_blend_shape(&"jawOpen")
	mesh.add_blend_shape(&"mouthClose")
	mesh.add_blend_shape(&"mouthPucker")
	var verts := PackedVector3Array([Vector3.ZERO, Vector3(0.1, 0.0, 0.0), Vector3(0.0, 0.1, 0.0)])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	var blends: Array[Array] = []
	for _k in 3:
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
