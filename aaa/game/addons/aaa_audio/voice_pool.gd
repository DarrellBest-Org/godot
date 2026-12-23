class_name AaaVoicePool
extends Node
## Priority-arbitrated voice pool for AaaSoundEvent playback (G17).
##
## Plays events by name through pre-allocated AudioStreamPlayer / AudioStreamPlayer3D nodes
## (zero player nodes created during play), enforcing both per-event and global physical voice
## limits. Over-limit or stolen voices run as virtual voices whose phase clocks keep advancing
## and rejoin physical playback at their exact playhead when a slot frees up.
##
## Costs nothing when idle: no autoload, `set_process(false)` whenever no voice is active and
## no ducking envelope is recovering, and zero per-frame heap allocation in `step(delta)`.

const SoundEvent := preload("res://addons/aaa_audio/sound_event.gd")
const AudioDucking := preload("res://addons/aaa_audio/ducking.gd")

const PHASE_DELAY := SoundEvent.PHASE_DELAY
const PHASE_INTRO := SoundEvent.PHASE_INTRO
const PHASE_BODY := SoundEvent.PHASE_BODY
const PHASE_OUTRO := SoundEvent.PHASE_OUTRO

const _EMIT_STARTED := 1
const _EMIT_STOPPED := 2
const _EMIT_VIRTUALIZED := 3
const _EMIT_PROMOTED := 4
const _MAX_QUEUED_SIGNALS := 4096
const _INITIAL_SLOT_CAPACITY := 64
const _OUT_OF_RANGE_SCORE := -1000.0
const _SWAP_HYSTERESIS := 0.01

signal voice_started(handle: int, event_name: StringName, is_physical: bool)
signal voice_stopped(handle: int, event_name: StringName)
signal voice_virtualized(handle: int, event_name: StringName)
signal voice_promoted(handle: int, event_name: StringName, playhead_sec: float)

## Maximum simultaneous physical audio players driven by this pool.
@export_range(1, 256) var max_voices: int = 64
## Pre-allocate matching 3D players alongside 2D players so any mix of 2D/3D up to `max_voices` fits.
@export var preallocate_3d: bool = true
## Seed for deterministic take selection, pitch variation and level variation.
@export var rng_seed: int = 1
## Pool-wide output trim in dB applied to every physical player.
@export_range(-60.0, 12.0) var master_volume_db: float = 0.0
## Automatically enable `_process` while voices or ducking are active and sleep when idle.
@export var auto_process: bool = true

var _rng := RandomNumberGenerator.new()
var _rng_seeded: bool = false
var _ducking: AudioDucking = AudioDucking.new()
var _paused: bool = false
var _clock_sec: float = 0.0
var _next_handle: int = 1
var _next_seq: int = 1

# Pre-allocated physical player pools (built once, never during play).
var _players_built: bool = false
var _built_max_voices: int = 0
var _players_created_count: int = 0
var _players_created_during_play: int = 0
var _players_2d: Array[AudioStreamPlayer] = []
var _players_3d: Array[AudioStreamPlayer3D] = []
var _phys_owner := PackedInt32Array()
var _phys_is_3d := PackedByteArray()
var _phys_free_stack := PackedInt32Array()
var _phys_free_count: int = 0

# Registered event table (compiled once at register_event()).
var _event_map: Dictionary = {}  # StringName -> int
var _event_names: Array[StringName] = []
var _event_resources: Array[Resource] = []
var _event_layers: Array = []  # Array of normalized layer Dictionaries per event
var _event_histories: Array = []  # Array of PackedInt32Array per layer
var _ev_priority := PackedInt32Array()
var _ev_max_voices := PackedInt32Array()
var _ev_virtualize := PackedByteArray()
var _ev_steal_oldest := PackedByteArray()
var _ev_is_3d := PackedByteArray()
var _ev_unit_size := PackedFloat32Array()
var _ev_max_dist := PackedFloat32Array()
var _ev_dist_weight := PackedFloat32Array()
var _ev_duck_tags: Array[StringName] = []
var _event_phys_count := PackedInt32Array()

# Flat SoA voice slots (zero allocation per frame).
var _slot_cap: int = 0
var _active_slots := PackedInt32Array()
var _active_count: int = 0
var _free_slots := PackedInt32Array()
var _free_count: int = 0

var _slot_alive := PackedByteArray()
var _slot_active_pos := PackedInt32Array()
var _slot_handle := PackedInt32Array()
var _slot_next_sibling := PackedInt32Array()
var _slot_event_id := PackedInt32Array()
var _slot_layer_idx := PackedInt32Array()
var _slot_phase := PackedInt32Array()
var _slot_phase_pos := PackedFloat32Array()
var _slot_elapsed := PackedFloat32Array()
var _slot_delay_rem := PackedFloat32Array()
var _slot_pitch := PackedFloat32Array()
var _slot_vol_db := PackedFloat32Array()
var _slot_priority := PackedInt32Array()
var _slot_score := PackedFloat32Array()
var _slot_seq := PackedInt64Array()
var _slot_phys := PackedInt32Array()
var _slot_paused := PackedByteArray()
var _slot_is_3d := PackedByteArray()
var _slot_looping := PackedByteArray()
var _slot_stop_on_free := PackedByteArray()
var _slot_take_idx := PackedInt32Array()
var _slot_target_id := PackedInt64Array()
var _slot_pos_x := PackedFloat32Array()
var _slot_pos_y := PackedFloat32Array()
var _slot_pos_z := PackedFloat32Array()
var _slot_intro_len := PackedFloat32Array()
var _slot_body_len := PackedFloat32Array()
var _slot_outro_len := PackedFloat32Array()
var _slot_last_seek := PackedFloat32Array()
var _slot_intro: Array[AudioStream] = []
var _slot_body: Array[AudioStream] = []
var _slot_outro: Array[AudioStream] = []
var _slot_bus: Array[StringName] = []

# Handle -> head slot index, handle -> ducking trigger tag.
var _handle_head: Dictionary = {}
var _handle_duck_tag: Dictionary = {}

# Listener state (safe against freed Node3D).
var _listener_id: int = 0
var _manual_listener: bool = false
var _listener_x: float = 0.0
var _listener_y: float = 0.0
var _listener_z: float = 0.0
var _listener_right_x: float = 1.0
var _listener_right_z: float = 0.0
var _last_lx: float = 0.0
var _last_ly: float = 0.0
var _last_lz: float = 0.0
var _scores_dirty: bool = false

# Deferred re-entrancy-safe signal queue (pre-allocated).
var _emit_kind := PackedInt32Array()
var _emit_handle := PackedInt32Array()
var _emit_event: Array[StringName] = []
var _emit_val := PackedFloat32Array()
var _emit_count: int = 0
var _flushing_signals: bool = false

# Opt-in timeline capture for AaaVoiceTimeline debug view (0 capacity = off, zero cost).
var _timeline_cap: int = 0
var _timeline_rev: int = 0
var _tl_times := PackedFloat32Array()
var _tl_phys := PackedInt32Array()
var _tl_active := PackedInt32Array()
var _tl_duck := PackedFloat32Array()
var _tl_lanes: Dictionary = {}  # handle -> Dictionary{"event", "priority", "segments": Array, "rejoins": PackedFloat32Array}

# Opt-in offline stereo PCM mix capture (off by default, zero cost when inactive).
var _capture_active: bool = false
var _capture_rate: int = 48000
var _capture_frac: float = 0.0
var _capture_left := PackedFloat32Array()
var _capture_right := PackedFloat32Array()
var _capture_frames: int = 0
var _capture_prev_bus_db: Dictionary = {}


func _init() -> void:
	_rng.seed = rng_seed
	_grow_slots(_INITIAL_SLOT_CAPACITY)
	_emit_kind.resize(64)
	_emit_handle.resize(64)
	_emit_event.resize(64)
	_emit_val.resize(64)


func _ready() -> void:
	if not _rng_seeded:
		_rng.seed = rng_seed
		_rng_seeded = true
	_ensure_players()
	set_process(false)


func _enter_tree() -> void:
	if _players_built:
		_ducking.sync_now()
		for p: int in range(_built_max_voices):
			var s: int = _phys_owner[p]
			if s >= 0 and _slot_phase[s] != PHASE_DELAY:
				_start_player_for_slot(s, p)
		_update_processing()


func _exit_tree() -> void:
	for p: int in range(_built_max_voices):
		if _phys_owner[p] >= 0:
			_stop_player(p)
	_ducking.detach_audio_server()
	set_process(false)


func _notification(what: int) -> void:
	if what == NOTIFICATION_PAUSED:
		set_paused(true)
	elif what == NOTIFICATION_UNPAUSED:
		set_paused(false)


func _process(delta: float) -> void:
	step(delta)


## Reseeds the deterministic RNG and resets per-event take-history buffers.
func set_seed(new_seed: int) -> void:
	rng_seed = new_seed
	_rng.seed = new_seed
	_rng_seeded = true
	for ev_id: int in range(_event_histories.size()):
		var hists: Array = _event_histories[ev_id]
		for li: int in range(hists.size()):
			hists[li] = PackedInt32Array()


## Pre-sizes internal voice slot arrays so bursts up to `capacity` allocate nothing at play time.
func reserve_slots(capacity: int) -> void:
	if capacity > _slot_cap:
		_grow_slots(capacity)


## Returns the ducking controller owned by this pool.
func get_ducking() -> AudioDucking:
	return _ducking


## Registers an AaaSoundEvent resource under `name_override` (or `event.event_name`).
func register_event(event: Resource, name_override: StringName = &"") -> bool:
	if event == null or not event.has_method(&"resolved_layers"):
		return false
	var ev_name: StringName = name_override
	if String(ev_name).is_empty():
		var raw_name: Variant = event.get(&"event_name")
		if raw_name != null:
			ev_name = StringName(str(raw_name))
	if String(ev_name).is_empty():
		return false
	var resolved_v: Variant = event.call(&"resolved_layers")
	if not (resolved_v is Array):
		return false
	var resolved: Array = resolved_v as Array
	if resolved.is_empty():
		return false
	var ev_prio: int = clampi(int(event.get(&"priority")), 0, 255)
	var ev_max: int = clampi(int(event.get(&"max_voices")), 1, 256)
	var ev_virt: int = 1 if bool(event.get(&"virtualize")) else 0
	var ev_old: int = 1 if bool(event.get(&"steal_oldest")) else 0
	var ev_3d: int = 1 if bool(event.get(&"is_3d")) else 0
	var ev_unit: float = SoundEvent.sanitize_float(float(event.get(&"unit_size")), 10.0, 0.1, 500.0)
	var ev_mdist: float = SoundEvent.sanitize_float(float(event.get(&"max_distance")), 0.0, 0.0, 2000.0)
	var ev_dw: float = SoundEvent.sanitize_float(float(event.get(&"distance_priority_weight")), 0.5, 0.0, 10.0)
	var raw_dtag: Variant = event.get(&"ducking_tag")
	var raw_bus: Variant = event.get(&"bus")
	var dtag: StringName = StringName(str(raw_dtag)) if raw_dtag != null and not str(raw_dtag).is_empty() else (
		StringName(str(raw_bus)) if raw_bus != null and not str(raw_bus).is_empty() else &"SFX"
	)
	var hists: Array = []
	for _li: int in range(resolved.size()):
		hists.append(PackedInt32Array())
	if _event_map.has(ev_name):
		var idx: int = int(_event_map[ev_name])
		_event_resources[idx] = event
		_event_layers[idx] = resolved
		_event_histories[idx] = hists
		_ev_priority[idx] = ev_prio
		_ev_max_voices[idx] = ev_max
		_ev_virtualize[idx] = ev_virt
		_ev_steal_oldest[idx] = ev_old
		_ev_is_3d[idx] = ev_3d
		_ev_unit_size[idx] = ev_unit
		_ev_max_dist[idx] = ev_mdist
		_ev_dist_weight[idx] = ev_dw
		_ev_duck_tags[idx] = dtag
		return true
	var new_id: int = _event_names.size()
	_event_map[ev_name] = new_id
	_event_names.append(ev_name)
	_event_resources.append(event)
	_event_layers.append(resolved)
	_event_histories.append(hists)
	_ev_priority.append(ev_prio)
	_ev_max_voices.append(ev_max)
	_ev_virtualize.append(ev_virt)
	_ev_steal_oldest.append(ev_old)
	_ev_is_3d.append(ev_3d)
	_ev_unit_size.append(ev_unit)
	_ev_max_dist.append(ev_mdist)
	_ev_dist_weight.append(ev_dw)
	_ev_duck_tags.append(dtag)
	_event_phys_count.append(0)
	return true


## Unregisters an event name (stopping any active voices of that event first).
func unregister_event(event_name: StringName) -> bool:
	if not _event_map.has(event_name):
		return false
	stop_event(event_name, false)
	var idx: int = int(_event_map[event_name])
	_event_map.erase(event_name)
	_event_resources[idx] = null
	_event_layers[idx] = []
	_event_histories[idx] = []
	return true


func has_event(event_name: StringName) -> bool:
	return _event_map.has(event_name)


func get_event(event_name: StringName) -> Resource:
	if not _event_map.has(event_name):
		return null
	return _event_resources[int(_event_map[event_name])]


## Plays a registered sound event by name with an optional dictionary of overrides:
## `position` (Vector3), `target` (Node3D), `volume_db` (float), `pitch_scale` (float),
## `priority` (int), `stop_when_target_freed` (bool). Returns a voice handle (> 0) or 0.
func play(event_name: StringName, options: Dictionary = {}) -> int:
	var pos: Vector3 = Vector3.ZERO
	var target_id: int = 0
	var vol_off: float = 0.0
	var pitch_mult: float = 1.0
	var prio_ovr: int = -1
	var stop_on_free: bool = false
	if not options.is_empty():
		var pos_v: Variant = options.get("position", Vector3.ZERO)
		if pos_v is Vector3 and (pos_v as Vector3).is_finite():
			pos = pos_v as Vector3
		var target_v: Variant = options.get("target", null)
		if target_v is Node3D and is_instance_valid(target_v):
			var target_node := target_v as Node3D
			target_id = target_node.get_instance_id()
			if target_node.is_inside_tree() and target_node.global_position.is_finite():
				pos = target_node.global_position
		if options.has("volume_db"):
			vol_off = SoundEvent.sanitize_float(float(options["volume_db"]), 0.0, -80.0, 24.0)
		if options.has("pitch_scale"):
			pitch_mult = SoundEvent.sanitize_float(float(options["pitch_scale"]), 1.0, 0.05, 8.0)
		if options.has("priority"):
			var raw_p: float = float(options["priority"])
			if is_finite(raw_p):
				prio_ovr = clampi(int(raw_p), 0, 255)
		if options.has("stop_when_target_freed"):
			stop_on_free = bool(options["stop_when_target_freed"])
	return _play_internal(event_name, pos, target_id, prio_ovr, vol_off, pitch_mult, stop_on_free)


## Zero-dictionary fast play path for hot callers (e.g. burst spawning).
func play_at(
	event_name: StringName,
	pos: Vector3 = Vector3.ZERO,
	priority_override: int = -1,
	volume_db_offset: float = 0.0,
	pitch_mult: float = 1.0
) -> int:
	var safe_pos: Vector3 = pos if pos.is_finite() else Vector3.ZERO
	var safe_vol: float = SoundEvent.sanitize_float(volume_db_offset, 0.0, -80.0, 24.0)
	var safe_pitch: float = SoundEvent.sanitize_float(pitch_mult, 1.0, 0.05, 8.0)
	var safe_prio: int = clampi(priority_override, 0, 255) if priority_override >= 0 else -1
	return _play_internal(event_name, safe_pos, 0, safe_prio, safe_vol, safe_pitch, false)


## Stops a playing handle. When `allow_outro` is true and a layer defines an outro stream,
## that layer transitions cleanly into its outro phase instead of cutting immediately.
func stop(handle: int, allow_outro: bool = true) -> bool:
	if not _handle_head.has(handle):
		return false
	var s: int = int(_handle_head[handle])
	var any_stopped: bool = false
	while s >= 0:
		var next_s: int = _slot_next_sibling[s]
		if allow_outro and _slot_outro[s] != null and _slot_phase[s] != PHASE_DELAY:
			if _slot_phase[s] != PHASE_OUTRO:
				_slot_phase[s] = PHASE_OUTRO
				_slot_phase_pos[s] = 0.0
				_slot_looping[s] = 0
				if _slot_phys[s] >= 0:
					_switch_physical_stream(s)
				any_stopped = true
		else:
			_finish_slot(s)
			any_stopped = true
		s = next_s
	if _phys_free_count > 0:
		_promote_virtual_voices()
	_flush_signals()
	_update_processing()
	return any_stopped


## Stops every active handle belonging to `event_name`. Returns the number of handles stopped.
func stop_event(event_name: StringName, allow_outro: bool = false) -> int:
	if not _event_map.has(event_name):
		return 0
	var ev_id: int = int(_event_map[event_name])
	var handles: Array[int] = []
	for h_v: Variant in _handle_head.keys():
		var h: int = int(h_v)
		var head_s: int = int(_handle_head[h])
		if head_s >= 0 and _slot_event_id[head_s] == ev_id:
			handles.append(h)
	for h: int in handles:
		stop(h, allow_outro)
	return handles.size()


## Stops all active and virtual voices immediately (or transitions to outro if `allow_outro`).
func stop_all(allow_outro: bool = false) -> void:
	var handles: Array[int] = []
	for h_v: Variant in _handle_head.keys():
		handles.append(int(h_v))
	for h: int in handles:
		stop(h, allow_outro)
	if not allow_outro:
		_ducking.reset()
		_update_processing()


func pause_voice(handle: int) -> bool:
	if not _handle_head.has(handle):
		return false
	var s: int = int(_handle_head[handle])
	while s >= 0:
		_slot_paused[s] = 1
		if _slot_phys[s] >= 0:
			_set_player_paused(_slot_phys[s], true)
		s = _slot_next_sibling[s]
	return true


func resume_voice(handle: int) -> bool:
	if not _handle_head.has(handle):
		return false
	var s: int = int(_handle_head[handle])
	while s >= 0:
		_slot_paused[s] = 0
		if _slot_phys[s] >= 0 and not _paused:
			_set_player_paused(_slot_phys[s], false)
		s = _slot_next_sibling[s]
	_update_processing()
	return true


func set_paused(paused: bool) -> void:
	if _paused == paused:
		return
	_paused = paused
	for p: int in range(_built_max_voices):
		var s: int = _phys_owner[p]
		if s >= 0:
			_set_player_paused(p, _paused or _slot_paused[s] != 0)
	_update_processing()


func is_paused() -> bool:
	return _paused


func set_listener(node: Node3D) -> void:
	if node != null and is_instance_valid(node):
		_listener_id = node.get_instance_id()
		_manual_listener = false
		if node.is_inside_tree() and node.global_position.is_finite():
			_listener_x = node.global_position.x
			_listener_y = node.global_position.y
			_listener_z = node.global_position.z
			_scores_dirty = true
	else:
		_listener_id = 0


func set_listener_position(pos: Vector3) -> void:
	if not pos.is_finite():
		return
	_listener_id = 0
	_manual_listener = true
	_listener_x = pos.x
	_listener_y = pos.y
	_listener_z = pos.z
	_scores_dirty = true


func set_voice_position(handle: int, pos: Vector3) -> bool:
	if not _handle_head.has(handle) or not pos.is_finite():
		return false
	var s: int = int(_handle_head[handle])
	while s >= 0:
		_slot_pos_x[s] = pos.x
		_slot_pos_y[s] = pos.y
		_slot_pos_z[s] = pos.z
		_slot_score[s] = _compute_score(s)
		if _slot_phys[s] >= 0 and _phys_is_3d[_slot_phys[s]] != 0:
			_set_player_3d_pos(_slot_phys[s], pos)
		s = _slot_next_sibling[s]
	_scores_dirty = true
	return true


func is_playing(handle: int) -> bool:
	return _handle_head.has(handle)


func is_physical(handle: int) -> bool:
	if not _handle_head.has(handle):
		return false
	var s: int = int(_handle_head[handle])
	while s >= 0:
		if _slot_phys[s] >= 0:
			return true
		s = _slot_next_sibling[s]
	return false


func is_virtual(handle: int) -> bool:
	return is_playing(handle) and not is_physical(handle)


func get_playhead(handle: int, layer_index: int = 0) -> float:
	var s: int = _find_handle_layer(handle, layer_index)
	return _slot_phase_pos[s] if s >= 0 else -1.0


func get_elapsed(handle: int, layer_index: int = 0) -> float:
	var s: int = _find_handle_layer(handle, layer_index)
	return _slot_elapsed[s] if s >= 0 else -1.0


func get_phase(handle: int, layer_index: int = 0) -> int:
	var s: int = _find_handle_layer(handle, layer_index)
	return _slot_phase[s] if s >= 0 else -1


func get_physical_count() -> int:
	return _built_max_voices - _phys_free_count


func get_active_count() -> int:
	return _active_count


func get_virtual_count() -> int:
	return _active_count - get_physical_count()


func get_event_physical_count(event_name: StringName) -> int:
	if not _event_map.has(event_name):
		return 0
	return _event_phys_count[int(_event_map[event_name])]


func get_players_created_during_play() -> int:
	return _players_created_during_play


func get_players_created_count() -> int:
	return _players_created_count


func get_voice_info(handle: int, layer_index: int = 0) -> Dictionary:
	var s: int = _find_handle_layer(handle, layer_index)
	if s < 0:
		return {}
	var p: int = _slot_phys[s]
	var player_pos: float = -1.0
	if p >= 0:
		player_pos = _players_3d[p].get_playback_position() if _phys_is_3d[p] != 0 else _players_2d[p].get_playback_position()
	return {
		"handle": handle,
		"event": String(_event_names[_slot_event_id[s]]),
		"layer": _slot_layer_idx[s],
		"physical": p >= 0,
		"virtual": p < 0,
		"priority": _slot_priority[s],
		"score": _slot_score[s],
		"phase": _slot_phase[s],
		"playhead": _slot_phase_pos[s],
		"elapsed": _slot_elapsed[s],
		"last_seek": _slot_last_seek[s],
		"player_position": player_pos,
		"take": _slot_take_idx[s],
		"pitch": _slot_pitch[s],
		"volume_db": _slot_vol_db[s],
	}


## Advances every active/virtual voice clock, 3D score, arbitration and ducking by `delta` seconds.
## Zero heap allocation in the steady state (500 requested, 64 playing).
func step(delta: float) -> void:
	if not is_finite(delta) or delta <= 0.0 or _paused:
		return
	_ensure_players()
	_update_listener()
	var dxl: float = _listener_x - _last_lx
	var dyl: float = _listener_y - _last_ly
	var dzl: float = _listener_z - _last_lz
	var listener_moved: bool = (dxl * dxl + dyl * dyl + dzl * dzl) > 0.0025
	if listener_moved:
		_last_lx = _listener_x
		_last_ly = _listener_y
		_last_lz = _listener_z
		_scores_dirty = true

	if _capture_active:
		_capture_prev_bus_db.clear()
		for p: int in range(_built_max_voices):
			var sp: int = _phys_owner[p]
			if sp >= 0:
				var bname: StringName = _slot_bus[sp]
				if not _capture_prev_bus_db.has(bname):
					_capture_prev_bus_db[bname] = _ducking.get_bus_attenuation_db(bname)
	var duck_active: bool = _ducking.step(delta)
	if _capture_active:
		_capture_mix_slice(delta)

	_clock_sec += delta
	var idx: int = _active_count - 1
	while idx >= 0:
		var s: int = _active_slots[idx]
		if _slot_paused[s] == 0:
			var removed: bool = false
			if _slot_is_3d[s] != 0:
				var pos_changed: bool = false
				var tid: int = _slot_target_id[s]
				if tid != 0:
					var tobj := instance_from_id(tid) as Node3D
					if tobj != null and is_instance_valid(tobj):
						if tobj.is_inside_tree():
							var tp: Vector3 = tobj.global_position
							if tp.is_finite():
								if absf(tp.x - _slot_pos_x[s]) > 0.001 or absf(tp.y - _slot_pos_y[s]) > 0.001 or absf(tp.z - _slot_pos_z[s]) > 0.001:
									_slot_pos_x[s] = tp.x
									_slot_pos_y[s] = tp.y
									_slot_pos_z[s] = tp.z
									pos_changed = true
					else:
						_slot_target_id[s] = 0
						if _slot_stop_on_free[s] != 0:
							_finish_slot(s)
							removed = true
				if not removed and (pos_changed or listener_moved):
					_slot_score[s] = _compute_score(s)
					_scores_dirty = true
					if pos_changed and _slot_phys[s] >= 0 and _phys_is_3d[_slot_phys[s]] != 0:
						_set_player_3d_pos(_slot_phys[s], Vector3(_slot_pos_x[s], _slot_pos_y[s], _slot_pos_z[s]))
			if not removed:
				if not _advance_slot(s, delta):
					_finish_slot(s)
		idx -= 1

	_promote_virtual_voices()
	if _timeline_cap > 0:
		_record_timeline_frame()
	_flush_signals()
	if _active_count == 0 and not duck_active:
		set_process(false)


## Enables (capacity > 0) or disables (capacity == 0) timeline history capture for AaaVoiceTimeline.
func enable_timeline(capacity: int) -> void:
	_timeline_cap = maxi(capacity, 0)
	_tl_times.resize(0)
	_tl_phys.resize(0)
	_tl_active.resize(0)
	_tl_duck.resize(0)
	_tl_lanes.clear()
	_timeline_rev += 1


func get_timeline_revision() -> int:
	return _timeline_rev


## Returns a snapshot dictionary consumable by `AaaVoiceTimeline.render_image()` and live drawing.
func get_timeline_snapshot() -> Dictionary:
	return {
		"max_voices": _built_max_voices if _players_built else max_voices,
		"times": _tl_times,
		"physical": _tl_phys,
		"active": _tl_active,
		"duck_db": _tl_duck,
		"lanes": _tl_lanes,
	}


## Starts opt-in offline stereo PCM capture of physical voices (for headless loudness tests and clips).
func start_mix_capture(sample_rate: int = 48000) -> void:
	_capture_rate = clampi(sample_rate, 8000, 96000)
	_capture_frac = 0.0
	_capture_left.resize(0)
	_capture_right.resize(0)
	_capture_frames = 0
	_capture_active = true


func stop_mix_capture() -> void:
	_capture_active = false


func get_captured_frame_count() -> int:
	return _capture_frames


## Writes the captured stereo mix as a standard 16-bit PCM RIFF/WAVE file.
func save_mix_wav(path: String) -> Error:
	if _capture_frames <= 0:
		return ERR_INVALID_DATA
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	file.big_endian = false
	var data_bytes: int = _capture_frames * 4
	file.store_buffer("RIFF".to_ascii_buffer())
	file.store_32(36 + data_bytes)
	file.store_buffer("WAVE".to_ascii_buffer())
	file.store_buffer("fmt ".to_ascii_buffer())
	file.store_32(16)
	file.store_16(1)  # PCM
	file.store_16(2)  # stereo
	file.store_32(_capture_rate)
	file.store_32(_capture_rate * 4)
	file.store_16(4)
	file.store_16(16)
	file.store_buffer("data".to_ascii_buffer())
	file.store_32(data_bytes)
	var pcm := PackedByteArray()
	pcm.resize(data_bytes)
	for i: int in range(_capture_frames):
		var ls: int = clampi(int(round(_capture_left[i] * 32767.0)), -32768, 32767)
		var rs: int = clampi(int(round(_capture_right[i] * 32767.0)), -32768, 32767)
		pcm.encode_s16(i * 4, ls)
		pcm.encode_s16(i * 4 + 2, rs)
	file.store_buffer(pcm)
	file.close()
	return OK


func _ensure_players() -> void:
	if _players_built:
		return
	_built_max_voices = clampi(max_voices, 1, 256)
	_phys_owner.resize(_built_max_voices)
	_phys_is_3d.resize(_built_max_voices)
	_phys_free_stack.resize(_built_max_voices)
	_phys_free_count = _built_max_voices
	for i: int in range(_built_max_voices):
		_phys_owner[i] = -1
		_phys_is_3d[i] = 0
		_phys_free_stack[i] = _built_max_voices - 1 - i
		var p2d := AudioStreamPlayer.new()
		p2d.name = "Voice2D_%d" % i
		add_child(p2d, false, Node.INTERNAL_MODE_BACK)
		_players_2d.append(p2d)
		_players_created_count += 1
		if preallocate_3d:
			var p3d := AudioStreamPlayer3D.new()
			p3d.name = "Voice3D_%d" % i
			add_child(p3d, false, Node.INTERNAL_MODE_BACK)
			_players_3d.append(p3d)
			_players_created_count += 1
	_players_built = true


func _grow_slots(min_cap: int) -> void:
	var new_cap: int = maxi(min_cap, _INITIAL_SLOT_CAPACITY)
	if _slot_cap > 0 and new_cap < _slot_cap * 2:
		new_cap = _slot_cap * 2
	var old_cap: int = _slot_cap
	_slot_cap = new_cap
	_active_slots.resize(new_cap)
	_free_slots.resize(new_cap)
	_slot_alive.resize(new_cap)
	_slot_active_pos.resize(new_cap)
	_slot_handle.resize(new_cap)
	_slot_next_sibling.resize(new_cap)
	_slot_event_id.resize(new_cap)
	_slot_layer_idx.resize(new_cap)
	_slot_phase.resize(new_cap)
	_slot_phase_pos.resize(new_cap)
	_slot_elapsed.resize(new_cap)
	_slot_delay_rem.resize(new_cap)
	_slot_pitch.resize(new_cap)
	_slot_vol_db.resize(new_cap)
	_slot_priority.resize(new_cap)
	_slot_score.resize(new_cap)
	_slot_seq.resize(new_cap)
	_slot_phys.resize(new_cap)
	_slot_paused.resize(new_cap)
	_slot_is_3d.resize(new_cap)
	_slot_looping.resize(new_cap)
	_slot_stop_on_free.resize(new_cap)
	_slot_take_idx.resize(new_cap)
	_slot_target_id.resize(new_cap)
	_slot_pos_x.resize(new_cap)
	_slot_pos_y.resize(new_cap)
	_slot_pos_z.resize(new_cap)
	_slot_intro_len.resize(new_cap)
	_slot_body_len.resize(new_cap)
	_slot_outro_len.resize(new_cap)
	_slot_last_seek.resize(new_cap)
	_slot_intro.resize(new_cap)
	_slot_body.resize(new_cap)
	_slot_outro.resize(new_cap)
	_slot_bus.resize(new_cap)
	for i: int in range(new_cap - 1, old_cap - 1, -1):
		_slot_alive[i] = 0
		_slot_phys[i] = -1
		_slot_next_sibling[i] = -1
		_free_slots[_free_count] = i
		_free_count += 1


func _play_internal(
	event_name: StringName,
	pos: Vector3,
	target_id: int,
	priority_override: int,
	volume_db_offset: float,
	pitch_mult: float,
	stop_on_free: bool
) -> int:
	if not _event_map.has(event_name):
		return 0
	_ensure_players()
	var ev_id: int = int(_event_map[event_name])
	var ev_layers: Array = _event_layers[ev_id]
	if ev_layers.is_empty():
		return 0
	var hists: Array = _event_histories[ev_id]
	var handle: int = _next_handle
	_next_handle += 1
	var prio: int = priority_override if priority_override >= 0 else _ev_priority[ev_id]
	var is_3d_b: int = _ev_is_3d[ev_id]
	var head_slot: int = -1
	var prev_slot: int = -1
	var any_physical: bool = false
	var spawned_count: int = 0

	for li: int in range(ev_layers.size()):
		var layer: Dictionary = ev_layers[li] as Dictionary
		var l_takes: Array = layer["takes"] as Array
		var l_take_lens: PackedFloat32Array = layer["take_lengths"] as PackedFloat32Array
		var intro_s: AudioStream = layer["intro"] as AudioStream
		var outro_s: AudioStream = layer["outro"] as AudioStream
		var intro_len: float = float(layer["intro_len"])
		var outro_len: float = float(layer["outro_len"])
		var body_s: AudioStream = null
		var body_len: float = 0.0
		var take_idx: int = -1
		if not l_takes.is_empty():
			var win: int = int(layer["no_repeat_window"])
			var hist: PackedInt32Array = hists[li] as PackedInt32Array
			take_idx = SoundEvent.pick_take(l_takes.size(), hist, win, _rng)
			hists[li] = SoundEvent.push_take_history(hist, take_idx, win)
			body_s = l_takes[take_idx] as AudioStream
			body_len = l_take_lens[take_idx]
		var vj: float = float(layer["volume_jitter_db"])
		var pj: float = float(layer["pitch_jitter"])
		var vol_db: float = clampf(
			float(layer["volume_db"]) + volume_db_offset + (_rng.randf_range(-vj, vj) if vj > 0.0 else 0.0),
			SoundEvent.MIN_VOLUME_DB,
			SoundEvent.MAX_VOLUME_DB,
		)
		var pitch: float = clampf(
			float(layer["pitch_scale"]) * pitch_mult + (_rng.randf_range(-pj, pj) if pj > 0.0 else 0.0),
			SoundEvent.MIN_PITCH,
			SoundEvent.MAX_PITCH,
		)
		var delay_s: float = float(layer["delay_sec"])
		var init_phase: int = PHASE_DELAY if delay_s > 0.0 else (
			PHASE_INTRO if intro_s != null else (PHASE_BODY if body_s != null else PHASE_OUTRO)
		)
		if _free_count == 0:
			_grow_slots(_slot_cap * 2)
		_free_count -= 1
		var s: int = _free_slots[_free_count]
		_slot_alive[s] = 1
		_slot_active_pos[s] = _active_count
		_active_slots[_active_count] = s
		_active_count += 1
		_slot_handle[s] = handle
		_slot_next_sibling[s] = -1
		_slot_event_id[s] = ev_id
		_slot_layer_idx[s] = li
		_slot_phase[s] = init_phase
		_slot_phase_pos[s] = 0.0
		_slot_elapsed[s] = 0.0
		_slot_delay_rem[s] = delay_s
		_slot_pitch[s] = pitch
		_slot_vol_db[s] = vol_db
		_slot_priority[s] = prio
		_slot_seq[s] = _next_seq
		_next_seq += 1
		_slot_phys[s] = -1
		_slot_paused[s] = 0
		_slot_is_3d[s] = is_3d_b
		_slot_looping[s] = 1 if bool(layer["looping"]) else 0
		_slot_stop_on_free[s] = 1 if stop_on_free else 0
		_slot_take_idx[s] = take_idx
		_slot_target_id[s] = target_id
		_slot_pos_x[s] = pos.x
		_slot_pos_y[s] = pos.y
		_slot_pos_z[s] = pos.z
		_slot_intro_len[s] = intro_len
		_slot_body_len[s] = body_len
		_slot_outro_len[s] = outro_len
		_slot_last_seek[s] = 0.0
		_slot_intro[s] = intro_s
		_slot_body[s] = body_s
		_slot_outro[s] = outro_s
		_slot_bus[s] = layer["bus"] as StringName
		_slot_score[s] = _compute_score(s)

		var saved_prev: int = prev_slot
		if head_slot < 0:
			head_slot = s
		else:
			_slot_next_sibling[prev_slot] = s
		prev_slot = s
		_handle_head[handle] = head_slot

		var got_phys: bool = _assign_or_steal_physical(s)
		if not got_phys and _ev_virtualize[ev_id] == 0:
			_unlink_and_free_slot(s)
			prev_slot = saved_prev
			head_slot = int(_handle_head[handle]) if _handle_head.has(handle) else -1
			continue
		if got_phys:
			any_physical = true
		spawned_count += 1

	if spawned_count == 0:
		_handle_head.erase(handle)
		_flush_signals()
		return 0
	var dtag: StringName = _ev_duck_tags[ev_id]
	if not String(dtag).is_empty():
		_handle_duck_tag[handle] = dtag
		_ducking.acquire_trigger(dtag)
	_queue_signal(_EMIT_STARTED, handle, event_name, 1.0 if any_physical else 0.0)
	_flush_signals()
	_update_processing()
	return handle


func _assign_or_steal_physical(s: int) -> bool:
	var score_s: float = _slot_score[s]
	if score_s <= _OUT_OF_RANGE_SCORE * 0.5:
		return false
	var ev_id: int = _slot_event_id[s]
	var ev_max: int = _ev_max_voices[ev_id]
	var seq_s: int = _slot_seq[s]
	var steal_old: bool = _ev_steal_oldest[ev_id] != 0
	var victim_s: int = -1
	if _event_phys_count[ev_id] < ev_max:
		if _phys_free_count > 0:
			_phys_free_count -= 1
			_bind_physical(s, _phys_free_stack[_phys_free_count], false)
			return true
		for p: int in range(_built_max_voices):
			var owner: int = _phys_owner[p]
			if owner < 0:
				continue
			if victim_s < 0 or _beats(_slot_score[victim_s], _slot_seq[victim_s], _slot_score[owner], _slot_seq[owner], steal_old):
				victim_s = owner
	else:
		for p: int in range(_built_max_voices):
			var owner: int = _phys_owner[p]
			if owner < 0 or _slot_event_id[owner] != ev_id:
				continue
			if victim_s < 0 or _beats(_slot_score[victim_s], _slot_seq[victim_s], _slot_score[owner], _slot_seq[owner], steal_old):
				victim_s = owner
	if victim_s < 0:
		return false
	if not _beats(score_s, seq_s, _slot_score[victim_s], _slot_seq[victim_s], steal_old):
		return false
	if _ev_virtualize[_slot_event_id[victim_s]] != 0:
		_unbind_physical(victim_s, true)
	else:
		_finish_slot(victim_s)
	if _phys_free_count <= 0:
		return false
	_phys_free_count -= 1
	_bind_physical(s, _phys_free_stack[_phys_free_count], false)
	return true


func _promote_virtual_voices() -> void:
	while _phys_free_count > 0 and _active_count > get_physical_count():
		var best_s: int = -1
		for i: int in range(_active_count):
			var s: int = _active_slots[i]
			if _slot_phys[s] >= 0 or _slot_paused[s] != 0 or _slot_score[s] <= _OUT_OF_RANGE_SCORE * 0.5:
				continue
			var ev_id: int = _slot_event_id[s]
			if _event_phys_count[ev_id] >= _ev_max_voices[ev_id]:
				continue
			if best_s < 0 or _beats(_slot_score[s], _slot_seq[s], _slot_score[best_s], _slot_seq[best_s], _ev_steal_oldest[ev_id] != 0):
				best_s = s
		if best_s < 0:
			break
		_phys_free_count -= 1
		_bind_physical(best_s, _phys_free_stack[_phys_free_count], true)

	if not _scores_dirty:
		return
	_scores_dirty = false

	# Demote any physical 3D voice that drifted past max_distance.
	for p: int in range(_built_max_voices):
		var owner: int = _phys_owner[p]
		if owner >= 0 and _slot_score[owner] <= _OUT_OF_RANGE_SCORE * 0.5:
			if _ev_virtualize[_slot_event_id[owner]] != 0:
				_unbind_physical(owner, true)
			else:
				_finish_slot(owner)
	if _phys_free_count > 0:
		_promote_virtual_voices()
		return

	# Check if any eligible virtual voice clearly overtakes the weakest physical voice.
	for _swap_pass: int in range(4):
		var worst_s: int = -1
		for p: int in range(_built_max_voices):
			var owner: int = _phys_owner[p]
			if owner < 0:
				continue
			if worst_s < 0 or _slot_score[owner] < _slot_score[worst_s]:
				worst_s = owner
		if worst_s < 0:
			break
		var best_v: int = -1
		for i: int in range(_active_count):
			var s: int = _active_slots[i]
			if _slot_phys[s] >= 0 or _slot_paused[s] != 0 or _slot_score[s] <= _slot_score[worst_s] + _SWAP_HYSTERESIS:
				continue
			var ev_id: int = _slot_event_id[s]
			if _event_phys_count[ev_id] >= _ev_max_voices[ev_id]:
				continue
			if best_v < 0 or _slot_score[s] > _slot_score[best_v]:
				best_v = s
		if best_v < 0:
			break
		if _ev_virtualize[_slot_event_id[worst_s]] != 0:
			_unbind_physical(worst_s, true)
		else:
			_finish_slot(worst_s)
		if _phys_free_count > 0:
			_phys_free_count -= 1
			_bind_physical(best_v, _phys_free_stack[_phys_free_count], true)


func _bind_physical(s: int, p: int, is_rejoin: bool) -> void:
	_slot_phys[s] = p
	_phys_owner[p] = s
	var ev_id: int = _slot_event_id[s]
	_event_phys_count[ev_id] += 1
	var use_3d: bool = _slot_is_3d[s] != 0 and p < _players_3d.size()
	_phys_is_3d[p] = 1 if use_3d else 0
	if _slot_phase[s] != PHASE_DELAY:
		_start_player_for_slot(s, p)
	if is_rejoin:
		_queue_signal(_EMIT_PROMOTED, _slot_handle[s], _event_names[ev_id], _slot_phase_pos[s])
		if _timeline_cap > 0 and _tl_lanes.has(_slot_handle[s]):
			var lane: Dictionary = _tl_lanes[_slot_handle[s]] as Dictionary
			var rj: PackedFloat32Array = lane["rejoins"] as PackedFloat32Array
			rj.append(_clock_sec)
			lane["rejoins"] = rj


func _unbind_physical(s: int, demoted: bool) -> void:
	var p: int = _slot_phys[s]
	if p < 0:
		return
	_stop_player(p)
	_slot_phys[s] = -1
	_phys_owner[p] = -1
	var ev_id: int = _slot_event_id[s]
	_event_phys_count[ev_id] = maxi(0, _event_phys_count[ev_id] - 1)
	_phys_free_stack[_phys_free_count] = p
	_phys_free_count += 1
	if demoted:
		_queue_signal(_EMIT_VIRTUALIZED, _slot_handle[s], _event_names[ev_id], 0.0)


func _start_player_for_slot(s: int, p: int) -> void:
	var stream: AudioStream = _phase_stream(s)
	var slen: float = _phase_length(s)
	if stream == null or slen <= 0.0:
		return
	var seek_pos: float = clampf(_slot_phase_pos[s], 0.0, maxf(slen - 0.001, 0.0))
	_slot_last_seek[s] = seek_pos
	var out_db: float = clampf(_slot_vol_db[s] + master_volume_db, SoundEvent.MIN_VOLUME_DB, SoundEvent.MAX_VOLUME_DB)
	var ev_id: int = _slot_event_id[s]
	if _phys_is_3d[p] != 0:
		var p3d: AudioStreamPlayer3D = _players_3d[p]
		p3d.stream = stream
		p3d.bus = _slot_bus[s]
		p3d.volume_db = out_db
		p3d.pitch_scale = _slot_pitch[s]
		p3d.unit_size = _ev_unit_size[ev_id]
		p3d.max_distance = _ev_max_dist[ev_id]
		_set_player_3d_pos(p, Vector3(_slot_pos_x[s], _slot_pos_y[s], _slot_pos_z[s]))
		p3d.stream_paused = false
		if is_inside_tree():
			p3d.play(seek_pos)
			if _paused or _slot_paused[s] != 0:
				p3d.stream_paused = true
	else:
		var p2d: AudioStreamPlayer = _players_2d[p]
		p2d.stream = stream
		p2d.bus = _slot_bus[s]
		p2d.volume_db = out_db
		p2d.pitch_scale = _slot_pitch[s]
		p2d.stream_paused = false
		if is_inside_tree():
			p2d.play(seek_pos)
			if _paused or _slot_paused[s] != 0:
				p2d.stream_paused = true


func _switch_physical_stream(s: int) -> void:
	var p: int = _slot_phys[s]
	if p >= 0:
		_start_player_for_slot(s, p)


func _stop_player(p: int) -> void:
	if _phys_is_3d[p] != 0 and p < _players_3d.size():
		_players_3d[p].stop()
		_players_3d[p].stream_paused = false
	elif p < _players_2d.size():
		_players_2d[p].stop()
		_players_2d[p].stream_paused = false


func _set_player_paused(p: int, paused: bool) -> void:
	if _phys_is_3d[p] != 0 and p < _players_3d.size():
		_players_3d[p].stream_paused = paused
	elif p < _players_2d.size():
		_players_2d[p].stream_paused = paused


func _set_player_3d_pos(p: int, pos: Vector3) -> void:
	var p3d: AudioStreamPlayer3D = _players_3d[p]
	if p3d.is_inside_tree():
		p3d.global_position = pos
	else:
		p3d.position = pos


func _advance_slot(s: int, delta: float) -> bool:
	var rem_dt: float = delta
	if _slot_phase[s] == PHASE_DELAY:
		if rem_dt < _slot_delay_rem[s]:
			_slot_delay_rem[s] -= rem_dt
			return true
		rem_dt -= _slot_delay_rem[s]
		_slot_delay_rem[s] = 0.0
		_slot_phase[s] = PHASE_INTRO if _slot_intro[s] != null else (PHASE_BODY if _slot_body[s] != null else PHASE_OUTRO)
		_slot_phase_pos[s] = 0.0
		if _slot_phys[s] >= 0:
			_switch_physical_stream(s)
	var audio_dt: float = rem_dt * _slot_pitch[s]
	_slot_elapsed[s] += audio_dt
	_slot_phase_pos[s] += audio_dt
	for _guard: int in range(4):
		var ph: int = _slot_phase[s]
		if ph == PHASE_INTRO:
			var ilen: float = _slot_intro_len[s]
			if _slot_phase_pos[s] >= ilen:
				var over: float = _slot_phase_pos[s] - ilen
				if _slot_body[s] != null:
					_slot_phase[s] = PHASE_BODY
					_slot_phase_pos[s] = over
					if _slot_phys[s] >= 0:
						_switch_physical_stream(s)
					continue
				if _slot_outro[s] != null:
					_slot_phase[s] = PHASE_OUTRO
					_slot_phase_pos[s] = over
					if _slot_phys[s] >= 0:
						_switch_physical_stream(s)
					continue
				return false
			break
		elif ph == PHASE_BODY:
			var blen: float = _slot_body_len[s]
			if blen <= 0.0:
				return false
			if _slot_looping[s] != 0:
				if _slot_phase_pos[s] >= blen:
					_slot_phase_pos[s] = fposmod(_slot_phase_pos[s], blen)
					if _slot_phys[s] >= 0 and not _is_natively_looping(_slot_body[s]):
						_switch_physical_stream(s)
				break
			if _slot_phase_pos[s] >= blen:
				var over_b: float = _slot_phase_pos[s] - blen
				if _slot_outro[s] != null:
					_slot_phase[s] = PHASE_OUTRO
					_slot_phase_pos[s] = over_b
					if _slot_phys[s] >= 0:
						_switch_physical_stream(s)
					continue
				return false
			break
		else:
			var olen: float = _slot_outro_len[s]
			if olen <= 0.0 or _slot_phase_pos[s] >= olen:
				return false
			break
	return true


func _finish_slot(s: int) -> void:
	if _slot_alive[s] == 0:
		return
	if _slot_phys[s] >= 0:
		_unbind_physical(s, false)
	var handle: int = _slot_handle[s]
	var ev_name: StringName = _event_names[_slot_event_id[s]]
	var handle_empty: bool = _unlink_and_free_slot(s)
	if handle_empty:
		if _handle_duck_tag.has(handle):
			_ducking.release_trigger(_handle_duck_tag[handle] as StringName)
			_handle_duck_tag.erase(handle)
		_queue_signal(_EMIT_STOPPED, handle, ev_name, 0.0)


func _unlink_and_free_slot(s: int) -> bool:
	var handle: int = _slot_handle[s]
	var handle_empty: bool = false
	if _handle_head.has(handle):
		var cur: int = int(_handle_head[handle])
		if cur == s:
			var nxt: int = _slot_next_sibling[s]
			if nxt < 0:
				_handle_head.erase(handle)
				handle_empty = true
			else:
				_handle_head[handle] = nxt
		else:
			while cur >= 0:
				if _slot_next_sibling[cur] == s:
					_slot_next_sibling[cur] = _slot_next_sibling[s]
					break
				cur = _slot_next_sibling[cur]
	_slot_alive[s] = 0
	_slot_next_sibling[s] = -1
	_slot_intro[s] = null
	_slot_body[s] = null
	_slot_outro[s] = null
	var pos: int = _slot_active_pos[s]
	_active_count -= 1
	if pos < _active_count:
		var moved: int = _active_slots[_active_count]
		_active_slots[pos] = moved
		_slot_active_pos[moved] = pos
	_slot_active_pos[s] = -1
	_free_slots[_free_count] = s
	_free_count += 1
	return handle_empty


func _compute_score(s: int) -> float:
	var base: float = float(_slot_priority[s])
	if _slot_is_3d[s] == 0:
		return base
	var ev_id: int = _slot_event_id[s]
	var dx: float = _slot_pos_x[s] - _listener_x
	var dy: float = _slot_pos_y[s] - _listener_y
	var dz: float = _slot_pos_z[s] - _listener_z
	var dist: float = sqrt(dx * dx + dy * dy + dz * dz)
	var max_d: float = _ev_max_dist[ev_id]
	var weight: float = _ev_dist_weight[ev_id]
	if max_d > 0.0:
		if dist > max_d:
			return _OUT_OF_RANGE_SCORE - dist
		return base - (dist / max_d) * weight
	var u: float = maxf(_ev_unit_size[ev_id], 0.1)
	return base - (1.0 - (u / (u + dist))) * weight


func _update_listener() -> void:
	if _listener_id != 0:
		var lobj := instance_from_id(_listener_id) as Node3D
		if lobj != null and is_instance_valid(lobj):
			if lobj.is_inside_tree() and lobj.global_position.is_finite():
				_listener_x = lobj.global_position.x
				_listener_y = lobj.global_position.y
				_listener_z = lobj.global_position.z
				var rx: Vector3 = lobj.global_basis.x
				_listener_right_x = rx.x
				_listener_right_z = rx.z
			return
		_listener_id = 0
	if _manual_listener or not is_inside_tree():
		return
	var vp: Viewport = get_viewport()
	if vp == null:
		return
	var cam: Camera3D = vp.get_camera_3d()
	if cam != null and is_instance_valid(cam) and cam.global_position.is_finite():
		_listener_x = cam.global_position.x
		_listener_y = cam.global_position.y
		_listener_z = cam.global_position.z
		var rx: Vector3 = cam.global_basis.x
		_listener_right_x = rx.x
		_listener_right_z = rx.z


func _update_processing() -> void:
	if not auto_process or not is_inside_tree():
		set_process(false)
		return
	set_process(not _paused and (_active_count > 0 or _ducking.is_active()))


func _find_handle_layer(handle: int, layer_index: int) -> int:
	if not _handle_head.has(handle):
		return -1
	var s: int = int(_handle_head[handle])
	while s >= 0:
		if _slot_layer_idx[s] == layer_index:
			return s
		s = _slot_next_sibling[s]
	return -1


func _phase_stream(s: int) -> AudioStream:
	var ph: int = _slot_phase[s]
	if ph == PHASE_INTRO:
		return _slot_intro[s]
	if ph == PHASE_BODY:
		return _slot_body[s]
	if ph == PHASE_OUTRO:
		return _slot_outro[s]
	return null


func _phase_length(s: int) -> float:
	var ph: int = _slot_phase[s]
	if ph == PHASE_INTRO:
		return _slot_intro_len[s]
	if ph == PHASE_BODY:
		return _slot_body_len[s]
	if ph == PHASE_OUTRO:
		return _slot_outro_len[s]
	return 0.0


static func _beats(score_a: float, seq_a: int, score_b: float, seq_b: int, steal_oldest: bool) -> bool:
	if score_a > score_b + 0.0001:
		return true
	if score_b > score_a + 0.0001:
		return false
	return seq_a > seq_b if steal_oldest else seq_a < seq_b


static func _is_natively_looping(stream: AudioStream) -> bool:
	var wav := stream as AudioStreamWAV
	if wav != null:
		return wav.loop_mode != AudioStreamWAV.LOOP_DISABLED
	if &"loop" in stream:
		return bool(stream.get(&"loop"))
	return false


func _queue_signal(kind: int, handle: int, ev_name: StringName, val: float) -> void:
	if _emit_count >= _MAX_QUEUED_SIGNALS:
		return
	if _emit_count >= _emit_kind.size():
		var next_cap: int = mini(_emit_kind.size() * 2, _MAX_QUEUED_SIGNALS)
		_emit_kind.resize(next_cap)
		_emit_handle.resize(next_cap)
		_emit_event.resize(next_cap)
		_emit_val.resize(next_cap)
	_emit_kind[_emit_count] = kind
	_emit_handle[_emit_count] = handle
	_emit_event[_emit_count] = ev_name
	_emit_val[_emit_count] = val
	_emit_count += 1


func _flush_signals() -> void:
	if _flushing_signals or _emit_count == 0:
		return
	_flushing_signals = true
	var read_idx: int = 0
	while read_idx < _emit_count:
		var kind: int = _emit_kind[read_idx]
		var handle: int = _emit_handle[read_idx]
		var ev_name: StringName = _emit_event[read_idx]
		var val: float = _emit_val[read_idx]
		read_idx += 1
		if kind == _EMIT_STARTED:
			voice_started.emit(handle, ev_name, val > 0.5)
		elif kind == _EMIT_STOPPED:
			voice_stopped.emit(handle, ev_name)
		elif kind == _EMIT_VIRTUALIZED:
			voice_virtualized.emit(handle, ev_name)
		elif kind == _EMIT_PROMOTED:
			voice_promoted.emit(handle, ev_name, val)
	_emit_count = 0
	_flushing_signals = false


func _record_timeline_frame() -> void:
	if _tl_times.size() >= _timeline_cap:
		return
	_tl_times.append(_clock_sec)
	_tl_phys.append(get_physical_count())
	_tl_active.append(_active_count)
	_tl_duck.append(_ducking.get_min_attenuation_db())
	for i: int in range(_active_count):
		var s: int = _active_slots[i]
		if _slot_layer_idx[s] != 0:
			continue
		var h: int = _slot_handle[s]
		var state: int = 0 if _slot_phys[s] < 0 else _slot_phase[s]
		if not _tl_lanes.has(h):
			_tl_lanes[h] = {
				"event": String(_event_names[_slot_event_id[s]]),
				"priority": _slot_priority[s],
				"segments": [],
				"rejoins": PackedFloat32Array(),
			}
		var lane: Dictionary = _tl_lanes[h] as Dictionary
		var segs: Array = lane["segments"] as Array
		if not segs.is_empty():
			var last_seg: PackedFloat32Array = segs[segs.size() - 1] as PackedFloat32Array
			if int(last_seg[2]) == state:
				last_seg[1] = _clock_sec
				segs[segs.size() - 1] = last_seg
				continue
		segs.append(PackedFloat32Array([_clock_sec, _clock_sec, float(state)]))
	_timeline_rev += 1


func _bus_chain_db(bus_name: StringName) -> float:
	var total_db: float = _ducking.get_bus_attenuation_db(bus_name)
	var bus_idx: int = AudioServer.get_bus_index(bus_name)
	var hops: int = 0
	while bus_idx >= 0 and hops < 16:
		total_db += AudioServer.get_bus_volume_db(bus_idx)
		if bus_idx == 0:
			break
		var send_name: StringName = AudioServer.get_bus_send(bus_idx)
		bus_idx = AudioServer.get_bus_index(send_name)
		hops += 1
	return total_db


func _capture_mix_slice(delta: float) -> void:
	var exact: float = delta * float(_capture_rate) + _capture_frac
	var n_frames: int = int(floor(exact))
	_capture_frac = exact - float(n_frames)
	if n_frames <= 0:
		return
	var base: int = _capture_frames
	_capture_frames += n_frames
	_capture_left.resize(_capture_frames)
	_capture_right.resize(_capture_frames)
	for i: int in range(n_frames):
		_capture_left[base + i] = 0.0
		_capture_right[base + i] = 0.0
	for p: int in range(_built_max_voices):
		var s: int = _phys_owner[p]
		if s < 0 or _slot_paused[s] != 0 or _slot_phase[s] == PHASE_DELAY:
			continue
		var wav := _phase_stream(s) as AudioStreamWAV
		if wav == null or wav.format != AudioStreamWAV.FORMAT_16_BITS or wav.data.is_empty():
			continue
		var src_channels: int = 2 if wav.stereo else 1
		var src_frames: int = wav.data.size() / (2 * src_channels)
		if src_frames <= 1:
			continue
		var bus_name: StringName = _slot_bus[s]
		var bus_db_end: float = _bus_chain_db(bus_name)
		var bus_duck_end: float = _ducking.get_bus_attenuation_db(bus_name)
		var bus_duck_start: float = float(_capture_prev_bus_db.get(bus_name, bus_duck_end))
		var bus_db_start: float = bus_db_end - bus_duck_end + bus_duck_start
		var dist_gain: float = 1.0
		var pan: float = 0.0
		if _slot_is_3d[s] != 0:
			var dx: float = _slot_pos_x[s] - _listener_x
			var dy: float = _slot_pos_y[s] - _listener_y
			var dz: float = _slot_pos_z[s] - _listener_z
			var dist: float = sqrt(dx * dx + dy * dy + dz * dz)
			var u: float = maxf(_ev_unit_size[_slot_event_id[s]], 0.1)
			dist_gain = u / maxf(dist, u)
			if dist > 0.001:
				pan = clampf((dx * _listener_right_x + dz * _listener_right_z) / dist, -1.0, 1.0)
		var pan_l: float = cos((pan + 1.0) * PI * 0.25) * 1.41421356 if _slot_is_3d[s] != 0 else 1.0
		var pan_r: float = sin((pan + 1.0) * PI * 0.25) * 1.41421356 if _slot_is_3d[s] != 0 else 1.0
		var src_step: float = (_slot_pitch[s] * float(wav.mix_rate)) / float(_capture_rate)
		var src_pos: float = _slot_phase_pos[s] * float(wav.mix_rate)
		var looping: bool = _slot_looping[s] != 0 and _slot_phase[s] == PHASE_BODY
		var data: PackedByteArray = wav.data
		var inv_n: float = 1.0 / float(maxi(n_frames, 1))
		for i: int in range(n_frames):
			var sp: float = src_pos + float(i) * src_step
			if looping:
				sp = fposmod(sp, float(src_frames))
			elif sp >= float(src_frames - 1):
				break
			var idx0: int = int(floor(sp))
			var frac: float = sp - float(idx0)
			var idx1: int = (idx0 + 1) % src_frames if looping else mini(idx0 + 1, src_frames - 1)
			var off0: int = idx0 * 2 * src_channels
			var off1: int = idx1 * 2 * src_channels
			var s_l: float = lerpf(float(data.decode_s16(off0)), float(data.decode_s16(off1)), frac) / 32768.0
			var s_r: float = s_l if src_channels == 1 else lerpf(float(data.decode_s16(off0 + 2)), float(data.decode_s16(off1 + 2)), frac) / 32768.0
			var db_i: float = _slot_vol_db[s] + master_volume_db + lerpf(bus_db_start, bus_db_end, float(i) * inv_n)
			var gain: float = db_to_linear(db_i) * dist_gain
			_capture_left[base + i] += s_l * gain * pan_l
			_capture_right[base + i] += s_r * gain * pan_r
