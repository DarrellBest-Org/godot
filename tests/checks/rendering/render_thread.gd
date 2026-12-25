extends Node3D

# Changes and drops everything that a frame may be drawing at that moment, from the main thread and from others.
# With `--render-thread separate` nothing of it may crash, print an error or be lost.

const SECONDS := 20.0

const HOLED := "shader_type spatial;
uniform sampler2D picture : source_color;
uniform float cut = 0.3;
instance uniform vec4 tint : source_color = vec4(1.0);
void fragment() {
	ALBEDO = texture(picture, UV).rgb * tint.rgb;
	if (fract(UV.x * 4.0) < cut) discard;
}"


class Tint extends CompositorEffect:
	static var calls := 0
	static var dropped := 0
	var _keep := PackedByteArray()

	func _init() -> void:
		effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
		_keep.resize(4096)

	func _render_callback(_type: int, data: RenderData) -> void:
		var buffers: RenderSceneBuffersRD = data.get_render_scene_buffers()
		OS.delay_usec(300) # Long enough for the main thread to drop this effect while it draws.
		if buffers and buffers.get_color_layer(0).is_valid() and _keep.size() == 4096:
			calls += 1

	func _notification(what: int) -> void:
		if what == NOTIFICATION_PREDELETE:
			dropped += 1


var _camera := Camera3D.new()
var _things: Array[Node3D] = []
var _shader := Shader.new()
var _threads: Array[Thread] = []
var _made: Array[Mesh] = []
var _made_lock := Mutex.new()
var _stop := false
var _frame := 0
var _resizes := 0
var _pictures := 0
var _started := 0
var _soft := {}


func _ready() -> void:
	seed(7)
	_shader.code = HOLED
	_camera.position = Vector3(0, 6, 14)
	_camera.look_at_from_position(_camera.position, Vector3.ZERO)
	_camera.compositor = Compositor.new()
	add_child(_camera)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	sun.shadow_enabled = true
	add_child(sun)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_SKY
	world.environment.sky = Sky.new()
	world.environment.sky.sky_material = ProceduralSkyMaterial.new()
	world.environment.sdfgi_enabled = OS.get_environment("SDFGI") != "0"
	world.environment.glow_enabled = true
	add_child(world)
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	(ground.mesh as PlaneMesh).size = Vector2(40, 40)
	add_child(ground)
	add_child(GPUParticlesCollisionHeightField3D.new())
	_soft = _skeleton()
	for i: int in 2:
		var thread := Thread.new()
		thread.start(_make_meshes.bind(i))
		_threads.push_back(thread)
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	_started = Time.get_ticks_msec()


func _skeleton() -> Dictionary:
	var skeleton := Skeleton3D.new()
	skeleton.add_bone("a")
	skeleton.add_bone("b")
	skeleton.set_bone_parent(1, 0)
	add_child(skeleton)
	var arrays := BoxMesh.new().get_mesh_arrays()
	var count: int = (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	for i: int in count:
		bones.append_array([0, 1, 0, 0])
		weights.append_array([0.5, 0.5, 0.0, 0.0])
	arrays[Mesh.ARRAY_BONES] = bones
	arrays[Mesh.ARRAY_WEIGHTS] = weights
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var body := MeshInstance3D.new()
	body.mesh = mesh
	skeleton.add_child(body)
	body.skin = skeleton.create_skin_from_rest_transforms()
	body.skeleton = NodePath("..")
	return { "skeleton": skeleton, "body": body }


func _picture(p_shade: float) -> ImageTexture:
	var image := Image.create_empty(64, 64, true, Image.FORMAT_RGBA8)
	image.fill(Color(p_shade, 0.6, 1.0 - p_shade))
	return ImageTexture.create_from_image(image)


# As a game that builds its streets on other threads.
func _make_meshes(p_index: int) -> void:
	var made := 0
	while not _stop:
		var mesh := ArrayMesh.new()
		var box := BoxMesh.new()
		box.size = Vector3.ONE * (0.5 + 0.1 * (made % 5))
		box.subdivide_width = made % 7
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, box.get_mesh_arrays())
		var material := ShaderMaterial.new()
		material.shader = _shader
		material.set_shader_parameter("picture", _picture(fmod(made * 0.1 + p_index, 1.0)))
		mesh.surface_set_material(0, material)
		_made_lock.lock()
		if _made.size() < 40:
			_made.push_back(mesh)
		_made_lock.unlock()
		made += 1
		OS.delay_usec(500)


func _process(_delta: float) -> void:
	_frame += 1
	var angle := _frame * 0.02
	_camera.look_at_from_position(Vector3(sin(angle) * 14, 6, cos(angle) * 14), Vector3.ZERO)

	# Things come and go.
	_made_lock.lock()
	var fresh := _made.duplicate()
	_made.clear()
	_made_lock.unlock()
	for mesh: Mesh in fresh:
		var node: Node3D
		if _things.size() % 5 == 4:
			var many := MultiMesh.new()
			many.transform_format = MultiMesh.TRANSFORM_3D
			many.mesh = mesh
			many.instance_count = 16
			for i: int in 16:
				many.set_instance_transform(i, Transform3D(Basis(), Vector3(i % 4, 0, i / 4.0)))
			node = MultiMeshInstance3D.new()
			(node as MultiMeshInstance3D).multimesh = many
		else:
			node = MeshInstance3D.new()
			(node as MeshInstance3D).mesh = mesh
			(node as MeshInstance3D).set_instance_shader_parameter("tint", Color(randf(), randf(), randf()))
		node.position = Vector3(randf_range(-9, 9), randf_range(0, 3), randf_range(-9, 9))
		add_child(node)
		_things.push_back(node)
	while _things.size() > 120:
		_things.pop_at(randi() % _things.size()).queue_free()
	for thing: Node3D in _things:
		thing.rotate_y(0.05)
	if not _things.is_empty():
		var changed := _things[randi() % _things.size()] as MeshInstance3D
		if changed:
			(changed.mesh.surface_get_material(0) as ShaderMaterial).set_shader_parameter("picture", _picture(randf()))
			changed.set_instance_shader_parameter("tint", Color(randf(), randf(), randf()))
			changed.visible = randf() > 0.2
	if _frame % 40 == 0:
		_shader.code = HOLED.replace("0.3", str(0.2 + 0.01 * (_frame / 40 % 9)))

	# A new effect drops the last one, maybe while it draws.
	if _frame % 3 == 0:
		_camera.compositor.compositor_effects = [Tint.new()]

	var skeleton: Skeleton3D = _soft.skeleton
	skeleton.set_bone_pose_rotation(1, Quaternion(Vector3.UP, sin(angle)))

	if _frame % 7 == 0:
		var lamp := OmniLight3D.new()
		lamp.shadow_enabled = true
		lamp.position = Vector3(randf_range(-6, 6), 3, randf_range(-6, 6))
		add_child(lamp)
		get_tree().create_timer(0.3).timeout.connect(lamp.queue_free)
	if _frame % 11 == 0:
		var drops := GPUParticles3D.new()
		drops.amount = 200
		drops.process_material = ParticleProcessMaterial.new()
		drops.draw_pass_1 = QuadMesh.new()
		drops.position.y = 5
		add_child(drops)
		get_tree().create_timer(0.5).timeout.connect(drops.queue_free)
	if _frame % 13 == 0:
		var probe := ReflectionProbe.new()
		probe.size = Vector3(20, 10, 20)
		add_child(probe)
		get_tree().create_timer(0.6).timeout.connect(probe.queue_free)

	# What a player changes in the settings.
	if _frame % 17 == 0:
		get_viewport().msaa_3d = (randi() % 2) as Viewport.MSAA
		get_viewport().use_taa = randf() > 0.5
		get_viewport().scaling_3d_scale = [1.0, 0.77, 0.5].pick_random()
	if _frame % 19 == 0:
		get_window().size = Vector2i(randi_range(200, 420), randi_range(150, 300))
		_resizes += 1
	if _frame % 23 == 0:
		DisplayServer.window_set_vsync_mode([DisplayServer.VSYNC_DISABLED, DisplayServer.VSYNC_ENABLED].pick_random())
	if _frame % 29 == 0:
		var part := SubViewport.new()
		part.size = Vector2i(96, 64)
		part.own_world_3d = randf() > 0.5
		part.add_child(Camera3D.new())
		add_child(part)
		get_tree().create_timer(0.4).timeout.connect(func() -> void:
			if part.get_texture().get_image():
				_pictures += 1
			part.queue_free())
	if _frame % 31 == 0 and get_viewport().get_texture().get_image():
		_pictures += 1
	RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid())
	RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)

	var seconds := SECONDS if OS.get_environment("SECONDS").is_empty() else OS.get_environment("SECONDS").to_float()
	if (Time.get_ticks_msec() - _started) / 1000.0 >= seconds:
		_finish()


func _finish() -> void:
	set_process(false)
	_stop = true
	for thread: Thread in _threads:
		thread.wait_to_finish()
	var good := Tint.calls > _frame / 4 and _pictures > 0
	print("%s: %d frames, %d effects drawn, %d dropped, %d window sizes, %d pictures read back" % ["OK" if good else "FAIL", _frame, Tint.calls, Tint.dropped, _resizes, _pictures])
	get_tree().quit(0 if good else 1) # With everything still there: closing is part of the test.
