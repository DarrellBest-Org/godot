extends Node3D
# Where only ambient occlusion and indirect light in screen space read the normals of the depth prepass, they can come from the material, the
# mesh, or the depth buffer, and the roughness is left out. Prints OK, or FAIL and what was wrong. SHOTS=<folder> keeps the pictures.

const SETTING := "rendering/driver/depth_prepass/occlusion_normals"
const ROUGHNESS := "rendering/driver/depth_prepass/skip_unread_roughness"
const SETTLE := 12 # New pipelines are built meanwhile.

var _environment := Environment.new()


func _ready() -> void:
	var walls := StandardMaterial3D.new()
	walls.normal_enabled = true
	walls.normal_texture = _bumps()
	walls.roughness = 0.4
	_mesh(BoxMesh.new(), Vector3(8, 0.2, 8), Vector3(0, -0.6, 0), walls)
	_mesh(BoxMesh.new(), Vector3(8, 6, 0.2), Vector3(0, 0, -1.5), walls)
	_mesh(BoxMesh.new(), Vector3.ONE, Vector3(-0.9, 0, -0.6), walls)
	_mesh(SphereMesh.new(), Vector3.ONE, Vector3(0.6, 0, -0.6), walls)
	_environment.background_mode = Environment.BG_COLOR
	_environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	_environment.ambient_light_color = Color.WHITE
	_environment.ambient_light_energy = 0.6
	_environment.ssao_enabled = true
	_environment.ssao_intensity = 4.0
	_environment.ssil_enabled = true
	var surroundings := WorldEnvironment.new()
	surroundings.environment = _environment
	add_child(surroundings)
	var camera := Camera3D.new()
	camera.position = Vector3(0.4, 0.7, 2)
	camera.rotation.x = -0.35
	add_child(camera)

	var today := await _take("today", 0, false)
	var material := await _take("material", 0, true)
	var mesh := await _take("mesh", 1, true)
	var depth := await _take("depth", 2, true)
	_environment.ssr_enabled = true # Reads both, so everything is written again.
	var reflections_today := await _take("reflections_today", 0, false)
	var reflections := await _take("reflections", 2, true)

	var problems := PackedStringArray()
	if _differs(today, material, "max") > 0.0:
		problems.append("the picture changes without the roughness")
	if _differs(material, mesh, "mean") < 5.0:
		problems.append("the normal map still shows without the material's normals")
	if _differs(mesh, depth, "mean") > 1.0:
		problems.append("normals from depth look different from those of the mesh")
	if _differs(reflections_today, reflections, "max") > 0.0:
		problems.append("screen-space reflections get other normals or roughness")
	print("%s: of 255, the normals of material and mesh differ by %.2f, those of mesh and depth by %.2f" % ["OK" if problems.is_empty() else "FAIL (%s)" % ", ".join(problems), _differs(material, mesh, "mean"), _differs(mesh, depth, "mean")])
	get_tree().quit(0 if problems.is_empty() else 1)


func _take(p_name: String, p_normals: int, p_skip_roughness: bool) -> Image:
	ProjectSettings.set_setting(SETTING, p_normals)
	ProjectSettings.set_setting(ROUGHNESS, p_skip_roughness)
	for i in range(SETTLE):
		await RenderingServer.frame_post_draw
	var picture := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		picture.save_png(OS.get_environment("SHOTS").path_join("prepass_normals_%s.png" % p_name))
	return picture


func _differs(p_a: Image, p_b: Image, p_how: String) -> float:
	return p_a.compute_image_metrics(p_b, false)[p_how]


func _bumps() -> ImageTexture:
	var image := Image.create_empty(64, 64, false, Image.FORMAT_L8)
	for i in range(64 * 64):
		image.set_pixel(i % 64, i / 64, Color.WHITE * (0.5 + 0.5 * sin((i % 64) * TAU / 16.0) * sin((i / 64) * TAU / 16.0)))
	image.bump_map_to_normal_map(6.0)
	return ImageTexture.create_from_image(image)


func _mesh(p_mesh: PrimitiveMesh, p_size: Vector3, p_position: Vector3, p_material: Material) -> void:
	var instance := MeshInstance3D.new()
	instance.mesh = p_mesh
	instance.scale = p_size
	instance.position = p_position
	instance.material_override = p_material
	add_child(instance)
