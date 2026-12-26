extends Node3D
# Things that share a mesh and a material are drawn at once: each must still keep its own SHADOW_CASTING_SETTING_DOUBLE_SIDED.

const SHEETS := 12
const SETTLE := 6

var _sheets: Array[MeshInstance3D] = []


func _ready() -> void:
	# Lit from their backs, so that a sheet has a shadow only with both sides drawn.
	for i: int in SHEETS:
		var sheet := MeshInstance3D.new()
		sheet.position = Vector3((i % 6) * 0.8 - 2.0, 0.6, (i / 6) * 1.2)
		sheet.rotation.x = PI
		sheet.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_DOUBLE_SIDED if i % 3 == 1 else GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		add_child(sheet)
		_sheets.append(sheet)
	var ground := MeshInstance3D.new()
	ground.mesh = _plane(12)
	add_child(ground)
	var camera := Camera3D.new()
	camera.fov = 35.0
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 6, 5), Vector3(0, 0.6, 0.6))
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-1.2, 0.3, 0)
	sun.directional_shadow_max_distance = 30.0
	sun.shadow_enabled = true
	add_child(sun)

	var shared := _plane(0.5)
	for sheet: MeshInstance3D in _sheets:
		sheet.mesh = shared
	var together := await _picture("together")
	for sheet: MeshInstance3D in _sheets:
		sheet.mesh = _plane(0.5)
	var apart := await _picture("apart")
	for sheet: MeshInstance3D in _sheets:
		sheet.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	var none := await _picture("none")

	var wrong := _differs(together, apart)
	var shadows := _differs(apart, none)
	var good := wrong < 0.0001 and shadows > 0.002
	print("%s: sheets that share a mesh differ by %.5f from sheets that do not; their shadows change the picture by %.5f" % ["OK" if good else "FAIL", wrong, shadows])
	get_tree().quit(0 if good else 1)


func _plane(size: float) -> PlaneMesh:
	var plane := PlaneMesh.new()
	plane.size = Vector2(size, size)
	return plane


func _picture(tag: String) -> Image:
	for i: int in SETTLE:
		await RenderingServer.frame_post_draw
	var picture := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		picture.save_png("%s/double_sided_%s.png" % [OS.get_environment("SHOTS"), tag])
	return picture


func _differs(a: Image, b: Image) -> float:
	var sum := 0.0
	for y: int in a.get_height():
		for x: int in a.get_width():
			sum += absf(a.get_pixel(x, y).get_luminance() - b.get_pixel(x, y).get_luminance())
	return sum / (a.get_width() * a.get_height())
