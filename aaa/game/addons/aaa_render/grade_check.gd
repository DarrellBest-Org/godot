extends SceneTree
## Renders AaaGrade's test charts once per setting, for tests/test_grade.py to measure:
##
##     godot --path game --script res://addons/aaa_render/grade_check.gd -- <out dir>
##
## (Needs a renderer: compositor effects do not run headless.) Each frame is SIZE x SIZE raw 32-bit float RGB, linear,
## `EXPOSURE` times the scene's light. Charts, in stops from middle grey (0.18):
##   steps: five grey columns at STEPS stops
##   edge: the left half at -4 stops, the right at +4, both with a 4-pixel checker of +-0.25 stops
##   bad: the edge chart with an infinite square and a not-a-number square
## Prints "BUILD GRADE {json}" with the file names.

const SIZE := 256
const EXPOSURE := 0.05  ## Keeps the brightest column under the tonemapper's 1.
const STEPS := [-5.0, -2.5, 0.0, 2.0, 4.0]
## [name, chart, the effect's settings (null: no effect)]
const SETTINGS := [
	["steps_off", "steps", null],
	["steps_rest", "steps", {}],
	["steps_shadows", "steps", {"shadow_stops": 0.5, "shadow_tint": Color(0.7, 0.9, 1.0)}],
	["steps_highlights", "steps", {"highlight_stops": -0.5, "highlight_tint": Color(1.0, 0.9, 0.7)}],
	["steps_contrast", "steps", {"contrast": 1.2}],
	["steps_warm", "steps", {"temperature": 0.5}],
	["steps_magenta", "steps", {"tint": 0.5}],
	["steps_grey", "steps", {"temperature": 0.5, "shadow_saturation": 0.0, "midtone_saturation": 0.0, "highlight_saturation": 0.0}],
	["edge_off", "edge", null],
	["edge_highlights", "edge", {"local_highlights": 0.5, "local_falloff": 0.0}],
	["edge_shadows", "edge", {"local_shadows": 0.5, "local_falloff": 0.0}],
	["edge_detail", "edge", {"local_detail": 1.5, "local_falloff": 0.0}],
	["edge_falloff", "edge", {"local_highlights": 0.5, "local_falloff": 0.3}],
	["bad_highlights", "bad", {"local_highlights": 0.5, "local_falloff": 0.0}],
]
const CHART := """shader_type spatial;
render_mode unshaded;
uniform int chart;
uniform float steps[5];
uniform float zero = 0.0;
void fragment() {
	vec2 at = floor(FRAGCOORD.xy);
	float stops = steps[int(at.x / VIEWPORT_SIZE.x * 5.0)];
	if (chart > 0) {
		float checker = mod(floor(at.x / 4.0) + floor(at.y / 4.0), 2.0) * 0.5 - 0.25;
		stops = (at.x < VIEWPORT_SIZE.x * 0.5 ? -4.0 : 4.0) + checker;
	}
	ALBEDO = vec3(0.18 * exp2(stops));
	if (chart == 2 && at.y >= 40.0 && at.y < 44.0) {
		if (at.x >= 40.0 && at.x < 44.0) {
			ALBEDO = vec3(1.0 / zero);
		} else if (at.x >= 200.0 && at.x < 204.0) {
			ALBEDO = vec3(zero / zero);
		}
	}
}
"""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: grade_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


func _render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	viewport.use_hdr_2d = true  # Half-float linear output: 8 bits would hide what happens in the shadows.
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	environment.tonemap_exposure = EXPOSURE
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	var shader := Shader.new()
	shader.code = CHART
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"steps", STEPS)
	var chart := MeshInstance3D.new()
	chart.mesh = QuadMesh.new()
	(chart.mesh as QuadMesh).size = Vector2(20.0, 20.0)
	chart.material_override = material
	viewport.add_child(chart)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 10.0
	camera.position = Vector3(0.0, 0.0, 10.0)
	viewport.add_child(camera)
	root.add_child(viewport)

	var files := []
	for setting: Array in SETTINGS:
		material.set_shader_parameter(&"chart", ["steps", "edge", "bad"].find(setting[1]))
		camera.compositor = null
		if setting[2] != null:
			var grade := AaaGrade.new()
			for key: String in setting[2]:
				grade.set(key, setting[2][key])
			var compositor := Compositor.new()
			compositor.compositor_effects = [grade]
			camera.compositor = compositor
		# A few frames for the effect's pipelines (built on the render thread) and textures to exist.
		for i in 5:
			await RenderingServer.frame_post_draw
		var image := viewport.get_texture().get_image()
		image.convert(Image.FORMAT_RGBF)
		var file := "%s.f32" % setting[0]
		FileAccess.open(out_dir.path_join(file), FileAccess.WRITE).store_buffer(image.get_data())
		files.append(file)
	print("BUILD GRADE " + JSON.stringify({"files": files, "size": SIZE, "exposure": EXPOSURE, "steps": STEPS}))
	viewport.queue_free()
	return 0
