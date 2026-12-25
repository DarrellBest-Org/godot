extends Node3D

# When a material gets another texture, everything it is on must draw with it at once, shadows cut by the texture too. This swaps the texture of
# one material on 6,000 things every frame and prints how long the processor takes, then compares the picture with one of things that had
# that texture from the start. It does so under a sun, a lamp and a spot light: lamps keep their shadows until something in them changes, so
# nothing else may move here.

const THINGS := 6000
const FRAMES := 120

var _frame := 0
var _material := StandardMaterial3D.new()
var _textures: Array[Texture2D] = []
var _things: Array[MeshInstance3D] = []
var _times: Array[float] = []
var _pictures: Array[Image] = []
var _lights: Array[Light3D] = []
var _light := 0
var _failed := false


func _ready() -> void:
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 9, 14), Vector3(0, 0, 2))
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.9, 0.5, 0)
	var lamp := OmniLight3D.new()
	lamp.position = Vector3(0, 4, 3)
	lamp.omni_range = 14
	lamp.light_energy = 4
	var spot := SpotLight3D.new()
	spot.position = Vector3(0, 7, 8)
	spot.rotation = Vector3(-1.1, 0, 0)
	spot.spot_range = 18
	spot.spot_angle = 50
	spot.light_energy = 6
	_lights = [sun, lamp, spot]
	for light in _lights:
		light.shadow_enabled = true
		light.visible = light == sun
		add_child(light)
	var ground := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(80, 80)
	ground.mesh = plane
	add_child(ground)

	# Stripes with gaps, one lying and one standing.
	for turned in 2:
		var image := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
		for x in 64:
			for y in 64:
				var on := ((y if turned else x) / 16) % 2 == 0
				image.set_pixel(x, y, Color(0.9, 0.3, 0.2) if on and turned else Color(0.2, 0.4, 0.9) if on else Color.TRANSPARENT)
		_textures.append(ImageTexture.create_from_image(image))
	_material.albedo_texture = _textures[0]
	_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	_material.cull_mode = BaseMaterial3D.CULL_DISABLED
	_fill(_material)


func _fill(material: Material) -> void:
	for thing in _things:
		thing.free()
	_things.clear()
	var quad := QuadMesh.new()
	for i in THINGS:
		var thing := MeshInstance3D.new()
		thing.mesh = quad
		thing.material_override = material
		# The first few stand in view, the rest behind the camera.
		thing.position = Vector3(i % 8 * 1.5 - 5, 1, i / 8 * 2 - 4) if i < 32 else Vector3(i % 100 - 50, 1, 30 + i / 100)
		add_child(thing)
		_things.append(thing)


func _take() -> void:
	_pictures.append(get_viewport().get_texture().get_image())


func _difference(a: Image, b: Image) -> float:
	var sum := 0.0
	for x in a.get_width():
		for y in a.get_height():
			var p := a.get_pixel(x, y)
			var q := b.get_pixel(x, y)
			sum += absf(p.r - q.r) + absf(p.g - q.g) + absf(p.b - q.b)
	return sum / (3 * a.get_width() * a.get_height())


func _process(_delta: float) -> void:
	_frame += 1
	if _frame == 20:
		_take()   # the first texture
	elif _frame > 20 and _frame <= 20 + FRAMES:
		_material.albedo_texture = _textures[_frame % 2]
		if _frame > 30:
			_times.append(RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()) + RenderingServer.get_frame_setup_time_cpu())
	elif _frame == 21 + FRAMES:
		_material.albedo_texture = _textures[0]   # left alone for a while, so that no shadow is new any more
	elif _frame == 35 + FRAMES:
		_material.albedo_texture = _textures[1]
	elif _frame == 40 + FRAMES:
		_take()   # the second texture, on things that had the first
		_material = _material.duplicate()
		_fill(_material)
	elif _frame == 55 + FRAMES:
		_take()   # the second from the start
		_compare()


func _compare() -> void:
	_times.sort()
	var changed := _difference(_pictures[0], _pictures[1])
	var wrong := _difference(_pictures[1], _pictures[2])
	var ok := changed > 0.002 and wrong < 0.0001
	_failed = _failed or not ok
	print("%s %s: another texture changes the picture by %.5f; things that had it from the start differ by %.5f. Processor, a frame that changes the texture of %d things: %.2f ms (median)" \
			% ["OK" if ok else "FAIL", _lights[_light].get_class(), changed, wrong, THINGS, _times[_times.size() / 2]])
	_pictures.clear()
	_times.clear()
	_lights[_light].visible = false
	_light += 1
	if _light == _lights.size():
		get_tree().quit(1 if _failed else 0)
		return
	_lights[_light].visible = true
	_material.albedo_texture = _textures[0]
	_frame = 0
