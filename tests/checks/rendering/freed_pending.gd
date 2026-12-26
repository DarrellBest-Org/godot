extends Node3D
# Frees things while their optimized pipelines are still queued. The count of pipelines that something needs must end at zero, not below.

const SHADER := "shader_type spatial;
uniform sampler2D paint;
void fragment() {
	vec3 sum = vec3(0.0);
	for (int i = 0; i < %d; i++) {
		sum += textureLod(paint, UV * float(i + 1), 0.0).rgb * sin(UV.x * %d.0 + float(i));
	}
	ALBEDO = abs(sum) * 0.1;
}"
const THINGS := 40


func _ready() -> void:
	var camera := Camera3D.new()
	camera.position.z = 8.0
	add_child(camera)
	var lamp := DirectionalLight3D.new()
	lamp.shadow_enabled = true
	add_child(lamp)

	var things := Node3D.new()
	add_child(things)
	for i: int in THINGS:
		var shader := Shader.new()
		shader.code = SHADER % [i % 3 + 1, i + 1]
		var material := ShaderMaterial.new()
		material.shader = shader
		var box := MeshInstance3D.new()
		box.mesh = BoxMesh.new()
		box.material_override = material
		box.position = Vector3(i % 8 * 1.2 - 4.0, floorf(i / 8.0) * 1.2 - 2.0, 0.0)
		things.add_child(box)

	for i: int in 2:
		await RenderingServer.frame_post_draw
	print("drawn: ", _pending(), " pipelines needed")
	things.free()

	for i: int in 60:
		await RenderingServer.frame_post_draw
	var left := _pending()
	print("all freed, 60 frames later: ", left)
	print("OK" if left == 0 else "FAIL")
	get_tree().quit(0 if left == 0 else 1)


func _pending() -> int:
	return RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_PIPELINE_COMPILATIONS_PENDING)
