extends Resource
## Interchangeable takes of one sound (steps on tile, a landing). Each play picks a different take from the
## last one and varies pitch and level a little, so repeats never sound mechanical.

@export var takes: Array[AudioStream] = []
@export_range(-40.0, 12.0) var volume_db := 0.0
@export_range(0.0, 0.3) var pitch_jitter := 0.06
@export_range(0.0, 6.0) var volume_jitter_db := 1.5

var _last := -1


## The index of the next take (never the same as the previous one when there are two or more), or -1.
func pick(rng: RandomNumberGenerator) -> int:
	if takes.is_empty():
		return -1
	if takes.size() == 1 or _last < 0:
		_last = rng.randi_range(0, takes.size() - 1)
		return _last
	var index := rng.randi_range(0, takes.size() - 2)
	_last = index + 1 if index >= _last else index
	return _last


## Plays the next take on `player` with this set's level and a little variation. Returns the take's index.
func play_on(player: Node, rng: RandomNumberGenerator, gain_db: float = 0.0) -> int:
	var index := pick(rng)
	if index < 0:
		return -1
	player.set(&"stream", takes[index])
	player.set(&"volume_db", volume_db + gain_db + rng.randf_range(-volume_jitter_db, volume_jitter_db))
	player.set(&"pitch_scale", 1.0 + rng.randf_range(-pitch_jitter, pitch_jitter))
	player.call(&"play")
	return index
