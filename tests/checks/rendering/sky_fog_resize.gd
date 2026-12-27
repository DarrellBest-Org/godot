extends Node3D
# The sky keeps its brightness in the first frame after a viewport with volumetric fog changes its size, and after the fog
# is turned on. Prints OK, or FAIL and what was wrong. SHOTS=<folder> keeps the pictures.

const SIZE := Vector2i(320, 180)
const SETTLE := 12
const MOST := 6.0 # New fog has no frames behind it to blend with and differs by 3.
const SCALES: Array[float] = [0.667, 0.588, 1.0, 0.5, 1.0]

var _view := SubViewport.new()


func _ready() -> void:
	_view.size = SIZE
	_view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(_view)
	var sky := Sky.new()
	sky.sky_material = ProceduralSkyMaterial.new()
	var environment := Environment.new()
	environment.background_mode = Environment.BG_SKY
	environment.sky = sky
	environment.volumetric_fog_enabled = true
	environment.volumetric_fog_density = 0.001
	var surroundings := WorldEnvironment.new()
	surroundings.environment = environment
	_view.add_child(surroundings)
	var camera := Camera3D.new()
	camera.rotation_degrees.x = 40
	_view.add_child(camera)

	var problems := PackedStringArray()
	var most := 0.0
	var before := await _sky("settled", SETTLE)
	for scale in SCALES:
		_view.scaling_3d_scale = scale
		var first := await _sky("first_%.3f" % scale, 1)
		var later := await _sky("later_%.3f" % scale, SETTLE)
		var off := maxf(_differs(first, before), _differs(first, later))
		most = maxf(most, off)
		if off > MOST:
			problems.append("the first frame's sky is off by %d at scale %.3f" % [off, scale])
		before = later
	environment.volumetric_fog_enabled = false
	await _sky("fog_off", SETTLE)
	environment.volumetric_fog_enabled = true
	var fog_first := await _sky("fog_first", 1)
	var turned_on := _differs(fog_first, before)
	most = maxf(most, turned_on)
	if turned_on > MOST:
		problems.append("the sky is off by %d in the fog's first frame" % turned_on)
	print("%s: the sky's first frame differs by %d of 255 at most" % ["OK" if problems.is_empty() else "FAIL (%s)" % ", ".join(problems), most])
	get_tree().quit(0 if problems.is_empty() else 1)


func _sky(p_name: String, p_frames: int) -> Color:
	for i in range(p_frames):
		await RenderingServer.frame_post_draw
	var picture := _view.get_texture().get_image()
	var folder := OS.get_environment("SHOTS")
	if not folder.is_empty():
		picture.save_png(folder.path_join(p_name + ".png"))
	return picture.get_pixel(SIZE.x / 2, SIZE.y / 2)


func _differs(p_a: Color, p_b: Color) -> float:
	return maxf(absf(p_a.r - p_b.r), maxf(absf(p_a.g - p_b.g), absf(p_a.b - p_b.b))) * 255.0
