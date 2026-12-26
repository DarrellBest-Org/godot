extends Node3D
# A reflection probe with UPDATE_ONCE that already shows a picture takes the next one a face a frame, from one place, and the
# result is the same as a fresh probe's. Prints OK, or FAIL and what was wrong. Counting faces needs --gpu-profile.

const SETTLE := 24

var _probe := ReflectionProbe.new()
var _light := OmniLight3D.new()


func _ready() -> void:
	for side: Vector3 in [Vector3.LEFT, Vector3.RIGHT, Vector3.UP, Vector3.DOWN, Vector3.FORWARD, Vector3.BACK]:
		_box(Vector3.ONE * 10.0 - side.abs() * 9.0, side * 5.5, Color(0.5 + side.x * 0.4, 0.5 + side.y * 0.4, 0.5 + side.z * 0.4))
	var surroundings := WorldEnvironment.new() # Without one, Compatibility draws the mirror black.
	surroundings.environment = Environment.new()
	surroundings.environment.background_mode = Environment.BG_COLOR
	surroundings.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	add_child(surroundings)
	_light.omni_range = 20.0
	add_child(_light)
	var mirror := MeshInstance3D.new()
	mirror.mesh = SphereMesh.new()
	mirror.layers = 2
	var metal := StandardMaterial3D.new()
	metal.metallic = 1.0
	metal.roughness = 0.0
	mirror.material_override = metal
	add_child(mirror)
	var camera := Camera3D.new()
	camera.position = Vector3(0, 0, 1.6)
	add_child(camera)
	_probe.size = Vector3(10.5, 8.0, 8.0) # What lies outside its shorter sides is seen in every picture, or in none.
	_probe.cull_mask = 1
	add_child(_probe)

	await _frames(SETTLE)
	var bright := _picture()
	_light.light_energy = 0.25
	await _frames(SETTLE)
	_probe.update_mode = ReflectionProbe.UPDATE_ONCE # Asks for a new picture.
	var most := 0
	var faces := 0
	for i in range(SETTLE):
		if i == 3:
			_probe.position.x = 1.0 # In the middle of it: this picture stays whole, and the next one is taken from here.
		await RenderingServer.frame_post_draw
		var now := _faces_drawn()
		most = maxi(most, now)
		faces += now
	await _frames(SETTLE)
	_probe.position.x = 0.0
	await _frames(SETTLE)
	var again := _picture()
	remove_child(_probe)
	await _frames(2)
	add_child(_probe)
	await _frames(SETTLE)
	var fresh := _picture()

	var changed := _differs(bright, again)
	var wrong := _differs(again, fresh)
	var good := changed > 0.02 and wrong < 0.002
	# Compatibility has no RenderingDevice to ask what a frame drew.
	if RenderingServer.get_rendering_device():
		good = good and most == 1 and faces >= 6
	print("%s: at most %d faces in a frame, %d in all; the light changed the reflection by %.4f, a fresh probe differs by %.4f" % ["OK" if good else "FAIL", most, faces, changed, wrong])
	get_tree().quit(0 if good else 1)


func _faces_drawn() -> int:
	var device := RenderingServer.get_rendering_device()
	if not device:
		return 0
	var count := 0
	for i in range(device.get_captured_timestamps_count()):
		if device.get_captured_timestamp_name(i).begins_with("Render ReflectionProbe, Face"):
			count += 1
	return count


func _frames(count: int) -> void:
	for i in range(count):
		await RenderingServer.frame_post_draw


func _picture() -> Image:
	return get_viewport().get_texture().get_image()


func _differs(a: Image, b: Image) -> float:
	var sum := 0.0
	var count := 0
	for y in range(0, a.get_height(), 4):
		for x in range(0, a.get_width(), 4):
			sum += absf(a.get_pixel(x, y).get_luminance() - b.get_pixel(x, y).get_luminance())
			count += 1
	return sum / count


func _box(size: Vector3, at: Vector3, colour: Color) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size
	var paint := StandardMaterial3D.new()
	paint.albedo_color = colour
	mesh.material = paint
	var box := MeshInstance3D.new()
	box.mesh = mesh
	box.position = at
	add_child(box)
