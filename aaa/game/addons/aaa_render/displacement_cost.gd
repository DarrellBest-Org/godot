extends SceneTree
## What the relief of a displaced material costs the GPU (`aaa silhouette --cost`):
##
##     godot --gpu-profile --disable-vsync --path game --script res://addons/aaa_render/displacement_cost.gd -- <request.json>
##
## The request: `out` (folder), `material` (a surface_displaced.gdshader material), `width`, `height`, `rounds`,
## `seconds`. A floor of the material is seen from silhouette_check.gd's two angles under a sun with shadows, and timed
## in turn with three materials:
##   "relief"    the material as it ships
##   "no_march"  the same shader with 0 steps (it still writes DEPTH, so it still shades in the depth prepass)
##   "stock"     a StandardMaterial3D with the same maps, which is what the floor would use without relief
## Relief less stock is the whole price; relief less no_march is the marching alone. Writes cost.json and a picture of
## each side.

const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")
const SilhouetteCheck := preload("res://addons/aaa_render/silhouette_check.gd")

const FLOOR := 24.0  # metres a side: past the distance where the relief has faded out
const SETTLE_FRAMES := 12  # frames in flight when the material changes, whose timings belong to the other side
const ADAPTERS := {
	RenderingDevice.DEVICE_TYPE_DISCRETE_GPU: "discrete", RenderingDevice.DEVICE_TYPE_INTEGRATED_GPU: "integrated",
	RenderingDevice.DEVICE_TYPE_VIRTUAL_GPU: "virtual", RenderingDevice.DEVICE_TYPE_CPU: "cpu",
}
const SIDES := ["relief", "no_march", "stock"]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: displacement_cost.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	var relief := load(request["material"]) as ShaderMaterial
	if relief == null or not relief.get_shader_parameter(&"height_map") is Texture2D:
		push_error("%s is not a displaced material with a height map" % request["material"])
		quit(1)
		return
	var no_march := relief.duplicate() as ShaderMaterial
	no_march.set_shader_parameter(&"pom_max_steps", 0)
	var materials := {"relief": relief, "no_march": no_march, "stock": _stock(relief)}

	# Drawn in a viewport of its own: a window is shrunk to fit a small screen.
	var view := SubViewport.new()
	view.size = Vector2i(int(request["width"]), int(request["height"]))
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	view.own_world_3d = true
	root.add_child(view)
	root.disable_3d = true
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color.WHITE
	world.environment.ambient_light_energy = 0.35
	view.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 20.0
	view.add_child(sun)
	sun.look_at_from_position(Vector3(-0.66, 0.64, 0.38), Vector3.ZERO)
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	(ground.mesh as PlaneMesh).size = Vector2(FLOOR, FLOOR)
	view.add_child(ground)
	var camera := Camera3D.new()
	camera.fov = SilhouetteCheck.FOV
	view.add_child(camera)

	var views := {}
	for name: String in SilhouetteCheck.VIEWS:
		var angle := deg_to_rad(SilhouetteCheck.VIEWS[name])
		camera.look_at_from_position(Vector3(0.0, sin(angle), cos(angle)) * SilhouetteCheck.DISTANCE, Vector3.ZERO)
		for side: String in SIDES:
			ground.material_override = materials[side]
			await _draw(3)
			view.get_texture().get_image().save_png(out.path_join("%s_%s.png" % [name, side]))
		var rounds := []
		for number in int(request["rounds"]):
			var timed := {}
			# Which side goes first rotates, so a clock that drifts one way does not favour a side.
			for i in SIDES.size():
				var side: String = SIDES[(i + number) % SIDES.size()]
				ground.material_override = materials[side]
				await _draw(SETTLE_FRAMES)
				var recorder := PerfRecorder.new()
				await recorder.record(self, view, float(request["seconds"]))
				var summary := recorder.summary(false)
				var passes := {}
				for row: Dictionary in summary["passes_gpu_ms"]:
					passes[row["pass"]] = row["median"]
				timed[side] = {
					"gpu_total_ms": summary["gpu_total_ms"].get("median"), "gpu_frames": summary["gpu_frames"], "passes": passes,
				}
			rounds.append(timed)
		views[name] = rounds
	var file := FileAccess.open(out.path_join("cost.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"software": RenderingServer.get_video_adapter_type() == RenderingDevice.DEVICE_TYPE_CPU,
		"device_type": ADAPTERS.get(RenderingServer.get_video_adapter_type(), "other"),
		"vendor": RenderingServer.get_video_adapter_vendor(), "api_version": RenderingServer.get_video_adapter_api_version(),
		"driver_info": Array(OS.get_video_adapter_driver_info()), "size": [view.size.x, view.size.y],
		"material": request["material"], "views": views,
	}, "\t"))
	file.close()
	print("BUILD DISPLACEMENT_COST %d views" % views.size())
	quit(0)


## The floor's uv are laid so that the scan has the same size as in the displaced material.
func _stock(relief: ShaderMaterial) -> StandardMaterial3D:
	var stock := StandardMaterial3D.new()
	var arm := relief.get_shader_parameter(&"arm_map") as Texture2D
	stock.albedo_texture = relief.get_shader_parameter(&"albedo_map")
	stock.normal_enabled = true
	stock.normal_texture = relief.get_shader_parameter(&"normal_map")
	stock.ao_enabled = true
	stock.ao_texture = arm
	stock.roughness_texture = arm
	stock.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
	stock.metallic = 1.0
	stock.metallic_texture = arm
	stock.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_BLUE
	stock.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	stock.uv1_scale = Vector3.ONE * FLOOR / float(relief.get_shader_parameter(&"scan_size_m"))
	return stock


func _draw(frames: int) -> void:
	for i in frames:
		await RenderingServer.frame_post_draw
