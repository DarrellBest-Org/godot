class_name AaaHapticsPlayer
extends Node
## Mixes and plays `AaaHapticPattern` instances on gamepads with distance falloff, global strength scaling,
## priority stealing/ducking, and automatic motor shutoff on pause, unplug, exit-tree, and quit.
##
## Efficiency: not an autoload; `_process` stays off whenever no voice is active; all voice slots and device
## accumulators live in fixed-size typed arrays preallocated in `_init()` (zero per-frame allocation).
## Voices on one device combine via screen blend (`1 - prod(1 - s_i)`), never exceeding `1.0`, then scale by
## `strength`. Midpoint overlap sampling keeps total impulse and duration consistent at 30 and 144 fps.
## Adaptive triggers are reported as unsupported until Godot's `Input` exposes trigger resistance APIs.

const HapticPattern := preload("res://addons/aaa_input/haptic_pattern.gd")

const MAX_VOICES_CAP := 32
const MAX_DEVICES := 8
const MOTOR_EPS := 0.0005
const TIME_EPS := 1.0e-6
const UNSET_PRIORITY := -2147483648
const UNSUPPORTED_TRIGGER_REASON := "Godot Input does not expose adaptive trigger resistance yet."

## Emitted when a caller or pattern requests an adaptive trigger effect on an unsupported backend.
signal adaptive_trigger_unsupported(device: int, side: int, mode: int, reason: String)

## Global strength multiplier `[0, 1]`. At `0.0`, nothing is sent to any device.
@export_range(0.0, 1.0, 0.01) var strength := 1.0:
	set(value):
		strength = clampf(value, 0.0, 1.0)
		if strength <= 0.0:
			stop_all()
		elif _active_count > 0 and not _paused:
			set_process(true)
@export_range(0, 7) var default_device := 0
@export_range(1, 32) var max_voices := 16:
	set(value):
		max_voices = clampi(value, 1, MAX_VOICES_CAP)
		_trim_excess_voices()
## Attenuation `[0, 1]` applied to voices with priority strictly below the highest active priority on one device.
@export_range(0.0, 1.0, 0.01) var priority_ducking := 0.0:
	set(value):
		priority_ducking = clampf(value, 0.0, 1.0)
@export var stop_on_pause := true:
	set(value):
		stop_on_pause = value
		if not stop_on_pause and _paused:
			_paused = false
			if _active_count > 0 and strength > 0.0:
				set_process(true)
## Optional 3D listener node for distance falloff (falls back to active `Camera3D`, then `listener_position`).
@export var listener: Node3D = null
@export var listener_position := Vector3.ZERO

## Optional test backend (`start_joy_vibration(dev, weak, strong, dur)` + `stop_joy_vibration(dev)`). Null uses `Input`.
var device_backend: Object = null
var last_trigger_status: Dictionary = {}

var _paused := false
var _active_count := 0
var _next_voice_id := 1
var _max_used_device := 0
var _connected_joy_signal := false

var _v_id := PackedInt32Array()
var _v_device := PackedInt32Array()
var _v_priority := PackedInt32Array()
var _v_pattern: Array[HapticPattern] = []
var _v_time := PackedFloat64Array()
var _v_duration := PackedFloat64Array()
var _v_gain := PackedFloat32Array()
var _v_loop := PackedByteArray()
var _v_spatial := PackedByteArray()
var _v_pos := PackedVector3Array()
var _v_max_dist := PackedFloat32Array()
var _v_falloff := PackedFloat32Array()
var _v_source_node: Array[Node3D] = []
var _v_frame_weak := PackedFloat32Array()
var _v_frame_strong := PackedFloat32Array()

var _dev_running := PackedByteArray()
var _dev_weak := PackedFloat32Array()
var _dev_strong := PackedFloat32Array()
var _dev_inv_weak := PackedFloat32Array()
var _dev_inv_strong := PackedFloat32Array()
var _dev_touched := PackedByteArray()
var _dev_max_prio := PackedInt32Array()


func _init() -> void:
	_v_id.resize(MAX_VOICES_CAP)
	_v_device.resize(MAX_VOICES_CAP)
	_v_priority.resize(MAX_VOICES_CAP)
	_v_pattern.resize(MAX_VOICES_CAP)
	_v_time.resize(MAX_VOICES_CAP)
	_v_duration.resize(MAX_VOICES_CAP)
	_v_gain.resize(MAX_VOICES_CAP)
	_v_loop.resize(MAX_VOICES_CAP)
	_v_spatial.resize(MAX_VOICES_CAP)
	_v_pos.resize(MAX_VOICES_CAP)
	_v_max_dist.resize(MAX_VOICES_CAP)
	_v_falloff.resize(MAX_VOICES_CAP)
	_v_source_node.resize(MAX_VOICES_CAP)
	_v_frame_weak.resize(MAX_VOICES_CAP)
	_v_frame_strong.resize(MAX_VOICES_CAP)
	_dev_running.resize(MAX_DEVICES)
	_dev_weak.resize(MAX_DEVICES)
	_dev_strong.resize(MAX_DEVICES)
	_dev_inv_weak.resize(MAX_DEVICES)
	_dev_inv_strong.resize(MAX_DEVICES)
	_dev_touched.resize(MAX_DEVICES)
	_dev_max_prio.resize(MAX_DEVICES)
	set_process(false)
	set_physics_process(false)


func _ready() -> void:
	set_physics_process(false)
	set_process(_active_count > 0 and strength > 0.0 and not _paused)


func _enter_tree() -> void:
	if not _connected_joy_signal and not Input.joy_connection_changed.is_connected(on_joy_connection_changed):
		Input.joy_connection_changed.connect(on_joy_connection_changed)
		_connected_joy_signal = true
	var tree := get_tree()
	_paused = tree != null and tree.paused and stop_on_pause
	if _paused:
		_silence_all_devices()
		set_process(false)
	elif _active_count > 0 and strength > 0.0:
		set_process(true)


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_PAUSED:
			if stop_on_pause:
				_paused = true
				_silence_all_devices()
				set_process(false)
		NOTIFICATION_UNPAUSED:
			_paused = false
			if _active_count > 0 and strength > 0.0:
				set_process(true)
		NOTIFICATION_WM_CLOSE_REQUEST:
			stop_all()
		NOTIFICATION_EXIT_TREE:
			if _connected_joy_signal and Input.joy_connection_changed.is_connected(on_joy_connection_changed):
				Input.joy_connection_changed.disconnect(on_joy_connection_changed)
			_connected_joy_signal = false
			_paused = false
			stop_all()
		NOTIFICATION_PREDELETE:
			_silence_all_devices()


## Bounded distance falloff in `[0, 1]`: `1` at `0 m`, `(1 - d / max_m)^power` inside range, `0` at/beyond `max_m`.
static func distance_attenuation(distance_m: float, max_distance_m: float, falloff_power: float = 2.0) -> float:
	if max_distance_m <= 0.0 or distance_m >= max_distance_m:
		return 0.0
	return 1.0 if distance_m <= 0.0 else pow(1.0 - (distance_m / max_distance_m), maxf(falloff_power, 0.01))


static func supports_adaptive_triggers(_device: int = 0) -> bool:
	return false


func get_capabilities(device: int = 0) -> Dictionary:
	return {
		"device": device, "rumble": true, "weak_motor": true, "strong_motor": true,
		"adaptive_triggers": false, "adaptive_triggers_reason": UNSUPPORTED_TRIGGER_REASON,
	}


func set_trigger_effect(device: int, side: int, mode: int, _params: Dictionary = {}) -> Dictionary:
	var result := {
		"ok": false, "supported": false, "code": "unsupported", "device": device,
		"side": side, "mode": mode, "message": UNSUPPORTED_TRIGGER_REASON,
	}
	last_trigger_status = result
	adaptive_trigger_unsupported.emit(device, side, mode, UNSUPPORTED_TRIGGER_REASON)
	return result


## Starts `pattern` on `device` (`< 0` uses `default_device`). Returns voice ID `> 0`, or `-1` if skipped/evicted.
func play(pattern: HapticPattern, gain: float = 1.0, device: int = -1, priority_override: int = UNSET_PRIORITY) -> int:
	return _start_voice(pattern, gain, device, priority_override, false, Vector3.ZERO, 0.0, 2.0, null)


## Starts `pattern` attenuated by 3D distance from `world_position` (or moving `source_node`) to the listener.
func play_at(
	pattern: HapticPattern, world_position: Vector3, max_distance_m: float = 20.0, falloff_power: float = 2.0,
	gain: float = 1.0, device: int = -1, source_node: Node3D = null, priority_override: int = UNSET_PRIORITY,
) -> int:
	if not is_finite(max_distance_m) or max_distance_m <= 0.0:
		return -1
	return _start_voice(pattern, gain, device, priority_override, true, world_position, max_distance_m, falloff_power, source_node)


func _start_voice(
	pattern: HapticPattern, gain: float, device: int, priority_override: int, is_spatial: bool,
	world_pos: Vector3, max_dist_m: float, falloff_pow: float, source_node: Node3D,
) -> int:
	if pattern == null or not is_finite(gain) or gain <= 0.0 or strength <= 0.0:
		return -1
	var dev := default_device if device < 0 else device
	if dev < 0 or dev >= MAX_DEVICES:
		return -1
	var dur := pattern.total_duration()
	if not is_finite(dur) or dur <= 0.0:
		return -1
	var prio := pattern.priority if priority_override == UNSET_PRIORITY else priority_override
	var replacing := _active_count >= max_voices
	var slot := _allocate_slot(prio)
	if slot < 0:
		return -1
	var previous_device := _v_device[slot] if replacing else -1
	var voice_id := _next_voice_id
	_next_voice_id += 1
	_v_id[slot] = voice_id
	_v_device[slot] = dev
	_v_priority[slot] = prio
	_v_pattern[slot] = pattern
	_v_time[slot] = 0.0
	_v_duration[slot] = dur
	_v_gain[slot] = clampf(gain, 0.0, 1.0)
	_v_loop[slot] = 1 if pattern.loop else 0
	_v_spatial[slot] = 1 if is_spatial else 0
	_v_pos[slot] = world_pos
	_v_max_dist[slot] = max_dist_m
	_v_falloff[slot] = maxf(falloff_pow, 0.01)
	_v_source_node[slot] = source_node
	_max_used_device = maxi(_max_used_device, dev)
	if not _paused:
		set_process(true)
	# Finish the replacement before calling any backend or signal listener. A listener
	# may stop, move or replace this voice before play() returns.
	if previous_device >= 0 and previous_device != dev and not _device_has_voices(previous_device):
		_send_stop(previous_device)
		if not is_instance_valid(self) or not _has_voice(voice_id):
			return -1
	if pattern.left_trigger_mode != HapticPattern.TriggerMode.OFF:
		set_trigger_effect(dev, HapticPattern.TriggerSide.LEFT, pattern.left_trigger_mode, pattern.left_trigger_params)
		if not is_instance_valid(self) or not _has_voice(voice_id):
			return -1
	if pattern.right_trigger_mode != HapticPattern.TriggerMode.OFF:
		set_trigger_effect(dev, HapticPattern.TriggerSide.RIGHT, pattern.right_trigger_mode, pattern.right_trigger_params)
		if not is_instance_valid(self) or not _has_voice(voice_id):
			return -1
	return voice_id


func _has_voice(voice_id: int) -> bool:
	for i in _active_count:
		if _v_id[i] == voice_id:
			return true
	return false


func _allocate_slot(priority: int) -> int:
	if _active_count < max_voices:
		var slot := _active_count
		_active_count += 1
		return slot
	var victim := -1
	var lowest_prio := priority
	var oldest_time := -1.0
	for i in _active_count:
		var p := _v_priority[i]
		if p < lowest_prio or (p == lowest_prio and _v_time[i] > oldest_time):
			lowest_prio = p
			oldest_time = _v_time[i]
			victim = i
	return victim


func stop(voice_id: int) -> void:
	for i in _active_count:
		if _v_id[i] == voice_id:
			var dev := _v_device[i]
			_remove_slot(i)
			if not _device_has_voices(dev):
				_send_stop(dev)
			if _active_count == 0:
				_silence_all_devices()
				set_process(false)
			return


func stop_device(device: int) -> void:
	if device < 0 or device >= MAX_DEVICES:
		return
	var i := 0
	while i < _active_count:
		if _v_device[i] == device:
			_remove_slot(i)
		else:
			i += 1
	_send_stop(device)
	if _active_count == 0:
		set_process(false)


func stop_all() -> void:
	for i in _active_count:
		_v_pattern[i] = null
		_v_source_node[i] = null
	_active_count = 0
	_silence_all_devices()
	set_process(false)


func on_joy_connection_changed(device: int, connected: bool) -> void:
	if not connected:
		stop_device(device)


func _process(delta: float) -> void:
	step(delta)


func _trim_excess_voices() -> void:
	while _active_count > max_voices:
		var victim := 0
		var lowest_prio := _v_priority[0]
		var oldest_time := _v_time[0]
		for i in range(1, _active_count):
			var p := _v_priority[i]
			if p < lowest_prio or (p == lowest_prio and _v_time[i] > oldest_time):
				lowest_prio = p
				oldest_time = _v_time[i]
				victim = i
		var dev := _v_device[victim]
		_remove_slot(victim)
		if not _device_has_voices(dev):
			_send_stop(dev)
	if _active_count == 0:
		_silence_all_devices()
		set_process(false)


## Advances all active voices by `delta` seconds and updates motors. Zero heap allocation per call.
func step(delta: float) -> void:
	if _paused or strength <= 0.0 or not is_finite(delta):
		return
	var p_idx := 0
	while p_idx < _active_count:
		if _v_loop[p_idx] == 0 and _v_time[p_idx] >= _v_duration[p_idx] - TIME_EPS:
			_remove_slot(p_idx)
		else:
			p_idx += 1
	if _active_count == 0:
		_silence_all_devices()
		set_process(false)
		return
	var dt := maxf(delta, 0.0)
	var dev_limit := _max_used_device + 1
	for d in dev_limit:
		_dev_inv_weak[d] = 1.0
		_dev_inv_strong[d] = 1.0
		_dev_touched[d] = 0
		_dev_max_prio[d] = UNSET_PRIORITY
	var use_duck := priority_ducking > 0.0 and _active_count > 1
	var listener_pos := Vector3.ZERO
	var have_listener := false
	for i in _active_count:
		var t := _v_time[i]
		var dur := _v_duration[i]
		var sample_t: float
		var frame_weight := 1.0
		var next_t := t + dt
		if _v_loop[i] != 0:
			sample_t = fposmod(t + 0.5 * dt, dur)
			next_t = fposmod(next_t, dur)
		else:
			var t_end := minf(next_t, dur)
			sample_t = 0.5 * (t + t_end)
			if dt > 0.0:
				frame_weight = (t_end - t) / dt
		var gain := _v_gain[i] * frame_weight
		if _v_spatial[i] != 0:
			if not have_listener:
				listener_pos = _resolve_listener_position()
				have_listener = true
			var src_node := _v_source_node[i]
			var src_pos: Vector3
			if src_node != null and is_instance_valid(src_node) and src_node.is_inside_tree():
				src_pos = src_node.global_position
				_v_pos[i] = src_pos
			else:
				src_pos = _v_pos[i]
			gain *= distance_attenuation(listener_pos.distance_to(src_pos), _v_max_dist[i], _v_falloff[i])
		_v_time[i] = next_t
		var w := 0.0
		var s := 0.0
		if gain > 0.0:
			var motor := _v_pattern[i].sample(sample_t)
			w = clampf(motor.x * gain, 0.0, 1.0)
			s = clampf(motor.y * gain, 0.0, 1.0)
		var d := _v_device[i]
		if use_duck:
			_v_frame_weak[i] = w
			_v_frame_strong[i] = s
			if (w > MOTOR_EPS or s > MOTOR_EPS) and _v_priority[i] > _dev_max_prio[d]:
				_dev_max_prio[d] = _v_priority[i]
		elif w > 0.0 or s > 0.0:
			_dev_inv_weak[d] *= 1.0 - w
			_dev_inv_strong[d] *= 1.0 - s
			_dev_touched[d] = 1
	if use_duck:
		var duck_mult := 1.0 - priority_ducking
		for i in _active_count:
			var w := _v_frame_weak[i]
			var s := _v_frame_strong[i]
			if w <= 0.0 and s <= 0.0:
				continue
			var d := _v_device[i]
			if _v_priority[i] < _dev_max_prio[d]:
				w *= duck_mult
				s *= duck_mult
			if w > 0.0 or s > 0.0:
				_dev_inv_weak[d] *= 1.0 - w
				_dev_inv_strong[d] *= 1.0 - s
				_dev_touched[d] = 1
	var master := strength
	for d in dev_limit:
		if _dev_touched[d] != 0:
			_apply_motor(d, clampf((1.0 - _dev_inv_weak[d]) * master, 0.0, 1.0), clampf((1.0 - _dev_inv_strong[d]) * master, 0.0, 1.0))
		elif _dev_running[d] != 0:
			_send_stop(d)


func _remove_slot(index: int) -> void:
	var last := _active_count - 1
	if index != last:
		_v_id[index] = _v_id[last]
		_v_device[index] = _v_device[last]
		_v_priority[index] = _v_priority[last]
		_v_pattern[index] = _v_pattern[last]
		_v_time[index] = _v_time[last]
		_v_duration[index] = _v_duration[last]
		_v_gain[index] = _v_gain[last]
		_v_loop[index] = _v_loop[last]
		_v_spatial[index] = _v_spatial[last]
		_v_pos[index] = _v_pos[last]
		_v_max_dist[index] = _v_max_dist[last]
		_v_falloff[index] = _v_falloff[last]
		_v_source_node[index] = _v_source_node[last]
	_v_pattern[last] = null
	_v_source_node[last] = null
	_active_count = last


func _device_has_voices(device: int) -> bool:
	for i in _active_count:
		if _v_device[i] == device:
			return true
	return false


func _resolve_listener_position() -> Vector3:
	if listener != null and is_instance_valid(listener) and listener.is_inside_tree():
		return listener.global_position
	if is_inside_tree():
		var vp := get_viewport()
		if vp != null:
			var cam := vp.get_camera_3d()
			if cam != null and cam.is_inside_tree():
				return cam.global_position
	return listener_position


func _apply_motor(device: int, weak: float, strong: float) -> void:
	if weak <= MOTOR_EPS and strong <= MOTOR_EPS:
		if _dev_running[device] != 0:
			_send_stop(device)
		return
	if _dev_running[device] != 0 and absf(weak - _dev_weak[device]) <= MOTOR_EPS and absf(strong - _dev_strong[device]) <= MOTOR_EPS:
		return
	_dev_running[device] = 1
	_dev_weak[device] = weak
	_dev_strong[device] = strong
	if device_backend != null:
		if is_instance_valid(device_backend):
			device_backend.call(&"start_joy_vibration", device, weak, strong, 0.0)
	else:
		Input.start_joy_vibration(device, weak, strong, 0.0)


func _send_stop(device: int) -> void:
	if _dev_running.is_empty() or _dev_running[device] == 0:
		return
	_dev_running[device] = 0
	_dev_weak[device] = 0.0
	_dev_strong[device] = 0.0
	if device_backend != null:
		if is_instance_valid(device_backend):
			device_backend.call(&"stop_joy_vibration", device)
	else:
		Input.stop_joy_vibration(device)


func _silence_all_devices() -> void:
	if _dev_running.is_empty():
		return
	for d in range(_max_used_device + 1):
		if _dev_running[d] != 0:
			_send_stop(d)


func active_voice_count() -> int:
	return _active_count


func get_motor_state(device: int = 0) -> Vector2:
	return Vector2(_dev_weak[device], _dev_strong[device]) if device >= 0 and device < MAX_DEVICES else Vector2.ZERO


func is_motor_running(device: int = 0) -> bool:
	return device >= 0 and device < MAX_DEVICES and _dev_running[device] != 0


func is_haptics_paused() -> bool:
	return _paused
