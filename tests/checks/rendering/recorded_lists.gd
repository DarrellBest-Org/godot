extends Node3D

# Draws 3,000 things of many kinds (skins, many copies, glass, their own shader values, mirrored and moving things, new ones every frame) and prints
# one number for all the pictures. It must be the same with rendering/rendering_device/record_draw_lists_on_threads on and off.

const KINDS := 9
const THINGS := 3000
const SETTLE_FRAMES := 20
const PICTURES := 12

const OWN_VALUE := "shader_type spatial;
instance uniform vec4 tint : source_color = vec4(1.0);
void fragment() { ALBEDO = tint.rgb; }"
const HOLES := "shader_type spatial;
void fragment() { ALBEDO = vec3(UV, 0.3); if (fract(UV.x * 5.0) < 0.4) { discard; } }"

var _frame := 0
var _hash := 0
var _moving: Array[Node3D] = []
var _materials: Array[Material] = []


func _ready() -> void:
	seed(11)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 30, 70), Vector3.ZERO)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.8, 0.5, 0)
	sun.shadow_enabled = true
	add_child(sun)
	var lamp := OmniLight3D.new()
	lamp.position = Vector3(0, 12, 20)
	lamp.omni_range = 40
	lamp.shadow_enabled = true
	add_child(lamp)

	for i in 60:
		var material := StandardMaterial3D.new()
		material.albedo_color = Color.from_hsv(randf(), 0.6, 0.9)
		if i % 6 == 0:
			material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			material.albedo_color.a = 0.5
		if i % 7 == 0:
			material.cull_mode = BaseMaterial3D.CULL_DISABLED
		_materials.append(material)
	for code: String in [OWN_VALUE, HOLES]:
		var material := ShaderMaterial.new()
		material.shader = Shader.new()
		material.shader.code = code
		_materials.append(material)

	for i in THINGS:
		_add_thing(i)


func _add_thing(p_number: int) -> void:
	var thing: GeometryInstance3D
	if p_number % 50 == 0:
		var copies := MultiMesh.new()
		copies.transform_format = MultiMesh.TRANSFORM_3D
		copies.mesh = SphereMesh.new()
		copies.instance_count = 5
		for i in 5:
			copies.set_instance_transform(i, Transform3D(Basis(), Vector3(i, 0, 0)))
		thing = MultiMeshInstance3D.new()
		thing.multimesh = copies
	else:
		var mesh: PrimitiveMesh = [BoxMesh, SphereMesh, CylinderMesh][p_number % 3].new()
		thing = MeshInstance3D.new()
		thing.mesh = mesh
	thing.material_override = _materials[p_number % _materials.size()]
	if p_number % _materials.size() == 60:
		thing.set_instance_shader_parameter("tint", Color.from_hsv(randf(), 1, 1))
	thing.position = Vector3(randf_range(-45, 45), randf_range(0, 20), randf_range(-40, 40))
	if p_number % 11 == 0:
		thing.scale = Vector3(-1, 1, 1)
	add_child(thing)
	if p_number % 13 == 0:
		_moving.append(thing)


func _process(_delta: float) -> void:
	# What the last frame drew, before anything changes.
	if _frame > SETTLE_FRAMES:
		_keep_picture()
	_frame += 1
	for thing in _moving:
		thing.position.y += 0.05
	# Things nobody has drawn yet, so that some of a list always needs the thread that renders.
	for i in 5:
		_add_thing(THINGS + _frame * 5 + i)


func _keep_picture() -> void:
	var picture := get_viewport().get_texture().get_image()
	_hash = hash([_hash, picture.get_data()])
	if OS.has_environment("SHOTS"):
		picture.save_png(OS.get_environment("SHOTS").path_join("recorded_%d.png" % _frame))
	if _frame == SETTLE_FRAMES + PICTURES:
		var on: bool = ProjectSettings.get_setting("rendering/rendering_device/record_draw_lists_on_threads")
		print("Recorded on %s: pictures %d, %d draw calls" % ["several threads" if on else "one thread", _hash, RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)])
		get_tree().quit()
