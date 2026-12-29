extends SceneTree
## Renders AaaSky for tests/test_sky.py and for looking at:
##
##     godot --path game --script res://addons/aaa_sky/sky_check.gd -- <spec.json> <out dir>
##
## The spec is {"shots": [{"name", "size": [w, h], "fov", "look": [elevation, bearing], "eye": metres up, "set": {AaaSky property:
## value}, "ground": bool, "places": [[x, z]], "exposure": float, "hdr": bool, "weather": AaaWeather.Kind,
## "pane": [distance, alpha, own haze] a grey pane across the view, "twinkle": seconds the stars flicker on (left out:
## they do not)}]}. Each shot is saved as <name>.png (AgX) or, with "hdr",
## instead <name>.f32 (linear RGB floats, row by row). Prints "BUILD SKY {json}" with, per shot, the sun above the clouds
## ("sun"), the light node's energy under them, the shares the clouds leave (also at each of "places" on the ground),
## whether they cast shadows, the moon and how many times brighter than real it all is drawn.
## "film" in a shot saves pictures of something that changes: another weather (`_film`) or the hours of a day (`_film_day`).

const HILLS := [[0.6, 60.0], [2.0, 160.0], [6.0, 420.0], [14.0, 900.0], [28.0, 1700.0]]  # distance km, height m

var _viewport: SubViewport
var _camera: Camera3D
var _world: WorldEnvironment
var _ground: Node3D
var _pane := MeshInstance3D.new()


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: sky_check.gd -- <spec.json> <out dir>")
		quit(1)
		return
	var spec: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	if spec is not Dictionary or not spec.has("shots"):
		push_error("sky_check: no shots in %s" % args[0])
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[1])
	_build()
	var defaults := {}
	var node := _sky()
	for property in node.get_property_list():
		if property.usage & PROPERTY_USAGE_SCRIPT_VARIABLE and property.usage & PROPERTY_USAGE_EDITOR:
			defaults[property.name] = node.get(property.name)
	var report := {"shots": {}}
	for shot: Dictionary in spec.shots:
		for property: String in defaults:
			node.set(property, defaults[property])
		var wanted: Dictionary = shot.get("set", {})
		for property: String in wanted:
			var value: Variant = wanted[property]
			node.set(property, Vector2(value[0], value[1]) if value is Array else value)
		_ground.visible = shot.get("ground", false)
		_viewport.size = Vector2i(shot.size[0], shot.size[1])
		_viewport.use_hdr_2d = shot.get("hdr", false)
		var environment := _world.environment
		environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR if shot.get("hdr", false) else Environment.TONE_MAPPER_AGX
		environment.tonemap_exposure = shot.get("exposure", 1.0)
		_camera.fov = shot.fov
		var look := AaaSunClock.from_angles(shot.look[0], shot.look[1])
		var eye := Vector3(0.0, shot.get("eye", 2.0), 0.0)
		_camera.look_at_from_position(eye, eye + look,
			Vector3.UP if absf(look.y) < 0.99 else Vector3.FORWARD)
		_pane.visible = shot.has("pane")
		if _pane.visible:
			_set_pane(node, shot.pane)
		await process_frame
		if shot.has("weather"):
			node.change_weather(AaaWeather.of(shot.weather), 0.0)
		node._wind_shift = Vector2.ZERO
		node.refresh()
		# "run": clouds drift that many frames of a 30th of a second; "redraw" then draws them afresh.
		node.clouds_move = true
		for i in int(shot.get("run", 0)):
			node._process(1.0 / 30.0)
		if not shot.has("twinkle"):
			node.twinkling = 0.0
		node._twinkle(shot.get("twinkle", 0.0))
		var bursts := []
		if shot.has("film") and shot.film.has("day"):
			bursts = await _film_day(node, shot, args[1])
		elif shot.has("film"):
			await _film(node, shot, args[1])
		node.clouds_move = false
		if shot.get("redraw", false):
			node.refresh()
		for i in int(shot.get("frames", 3)):
			await RenderingServer.frame_post_draw
		if shot.get("noise", false):
			RenderingServer.call_on_render_thread(_save_noise.bind(node._tables, args[1]))
			await RenderingServer.frame_post_draw
		var image := _viewport.get_texture().get_image()
		if shot.get("hdr", false):
			image.convert(Image.FORMAT_RGBF)
			FileAccess.open(args[1].path_join(shot.name + ".f32"), FileAccess.WRITE).store_buffer(image.get_data())
		else:
			image.convert(Image.FORMAT_RGB8)
			image.save_png(args[1].path_join(shot.name + ".png"))
		var light := node.sun_colour.srgb_to_linear() * node.sun_energy
		report.shots[shot.name] = {"sun": [light.r, light.g, light.b],
			"light": node.sun_light.light_energy, "shade": node.sun_share(Vector3.ZERO, 150.0), "open": _open_share(node),
			"casts": AaaSky.can_cast_shadows(), "places": shot.get("places", []).map(
				func(at: Array) -> float: return node.sun_share(Vector3(at[0], 0.0, at[1]), 0.0)),
			"direction": [node.sun_direction.x, node.sun_direction.y, node.sun_direction.z],
			"moon": [node.moon.direction.x, node.moon.direction.y, node.moon.direction.z],
			"eclipsed": node.moon_eclipsed, "moon_lit": node.moon_lit, "moonlight": node.moon_energy, "brighter": node.brighter(),
			"bursts": bursts,
			"weather": AaaWeather.PROPERTIES.map(func(property: StringName) -> Variant: return node.weather().get(property))}
	print("BUILD SKY " + JSON.stringify(report))
	quit(0)


## "film": {"to": kind, "seconds", "pictures", "steps"}: eases into that weather, `steps` 30ths of a second to a picture.
func _film(node: AaaSky, shot: Dictionary, folder: String) -> void:
	var film: Dictionary = shot.film
	node.change_weather(AaaWeather.of(film.to), film.seconds)
	for picture in int(film.pictures):
		for i in int(film.steps):
			node._process(1.0 / 30.0)
		await _save_picture(folder.path_join("%s_%04d.png" % [shot.name, picture]))


## "film": {"day": seconds a whole day takes, "pictures"}: that many consecutive frames, 30 a second, round each moment
## at which something in the sky begins or ends, a quarter of them before it. The rest of a day is slow and even.
## Returns [{"name", "hour", "pictures": [path]}]. The shot sets the date and `sun_from` CLOCK.
func _film_day(node: AaaSky, shot: Dictionary, folder: String) -> Array:
	var step := 24.0 / float(shot.film.day) / 30.0
	var pictures := int(shot.film.pictures)
	var bursts := []
	for event: Array in _events(node):
		node.hour = event[1] - step * (pictures / 4)
		node.refresh()
		for i in 3:
			await RenderingServer.frame_post_draw
		var paths := []
		for picture in pictures:
			node.hour += step
			node._process(1.0 / 30.0)
			paths.append(folder.path_join("%s_%s_%04d.png" % [shot.name, event[0], picture]))
			await _save_picture(paths[-1])
		bursts.append({"name": event[0], "hour": event[1], "pictures": paths})
	return bursts


## The moments of the node's date, [name, hour] in order.
func _events(node: AaaSky) -> Array:
	var states := {
		"sunrise": func() -> bool: return node.sun_direction.y > 0.0,
		"moonrise": func() -> bool: return node.moon.direction.y > 0.0,
		"lamp": func() -> bool: return node._by_moon(),
		"noon": func() -> bool: return node.sun_direction.x < 0.0 and node.sun_direction.y > 0.0,
	}
	var ends := {"sunrise": "sunset", "moonrise": "moonset", "lamp": "sun_takes_over", "noon": ""}
	var begins := {"sunrise": "sunrise", "moonrise": "moonrise", "lamp": "moon_takes_over", "noon": "noon"}
	var found := []
	for state: String in states:
		var is_on := func(hour: float) -> bool:
			node.hour = hour
			node._find_sun()
			node._find_moon()
			return states[state].call()
		var was: bool = is_on.call(0.0)
		for quarter in 96:
			var low := quarter * 0.25
			var high := low + 0.25
			if is_on.call(high) == was:
				continue
			for i in 16:
				var middle := (low + high) * 0.5
				if is_on.call(middle) == was:
					low = middle
				else:
					high = middle
			was = not was
			var event: String = begins[state] if was else ends[state]
			if not event.is_empty():
				found.append([event, high])
	# The moon takes over as it rises, when that is after dusk: one moment, not two.
	for event: Array in found.duplicate():
		if event[0] in ["moonrise", "moonset"] and found.any(
				func(other: Array) -> bool: return other != event and absf(other[1] - event[1]) < 0.001):
			found.erase(event)
	found.sort_custom(func(a: Array, b: Array) -> bool: return a[1] < b[1])
	return found


func _save_picture(path: String) -> void:
	await RenderingServer.frame_post_draw
	var image := _viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGB8)
	image.save_png(path)


## Used by the tiling test. Read the actual compute results before filtering can hide a seam.
func _save_noise(tables: AaaSkyTables, folder: String) -> void:
	for i in range(3):
		var data := tables._rd.texture_get_data(tables._noise_rids[i], 0)
		FileAccess.open(folder.path_join("noise%d.rgba16f" % i), FileAccess.WRITE).store_buffer(data)


## Share of the shadow map that gets most of the sun: with the sun overhead, one minus the clouds' cover.
func _open_share(node: AaaSky) -> float:
	if not node._shading():
		return 1.0  # a clear sky skips the shadow pass and leaves the previous map in place
	var open := 0
	var total := 0
	for i in range(0, node._shade.size(), 7):
		open += int(node._shade[i] > 0.5)
		total += 1
	return open / float(maxi(total, 1))


func _sky() -> AaaSky:
	return _viewport.get_node("Sky")


func _build() -> void:
	_viewport = SubViewport.new()
	_viewport.own_world_3d = true
	_viewport.msaa_3d = Viewport.MSAA_DISABLED
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_world = WorldEnvironment.new()
	_world.environment = Environment.new()
	_viewport.add_child(_world)
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 300.0
	_viewport.add_child(sun)
	_camera = Camera3D.new()
	_camera.far = 60000.0
	_viewport.add_child(_camera)
	_ground = _make_ground()
	_viewport.add_child(_ground)
	var node := AaaSky.new()
	node.name = "Sky"
	node.world = _world
	node.sun_light = sun
	node.clouds_move = false
	_viewport.add_child(node)
	root.add_child(_viewport)
	node.set_process(false)  # the shots step it
	_camera.current = true
	_pane.mesh = QuadMesh.new()
	_pane.mesh.size = Vector2.ONE
	_viewport.add_child(_pane)


## A pane of even grey light that fills the left half of the view: solid with alpha 1, else transparent, with the haze of
## its own distance or that of what is behind it.
func _set_pane(node: AaaSky, pane: Array) -> void:
	var shader := Shader.new()
	var code := "shader_type spatial;\nrender_mode unshaded, cull_disabled;\n"
	if pane[2]:
		code += "#include \"res://addons/aaa_sky/haze_material.gdshaderinc\"\n"
	code += "void fragment() {\n\tALBEDO = vec3(0.1);\n"
	if pane[1] < 1.0:
		code += "\tALPHA = %f;\n" % pane[1]
	if pane[2]:
		code += "\tFOG = aaa_haze(VERTEX, SCREEN_UV, INV_PROJECTION_MATRIX);\n"
	shader.code = code + "}\n"
	var material := ShaderMaterial.new()
	material.shader = shader
	if pane[2]:
		node.haze.feed(material)
	_pane.material_override = material
	var away: float = pane[0]
	_pane.global_transform = _camera.global_transform * Transform3D(Basis.from_scale(Vector3(away, away * 4.0, 1.0)),
		Vector3(-away * 0.5, 0.0, -away))


## Flat land, a few white and grey posts, and rows of hills at known distances to see the haze on.
func _make_ground() -> Node3D:
	var land := Node3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(80000.0, 80000.0)
	land.add_child(_solid(plane, Color(0.16, 0.15, 0.10), Vector3.ZERO))
	var noise := FastNoiseLite.new()
	noise.seed = 7
	noise.frequency = 1.0
	noise.fractal_octaves = 6
	for row: Array in HILLS:
		var away: float = row[0] * 1000.0
		var tool := SurfaceTool.new()
		tool.begin(Mesh.PRIMITIVE_TRIANGLES)
		const COLUMNS := 720
		const RISE := 10
		for i in COLUMNS + 1:
			var turn := TAU * i / COLUMNS
			var tall: float = row[1] * clampf(0.55 + noise.get_noise_2d(cos(turn) * 3.0 + away, sin(turn) * 3.0) * 1.1, 0.02, 1.2)
			for j in RISE + 1:
				var up := j / float(RISE)
				var out: float = away * (1.0 + 0.12 * up) + noise.get_noise_2d(turn * 60.0, up * 3.0 + away) * row[1] * 0.4
				tool.add_vertex(Vector3(sin(turn) * out, tall * up, -cos(turn) * out))
		for i in COLUMNS:
			for j in RISE:
				var a := i * (RISE + 1) + j
				for index: int in [a, a + 1, a + RISE + 1, a + 1, a + RISE + 2, a + RISE + 1]:
					tool.add_index(index)
		tool.generate_normals()
		land.add_child(_solid(tool.commit(), Color(0.09, 0.10, 0.05), Vector3.ZERO))
	for i in 5:
		var box := BoxMesh.new()
		box.size = Vector3(3.0, 6.0, 3.0)
		land.add_child(_solid(box, [Color.WHITE * 0.8, Color(0.18, 0.18, 0.18)][i % 2], Vector3(i * 9.0 - 18.0, 3.0, -32.0)))
	return land


func _solid(mesh: Mesh, colour: Color, at: Vector3) -> MeshInstance3D:
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.position = at
	var material := StandardMaterial3D.new()
	material.albedo_color = colour.linear_to_srgb()
	material.roughness = 0.95
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	instance.material_override = material
	return instance
