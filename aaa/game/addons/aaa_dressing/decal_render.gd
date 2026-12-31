extends SceneTree
## Draws decals for `aaa decal-gate` and its tests; needs a renderer:
##
##     godot --path game --script res://addons/aaa_dressing/decal_render.gd -- <request.json>
##
## `mode` "seams": one picture per named seam (AaaDecalSeams) into `out`, as `<seam>_<index>.png`.
## `mode` "stretch": a face turned by each of `angles` under one decal, seen square on; `stretch.json` gets how far the
## engine really stretched the picture and how strongly it painted it, beside AaaDecalFit's numbers.

const SQUARE := 512
const VIEW := 1.0  # metres across the "stretch" picture

var _camera: Camera3D


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: decal_render.gd -- <request.json>")
		quit(1)
		return
	root.size = Vector2i(SQUARE, SQUARE)
	root.msaa_3d = Viewport.MSAA_DISABLED
	root.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color.WHITE
	root.add_child(world)
	_camera = Camera3D.new()
	root.add_child(_camera)
	_camera.make_current()
	if request["mode"] == "stretch":
		await _stretch(request)
	else:
		world.environment.ambient_light_energy = 0.45
		await _seams(request)
	print("BUILD DECAL_RENDER done")
	quit(0)


func _seams(request: Dictionary) -> void:
	var sun := DirectionalLight3D.new()
	sun.light_energy = 0.8
	sun.rotation_degrees = Vector3(-50.0, 25.0, 0.0)
	root.add_child(sun)
	var level := AaaDecalSeams.build(request["avoid_seams"], int(request["scatter_seed"]), [_checker()] as Array[Texture2D])
	root.add_child(level)
	for i in AaaDecalSeams.NAMES.size():
		var bay := level.get_node(AaaDecalSeams.NAMES[i]) as Node3D
		var at := (bay.get_node("seam_" + AaaDecalSeams.NAMES[i]) as Node3D).global_position
		_camera.fov = 45.0
		_camera.look_at_from_position(at + Vector3(1.7, 1.1, 3.0), at)
		await _draw()
		_shot().save_png(String(request["out"]).path_join("%s_%02d.png" % [AaaDecalSeams.NAMES[i], i]))


## The face is blue, the picture's red grows from 0 to 1 along the way the face is turned, and its blue is 0. So blue
## left over is what the decal did not paint, and red over the painted share tells where in the picture a pixel is.
func _stretch(request: Dictionary) -> void:
	var picture := Image.create(256, 8, false, Image.FORMAT_RGBA8)
	for x in 256:
		for y in 8:
			picture.set_pixel(x, y, Color((x + 0.5) / 256.0, 0.0, 0.0).linear_to_srgb())
	var decal := Decal.new()
	decal.texture_albedo = ImageTexture.create_from_image(picture)
	decal.size = Vector3(0.5, 4.0, 2.0)
	decal.normal_fade = AaaDecalScatter.NORMAL_FADE
	decal.upper_fade = 0.0
	decal.lower_fade = 0.0
	root.add_child(decal)
	var face := MeshInstance3D.new()
	var quad := PlaneMesh.new()
	quad.size = Vector2(3.0, 3.0)
	var blue := StandardMaterial3D.new()
	blue.albedo_color = Color(0.0, 0.0, 1.0)
	blue.metallic_specular = 0.0
	quad.material = blue
	face.mesh = quad
	root.add_child(face)
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = VIEW
	var rows := []
	for degrees: float in request["angles"]:
		face.rotation_degrees.z = degrees
		var normal := face.basis.y
		_camera.look_at_from_position(normal * 5.0, Vector3.ZERO, Vector3.FORWARD)
		await _draw()
		var image := _shot()
		image.convert(Image.FORMAT_RGBAF)
		@warning_ignore("integer_division")
		var middle := SQUARE / 2
		var strength := 1.0 - image.get_pixel(middle, middle).srgb_to_linear().b
		var row := {"degrees": degrees, "strength": strength, "expected_strength": AaaDecalFit.fade(normal.y, decal.normal_fade)}
		if strength > AaaDecalFit.SEEN:
			# Two points of the face 0.2 m apart: how much of the 0.5 m picture lies between them.
			var apart := roundi(0.1 / VIEW * SQUARE)
			var places := []
			for x: int in [middle - apart, middle + apart]:
				var pixel := image.get_pixel(x, middle).srgb_to_linear()
				places.append(pixel.r / (1.0 - pixel.b))
			var metres := 2.0 * apart / SQUARE * VIEW
			row["stretch"] = metres / (absf(places[1] - places[0]) * decal.size.x)
		var corners := PackedVector3Array()
		for vertex in quad.get_faces():
			corners.append(face.basis * vertex)
		var fit := AaaDecalFit.measure(corners, decal.size, decal.normal_fade)
		row["fit"] = fit
		row["stretched"] = AaaDecalFit.is_stretched(fit)
		rows.append(row)
	var file := FileAccess.open(String(request["out"]).path_join("stretch.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify(rows, "\t"))


func _draw() -> void:
	for frame in 4:
		await RenderingServer.frame_post_draw


func _shot() -> Image:
	return root.get_texture().get_image()


## Red and white squares in a dark frame: a stretched or cut one is seen at once.
func _checker() -> ImageTexture:
	var image := Image.create(128, 192, false, Image.FORMAT_RGBA8)
	for x in 128:
		for y in 192:
			var edge := mini(mini(x, 127 - x), mini(y, 191 - y)) < 6
			@warning_ignore("integer_division")
			var odd := (x / 16 + y / 16) % 2 == 1
			image.set_pixel(x, y, Color(0.05, 0.05, 0.08) if edge else (Color(0.75, 0.1, 0.08) if odd else Color(0.95, 0.93, 0.88)))
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)
