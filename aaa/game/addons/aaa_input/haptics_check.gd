extends SceneTree
## Headless verification harness for `addons/aaa_input/` (`tests/test_haptics.py`):
##
##     godot --headless --path game --script res://addons/aaa_input/haptics_check.gd
##
## Prints one JSON line "BUILD HAPTICS {json}".

const HapticPattern := preload("res://addons/aaa_input/haptic_pattern.gd")
const HapticsPlayer := preload("res://addons/aaa_input/haptics_player.gd")
const HapticsDebugView := preload("res://addons/aaa_input/haptics_debug_view.gd")


class FakeDevice extends RefCounted:
	var now_s := 0.0
	var events: Array[Dictionary] = []
	var start_calls := 0
	var stop_calls := 0
	var motor_weak := PackedFloat32Array()
	var motor_strong := PackedFloat32Array()

	func _init() -> void:
		motor_weak.resize(HapticsPlayer.MAX_DEVICES)
		motor_strong.resize(HapticsPlayer.MAX_DEVICES)

	func start_joy_vibration(device: int, weak: float, strong: float, duration: float = 0.0) -> void:
		start_calls += 1
		if device >= 0 and device < motor_weak.size():
			motor_weak[device] = weak
			motor_strong[device] = strong
		events.append({"t": snappedf(now_s, 0.00001), "kind": "start", "device": device, "weak": weak, "strong": strong, "duration": duration})

	func stop_joy_vibration(device: int) -> void:
		stop_calls += 1
		if device >= 0 and device < motor_weak.size():
			motor_weak[device] = 0.0
			motor_strong[device] = 0.0
		events.append({"t": snappedf(now_s, 0.00001), "kind": "stop", "device": device, "weak": 0.0, "strong": 0.0})


class SilentFastDevice extends RefCounted:
	var last_weak := 0.0
	var last_strong := 0.0
	var updates := 0

	func start_joy_vibration(_device: int, weak: float, strong: float, _duration: float = 0.0) -> void:
		last_weak = weak
		last_strong = strong
		updates += 1

	func stop_joy_vibration(_device: int) -> void:
		last_weak = 0.0
		last_strong = 0.0


class FakeNodeBackend extends Node:
	var start_calls := 0
	var stop_calls := 0

	func start_joy_vibration(_device: int, _weak: float, _strong: float, _duration: float = 0.0) -> void:
		start_calls += 1

	func stop_joy_vibration(_device: int) -> void:
		stop_calls += 1


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var perf := _check_perf()
	var report := {
		"cpu_ms": perf["cpu_ms"], "memory_bytes": perf["memory_bytes"], "idle": _check_idle(),
		"mixing": _check_mixing_layers_priority(), "falloff": _check_falloff(),
		"strength_setting": _check_strength_setting(), "lifecycle": _check_lifecycle(),
		"fps_parity": _check_fps_parity(), "adaptive_triggers": _check_adaptive_triggers(),
		"slot_reuse": _check_slot_reuse(),
		"proof_patterns": _check_proof_patterns(), "perf": perf,
	}
	print("BUILD HAPTICS " + JSON.stringify(report))
	await process_frame
	quit(0)


func _make_player(fake: Object) -> HapticsPlayer:
	var p := HapticsPlayer.new()
	p.device_backend = fake
	root.add_child(p)
	return p


func _free_player(p: HapticsPlayer) -> void:
	if p.get_parent() != null:
		p.get_parent().remove_child(p)
	p.free()


func _const_pattern(weak: float, strong: float, dur: float = 0.5, prio: int = 0) -> HapticPattern:
	var pat := HapticPattern.new()
	pat.duration = dur
	pat.priority = prio
	if weak > 0.0:
		pat.weak_curve = HapticPattern.make_constant_curve(weak)
	if strong > 0.0:
		pat.strong_curve = HapticPattern.make_constant_curve(strong)
	return pat


func _check_idle() -> Dictionary:
	var fake := FakeDevice.new()
	var p := _make_player(fake)
	var idle_proc := p.is_processing()
	var idle_phys := p.is_physics_processing()
	var idle_events := fake.events.size()
	var dbg := HapticsDebugView.new()
	dbg.history_samples = 32
	root.add_child(dbg)
	var dbg_no_player := dbg.is_processing()
	dbg.player = p
	dbg.visible = false
	var dbg_hidden := dbg.is_processing()
	# Visible debug view attached to an idle player must draw once then stop redrawing (zero idle allocs).
	dbg.visible = true
	for _k in 10:
		dbg._process(1.0 / 60.0)
	var dbg_idle_redraws := dbg.redraw_count
	p.play(_const_pattern(0.5, 0.4, 0.1))
	var proc_playing := p.is_processing()
	for i in 4:
		fake.now_s = float(i) * 0.05
		p.step(0.05)
		dbg._process(0.05)
	for _k in 40:
		dbg._process(1.0 / 60.0)
	var redraws_settled := dbg.redraw_count
	for _k in 10:
		dbg._process(1.0 / 60.0)
	var dbg_extra_after_settle := dbg.redraw_count - redraws_settled
	root.remove_child(dbg)
	dbg.free()
	var out := {
		"idle_processing": idle_proc, "idle_physics_processing": idle_phys, "idle_events": idle_events,
		"debug_idle_no_player": dbg_no_player, "debug_idle_hidden": dbg_hidden,
		"debug_idle_redraws": dbg_idle_redraws, "debug_extra_after_settle": dbg_extra_after_settle,
		"processing_while_playing": proc_playing, "processing_after_finish": p.is_processing(),
		"running_after_finish": p.is_motor_running(0),
		"last_event_kind": String(fake.events[-1]["kind"]) if not fake.events.is_empty() else "",
	}
	_free_player(p)
	return out


func _check_mixing_layers_priority() -> Dictionary:
	var p := _make_player(FakeDevice.new())
	p.play(_const_pattern(0.6, 0.5, 0.5))
	p.play(_const_pattern(0.6, 0.5, 0.5))
	p.step(1.0 / 60.0)
	var two_mix := p.get_motor_state(0)
	p.stop_all()
	for _i in 8:
		p.play(_const_pattern(0.9, 0.9, 0.5))
	p.step(1.0 / 60.0)
	var eight_mix := p.get_motor_state(0)
	p.stop_all()
	var over_c := Curve.new()
	over_c.max_value = 2.0
	over_c.add_point(Vector2(0.0, 1.8), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	over_c.add_point(Vector2(1.0, 1.8), 0.0, 0.0, Curve.TANGENT_LINEAR, Curve.TANGENT_LINEAR)
	var over_pat := HapticPattern.new()
	over_pat.add_layer(over_c, over_c, 0.0, 0.2, 1.5, 1.5, 0)
	p.play(over_pat)
	p.step(1.0 / 60.0)
	var clamped_mix := p.get_motor_state(0)
	p.stop_all()
	var layered := HapticPattern.new()
	layered.duration = 0.4
	layered.add_layer(null, HapticPattern.make_constant_curve(0.5), 0.0, 0.4, 1.0, 1.0, 1)
	layered.add_layer(HapticPattern.make_constant_curve(0.8), HapticPattern.make_constant_curve(0.4), 0.1, 0.2, 1.0, 1.0, 2)
	var t005 := layered.sample(0.05)
	var t020_blend := layered.sample(0.20)
	var t035 := layered.sample(0.35)
	layered.layer_priority_ducking = 1.0
	var t020_over := layered.sample(0.20)
	p.max_voices = 2
	var v_a := p.play(_const_pattern(0.2, 0.2, 1.0, 1))
	p.step(0.05)
	var v_b := p.play(_const_pattern(0.3, 0.3, 1.0, 1))
	var v_hi := p.play(_const_pattern(0.7, 0.0, 1.0, 5))
	var v_rej := p.play(_const_pattern(0.9, 0.9, 1.0, 0))
	p.step(1.0 / 60.0)
	var after_steal := p.get_motor_state(0)
	var cap_voices := p.active_voice_count()
	p.stop_all()
	p.max_voices = 8
	p.priority_ducking = 0.5
	p.play(_const_pattern(0.8, 0.0, 0.5, 1))
	p.play(_const_pattern(0.0, 0.6, 0.5, 5))
	p.step(1.0 / 60.0)
	var ducked := p.get_motor_state(0)
	p.stop_all()

	# Lowering max_voices trims excess lowest-priority voices immediately.
	p.priority_ducking = 0.0
	p.play(_const_pattern(0.1, 0.0, 0.5, 1))
	p.play(_const_pattern(0.2, 0.0, 0.5, 2))
	p.play(_const_pattern(0.5, 0.0, 0.5, 5))
	p.play(_const_pattern(0.0, 0.6, 0.5, 6))
	p.max_voices = 2
	var trimmed_count := p.active_voice_count()
	p.step(1.0 / 60.0)
	var trimmed_mix := p.get_motor_state(0)
	p.stop_all()

	# Expired high-priority voice must not duck audible lower-priority voice for a frame.
	p.max_voices = 8
	p.priority_ducking = 1.0
	p.play(_const_pattern(0.9, 0.0, 0.05, 10))
	p.play(_const_pattern(0.8, 0.0, 0.50, 1))
	p.step(0.05)
	var duck_while_hi_active := p.get_motor_state(0)
	p.step(0.05)
	var duck_after_hi_expired := p.get_motor_state(0)
	p.stop_all()

	# Out-of-range spatial high-priority voice (attenuation 0) must not duck audible lower-priority voice.
	p.listener_position = Vector3.ZERO
	p.play_at(_const_pattern(0.9, 0.0, 0.5, 10), Vector3(15.0, 0.0, 0.0), 10.0, 2.0)
	p.play(_const_pattern(0.8, 0.0, 0.5, 1))
	p.step(1.0 / 60.0)
	var duck_with_oor_hi := p.get_motor_state(0)
	_free_player(p)
	return {
		"two_mix": [two_mix.x, two_mix.y], "eight_mix": [eight_mix.x, eight_mix.y],
		"clamped_mix": [clamped_mix.x, clamped_mix.y], "layer_t005": [t005.x, t005.y],
		"layer_t020_blend": [t020_blend.x, t020_blend.y], "layer_t035": [t035.x, t035.y],
		"layer_t020_override": [t020_over.x, t020_over.y], "steal_ids": [v_a, v_b, v_hi, v_rej],
		"voices_at_cap": cap_voices, "after_steal": [after_steal.x, after_steal.y], "ducked_mix": [ducked.x, ducked.y],
		"trimmed_count": trimmed_count, "trimmed_mix": [trimmed_mix.x, trimmed_mix.y],
		"duck_while_hi_active": [duck_while_hi_active.x, duck_while_hi_active.y],
		"duck_after_hi_expired": [duck_after_hi_expired.x, duck_after_hi_expired.y],
		"duck_with_oor_hi": [duck_with_oor_hi.x, duck_with_oor_hi.y],
	}


func _check_falloff() -> Dictionary:
	var p := _make_player(FakeDevice.new())
	p.listener_position = Vector3.ZERO
	var unit := _const_pattern(1.0, 1.0, 0.5)
	var samples := {}
	for dist: float in [0.0, 5.0, 10.0, 15.0]:
		p.stop_all()
		p.play_at(unit, Vector3(dist, 0.0, 0.0), 10.0, 2.0)
		p.step(1.0 / 60.0)
		var m := p.get_motor_state(0)
		samples[str(int(dist))] = [m.x, m.y]
	p.stop_all()
	var src := Node3D.new()
	root.add_child(src)
	src.global_position = Vector3.ZERO
	p.play_at(unit, Vector3.ZERO, 10.0, 2.0, 1.0, 0, src)
	p.step(1.0 / 60.0)
	var near_m := p.get_motor_state(0)
	src.global_position = Vector3(5.0, 0.0, 0.0)
	p.step(1.0 / 60.0)
	var mid_m := p.get_motor_state(0)
	# Removing source_node mid-playback must retain last valid position and log no C++ error.
	root.remove_child(src)
	p.step(1.0 / 60.0)
	var detached_src_m := p.get_motor_state(0)
	src.free()
	p.stop_all()

	# Never-in-tree source_node and listener fall back to world_position / listener_position cleanly.
	var off_src := Node3D.new()
	p.play_at(unit, Vector3(5.0, 0.0, 0.0), 10.0, 2.0, 1.0, 0, off_src)
	p.step(1.0 / 60.0)
	var off_src_m := p.get_motor_state(0)
	off_src.free()
	p.stop_all()

	var off_lis := Node3D.new()
	p.listener = off_lis
	p.listener_position = Vector3(5.0, 0.0, 0.0)
	p.play_at(unit, Vector3.ZERO, 10.0, 2.0)
	p.step(1.0 / 60.0)
	var off_lis_m := p.get_motor_state(0)
	p.listener = null
	off_lis.free()
	_free_player(p)
	return {
		"distances": samples, "moving_near": [near_m.x, near_m.y], "moving_mid": [mid_m.x, mid_m.y],
		"detached_src": [detached_src_m.x, detached_src_m.y],
		"off_tree_src": [off_src_m.x, off_src_m.y], "off_tree_listener": [off_lis_m.x, off_lis_m.y],
	}


func _check_strength_setting() -> Dictionary:
	var fake := FakeDevice.new()
	var p := _make_player(fake)
	p.strength = 0.0
	var pat := _const_pattern(0.8, 0.6, 0.5)
	var id_zero := p.play(pat)
	for _i in 20:
		p.step(1.0 / 60.0)
	var calls_zero := fake.events.size()
	var proc_zero := p.is_processing()
	p.strength = 0.5
	p.play(pat)
	p.step(1.0 / 60.0)
	var half_m := p.get_motor_state(0)
	p.strength = 0.0
	var stopped_mid := not p.is_motor_running(0) and fake.motor_weak[0] == 0.0 and fake.motor_strong[0] == 0.0
	var ev_at_mute := fake.events.size()
	for _i in 10:
		p.step(1.0 / 60.0)
	var extra_muted := fake.events.size() - ev_at_mute
	# Raising strength again after muting must not resurrect stale frozen one-shot voices.
	p.strength = 0.5
	for _i in 5:
		p.step(1.0 / 60.0)
	var resurrected_voices := p.active_voice_count()
	var after_unmute_m := p.get_motor_state(0)
	_free_player(p)
	return {
		"id_at_zero": id_zero, "calls_at_zero": calls_zero, "proc_at_zero": proc_zero,
		"half_motor": [half_m.x, half_m.y], "stopped_mid": stopped_mid, "extra_events_while_muted": extra_muted,
		"resurrected_voices": resurrected_voices, "after_unmute_motor": [after_unmute_m.x, after_unmute_m.y],
	}


func _check_lifecycle() -> Dictionary:
	var f_p := FakeDevice.new()
	var p_p := _make_player(f_p)
	p_p.play(_const_pattern(0.7, 0.5, 0.4))
	p_p.step(0.05)
	var before_pause := [f_p.motor_weak[0], f_p.motor_strong[0]]
	paused = true
	var on_pause := [f_p.motor_weak[0], f_p.motor_strong[0]]
	var stops_on_pause := f_p.stop_calls
	var ev_at_pause := f_p.events.size()
	p_p.step(0.1)
	var extra_paused := f_p.events.size() - ev_at_pause
	paused = false
	p_p.step(0.05)
	var after_unpause := [f_p.motor_weak[0], f_p.motor_strong[0]]
	# Removing while paused, unpausing tree, and re-entering must clear `_paused` instead of staying stuck.
	paused = true
	root.remove_child(p_p)
	paused = false
	root.add_child(p_p)
	var paused_after_reenter := p_p.is_haptics_paused()
	p_p.play(_const_pattern(0.6, 0.4, 0.3))
	p_p.step(0.05)
	var after_reenter := [f_p.motor_weak[0], f_p.motor_strong[0]]
	_free_player(p_p)

	var f_u := FakeDevice.new()
	var p_u := _make_player(f_u)
	p_u.play(_const_pattern(0.8, 0.7, 0.5), 1.0, 0)
	p_u.play(_const_pattern(0.4, 0.6, 0.5), 1.0, 1)
	p_u.step(0.05)
	p_u.on_joy_connection_changed(0, false)
	var d0_unplug := [f_u.motor_weak[0], f_u.motor_strong[0]]
	var d1_unplug := [f_u.motor_weak[1], f_u.motor_strong[1]]
	p_u.step(0.05)
	var d0_off := f_u.motor_weak[0] == 0.0 and f_u.motor_strong[0] == 0.0
	_free_player(p_u)

	var f_q := FakeDevice.new()
	var p_q := _make_player(f_q)
	p_q.play(_const_pattern(0.9, 0.8, 1.0))
	p_q.step(0.05)
	p_q.notification(Node.NOTIFICATION_WM_CLOSE_REQUEST)
	var after_wm := [f_q.motor_weak[0], f_q.motor_strong[0]]
	var wm_ok := f_q.stop_calls >= 1 and p_q.active_voice_count() == 0 and not p_q.is_processing()
	p_q.play(_const_pattern(0.9, 0.8, 1.0))
	p_q.step(0.05)
	var stops_pre := f_q.stop_calls
	root.remove_child(p_q)
	var after_exit := [f_q.motor_weak[0], f_q.motor_strong[0]]
	var exit_ok := f_q.stop_calls == stops_pre + 1 and not p_q.is_motor_running(0)
	p_q.free()

	# Freed Node backend must not crash on stop_all / step / teardown.
	var node_dev := FakeNodeBackend.new()
	var p_freed := _make_player(node_dev)
	p_freed.play(_const_pattern(0.5, 0.5, 0.5))
	p_freed.step(0.05)
	var calls_before_free := node_dev.start_calls
	node_dev.free()
	p_freed.stop_all()
	p_freed.play(_const_pattern(0.5, 0.5, 0.5))
	p_freed.step(0.05)
	_free_player(p_freed)

	return {
		"before_pause": before_pause, "on_pause": on_pause, "stops_on_pause": stops_on_pause,
		"extra_events_while_paused": extra_paused, "after_unpause": after_unpause,
		"paused_after_reenter": paused_after_reenter, "after_reenter": after_reenter,
		"dev0_after_unplug": d0_unplug, "dev1_after_unplug": d1_unplug, "dev0_stays_off": d0_off,
		"after_wm_close": after_wm, "wm_close_stopped": wm_ok,
		"after_exit_tree": after_exit, "exit_tree_stopped": exit_ok,
		"freed_backend_calls_before": calls_before_free,
	}


func _check_fps_parity() -> Dictionary:
	var pat := HapticPattern.new()
	pat.duration = 0.5
	pat.add_layer(null, HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.5, 0.8), Vector2(1.0, 0.0)])), 0.0, 0.5)
	pat.add_layer(HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 1.0), Vector2(1.0, 0.0)])), null, 0.0, 0.25)
	pat.add_layer(HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.5, 0.6), Vector2(1.0, 0.0)])), null, 0.25, 0.25)
	return {"fps30": _record_at_fps(pat, 30.0, 0.6), "fps144": _record_at_fps(pat, 144.0, 0.6)}


func _record_at_fps(pat: HapticPattern, fps: float, total_s: float) -> Dictionary:
	var fake := FakeDevice.new()
	var p := _make_player(fake)
	p.play(pat)
	var dt := 1.0 / fps
	var weak_imp := 0.0
	var strong_imp := 0.0
	var weak_peak := 0.0
	var strong_peak := 0.0
	var active_frames := 0
	for i in int(ceil(total_s * fps)):
		fake.now_s = float(i) * dt
		p.step(dt)
		var w := fake.motor_weak[0]
		var s := fake.motor_strong[0]
		weak_imp += w * dt
		strong_imp += s * dt
		weak_peak = maxf(weak_peak, w)
		strong_peak = maxf(strong_peak, s)
		if w > 0.0 or s > 0.0:
			active_frames += 1
	var stopped := not p.is_processing() and not p.is_motor_running(0)
	_free_player(p)
	return {
		"fps": fps, "weak_impulse": snappedf(weak_imp, 0.0001), "strong_impulse": snappedf(strong_imp, 0.0001),
		"weak_peak": snappedf(weak_peak, 0.0001), "strong_peak": snappedf(strong_peak, 0.0001),
		"active_duration_s": snappedf(float(active_frames) * dt, 0.0001), "stopped_cleanly": stopped,
	}


func _check_slot_reuse() -> Dictionary:
	var fake := FakeDevice.new()
	var p := _make_player(fake)
	p.max_voices = 1
	var pat := _const_pattern(0.6, 0.4)
	pat.loop = true
	p.play(pat, 1.0, 0)
	p.step(0.01)
	var first_running := p.is_motor_running(0) and fake.motor_weak[0] > 0.0
	var replacement := p.play(pat, 1.0, 1)
	# No subsequent mixer step to clean up the previous pad.
	p.on_joy_connection_changed(1, false)
	var stopped := not p.is_motor_running(0) and fake.motor_weak[0] == 0.0 and fake.motor_strong[0] == 0.0
	var idle := p.active_voice_count() == 0 and not p.is_processing()

	# Keep a second voice alive on the original pad when only one slot is stolen.
	p.max_voices = 2
	p.play(pat, 1.0, 0)
	p.play(pat, 1.0, 0)
	p.step(0.01)
	p.play(pat, 1.0, 1)
	var survivor := p.is_motor_running(0) and fake.motor_weak[0] > 0.0
	p.stop_all()

	pat.left_trigger_mode = HapticPattern.TriggerMode.FEEDBACK
	p.adaptive_trigger_unsupported.connect(func(_dev: int, _side: int, _mode: int, _reason: String) -> void:
		p.stop_all(), CONNECT_ONE_SHOT)
	var cancelled := p.play(pat)
	var cancelled_idle := p.active_voice_count() == 0 and not p.is_processing()
	_free_player(p)
	return {"started": first_running, "replaced": replacement > 0, "stopped": stopped,
		"idle": idle, "survivor": survivor, "cancelled": cancelled, "cancelled_idle": cancelled_idle}


func _check_adaptive_triggers() -> Dictionary:
	var p := _make_player(FakeDevice.new())
	var signals_seen: Array[Dictionary] = []
	p.adaptive_trigger_unsupported.connect(func(dev: int, side: int, mode: int, reason: String) -> void:
		signals_seen.append({"device": dev, "side": side, "mode": mode, "reason": reason}))
	var direct := p.set_trigger_effect(0, HapticPattern.TriggerSide.RIGHT, HapticPattern.TriggerMode.WEAPON, {"start": 0.2})
	var pat := _const_pattern(0.5, 0.4, 0.2)
	pat.right_trigger_mode = HapticPattern.TriggerMode.FEEDBACK
	pat.right_trigger_params = {"position": 0.3, "strength": 0.7}
	var vid := p.play(pat)
	p.step(1.0 / 60.0)
	var m := p.get_motor_state(0)
	var status_after_play := p.last_trigger_status.duplicate(true)
	var sigs_before_reject := signals_seen.size()
	# Rejected play at max_voices must not emit adaptive_trigger_unsupported or overwrite last_trigger_status.
	p.stop_all()
	p.max_voices = 1
	p.play(_const_pattern(0.5, 0.5, 1.0, 5))
	p.last_trigger_status = {"code": "sentinel"}
	var rej_vid := p.play(pat, 1.0, 0, 0)
	var sigs_on_reject := signals_seen.size() - sigs_before_reject
	var status_after_reject := p.last_trigger_status.duplicate(true)
	var out := {
		"static_supported": HapticsPlayer.supports_adaptive_triggers(0), "capabilities": p.get_capabilities(0),
		"direct_result": direct, "voice_id": vid, "rumble_still_played": [m.x, m.y],
		"last_trigger_status": status_after_play, "signals_count": sigs_before_reject,
		"signals_seen": signals_seen, "rejected_voice_id": rej_vid, "signals_on_reject": sigs_on_reject,
		"status_after_reject": status_after_reject,
	}
	_free_player(p)
	return out


func _build_five_proof_patterns() -> Array[Dictionary]:
	var gunshot := HapticPattern.new()
	gunshot.duration = 0.28
	gunshot.add_layer(HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 1.0), Vector2(0.35, 0.65), Vector2(1.0, 0.0)])), null, 0.0, 0.07)
	gunshot.add_layer(null, HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.95), Vector2(0.25, 0.8), Vector2(0.7, 0.2), Vector2(1.0, 0.0)])), 0.0, 0.18)
	gunshot.add_layer(HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.3, 0.45), Vector2(1.0, 0.0)])), null, 0.16, 0.10)
	var footstep := HapticPattern.new()
	footstep.duration = 0.14
	footstep.weak_curve = HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.25, 0.24), Vector2(1.0, 0.0)]))
	footstep.strong_curve = HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.2, 0.36), Vector2(0.65, 0.16), Vector2(1.0, 0.0)]))
	var explosion := HapticPattern.new()
	explosion.duration = 0.60
	explosion.add_layer(null, HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 1.0), Vector2(0.15, 0.92), Vector2(0.5, 0.45), Vector2(1.0, 0.0)])), 0.0, 0.55)
	explosion.add_layer(HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.85), Vector2(0.2, 0.5), Vector2(0.55, 0.35), Vector2(0.8, 0.18), Vector2(1.0, 0.0)])), null, 0.02, 0.58)
	var heartbeat := HapticPattern.new()
	heartbeat.duration = 0.72
	var edge_w := HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.4, 0.22), Vector2(1.0, 0.0)]))
	heartbeat.add_layer(edge_w, HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.35, 0.72), Vector2(1.0, 0.0)])), 0.04, 0.14)
	heartbeat.add_layer(edge_w, HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.35, 0.52), Vector2(1.0, 0.0)])), 0.26, 0.13)
	var engine := HapticPattern.new()
	engine.duration = 0.20
	engine.loop = true
	engine.weak_curve = HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.18), Vector2(0.25, 0.42), Vector2(0.5, 0.20), Vector2(0.75, 0.48), Vector2(1.0, 0.18)]))
	engine.strong_curve = HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.26), Vector2(0.5, 0.34), Vector2(1.0, 0.26)]))
	return [
		{"name": "gunshot", "pattern": gunshot, "capture_s": 0.32, "aftershock": false},
		{"name": "footstep", "pattern": footstep, "capture_s": 0.18, "aftershock": false},
		{"name": "explosion_mixed", "pattern": explosion, "capture_s": 0.68, "aftershock": true},
		{"name": "heartbeat", "pattern": heartbeat, "capture_s": 0.72, "aftershock": false},
		{"name": "engine_idle", "pattern": engine, "capture_s": 0.60, "aftershock": false},
	]


func _check_proof_patterns() -> Dictionary:
	var dt := 1.0 / 120.0
	var specs := _build_five_proof_patterns()
	var run_a := _capture_proof_set(specs, dt)
	var run_b := _capture_proof_set(specs, dt)
	return {"dt_s": dt, "deterministic": JSON.stringify(run_a) == JSON.stringify(run_b), "patterns": run_a}


func _capture_proof_set(specs: Array[Dictionary], dt: float) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for spec: Dictionary in specs:
		var fake := FakeDevice.new()
		var p := _make_player(fake)
		p.listener_position = Vector3.ZERO
		var pat := spec["pattern"] as HapticPattern
		var capture_s := float(spec["capture_s"])
		p.play(pat)
		var fired := false
		var weak_arr: Array[float] = []
		var strong_arr: Array[float] = []
		for i in int(round(capture_s / dt)):
			fake.now_s = float(i) * dt
			if bool(spec["aftershock"]) and not fired and fake.now_s >= 0.24:
				p.play_at(pat, Vector3(5.0, 0.0, 0.0), 10.0, 2.0)
				fired = true
			p.step(dt)
			weak_arr.append(snappedf(fake.motor_weak[0], 0.0001))
			strong_arr.append(snappedf(fake.motor_strong[0], 0.0001))
		p.stop_all()
		_free_player(p)
		out.append({"name": String(spec["name"]), "duration_s": capture_s, "weak": weak_arr, "strong": strong_arr})
	return out


func _check_perf() -> Dictionary:
	var res_mem_before := OS.get_static_memory_usage()
	var fast_dev := SilentFastDevice.new()
	var p := _make_player(fast_dev)
	p.listener_position = Vector3.ZERO
	var patterns: Array[HapticPattern] = []
	for i in 8:
		var pat := HapticPattern.new()
		pat.duration = 0.25 + float(i) * 0.05
		pat.loop = true
		pat.priority = i % 3
		pat.weak_curve = HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.1), Vector2(0.35, 0.4 + float(i % 4) * 0.1), Vector2(1.0, 0.1)]))
		pat.strong_curve = HapticPattern.make_curve(PackedVector2Array([Vector2(0.0, 0.2), Vector2(0.5, 0.5), Vector2(1.0, 0.2)]))
		pat.bake()
		patterns.append(pat)
		if i < 6:
			p.play(pat, 0.6)
		else:
			p.play_at(pat, Vector3(float(i) * 1.5, 0.0, 0.0), 20.0, 2.0, 0.8)
	var resident_bytes := maxi(OS.get_static_memory_usage() - res_mem_before, 0)
	var dt := 1.0 / 60.0
	for _w in 200:
		p.step(dt)
	var obj_before := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var mem_before := OS.get_static_memory_usage()
	var frames := 4000
	var t0 := Time.get_ticks_usec()
	for _f in frames:
		p.step(dt)
	var elapsed_usec := Time.get_ticks_usec() - t0
	var mem_after := OS.get_static_memory_usage()
	var obj_after := int(Performance.get_monitor(Performance.OBJECT_COUNT))
	var active_during := p.active_voice_count()
	_free_player(p)
	return {
		"patterns": active_during, "frames": frames, "cpu_ms": snappedf((float(elapsed_usec) / 1000.0) / float(frames), 0.0001),
		"limit_ms": 0.05, "memory_bytes": mem_after - mem_before, "object_delta": obj_after - obj_before,
		"resident_bytes": resident_bytes, "motor_updates": fast_dev.updates,
	}
