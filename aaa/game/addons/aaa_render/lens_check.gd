extends SceneTree
## Renders AaaLens's test scene once per setting and saves the frames, for tests/test_lens.py to measure:
##
##     godot --path game --script res://addons/aaa_render/lens_check.gd -- <out dir>
##
## (Needs a renderer: compositor effects do not run headless.) The scene, through an orthographic camera 10 m
## tall at SIZE x SIZE pixels on a grey background (sRGB 0.5, linear tonemap): a small lamp (unshaded,
## 40x white) at (0, -2) and a white bar 0.4 m wide at (4, 2). Frames: off (no compositor), zero (the effect with
## everything at 0), halation, vignette and tone (the film look), streak, streak_hot (the lamp 100x brighter: the cap holds the streak),
## aberration, grain_a and grain_b (two frames in a row, animated), still_a and still_b
## (the same, grain held), streak_nan (the streak setting with a small box at (-3, 3) drawing an infinite colour,
## a bad HDR pixel: it must throw no streak). Prints "BUILD LENS {json}" with the file names.

const SIZE := 256
## [name, streak_intensity, aberration, grain, grain_animated]
const SETTINGS := [
	["off", -1.0, 0.0, 0.0, true],
	["zero", 0.0, 0.0, 0.0, true],
	["streak", 1.0, 0.0, 0.0, true],
	["streak_hot", 1.0, 0.0, 0.0, true],
	["aberration", 0.0, 0.01, 0.0, true],
	["grain", 0.0, 0.0, 0.1, true],
	["still", 0.0, 0.0, 0.1, false],
	["streak_nan", 1.0, 0.0, 0.0, true],
	["halation", 0.0, 0.0, 0.0, true, {"halation_intensity": 1.0}],
	["vignette", 0.0, 0.0, 0.0, true, {"vignette": 2.0}],
	["tone", 0.0, 0.0, 0.0, true, {"split_tone": 1.0}],
]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: lens_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


## An unshaded box of the given HDR colour (values above 1 stay above 1 in the frame).
func _glowing(size: Vector3, colour: Color, at: Vector3) -> MeshInstance3D:
	var shader := Shader.new()
	shader.code = "shader_type spatial;\nrender_mode unshaded;\nuniform vec3 tint;\nvoid fragment() { ALBEDO = tint; }\n"
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"tint", Vector3(colour.r, colour.g, colour.b))
	var mesh := BoxMesh.new()
	mesh.size = size
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = at
	return instance


func _render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	# Colours are sRGB: 0.5 is linear 0.21, bright enough that 8-bit output resolves the grain.
	environment.background_color = Color(0.5, 0.5, 0.5)
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	var lamp := _glowing(Vector3(0.2, 0.2, 0.2), Color(40.0, 40.0, 40.0), Vector3(0.0, -2.0, 0.0))
	viewport.add_child(lamp)
	viewport.add_child(_glowing(Vector3(0.4, 3.0, 0.2), Color(1.0, 1.0, 1.0), Vector3(4.0, 2.0, 0.0)))
	# An infinite pixel worked out at run time (1 / 0 from a uniform), so the compiler cannot fold it away; the old
	# bright pass turned it into NaN (inf * 0).
	var poison_shader := Shader.new()
	poison_shader.code = "shader_type spatial;\nrender_mode unshaded;\nuniform float zero = 0.0;\nvoid fragment() { ALBEDO = vec3(1.0 / zero); }\n"
	var poison_material := ShaderMaterial.new()
	poison_material.shader = poison_shader
	var poison := MeshInstance3D.new()
	poison.mesh = BoxMesh.new()
	(poison.mesh as BoxMesh).size = Vector3(0.2, 0.2, 0.2)
	poison.material_override = poison_material
	poison.position = Vector3(-3.0, 3.0, 0.0)
	viewport.add_child(poison)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 10.0
	camera.position = Vector3(0.0, 0.0, 10.0)
	viewport.add_child(camera)
	root.add_child(viewport)

	var files := []
	for setting: Array in SETTINGS:
		var setting_name: String = setting[0]
		var hot := 4000.0 if setting_name == "streak_hot" else 40.0
		(lamp.material_override as ShaderMaterial).set_shader_parameter(&"tint", Vector3(hot, hot, hot))
		poison.visible = setting_name == "streak_nan"
		if setting[1] < 0.0:
			camera.compositor = null
		else:
			var lens := AaaLens.new()
			lens.streak_intensity = setting[1]
			lens.aberration = setting[2]
			lens.grain = setting[3]
			lens.grain_animated = setting[4]
			lens.seed = 7
			if setting.size() > 5:
				for key: String in setting[5]:
					lens.set(key, setting[5][key])
			var compositor := Compositor.new()
			compositor.compositor_effects = [lens]
			camera.compositor = compositor
		# A few frames for the effect's pipelines (built on the render thread) and textures to exist.
		for i in 4:
			await RenderingServer.frame_post_draw
		var takes := ["_a", "_b"] if setting[3] > 0.0 else [""]
		for take: String in takes:
			await RenderingServer.frame_post_draw
			var file := "%s%s.png" % [setting_name, take]
			viewport.get_texture().get_image().save_png(out_dir.path_join(file))
			files.append(file)
	print("BUILD LENS " + JSON.stringify({"files": files, "size": SIZE}))
	viewport.queue_free()
	return 0
