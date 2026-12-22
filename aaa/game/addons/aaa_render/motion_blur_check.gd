extends SceneTree
## The motion blur test scene (P6): known motion at a constant speed, drawn with AaaMotionBlur and without it in the
## same frame, next to the truth it is trying to reach (many sharp poses spread over the open shutter).
## `aaa motion-blur` averages the poses in linear light and measures the difference.
##
##     godot --path game --script res://addons/aaa_render/motion_blur_check.gd -- \
##         <dir> <case,...> <mode,...> [pixels per frame] [shutter angle] [samples]
##
## Cases: object (a box slides over a still board), cross (the box slides sideways over a board sliding down), pan (the
## camera yaws past boards at two depths and a patterned sky), foreground (the same pan with a plate fixed to the
## camera, which must stay sharp), still (nothing moves: no pixel may change), cut (the camera jumps: that frame must
## not smear), camera_off (foreground with camera_amount 0) and object_off (object with object_amount 0): neither may
## change a pixel. Modes: off, msaa (4x), taa, fsr2 (scale 0.67).
##
## Two viewports share one world and are posed together, so the only difference between their pictures is the effect.
## Prints "BUILD MOTIONBLUR {json}": per case the truth's poses (raw RGB8 frames in one file; "background" is the same
## with the box hidden) and per mode the pictures blurred.png and sharp.png.

const EFFECT := "res://addons/aaa_render/motion_blur.gd"
const SIZE := Vector2i(640, 360)
const FOV := 50.0
const CASES: PackedStringArray = ["object", "cross", "pan", "foreground", "still", "cut", "camera_off", "object_off"]
## Where the effect may not change a pixel, so there is no truth to draw.
const UNCHANGED: PackedStringArray = ["still", "cut", "camera_off", "object_off"]
const MODES: PackedStringArray = ["off", "msaa", "taa", "fsr2"]
## Frames of constant motion before the picture: enough for the effect's pipelines, and for TAA's and FSR 2's history.
const FRAMES := {"off": 8, "msaa": 8, "taa": 20, "fsr2": 24}
const POSES := 32
const BOARD_DISTANCE := 10.0
const BOX_DISTANCE := 8.0
const BOX := Vector2(2.4, 3.2)  # metres
const PLATE_DISTANCE := 1.0
const PLATE := Vector2(0.3, 0.3)

var _viewports: Array[SubViewport] = []  # with the effect, without it
var _cameras: Array[Camera3D] = []
var _flat: Node3D  # the scene of object, cross, still and cut
var _board: MeshInstance3D
var _box: MeshInstance3D
var _ring: Node3D  # the scene of pan and foreground
var _plates: Array[MeshInstance3D] = []
var _focal := SIZE.y / 2.0 / tan(deg_to_rad(FOV / 2.0))  # pixels per metre at 1 m
var _speed := 32.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 3 or args.size() > 6:
		push_error("usage: motion_blur_check.gd -- <dir> <case,...> <mode,...> [pixels per frame] [shutter] [samples]")
		quit(1)
		return
	var cases := args[1].split(",")
	var modes := args[2].split(",")
	for name in cases:
		if name not in CASES:
			push_error("motion_blur_check: unknown case %s" % name)
			quit(1)
			return
	for name in modes:
		if name not in MODES:
			push_error("motion_blur_check: unknown mode %s" % name)
			quit(1)
			return
	if RenderingServer.get_current_rendering_method() != "forward_plus":
		push_error("motion_blur_check: motion vectors need Forward+")
		quit(1)
		return
	if args.size() > 3:
		_speed = args[3].to_float()
	var shutter := args[4].to_float() if args.size() > 4 else 180.0
	_build()
	var effect: CompositorEffect = load(EFFECT).new()
	effect.set("shutter_angle", shutter)
	# A software renderer takes far longer than a real frame for each of these; the motion per frame is what counts.
	effect.set("min_fps", 0.0)
	if args.size() > 5:
		effect.set("samples", args[5].to_int())
	var compositor := Compositor.new()
	compositor.compositor_effects = [effect]
	_cameras[0].compositor = compositor

	var results := {}
	for case in cases:
		var folder := args[0].path_join(case)
		DirAccess.make_dir_recursive_absolute(folder)
		effect.set("camera_amount", 0.0 if case == "camera_off" else 1.0)
		effect.set("object_amount", 0.0 if case == "object_off" else 1.0)
		var ring := case in ["pan", "foreground", "camera_off"]
		_flat.visible = not ring
		_ring.visible = ring
		_box.visible = case in ["object", "cross", "object_off"]
		for plate in _plates:
			plate.visible = case in ["foreground", "camera_off"]
		var result := {"modes": {}, "rect": _rect(case)}
		for mode in modes:
			result["modes"][mode] = await _pictures(case, mode, folder.path_join(mode))
		if case not in UNCHANGED:
			var open := shutter / 360.0
			result["truth"] = await _poses(case, open, folder.path_join("truth.rgb"))
			if case in ["object", "cross"]:
				_box.visible = false
				result["background"] = await _poses(case, open, folder.path_join("background.rgb"))
		results[case] = result
	print("BUILD MOTIONBLUR " + JSON.stringify({"size": [SIZE.x, SIZE.y], "poses": POSES, "speed": _speed,
			"shutter_angle": shutter, "cases": results}))
	quit(0)


## The frame in which the case is at time 0, after FRAMES of constant motion (still: none; cut: a jump on the last).
func _pictures(case: String, mode: String, folder: String) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(folder)
	_viewports[0].render_target_update_mode = SubViewport.UPDATE_ALWAYS
	for viewport in _viewports:
		_set_mode(viewport, mode)
	for i: int in FRAMES[mode]:
		_pose(case, float(i - FRAMES[mode] + 1))
		await RenderingServer.frame_post_draw
	var files := {}
	for i in 2:
		var file := folder.path_join(["blurred.png", "sharp.png"][i])
		_viewports[i].get_texture().get_image().save_png(file)
		files[["blurred", "sharp"][i]] = file
	return files


## POSES sharp frames spread evenly over the open shutter, centred on time 0 (4x MSAA, no history), appended to a file.
func _poses(case: String, open: float, path: String) -> String:
	_viewports[0].render_target_update_mode = SubViewport.UPDATE_DISABLED
	_set_mode(_viewports[1], "msaa")
	await RenderingServer.frame_post_draw
	var file := FileAccess.open(path, FileAccess.WRITE)
	for i in POSES:
		_pose(case, ((i + 0.5) / POSES - 0.5) * open)
		await RenderingServer.frame_post_draw
		var image := _viewports[1].get_texture().get_image()
		image.convert(Image.FORMAT_RGB8)
		file.store_buffer(image.get_data())
	file.close()
	return path


## Where everything is at `time`, in frames.
func _pose(case: String, time: float) -> void:
	var yaw := 0.0
	var at := Vector3.ZERO
	_board.position = Vector3(0, 0, -BOARD_DISTANCE)
	match case:
		"object", "cross", "object_off":
			_box.position = Vector3(time * _speed * BOX_DISTANCE / _focal, 0, -BOX_DISTANCE)
			if case == "cross":
				_board.position.y = -time * _speed * 0.6 * BOARD_DISTANCE / _focal
		"pan", "foreground", "camera_off":
			yaw = -time * atan(_speed / _focal)
		"cut":
			if time < 0.0:
				yaw = deg_to_rad(12.0)
				at = Vector3(1.5, 0.5, 0)
	for camera in _cameras:
		camera.transform = Transform3D(Basis(Vector3.UP, yaw), at)


## The box or plate at time 0 in pixels: left, top, right, bottom. Null when the case has neither.
func _rect(case: String) -> Variant:
	var half: Vector2
	match case:
		"object", "cross":
			half = BOX / 2.0 * _focal / BOX_DISTANCE
		"foreground":
			half = PLATE / 2.0 * _focal / PLATE_DISTANCE
		_:
			return null
	return [SIZE.x / 2.0 - half.x, SIZE.y / 2.0 - half.y, SIZE.x / 2.0 + half.x, SIZE.y / 2.0 + half.y]


func _set_mode(viewport: SubViewport, mode: String) -> void:
	viewport.use_taa = mode == "taa"
	viewport.msaa_3d = Viewport.MSAA_4X if mode == "msaa" else Viewport.MSAA_DISABLED
	viewport.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2 if mode == "fsr2" else Viewport.SCALING_3D_MODE_BILINEAR
	viewport.scaling_3d_scale = 0.67 if mode == "fsr2" else 1.0


func _build() -> void:
	var world := World3D.new()
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = _sky()
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	world.environment = environment
	var bright := _texture(1, 0.8, 1.0, 40)
	for i in 2:
		var viewport := SubViewport.new()
		viewport.size = SIZE
		viewport.world_3d = world
		viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		root.add_child(viewport)
		var camera := Camera3D.new()
		camera.fov = FOV
		# Each camera sees its own plate only (two in one place would fight over depth).
		camera.cull_mask = 1 | (2 << i)
		viewport.add_child(camera)
		camera.current = true
		var plate := _quad(PLATE, bright)
		plate.position.z = -PLATE_DISTANCE
		plate.layers = 2 << i
		camera.add_child(plate)
		_viewports.append(viewport)
		_cameras.append(camera)
		_plates.append(plate)
	_flat = Node3D.new()
	_ring = Node3D.new()
	_viewports[0].add_child(_flat)
	_viewports[0].add_child(_ring)
	var dark := _texture(2, 0.15, 0.5, 500)
	# Tall enough to fill the frame however far the cross case slides it.
	_board = _quad(Vector2(38, 38), dark)
	((_board.mesh as QuadMesh).material as StandardMaterial3D).uv1_scale = Vector3(3, 3, 1)
	_flat.add_child(_board)
	_box = _quad(BOX, bright)
	_flat.add_child(_box)
	# A ring of far boards with gaps of sky, and nearer posts in front of them, all round the camera. No post
	# passes behind the plate in the measured frame.
	for i in 12:
		var turn := Basis(Vector3.UP, TAU * i / 12.0 + 0.1)
		var far := _quad(Vector2(4.2, 6.0), dark)
		far.transform = Transform3D(turn, turn * Vector3(0, 0, -BOARD_DISTANCE))
		_ring.add_child(far)
		var post := _quad(Vector2(0.35, 2.4), bright)
		post.transform = Transform3D(turn, turn * Vector3(-0.7, -0.4, -4.0))
		_ring.add_child(post)


func _quad(size: Vector2, texture: Texture2D) -> MeshInstance3D:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_texture = texture
	var mesh := QuadMesh.new()
	mesh.size = size
	mesh.material = material
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	return instance


## Seeded rectangles of many sizes and colours between two brightnesses (sRGB): detail in both directions.
func _texture(seed_value: int, low: float, high: float, count: int) -> ImageTexture:
	var random := RandomNumberGenerator.new()
	random.seed = seed_value
	var image := Image.create(1024, 1024, false, Image.FORMAT_RGB8)
	image.fill(Color(low, low, low))
	for i in count:
		var size := Vector2i(random.randi_range(12, 200), random.randi_range(12, 200))
		var at := Vector2i(random.randi_range(-100, 1023), random.randi_range(-100, 1023))
		image.fill_rect(Rect2i(at, size), Color(random.randf_range(low, high), random.randf_range(low, high),
				random.randf_range(low, high)))
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)


## A sky of light and dark patches (Godot writes no motion vector for the sky: the effect works it out).
func _sky() -> ShaderMaterial:
	var shader := Shader.new()
	shader.code = "shader_type sky;\nvoid sky() {\n\tvec2 a = vec2(atan(EYEDIR.x, EYEDIR.z), EYEDIR.y * 1.5) * 14.0;\n" \
			+ "\tCOLOR = mix(vec3(0.05, 0.08, 0.15), vec3(0.3, 0.35, 0.4), smoothstep(-0.1, 0.1, sin(a.x) * sin(a.y)));\n}\n"
	var material := ShaderMaterial.new()
	material.shader = shader
	return material
