extends SceneTree
## Verification harness for `addons/aaa_text/` (`tests/test_subtitles.py`):
##
##     godot --headless --path game --script res://addons/aaa_text/subtitle_check.gd -- <work_dir> main
##     godot --path game --script res://addons/aaa_text/subtitle_check.gd -- <out_dir> render
##
## Prints one JSON line `BUILD SUBTITLES {json}` (headless) or `BUILD SUBTITLES_RENDER {json}` (rendered).

const SubtitleTrack := preload("res://addons/aaa_text/subtitle_track.gd")
const SubtitleView := preload("res://addons/aaa_text/subtitle_view.gd")

const SAMPLE_SRT := (
	"\ufeff1\r\n"
	+ "00:00:00,200 --> 00:00:01,800\r\n"
	+ "Alice: <i>Hold position</i> near the east gate.\r\n\r\n"
	+ "2\r\n"
	+ "00:00:02,000 --> 00:00:04,000\r\n"
	+ "Alice: Do you hear that on the roof?\r\n\r\n"
	+ "3\r\n"
	+ "00:00:02,200 --> 00:00:03,800\r\n"
	+ "Bob: Keep your head down &amp; stay quiet.\r\n\r\n"
	+ "4\r\n"
	+ "00:00:05,000 --> 00:00:06,500\r\n"
	+ "[metal door slams]\r\n\r\n"
	+ "5\r\n"
	+ "00:00:07,000 --> 00:00:09,000\r\n"
	+ "سارة: مرحباً بكم في المدينة.\r\n"
)

const SAMPLE_VTT := (
	"WEBVTT - Sample dialogue\n"
	+ "Kind: captions\n\n"
	+ "NOTE comment block ignored by parser\n"
	+ "even across multiple lines\n\n"
	+ "STYLE\n"
	+ "::cue { color: white; }\n\n"
	+ "intro\n"
	+ "00:00.500 --> 00:02.000 align:center line:85%\n"
	+ "<v Alice>Check the corridor &lt;north&gt;.\n\n"
	+ "00:00:01.000 --> 00:00:02.500\n"
	+ "<v Bob>Copy that.\n\n"
	+ "sfx_1\n"
	+ "00:03.000 --> 00:04.250\n"
	+ "<c.sfx>[distant thunder]</c>\n\n"
	+ "rtl_1\n"
	+ "00:04.500 --> 00:06.000\n"
	+ "<v דוד>שלום עולם\n"
)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() != 2 or not (args[1] in ["main", "render"]):
		push_error("usage: subtitle_check.gd -- <dir> <main|render>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	if args[1] == "main":
		var report := await _run_main(args[0])
		print("BUILD SUBTITLES " + JSON.stringify(report))
	else:
		var render_report := await _run_render(args[0])
		print("BUILD SUBTITLES_RENDER " + JSON.stringify(render_report))
	await process_frame
	quit(0)


func _run_main(work_dir: String) -> Dictionary:
	return {
		"formats": _check_formats(work_dir),
		"malformed": _check_malformed(work_dir),
		"audio_sync": await _check_audio_sync(),
		"stacking_and_wrap": await _check_stacking_and_wrap(),
		"reading_speed": await _check_reading_speed(),
		"rtl": await _check_rtl(),
		"sound_and_arrows": await _check_sound_and_arrows(),
		"sizes_and_backgrounds": await _check_sizes_and_backgrounds(),
		"perf": await _check_perf(),
	}


func _check_formats(work_dir: String) -> Dictionary:
	var srt_path := work_dir.path_join("dialogue.srt")
	var vtt_path := work_dir.path_join("dialogue.vtt")
	_write_text(srt_path, SAMPLE_SRT)
	_write_text(vtt_path, SAMPLE_VTT)
	var srt_a := SubtitleTrack.load_file(srt_path)
	var srt_b := SubtitleTrack.load_srt(srt_path)
	var vtt_a := SubtitleTrack.load_file(vtt_path)
	var vtt_b := SubtitleTrack.load_vtt(vtt_path)
	var srt_cues_a: Array[Dictionary] = []
	var srt_cues_b: Array[Dictionary] = []
	var vtt_cues_a: Array[Dictionary] = []
	var vtt_cues_b: Array[Dictionary] = []
	if bool(srt_a["ok"]):
		srt_cues_a = _dump_track(srt_a["track"])
	if bool(srt_b["ok"]):
		srt_cues_b = _dump_track(srt_b["track"])
	if bool(vtt_a["ok"]):
		vtt_cues_a = _dump_track(vtt_a["track"])
	if bool(vtt_b["ok"]):
		vtt_cues_b = _dump_track(vtt_b["track"])
	var view_tmp := SubtitleView.new()
	var c1 := view_tmp.get_speaker_color("Alice")
	var c2 := view_tmp.get_speaker_color("Alice")
	var c3 := view_tmp.get_speaker_color("Bob")
	view_tmp.free()

	# Markup edge cases: prose `< ... >`, `<var foo>` not misparsed as `<v>`, `<v.class Speaker>`, and O(L) 100 KiB cue.
	var prose_res := SubtitleTrack.parse_srt("1\n00:00:01,000 --> 00:00:02,000\nif a < b and c > d\n")
	var prose_text := String(prose_res["track"].get_cue(0)["text"]) if bool(prose_res["ok"]) else ""
	var var_vtt := SubtitleTrack.parse_vtt("WEBVTT\n\n00:01.000 --> 00:02.000\n<var foo>bar\n\n00:03.000 --> 00:04.000\n<v.loud Alice>Watch out</v>\n")
	var var_speaker := String(var_vtt["track"].get_cue(0)["speaker"]) if bool(var_vtt["ok"]) else "ERR"
	var var_text := String(var_vtt["track"].get_cue(0)["text"]) if bool(var_vtt["ok"]) else ""
	var vclass_speaker := String(var_vtt["track"].get_cue(1)["speaker"]) if bool(var_vtt["ok"]) else ""
	var vclass_text := String(var_vtt["track"].get_cue(1)["text"]) if bool(var_vtt["ok"]) else ""
	var big_chunk := "<i>alpha</i> " + "x".repeat(100000) + " <b>omega</b>"
	var t_big0 := Time.get_ticks_usec()
	var big_res := SubtitleTrack.parse_srt("1\n00:00:01,000 --> 00:00:02,000\n" + big_chunk + "\n")
	var big_ms := float(Time.get_ticks_usec() - t_big0) / 1000.0
	var big_len := String(big_res["track"].get_cue(0)["text"]).length() if bool(big_res["ok"]) else 0

	return {
		"srt_ok": bool(srt_a["ok"]),
		"srt_format": String(srt_a.get("format", "")),
		"srt_cues": srt_cues_a,
		"srt_deterministic": JSON.stringify(srt_cues_a) == JSON.stringify(srt_cues_b),
		"vtt_ok": bool(vtt_a["ok"]),
		"vtt_format": String(vtt_a.get("format", "")),
		"vtt_cues": vtt_cues_a,
		"vtt_deterministic": JSON.stringify(vtt_cues_a) == JSON.stringify(vtt_cues_b),
		"speaker_color_deterministic": c1 == c2,
		"speaker_colors_distinct": c1 != c3,
		"prose_angles": prose_text,
		"var_tag_speaker": var_speaker,
		"var_tag_text": var_text,
		"vclass_speaker": vclass_speaker,
		"vclass_text": vclass_text,
		"large_cue_ms": snappedf(big_ms, 0.01),
		"large_cue_len": big_len,
	}


func _check_malformed(work_dir: String) -> Dictionary:
	var cases := {
		"srt_empty": {"fmt": "srt", "src": "   \n\n"},
		"srt_bad_index": {"fmt": "srt", "src": "1\n00:00:01,000 --> 00:00:02,000\nOK\n\nNOT_A_NUM\n00:00:03,000 --> 00:00:04,000\nLine\n"},
		"srt_missing_timing": {"fmt": "srt", "src": "1\n00:00:01,000 --> 00:00:02,000\nOK\n\n2\n\n"},
		"srt_bad_timestamp_dot": {"fmt": "srt", "src": "1\n00:00:01.000 --> 00:00:02.000\nDot instead of comma\n"},
		"srt_seconds_65": {"fmt": "srt", "src": "1\n00:00:01,000 --> 00:00:02,000\nOK\n\n2\n00:00:65,000 --> 00:01:08,000\nBad sec\n"},
		"srt_reversed_range": {"fmt": "srt", "src": "1\n00:00:05,000 --> 00:00:03,000\nBackwards\n"},
		"srt_huge_hours": {"fmt": "srt", "src": "1\n99999999999999999999:00:00,000 --> 99999999999999999999:00:01,000\nOverflow\n"},
		"srt_empty_cue": {"fmt": "srt", "src": "1\n00:00:01,000 --> 00:00:02,000\nOK\n\n2\n00:00:03,000 --> 00:00:04,000\n\n"},
		"vtt_missing_header": {"fmt": "vtt", "src": "NOTVTT\n\n00:01.000 --> 00:02.000\nHi\n"},
		"vtt_no_blank_after_header": {"fmt": "vtt", "src": "WEBVTT\n00:01.000 --> 00:02.000\nHi\n"},
		"vtt_comma_timestamp": {"fmt": "vtt", "src": "WEBVTT\n\n00:01,000 --> 00:02,000\nComma in VTT\n"},
		"vtt_bad_setting": {"fmt": "vtt", "src": "WEBVTT\n\n00:01.000 --> 00:02.000 bogus:1\nBad setting\n"},
		"vtt_reversed_range": {"fmt": "vtt", "src": "WEBVTT\n\n00:01.000 --> 00:02.000\nOK\n\ncue2\n00:04.000 --> 00:04.000\nZero dur\n"},
	}
	var out := {}
	for name: String in cases:
		var item: Dictionary = cases[name]
		var res := SubtitleTrack.parse_text(String(item["src"]), String(item["fmt"]))
		out[name] = {"ok": bool(res["ok"]), "code": String(res.get("code", "")), "line": int(res.get("line", -1))}
	var missing := SubtitleTrack.load_file(work_dir.path_join("does_not_exist.srt"))
	out["missing_file"] = {"ok": bool(missing["ok"]), "code": String(missing.get("code", "")), "line": int(missing.get("line", -1))}
	return out


func _check_audio_sync() -> Dictionary:
	var parsed := SubtitleTrack.parse_srt(SAMPLE_SRT)
	var track: SubtitleTrack = parsed["track"]
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 8000
	wav.stereo = false
	var pcm := PackedByteArray()
	pcm.resize(8000 * 2 * 10)  # 10.0 seconds silent PCM
	wav.data = pcm

	var player := AudioStreamPlayer.new()
	player.stream = wav
	root.add_child(player)

	var view := SubtitleView.new()
	view.reading_speed_cps = 0.0  # test exact authored cue boundaries
	view.min_cue_duration_sec = 0.0
	root.add_child(view)
	await process_frame

	var idle_before_bind := not view.is_processing() and view.get_displayed_rows().is_empty()
	view.bind_audio(player, track)
	var idle_after_bind_stopped := not view.is_processing() and view.get_displayed_rows().is_empty()

	view.play_audio(0.5)
	await process_frame
	var at_0_5 := _row_speakers_and_texts(view)
	var proc_while_playing := view.is_processing()

	# Seek directly on the AudioStreamPlayer while playing -> overlapping Alice + Bob at 2.5 s.
	player.seek(2.5)
	await process_frame
	var at_2_5_playing := _row_speakers_and_texts(view)

	# Pause directly on AudioStreamPlayer -> cues must stay visible at 2.5 s.
	player.stream_paused = true
	await process_frame
	await process_frame
	var at_2_5_paused := _row_speakers_and_texts(view)
	var paused_flag := player.stream_paused

	# Seek while paused to 5.5 s -> sound caption [metal door slams], still paused.
	view.seek_audio(5.5)
	await process_frame
	var at_5_5_paused := _row_speakers_and_texts(view)
	var still_paused := player.stream_paused

	# Resume directly on AudioStreamPlayer.
	player.stream_paused = false
	await process_frame
	var at_5_5_resumed := _row_speakers_and_texts(view)
	var playing_after_resume := player.playing

	# Backward seek directly on AudioStreamPlayer back to 0.5 s.
	player.seek(0.5)
	await process_frame
	var at_0_5_seek_back := _row_speakers_and_texts(view)

	# Stop directly on AudioStreamPlayer -> clears cues and disables _process.
	player.stop()
	await process_frame
	await process_frame
	var after_stop_rows := _row_speakers_and_texts(view)
	var idle_after_stop := not view.is_processing()

	view.play_audio(0.5)
	player.stop()
	view.sync_audio()
	view.show_sound_captions = false
	var after_external_stop := _row_speakers_and_texts(view)
	view.show_sound_captions = true

	# Language/track swap while paused -> translated cue appears immediately without advancing time.
	var translated := SubtitleTrack.new()
	translated.add_cue(0.2, 1.8, "Maintenez la position.", "Alice")
	translated.finalize()
	view.play_audio(0.5)
	await process_frame
	view.pause_audio(true)
	view.track = translated
	var after_paused_track_swap := _row_speakers_and_texts(view)
	view.stop_audio()
	await process_frame

	# Freeing a bound AudioStreamPlayer while playing must clear frozen rows and disable _process.
	var temp_player := AudioStreamPlayer.new()
	temp_player.stream = wav
	root.add_child(temp_player)
	view.bind_audio(temp_player, track)
	view.play_audio(0.5)
	await process_frame
	var before_free_count := view.get_displayed_rows().size()
	temp_player.queue_free()
	await process_frame
	await process_frame
	var after_free_rows := _row_speakers_and_texts(view)
	var idle_after_free := not view.is_processing()

	# Backward seek across > 32 short cues back into an earlier long cue [0.0, 9.0].
	var long_track := SubtitleTrack.new()
	long_track.add_cue(0.0, 9.0, "Long background narration.", "Narrator")
	for k in 36:
		var s := 0.1 * float(k + 1)
		long_track.add_cue(s, s + 0.08, "Blip %d" % k, "Radio")
	long_track.finalize()
	view.track = long_track
	view.set_time(9.5)
	var at_9_5_count := view.get_displayed_rows().size()
	view.set_time(8.0)
	var after_seek_back_36 := _row_speakers_and_texts(view)

	# Manual track swap while driven by set_time() refreshes visible text immediately.
	var manual_alt := SubtitleTrack.new()
	manual_alt.add_cue(0.0, 9.0, "Narration traduite.", "Narrator")
	manual_alt.finalize()
	view.track = manual_alt
	var after_manual_track_swap := _row_speakers_and_texts(view)

	view.queue_free()
	player.queue_free()
	await process_frame
	return {
		"idle_before_bind": idle_before_bind,
		"idle_after_bind_stopped": idle_after_bind_stopped,
		"proc_while_playing": proc_while_playing,
		"at_0_5": at_0_5,
		"at_2_5_playing": at_2_5_playing,
		"at_2_5_paused": at_2_5_paused,
		"paused_flag": paused_flag,
		"at_5_5_paused": at_5_5_paused,
		"still_paused": still_paused,
		"at_5_5_resumed": at_5_5_resumed,
		"playing_after_resume": playing_after_resume,
		"at_0_5_seek_back": at_0_5_seek_back,
		"after_stop_rows": after_stop_rows,
		"idle_after_stop": idle_after_stop,
		"after_external_stop": after_external_stop,
		"after_paused_track_swap": after_paused_track_swap,
		"before_free_count": before_free_count,
		"after_free_rows": after_free_rows,
		"idle_after_free": idle_after_free,
		"at_9_5_count": at_9_5_count,
		"after_seek_back_36": after_seek_back_36,
		"after_manual_track_swap": after_manual_track_swap,
	}


func _check_stacking_and_wrap() -> Dictionary:
	var host := Control.new()
	host.size = Vector2(1280.0, 720.0)
	root.add_child(host)

	var track := SubtitleTrack.new()
	track.add_cue(
		0.0, 5.0,
		"Move along the flooded corridor toward the north stairwell before the backup generator fails completely.",
		"Alice",
	)
	track.add_cue(
		0.2, 5.0,
		"SupercalifragilisticexpialidociousAntidisestablishmentarianism",
		"Bob",
	)
	track.add_cue(0.4, 5.0, "Copy, holding the hatch open for ten seconds.", "Commander Vance")
	track.add_sound_cue(0.6, 5.0, "[distant siren wailing across the courtyard]", -90.0)
	track.finalize()

	var view := SubtitleView.new()
	view.text_size = SubtitleView.TextSize.DEFAULT
	view.set_speaker_color("Alice", Color(0.4, 0.85, 1.0, 1.0))
	view.set_speaker_color("Bob", Color(1.0, 0.78, 0.35, 1.0))
	view.track = track
	host.add_child(view)
	await process_frame
	view.set_time(1.0)
	await process_frame
	await process_frame

	var rows := view.get_displayed_rows()
	var max_visual_chars := 0
	var non_overlapping := true
	var inside_viewport := true
	var prev_bottom := -INF
	var row_speakers: Array[String] = []
	var color_set := {}
	for row in rows:
		var mc := int(row["max_line_chars"])
		if mc > max_visual_chars:
			max_visual_chars = mc
		var r: Rect2 = row["panel_rect"]
		if r.position.y < prev_bottom - 0.5:
			non_overlapping = false
		prev_bottom = r.end.y
		if r.position.x < -0.5 or r.end.x > 1280.5 or r.position.y < -0.5 or r.end.y > 720.5:
			inside_viewport = false
		var sp := String(row["speaker"])
		row_speakers.append(sp)
		if not sp.is_empty():
			var c: Color = row["speaker_color"]
			color_set[sp] = [snappedf(c.r, 0.01), snappedf(c.g, 0.01), snappedf(c.b, 0.01)]

	var direct_wrapped := SubtitleTrack.wrap_lines(
		"First paragraph with many words that definitely exceed forty two characters on one line.\n"
		+ "Second\tparagraph   with   extra\tspaces   and   anUnbrokenTokenExceedingFortyTwoCharactersRightHere12345",
		42,
	)
	var direct_max := 0
	for ln in direct_wrapped:
		if ln.length() > direct_max:
			direct_max = ln.length()

	host.queue_free()
	await process_frame
	return {
		"row_count": rows.size(),
		"speakers": row_speakers,
		"speaker_colors": color_set,
		"max_visual_chars": max_visual_chars,
		"direct_wrap_max_chars": direct_max,
		"direct_wrap_line_count": direct_wrapped.size(),
		"non_overlapping": non_overlapping,
		"inside_viewport": inside_viewport,
	}


func _check_reading_speed() -> Dictionary:
	var track := SubtitleTrack.new()
	# 43 characters authored for 1.0 s -> needs 43/17 = 2.5294 s at 17 cps (end 3.5294 s).
	track.add_cue(1.0, 2.0, "Hold the perimeter until the convoy clears.", "Alice")
	# Same speaker returns at 4.0 s -> clamps slow reading speed (12 cps would want 4.5833 s) to 4.0 s.
	track.add_cue(4.0, 5.5, "Moving up now.", "Alice")
	# Very short 2-char cue (0.2 s) -> min_cue_duration_sec (1.0 s) extends to 6.0 + 1.0 = 7.0 s.
	track.add_cue(6.0, 6.2, "No", "Bob")
	# Overlapping authored cues from the same speaker: [10.0, 11.5] and [11.0, 13.0].
	# Reading-speed clamp must NEVER shrink cue 3 below its authored end 11.5 s.
	track.add_cue(10.0, 11.5, "Hold the perimeter until the convoy clears.", "Charlie")
	track.add_cue(11.0, 13.0, "Second overlapping line.", "Charlie")
	track.finalize()

	var view := SubtitleView.new()
	view.reading_speed_cps = 17.0
	view.min_cue_duration_sec = 1.0
	view.max_reading_extension_sec = 3.0
	view.track = track
	root.add_child(view)
	await process_frame

	var end_17 := view.effective_end_time(0)
	var end_short := view.effective_end_time(2)
	var end_same_speaker_overlap := view.effective_end_time(3)
	view.set_time(2.8)
	var visible_at_2_8_17cps := view.get_displayed_rows().size() == 1

	view.reading_speed_cps = 12.0
	var end_12_clamped := view.effective_end_time(0)

	view.reading_speed_cps = 0.0
	view.min_cue_duration_sec = 0.0
	var end_off := view.effective_end_time(0)
	view.set_time(2.8)
	var visible_at_2_8_off := view.get_displayed_rows().size() == 1

	view.queue_free()
	await process_frame
	return {
		"end_17cps": snappedf(end_17, 0.0001),
		"end_12cps_clamped_by_same_speaker": snappedf(end_12_clamped, 0.0001),
		"end_short_min_dur": snappedf(end_short, 0.0001),
		"end_same_speaker_overlap": snappedf(end_same_speaker_overlap, 0.0001),
		"end_off": snappedf(end_off, 0.0001),
		"visible_at_2_8_17cps": visible_at_2_8_17cps,
		"visible_at_2_8_off": visible_at_2_8_off,
	}


func _check_rtl() -> Dictionary:
	var host := Control.new()
	host.size = Vector2(1280.0, 720.0)
	root.add_child(host)

	var track := SubtitleTrack.new()
	track.add_cue(0.0, 3.0, "مرحباً بكم في المدينة.", "سارة")
	track.add_cue(0.0, 3.0, "שלום עולם", "דוד")
	track.add_cue(0.0, 3.0, "Stay behind the wall.", "Alice")
	track.finalize()

	var view := SubtitleView.new()
	view.track = track
	host.add_child(view)
	await process_frame
	view.set_time(1.0)
	await process_frame
	await process_frame

	var rows := view.get_displayed_rows()
	var summary: Array[Dictionary] = []
	for r in rows:
		summary.append({
			"speaker": String(r["speaker"]),
			"is_rtl": bool(r["is_rtl"]),
			"layout_rtl": bool(r["layout_rtl"]),
			"text_direction": int(r["text_direction"]),
			"horizontal_alignment": int(r["horizontal_alignment"]),
			"speaker_x": snappedf(float(r["speaker_x"]), 0.1),
			"body_x": snappedf(float(r["body_x"]), 0.1),
		})
	host.queue_free()
	await process_frame
	return {
		"rows": summary,
		"rtl_const": int(Control.TEXT_DIRECTION_RTL),
		"ltr_const": int(Control.TEXT_DIRECTION_LTR),
		"align_right_const": int(HORIZONTAL_ALIGNMENT_RIGHT),
	}


func _check_sound_and_arrows() -> Dictionary:
	var identity := Transform3D.IDENTITY
	var rotated_right_90 := Transform3D(Basis(Vector3.UP, -PI * 0.5), Vector3.ZERO)  # facing +X
	var pitched_down_60 := Transform3D(Basis(Vector3.RIGHT, -PI / 3.0), Vector3.ZERO)  # pitched 60 deg down
	var pitched_down_90 := Transform3D(Basis(Vector3.RIGHT, -PI * 0.5), Vector3.ZERO)  # straight down
	var scaled_listener := Transform3D(Basis.IDENTITY.scaled(Vector3(3.0, 1.0, 1.0)), Vector3.ZERO)
	var bearings := {
		"ahead": {"deg": snappedf(SubtitleView.compute_bearing_deg(identity, Vector3(0, 0, -10)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(identity, Vector3(0, 0, -10)))},
		"right": {"deg": snappedf(SubtitleView.compute_bearing_deg(identity, Vector3(10, 0, 0)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(identity, Vector3(10, 0, 0)))},
		"left": {"deg": snappedf(SubtitleView.compute_bearing_deg(identity, Vector3(-10, 0, 0)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(identity, Vector3(-10, 0, 0)))},
		"behind": {"deg": snappedf(absf(SubtitleView.compute_bearing_deg(identity, Vector3(0, 0, 10))), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(identity, Vector3(0, 0, 10)))},
		"front_right": {"deg": snappedf(SubtitleView.compute_bearing_deg(identity, Vector3(10, 0, -10)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(identity, Vector3(10, 0, -10)))},
		"back_left": {"deg": snappedf(SubtitleView.compute_bearing_deg(identity, Vector3(-10, 0, 10)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(identity, Vector3(-10, 0, 10)))},
		"rotated_facing_plus_x_source_at_plus_x": {"deg": snappedf(SubtitleView.compute_bearing_deg(rotated_right_90, Vector3(10, 0, 0)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(rotated_right_90, Vector3(10, 0, 0)))},
		"pitched_down_60_behind_ground": {"deg": snappedf(absf(SubtitleView.compute_bearing_deg(pitched_down_60, Vector3(0, -5, 2))), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(pitched_down_60, Vector3(0, -5, 2)))},
		"pitched_down_90_behind_ground": {"deg": snappedf(absf(SubtitleView.compute_bearing_deg(pitched_down_90, Vector3(0, -5, 2))), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(pitched_down_90, Vector3(0, -5, 2)))},
		"non_uniform_scale_front_right": {"deg": snappedf(SubtitleView.compute_bearing_deg(scaled_listener, Vector3(10, 0, -10)), 0.1), "sym": SubtitleView.direction_symbol(SubtitleView.compute_bearing_deg(scaled_listener, Vector3(10, 0, -10)))},
	}

	var listener_node := Node3D.new()
	var source_node := Node3D.new()
	source_node.position = Vector3(-10.0, 0.0, 0.0)  # directly left of identity listener (-90 deg)
	root.add_child(listener_node)
	root.add_child(source_node)

	var view := SubtitleView.new()
	view.listener = listener_node
	root.add_child(view)
	await process_frame

	var silent := AudioStreamPlayer.new()
	root.add_child(silent)
	view.bind_audio(silent)
	view.push_sound_caption("[glass shatters]", 0.25, NAN, source_node)
	var live_rows := view.get_displayed_rows()
	var live_proc_on := view.is_processing()
	var live_deg := float(live_rows[0]["direction_deg"]) if not live_rows.is_empty() else NAN
	var live_sym := String(live_rows[0]["direction_symbol"]) if not live_rows.is_empty() else ""
	var live_arrow_vis := bool(live_rows[0]["arrow_visible"]) if not live_rows.is_empty() else false

	source_node.position = Vector3(10.0, 0.0, 0.0)
	view._process(0.01)
	var moved := view.get_displayed_rows()
	var moved_sym := String(moved[0]["direction_symbol"]) if not moved.is_empty() else ""

	# Advance past TTL -> caption must vanish and _process must turn off automatically.
	view._process(0.30)
	var after_expire_count := view.get_displayed_rows().size()
	var after_expire_proc := view.is_processing()
	view.unbind_audio()
	silent.queue_free()

	# Filter toggle: show_sound_captions = false must keep speech visible even behind 10 concurrent sound cues.
	var track := SubtitleTrack.new()
	track.add_cue(0.0, 5.0, "Hello there.", "Alice")
	for k in 10:
		track.add_sound_cue(0.1 * float(k + 1), 5.0, "[sound %d]" % k, 90.0)
	track.finalize()
	view.track = track
	view.set_time(2.0)
	var with_sfx := view.get_displayed_rows().size()
	view.show_sound_captions = false
	var without_sfx_rows := _row_speakers_and_texts(view)
	var without_sfx := without_sfx_rows.size()

	view.queue_free()
	listener_node.queue_free()
	source_node.queue_free()
	await process_frame
	return {
		"bearings": bearings,
		"live_proc_on": live_proc_on,
		"live_deg": snappedf(live_deg, 0.1),
		"live_sym": live_sym,
		"live_arrow_vis": live_arrow_vis,
		"moved_sym": moved_sym,
		"after_expire_count": after_expire_count,
		"after_expire_proc": after_expire_proc,
		"with_sfx": with_sfx,
		"without_sfx": without_sfx,
		"without_sfx_rows": without_sfx_rows,
	}


func _check_sizes_and_backgrounds() -> Dictionary:
	var bg_alphas := {}
	var track := _make_showcase_track()
	var host := Control.new()
	host.size = Vector2(1280.0, 720.0)
	root.add_child(host)
	var view := SubtitleView.new()
	view.track = track
	host.add_child(view)
	await process_frame
	view.set_time(1.5)
	await process_frame

	for pair: Array in [
		["none", SubtitleView.BackgroundStyle.NONE],
		["shadow_only", SubtitleView.BackgroundStyle.SHADOW_ONLY],
		["translucent", SubtitleView.BackgroundStyle.TRANSLUCENT_BOX],
		["solid", SubtitleView.BackgroundStyle.SOLID_BOX],
	]:
		var style: SubtitleView.BackgroundStyle = pair[1]
		view.background_style = style
		bg_alphas[String(pair[0])] = snappedf(view._row_stylebox.bg_color.a, 0.01)
	view.background_style = SubtitleView.BackgroundStyle.TRANSLUCENT_BOX

	var matrix := {}
	for res: Vector2i in [Vector2i(1280, 720), Vector2i(1280, 800)]:
		host.size = Vector2(res.x, res.y)
		for sp: Array in [
			["small", SubtitleView.TextSize.SMALL],
			["default", SubtitleView.TextSize.DEFAULT],
			["large", SubtitleView.TextSize.EXTRA_LARGE],
		]:
			var sp_size: SubtitleView.TextSize = sp[1]
			view.text_size = sp_size
			await process_frame
			await process_frame
			var rows := view.get_displayed_rows()
			var min_y := INF
			var max_y := -INF
			var max_w := 0.0
			var max_chars := 0
			var all_inside := rows.size() == 4
			for r in rows:
				var rect: Rect2 = r["panel_rect"]
				min_y = minf(min_y, rect.position.y)
				max_y = maxf(max_y, rect.end.y)
				max_w = maxf(max_w, rect.size.x)
				max_chars = maxi(max_chars, int(r["max_line_chars"]))
				if rect.position.x < -0.5 or rect.end.x > float(res.x) + 0.5 or rect.position.y < -0.5 or rect.end.y > float(res.y) + 0.5:
					all_inside = false
			var key := "%dx%d_%s" % [res.x, res.y, sp[0]]
			matrix[key] = {
				"font_px": view.effective_font_px(),
				"max_chars_budget": view.effective_max_chars(),
				"observed_max_chars": max_chars,
				"total_height_px": snappedf(max_y - min_y, 0.1),
				"max_width_px": snappedf(max_w, 0.1),
				"all_inside": all_inside,
			}

	host.queue_free()
	await process_frame
	return {"bg_alphas": bg_alphas, "matrix": matrix}


func _check_perf() -> Dictionary:
	# Generate a realistic 2,000-cue SRT file (500 4-way overlapping dialogue/SFX groups).
	var parts := PackedStringArray()
	parts.resize(2000)
	var speakers := ["Alice", "Bob", "Marcus", "Radio"]
	for i in 2000:
		var grp := i >> 2
		var lane := i & 3
		var s := float(grp) * 4.0 + float(lane) * 0.1
		var e := s + 3.2
		var body := "[distant footsteps on gravel]" if lane == 3 else "%s: Sector %d clear, keep moving ahead." % [speakers[lane], grp]
		parts[i] = "%d\n%s --> %s\n%s" % [i + 1, _fmt_srt(s), _fmt_srt(e), body]
	var big_srt := "\n\n".join(parts)

	var mem_before_load := OS.get_static_memory_usage()
	var t_load0 := Time.get_ticks_usec()
	var parsed := SubtitleTrack.parse_srt(big_srt)
	var load_ms := float(Time.get_ticks_usec() - t_load0) / 1000.0
	var track: SubtitleTrack = parsed["track"]

	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 8000
	wav.stereo = false
	var pcm := PackedByteArray()
	pcm.resize(8000 * 2 * 10)
	wav.data = pcm
	var player := AudioStreamPlayer.new()
	player.stream = wav
	root.add_child(player)

	var view := SubtitleView.new()
	view.track = track
	root.add_child(view)
	await process_frame
	var mem_loaded := OS.get_static_memory_usage() - mem_before_load

	# 1. Idle measurement: zero _process invocations across 5 engine frames.
	view.reset_process_call_count()
	var idle_enabled := view.is_processing()
	for _f in 5:
		await process_frame
	var idle_calls := view.get_process_call_count()

	# 2. Active steady-frame measurement with 4 lines shown on a 2,000-cue track.
	view.bind_audio(player, track)
	view.play_audio(1.5)  # All 4 lanes of group 0 are active at t = 1.5 s.
	await process_frame
	var active_rows := view.get_displayed_rows().size()
	view.set_process(false)  # step _process manually in a tight loop for accurate per-frame timing
	for _w in 50:
		view._process(1.0 / 60.0)
	var samples := PackedFloat64Array()
	samples.resize(1000)
	var mem_steady0 := OS.get_static_memory_usage()
	for k in 1000:
		var t0 := Time.get_ticks_usec()
		view._process(1.0 / 60.0)
		samples[k] = float(Time.get_ticks_usec() - t0) / 1000.0
	var alloc_delta := OS.get_static_memory_usage() - mem_steady0
	samples.sort()
	var cpu_median := samples[500]
	var cpu_p95 := samples[950]

	# 3. Steady-frame measurement with 4 lines shown INCLUDING an orbiting live 3D sound caption arrow.
	var perf_listener := Node3D.new()
	var perf_source := Node3D.new()
	perf_source.position = Vector3(10.0, 0.0, 0.0)
	root.add_child(perf_listener)
	root.add_child(perf_source)
	view.listener = perf_listener
	view.show_sound_captions = true
	view.max_visible_cues = 4
	# Replace the 4th row with a live moving 3D directional sound caption alongside 3 dialogue cues.
	view.play_audio(0.25)  # Lanes 0, 1, 2 active at t = 0.25 s (lane 3 starts at 0.30 s).
	view.pause_audio(true)  # Pin playback at 0.25 s so wall-clock mixing cannot cross 0.30 s during the loop.
	view.push_sound_caption("[engine approaching]", 60.0, NAN, perf_source)
	view.set_process(false)
	var live_arrow_rows := view.get_displayed_rows().size()
	for _w in 50:
		view._process(1.0 / 60.0)
	var arrow_samples := PackedFloat64Array()
	arrow_samples.resize(1000)
	var mem_arrow0 := OS.get_static_memory_usage()
	for k in 1000:
		var ang := float(k) * 0.05
		perf_source.position = Vector3(cos(ang) * 10.0, 0.0, sin(ang) * 10.0)
		var t0 := Time.get_ticks_usec()
		view._process(1.0 / 60.0)
		arrow_samples[k] = float(Time.get_ticks_usec() - t0) / 1000.0
	var arrow_alloc_delta := OS.get_static_memory_usage() - mem_arrow0
	arrow_samples.sort()
	var arrow_median := arrow_samples[500]
	var arrow_p95 := arrow_samples[950]
	view.clear_sound_captions()

	# 4. Worst-case cue-transition measurement: swapping all 4 lines across groups every frame.
	var trans_samples := PackedFloat64Array()
	trans_samples.resize(200)
	for k in 200:
		var target_t := float((k % 400) * 4) + 1.5
		var t0 := Time.get_ticks_usec()
		view.set_time(target_t)
		trans_samples[k] = float(Time.get_ticks_usec() - t0) / 1000.0
	trans_samples.sort()
	var trans_median := trans_samples[100]
	var trans_p95 := trans_samples[190]

	view.stop_audio()
	view.queue_free()
	player.queue_free()
	perf_listener.queue_free()
	perf_source.queue_free()
	await process_frame
	return {
		"cue_count": track.cue_count(),
		"active_rows": active_rows,
		"live_arrow_rows": live_arrow_rows,
		"load_ms": snappedf(load_ms, 0.01),
		"memory_bytes": maxi(0, mem_loaded),
		"idle_process_enabled": idle_enabled,
		"idle_process_calls": idle_calls,
		"idle_cpu_ms": 0.0 if (not idle_enabled and idle_calls == 0) else 999.0,
		"cpu_ms": snappedf(cpu_median, 0.0005),
		"cpu_p95_ms": snappedf(cpu_p95, 0.0005),
		"live_arrow_cpu_ms": snappedf(arrow_median, 0.0005),
		"live_arrow_p95_ms": snappedf(arrow_p95, 0.0005),
		"live_arrow_alloc_delta_bytes": arrow_alloc_delta,
		"transition_cpu_ms": snappedf(trans_median, 0.0005),
		"transition_p95_ms": snappedf(trans_p95, 0.0005),
		"alloc_delta_bytes": alloc_delta,
	}


func _run_render(out_dir: String) -> Dictionary:
	var track := _make_showcase_track()
	var files := {}
	var metrics := {}
	for res: Vector2i in [Vector2i(1280, 720), Vector2i(1280, 800)]:
		var vp := SubViewport.new()
		vp.size = res
		vp.transparent_bg = false
		vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		root.add_child(vp)

		var bg := ColorRect.new()
		bg.color = Color(0.11, 0.14, 0.19, 1.0)
		bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		vp.add_child(bg)

		var sky_band := ColorRect.new()
		sky_band.color = Color(0.24, 0.30, 0.38, 1.0)
		sky_band.anchor_right = 1.0
		sky_band.anchor_bottom = 0.45
		vp.add_child(sky_band)

		var banner := Label.new()
		banner.position = Vector2(24.0, 4.0)
		banner.add_theme_font_size_override(&"font_size", 20)
		banner.add_theme_color_override(&"font_color", Color(0.88, 0.92, 0.96, 0.95))
		vp.add_child(banner)

		var view := SubtitleView.new()
		view.debug_overlay = true
		view.set_speaker_color("Alice", Color(0.45, 0.86, 1.0, 1.0))
		view.set_speaker_color("Marcus", Color(1.0, 0.78, 0.36, 1.0))
		view.track = track
		vp.add_child(view)
		await process_frame
		view.set_time(1.5)

		for sp: Array in [
			["small", SubtitleView.TextSize.SMALL],
			["large", SubtitleView.TextSize.EXTRA_LARGE],
			["rtl", SubtitleView.TextSize.DEFAULT],
		]:
			if sp[0] == "rtl":
				var multilingual := SubtitleTrack.new()
				multilingual.add_cue(0.0, 3.0, "مرحباً بكم في المدينة.", "سارة")
				multilingual.add_cue(0.0, 3.0, "שלום עולם", "דוד")
				multilingual.add_cue(0.0, 3.0, "Stay behind the wall.", "Alice")
				multilingual.add_sound_cue(0.0, 3.0, "[distant siren wailing]", -65.0)
				multilingual.finalize()
				view.track = multilingual
				view.set_time(1.5)
			var sp_size: SubtitleView.TextSize = sp[1]
			view.text_size = sp_size
			banner.text = "G22 Subtitles Debug View — %dx%d — %s (%d px, max %d chars/line)" % [
				res.x, res.y, String(sp[0]).to_upper(), view.effective_font_px(), view.effective_max_chars()
			]
			await process_frame
			await process_frame
			await process_frame
			var key := "%dx%d_%s" % [res.x, res.y, sp[0]]
			var path := out_dir.path_join("subtitles_%s.png" % key)
			vp.get_texture().get_image().save_png(path)
			files[key] = path
			var rows := view.get_displayed_rows()
			var min_y := INF
			var max_y := -INF
			var all_inside := rows.size() == 4
			var rtl_rows := 0
			for r in rows:
				if r["is_rtl"] and r["layout_rtl"]:
					rtl_rows += 1
				var rect: Rect2 = r["panel_rect"]
				min_y = minf(min_y, rect.position.y)
				max_y = maxf(max_y, rect.end.y)
				if rect.position.x < -0.5 or rect.end.x > float(res.x) + 0.5 or rect.position.y < -0.5 or rect.end.y > float(res.y) + 0.5:
					all_inside = false
			metrics[key] = {
				"font_px": view.effective_font_px(),
				"rows": rows.size(),
				"total_height_px": snappedf(max_y - min_y, 0.1),
				"all_inside": all_inside,
				"rtl_rows": rtl_rows,
			}
		vp.queue_free()
		await process_frame
	return {"files": files, "metrics": metrics}


func _make_showcase_track() -> SubtitleTrack:
	var track := SubtitleTrack.new()
	track.add_cue(
		0.0, 5.0,
		"Stay low behind the concrete parapet until the searchlight sweeps past.",
		"Alice",
	)
	track.add_cue(0.2, 5.0, "Copy that — moving to the stairwell now.", "Marcus")
	track.add_sound_cue(0.4, 5.0, "[distant siren wailing]", -65.0)
	track.add_sound_cue(0.6, 5.0, "[heavy steel door slams]", 90.0)
	track.finalize()
	return track


static func _dump_track(track: SubtitleTrack) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for i in track.cue_count():
		var c := track.get_cue(i)
		out.append({
			"id": String(c["id"]),
			"start": snappedf(float(c["start"]), 0.001),
			"end": snappedf(float(c["end"]), 0.001),
			"speaker": String(c["speaker"]),
			"text": String(c["text"]),
			"is_sound": bool(c["is_sound"]),
			"rtl": bool(c["rtl"]),
		})
	return out


static func _row_speakers_and_texts(view: SubtitleView) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for r in view.get_displayed_rows():
		out.append({
			"speaker": String(r["speaker"]),
			"text": String(r["text"]),
			"is_sound": bool(r["is_sound"]),
		})
	return out


static func _fmt_srt(seconds: float) -> String:
	var ms_total := roundi(seconds * 1000.0)
	var ms := ms_total % 1000
	var sec_total := floori(float(ms_total) / 1000.0)
	var s := sec_total % 60
	var m := floori(float(sec_total) / 60.0) % 60
	var h := floori(float(sec_total) / 3600.0)
	return "%02d:%02d:%02d,%03d" % [h, m, s, ms]


static func _write_text(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()
