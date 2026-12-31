extends SceneTree
## Draws the depth of field test scene (dof_scene.gd) sharp, with AaaDepthOfField, with Godot's own depth of field, and
## as the truth: the mean of many sharp pictures, each from its own point on the lens with the view sheared to keep the
## focus plane still, which is what a lens does. `aaa dof` measures them.
##
##     godot --path game --script res://slices/dof/dof_check.gd -- <dir> <case,...> <mode,...> [f-stop] [lens points]
##
## Cases: dof_scene.gd's. Modes: off, msaa2 (2x; needs a GPU, llvmpipe gives shaders no 2x depth), msaa (4x), taa. Prints "BUILD DOF {json}". Pictures are raw linear RGB half
## floats, so lights brighter than white are measured, not clipped: <case>/<mode>_{sharp,ours,stock}.rgbh,
## <case>/truth.rgbh (all poses, one after the other), and `extras`, drawn once: the effect at f-stop 0 and strength 0,
## autofocus on the card in focus, autofocus held by a long time constant, five blades, cat's eyes, highlights clamped
## to a tenth of the lamps.

const Scene := preload("res://slices/dof/dof_scene.gd")
const SIZE := Vector2i(640, 360)
const MODES: PackedStringArray = ["off", "msaa2", "msaa", "taa"]
const FRAMES := {"off": 4, "msaa2": 4, "msaa": 4, "taa": 20}
const NEAR := 0.05
const FAR := 100.0

var _viewport: SubViewport
var _size := SIZE
var _camera: Camera3D
var _scene: Node3D
var _stop := 1.4


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 3 or args.size() > 5:
		push_error("usage: dof_check.gd -- <dir> <case,...> <mode,...> [f-stop] [lens points]")
		quit(1)
		return
	var cases := args[1].split(",")
	var modes := args[2].split(",")
	for name in cases:
		if name not in Scene.CASES:
			push_error("dof_check: unknown case %s" % name)
			quit(1)
			return
	for name in modes:
		if name not in MODES:
			push_error("dof_check: unknown mode %s" % name)
			quit(1)
			return
	if args.size() > 3:
		_stop = args[3].to_float()
	var points := args[4].to_int() if args.size() > 4 else 256
	_build()
	var results := {}
	for case in cases:
		var folder := args[0].path_join(case)
		DirAccess.make_dir_recursive_absolute(folder)
		_scene.case = case
		var result := {"modes": {}}
		for mode in modes:
			_set_mode(mode)
			var files := {}
			for kind: String in ["sharp", "ours", "stock"]:
				_lens(kind)
				files[kind] = await _picture(folder.path_join("%s_%s.rgbh" % [mode, kind]), FRAMES[mode])
			result["modes"][mode] = files
		_lens("sharp")
		result["truth"] = await _truth(folder.path_join("truth.rgbh"), points)
		results[case] = result
	var extras := await _extras(args[0])
	var lamps := []
	for i in Scene.LAMPS.size():
		var at: Vector2 = Scene.lamp_at(i)
		lamps.append({"distance": Scene.LAMPS[i], "x": (at.x + 1.0) * 0.5 * _size.x, "y": (1.0 - at.y) * 0.5 * _size.y,
			"diameter": AaaDepthOfField.circle_of_confusion(Scene.LAMPS[i], Scene.FOCUS, Scene.FOCAL_MM, _stop,
				Scene.SENSOR_MM, _size.y)})
	print("BUILD DOF " + JSON.stringify({"size": [_size.x, _size.y], "points": points, "f_stop": _stop, "lamps": lamps,
		"focus": Scene.FOCUS, "focal_mm": Scene.FOCAL_MM, "sensor_mm": Scene.SENSOR_MM, "cases": results,
		"extras": extras}))
	quit(0)


func _build() -> void:
	_viewport = SubViewport.new()
	_viewport.size = _size
	_viewport.own_world_3d = true
	_viewport.use_hdr_2d = true  # the picture stays linear and unclipped
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(_viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	_viewport.add_child(world)
	_scene = Scene.new()
	_viewport.add_child(_scene)
	_camera = Camera3D.new()
	_camera.fov = Scene.field_of_view()
	_camera.near = NEAR
	_camera.far = FAR
	_viewport.add_child(_camera)


func _effect() -> AaaDepthOfField:
	var effect := AaaDepthOfField.new()
	effect.f_stop = _stop
	effect.focus_distance = Scene.FOCUS
	effect.sensor_height = Scene.SENSOR_MM
	effect.highlight_clamp = 60000.0
	return effect


func _use(effect: AaaDepthOfField) -> void:
	var compositor := Compositor.new()
	compositor.compositor_effects = [effect]
	_camera.compositor = compositor


func _lens(kind: String) -> void:
	_camera.compositor = null
	_camera.attributes = null
	if kind == "ours":
		_use(_effect())
	elif kind == "stock":
		# At its best: high quality, round, and the blur curve that follows a lens (transition -1), scaled to the
		# same radius at infinity (64 pixels at amount 1).
		RenderingServer.camera_attributes_set_dof_blur_quality(RenderingServer.DOF_BLUR_QUALITY_HIGH, false)
		RenderingServer.camera_attributes_set_dof_blur_bokeh_shape(RenderingServer.DOF_BOKEH_CIRCLE)
		var stock := CameraAttributesPractical.new()
		stock.dof_blur_far_enabled = true
		stock.dof_blur_far_distance = Scene.FOCUS
		stock.dof_blur_far_transition = -1.0
		stock.dof_blur_near_enabled = true
		stock.dof_blur_near_distance = Scene.FOCUS
		stock.dof_blur_near_transition = -1.0
		var infinity := AaaDepthOfField.circle_of_confusion(1e9, Scene.FOCUS, Scene.FOCAL_MM, _stop, Scene.SENSOR_MM, _size.y)
		stock.dof_blur_amount = infinity * 0.5 / 64.0
		_camera.attributes = stock


func _set_mode(mode: String) -> void:
	_viewport.use_taa = mode == "taa"
	_viewport.msaa_3d = {"msaa": Viewport.MSAA_4X, "msaa2": Viewport.MSAA_2X}.get(mode, Viewport.MSAA_DISABLED)


func _picture(path: String, frames: int) -> String:
	for i in frames:
		await RenderingServer.frame_post_draw
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_buffer(_pixels())
	file.close()
	return path


func _pixels() -> PackedByteArray:
	var image := _viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGBH)
	return image.get_data()


## Sharp pictures from points spread evenly over the lens (a sunflower pattern), 4x MSAA, one file.
func _truth(path: String, points: int) -> String:
	_set_mode("msaa")
	var aperture: float = Scene.FOCAL_MM / _stop / 1000.0
	var file := FileAccess.open(path, FileAccess.WRITE)
	for i in points:
		var angle := i * PI * (3.0 - sqrt(5.0))
		var at := Vector2(cos(angle), sin(angle)) * sqrt((i + 0.5) / points) * aperture * 0.5
		_camera.position = Vector3(at.x, at.y, 0.0)
		_camera.set_frustum(Scene.view_height() * NEAR, -at * NEAR / Scene.FOCUS, NEAR, FAR)
		await RenderingServer.frame_post_draw
		file.store_buffer(_pixels())
	file.close()
	_camera.position = Vector3.ZERO
	_camera.set_perspective(Scene.field_of_view(), NEAR, FAR)
	return path


func _extras(folder: String) -> Dictionary:
	var files := {}
	_set_mode("off")
	_scene.case = "ramp"
	_lens("sharp")
	files["sharp"] = await _picture(folder.path_join("extra_sharp.rgbh"), 3)
	for setting: String in ["f_stop", "strength"]:
		var off := _effect()
		off.set(setting, 0.0)
		_use(off)
		files["no_" + setting] = await _picture(folder.path_join("extra_no_%s.rgbh" % setting), 3)
	var manual := _effect()
	_use(manual)
	files["manual"] = await _picture(folder.path_join("extra_manual.rgbh"), 4)
	# The card in the middle of the frame is the one in focus. The wrong distance must be ignored.
	var auto := _effect()
	auto.autofocus = true
	auto.autofocus_smoothing = 0.0
	auto.focus_distance = 9.0
	_use(auto)
	files["autofocus"] = await _picture(folder.path_join("extra_autofocus.rgbh"), 4)
	# Then the centre changes (to the wall at 30 m) with a very slow focus pull: the lens has hardly moved.
	auto.autofocus_smoothing = 100000.0
	auto.autofocus_point = Vector2(0.99, 0.02)
	files["held"] = await _picture(folder.path_join("extra_held.rgbh"), 3)
	auto.cut()
	files["cut"] = await _picture(folder.path_join("extra_cut.rgbh"), 3)
	manual.focus_distance = Scene.WALL
	_use(manual)
	files["manual_wall"] = await _picture(folder.path_join("extra_manual_wall.rgbh"), 3)
	_scene.case = "lamps"
	var bladed := _effect()
	bladed.blades = 5
	_use(bladed)
	files["blades"] = await _picture(folder.path_join("extra_blades.rgbh"), 4)
	var eyes := _effect()
	eyes.cat_eye = 1.0
	_use(eyes)
	files["cat_eye"] = await _picture(folder.path_join("extra_cat_eye.rgbh"), 4)
	var clamped := _effect()
	clamped.highlight_clamp = Scene.LAMP_LIGHT / 10.0
	_use(clamped)
	files["clamped"] = await _picture(folder.path_join("extra_clamped.rgbh"), 4)
	return files
