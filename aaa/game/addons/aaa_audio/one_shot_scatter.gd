@tool
extends Node3D
## One-shot scatter: the odd sound that makes a place feel alive and unattended, a drip here, a creak there. Each
## time a random interval (`interval_min` to `interval_max` seconds) runs out, a take of `sounds` (an AaaSoundSet:
## a different take each time, a little pitch and level variation) plays at a random point in the box `size`
## around this node. Same `rng_seed`, same sequence of times, takes and places.
##
## Each play is logged as a harness event "audio_oneshot" (`node`, `take`, `position`); `aaa_get_state` gives the
## count per scatter (`audio.oneshots.<name>`). `step(seconds)` runs the scatter's clock by hand (tests, previews);
## in the game the clock is the frame time.

@export var size := Vector3(4.0, 2.0, 4.0)
@export var sounds: Resource  # an AaaSoundSet (sound_set.gd)
@export_range(0.1, 120.0) var interval_min := 4.0
@export_range(0.1, 120.0) var interval_max := 12.0
@export var bus := &"SFX"
@export var unit_size := 3.0
@export var rng_seed := 1
@export var voices := 2  # a long take (a creak) can still ring when the next one starts

var plays := 0
var _rng := RandomNumberGenerator.new()
var _wait := 0.0
var _players: Array[AudioStreamPlayer3D] = []
var _next_player := 0


func _ready() -> void:
	add_to_group(&"aaa_state")
	_setup()
	set_process(not Engine.is_editor_hint())


## Seeds the clock and makes the voices, once (from _ready, or the first step() when stepped before it ran).
func _setup() -> void:
	if not _players.is_empty():
		return
	_rng.seed = rng_seed
	_wait = _next_wait()
	for i in maxi(voices, 1):
		var player := AudioStreamPlayer3D.new()
		player.name = "Voice%d" % i
		player.bus = bus
		player.unit_size = unit_size
		add_child(player, false, Node.INTERNAL_MODE_BACK)
		_players.append(player)


func _process(delta: float) -> void:
	step(delta)


## Runs the scatter's clock `seconds` forward, playing every one-shot that falls due. Returns how many played.
func step(seconds: float) -> int:
	_setup()
	var played := 0
	_wait -= seconds
	while _wait <= 0.0:
		_play()
		played += 1
		_wait += _next_wait()
	return played


func _next_wait() -> float:
	return _rng.randf_range(interval_min, maxf(interval_min, interval_max))


func _play() -> void:
	var player := _players[_next_player]
	_next_player = (_next_player + 1) % _players.size()
	player.position = Vector3(_rng.randf_range(-0.5, 0.5) * size.x, _rng.randf_range(-0.5, 0.5) * size.y,
			_rng.randf_range(-0.5, 0.5) * size.z)
	var take := -1
	if sounds != null:
		take = sounds.call(&"play_on", player, _rng)
	plays += 1
	var harness := get_node_or_null(^"/root/Harness")
	if harness != null and is_inside_tree():
		var at := player.global_position
		harness.call(&"record_event", "audio_oneshot", {"node": String(name), "take": take,
				"position": [snappedf(at.x, 0.01), snappedf(at.y, 0.01), snappedf(at.z, 0.01)]})


func aaa_get_state() -> Dictionary:
	return {"audio.oneshots.%s" % name: plays}
