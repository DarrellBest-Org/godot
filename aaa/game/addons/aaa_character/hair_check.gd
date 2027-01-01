extends SceneTree
## Renders the colour of hair along its length for tests/test_character.py to measure:
##
##     godot --path game --script res://addons/aaa_character/hair_check.gd -- <groom> <out dir>
##
## Two patches of the groom under light from all round, seen from +Z: on the left as the shader comes, on the right with
## root_pigment 1. The groom stands upright, 10 cm high from y = 0. The frame "roots" is raw RGBA 32-bit floats, linear.
## "before" and "behind" have one lamp instead, half way up the sky on the camera's side and on the far side, and only the
## light that strands pass on: forward 0 on the left and 1 on the right. "fewer" has thinner strands, all of them on the
## left and the usual share on the right.
## Prints "BUILD HAIR {json}" with its size.

const SIZE := Vector2i(256, 256)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	AaaHair.at_once = true
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: hair_check.gd -- <groom> <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[1])
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.use_hdr_2d = true
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color.WHITE
	viewport.add_child(world)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 0.1
	camera.position = Vector3(0.0, 0.05, 1.0)
	viewport.add_child(camera)
	root.add_child(viewport)
	var lamp := DirectionalLight3D.new()
	lamp.visible = false
	viewport.add_child(lamp)
	var patches: Array[ShaderMaterial] = []
	var hairs: Array[AaaHair] = []
	for side: int in [-1, 1]:
		var hair := AaaHair.new()
		hair.groom = args[0]
		hair.density = 1.0
		hair.position.x = 0.025 * side
		viewport.add_child(hair)
		var material := hair.material_override as ShaderMaterial
		material.set_shader_parameter("width", 0.002)
		hair.fit_levels()
		material.set_shader_parameter("taper", 1.0)
		material.set_shader_parameter("root_shade", 0.0)
		patches.append(material)
		hairs.append(hair)
	patches[1].set_shader_parameter("root_pigment", 1.0)
	await _store(viewport, args[1].path_join("roots"))
	patches[1].set_shader_parameter("root_pigment", 0.0)
	patches[1].set_shader_parameter("forward", 1.0)
	for material in patches:
		material.set_shader_parameter("specular", 0.0)
	world.environment.ambient_light_color = Color.BLACK
	lamp.visible = true
	for from: Array in [["before", 1.0], ["behind", -1.0]]:
		lamp.look_at_from_position(Vector3(0.0, 1.0, from[1]), Vector3.ZERO)
		await _store(viewport, args[1].path_join(from[0]))
	for material in patches:
		material.set_shader_parameter("forward", 0.0)
		material.set_shader_parameter("width", 0.0004)
	for hair in hairs:
		hair.fit_levels()
	hairs[1].density = AaaHair.USUAL
	world.environment.ambient_light_color = Color.WHITE
	lamp.visible = false
	await _store(viewport, args[1].path_join("fewer"))
	print("BUILD HAIR ", JSON.stringify({"size": [SIZE.x, SIZE.y]}))
	quit(0)


func _store(viewport: SubViewport, path: String) -> void:
	for i in 3:
		await process_frame
	await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGBAF)
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_buffer(image.get_data())
	file.close()
