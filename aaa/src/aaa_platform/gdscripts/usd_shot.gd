extends SceneTree
## Draws a model imported from USD from one of its own cameras, under given distant lights only: the engine's half of
## `aaa usd-compare`. Needs a renderer (not --headless).
##
##     godot --path <project> --script usd_shot.gd -- <res:// model> <out.png> <config.json>
##
## The config holds camera (prim path), size, background (sRGB) and lights (toward: the direction to the light, colour,
## irradiance). No sky, no ambient light, no tone curve: what is on the picture is geometry, material and direct light.

const SETTLE_FRAMES := 3
const SUPERSAMPLE := 2  # drawn larger and averaged down, as the path tracer averages its samples


func _init() -> void:
	var args := OS.get_cmdline_user_args()
	var config: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[2]))
	var view := SubViewport.new()
	view.size = Vector2i(int(config.size[0]), int(config.size[1])) * SUPERSAMPLE
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	view.msaa_3d = Viewport.MSAA_4X
	view.own_world_3d = true
	root.add_child(view)
	var model := (load(args[0]) as PackedScene).instantiate()
	view.add_child(model)
	view.add_child(_flat_world(config.background))
	for light: Dictionary in config.lights:
		view.add_child(_sun(light))
	RenderingServer.directional_shadow_atlas_set_size(8192, false)
	RenderingServer.directional_soft_shadow_filter_set_quality(RenderingServer.SHADOW_QUALITY_SOFT_LOW)
	var found := false
	for camera: Camera3D in model.find_children("*", "Camera3D", true, false):
		if (camera.get_meta("extras", {}) as Dictionary).get("usd_path", "") == config.camera:
			camera.keep_aspect = Camera3D.KEEP_HEIGHT
			camera.make_current()
			found = true
	if not found:
		push_error("usd_shot: no camera %s in %s" % [config.camera, args[0]])
		quit(1)
		return
	for frame in SETTLE_FRAMES:
		await process_frame
	await RenderingServer.frame_post_draw
	var picture := view.get_texture().get_image()
	picture.resize(int(config.size[0]), int(config.size[1]), Image.INTERPOLATE_TRILINEAR)
	picture.save_png(args[1])
	print("BUILD USD_SHOT " + args[1])
	quit()


func _flat_world(background: Array) -> WorldEnvironment:
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(background[0], background[1], background[2])
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	world.environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	world.environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	return world


func _sun(light: Dictionary) -> DirectionalLight3D:
	var sun := DirectionalLight3D.new()
	# Godot multiplies a directional light's energy by pi (light_storage.cpp), so this is the irradiance over pi.
	sun.light_energy = light.irradiance / PI
	sun.light_color = Color(light.color[0], light.color[1], light.color[2]).linear_to_srgb()
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = light.reach
	var toward := Vector3(light.toward[0], light.toward[1], light.toward[2])
	sun.basis = Basis.looking_at(-toward, Vector3.UP if absf(toward.y) < 0.99 else Vector3.RIGHT)
	return sun
