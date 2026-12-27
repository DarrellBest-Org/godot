extends Node3D
# rendering/driver/depth_prepass/near_to_far: the same picture either way, and walls that hide each other cost the graphics card less.
# Prints OK, or FAIL and what was wrong. SHOTS=<folder> keeps the pictures.

const SETTING := "rendering/driver/depth_prepass/near_to_far"
const NORMALS := "rendering/driver/depth_prepass/occlusion_normals"
const SETTLE := 12
const MEASURED := 10
const WALLS := 20
# Slow on purpose, and part of the prepass: it writes the normal.
const SLOW := "shader_type spatial; uniform vec3 color; void fragment() { vec3 n = vec3(0.0); for (int i = 0; i < 60; i++) { n += sin(FRAGCOORD.xyx * float(i) + n); } NORMAL = normalize(NORMAL + n * 0.0001); ALBEDO = color; }"
const CUT := "shader_type spatial; void fragment() { if (length(fract(UV * 4.0) - 0.5) < 0.2) discard; ALBEDO = vec3(0.2, 0.7, 0.3); }"

# Its normal is not the mesh's, which shows in the occlusion.
const TILTED := "shader_type spatial; void fragment() { NORMAL = normalize(NORMAL + vec3(1.2, 0.0, 0.0)); ALBEDO = vec3(1.0, 0.1, 0.1); }"

var _walls := Node3D.new()
var _things := Node3D.new()


func _ready() -> void:
	_build_walls()
	_build_things()
	var surroundings := WorldEnvironment.new()
	surroundings.environment = Environment.new()
	surroundings.environment.background_mode = Environment.BG_COLOR
	surroundings.environment.background_color = Color.DARK_BLUE
	surroundings.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	surroundings.environment.ambient_light_color = Color.DIM_GRAY
	surroundings.environment.ssao_enabled = true
	add_child(surroundings)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0.3, 1.2, 3.2), Vector3(0, 0.2, -2))
	var view := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(view, true)

	var problems := PackedStringArray()
	var most := 0.0
	_walls.hide()
	for normals in range(3):
		ProjectSettings.set_setting(NORMALS, normals)
		var pictures: Array[Image] = []
		for near_first: bool in [false, true]:
			ProjectSettings.set_setting(SETTING, near_first)
			pictures.append(await _picture("things_%d_%s" % [normals, near_first]))
		most = maxf(most, pictures[0].compute_image_metrics(pictures[1], false).max)
	if most > 0.0:
		problems.append("the picture differs by %d" % most)

	ProjectSettings.set_setting(NORMALS, 0)
	_walls.show()
	_things.hide()
	var times := PackedFloat64Array()
	for near_first: bool in [false, true]:
		ProjectSettings.set_setting(SETTING, near_first)
		await _picture("walls_%s" % near_first)
		var sum := 0.0
		for i in range(MEASURED):
			await RenderingServer.frame_post_draw
			sum += RenderingServer.viewport_get_measured_render_time_gpu(view)
		times.append(sum / MEASURED)
	if times[1] > times[0] * 0.6:
		problems.append("no gain with %d walls behind each other" % WALLS)
	print("%s: the picture differs by %d of 255 at most, %d walls take %.1f ms, near to far %.1f ms" % ["OK" if problems.is_empty() else "FAIL (%s)" % ", ".join(problems), most, WALLS, times[0], times[1]])
	get_tree().quit(0 if problems.is_empty() else 1)


# Each has a material of its own, the farthest made first.
func _build_walls() -> void:
	add_child(_walls)
	var shader := Shader.new()
	shader.code = SLOW
	for i in range(WALLS):
		var wall := MeshInstance3D.new()
		wall.mesh = QuadMesh.new()
		wall.mesh.size = Vector2(12, 9)
		wall.mesh.material = ShaderMaterial.new()
		wall.mesh.material.shader = shader
		wall.mesh.material.set_shader_parameter("color", Color.from_hsv(float(i) / WALLS, 0.5, 0.8))
		wall.position.z = 0.5 - (WALLS - i) * 0.6
		_walls.add_child(wall)


# Shared and own meshes, a floor around the camera, holes, two surfaces in one plane, a MultiMesh and mirrored things, all in front of each other.
func _build_things() -> void:
	add_child(_things)
	var cut := ShaderMaterial.new()
	cut.shader = Shader.new()
	cut.shader.code = CUT
	var shared := BoxMesh.new()
	shared.size = Vector3.ONE * 0.6
	var floor_mesh := MeshInstance3D.new()
	floor_mesh.mesh = PlaneMesh.new()
	floor_mesh.mesh.size = Vector2(40, 40)
	floor_mesh.position.y = -0.4
	_things.add_child(floor_mesh)
	for i in range(60):
		var thing := MeshInstance3D.new()
		thing.mesh = shared
		if i % 3 == 1:
			thing.mesh = SphereMesh.new()
			thing.mesh.radius = 0.3
			thing.mesh.height = 0.6
		if i % 4 == 2:
			thing.material_override = cut
		if i % 5 == 3:
			thing.scale.x = -1.0
		thing.position = Vector3(i % 6 * 0.7 - 1.75, 0, -(9 - i / 6) * 0.9)
		_things.add_child(thing)
	# Two of the same shape in the same place: the render priority says which is seen. The box of the one behind makes it count as farther away.
	var tilted := ShaderMaterial.new()
	tilted.shader = Shader.new()
	tilted.shader.code = TILTED
	tilted.render_priority = 1
	for material: Material in [StandardMaterial3D.new(), tilted]:
		var panel := MeshInstance3D.new()
		panel.mesh = QuadMesh.new()
		panel.mesh.size = Vector2(5, 3)
		panel.material_override = material
		panel.position = Vector3(0, 1.5, -8.4)
		if material != tilted:
			panel.custom_aabb = AABB(Vector3(-40, -1.5, 0), Vector3(80, 3, 0))
		_things.add_child(panel)
	var many := MultiMeshInstance3D.new()
	many.multimesh = MultiMesh.new()
	many.multimesh.transform_format = MultiMesh.TRANSFORM_3D
	many.multimesh.mesh = shared
	many.multimesh.instance_count = 20
	for i in range(20):
		many.multimesh.set_instance_transform(i, Transform3D(Basis.IDENTITY, Vector3(i % 5 - 2.0, 0.8, -(i / 5) * 2.0)))
	_things.add_child(many)


func _picture(p_name: String) -> Image:
	for i in range(SETTLE):
		await RenderingServer.frame_post_draw
	var picture := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		picture.save_png(OS.get_environment("SHOTS").path_join("near_to_far_%s.png" % p_name))
	return picture
