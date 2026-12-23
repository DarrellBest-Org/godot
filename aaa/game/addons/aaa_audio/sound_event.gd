class_name AaaSoundEvent
extends Resource
## Data-driven sound event (G17): one name to play, with layers, random pitch and level,
## no-repeat take selection, and optional intro / looping body / outro phases behind it.
##
## Keep AaaSoundEvent immutable at run time: per-layer take-history state lives inside
## AaaVoicePool so multiple pools can play the same shared Resource simultaneously without
## cross-talk and with identical results for the same RNG seed.

const PHASE_DELAY := 0
const PHASE_INTRO := 1
const PHASE_BODY := 2
const PHASE_OUTRO := 3

const MIN_PITCH := 0.05
const MAX_PITCH := 8.0
const MIN_VOLUME_DB := -80.0
const MAX_VOLUME_DB := 24.0

## Registry key used by `AaaVoicePool.play(event_name)`.
@export var event_name: StringName = &""
## Target AudioServer bus when a layer does not specify its own override.
@export var bus: StringName = &"SFX"
## Ducking trigger tag acquired while this event plays; empty uses `bus`.
@export var ducking_tag: StringName = &""
## Higher priority voices keep physical players and steal from lower priority voices.
@export_range(0, 255) var priority: int = 50
## Maximum simultaneous physical voices this event may occupy.
@export_range(1, 256) var max_voices: int = 8
## When true, over-limit or stolen voices stay alive virtually and rejoin at their playhead.
@export var virtualize: bool = true
## Equal-priority tie-breaker: true steals the oldest voice, false steals the newest.
@export var steal_oldest: bool = true
## When true, plays through AudioStreamPlayer3D with distance attenuation and priority bias.
@export var is_3d: bool = false
## Reference distance in metres for 3D inverse-distance attenuation.
@export_range(0.1, 500.0) var unit_size: float = 10.0
## Maximum audible distance in metres (0 = unlimited). Beyond this, 3D voices go virtual.
@export_range(0.0, 2000.0) var max_distance: float = 0.0
## Score reduction across `max_distance` so closer voices win ties within a priority level.
@export_range(0.0, 10.0) var distance_priority_weight: float = 0.5

## Event-wide level trim in dB and symmetric random jitter in +/- dB.
@export_range(-60.0, 12.0) var volume_db: float = 0.0
@export_range(0.0, 12.0) var volume_jitter_db: float = 0.0
## Event-wide pitch multiplier and symmetric random pitch jitter.
@export_range(0.1, 4.0) var pitch_scale: float = 1.0
@export_range(0.0, 0.5) var pitch_jitter: float = 0.0
## Number of most recent takes excluded from immediate repetition (1 = never twice in a row).
@export_range(0, 16) var no_repeat_window: int = 1

## Convenience single-layer fields used when `layers` is empty.
@export var looping: bool = false
@export var takes: Array[AudioStream] = []
@export var intro: AudioStream = null
@export var outro: AudioStream = null

## Optional multi-layer definitions (each built with `make_layer()`). When non-empty,
## every valid layer plays together under the single event handle.
@export var layers: Array[Dictionary] = []


## Builds a sanitized layer dictionary suitable for `layers` or `add_layer()`.
static func make_layer(
	layer_takes: Array,
	layer_volume_db: float = 0.0,
	layer_pitch_scale: float = 1.0,
	layer_volume_jitter_db: float = 0.0,
	layer_pitch_jitter: float = 0.0,
	layer_looping: bool = false,
	layer_intro: AudioStream = null,
	layer_outro: AudioStream = null,
	layer_delay_sec: float = 0.0,
	layer_no_repeat_window: int = 1,
	layer_bus: StringName = &""
) -> Dictionary:
	var clean_takes: Array[AudioStream] = _collect_streams(layer_takes)
	return {
		"takes": clean_takes,
		"volume_db": sanitize_float(layer_volume_db, 0.0, MIN_VOLUME_DB, MAX_VOLUME_DB),
		"pitch_scale": sanitize_float(layer_pitch_scale, 1.0, MIN_PITCH, MAX_PITCH),
		"volume_jitter_db": sanitize_float(layer_volume_jitter_db, 0.0, 0.0, 24.0),
		"pitch_jitter": sanitize_float(layer_pitch_jitter, 0.0, 0.0, 0.9),
		"looping": layer_looping,
		"intro": layer_intro if stream_length(layer_intro) > 0.0 else null,
		"outro": layer_outro if stream_length(layer_outro) > 0.0 else null,
		"delay_sec": sanitize_float(layer_delay_sec, 0.0, 0.0, 60.0),
		"no_repeat_window": clampi(layer_no_repeat_window, 0, 16),
		"bus": layer_bus,
	}


## Appends a layer dictionary to `layers`.
func add_layer(layer: Dictionary) -> void:
	layers.append(layer)


## Appends a layer backed by an existing AaaSoundSet (`sound_set.gd`) resource.
func add_sound_set_layer(
	sound_set: Resource,
	layer_volume_db: float = 0.0,
	layer_delay_sec: float = 0.0,
	layer_bus: StringName = &""
) -> void:
	if sound_set == null:
		return
	var set_takes_v: Variant = sound_set.get(&"takes")
	if not (set_takes_v is Array):
		return
	var set_vol: float = to_float(sound_set.get(&"volume_db"), 0.0, MIN_VOLUME_DB, MAX_VOLUME_DB) if &"volume_db" in sound_set else 0.0
	var set_vj: float = to_float(sound_set.get(&"volume_jitter_db"), 0.0, 0.0, 24.0) if &"volume_jitter_db" in sound_set else 0.0
	var set_pj: float = to_float(sound_set.get(&"pitch_jitter"), 0.0, 0.0, 0.9) if &"pitch_jitter" in sound_set else 0.0
	layers.append(
		make_layer(
			set_takes_v as Array,
			set_vol + layer_volume_db,
			1.0,
			set_vj,
			set_pj,
			false,
			null,
			null,
			layer_delay_sec,
			1,
			layer_bus,
		)
	)


## Returns normalized layer dictionaries combining event defaults with per-layer overrides.
## Layers with no positive-length audio streams are omitted.
func resolved_layers() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var ev_vol: float = sanitize_float(volume_db, 0.0, MIN_VOLUME_DB, MAX_VOLUME_DB)
	var ev_vj: float = sanitize_float(volume_jitter_db, 0.0, 0.0, 24.0)
	var ev_pitch: float = sanitize_float(pitch_scale, 1.0, MIN_PITCH, MAX_PITCH)
	var ev_pj: float = sanitize_float(pitch_jitter, 0.0, 0.0, 0.9)
	var ev_bus: StringName = bus if not String(bus).is_empty() else &"Master"
	if layers.is_empty():
		var single: Dictionary = _normalize_layer(
			{
				"takes": takes,
				"volume_db": 0.0,
				"pitch_scale": 1.0,
				"volume_jitter_db": 0.0,
				"pitch_jitter": 0.0,
				"looping": looping,
				"intro": intro,
				"outro": outro,
				"delay_sec": 0.0,
				"no_repeat_window": no_repeat_window,
				"bus": &"",
			},
			ev_vol,
			ev_vj,
			ev_pitch,
			ev_pj,
			ev_bus,
		)
		if not single.is_empty():
			out.append(single)
		return out
	for raw_layer: Dictionary in layers:
		var norm: Dictionary = _normalize_layer(raw_layer, ev_vol, ev_vj, ev_pitch, ev_pj, ev_bus)
		if not norm.is_empty():
			out.append(norm)
	return out


## Picks a take index in `[0, count)` avoiding the most recent `window` entries in `history`.
## Allocates nothing and is deterministic for a given `rng` state.
static func pick_take(count: int, history: PackedInt32Array, window: int, rng: RandomNumberGenerator) -> int:
	if count <= 0:
		return -1
	if count == 1:
		return 0
	var eff_window: int = clampi(window, 0, count - 1)
	var recent_n: int = mini(eff_window, history.size())
	var eligible: int = 0
	for i: int in range(count):
		if not _in_recent(i, history, recent_n):
			eligible += 1
	if eligible <= 0:
		return rng.randi_range(0, count - 1)
	var pick_ord: int = rng.randi_range(0, eligible - 1)
	var seen: int = 0
	for i: int in range(count):
		if not _in_recent(i, history, recent_n):
			if seen == pick_ord:
				return i
			seen += 1
	return 0


## Returns an updated no-repeat history buffer with `take_idx` pushed to the front.
static func push_take_history(history: PackedInt32Array, take_idx: int, max_window: int) -> PackedInt32Array:
	if max_window <= 0 or take_idx < 0:
		return PackedInt32Array()
	var next_size: int = mini(history.size() + 1, max_window)
	var updated := PackedInt32Array()
	updated.resize(next_size)
	updated[0] = take_idx
	for i: int in range(1, next_size):
		updated[i] = history[i - 1]
	return updated


## Returns a positive finite stream duration in seconds, or 0.0 when null or empty.
static func stream_length(stream: AudioStream) -> float:
	if stream == null:
		return 0.0
	var length_sec: float = stream.get_length()
	if not is_finite(length_sec) or length_sec <= 0.0:
		return 0.0
	return length_sec


## Replaces NaN or Inf with `fallback`, then clamps to `[lo, hi]`.
static func sanitize_float(value: float, fallback: float, lo: float, hi: float) -> float:
	if not is_finite(value):
		return clampf(fallback, lo, hi)
	return clampf(value, lo, hi)


## Safely converts an untrusted Variant (`int` or `float`) to a finite clamped float.
static func to_float(value: Variant, fallback: float, lo: float, hi: float) -> float:
	if value is float or value is int:
		return sanitize_float(float(value), fallback, lo, hi)
	return clampf(fallback, lo, hi)


## Safely converts an untrusted Variant (`int` or finite `float`) to a clamped int.
static func to_int(value: Variant, fallback: int, lo: int, hi: int) -> int:
	if value is int:
		return clampi(int(value), lo, hi)
	if value is float and is_finite(float(value)):
		return clampi(int(value), lo, hi)
	return clampi(fallback, lo, hi)


static func _in_recent(idx: int, history: PackedInt32Array, recent_n: int) -> bool:
	for k: int in range(recent_n):
		if history[k] == idx:
			return true
	return false


static func _collect_streams(raw_takes: Variant) -> Array[AudioStream]:
	var clean: Array[AudioStream] = []
	if not (raw_takes is Array):
		return clean
	var src: Array = raw_takes as Array
	for item: Variant in src:
		if item is AudioStream:
			var stream := item as AudioStream
			if stream_length(stream) > 0.0:
				clean.append(stream)
	return clean


static func _normalize_layer(
	raw: Dictionary,
	ev_vol: float,
	ev_vj: float,
	ev_pitch: float,
	ev_pj: float,
	ev_bus: StringName
) -> Dictionary:
	var clean_takes: Array[AudioStream] = _collect_streams(raw.get("takes", []))
	var intro_v: Variant = raw.get("intro", null)
	var outro_v: Variant = raw.get("outro", null)
	var intro_s: AudioStream = intro_v as AudioStream if intro_v is AudioStream else null
	var outro_s: AudioStream = outro_v as AudioStream if outro_v is AudioStream else null
	var intro_len: float = stream_length(intro_s)
	var outro_len: float = stream_length(outro_s)
	if intro_len <= 0.0:
		intro_s = null
		intro_len = 0.0
	if outro_len <= 0.0:
		outro_s = null
		outro_len = 0.0
	if clean_takes.is_empty() and intro_s == null and outro_s == null:
		return {}
	var l_vol: float = to_float(raw.get("volume_db", 0.0), 0.0, MIN_VOLUME_DB, MAX_VOLUME_DB)
	var l_vj: float = to_float(raw.get("volume_jitter_db", 0.0), 0.0, 0.0, 24.0)
	var l_pitch: float = to_float(raw.get("pitch_scale", 1.0), 1.0, MIN_PITCH, MAX_PITCH)
	var l_pj: float = to_float(raw.get("pitch_jitter", 0.0), 0.0, 0.0, 0.9)
	var l_delay: float = to_float(raw.get("delay_sec", 0.0), 0.0, 0.0, 60.0)
	var l_win: int = to_int(raw.get("no_repeat_window", 1), 1, 0, 16)
	var raw_bus: Variant = raw.get("bus", &"")
	var l_bus: StringName = StringName(str(raw_bus)) if raw_bus != null and not str(raw_bus).is_empty() else ev_bus
	var take_lengths := PackedFloat32Array()
	take_lengths.resize(clean_takes.size())
	for i: int in range(clean_takes.size()):
		take_lengths[i] = stream_length(clean_takes[i])
	return {
		"takes": clean_takes,
		"take_lengths": take_lengths,
		"intro": intro_s,
		"intro_len": intro_len,
		"outro": outro_s,
		"outro_len": outro_len,
		"looping": bool(raw.get("looping", false)) and not clean_takes.is_empty(),
		"volume_db": clampf(ev_vol + l_vol, MIN_VOLUME_DB, MAX_VOLUME_DB),
		"volume_jitter_db": clampf(ev_vj + l_vj, 0.0, 24.0),
		"pitch_scale": clampf(ev_pitch * l_pitch, MIN_PITCH, MAX_PITCH),
		"pitch_jitter": clampf(ev_pj + l_pj, 0.0, 0.9),
		"delay_sec": l_delay,
		"no_repeat_window": l_win,
		"bus": l_bus,
	}
