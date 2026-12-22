extends SceneTree
## Renders sunlight through a stained-glass window onto a floor, for tests/test_stained_glass.py:
##
##     godot --path game --script res://addons/aaa_render/stained_glass_check.gd -- <out dir>
##
## (Needs a renderer; prints "BUILD GLASS {json}".) A 2 x 3 m window in a wall at z = 0, one half red and one half blue
## with a lead line between and a missing pane at its top, the sun 40 degrees up shining in along -z, a white floor and
## a post standing in the light. All frames look straight down at the floor, 1 m = 60 pixels, x = 0 in the middle,
## the wall along the bottom edge:
##
## - lit.png: the light through the glass. no_post.png: the same without the post. one.png: `samples` 1, no spread.
## - high.png: the floor lowered by 3 m, so the light travels farther. clear.png: no glass node, the plain sun.

const SIZE := Vector2i(600, 600)
const PIXELS_PER_METER := 60.0
const WINDOW := Vector2(2.0, 3.0)
const SILL := 1.0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: stained_glass_check.gd -- <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	root.size = SIZE
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color.BLACK
	root.add_child(world)

	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.shadow_enabled = true
	sun.light_energy = 1.0 / PI  # an irradiance of 1 on a surface facing it
	sun.light_angular_distance = 0.0
	sun.directional_shadow_max_distance = 40.0
	root.add_child(sun)
	sun.look_at_from_position(Vector3(0, sin(deg_to_rad(40.0)), cos(deg_to_rad(40.0))), Vector3.ZERO)

	var white := StandardMaterial3D.new()
	white.roughness = 1.0
	white.metallic_specular = 0.0
	var floor_body := StaticBody3D.new()
	var floor_shape := CollisionShape3D.new()
	floor_shape.shape = BoxShape3D.new()
	(floor_shape.shape as BoxShape3D).size = Vector3(40, 0.2, 40)
	floor_body.add_child(floor_shape)
	floor_body.add_child(_box(Vector3(40, 0.2, 40), Vector3.ZERO, white))
	floor_body.position = Vector3(0, -0.1, 0)
	root.add_child(floor_body)

	var window := Node3D.new()
	window.name = "Window"
	root.add_child(window)
	var half := WINDOW.x * 0.5
	var top := SILL + WINDOW.y
	# The wall reaches down to where the floor is lowered to, and all round the opening.
	window.add_child(_box(Vector3(20, 30, 0.2), Vector3(-half - 10, 0, 0), white))
	window.add_child(_box(Vector3(20, 30, 0.2), Vector3(half + 10, 0, 0), white))
	window.add_child(_box(Vector3(WINDOW.x, 11, 0.2), Vector3(0, top + 5.5, 0), white))
	window.add_child(_box(Vector3(WINDOW.x, 16, 0.2), Vector3(0, SILL - 8, 0), white))
	var glass := StandardMaterial3D.new()
	glass.resource_name = "glass"
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	# The panes: the bottom 2.5 m; the top 0.5 m on the left is missing, on the right there.
	var low := _pane(Vector2(WINDOW.x, 2.5), Vector3(0, SILL + 1.25, 0), glass)
	var high := _pane(Vector2(half, 0.5), Vector3(half * 0.5, SILL + 2.75, 0), glass)
	window.add_child(low)
	window.add_child(high)
	var post := _box(Vector3(0.3, 1.0, 0.3), Vector3(0.5, 0.5, -2.2), white)
	root.add_child(post)

	var image := Image.create_empty(256, 384, false, Image.FORMAT_RGBA8)
	image.fill_rect(Rect2i(0, 0, 124, 384), Color8(230, 30, 30, 220))
	image.fill_rect(Rect2i(132, 0, 124, 384), Color8(40, 70, 240, 220))
	image.fill_rect(Rect2i(124, 0, 8, 384), Color8(28, 25, 22, 255))
	image.generate_mipmaps()

	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = SIZE.y / PIXELS_PER_METER
	camera.far = 40.0
	root.add_child(camera)
	camera.look_at_from_position(Vector3(0, 8, -SIZE.y / PIXELS_PER_METER * 0.5 - 0.2), Vector3(0, 0, -SIZE.y / PIXELS_PER_METER * 0.5 - 0.2),
			Vector3(0, 0, -1))
	var stats := {}
	await _shoot(args[0].path_join("clear.png"))

	var stained := AaaStainedGlass.new()
	stained.name = "StainedGlass"
	stained.images = [ImageTexture.create_from_image(image)] as Array[Texture2D]
	stained.windows = [^"../Window"] as Array[NodePath]
	stained.sun = ^"../Sun"
	stained.scatter_degrees = 1.0
	root.add_child(stained)
	await _placed(stained)
	stats["state"] = stained.aaa_get_state()["stained_glass"]["StainedGlass"]
	await _shoot(args[0].path_join("lit.png"))
	post.visible = false
	await _shoot(args[0].path_join("no_post.png"))
	floor_body.position.y -= 3.0
	await physics_frame
	await _shoot(args[0].path_join("high.png"))
	floor_body.position.y += 3.0
	await physics_frame
	stained.samples = 1
	stained.scatter_degrees = 0.0
	await _placed(stained)
	stats["one_state"] = stained.aaa_get_state()["stained_glass"]["StainedGlass"]
	await _shoot(args[0].path_join("one.png"))
	print("BUILD GLASS " + JSON.stringify(stats))
	quit(0)


func _placed(stained: AaaStainedGlass) -> void:
	await process_frame  # the rebuild is deferred
	for i in 200:
		await process_frame
		if i > 10 and stained.aaa_get_state()["stained_glass"][String(stained.name)]["ready"]:
			return
	push_error("the stained glass never set its light up")


func _box(size: Vector3, at: Vector3, material: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mesh.material = material
	node.mesh = mesh
	node.position = at
	return node


func _pane(size: Vector2, at: Vector3, material: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	var mesh := QuadMesh.new()
	mesh.size = size
	mesh.material = material
	node.mesh = mesh
	node.position = at
	node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return node


func _shoot(path: String) -> void:
	for _i in 12:
		await process_frame
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(path)
