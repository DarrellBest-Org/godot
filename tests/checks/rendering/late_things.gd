extends Node3D
# RenderingServer.INSTANCE_FLAG_DRAW_WHEN_COMPILED: things seen for the first time don't hold up the picture, and are all there in the end.
# Each run makes shaders no driver has stored. WAIT=1 leaves the flag off, to compare.

const KINDS := 12
const LIMIT_MS := 60000
const SHADER := "shader_type spatial;
render_mode unshaded;
uniform sampler2D paint : hint_default_black;
void vertex() { VERTEX.y += %f; }
void fragment() {
	vec3 sum = vec3(0.0);
	for (int i = 0; i < 40; i++) { sum += textureLod(paint, UV * float(i + 1), 0.0).rgb * sin(UV.x * %f + float(i)); }
	ALBEDO = vec3(1.0, 0.0, 0.0) + abs(sum);
}"
const PENDING := RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_PENDING
const IN_DRAW := RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW


func _ready() -> void:
	var wait := OS.get_environment("WAIT") == "1"
	var camera := Camera3D.new()
	camera.position.z = 8
	add_child(camera)
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.rotation = Vector3(-0.6, 0.5, 0)
	add_child(sun)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	add_child(world)
	await _frames(10)
	while RenderingServer.get_rendering_info(PENDING) > 0:
		await _frames(1)

	var mesh := BoxMesh.new()
	var salt := randf()
	var boxes: Array[MeshInstance3D] = []
	for i: int in KINDS:
		var shader := Shader.new()
		shader.code = SHADER % [salt * 0.001, salt + i]
		shader.get_rid()
		var material := ShaderMaterial.new()
		material.shader = shader
		var box := MeshInstance3D.new()
		box.mesh = mesh
		box.material_override = material
		box.position = Vector3(i % 4 * 2 - 3, i / 4 * 2 - 2, 0)
		if not wait:
			RenderingServer.instance_geometry_set_flag(box.get_instance(), RenderingServer.INSTANCE_FLAG_DRAW_WHEN_COMPILED, true)
		boxes.append(box)
	var in_draw := RenderingServer.get_rendering_info(IN_DRAW)
	for box: MeshInstance3D in boxes:
		add_child(box)

	var start := Time.get_ticks_msec()
	var clock := Time.get_ticks_usec()
	var longest := 0
	var frames := 0
	var seen_first := -1
	var seen := 0
	while seen < KINDS and Time.get_ticks_msec() - start < LIMIT_MS:
		await _frames(1)
		longest = maxi(longest, Time.get_ticks_usec() - clock)
		frames += 1
		seen = _count(camera, boxes)
		if seen_first < 0:
			seen_first = seen
		clock = Time.get_ticks_usec()
	in_draw = RenderingServer.get_rendering_info(IN_DRAW) - in_draw
	print("%d of %d in the first picture, %d after %d ms and %d frames, the longest %d ms, %d pipelines asked for while drawing" % [seen_first, KINDS, seen, Time.get_ticks_msec() - start, frames, longest / 1000, in_draw])

	# Once drawn, a thing stays, also when it is moved or gets another mesh layout to share.
	var stays := true
	for i: int in 10:
		for box: MeshInstance3D in boxes:
			box.position.x += 0.01
		await _frames(1)
		stays = stays and _count(camera, boxes) == KINDS
	print("moving: ", "all there" if stays else "SOMETHING MISSING")
	var good := seen == KINDS and stays and (wait or (seen_first < KINDS and frames > 3))
	print("OK" if good else "FAIL")
	get_tree().quit(0 if good else 1)


func _count(camera: Camera3D, boxes: Array[MeshInstance3D]) -> int:
	var picture := get_viewport().get_texture().get_image()
	var count := 0
	for box: MeshInstance3D in boxes:
		var at := camera.unproject_position(box.global_position + Vector3(0, 0, 0.5))
		if picture.get_pixelv(Vector2i(at)).r > 0.5:
			count += 1
	return count


func _frames(count: int) -> void:
	for i: int in count:
		await RenderingServer.frame_post_draw
