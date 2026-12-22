extends SceneTree
## Renders AaaRain and AaaLightning for tests/test_sky_rain.py and for looking at:
##
##     godot --path game --script res://addons/aaa_sky/rain_check.gd -- <spec.json> <out dir>
##
## The spec is {"shots": [...]}. A shot has "name", "size": [w, h], "fov", "eye": [x, y, z], "look": [elevation, bearing],
## and may have "weather": AaaWeather.Kind, "set": {AaaSky property: value, kept for the shots after it}, "rain" and
## "lightning": the same for those two, "lamp": energy, "exposure": float, "hdr": bool, "clip": [near, far] of the
## camera, "still": bool (no rain moves or shows) and
## - "steps": 60ths of a second before the picture, and "pictures": how many, one step apart;
## - "slide": [x, y, z] that the camera goes between pictures, while time stands still;
## - "strike": {"over": [x, z], "bolt": bool}, a flash that begins with the first picture;
## - "minutes": of lightning only, without a picture.
## Saved as <name>.png or <name>.f32 like sky_check.gd, with _0, _1... for several pictures. Prints "BUILD RAIN {json}"
## with, per shot, the draw calls, the rain falling, the glow at each picture and the flashes ("struck").
##
## The place: open ground, a black and a white wall 9 m north, a roof without walls (6 x 6 m, 3 m up) 8 m east, a street
## lamp 7 m south, houses behind it.

const STEP := 1.0 / 60.0

var _viewport := SubViewport.new()
var _camera := Camera3D.new()
var _world := WorldEnvironment.new()
var _sky := AaaSky.new()
var _rain: AaaRain
var _lightning: AaaLightning
var _lamp := OmniLight3D.new()
var _bulb: MeshInstance3D
var _struck := []
var _drawn := ""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var spec: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 2 else null
	if spec is not Dictionary or not spec.has("shots"):
		push_error("usage: rain_check.gd -- <spec.json> <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[1])
	_build()
	var report := {}
	for shot: Dictionary in spec.shots:
		report[shot.name] = await _take(shot, args[1])
	print("BUILD RAIN " + JSON.stringify(report))
	quit(0)


func _take(shot: Dictionary, folder: String) -> Dictionary:
	var hdr: bool = shot.get("hdr", false)
	_viewport.size = Vector2i(shot.size[0], shot.size[1])
	_viewport.use_hdr_2d = hdr
	_world.environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR if hdr else Environment.TONE_MAPPER_AGX
	_world.environment.tonemap_exposure = shot.get("exposure", 1.0)
	_camera.fov = shot.fov
	_camera.near = shot.clip[0] if shot.has("clip") else 0.05
	_camera.far = shot.clip[1] if shot.has("clip") else 4000.0
	var eye := Vector3(shot.eye[0], shot.eye[1], shot.eye[2])
	_camera.look_at_from_position(eye, eye + AaaSunClock.from_angles(shot.look[0], shot.look[1]))
	_lamp.light_energy = shot.get("lamp", 0.0)
	_lamp.visible = _lamp.light_energy > 0.0
	_bulb.visible = _lamp.visible
	for old: Node in [_rain, _lightning]:
		if old != null:
			old.free()
	_rain = AaaRain.new()
	_rain.sky = _sky
	_give(_rain, shot.get("rain", {}))
	_viewport.add_child(_rain)
	_rain.set_process(false)
	_lightning = AaaLightning.new()
	_lightning.sky = _sky
	_give(_lightning, shot.get("lightning", {}))
	_viewport.add_child(_lightning)
	_lightning.set_process(false)
	_struck = []
	_lightning.struck.connect(func(at: Vector3, distance: float, delay: float, bolt: bool) -> void:
		_struck.append({"at": [at.x, at.y, at.z], "distance": distance, "delay": delay, "bolt": bolt}))
	await process_frame
	# Clouds take long to draw here: only when they are not the last picture's.
	var key := str(shot.get("set"), shot.get("weather"))
	if key != _drawn:
		_sky.change_weather(AaaWeather.of(shot.get("weather", AaaWeather.Kind.RAIN)), 0.0)
		_give(_sky, shot.get("set", {}))
		_sky.refresh()
	_drawn = key
	for i in int(shot.get("steps", 6)):
		await _step(shot)
	if shot.has("strike"):
		_lightning.strike(Vector3(shot.strike.over[0], 0.0, shot.strike.over[1]), shot.strike.get("bolt", true))
	if shot.has("minutes"):
		return _count_flashes(shot.minutes)
	var glow := []
	var pictures := int(shot.get("pictures", 1))
	for picture in pictures:
		if picture > 0 and shot.has("slide"):
			_camera.position += Vector3(shot.slide[0], shot.slide[1], shot.slide[2])
		await _step(shot, 0.0 if shot.has("slide") else STEP)
		if shot.has("strike"):
			await _step(shot, 0.0)  # what the sky lights follows it by a picture
		glow.append(_lightning.glow)
		var image := _viewport.get_texture().get_image()
		var path := folder.path_join(shot.name + ("_%d" % picture if pictures > 1 else ""))
		image.convert(Image.FORMAT_RGBF if hdr else Image.FORMAT_RGB8)
		if hdr:
			FileAccess.open(path + ".f32", FileAccess.WRITE).store_buffer(image.get_data())
		else:
			image.save_png(path + ".png")
	return {"falling": _rain.falling, "glow": glow, "struck": _struck,
		"draws": _viewport.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_DRAW_CALLS_IN_FRAME)}


func _step(shot: Dictionary, delta := STEP) -> void:
	if not shot.get("still", false):
		_rain._process(delta)
	if delta > 0.0:
		_lightning._process(delta)
	await RenderingServer.frame_post_draw


## Lets lightning run and tells how often its light rose by a tenth or more, at most, within a second.
func _count_flashes(minutes: float) -> Dictionary:
	var rises := []
	var most := 0
	var low := 0.0
	var rising := false
	for i in int(minutes * 3600.0):
		_lightning._process(STEP)
		var glow := _lightning.glow
		if not rising and glow > low + 0.1:
			rising = true
			rises.append(i)
			most = maxi(most, rises.filter(func(at: int) -> bool: return at > i - 60).size())
		elif rising and glow < 0.1:
			rising = false
		low = glow if rising else minf(low, glow) if glow > 0.0 else 0.0
	return {"struck": _struck, "most_in_a_second": most}


func _give(node: Node, wanted: Dictionary) -> void:
	for property: String in wanted:
		var value: Variant = wanted[property]
		node.set(property, Vector2(value[0], value[1]) if value is Array else value)


func _build() -> void:
	_viewport.own_world_3d = true
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_world.environment = Environment.new()
	_viewport.add_child(_world)
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 100.0
	_viewport.add_child(sun)
	_viewport.add_child(_camera)
	_box(Vector3(8000.0, 1.0, 8000.0), Vector3(0.0, -0.5, 0.0), 0.06, 0.35)
	_box(Vector3(6.0, 6.0, 0.4), Vector3(-3.0, 3.0, -9.0), 0.015)
	_box(Vector3(6.0, 6.0, 0.4), Vector3(3.0, 3.0, -9.0), 0.75)
	_box(Vector3(6.0, 0.2, 6.0), Vector3(8.0, 3.1, 0.0), 0.2)
	for corner: Vector2 in [Vector2(5.2, -2.8), Vector2(10.8, -2.8), Vector2(5.2, 2.8), Vector2(10.8, 2.8)]:
		_box(Vector3(0.15, 3.0, 0.15), Vector3(corner.x, 1.5, corner.y), 0.2)
	for i in 9:
		var tall := 8.0 + 5.0 * absf(sin(i * 2.4))
		_box(Vector3(9.0, tall, 8.0), Vector3(i * 11.0 - 44.0, tall * 0.5, 32.0), 0.05)
	_box(Vector3(0.12, 4.6, 0.12), Vector3(0.0, 2.3, 7.4), 0.1)
	_box(Vector3(0.08, 0.08, 0.9), Vector3(0.0, 4.6, 7.0), 0.1)
	_lamp.position = Vector3(0.0, 4.3, 6.7)
	_lamp.omni_range = 25.0
	_lamp.light_color = Color(1.0, 0.75, 0.45)
	_lamp.shadow_enabled = true
	_viewport.add_child(_lamp)
	var ball := SphereMesh.new()
	ball.radius = 0.12
	ball.height = 0.24
	_bulb = MeshInstance3D.new()
	_bulb.mesh = ball
	_bulb.position = _lamp.position
	_bulb.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var hot := StandardMaterial3D.new()
	hot.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	hot.albedo_color = Color(8.0, 6.0, 3.6)
	_bulb.material_override = hot
	_viewport.add_child(_bulb)
	_sky.world = _world
	_sky.sun_light = sun
	_sky.cloud_resolution = 1024
	_sky.cloud_steps = 48
	_sky.clouds_move = false
	_viewport.add_child(_sky)
	root.add_child(_viewport)
	_sky.set_process(false)
	_camera.current = true


func _box(size: Vector3, at: Vector3, grey: float, rough := 0.9) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size
	var box := MeshInstance3D.new()
	box.mesh = mesh
	box.position = at
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(grey, grey, grey).linear_to_srgb()
	material.roughness = rough
	box.material_override = material
	_viewport.add_child(box)
