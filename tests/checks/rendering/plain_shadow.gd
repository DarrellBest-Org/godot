extends Node3D
# RenderingServer.INSTANCE_FLAG_PLAIN_SHADOW: a whole thing's shadow is the same with it, and a hole shows once it is off.

const CODE := "shader_type spatial; %s instance uniform bool hole; void fragment() { if (hole && length(UV - 0.5) < 0.3) discard; }"
const SETTLE := 6

var _walls: Array[MeshInstance3D] = []
var _whole: Array[MeshInstance3D] = [] # Never have a hole.


func _ready() -> void:
	# A closed box and a sheet lit from its back, which casts only with both sides drawn.
	_wall(BoxMesh.new(), "", Vector3(-1.5, 1.2, 0.0))
	_wall(PlaneMesh.new(), "render_mode cull_disabled;", Vector3(1.5, 1.2, 0.0))
	_walls[1].rotation.x = PI
	# A row that shares one mesh and material, a hole in every third: those drawn at once must not take the first one's shadow.
	var small := BoxMesh.new()
	small.size = Vector3.ONE * 0.45
	small.material = (_walls[0].mesh as BoxMesh).material
	for i: int in 9:
		var box := MeshInstance3D.new()
		box.mesh = small
		box.position = Vector3(i * 0.55 - 2.2, 0.6, 1.6)
		add_child(box)
		(_walls if i % 3 == 2 else _whole).append(box)
	var ground := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(12, 12)
	ground.mesh = plane
	add_child(ground)
	var camera := Camera3D.new()
	camera.fov = 35.0
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 6, 5), Vector3(0, 0.6, 0))

	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-1.2, 0.3, 0)
	sun.directional_shadow_max_distance = 30.0
	# Its shadow is kept until something in it changes.
	var lamp := SpotLight3D.new()
	lamp.position = Vector3(0.5, 6, 2)
	lamp.rotation = sun.rotation
	lamp.spot_range = 12.0
	lamp.light_energy = 20.0
	var good := true
	for light: Light3D in [sun, lamp]:
		light.shadow_enabled = true
		add_child(light)
		good = await _check(light.get_class()) and good
		remove_child(light)
		light.queue_free()
	get_tree().quit(0 if good else 1)


func _check(light: String) -> bool:
	_flag_whole(true)
	var whole := await _picture(light, false, false)
	var whole_plain := await _picture(light, false, true)
	var holed_plain := await _picture(light, true, true)
	var holed := await _picture(light, true, false, 1) # The first frame after the flag went must have the hole.
	var holed_later := await _picture(light, true, false)
	var same := _differs(whole, whole_plain)
	var ignored := _differs(holed_plain, holed)
	var late := _differs(holed, holed_later)
	_flag_whole(false)
	var beside := _differs(holed_later, await _picture(light, true, false, SETTLE, "none"))
	var good := same < 0.0005 and ignored > 0.002 and late < 0.0005 and beside < 0.0005
	print("%s %s: whole things differ by %.5f with the flag; a hole changes the shadow by %.5f once it is off, by %.5f in later frames, and by %.5f once the whole ones beside it have no flag either" % ["OK" if good else "FAIL", light, same, ignored, late, beside])
	return good


func _wall(mesh: PrimitiveMesh, mode: String, at: Vector3) -> void:
	var shader := Shader.new()
	shader.code = CODE % mode
	var material := ShaderMaterial.new()
	material.shader = shader
	mesh.material = material
	var wall := MeshInstance3D.new()
	wall.mesh = mesh
	wall.position = at
	add_child(wall)
	_walls.append(wall)


func _flag_whole(plain: bool) -> void:
	for box: MeshInstance3D in _whole:
		RenderingServer.instance_geometry_set_flag(box.get_instance(), RenderingServer.INSTANCE_FLAG_PLAIN_SHADOW, plain)


func _picture(light: String, hole: bool, plain: bool, frames: int = SETTLE, tag: String = "") -> Image:
	for wall: MeshInstance3D in _walls:
		wall.set_instance_shader_parameter("hole", hole)
		RenderingServer.instance_geometry_set_flag(wall.get_instance(), RenderingServer.INSTANCE_FLAG_PLAIN_SHADOW, plain)
	for i in range(frames):
		await RenderingServer.frame_post_draw
	var picture := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		picture.save_png("%s/plain_%s_%s_%s_%d%s.png" % [OS.get_environment("SHOTS"), light, hole, plain, frames, tag])
	return picture


func _differs(a: Image, b: Image) -> float:
	var sum := 0.0
	var count := 0
	for y in range(0, a.get_height(), 2):
		for x in range(0, a.get_width(), 2):
			sum += absf(a.get_pixel(x, y).get_luminance() - b.get_pixel(x, y).get_luminance())
			count += 1
	return sum / count
