extends SceneTree
## Draws a colour chart through .cube looks, for `aaa lut-check` (colour_chart.py) to measure:
##
##     godot --path game --script res://addons/aaa_render/lut_check.gd -- <out dir> <chart.png> <look.cube> <seeded_error.cube>
##
## (Needs a renderer.) The chart covers the frame pixel for pixel under a tonemapper that changes nothing, so what comes
## out differs from it by the look alone. For "plain" (no look), "look", "seeded_error" and "as_is" (the look's 3D table
## handed to Godot without AaaCubeLut's resampling, to show what that is for; not for a look with a 1D curve) it writes
## NAME.png, the picture a screen gets, and NAME.f32, raw 32-bit float RGB in linear light from a `use_hdr_2d` viewport,
## where Godot reads the look's texture another way.
##
## On a real GPU it also times the grade at TIMED_SIZE: the look, AaaGrade with every control in use, and both, each
## less the same frame without. Prints "BUILD LUT {json}".

const TIMED_SIZE := Vector2i(2560, 1440)
const TIMED_ROUNDS := 5
const TIMED_FRAMES := 40
const SETTLE_FRAMES := 8  ## Measured times arrive a few frames late.
const CHART := """shader_type spatial;
render_mode unshaded, depth_test_disabled, cull_disabled;
uniform sampler2D chart : source_color, filter_nearest;
void vertex() { POSITION = vec4(VERTEX.xy, 1.0, 1.0); }
void fragment() { ALBEDO = texture(chart, SCREEN_UV).rgb; }
"""

var _viewport: SubViewport
var _environment: Environment
var _camera: Camera3D


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 4:
		push_error("usage: lut_check.gd -- <out dir> <chart.png> <look.cube> <seeded_error.cube>")
		quit(1)
		return
	quit(await _check(args[0], args[1], args[2], args[3]))


func _check(out_dir: String, chart_path: String, look_path: String, seeded_path: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var chart := Image.load_from_file(chart_path)
	if chart == null:
		return 1
	var looks: Dictionary[String, Texture3D] = {"plain": null}
	var started := Time.get_ticks_usec()
	looks["look"] = ResourceLoader.load(look_path) as Texture3D
	var load_ms := (Time.get_ticks_usec() - started) / 1000.0
	looks["seeded_error"] = ResourceLoader.load(seeded_path) as Texture3D
	if looks["look"] == null or looks["seeded_error"] == null:
		return 1
	var table := AaaCubeLut.parse(FileAccess.get_file_as_string(look_path))
	if (table["curve"] as PackedVector3Array).is_empty():
		looks["as_is"] = AaaCubeLut.pack(table["cube"], table["cube_size"])
	_stage(ImageTexture.create_from_image(chart), chart.get_size())
	for look_name in looks:
		_wear(looks[look_name])
		for hdr: bool in [false, true]:
			_viewport.use_hdr_2d = hdr
			await _frames(4)
			var image := _viewport.get_texture().get_image()
			if hdr:
				image.convert(Image.FORMAT_RGBF)
				FileAccess.open(out_dir.path_join(look_name + ".f32"), FileAccess.WRITE).store_buffer(image.get_data())
			else:
				image.convert(Image.FORMAT_RGB8)
				image.save_png(out_dir.path_join(look_name + ".png"))
	_viewport.use_hdr_2d = false
	var report := {
		"gpu": RenderingServer.get_video_adapter_name(),
		"driver": " ".join(OS.get_video_adapter_driver_info()),
		"method": RenderingServer.get_current_rendering_method(),
		"engine": Engine.get_version_info()["string"],
		"drawn": looks.keys(),
		"load_ms": load_ms,
		"timed_ms": {},
		"timed_size": [TIMED_SIZE.x, TIMED_SIZE.y],
	}
	if RenderingServer.get_video_adapter_type() != RenderingDevice.DEVICE_TYPE_CPU:
		report["timed_ms"] = await _time(looks["look"])
	print("BUILD LUT " + JSON.stringify(report))
	_viewport.queue_free()
	return 0


func _stage(chart: Texture2D, size: Vector2i) -> void:
	_viewport = SubViewport.new()
	_viewport.size = size
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_viewport.own_world_3d = true
	_environment = Environment.new()
	_environment.background_mode = Environment.BG_COLOR
	_environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = _environment
	_viewport.add_child(world)
	var shader := Shader.new()
	shader.code = CHART
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"chart", chart)
	var screen := MeshInstance3D.new()
	screen.mesh = QuadMesh.new()
	(screen.mesh as QuadMesh).size = Vector2(2.0, 2.0)
	screen.material_override = material
	_viewport.add_child(screen)
	_camera = Camera3D.new()
	_camera.position = Vector3(0.0, 0.0, 5.0)
	_viewport.add_child(_camera)
	root.add_child(_viewport)


func _wear(look: Texture3D) -> void:
	_environment.adjustment_enabled = look != null
	_environment.adjustment_color_correction = look


func _frames(count: int) -> void:
	for i in count:
		await RenderingServer.frame_post_draw


## Median GPU milliseconds of the whole viewport per setting. The settings take turns, so a drifting clock hits all.
func _time(look: Texture3D) -> Dictionary:
	_viewport.size = TIMED_SIZE
	RenderingServer.viewport_set_measure_render_time(_viewport.get_viewport_rid(), true)
	var grade := AaaGrade.new()
	grade.temperature = 0.1
	grade.contrast = 1.1
	grade.shadow_stops = 0.2
	grade.highlight_stops = -0.2
	grade.local_highlights = 0.4
	grade.local_shadows = 0.2
	var graded := Compositor.new()
	graded.compositor_effects = [grade]
	var settings := {"plain": [null, null], "look": [look, null], "grade": [null, graded], "both": [look, graded]}
	var samples := {"plain": [], "look": [], "grade": [], "both": []}
	for turn in TIMED_ROUNDS:
		for setting: String in settings:
			_wear(settings[setting][0])
			_camera.compositor = settings[setting][1]
			await _frames(SETTLE_FRAMES)
			for i in TIMED_FRAMES:
				await _frames(1)
				samples[setting].append(
					RenderingServer.viewport_get_measured_render_time_gpu(_viewport.get_viewport_rid()))
	_camera.compositor = null
	var medians := {}
	for setting: String in samples:
		samples[setting].sort()
		medians[setting] = samples[setting][samples[setting].size() / 2]
	return medians
