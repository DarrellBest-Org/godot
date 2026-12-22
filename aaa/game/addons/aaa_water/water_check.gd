extends SceneTree
## Measures AaaWaterSurface against the physics it claims, for tests/test_water.py:
##
##     godot --path game --script res://addons/aaa_water/water_check.gd -- <out dir>
##
## (Needs a renderer.) Small scenes of flat, unlit colours in linear HDR, so a pixel is the shader's answer and nothing
## else. Prints "BUILD WATER {json}":
##   absorption  colour of a white bottom through still water, looking straight down, per depth
##   fresnel     brightness of still water over a black bottom under a white sky, per angle, with the planar mirror and
##               with the engine's sky reflection
##   caustics    mean, spread and peak of the light on a level floor, per depth
##   foreground  how much of a red post and rail over the water leaks into the water beside it, with the shader as it
##               is and with one unchecked refraction step in its place
##   receivers   what the mirror and the caustics hold on to before and after the water leaves the scene

const SIZE := Vector2i(256, 256)
const DEPTHS: Array[float] = [0.1, 0.5, 1.0, 1.8]
const ANGLES: Array[float] = [0.0, 30.0, 45.0, 60.0, 70.0, 80.0, 85.0]
const FLOOR_SHADER := """shader_type spatial;
render_mode unshaded;
#include "res://addons/aaa_water/shaders/caustics.gdshaderinc"
varying vec3 world_pos;
void vertex() { world_pos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
void fragment() { ALBEDO = vec3(caustics_focus(world_pos) * 0.05); }
"""

var _out := ""


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: water_check.gd -- <out dir>")
		quit(1)
		return
	_out = args[0]
	DirAccess.make_dir_recursive_absolute(_out)
	var report := {
		"absorption": await _absorption(),
		"fresnel": await _fresnel(),
		"caustics": await _caustics(),
		"foreground": await _foreground(),
		"receivers": await _receivers(),
	}
	print("BUILD WATER " + JSON.stringify(report))
	quit(0)


func _stage(background: Color) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.use_hdr_2d = true
	viewport.msaa_3d = Viewport.MSAA_DISABLED
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = background
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	if background == Color.WHITE:
		var shader := Shader.new()
		shader.code = "shader_type sky; void sky() { COLOR = vec3(1.0); }"
		var sky_material := ShaderMaterial.new()
		sky_material.shader = shader
		environment.sky = Sky.new()
		environment.sky.sky_material = sky_material
		environment.background_mode = Environment.BG_SKY
		environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_BG
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	return viewport


func _camera(viewport: SubViewport, from: Vector3, target: Vector3, fov: float) -> Camera3D:
	var camera := Camera3D.new()
	camera.fov = fov
	camera.near = 0.05
	camera.far = 200.0
	camera.position = from
	var up := Vector3.FORWARD if absf((target - from).normalized().y) > 0.99 else Vector3.UP
	camera.basis = Basis.looking_at(target - from, up)
	viewport.add_child(camera)
	return camera


func _box(viewport: SubViewport, size: Vector3, at: Vector3, colour: Color, layer := 20) -> MeshInstance3D:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = colour
	var mesh := BoxMesh.new()
	mesh.size = size
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = at
	instance.layers = 1 << (layer - 1)
	viewport.add_child(instance)
	return instance


## Still, clear, unmirrored water 8 x 8 m at y = 0.
func _water(viewport: SubViewport) -> AaaWaterSurface:
	var water := AaaWaterSurface.new()
	water.size = Vector2(8.0, 8.0)
	water.ripple_amplitude = 0.0
	water.scattering = Vector3.ZERO
	water.planar_mirror = false
	water.running = false
	water.surface_material().set_shader_parameter(&"screen_reflections", false)
	water.surface_material().set_shader_parameter(&"meniscus", 0.0)
	water.surface_material().set_shader_parameter(&"micro_roughness", 0.0)
	viewport.add_child(water)
	return water


func _frames(viewport: SubViewport, count := 4) -> Image:
	if not viewport.is_inside_tree():
		root.add_child(viewport)
	for i in count:
		await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGBF)
	return image


func _mean(image: Image, rect: Rect2i) -> Array:
	var sum := Vector3.ZERO
	for y in range(rect.position.y, rect.end.y):
		for x in range(rect.position.x, rect.end.x):
			var c := image.get_pixel(x, y)
			sum += Vector3(c.r, c.g, c.b)
	sum /= float(rect.size.x * rect.size.y)
	return [sum.x, sum.y, sum.z]


func _absorption() -> Dictionary:
	var result := {"depths": DEPTHS, "colours": []}
	for depth in DEPTHS:
		var viewport := _stage(Color.BLACK)
		_box(viewport, Vector3(10.0, 0.2, 10.0), Vector3(0.0, -depth - 0.1, 0.0), Color.WHITE)
		var water := _water(viewport)
		water.surface_material().set_shader_parameter(&"downwelling", 0.0)
		_camera(viewport, Vector3(0.0, 3.0, 0.0), Vector3.ZERO, 10.0)
		var image: Image = await _frames(viewport)
		result["colours"].append(_mean(image, Rect2i(120, 120, 16, 16)))
		if not result.has("absorption"):
			result["absorption"] = [water.absorption.x, water.absorption.y, water.absorption.z]
			result["gain"] = 0.72
		viewport.queue_free()
		await process_frame
	return result


func _fresnel() -> Dictionary:
	var result := {"angles": ANGLES, "mirror": [], "sky": []}
	for mode: String in ["mirror", "sky"]:
		for angle in ANGLES:
			var viewport := _stage(Color.WHITE)
			_box(viewport, Vector3(400.0, 0.2, 400.0), Vector3(0.0, -1.1, 0.0), Color.BLACK)
			var water := _water(viewport)
			water.size = Vector2(60.0, 60.0)
			water.planar_mirror = mode == "mirror"
			var tilt := deg_to_rad(angle)
			_camera(viewport, Vector3(0.0, cos(tilt), sin(tilt)) * 3.0, Vector3.ZERO, 2.0)
			var image: Image = await _frames(viewport, 5)
			result[mode].append(_mean(image, Rect2i(124, 126, 8, 4))[1])
			viewport.queue_free()
			await process_frame
	return result


func _caustics() -> Dictionary:
	var result := {"depths": DEPTHS, "mean": [], "deviation": [], "peak": [], "entering": 0.0, "rms_slope": 0.0}
	var shader := Shader.new()
	shader.code = FLOOR_SHADER
	for depth in DEPTHS:
		var viewport := _stage(Color.BLACK)
		var ground := _box(viewport, Vector3(6.0, 0.2, 6.0), Vector3(0.0, -depth - 0.1, 0.0), Color.WHITE, 1)
		var material := ShaderMaterial.new()
		material.shader = shader
		ground.material_override = material
		var sun := DirectionalLight3D.new()
		sun.rotation_degrees = Vector3(-50.0, 30.0, 0.0)
		viewport.add_child(sun)
		var water := _water(viewport)
		water.apply_preset(AaaWaterSurface.Preset.CLEAR_POOL)
		water.scattering = Vector3.ZERO
		water.size = Vector2(5.0, 5.0)
		water.sun = sun
		water.caustic_depths = PackedFloat32Array(DEPTHS)
		water.caustic_receivers = [material]
		# 3 m of floor across the frame, well inside the water; the camera leaves the surface itself out.
		var camera := _camera(viewport, Vector3(0.0, 8.0, 0.0), Vector3.ZERO, 30.0)
		camera.projection = Camera3D.PROJECTION_ORTHOGONAL
		camera.size = 3.0
		camera.cull_mask = 1
		var image: Image = await _frames(viewport, 5)
		var values := PackedFloat32Array()
		for y in SIZE.y:
			for x in SIZE.x:
				values.append(image.get_pixel(x, y).g / 0.05)
		var mean := 0.0
		var peak := 0.0
		for value in values:
			mean += value
			peak = maxf(peak, value)
		mean /= values.size()
		var variance := 0.0
		for value in values:
			variance += (value - mean) * (value - mean)
		result["mean"].append(mean)
		result["deviation"].append(sqrt(variance / values.size()))
		result["peak"].append(peak)
		result["entering"] = 1.0 - AaaWaterSurface.fresnel(sin(deg_to_rad(50.0)))
		result["rms_slope"] = water.rms_slope()
		_save(image, "caustics_%.1fm" % depth, 4.0)
		viewport.queue_free()
		await process_frame
	return result


## A red post and rail over the water (the post's foot 5 cm above it) before a green bottom, with strong ripples.
func _foreground() -> Dictionary:
	var result := {}
	var mask: Image = null
	for mode: String in ["mask", "kept", "naive"]:
		var viewport := _stage(Color.BLACK)
		_box(viewport, Vector3(20.0, 0.2, 20.0), Vector3(0.0, -1.1, 0.0), Color(0.0, 0.5, 0.0))
		_box(viewport, Vector3(0.2, 1.5, 0.2), Vector3(-0.3, 0.8, 1.0), Color(1.0, 0.0, 0.0))
		_box(viewport, Vector3(1.6, 0.15, 0.15), Vector3(0.0, 0.35, 1.0), Color(1.0, 0.0, 0.0))
		if mode != "mask":
			var water := _water(viewport)
			water.ripple_amplitude = 0.004
			water.absorption = Vector3.ZERO
			if mode == "naive":
				var shader := Shader.new()
				var code := AaaWaterSurface.SURFACE_SHADER.code.replace("#include \"water", "#include \"res://addons/aaa_water/shaders/water")
				shader.code = code.replace("refracted_uv(world_pos, seen_ray, SCREEN_UV, texel, straight_depth, INV_PROJECTION_MATRIX, INV_VIEW_MATRIX, view_projection)",
						"to_screen(world_pos + seen_ray * straight_depth / -seen_ray.y, view_projection)")
				result["patched"] = shader.code != code
				water.surface_material().shader = shader
		_camera(viewport, Vector3(0.0, 1.2, 3.2), Vector3(0.0, 0.0, 0.0), 45.0)
		var image: Image = await _frames(viewport, 5)
		_save(image, "foreground_" + mode, 1.0)
		if mode == "mask":
			mask = image
		else:
			var leaked := 0
			for y in SIZE.y:
				for x in SIZE.x:
					if mask.get_pixel(x, y).r < 0.01 and image.get_pixel(x, y).r > 0.05:
						leaked += 1
			result[mode] = leaked
		viewport.queue_free()
		await process_frame
	return result


func _receivers() -> Dictionary:
	var viewport := _stage(Color.WHITE)
	var shader := Shader.new()
	shader.code = FLOOR_SHADER
	var material := ShaderMaterial.new()
	material.shader = shader
	_box(viewport, Vector3(6.0, 0.2, 6.0), Vector3(0.0, -1.0, 0.0), Color.WHITE, 1).material_override = material
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 0.0, 0.0)
	viewport.add_child(sun)
	var water := _water(viewport)
	water.sun = sun
	water.caustic_receivers = [material]
	water.planar_mirror = true
	_camera(viewport, Vector3(0.0, 2.0, 3.0), Vector3.ZERO, 50.0)
	await _frames(viewport)
	var surface := water.surface_material()
	var result := {"before": _held(water, surface, material)}
	viewport.remove_child(water)
	result["after"] = _held(water, surface, material)
	viewport.add_child(water)
	await _frames(viewport)
	result["again"] = _held(water, surface, material)
	water.planar_mirror = false
	result["mirror_off"] = _held(water, surface, material)
	# The materials are free for another water.
	viewport.remove_child(water)
	var other := _water(viewport)
	other.sun = sun
	other.caustic_receivers = [material]
	await _frames(viewport)
	result["other_receivers"] = other.receiver_count()
	water.free()
	viewport.queue_free()
	await process_frame
	return result


func _held(water: AaaWaterSurface, surface: ShaderMaterial, receiver: ShaderMaterial) -> Dictionary:
	return {
		"mirror_strength": surface.get_shader_parameter(&"reflection_strength"),
		"mirror_receivers": water.mirror().receiver_count() if water.mirror() != null else 0,
		"caustic_layers": receiver.get_shader_parameter(&"caustics_layers"),
		"caustic_receivers": water.receiver_count(),
	}


func _save(image: Image, file_name: String, gain: float) -> void:
	var picture := image.duplicate() as Image
	for y in SIZE.y:
		for x in SIZE.x:
			picture.set_pixel(x, y, (picture.get_pixel(x, y) * gain).linear_to_srgb())
	picture.convert(Image.FORMAT_RGB8)
	picture.save_png(_out.path_join(file_name + ".png"))
