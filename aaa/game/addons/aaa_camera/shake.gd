class_name AaaCameraShake
extends RefCounted
## Seeded trauma-based procedural camera shake with continuous time-indexed noise.
##
## Trauma is accumulated in [0, 1] and decays linearly at `decay_rate` (1/s). Shake amplitude scales as
## `pow(trauma, trauma_power) * intensity_scale`. Setting `intensity_scale = 0.0` disables shake completely with
## exact zero output and zero noise evaluation (accessibility toggle). Same seed and timestamps produce identical
## offsets across frame rates (30 fps and 144 fps sample the same continuous curve).

## Integer seed controlling the 6 deterministic noise channels.
var seed_value: int = 1
## Global shake multiplier (0.0 disables shake completely with exact zero output).
var intensity_scale: float = 1.0:
	set(value):
		if not is_finite(value):
			return
		intensity_scale = maxf(value, 0.0)
		if intensity_scale <= 0.0:
			position_offset = Vector3.ZERO
			rotation_offset = Vector3.ZERO
## Exponent mapping trauma in [0, 1] to shake intensity (2.0 = quadratic).
var trauma_power: float = 2.0
## Linear trauma decay rate in units per second.
var decay_rate: float = 1.5
## Noise sample frequency in Hz.
var frequency: float = 22.0
## Peak local-space translation offset in metres at trauma = 1, intensity_scale = 1.
var max_translation: Vector3 = Vector3(0.12, 0.12, 0.06)
## Peak local-space rotation offset (pitch, yaw, roll) in degrees at trauma = 1, intensity_scale = 1.
var max_rotation_degrees: Vector3 = Vector3(2.5, 2.5, 4.0)

## Current frame local-space translation offset in metres.
var position_offset: Vector3 = Vector3.ZERO
## Current frame local-space Euler rotation offset (pitch, yaw, roll) in radians.
var rotation_offset: Vector3 = Vector3.ZERO

var _trauma: float = 0.0
var _time: float = 0.0


func _init(p_seed: int = 1) -> void:
	seed_value = p_seed


## Sets global intensity scale (clamped >= 0.0; non-finite values ignored; 0.0 clears offsets immediately).
func set_intensity_scale(scale: float) -> void:
	intensity_scale = scale


## Adds trauma in [0, 1]; non-finite or non-positive values are ignored.
func add_trauma(amount: float) -> void:
	if not is_finite(amount) or amount <= 0.0:
		return
	_trauma = clampf(_trauma + amount, 0.0, 1.0)


## Adds distance-attenuated trauma with quadratic falloff over `max_range_m` metres.
func add_trauma_at_distance(amount: float, distance_m: float, max_range_m: float) -> void:
	if not (is_finite(amount) and is_finite(distance_m) and is_finite(max_range_m)):
		return
	if amount <= 0.0 or max_range_m <= 0.0 or distance_m < 0.0 or distance_m >= max_range_m:
		return
	var falloff := 1.0 - (distance_m / max_range_m)
	add_trauma(amount * falloff * falloff)


## Returns current trauma level in [0, 1].
func get_trauma() -> float:
	return _trauma


## True while trauma is non-zero and shake is not muted by `intensity_scale == 0.0`.
func is_active() -> bool:
	return _trauma > 0.0 and intensity_scale > 0.0


## Clears trauma, clock, and current offsets.
func reset() -> void:
	_trauma = 0.0
	_time = 0.0
	position_offset = Vector3.ZERO
	rotation_offset = Vector3.ZERO


## Advances trauma decay and updates `position_offset` and `rotation_offset` for `dt` seconds.
func step(dt: float) -> void:
	if not is_finite(dt) or dt <= 0.0:
		return
	if _trauma <= 0.0:
		position_offset = Vector3.ZERO
		rotation_offset = Vector3.ZERO
		return
	_time += dt
	var rate := decay_rate if (is_finite(decay_rate) and decay_rate >= 0.0) else 0.0
	_trauma = maxf(0.0, _trauma - rate * dt)
	if _trauma <= 0.0 or intensity_scale <= 0.0:
		position_offset = Vector3.ZERO
		rotation_offset = Vector3.ZERO
		return
	var power := clampf(trauma_power, 0.5, 4.0) if is_finite(trauma_power) else 2.0
	var mag := pow(_trauma, power) * intensity_scale
	var freq := maxf(frequency, 0.01) if is_finite(frequency) else 22.0
	var t := _time * freq
	var tx := max_translation.x if is_finite(max_translation.x) else 0.0
	var ty := max_translation.y if is_finite(max_translation.y) else 0.0
	var tz := max_translation.z if is_finite(max_translation.z) else 0.0
	var rx := deg_to_rad(max_rotation_degrees.x) if is_finite(max_rotation_degrees.x) else 0.0
	var ry := deg_to_rad(max_rotation_degrees.y) if is_finite(max_rotation_degrees.y) else 0.0
	var rz := deg_to_rad(max_rotation_degrees.z) if is_finite(max_rotation_degrees.z) else 0.0
	position_offset = Vector3(_noise1d(t, 0) * tx, _noise1d(t, 1) * ty, _noise1d(t, 2) * tz) * mag
	rotation_offset = Vector3(_noise1d(t, 3) * rx, _noise1d(t, 4) * ry, _noise1d(t, 5) * rz) * mag


func _noise1d(t: float, channel: int) -> float:
	var i0: int = int(floor(t))
	var frac: float = t - float(i0)
	var u: float = frac * frac * frac * (frac * (frac * 6.0 - 15.0) + 10.0)
	return lerpf(_hash_signed(i0, channel), _hash_signed(i0 + 1, channel), u)


func _hash_signed(idx: int, channel: int) -> float:
	var a: int = idx & 0x3FFFFFFF
	var b: int = channel & 0x3FFFFFFF
	var s: int = seed_value & 0x3FFFFFFF
	var h: int = ((a * 374761393) ^ (b * 668265263) ^ (s * 265443576)) & 0x7FFFFFFF
	h = ((h ^ (h >> 13)) * 1073741789) & 0x7FFFFFFF
	h = (h ^ (h >> 16)) & 0x7FFFFFFF
	return (float(h) / 1073741823.5) - 1.0
