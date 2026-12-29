class_name AaaHapticPattern
extends Resource
## Reusable controller rumble pattern with independent weak (high-frequency) and strong (low-frequency) motor curves,
## time-offset layers, priority, and adaptive-trigger descriptors.
##
## Author either a single-layer pattern (`duration`, `weak_curve`, `strong_curve`) or add time-offset layers via
## `add_layer(...)` / `layers`. Overlapping layers combine by screen blend (`1 - prod(1 - s_i)`), so output stays
## in `[0, 1]`. When `layer_priority_ducking > 0.0`, lower-priority layers active at the same instant are attenuated
## by `1 - layer_priority_ducking` (`1.0` = override). `bake()` flattens layers into typed arrays and bakes every
## `Curve` once so `sample(time_s)` does zero heap allocation.

enum TriggerSide { LEFT = 0, RIGHT = 1 }
enum TriggerMode { OFF = 0, FEEDBACK = 1, WEAPON = 2, VIBRATION = 3 }

## Pattern length in seconds (extended automatically if any layer ends later).
@export_range(0.0, 60.0, 0.01, "suffix:s") var duration := 0.2:
	set(value):
		duration = maxf(value, 0.0)
		_compiled = false
@export var loop := false
## Playback priority for voice stealing and cross-voice ducking (higher wins).
@export var priority := 0
## Attenuation `[0, 1]` applied to lower-priority layers active at the same instant (`1.0` = override).
@export_range(0.0, 1.0, 0.01) var layer_priority_ducking := 0.0:
	set(value):
		layer_priority_ducking = clampf(value, 0.0, 1.0)
@export var weak_curve: Curve = null:
	set(value):
		weak_curve = value
		_compiled = false
@export var strong_curve: Curve = null:
	set(value):
		strong_curve = value
		_compiled = false
## Layer dicts: `{start_s, duration_s, weak_curve, strong_curve, weak_scale, strong_scale, priority}`.
@export var layers: Array[Dictionary] = []:
	set(value):
		layers = value
		_compiled = false
## Adaptive trigger intent (reported unsupported by `AaaHapticsPlayer` until the engine exposes trigger APIs).
@export var left_trigger_mode: TriggerMode = TriggerMode.OFF
@export var left_trigger_params: Dictionary = {}
@export var right_trigger_mode: TriggerMode = TriggerMode.OFF
@export var right_trigger_params: Dictionary = {}

var _compiled := false
var _layer_count := 0
var _total_duration := 0.0
var _has_mixed_priorities := false
var _layer_weak: Array[Curve] = []
var _layer_strong: Array[Curve] = []
var _layer_start := PackedFloat32Array()
var _layer_end := PackedFloat32Array()
var _layer_inv_dur := PackedFloat32Array()
var _layer_weak_scale := PackedFloat32Array()
var _layer_strong_scale := PackedFloat32Array()
var _layer_priority := PackedInt32Array()


## Builds a baked `Curve` over `[0, 1]` from `(time_norm, strength)` points (`linear = true` keeps ramps exact).
static func make_curve(points: PackedVector2Array, linear: bool = true, bake_resolution: int = 128) -> Curve:
	var curve := Curve.new()
	curve.min_domain = 0.0
	curve.max_domain = 1.0
	curve.min_value = 0.0
	curve.max_value = 1.0
	curve.bake_resolution = maxi(bake_resolution, 16)
	var mode: Curve.TangentMode = Curve.TANGENT_LINEAR if linear else Curve.TANGENT_FREE
	for pt: Vector2 in points:
		curve.add_point(Vector2(clampf(pt.x, 0.0, 1.0), clampf(pt.y, 0.0, 1.0)), 0.0, 0.0, mode, mode)
	curve.bake()
	return curve


## Builds a constant curve over `[0, 1]` at `level` (clamped to `[0, 1]`).
static func make_constant_curve(level: float) -> Curve:
	var c := clampf(level, 0.0, 1.0)
	return make_curve(PackedVector2Array([Vector2(0.0, c), Vector2(1.0, c)]), true, 16)


## Appends a time-offset layer (`duration_s <= 0` inherits `duration`) and marks compiled tables dirty.
func add_layer(
	p_weak: Curve, p_strong: Curve, start_s: float = 0.0, duration_s: float = -1.0,
	weak_scale: float = 1.0, strong_scale: float = 1.0, layer_priority: int = 0,
) -> void:
	layers.append({
		"start_s": maxf(start_s, 0.0), "duration_s": duration_s, "weak_curve": p_weak, "strong_curve": p_strong,
		"weak_scale": maxf(weak_scale, 0.0), "strong_scale": maxf(strong_scale, 0.0), "priority": layer_priority,
	})
	_compiled = false


func has_adaptive_triggers() -> bool:
	return left_trigger_mode != TriggerMode.OFF or right_trigger_mode != TriggerMode.OFF


func total_duration() -> float:
	if not _compiled:
		bake()
	return _total_duration


## Pre-bakes all curves and flattens layer data into typed arrays so `sample()` allocates nothing.
func bake() -> void:
	_layer_weak.clear()
	_layer_strong.clear()
	_layer_start.clear()
	_layer_end.clear()
	_layer_inv_dur.clear()
	_layer_weak_scale.clear()
	_layer_strong_scale.clear()
	_layer_priority.clear()
	var max_end := duration
	if (weak_curve != null or strong_curve != null) and duration > 0.0:
		_push_layer(weak_curve, strong_curve, 0.0, duration, 1.0, 1.0, priority)
	for entry: Dictionary in layers:
		var start_s := maxf(float(entry.get("start_s", 0.0)), 0.0)
		var raw_dur := float(entry.get("duration_s", -1.0))
		var dur_s := duration if raw_dur <= 0.0 else raw_dur
		var wc := entry.get("weak_curve", null) as Curve
		var sc := entry.get("strong_curve", null) as Curve
		if dur_s <= 0.0 or (wc == null and sc == null):
			continue
		_push_layer(wc, sc, start_s, dur_s, maxf(float(entry.get("weak_scale", 1.0)), 0.0),
				maxf(float(entry.get("strong_scale", 1.0)), 0.0), int(entry.get("priority", priority)))
		max_end = maxf(max_end, start_s + dur_s)
	_layer_count = _layer_weak.size()
	_total_duration = max_end if _layer_count > 0 else duration
	_has_mixed_priorities = false
	for i in range(1, _layer_count):
		if _layer_priority[i] != _layer_priority[0]:
			_has_mixed_priorities = true
			break
	_compiled = true


func _push_layer(wc: Curve, sc: Curve, start_s: float, dur_s: float, ws: float, ss: float, pr: int) -> void:
	if wc != null:
		wc.bake()
	if sc != null:
		sc.bake()
	_layer_weak.append(wc)
	_layer_strong.append(sc)
	_layer_start.append(start_s)
	_layer_end.append(start_s + dur_s)
	_layer_inv_dur.append(1.0 / dur_s)
	_layer_weak_scale.append(ws)
	_layer_strong_scale.append(ss)
	_layer_priority.append(pr)


## Evaluates `(weak, strong)` motor strengths in `[0, 1]` at `time_s` seconds (zero allocation once baked).
func sample(time_s: float) -> Vector2:
	if not _compiled:
		bake()
	if _layer_count == 0 or not is_finite(time_s) or time_s < 0.0:
		return Vector2.ZERO
	if _layer_count == 1:
		var start_0 := _layer_start[0]
		if time_s < start_0 or time_s > _layer_end[0]:
			return Vector2.ZERO
		var u := clampf((time_s - start_0) * _layer_inv_dur[0], 0.0, 1.0)
		var wc := _layer_weak[0]
		var sc := _layer_strong[0]
		return Vector2(
			clampf(wc.sample_baked(u) * _layer_weak_scale[0], 0.0, 1.0) if wc != null else 0.0,
			clampf(sc.sample_baked(u) * _layer_strong_scale[0], 0.0, 1.0) if sc != null else 0.0,
		)
	var use_duck := _has_mixed_priorities and layer_priority_ducking > 0.0
	var max_prio := -2147483648
	if use_duck:
		for i in _layer_count:
			if time_s >= _layer_start[i] and time_s <= _layer_end[i] and _layer_priority[i] > max_prio:
				max_prio = _layer_priority[i]
	var duck_mult := 1.0 - layer_priority_ducking
	var inv_w := 1.0
	var inv_s := 1.0
	for i in _layer_count:
		var s_t := _layer_start[i]
		if time_s < s_t or time_s > _layer_end[i]:
			continue
		var mult := duck_mult if (use_duck and _layer_priority[i] < max_prio) else 1.0
		if mult <= 0.0:
			continue
		var u := clampf((time_s - s_t) * _layer_inv_dur[i], 0.0, 1.0)
		var wc := _layer_weak[i]
		if wc != null:
			inv_w *= 1.0 - clampf(wc.sample_baked(u) * _layer_weak_scale[i] * mult, 0.0, 1.0)
		var sc := _layer_strong[i]
		if sc != null:
			inv_s *= 1.0 - clampf(sc.sample_baked(u) * _layer_strong_scale[i] * mult, 0.0, 1.0)
	return Vector2(clampf(1.0 - inv_w, 0.0, 1.0), clampf(1.0 - inv_s, 0.0, 1.0))
