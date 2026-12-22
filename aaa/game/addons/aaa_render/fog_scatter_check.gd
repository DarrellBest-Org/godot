extends SceneTree
## Renders a lamp in fog with a wall that shades half the view, at three multiple scattering
## strengths, and saves the frames, for tests/test_fog_scatter.py:
##
##     godot --path game --script res://addons/aaa_render/fog_scatter_check.gd -- <out dir>
##
## (Needs a renderer and the fork's engine; prints "BUILD FOGMS {json}" with engine_has_ms false on stock Godot.)
## The scene: a shadow-casting omni lamp at (-3, 1.5, -2) and a dark wall at x = -1.5 that puts all the fog to its
## right in the lamp's shadow, fog density 0.05, anisotropy 0.6, nothing else lighting it. Frames: ms0 (single scattering, the stock
## look), ms50 and ms100, then the same three with the wall hidden (open_ms0, ...). On an engine without the property only
## ms0 and open_ms0 are rendered, which is how the strength 0 result is compared with stock Godot.

const SIZE := Vector2i(640, 360)
const STRENGTHS := {"ms0": 0.0, "ms50": 0.5, "ms100": 1.0}
## The same three with the wall hidden: the lamp lights the whole view, the reference for how much shadow survives.
const OPEN_PREFIX := "open_"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: fog_scatter_check.gd -- <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	var has_ms := ClassDB.class_has_method(&"Environment", &"set_volumetric_fog_multiple_scattering")
	var stats := {"engine_has_ms": has_ms}
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.msaa_3d = Viewport.MSAA_DISABLED
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color.BLACK
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	environment.volumetric_fog_enabled = true
	environment.volumetric_fog_density = 0.05
	environment.volumetric_fog_albedo = Color(0.85, 0.9, 1.0)
	environment.volumetric_fog_anisotropy = 0.6
	environment.volumetric_fog_length = 40.0
	environment.volumetric_fog_gi_inject = 0.0
	environment.volumetric_fog_temporal_reprojection_enabled = false
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)

	var lamp := OmniLight3D.new()
	lamp.position = Vector3(-3.0, 1.5, -2.0)
	lamp.omni_range = 14.0
	lamp.light_energy = 6.0
	lamp.shadow_enabled = true
	lamp.light_volumetric_fog_energy = 1.0
	viewport.add_child(lamp)
	var box := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = Vector3(0.2, 6.0, 12.0)
	box.mesh = mesh
	box.position = Vector3(-1.5, 1.5, -4.0)
	var dark := StandardMaterial3D.new()
	dark.albedo_color = Color(0.02, 0.02, 0.02)
	box.material_override = dark
	viewport.add_child(box)
	var camera := Camera3D.new()
	camera.fov = 60.0
	viewport.add_child(camera)
	root.add_child(viewport)
	camera.look_at_from_position(Vector3(0.0, 1.5, 3.0), Vector3(-0.5, 1.5, -2.0))
	camera.current = true

	var files := []
	for wall_visible: bool in [true, false]:
		box.visible = wall_visible
		for key: String in STRENGTHS:
			if has_ms:
				environment.set(&"volumetric_fog_multiple_scattering", STRENGTHS[key])
			elif key != "ms0":
				continue
			for i in 6:
				await RenderingServer.frame_post_draw
			var image := viewport.get_texture().get_image()
			image.convert(Image.FORMAT_RGB8)
			var file := ("" if wall_visible else OPEN_PREFIX) + key + ".png"
			image.save_png(args[0].path_join(file))
			files.append(file)
	stats["files"] = files
	print("BUILD FOGMS " + JSON.stringify(stats))
	quit(0)
