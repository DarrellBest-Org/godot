extends Node3D
## More reflection probes than the atlas has room for: the one out of view the longest gives its place away, and with
## all of them in view the last one goes without. Neither may log an error, or crash.

const ROOM := 2
const APART := 20.0


class ErrorCounter extends Logger:
	var count := 0

	func _log_error(_function: String, _file: String, _line: int, _code: String, _rationale: String, _editor_notify: bool,
			error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
		if error_type != ERROR_TYPE_WARNING:
			count += 1


var _errors := ErrorCounter.new()
var _view := SubViewport.new()
var _camera := Camera3D.new()
var _faults := 0


func _ready() -> void:
	OS.add_logger(_errors)
	# A world reads its room when it is made.
	ProjectSettings.set_setting("rendering/reflections/reflection_atlas/reflection_count", ROOM)
	_view.own_world_3d = true
	_view.world_3d = World3D.new()
	_view.size = Vector2i(128, 128)
	_view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(_view)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR # Without it, Compatibility draws a mirror black.
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	_camera.environment = environment
	_camera.fov = 40
	_camera.far = 500
	_view.add_child(_camera)
	for i in ROOM + 1:
		_mirror_and_lamp(i * APART)

	for i in ROOM + 1:
		await _look_at_one(i)
	await _look_at_one(0) # Its place was taken, so it has to get one again.
	_camera.position = Vector3(APART * ROOM / 2.0, 0, 100)
	for frame in 60:
		await get_tree().process_frame
	if _errors.count > 0:
		_fault("%d errors" % _errors.count)
	print("OK" if _faults == 0 else "FAIL")
	get_tree().quit(_faults)


## A mirror ball that has nothing but its probe to show, and a lamp behind the camera.
func _mirror_and_lamp(x: float) -> void:
	var ball := MeshInstance3D.new()
	ball.mesh = SphereMesh.new()
	var mirror := StandardMaterial3D.new()
	mirror.metallic = 1.0
	mirror.roughness = 0.0
	ball.material_override = mirror
	ball.position.x = x
	_view.add_child(ball)
	var lamp := MeshInstance3D.new()
	lamp.mesh = BoxMesh.new()
	lamp.scale = Vector3(12, 12, 0.1)
	var light := StandardMaterial3D.new()
	light.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	lamp.material_override = light
	lamp.position = Vector3(x, 0, 6)
	_view.add_child(lamp)
	var probe := ReflectionProbe.new()
	probe.size = Vector3(4, 4, 4)
	probe.max_distance = 15
	probe.position.x = x
	_view.add_child(probe)


func _look_at_one(i: int) -> void:
	_camera.position = Vector3(i * APART, 0, 4)
	for frame in 30:
		await get_tree().process_frame
	var seen := _view.get_texture().get_image().get_pixel(64, 64).get_luminance()
	if seen < 0.3:
		_fault("ball %d shows no reflection (%.2f)" % [i, seen])


func _fault(text: String) -> void:
	_faults += 1
	print("FAIL: ", text)
