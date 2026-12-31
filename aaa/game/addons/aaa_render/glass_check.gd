extends SceneTree
## Renders panes of glass_surface.gdshader (and stand-ins) in front of a picture, one frame per shot, for
## tests/test_glass.py to measure:
##
##     godot --path game --script res://addons/aaa_render/glass_check.gd -- <out dir> <shots.json>
##
## (Needs a renderer.) shots.json: {"size": [w, h], "shots": [{
##   "name": "...",
##   "ortho": metres of frame height, or "fov": degrees,  "camera_z": 2.0,
##   "backdrop": PNG file, "backdrop_size": metres, "backdrop_z": 0.0,   an unshaded square facing the camera
##   "msaa": Viewport.MSAA, default 0 (off),
##   "screen_reads": false to call AaaGlass.set_screen_reads(..., false) on the shot,
##   "sky": [r, g, b] linear radiance all round (what panes reflect; default black),
##   "panes": [{"z": 0.5, "yaw": degrees, "size": metres, "x": 0.0, "y": 0.0, "kind": "glass" | "plain" | "alpha",
##              "params": {shader parameters; an array is a colour}}]  "alpha": black StandardMaterial3D, params.alpha
## }]}
## Writes <name>.f32 per shot: rows of linear RGB 32-bit floats, before any 8-bit rounding, and <name>.png to look at.


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: glass_check.gd -- <out dir> <shots.json>")
		quit(1)
		return
	var config: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	DirAccess.make_dir_recursive_absolute(args[0])
	var files := []
	for shot: Dictionary in config["shots"]:
		files.append(await _shoot(shot, Vector2i(int(config["size"][0]), int(config["size"][1])), args[0]))
	print("BUILD GLASS " + JSON.stringify({"files": files}))
	quit(0)


func _shoot(shot: Dictionary, size: Vector2i, out_dir: String) -> String:
	var viewport := SubViewport.new()
	viewport.size = size
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	viewport.use_hdr_2d = true
	viewport.msaa_3d = int(shot.get("msaa", 0)) as Viewport.MSAA
	viewport.add_child(world(shot.get("sky", [0.0, 0.0, 0.0])))
	if shot.has("backdrop"):
		viewport.add_child(backdrop(shot))
	for each: Dictionary in shot["panes"]:
		viewport.add_child(pane(each))
	if not shot.get("screen_reads", true):
		AaaGlass.set_screen_reads(viewport, false)
	var camera := Camera3D.new()
	if shot.has("ortho"):
		camera.projection = Camera3D.PROJECTION_ORTHOGONAL
		camera.size = shot["ortho"]
	else:
		camera.fov = shot["fov"]
	camera.position.z = shot.get("camera_z", 2.0)
	viewport.add_child(camera)
	root.add_child(viewport)
	for i in 4:
		await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGBF)
	var file := FileAccess.open(out_dir.path_join(shot["name"] + ".f32"), FileAccess.WRITE)
	file.store_buffer(image.get_data())
	file.close()
	image.convert(Image.FORMAT_RGB8)
	image.linear_to_srgb()
	image.save_png(out_dir.path_join(shot["name"] + ".png"))
	viewport.queue_free()
	await process_frame
	return shot["name"]


static func world(radiance: Array) -> WorldEnvironment:
	var shader := Shader.new()
	shader.code = "shader_type sky;\nuniform vec3 radiance;\nvoid sky() { COLOR = radiance; }\n"
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"radiance", Vector3(radiance[0], radiance[1], radiance[2]))
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = Sky.new()
	environment.sky.sky_material = material
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	return world


static func backdrop(shot: Dictionary) -> MeshInstance3D:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR
	material.albedo_texture = ImageTexture.create_from_image(Image.load_from_file(shot["backdrop"]))
	var picture := quad(shot["backdrop_size"], material)
	picture.position.z = shot.get("backdrop_z", 0.0)
	return picture


static func pane(config: Dictionary) -> MeshInstance3D:
	var params: Dictionary = config.get("params", {})
	var material: Material
	if config["kind"] == "alpha":
		var alpha := StandardMaterial3D.new()
		alpha.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		alpha.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		alpha.albedo_color = Color(0.0, 0.0, 0.0, params["alpha"])
		material = alpha
	else:
		var glass := ShaderMaterial.new()
		glass.shader = AaaGlass.FULL if config["kind"] == "glass" else AaaGlass.PLAIN
		glass.set_shader_parameter(&"closed_mesh", false)
		for key: String in params:
			var value: Variant = params[key]
			glass.set_shader_parameter(key, Vector3(value[0], value[1], value[2]) if value is Array else value)
		material = glass
	var instance := quad(config["size"], material)
	instance.position = Vector3(config.get("x", 0.0), config.get("y", 0.0), config["z"])
	instance.rotation_degrees.y = config.get("yaw", 0.0)
	return instance


static func quad(size: float, material: Material) -> MeshInstance3D:
	var mesh := QuadMesh.new()
	mesh.size = Vector2(size, size)
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	return instance
