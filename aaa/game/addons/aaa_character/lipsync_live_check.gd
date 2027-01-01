extends SceneTree

func _initialize() -> void:
	_run.call_deferred()

func _run() -> void:
	AaaHair.at_once = true
	var args := OS.get_cmdline_user_args()
	var fixture := args[0]
	var mode := args[1]
	var fps := int(args[2])
	var curves := args[3]
	var portrait := (load("res://slices/portrait/portrait.tscn") as PackedScene).instantiate()
	root.add_child(portrait)
	var head := portrait.get_node("Head") as AaaHead
	var audio := AudioStreamPlayer.new()
	audio.stream = AudioStreamWAV.load_from_file(fixture + "/dialogue.wav")
	root.add_child(audio)
	var lip := AaaLipSync.new()
	lip.target = head
	lip.audio_player = audio
	root.add_child(lip)
	if not lip.load_file(fixture + "/" + curves + ".json") or audio.stream == null:
		quit(2)
		return
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = fps
	for i in range(15):
		await process_frame
	audio.play()
	lip.play("", false)
	var elapsed := 0.0
	var origin := Time.get_ticks_msec()
	var stalled := false
	var seek_fwd := false
	var seek_back := false
	var errors: Array[float] = []
	var events: Array[Dictionary] = []
	var last := 0.0
	var closures := 0
	var max_close := 0.0
	var n := 0
	var duration := audio.stream.get_length()
	while audio.playing and elapsed < duration + 5.0:
		await process_frame
		elapsed = (Time.get_ticks_msec() - origin) / 1000.0
		if mode == "live":
			if not stalled and elapsed >= 0.75:
				var a := audio.get_playback_position()
				OS.delay_msec(400)
				stalled = true
				events.append({"type":"stall","before":a,"after":audio.get_playback_position()})
			if not seek_fwd and elapsed >= 1.55:
				audio.seek(3.0)
				seek_fwd = true
				events.append({"type":"forward_seek","requested":3.0})
			if not seek_back and elapsed >= 2.15:
				audio.seek(0.30)
				seek_back = true
				events.append({"type":"backward_seek","requested":0.30})
			if not audio.playing:
				break
			var p := audio.get_playback_position()
			var since := AudioServer.get_time_since_last_mix()
			var cap := minf(maxf(since + AudioServer.get_time_to_next_mix(), 0.0), AaaLipSync.MAX_MIX_EXTRAPOLATION)
			var ref := maxf(0.0, p + clampf(since, 0.0, cap) - AudioServer.get_output_latency())
			lip._process(1.0 / fps)
			var t := lip.get_last_time()
			var err := absf(t-ref)*1000.0
			errors.append(err)
			if absf(t-last)>0.2:
				events.append({"type":"clock_jump","audio_pos":p,"lip":t,"ref":ref,"error_ms":err})
			last = t
		var w := lip.get_viseme_weights()
		if w.size()>1 and w[1]>0.5:
			closures += 1
		var sw := lip.get_shape_weights()
		if sw.size()>0:
			for value in sw:
				max_close = maxf(max_close, value)
		n += 1
		if mode == "movie" and n >= ceili(duration*fps)+4:
			break
	lip.stop()
	audio.stop()
	for i in range(12):
		await process_frame
	errors.sort()
	print("LIVE LIPSYNC ", JSON.stringify({"mode":mode,"fps":fps,"curve":curves,"samples":n,"events":events,"median_ms":errors[int(errors.size()/2)] if errors.size()>0 else 0,"p95_ms":errors[mini(errors.size()-1,int(errors.size()*0.95))] if errors.size()>0 else 0,"max_ms":errors.back() if errors.size()>0 else 0,"pp_frames":closures,"max_shape":max_close,"duration":duration,"render_device":RenderingServer.get_video_adapter_name()}))
	quit(0)
