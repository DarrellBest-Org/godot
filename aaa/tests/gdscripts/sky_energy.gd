extends Node3D
## Every reader of the sky's light, at several background energies (test_sky_energy.py). Prints one JSON line per case.
## Uniform sky of radiance 0.1, linear tonemap: the grey ball must be albedo x sky, the mirror and the sky itself 1 x sky.
var env := Environment.new()
var camera := Camera3D.new()
var sky_material := ShaderMaterial.new()
var grey: MeshInstance3D
var mode := "sky"

func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		mode = a
	get_viewport().size = Vector2i(256, 128)
	# The compatibility renderer reads a sky shader's colour as sRGB: the same 0.1 in linear light.
	var tone := 0.1
	if RenderingServer.get_current_rendering_method() == "gl_compatibility":
		tone = Color(0.1, 0.1, 0.1).linear_to_srgb().r
	var shader := Shader.new()
	if mode == "half":
		shader.code = "shader_type sky;\nrender_mode use_half_res_pass;\nvoid sky() { if (AT_HALF_RES_PASS) { COLOR = vec3(TONE); } else { COLOR = HALF_RES_COLOR.rgb; } }"
	else:
		shader.code = "shader_type sky;\nvoid sky() { COLOR = vec3(TONE); }"
	shader.code = shader.code.replace("TONE", str(tone))
	sky_material.shader = shader
	env.sky = Sky.new()
	env.sky.sky_material = sky_material
	env.background_mode = Environment.BG_SKY
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.reflected_light_source = Environment.REFLECTION_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	if mode == "fog":
		env.fog_enabled = true
		env.fog_density = 10.0
		env.fog_sky_affect = 0.0
		env.fog_aerial_perspective = 1.0
	if mode == "volfog":
		env.volumetric_fog_enabled = true
		env.volumetric_fog_density = 1.0
		env.volumetric_fog_ambient_inject = 1.0
		env.volumetric_fog_sky_affect = 0.0
		env.volumetric_fog_temporal_reprojection_enabled = false
	if mode == "sdfgi":
		env.sdfgi_enabled = true
		env.sdfgi_read_sky_light = true
	var world := WorldEnvironment.new()
	world.environment = env
	add_child(world)
	if mode.begins_with("exposure"):
		var attributes := CameraAttributesPractical.new()
		attributes.exposure_multiplier = 2.0
		camera.attributes = attributes
	if mode == "physical":  # A daylight exposure: 0.1 x 40,000 nits at f/16, 1/156 s, ISO 100 leaves the sky at about 0.1.
		ProjectSettings.set_setting("rendering/lights_and_shadows/use_physical_light_units", true)
		env.background_intensity = 40000.0
		var lens := CameraAttributesPhysical.new()
		lens.exposure_aperture = 16.0
		lens.exposure_shutter_speed = 156.25
		lens.exposure_sensitivity = 100.0
		camera.attributes = lens
	camera.position = Vector3(0, 0, 3)
	add_child(camera)
	if mode == "probe_sweep" or mode == "probe_only":
		if mode == "probe_only":
			# No other pass needs to draw the sky or update its radiance map.
			get_viewport().transparent_bg = true
			env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
			env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
		run_probe_sweep()
		return
	grey = ball(-1.2, Color(0.5, 0.5, 0.5), 0.0, 1.0)
	ball(1.2, Color.WHITE, 1.0, 0.0)
	if mode == "probe":
		var volume: Node3D = ClassDB.instantiate("ProbeGIVolume")
		volume.set("size", Vector3(8, 8, 8))
		add_child(volume)
	run()

func ball(x: float, linear: Color, metallic: float, rough: float) -> MeshInstance3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = linear.linear_to_srgb()
	m.metallic = metallic
	m.roughness = rough
	m.metallic_specular = 0.5 if metallic else 0.0
	m.diffuse_mode = BaseMaterial3D.DIFFUSE_LAMBERT
	var n := MeshInstance3D.new()
	n.mesh = SphereMesh.new()
	n.mesh.radius = 0.9
	n.mesh.height = 1.8
	n.material_override = m
	n.position.x = x
	n.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	add_child(n)
	return n

func at(image: Image, p: Vector2) -> float:
	var sum := 0.0
	for y in range(-2, 3):
		for x in range(-2, 3):
			sum += image.get_pixel(int(p.x) + x, int(p.y) + y).srgb_to_linear().g
	return snappedf(sum / 25.0, 0.0001)

func run() -> void:
	var frames := 100 if mode in ["probe", "sdfgi"] else 12
	# "stale": the map is baked at 0, then only the energy changes.
	var energies: Array = [0.0, 1.0, 2.0] if mode == "stale" else [1.0, 2.0, 0.5]
	for e: float in energies:
		env.background_energy_multiplier = e
		if mode != "stale":
			sky_material.shader = sky_material.shader.duplicate()  # Bakes the map again at this energy.
		for i in frames:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var image := get_viewport().get_texture().get_image()
		var pano := RenderingServer.environment_bake_panorama(env.get_rid(), true, Vector2i(16, 8))
		print("CASE ", JSON.stringify({"mode": mode, "energy": e, "sky": at(image, Vector2(128, 6)),
			"grey": at(image, camera.unproject_position(Vector3(-1.2, 0, 0.9))),
			"mirror": at(image, camera.unproject_position(Vector3(1.2, 0, 0.9))),
			"bake": snappedf(pano.get_pixel(8, 4).g, 0.0001) if pano else -1.0}))
	get_tree().quit()

# Leave the sky and the empty scene alone. Only change the multiplier. Five updates
# for twelve probes makes the last batch wrap and the next sweep start partway round.
func run_probe_sweep() -> void:
	var volume: Node3D = ClassDB.instantiate("ProbeGIVolume")
	volume.set("probe_counts", Vector3i(3, 2, 2))
	volume.set("probes_per_frame", 5)
	add_child(volume)
	for e: float in [1.0, 2.0, 0.5]:
		env.background_energy_multiplier = e
		var first := 0.0
		for frame in 3:
			await RenderingServer.frame_post_draw
			if frame == 0:
				first = volume.call("get_probe_irradiance", 0, Vector3.UP).g
		var low := INF
		var high := 0.0
		for i in 12:
			var sample: Color = volume.call("get_probe_irradiance", i, Vector3.UP)
			low = minf(low, sample.g)
			high = maxf(high, sample.g)
		print("CASE ", JSON.stringify({"energy": e, "first": first, "low": low, "high": high}))
	get_tree().quit()
