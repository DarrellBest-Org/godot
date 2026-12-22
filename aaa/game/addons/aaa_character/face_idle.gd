class_name AaaFaceIdle
extends RefCounted
## What a living face does by itself: blinks, the small jumps of eyes that rest on something, slow play in the brow and
## the corners of the mouth. The same seed gives the same life.

const CLOSE := 0.09  # seconds a lid takes to fall, stay shut and rise
const SHUT := 0.03
const OPEN := 0.17
const JUMP := 0.04

## 0 open, 1 shut.
var blink := 0.0
## Degrees to the wearer's left and up, to add to where the eyes look.
var drift := Vector2.ZERO
## Expression name to strength, to add to the face's own.
var play := {}
var _random := RandomNumberGenerator.new()
var _noise := FastNoiseLite.new()
var _time := 0.0
var _blink_at := 0.0
var _jump_at := 0.0
var _from := Vector2.ZERO
var _to := Vector2.ZERO


func _init(start: int = 1) -> void:
	_random.seed = start
	_noise.seed = start
	_noise.frequency = 1.0
	_blink_at = _random.randf_range(0.8, 3.0)
	_jump_at = _random.randf_range(0.3, 1.2)


func advance(seconds: float) -> void:
	_time += seconds
	if _time > _blink_at + CLOSE + SHUT + OPEN:
		# Most blinks come seconds apart; now and then one follows at once.
		_blink_at = _time + (0.12 if _random.randf() < 0.12 else _random.randf_range(2.0, 6.0))
	var into := _time - _blink_at
	blink = smoothstep(0.0, CLOSE, into) * (1.0 - smoothstep(CLOSE + SHUT, CLOSE + SHUT + OPEN, into))
	if _time > _jump_at + JUMP:
		_from = _to
		_to = Vector2(_random.randfn(0.0, 1.6), _random.randfn(0.0, 0.9))
		_jump_at = _time + _random.randf_range(0.5, 2.4)
	drift = _from.lerp(_to, smoothstep(0.0, JUMP, _time - _jump_at))
	play = {
		"browInnerUp_L": _slow(0.0, 0.10), "browInnerUp_R": _slow(0.1, 0.10),
		"mouthSmile_L": _slow(20.0, 0.08), "mouthSmile_R": _slow(20.2, 0.08),
		"eyeSquint_L": _slow(40.0, 0.12), "eyeSquint_R": _slow(40.0, 0.12),
	}


func _slow(row: float, most: float) -> float:
	return most * clampf(0.5 + _noise.get_noise_2d(_time * 0.35, row), 0.0, 1.0)
