extends Node
## Changes the volume of many sounds in every frame, while other threads make the sound thread wait for a processor.
## The engine must not throw away the old volumes while the sound thread still reads them.

const SOUNDS = 200
const BUSY_THREADS = 12
const SECONDS = 25.0

var _players: Array[AudioStreamPlayer] = []
var _threads: Array[Thread] = []
var _stop := false
var _seconds := 0.0


func _ready() -> void:
	var stream := AudioStreamWAV.new()
	stream.format = AudioStreamWAV.FORMAT_16_BITS
	var silence := PackedByteArray()
	silence.resize(stream.mix_rate * 2)
	stream.data = silence
	stream.loop_mode = AudioStreamWAV.LOOP_FORWARD
	stream.loop_end = stream.mix_rate

	for i in SOUNDS:
		var player := AudioStreamPlayer.new()
		player.stream = stream
		add_child(player)
		player.play()
		_players.append(player)

	for i in BUSY_THREADS:
		var thread := Thread.new()
		thread.start(_keep_busy)
		_threads.append(thread)


func _process(delta: float) -> void:
	for player in _players:
		player.volume_linear = randf()

	_seconds += delta
	if _seconds > SECONDS:
		_stop = true
		for thread in _threads:
			thread.wait_to_finish()
		print("BUSY_VOLUMES OK: %d frames" % Engine.get_process_frames())
		get_tree().quit()


func _keep_busy() -> void:
	while not _stop:
		pass
