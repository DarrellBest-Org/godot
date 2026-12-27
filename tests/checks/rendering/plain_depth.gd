extends Node3D
# RenderingServer.INSTANCE_FLAG_PLAIN_DEPTH: whole things look the same with it, wherever the depth prepass takes its normals from, and a hole
# shows from the first frame without it. Prints OK, or FAIL and what was wrong. SHOTS=<folder> keeps the pictures.

const CODE := "shader_type spatial; instance uniform bool hole; void fragment() { if (hole && length(UV - 0.5) < 0.1) discard; ALBEDO = vec3(0.8, 0.3, 0.2); }"
const SETTING := "rendering/driver/depth_prepass/occlusion_normals"
const PLAIN_DEPTH := RenderingServer.INSTANCE_FLAG_PLAIN_DEPTH
const SETTLE := 12

var _boxes: Array[MeshInstance3D] = []


func _ready() -> void:
	var shader := Shader.new()
	shader.code = CODE
	var material := ShaderMaterial.new()
	material.shader = shader
	var box := BoxMesh.new()
	box.size = Vector3.ONE * 0.6
	box.material = material
	for i in range(24): # They share one mesh and material, so they are drawn at once, and stand in front of each other.
		var instance := MeshInstance3D.new()
		instance.mesh = box
		instance.position = Vector3(i % 6 * 0.7 - 1.75, 0, -(i / 6) * 0.9)
		add_child(instance)
		_boxes.append(instance)
	var surroundings := WorldEnvironment.new()
	surroundings.environment = Environment.new()
	surroundings.environment.background_mode = Environment.BG_COLOR
	surroundings.environment.background_color = Color.DARK_BLUE
	surroundings.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	surroundings.environment.ambient_light_color = Color.WHITE
	surroundings.environment.ssao_enabled = true
	add_child(surroundings)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0.3, 1.2, 2.2), Vector3(0, -0.2, -0.8))

	var problems := PackedStringArray()
	var most := 0.0
	for normals in range(3):
		ProjectSettings.set_setting(SETTING, normals)
		_flag(false)
		var whole := await _picture("whole_%d" % normals)
		_flag(true)
		var plain := await _picture("plain_%d" % normals)
		_hole(true, false)
		var hole := await _picture("hole_%d" % normals, 1)
		var hole_later := await _picture("hole_later_%d" % normals)
		_flag(false)
		var hole_alone := await _picture("hole_alone_%d" % normals)
		_hole(false, false)
		var differs := _differs(whole, plain)
		most = maxf(most, differs)
		if differs > 1.0:
			problems.append("whole boxes differ by %d with the flag, normals %d" % [differs, normals])
		if _differs(plain, hole) < 50.0:
			problems.append("no hole in the first frame without the flag, normals %d" % normals)
		if _differs(hole, hole_later) > 1.0 or _differs(hole_later, hole_alone) > 1.0:
			problems.append("the hole changes later, or with the flag of the boxes beside it, normals %d" % normals)
	print("%s: whole boxes differ by %d of 255 at most" % ["OK" if problems.is_empty() else "FAIL (%s)" % ", ".join(problems), most])
	get_tree().quit(0 if problems.is_empty() else 1)


func _flag(p_plain: bool) -> void:
	for box in _boxes:
		RenderingServer.instance_geometry_set_flag(box.get_instance(), PLAIN_DEPTH, p_plain and not box.get_instance_shader_parameter(&"hole"))


# In every fifth box.
func _hole(p_hole: bool, p_plain: bool) -> void:
	for i in range(0, _boxes.size(), 5):
		_boxes[i].set_instance_shader_parameter(&"hole", p_hole)
		RenderingServer.instance_geometry_set_flag(_boxes[i].get_instance(), PLAIN_DEPTH, p_plain)


func _picture(p_name: String, p_frames: int = SETTLE) -> Image:
	for i in range(p_frames):
		await RenderingServer.frame_post_draw
	var picture := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		picture.save_png(OS.get_environment("SHOTS").path_join("plain_depth_%s.png" % p_name))
	return picture


func _differs(p_a: Image, p_b: Image) -> float:
	return p_a.compute_image_metrics(p_b, false).max
