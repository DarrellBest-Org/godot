extends Node3D

# A large world is moved back near zero now and then, to keep its coordinates precise. Everything in it moves by the
# same offset in one frame. Afterwards the same must be in view, and the engine must find the same things around a place:
# those that moved along where they are now, and those that didn't where they were.

const COUNT := 30000
const SIDE := 200
const ROUNDS := 12
const ALLOWED_PIXELS := 60 # Edges that rounding puts on the other side of a pixel.
const OFFSET := Vector3(-1986.5, 0, 423.25)

var _world := Node3D.new()
var _stays: Array[MeshInstance3D] = []


func _ready() -> void:
	var camera := Camera3D.new()
	camera.position = Vector3(0, 6, 0)
	camera.far = 300
	_world.add_child(camera)
	add_child(_world)
	var mesh := BoxMesh.new()
	for i: int in COUNT:
		var box := MeshInstance3D.new()
		box.mesh = mesh
		box.position = Vector3(i % SIDE - SIDE / 2.0, 0, i / SIDE - COUNT / SIDE / 2.0) * 4.0
		_world.add_child(box)
	for i: int in 200:
		var light := OmniLight3D.new()
		light.position = Vector3(i % 20 - 10, 0.5, i / 20 - 5) * 40.0
		_world.add_child(light)
	# These don't move along: some stand where the camera comes by once the world has moved, in every second round.
	for i: int in 300:
		var box := MeshInstance3D.new()
		box.mesh = mesh
		box.position = OFFSET + Vector3(i % 20 - 10, 8, -10 - i / 20) * 3.0
		add_child(box)
		_stays.append(box)
	for i: int in 30:
		await get_tree().process_frame
	var usual: Array[float] = []
	var shifted: Array[float] = []
	var wrong := 0
	for round: int in ROUNDS:
		usual.append(await _frame_ms())
		_world.position = Vector3.ZERO if round % 2 else OFFSET
		shifted.append(await _frame_ms(false))
		var seen := await _seen()
		var found := _found()
		var picture := get_viewport().get_texture().get_image()
		# The same view, with everything taken out of the engine's trees and put back.
		_show(false)
		await get_tree().process_frame
		_show(true)
		var anew := await _seen()
		var other := _different(picture, get_viewport().get_texture().get_image())
		var found_anew := _found()
		if seen != anew or seen == 0 or found != found_anew or found.has(0) or other > ALLOWED_PIXELS:
			wrong += 1
			print("Round %d: %d in view, %d when made anew; %s found, %s when made anew; %d pixels differ" % [round, seen, anew, found, found_anew, other])
	usual.sort()
	shifted.sort()
	print("%s: %d of %d rounds with the wrong things in view or found; a frame takes %.1f ms, one that moves the world %.1f ms" % ["OK" if wrong == 0 else "FAIL", wrong, ROUNDS, usual[ROUNDS / 2], shifted[ROUNDS / 2]])
	get_tree().quit(0 if wrong == 0 else 1)


func _show(shown: bool) -> void:
	_world.visible = shown
	for box: MeshInstance3D in _stays:
		box.visible = shown


func _found() -> Array[int]:
	var scenario := get_world_3d().scenario
	var with_world := AABB(_world.position - Vector3(60, 5, 60), Vector3(120, 10, 120))
	var staying := AABB(OFFSET + Vector3(-31, 20, -100), Vector3(62, 10, 80))
	return [RenderingServer.instances_cull_aabb(with_world, scenario).size(), RenderingServer.instances_cull_aabb(staying, scenario).size()]


func _different(a: Image, b: Image) -> int:
	a.convert(Image.FORMAT_RGB8)
	b.convert(Image.FORMAT_RGB8)
	var x := a.get_data()
	var y := b.get_data()
	var count := 0
	for i: int in range(0, x.size(), 3):
		if absi(x[i] - y[i]) + absi(x[i + 1] - y[i + 1]) + absi(x[i + 2] - y[i + 2]) > 24:
			count += 1
	return count


func _seen() -> int:
	for i: int in 3:
		await get_tree().process_frame
	return RenderingServer.viewport_get_render_info(get_viewport().get_viewport_rid(), RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE, RenderingServer.VIEWPORT_RENDER_INFO_OBJECTS_IN_FRAME)


func _frame_ms(from_next := true) -> float:
	if from_next:
		await get_tree().process_frame
	var from := Time.get_ticks_usec()
	await get_tree().process_frame
	return (Time.get_ticks_usec() - from) / 1000.0
