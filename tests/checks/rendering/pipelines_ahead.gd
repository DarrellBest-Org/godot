extends Node3D
# What a loading screen does: the 3D scene is not drawn while its pipelines are built. The engine must ask for them all the same and count
# down to 0, without a frame that waits for them. Then the first drawn frame needs no more than the scene drawn from the start would.

const KINDS := 12
const SHADER := "shader_type spatial;
uniform sampler2D paint;
void fragment() {
	vec3 sum = vec3(0.0);
	for (int i = 0; i < %d; i++) { sum += textureLod(paint, UV * float(i + 1), 0.0).rgb * sin(UV.x * %d.0 + float(i)); }
	ALBEDO = abs(sum) * 0.1;
	ROUGHNESS = 0.5;
}"

const PENDING := RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_PENDING


func _ready() -> void:
	var camera := Camera3D.new()
	camera.position.z = 8
	add_child(camera)
	var lamp := DirectionalLight3D.new()
	lamp.shadow_enabled = true
	lamp.rotation = Vector3(-0.6, 0.5, 0)
	add_child(lamp)
	# Which effects the pipelines are for is known once a frame was drawn. Nothing is in view yet.
	await _frames(3)
	get_viewport().disable_3d = true
	await _frames(2)

	var asked_before := _asked()
	for i: int in KINDS:
		var shader := Shader.new()
		shader.code = SHADER % [i % 3 + 1, i + 1]
		var material := ShaderMaterial.new()
		material.shader = shader
		var box := MeshInstance3D.new()
		box.mesh = BoxMesh.new()
		box.material_override = material
		box.position = Vector3(i % 4 * 2 - 3, i / 4 * 2 - 2, 0)
		add_child(box)
	await _frames(1)
	var most := 0
	var longest := 0
	var frames := 0
	var clock := Time.get_ticks_usec()
	var start := clock
	while frames < 5 or RenderingServer.get_rendering_info(PENDING) > 0:
		most = maxi(most, RenderingServer.get_rendering_info(PENDING))
		await _frames(1)
		frames += 1
		longest = maxi(longest, Time.get_ticks_usec() - clock)
		clock = Time.get_ticks_usec()
	var asked := _asked()
	var building := Time.get_ticks_usec() - start
	print("%d pipelines asked for while nothing was drawn, %d of them needed. Built in %d ms, %d frames, longest %d ms" % [asked - asked_before, most, building / 1000, frames, longest / 1000])

	get_viewport().disable_3d = false
	clock = Time.get_ticks_usec()
	await _frames(1)
	var first := Time.get_ticks_usec() - clock
	var needed := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW)
	await _frames(5)
	needed = RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW) - needed
	print("first drawn frame: %d ms, %d pipelines more, %d of them while drawing" % [first / 1000, _asked() - asked, needed])

	var good := most >= KINDS and _asked() == asked and RenderingServer.get_rendering_info(PENDING) == 0
	print("OK" if good else "FAIL")
	get_tree().quit(0 if good else 1)


func _frames(count: int) -> void:
	for i: int in count:
		await RenderingServer.frame_post_draw


func _asked() -> int:
	var sum := 0
	for kind: int in [RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_MESH, RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_SURFACE, RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_DRAW]:
		sum += RenderingServer.get_rendering_info(kind)
	return sum
