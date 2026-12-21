extends SceneTree
## Checks one_shot_scatter.gd headless, on its own clock (no real time passes):
##
##     godot --headless --path game --script res://addons/aaa_audio/one_shot_check.gd -- <seconds> <seed>
##
## Runs a drip scatter (the pool's drip takes, a 3 x 1 x 2 m box, 1-3 s apart) for <seconds> in 50 ms steps and
## prints "BUILD ONESHOT {json}": each play's time, take and position, then the same again from a fresh scatter
## with the same seed (they must match).

const Scatter := preload("res://addons/aaa_audio/one_shot_scatter.gd")
const SoundSet := preload("res://addons/aaa_audio/sound_set.gd")


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	await process_frame  # the root is in the tree from the first frame: playback and harness lookups need it
	var args := OS.get_cmdline_user_args()
	var seconds := float(args[0]) if args.size() > 0 else 60.0
	var rng_seed := int(args[1]) if args.size() > 1 else 1
	var runs := [_run(seconds, rng_seed), _run(seconds, rng_seed)]
	print("BUILD ONESHOT " + JSON.stringify({"runs": runs, "box": [3.0, 1.0, 2.0], "centre": [1.0, 2.0, -3.0],
			"interval": [1.0, 3.0], "seconds": seconds}))
	quit(0)


func _run(seconds: float, rng_seed: int) -> Array:
	var sounds := SoundSet.new()
	for i in 6:
		sounds.takes.append(load("res://audio/oneshots/drip_%02d.wav" % (i + 1)))
	var scatter := Scatter.new()
	scatter.name = "Drips"
	scatter.sounds = sounds
	scatter.size = Vector3(3.0, 1.0, 2.0)
	scatter.position = Vector3(1.0, 2.0, -3.0)
	scatter.interval_min = 1.0
	scatter.interval_max = 3.0
	scatter.rng_seed = rng_seed
	root.add_child(scatter)
	scatter.set_process(false)  # only step() moves its clock here
	var plays := []
	var time := 0.0
	while time < seconds:
		time += 0.05
		var before: int = scatter.plays
		if scatter.step(0.05) > 0:
			var player := scatter.get_child(before % scatter.voices, true) as AudioStreamPlayer3D  # the voice it used
			plays.append({"time": snappedf(time, 0.01), "take": sounds.takes.find(player.stream),
					"position": [player.global_position.x, player.global_position.y, player.global_position.z],
					"pitch": player.pitch_scale, "volume_db": player.volume_db})
	scatter.free()
	return plays
