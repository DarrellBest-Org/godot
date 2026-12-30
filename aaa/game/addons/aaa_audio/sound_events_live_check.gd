extends SceneTree
## Real AudioServer capture with the reference project's CC0 SFX.
## godot --headless --max-fps 120 --path game --script res://addons/aaa_audio/sound_events_live_check.gd -- OUTPUT_DIR
## Records the Master effect chain before its fader; the deterministic WAV mix check separately tests loudness.
const Pool = preload("res://addons/aaa_audio/voice_pool.gd")
const Event = preload("res://addons/aaa_audio/sound_event.gd")
const Timeline = preload("res://addons/aaa_audio/voice_timeline.gd")
func _initialize() -> void:
	_run.call_deferred()
func event(name: StringName, paths: Array[String], bus: StringName, priority: int, db: float, looping: bool, spatial: bool) -> Resource:
	var e := Event.new()
	e.event_name = name
	e.bus = bus
	e.priority = priority
	e.volume_db = db
	e.looping = looping
	e.is_3d = spatial
	e.max_voices = 4
	e.unit_size = 2.0
	e.max_distance = 30.0
	e.no_repeat_window = 2
	e.pitch_jitter = 0.03 if not looping else 0.0
	for path in paths:
		var s: AudioStream = load(path)
		if s is AudioStreamOggVorbis and looping:
			s = s.duplicate()
			s.loop = true
		e.takes.append(s)
	return e
func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1 or not DirAccess.dir_exists_absolute(args[0]):
		push_error("Pass one existing absolute output directory")
		quit.call_deferred(2)
		return
	var out := args[0]
	var world := Node3D.new()
	root.add_child(world)
	var listener := AudioListener3D.new()
	world.add_child(listener)
	listener.make_current()
	var camera := Camera3D.new()
	world.add_child(camera)
	camera.make_current()
	var pool := Pool.new()
	pool.max_voices = 4
	pool.auto_process = false
	pool.set_seed(37)
	world.add_child(pool)
	pool.set_listener(listener)
	pool.enable_timeline(720)
	var beds: Array[String] = ["res://audio/ambience/ventilation_shaft_loop.ogg"]
	var wind: Array[String] = ["res://audio/ambience/hull_resonance_wind_loop.ogg"]
	var steps: Array[String] = []
	var drips: Array[String] = []
	var creaks: Array[String] = []
	for i in range(1, 9):
		steps.append("res://audio/footsteps/concrete_shoe_run_%02d.ogg" % i)
	for i in range(1, 7):
		drips.append("res://audio/oneshots/drip_%02d.wav" % i)
	for i in range(1, 5):
		creaks.append("res://audio/oneshots/creak_%02d.wav" % i)
	var amb := event(&"vent", beds, &"Ambience", 65, -5.0, true, false)
	var hum := event(&"wind", wind, &"Ambience", 10, -9.0, true, false)
	var step_e := event(&"footstep", steps, &"SFX", 70, -3.0, false, true)
	var drip_e := event(&"drip", drips, &"SFX", 55, -6.0, false, true)
	var creak := event(&"creak", creaks, &"SFX", 100, -4.0, false, true)
	creak.ducking_tag = &"creak"
	for e in [amb, hum, step_e, drip_e, creak]:
		pool.register_event(e)
	pool.get_ducking().add_rule(&"creak_duck", &"creak", &"Ambience", -10.0, 0.08, 0.15, 0.45)
	var rec := AudioEffectRecord.new()
	rec.format = AudioStreamWAV.FORMAT_16_BITS
	AudioServer.add_bus_effect(0, rec)
	rec.set_recording_active(true)
	var h_amb: int = pool.play(&"vent")
	var h_hum: int = pool.play(&"wind")
	var was_virtual := false
	var rejoined := false
	var duck_min := 0.0
	var prev_t := 0.0
	var played := 0
	var start := Time.get_ticks_msec()
	# Actual mixer clock, not the pool's separately implemented offline capture.
	while Time.get_ticks_msec() - start < 10000:
		await process_frame
		var t := float(Time.get_ticks_msec() - start) / 1000.0
		var dt := maxf(0.0, t - prev_t)
		prev_t = t
		listener.position = Vector3(t * 0.2, 0, 0)
		if t > 0.6 and t < 5.8 and int((t + 0.0001) / 0.47) > played:
			played += 1
			pool.play_at(&"footstep", listener.position + Vector3(-0.6 if played % 2 else 0.6, -0.8, -1.0))
			if played in [3, 7, 10]:
				pool.play_at(&"drip", listener.position + Vector3(2, 0, -1))
			if played in [5, 6]:
				pool.play_at(&"creak", listener.position + Vector3(-1.5, 0, -1))
		pool.step(dt)
		if pool.is_virtual(h_hum):
			was_virtual = true
		elif was_virtual and pool.is_physical(h_hum):
			rejoined = true
		duck_min = minf(duck_min, pool.get_ducking().get_bus_attenuation_db(&"Ambience"))
	rec.set_recording_active(false)
	var recording := rec.get_recording()
	var err := recording.save_to_wav(out.path_join("actual_gameplay_mix.wav")) if recording else ERR_INVALID_DATA
	var png := Timeline.render_image(pool.get_timeline_snapshot(), 960, 360)
	png.save_png(out.path_join("actual_gameplay_timeline.png"))
	print("LIVE_MIX ", JSON.stringify({"save_error":err,"duration":recording.get_length() if recording else 0.0,"played_steps":played,"virtualized":was_virtual,"rejoined":rejoined,"duck_min_db":duck_min}))
	pool.stop_all(false)
	await create_timer(0.50).timeout
	AudioServer.remove_bus_effect(0, AudioServer.get_bus_effect_count(0) - 1)
	world.queue_free()
	await create_timer(0.50).timeout
	await process_frame
	quit.call_deferred(0 if err == OK else 1)
