class_name AaaLipSync
extends Node
## Plays audio-driven viseme curves (from `aaa lipsync`) on an AaaHead or any face rig using the 55 ARKit-named
## shapes, synced to an AudioStreamPlayer / AudioStreamPlayer3D / AudioStreamPlayer2D by the audio stream's own clock
## (latency compensated, zero cumulative drift).
##
## Efficiency: no autoload, `set_process(false)` whenever silent, flat `PackedFloat32Array` curves and a pre-compiled
## sparse viseme-to-ARKit projection table for zero heap allocations per frame.
##
## Fallback for unprepared speech (`Mode.LIVE_FALLBACK`): drives the mouth live from an `AudioEffectSpectrumAnalyzer`
## on a bus. Explicitly marked as the lesser fallback (`is_fallback() == true`) because live bands cannot anticipate
## coarticulation or guarantee exact phoneme timing and bilabial closures.

enum Mode {
	BAKED,
	## Lesser fallback for speech without a prepared `.visemes.json` file (live spectrum bands, no anticipation).
	LIVE_FALLBACK,
}

## The 12 viseme classes produced by `aaa lipsync`.
const VISEMES: PackedStringArray = [
	"sil", "PP", "FF", "TH", "DD", "KK", "CH", "SS", "RR", "AA", "EE", "OO",
]

## Canonical 55 ARKit-named expression list matching `AaaHead.expressions()`.
const ARKIT_SHAPES: PackedStringArray = [
	"browDown_L", "browDown_R", "browInnerUp_L", "browInnerUp_R", "browOuterUp_L", "browOuterUp_R",
	"cheekPuff_L", "cheekPuff_R", "cheekRaiser_L", "cheekRaiser_R", "cheekSquint_L", "cheekSquint_R",
	"eyeBlink_L", "eyeBlink_R", "eyeLookDown_L", "eyeLookDown_R", "eyeLookIn_L", "eyeLookIn_R",
	"eyeLookOut_L", "eyeLookOut_R", "eyeLookUp_L", "eyeLookUp_R", "eyeSquint_L", "eyeSquint_R",
	"eyeWide_L", "eyeWide_R", "jawForward", "jawLeft", "jawOpen", "jawRight",
	"mouthClose", "mouthDimple_L", "mouthDimple_R", "mouthFrown_L", "mouthFrown_R",
	"mouthFunnel", "mouthLeft", "mouthLowerDown_L", "mouthLowerDown_R",
	"mouthPress_L", "mouthPress_R", "mouthPucker", "mouthRight",
	"mouthRollLower", "mouthRollUpper", "mouthShrugLower", "mouthShrugUpper",
	"mouthSmile_L", "mouthSmile_R", "mouthStretch_L", "mouthStretch_R",
	"mouthUpperUp_L", "mouthUpperUp_R", "noseSneer_L", "noseSneer_R",
]

## Default mapping from the 12 visemes to the 55 ARKit-named shapes. Override `viseme_map` to drive any face.
const DEFAULT_VISEME_MAP := {
	"sil": {},
	# A gentle lip press, not a tucked/rolled lip. AaaHead limits the corrective mouthClose delta to jaw travel.
	"PP": {"mouthClose": 1.0, "mouthPress_L": 0.04, "mouthPress_R": 0.04},
	"FF": {"jawOpen": 0.08, "mouthRollLower": 0.70, "mouthUpperUp_L": 0.35, "mouthUpperUp_R": 0.35, "mouthFunnel": 0.12},
	"TH": {"jawOpen": 0.15, "mouthLowerDown_L": 0.20, "mouthLowerDown_R": 0.20, "mouthUpperUp_L": 0.18, "mouthUpperUp_R": 0.18, "mouthStretch_L": 0.15, "mouthStretch_R": 0.15},
	"DD": {"jawOpen": 0.25, "mouthLowerDown_L": 0.22, "mouthLowerDown_R": 0.22, "mouthUpperUp_L": 0.20, "mouthUpperUp_R": 0.20},
	"KK": {"jawOpen": 0.35, "mouthLowerDown_L": 0.18, "mouthLowerDown_R": 0.18, "mouthShrugUpper": 0.10},
	"CH": {"jawOpen": 0.18, "mouthFunnel": 0.65, "mouthPucker": 0.25, "mouthShrugUpper": 0.20, "mouthShrugLower": 0.20},
	"SS": {"jawOpen": 0.10, "mouthStretch_L": 0.45, "mouthStretch_R": 0.45, "mouthSmile_L": 0.20, "mouthSmile_R": 0.20, "mouthUpperUp_L": 0.22, "mouthUpperUp_R": 0.22, "mouthLowerDown_L": 0.22, "mouthLowerDown_R": 0.22},
	"RR": {"jawOpen": 0.22, "mouthFunnel": 0.40, "mouthPucker": 0.30, "jawForward": 0.15},
	"AA": {"jawOpen": 0.75, "mouthLowerDown_L": 0.40, "mouthLowerDown_R": 0.40, "mouthUpperUp_L": 0.22, "mouthUpperUp_R": 0.22},
	"EE": {"jawOpen": 0.22, "mouthSmile_L": 0.48, "mouthSmile_R": 0.48, "mouthStretch_L": 0.45, "mouthStretch_R": 0.45, "mouthUpperUp_L": 0.15, "mouthUpperUp_R": 0.15},
	"OO": {"jawOpen": 0.28, "mouthPucker": 0.78, "mouthFunnel": 0.55},
}

## Biomechanical peak jaw rate (normalized jawOpen units/s), also enforced on the live fallback.
const DEFAULT_MAX_JAW_SPEED := 8.0
## Safety caps for loaded `.visemes.json` payloads (5 hours @ 60 fps, 64 MB file).
const MAX_FRAMES := 1_080_000
const MAX_JSON_BYTES := 64 * 1024 * 1024
## Drop in raw `get_playback_position()` (seconds) treated as an intentional seek/loop rather than mix-clock jitter.
const SEEK_BACK_THRESHOLD := 0.05
## Upper bound (seconds) on sub-buffer extrapolation from `get_time_since_last_mix()` during a late audio mix.
const MAX_MIX_EXTRAPOLATION := 0.05
const _VISEME_COUNT := 12

## Target face: an AaaHead, a MeshInstance3D with ARKit blend shapes, or any node implementing `set_expression`.
@export var target: Node:
	set(value):
		var old_valid := is_instance_valid(target)
		var new_valid := is_instance_valid(value)
		if old_valid and new_valid and target == value:
			return
		if not old_valid and not new_valid:
			target = null
			return
		_clear_target()
		target = value if new_valid else null
		_bind_target()

## AudioStreamPlayer, AudioStreamPlayer3D or AudioStreamPlayer2D whose clock drives playback.
@export var audio_player: Node:
	set(value):
		var old_valid := is_instance_valid(audio_player)
		var new_valid := is_instance_valid(value)
		if old_valid and new_valid and audio_player == value:
			return
		if not old_valid and not new_valid:
			audio_player = null
			return
		_disconnect_player()
		audio_player = value if new_valid else null
		if is_inside_tree():
			_connect_player()

## Overall strength of lip sync blended onto the face (0 silent, 1 full).
@export_range(0.0, 1.0, 0.01) var blend_weight := 1.0
## Maximum jaw opening/closing speed in normalized units per second (applied in live fallback).
@export var max_jaw_speed := DEFAULT_MAX_JAW_SPEED
## Optional path to a `.visemes.json` file loaded on demand when `play()` is called.
@export_file("*.json") var curves_path := ""
## Fallback audio bus carrying an `AudioEffectSpectrumAnalyzer` when playing unprepared speech.
@export var live_bus: StringName = &"Master"
## Index of the `AudioEffectSpectrumAnalyzer` on `live_bus` (-1 searches automatically).
@export var live_effect_index := -1

## Active viseme-to-ARKit mapping dictionary; call `rebuild_mapping()` after modifying.
var viseme_map: Dictionary = DEFAULT_VISEME_MAP.duplicate(true)

var _mode: Mode = Mode.BAKED
var _active := false
var _fps := 60.0
var _duration := 0.0
var _frame_count := 0
var _curves := PackedFloat32Array()  # flat: viseme * _frame_count + frame
var _last_time := 0.0
var _last_playback_pos := -1.0
var _has_clock_sample := false

# Pre-allocated per-frame work buffers (zero allocations in `_process`).
var _viseme_weights := PackedFloat32Array()
var _shape_weights := PackedFloat32Array()
var _shape_names: PackedStringArray = ARKIT_SHAPES
var _shape_string_names: Array[StringName] = []
var _map_viseme := PackedInt32Array()
var _map_shape := PackedInt32Array()
var _map_weight := PackedFloat32Array()
## Deduplicated shape indices referenced by `viseme_map` so non-speech blend shapes are never overwritten.
var _driven_shapes := PackedInt32Array()
var _mesh_blend_idx := PackedInt32Array()
var _target_kind := 0  # 0 none, 1 AaaHead, 2 MeshInstance3D, 3 generic set_expression
var _idx_jaw_open := -1
var _idx_mouth_close := -1

# Live fallback state (lesser mode when no `.visemes.json` is prepared).
var _analyzer: AudioEffectSpectrumAnalyzerInstance = null
var _live_jaw := 0.0
var _live_aa := 0.0
var _live_ee := 0.0
var _live_oo := 0.0
var _live_ss := 0.0


func _init() -> void:
	_viseme_weights.resize(_VISEME_COUNT)
	_viseme_weights.fill(0.0)
	_bind_target()


func _enter_tree() -> void:
	_connect_player()
	_bind_target()


func _ready() -> void:
	set_process(false)


func _exit_tree() -> void:
	stop()
	_disconnect_player()


## True when playing in the lesser `LIVE_FALLBACK` spectrum mode instead of prepared viseme curves.
func is_fallback() -> bool:
	return _mode == Mode.LIVE_FALLBACK


## Current playback mode (`Mode.BAKED` or `Mode.LIVE_FALLBACK`).
func get_mode() -> Mode:
	return _mode


## True while actively driving the face.
func is_active() -> bool:
	return _active


## Last audio-clock timestamp sampled, in seconds.
func get_last_time() -> float:
	return _last_time


## Duration of the currently loaded viseme curves, in seconds.
func get_duration() -> float:
	return _duration


## Pre-allocated current viseme weights (length 12, `VISEMES` order). Do not resize.
func get_viseme_weights() -> PackedFloat32Array:
	return _viseme_weights


## Pre-allocated current ARKit shape weights (`_shape_names` order). Do not resize.
func get_shape_weights() -> PackedFloat32Array:
	return _shape_weights


## Loads a `.visemes.json` file produced by `aaa lipsync`. Returns true on success.
func load_file(path: String) -> bool:
	if path == "" or not FileAccess.file_exists(path):
		push_error("AaaLipSync: cannot open %s" % path)
		return false
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		push_error("AaaLipSync: cannot open %s" % path)
		return false
	if file.get_length() > MAX_JSON_BYTES:
		push_error("AaaLipSync: %s exceeds %d-byte limit" % [path, MAX_JSON_BYTES])
		return false
	var parsed: Variant = JSON.parse_string(file.get_as_text())
	if parsed is not Dictionary:
		push_error("AaaLipSync: %s is not valid JSON" % path)
		return false
	return load_data(parsed)


## Validates and loads an already-parsed `.visemes.json` dictionary into compact flat packed arrays.
## Atomic: invalid payloads return false without mutating existing curves, `max_jaw_speed`, or live mode.
func load_data(data: Dictionary) -> bool:
	var raw_frames: Variant = data.get("frames", 0)
	var raw_fps: Variant = data.get("fps", 60.0)
	var curves: Variant = data.get("curves", null)
	if (raw_frames is not int and raw_frames is not float) or (raw_fps is not int and raw_fps is not float):
		push_error("AaaLipSync: malformed viseme header")
		return false
	var frames := int(raw_frames)
	var fps := float(raw_fps)
	if frames <= 0 or frames > MAX_FRAMES or not is_finite(fps) or fps < 1.0 or fps > 240.0 or curves is not Dictionary:
		push_error("AaaLipSync: malformed viseme data (frames=%d, fps=%s)" % [frames, str(fps)])
		return false
	var duration := frames / fps
	if data.has("duration"):
		var raw_dur: Variant = data["duration"]
		if (raw_dur is not int and raw_dur is not float) or not is_finite(float(raw_dur)) or float(raw_dur) < 0.0:
			push_error("AaaLipSync: malformed duration")
			return false
		duration = float(raw_dur)
	var next_curves := PackedFloat32Array()
	next_curves.resize(_VISEME_COUNT * frames)
	next_curves.fill(0.0)
	for v in range(1, _VISEME_COUNT):
		var col: Variant = (curves as Dictionary).get(VISEMES[v], null)
		if col == null:
			continue
		if col is not Array:
			push_error("AaaLipSync: curve %s is not an Array" % VISEMES[v])
			return false
		var arr := col as Array
		var base := v * frames
		var count := mini(arr.size(), frames)
		for f in count:
			var item: Variant = arr[f]
			if item is not float and item is not int:
				push_error("AaaLipSync: non-numeric entry in curve %s at frame %d" % [VISEMES[v], f])
				return false
			var val := float(item)
			if not is_finite(val):
				push_error("AaaLipSync: non-finite entry in curve %s at frame %d" % [VISEMES[v], f])
				return false
			next_curves[base + f] = clampf(val, 0.0, 1.0)
	_frame_count = frames
	_fps = fps
	_duration = duration
	_curves = next_curves
	if not _active:
		_mode = Mode.BAKED
	return true


## Starts synchronized baked playback. Loads `path` (or `curves_path`) if given; if no audio player is playing yet
## and `start_audio` is true (and the player is not paused), starts it too.
func play(path: String = "", start_audio: bool = true) -> bool:
	var use_path := path if path != "" else curves_path
	if use_path != "" and not load_file(use_path):
		return false
	if _frame_count <= 0:
		push_error("AaaLipSync: no viseme curves loaded; use play_live() for unprepared speech")
		return false
	_mode = Mode.BAKED
	_active = true
	_last_time = 0.0
	_last_playback_pos = -1.0
	_has_clock_sample = false
	if _target_kind == 1 and is_instance_valid(target) and (target as AaaHead).expressions() != _shape_names:
		_bind_target()
	if start_audio and is_instance_valid(audio_player) and audio_player.has_method(&"play"):
		if not _player_is_playing() and not _player_is_paused():
			audio_player.call(&"play")
	set_process(true)
	return true


## Starts the lesser live fallback driven by an `AudioEffectSpectrumAnalyzer` on `bus_name` (for unprepared speech).
## Returns false if no analyzer exists on the bus (call `ensure_spectrum_analyzer()` first if you want one added).
func play_live(bus_name: StringName = &"", effect_index: int = -1, start_audio: bool = true) -> bool:
	var bus := bus_name if bus_name != &"" else live_bus
	var idx := effect_index if effect_index >= 0 else live_effect_index
	_analyzer = _find_analyzer(bus, idx)
	if not is_instance_valid(_analyzer):
		push_error("AaaLipSync: no AudioEffectSpectrumAnalyzer found on bus '%s'" % bus)
		return false
	live_bus = bus
	_mode = Mode.LIVE_FALLBACK
	_active = true
	if _target_kind == 1 and is_instance_valid(target) and (target as AaaHead).expressions() != _shape_names:
		_bind_target()
	_live_jaw = 0.0
	_live_aa = 0.0
	_live_ee = 0.0
	_live_oo = 0.0
	_live_ss = 0.0
	if start_audio and is_instance_valid(audio_player) and audio_player.has_method(&"play"):
		if not _player_is_playing() and not _player_is_paused():
			audio_player.call(&"play")
	set_process(true)
	return true


## Ensures an `AudioEffectSpectrumAnalyzer` exists on `bus_name` for `LIVE_FALLBACK` mode, returning its effect index.
static func ensure_spectrum_analyzer(bus_name: StringName = &"Master") -> int:
	var bus_idx := AudioServer.get_bus_index(bus_name)
	if bus_idx < 0:
		return -1
	for i in AudioServer.get_bus_effect_count(bus_idx):
		if AudioServer.get_bus_effect(bus_idx, i) is AudioEffectSpectrumAnalyzer:
			return i
	var fx := AudioEffectSpectrumAnalyzer.new()
	fx.buffer_length = 0.05
	fx.fft_size = AudioEffectSpectrumAnalyzer.FFT_SIZE_512
	AudioServer.add_bus_effect(bus_idx, fx)
	return AudioServer.get_bus_effect_count(bus_idx) - 1


## Stops lip sync immediately, clears the mouth back to resting/user expressions, and disables `_process`.
func stop() -> void:
	_active = false
	_has_clock_sample = false
	_last_playback_pos = -1.0
	_viseme_weights.fill(0.0)
	_shape_weights.fill(0.0)
	_live_jaw = 0.0
	_live_aa = 0.0
	_live_ee = 0.0
	_live_oo = 0.0
	_live_ss = 0.0
	_clear_target()
	if is_processing():
		set_process(false)


## Recompiles `viseme_map` into flat index/weight arrays after editing the mapping or changing `target`.
func rebuild_mapping() -> void:
	var vis_arr: Array[int] = []
	var shp_arr: Array[int] = []
	var w_arr: Array[float] = []
	var driven_seen := {}
	var driven_arr: Array[int] = []
	var name_to_idx := {}
	for i in _shape_names.size():
		name_to_idx[_shape_names[i]] = i
	for v in _VISEME_COUNT:
		var entry: Variant = viseme_map.get(VISEMES[v], null)
		if entry is not Dictionary:
			continue
		for shape_name: String in entry:
			var s_idx: int = name_to_idx.get(shape_name, -1)
			if s_idx >= 0:
				vis_arr.append(v)
				shp_arr.append(s_idx)
				w_arr.append(float(entry[shape_name]))
				if not driven_seen.has(s_idx):
					driven_seen[s_idx] = true
					driven_arr.append(s_idx)
	_map_viseme = PackedInt32Array(vis_arr)
	_map_shape = PackedInt32Array(shp_arr)
	_map_weight = PackedFloat32Array(w_arr)
	_driven_shapes = PackedInt32Array(driven_arr)
	_idx_jaw_open = name_to_idx.get("jawOpen", -1)
	_idx_mouth_close = name_to_idx.get("mouthClose", -1)


## Samples baked curves at an exact timestamp `time_sec` (seconds) and pushes weights to `target` (zero allocations).
## Direct calls reset monotonic clock tracking so scrubbing or manual tests can sample any timestamp freely.
func sample_at(time_sec: float) -> void:
	_has_clock_sample = false
	_last_playback_pos = -1.0
	_sample_time(time_sec)


## Latency-compensated audio-clock evaluation: `t = playback_pos + (clamped_since_mix - output_latency) * pitch_scale`.
## Never integrates frame `delta` (zero cumulative drift), clamps `time_since_mix` to `max_mix_extrap` so a late mix
## on a busy CPU never leaps ahead or stalls the mouth on recovery, and clamps small backward jitter while still
## allowing intentional backward seeks/loops (`playback_pos` drop > 50 ms).
func sync_audio_clock(
	playback_pos: float,
	time_since_mix: float,
	output_latency: float,
	pitch_scale: float = 1.0,
	max_mix_extrap: float = MAX_MIX_EXTRAPOLATION,
) -> float:
	var clamped_mix := clampf(time_since_mix, 0.0, maxf(0.0, max_mix_extrap))
	var raw_t := maxf(0.0, playback_pos + (clamped_mix - output_latency) * pitch_scale)
	var t := raw_t
	if _has_clock_sample:
		var sought_back := playback_pos < _last_playback_pos - SEEK_BACK_THRESHOLD
		if not sought_back and raw_t < _last_time:
			t = _last_time
	_sample_time(t)
	_last_playback_pos = playback_pos
	_has_clock_sample = true
	return t


func _sample_time(time_sec: float) -> void:
	_last_time = time_sec
	if _frame_count <= 0 or time_sec < 0.0 or time_sec > _duration + (1.0 / _fps):
		_viseme_weights.fill(0.0)
		_shape_weights.fill(0.0)
		_apply_to_target()
		return
	var pos := clampf(time_sec * _fps, 0.0, float(_frame_count - 1))
	var f0 := int(pos)
	var f1 := mini(f0 + 1, _frame_count - 1)
	var frac := pos - float(f0)
	_viseme_weights[0] = 0.0
	for v in range(1, _VISEME_COUNT):
		var base := v * _frame_count
		_viseme_weights[v] = lerpf(_curves[base + f0], _curves[base + f1], frac)
	_project_and_apply()


## Lesser fallback driver from 4 normalized band magnitudes (low 100-450, mid_low 450-1200, mid_high 1200-3000,
## high 3500-7500 Hz) with biomechanical jaw speed limiting. Exposed for deterministic testing and live audio.
func drive_live_bands(low: float, mid_low: float, mid_high: float, high: float, delta: float) -> void:
	var dt := maxf(delta, 1e-4)
	var total := low + mid_low + mid_high + high
	var t_aa := 0.0
	var t_ee := 0.0
	var t_oo := 0.0
	var t_ss := 0.0
	if total > 0.02:
		var env := clampf((total - 0.02) * 2.2, 0.0, 1.0)
		var inv := 1.0 / total
		t_aa = env * clampf((mid_low * inv) * 2.1, 0.0, 1.0)
		t_ee = env * clampf((mid_high * inv) * 2.0, 0.0, 1.0)
		t_oo = env * clampf((low * inv) * 1.8 - 0.35 * (mid_high * inv), 0.0, 1.0)
		t_ss = env * clampf((high * inv) * 2.4, 0.0, 1.0)
	var alpha := 1.0 - exp(-dt * 28.0)
	_live_aa = lerpf(_live_aa, t_aa, alpha)
	_live_ee = lerpf(_live_ee, t_ee, alpha)
	_live_oo = lerpf(_live_oo, t_oo, alpha)
	_live_ss = lerpf(_live_ss, t_ss, alpha)

	_viseme_weights.fill(0.0)
	_viseme_weights[9] = _live_aa  # AA
	_viseme_weights[10] = _live_ee  # EE
	_viseme_weights[11] = _live_oo  # OO
	_viseme_weights[7] = _live_ss  # SS
	_project_shapes()

	# Enforce jaw speed limit in live fallback too.
	if _idx_jaw_open >= 0:
		var target_jaw := _shape_weights[_idx_jaw_open]
		var max_step := max_jaw_speed * dt
		_live_jaw = clampf(target_jaw, _live_jaw - max_step, _live_jaw + max_step)
		_shape_weights[_idx_jaw_open] = _live_jaw
	_apply_to_target()


func _process(delta: float) -> void:
	if not _active:
		set_process(false)
		return
	if not is_instance_valid(audio_player):
		stop()
		return
	# In Godot, pausing an AudioStreamPlayer sets `playing` to false while `stream_paused` is true.
	# Check pause BEFORE `playing` so pausing holds lip sync and resumes cleanly on unpause.
	if _player_is_paused():
		return
	if not _player_is_playing():
		stop()
		return
	if _mode == Mode.BAKED:
		var pos := float(audio_player.call(&"get_playback_position"))
		var pitch := maxf(0.0, float(audio_player.get(&"pitch_scale")))
		var since_mix := _get_time_since_last_mix()
		# `since_mix + time_to_next_mix` equals the audio driver's mix buffer length; capping extrapolation there
		# prevents a delayed audio thread from leaping ahead of real playback or freezing the mouth on recovery.
		var mix_period := maxf(0.0, since_mix + _get_time_to_next_mix())
		var max_extrap := minf(mix_period, MAX_MIX_EXTRAPOLATION)
		var t := sync_audio_clock(pos, since_mix, _get_output_latency(), pitch, max_extrap)
		if t > _duration + (1.0 / _fps):
			stop()
	else:
		if not is_instance_valid(_analyzer):
			stop()
			return
		var low := _band_level(100.0, 450.0)
		var mid_low := _band_level(450.0, 1200.0)
		var mid_high := _band_level(1200.0, 3000.0)
		var high := _band_level(3500.0, 7500.0)
		drive_live_bands(low, mid_low, mid_high, high, delta)


func _get_time_since_last_mix() -> float:
	return AudioServer.get_time_since_last_mix()


func _get_time_to_next_mix() -> float:
	return AudioServer.get_time_to_next_mix()


func _get_output_latency() -> float:
	return AudioServer.get_output_latency()


func _band_level(lo_hz: float, hi_hz: float) -> float:
	var mag := _analyzer.get_magnitude_for_frequency_range(lo_hz, hi_hz).length()
	var db := linear_to_db(maxf(mag, 1e-6))
	return clampf((db + 52.0) / 40.0, 0.0, 1.0)


func _project_shapes() -> void:
	_shape_weights.fill(0.0)
	var count := _map_viseme.size()
	for i in count:
		var vw := _viseme_weights[_map_viseme[i]]
		if vw > 0.0:
			var s := _map_shape[i]
			_shape_weights[s] += vw * _map_weight[i]
	var scale := blend_weight
	for i in _shape_weights.size():
		var w := _shape_weights[i]
		if w > 0.0:
			_shape_weights[i] = clampf(w * scale, 0.0, 1.0)


func _project_and_apply() -> void:
	_project_shapes()
	_apply_to_target()


func _apply_to_target() -> void:
	if not is_instance_valid(target):
		_target_kind = 0
		return
	if _target_kind == 1:
		(target as AaaHead).apply_speech(_shape_weights)
	elif _target_kind == 2:
		var mesh := target as MeshInstance3D
		for i in _driven_shapes.size():
			var s := _driven_shapes[i]
			var b := _mesh_blend_idx[s]
			if b >= 0:
				mesh.set_blend_shape_value(b, _shape_weights[s])
	elif _target_kind == 3:
		for i in _driven_shapes.size():
			var s := _driven_shapes[i]
			target.call(&"set_expression", _shape_string_names[s], _shape_weights[s])


func _clear_target() -> void:
	if not is_instance_valid(target):
		_target_kind = 0
		return
	if _target_kind == 1:
		(target as AaaHead).clear_speech()
	elif _target_kind == 2:
		var mesh := target as MeshInstance3D
		for i in _driven_shapes.size():
			var s := _driven_shapes[i]
			var b := _mesh_blend_idx[s]
			if b >= 0:
				mesh.set_blend_shape_value(b, 0.0)
	elif _target_kind == 3:
		for i in _driven_shapes.size():
			var s := _driven_shapes[i]
			target.call(&"set_expression", _shape_string_names[s], 0.0)


func _bind_target() -> void:
	_target_kind = 0
	_shape_names = ARKIT_SHAPES
	_mesh_blend_idx.clear()
	if not is_instance_valid(target):
		_shape_weights.resize(_shape_names.size())
		_shape_weights.fill(0.0)
		_shape_string_names.clear()
		for name_str in _shape_names:
			_shape_string_names.append(StringName(name_str))
		rebuild_mapping()
		return
	if target is AaaHead:
		_target_kind = 1
		var head_names := (target as AaaHead).expressions()
		if not head_names.is_empty():
			_shape_names = head_names
	elif target is MeshInstance3D:
		_target_kind = 2
		var mesh := target as MeshInstance3D
		_mesh_blend_idx.resize(_shape_names.size())
		for i in _shape_names.size():
			_mesh_blend_idx[i] = mesh.find_blend_shape_by_name(StringName(_shape_names[i]))
	elif target.has_method(&"set_expression"):
		_target_kind = 3
	_shape_weights.resize(_shape_names.size())
	_shape_weights.fill(0.0)
	_shape_string_names.clear()
	for name_str in _shape_names:
		_shape_string_names.append(StringName(name_str))
	rebuild_mapping()


func _connect_player() -> void:
	if is_instance_valid(audio_player) and audio_player.has_signal(&"finished"):
		if not audio_player.is_connected(&"finished", _on_player_finished):
			audio_player.connect(&"finished", _on_player_finished)


func _disconnect_player() -> void:
	if is_instance_valid(audio_player) and audio_player.has_signal(&"finished"):
		if audio_player.is_connected(&"finished", _on_player_finished):
			audio_player.disconnect(&"finished", _on_player_finished)


func _on_player_finished() -> void:
	stop()


func _player_is_playing() -> bool:
	return is_instance_valid(audio_player) and bool(audio_player.get(&"playing"))


func _player_is_paused() -> bool:
	return is_instance_valid(audio_player) and bool(audio_player.get(&"stream_paused"))


static func _find_analyzer(bus_name: StringName, effect_index: int) -> AudioEffectSpectrumAnalyzerInstance:
	var bus_idx := AudioServer.get_bus_index(bus_name)
	if bus_idx < 0:
		return null
	if effect_index >= 0:
		var inst := AudioServer.get_bus_effect_instance(bus_idx, effect_index)
		return inst as AudioEffectSpectrumAnalyzerInstance
	for i in AudioServer.get_bus_effect_count(bus_idx):
		var inst := AudioServer.get_bus_effect_instance(bus_idx, i)
		if inst is AudioEffectSpectrumAnalyzerInstance:
			return inst as AudioEffectSpectrumAnalyzerInstance
	return null
