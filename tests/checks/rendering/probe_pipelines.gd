extends Node3D
# A reflection probe added to a scene that is already drawn: it must use the pipelines of the color pass instead of having every
# material built again. The sky is drawn into the probe as well. Saves a picture of a mirror that shows what the probe caught when SHOTS names a folder.

const KINDS := 12
const PENDING := RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_PENDING
const SHADER := "shader_type spatial;
void fragment() {
	ALBEDO = fract(vec3(UV, UV.x + UV.y) * %d.0);
	ROUGHNESS = 0.5;
}"


func _ready() -> void:
	var camera := Camera3D.new()
	camera.position = Vector3(0, 1, 7)
	add_child(camera)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_SKY
	world.environment.sky = Sky.new()
	world.environment.sky.sky_material = ProceduralSkyMaterial.new()
	add_child(world)
	var lamp := DirectionalLight3D.new()
	lamp.shadow_enabled = true
	lamp.rotation = Vector3(-0.6, 0.5, 0)
	add_child(lamp)
	for i: int in KINDS:
		var shader := Shader.new()
		shader.code = SHADER % (i + 1)
		var material := ShaderMaterial.new()
		material.shader = shader
		_box(Vector3(sin(TAU * i / KINDS) * 4, i % 3 - 1, cos(TAU * i / KINDS) * 4 - 1), material)
	var glass := StandardMaterial3D.new()
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.albedo_color = Color(0.2, 0.9, 0.3, 0.5)
	_box(Vector3(2, 1, 1), glass)
	var mirror := StandardMaterial3D.new()
	mirror.metallic = 1.0
	mirror.roughness = 0.0
	var ball := MeshInstance3D.new()
	ball.mesh = SphereMesh.new()
	ball.scale = Vector3.ONE * 3
	ball.material_override = mirror
	ball.layers = 2
	add_child(ball)
	await _settle()

	var asked := _asked(false)
	var surfaces := _asked(true)
	var probe := ReflectionProbe.new()
	probe.size = Vector3.ONE * 40
	probe.cull_mask = 1
	probe.enable_shadows = true
	probe.update_mode = ReflectionProbe.UPDATE_ONCE
	add_child(probe)
	await _settle()
	surfaces = _asked(true) - surfaces
	asked = _asked(false) - asked
	print("%d pipelines more for the probe, %d of them while drawing" % [asked + surfaces, asked])
	var folder := OS.get_environment("SHOTS")
	if folder:
		get_viewport().get_texture().get_image().save_png(folder.path_join("probe.png"))

	var good := asked + surfaces == 0
	print("OK" if good else "FAIL")
	get_tree().quit(0 if good else 1)


func _box(at: Vector3, material: Material) -> void:
	var box := MeshInstance3D.new()
	box.mesh = BoxMesh.new()
	box.material_override = material
	box.position = at
	add_child(box)


func _settle() -> void:
	for i: int in 12:
		await RenderingServer.frame_post_draw
	while RenderingServer.get_rendering_info(PENDING) > 0:
		await RenderingServer.frame_post_draw


func _asked(ahead: bool) -> int:
	if not ahead:
		return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW)
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_MESH) \
			+ RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SURFACE)
