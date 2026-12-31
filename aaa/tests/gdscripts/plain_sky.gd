extends Node3D
## A grey ball under a plain-colour sky, lit by bounce light alone (test_plain_sky.py). The sky is first the environment's
## own colour, then the project's clear colour with the same value. Prints one JSON line for each.

const SKY := Color(0.45, 0.55, 0.7)
const FRAMES := 100

var _environment := Environment.new()
var _camera := Camera3D.new()


func _ready() -> void:
	var method := OS.get_cmdline_user_args()[0]
	RenderingServer.set_default_clear_color(SKY)
	_environment.background_color = SKY
	_environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	_environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	_environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	_environment.sdfgi_enabled = method == "sdfgi"
	_environment.sdfgi_read_sky_light = true
	var world := WorldEnvironment.new()
	world.environment = _environment
	add_child(world)
	_camera.position = Vector3(0, 0, 3)
	add_child(_camera)
	_add_ball()
	if method == "probes":
		var volume: Node3D = ClassDB.instantiate("ProbeGIVolume")
		volume.set("size", Vector3(8, 8, 8))
		add_child(volume)
	await _measure("color", Environment.BG_COLOR)
	await _measure("clear_color", Environment.BG_CLEAR_COLOR)
	get_tree().quit()


func _add_ball() -> void:
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.5, 0.5, 0.5).linear_to_srgb()
	material.metallic_specular = 0.0
	material.diffuse_mode = BaseMaterial3D.DIFFUSE_LAMBERT
	var mesh := SphereMesh.new()
	mesh.radius = 0.9
	mesh.height = 1.8
	var ball := MeshInstance3D.new()
	ball.mesh = mesh
	ball.material_override = material
	ball.gi_mode = GeometryInstance3D.GI_MODE_STATIC
	add_child(ball)


func _measure(source: String, background: Environment.BGMode) -> void:
	_environment.background_mode = background
	for i in FRAMES:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	var ball := _camera.unproject_position(Vector3(0, 0, 0.9))
	print("CASE ", JSON.stringify({"source": source, "sky": _linear(image, Vector2(6, 6)), "ball": _linear(image, ball)}))


## The mean of 5 x 5 pixels, in linear light.
func _linear(image: Image, center: Vector2) -> Array[float]:
	var sum := Color(0, 0, 0)
	for y in range(-2, 3):
		for x in range(-2, 3):
			sum += image.get_pixel(int(center.x) + x, int(center.y) + y).srgb_to_linear()
	return [sum.r / 25.0, sum.g / 25.0, sum.b / 25.0]
