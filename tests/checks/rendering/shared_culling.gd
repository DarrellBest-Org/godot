extends Node3D
# The same things are in the picture, and cast a shadow, whether one thread looks through the scene or several do. Then how long a
# frame's preparation takes with every processor busy. Prints OK, or FAIL and what was wrong. SHOTS=<folder> keeps the pictures.

const SETTLE := 12
const MEASURED := 200
const FILLER := 40000 # Far above rendering/limits/spatial_indexer/threaded_cull_minimum_instances.

var _filler := Node3D.new()
var _busy := true


func _ready() -> void:
	var surroundings := WorldEnvironment.new()
	surroundings.environment = Environment.new()
	surroundings.environment.background_mode = Environment.BG_COLOR
	surroundings.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	surroundings.environment.ambient_light_color = Color.DIM_GRAY
	add_child(surroundings)
	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.rotation_degrees = Vector3(-50, 30, 0)
	sun.shadow_caster_mask = 0xFFFFFFFF & ~4
	add_child(sun)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 9, 14), Vector3(0, 0, -4))
	_build_things()

	var alone := await _picture("alone")
	_build_filler()
	var shared := await _picture("shared")
	var differs: float = alone.compute_image_metrics(shared, false).max

	var view := get_viewport().get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(view, true)
	var free := await _preparation(view)
	var threads: Array[Thread] = []
	for i in range(OS.get_processor_count()):
		threads.append(Thread.new())
		threads[i].start(_keep_busy)
	var beside := await _preparation(view)
	_busy = false
	for thread in threads:
		thread.wait_to_finish()
	print("%s: the picture differs by %d of 255 at most, preparing %d things takes %.2f ms, with every processor busy %.2f ms" % ["OK" if differs == 0.0 else "FAIL", differs, FILLER, free, beside])
	get_tree().quit(0 if differs == 0.0 else 1)


# Every way for a thing to be in the picture, in the shadow, in both or in neither.
func _build_things() -> void:
	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	ground.mesh.size = Vector2(60, 60)
	add_child(ground)
	var box := BoxMesh.new()
	for i in range(120):
		var thing := MeshInstance3D.new()
		thing.mesh = box
		thing.position = Vector3((i % 15 - 7) * 1.6, 1.2, -(i / 15) * 2.4)
		thing.cast_shadow = i % 4 as GeometryInstance3D.ShadowCastingSetting
		match i / 4 % 5:
			1:
				thing.visibility_range_end = 15.0
			2:
				thing.visibility_range_begin = 15.0
			3:
				thing.layers = 4 # Casts no shadow under this sun.
			4:
				thing.layers = 2
		add_child(thing)


# Behind the camera, where they neither show nor cast a shadow into the picture.
func _build_filler() -> void:
	var box := BoxMesh.new()
	for i in range(FILLER):
		var thing := MeshInstance3D.new()
		thing.mesh = box
		thing.position = Vector3((i % 200 - 100) * 2.0, 0.0, 400.0 + i / 200 * 2.0)
		_filler.add_child(thing)
	add_child(_filler)


func _keep_busy() -> void:
	var sum := 0.0
	while _busy:
		sum += sin(sum)


# Milliseconds the processor takes to prepare the view, in the middle one of the frames.
func _preparation(view: RID) -> float:
	var times := PackedFloat64Array()
	for i in range(MEASURED):
		await RenderingServer.frame_post_draw
		times.append(RenderingServer.viewport_get_measured_render_time_cpu(view))
	times.sort()
	return times[MEASURED / 2]


func _picture(title: String) -> Image:
	for i in range(SETTLE):
		await RenderingServer.frame_post_draw
	var picture := get_viewport().get_texture().get_image()
	if OS.has_environment("SHOTS"):
		picture.save_png(OS.get_environment("SHOTS").path_join(title + ".png"))
	return picture
