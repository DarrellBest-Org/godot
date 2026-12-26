extends Node3D
# Where directional shadow splits blend, only the last tenth of each split may look up the next one: everywhere else the
# picture has to be the same as without blending. Prints OK, or FAIL and how many rows differ.

const SPLITS: Array[float] = [10.0, 25.0, 60.0]
const REACH := 150.0
const EYE_M := 6.0
const SETTLE := 8

var _sun := DirectionalLight3D.new()
var _camera := Camera3D.new()


func _ready() -> void:
	_box(Vector3(400, 1, 400), Vector3(0, -0.5, 0))
	for z in range(2, 75):
		for x in range(-6, 7):
			_box(Vector3(0.25, 1.0 + z * 0.03, 0.25), Vector3(x * (0.6 + z * 0.12), 0.5, -z * 2.0))
	_sun.rotation_degrees = Vector3(-40, 60, 0)
	_sun.shadow_enabled = true
	_sun.light_angular_distance = 0.5
	_sun.directional_shadow_max_distance = REACH
	_sun.directional_shadow_split_1 = SPLITS[0] / REACH
	_sun.directional_shadow_split_2 = SPLITS[1] / REACH
	_sun.directional_shadow_split_3 = SPLITS[2] / REACH
	add_child(_sun)
	_camera.position.y = EYE_M
	_camera.rotation_degrees.x = -20
	add_child(_camera)

	var plain := await _picture(false)
	var blended := await _picture(true)
	if OS.has_environment("SHOTS"):
		plain.save_png(OS.get_environment("SHOTS").path_join("plain.png"))
		blended.save_png(OS.get_environment("SHOTS").path_join("blended.png"))
	var outside := 0.0
	var inside := 0.0
	var outside_rows := 0
	var inside_rows := 0
	for y in range(plain.get_height()):
		# Only the ground's rows: how far along the view the ground is there.
		var ray := _camera.project_ray_normal(Vector2(0.5 * plain.get_width(), y + 0.5))
		if ray.y > -0.02:
			continue
		var depth := (ray * (EYE_M / -ray.y)).dot(-_camera.global_basis.z)
		var differs := 0.0
		for x in range(0, plain.get_width(), 2):
			differs += absf(plain.get_pixel(x, y).get_luminance() - blended.get_pixel(x, y).get_luminance())
		differs /= plain.get_width() * 0.5
		if SPLITS.any(func(split: float) -> bool: return depth > split * 0.88 and depth < split * 1.02):
			inside += differs
			inside_rows += 1
		elif SPLITS.all(func(split: float) -> bool: return depth < split * 0.8 or depth > split * 1.02) and depth < REACH * 0.75:
			outside += differs
			outside_rows += 1
	outside /= outside_rows
	inside /= inside_rows
	var good := outside < 0.002 and inside > outside
	print("%s: differs by %.5f where splits meet, %.5f elsewhere" % ["OK" if good else "FAIL", inside, outside])
	get_tree().quit(0 if good else 1)


func _picture(blend: bool) -> Image:
	_sun.directional_shadow_blend_splits = blend
	for i in range(SETTLE):
		await RenderingServer.frame_post_draw
	return get_viewport().get_texture().get_image()


func _box(size: Vector3, at: Vector3) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size
	var box := MeshInstance3D.new()
	box.mesh = mesh
	box.position = at
	add_child(box)
