extends SceneTree
## Renders AaaAutoExposure's test scene through a sequence of stages and saves a frame per stage, for
## tests/test_exposure.py to measure:
##
##     godot --path game --script res://addons/aaa_render/exposure_check.gd -- <out dir>
##
## (Needs a renderer.) An orthographic camera looks at a large unshaded wall of known linear brightness (linear
## tonemap, exposure 1), so the wall's pixel value over its linear value is the exposure the effect applied. A
## "window" (50x the wall, 12 % of the frame, off-centre) can be shown. The effect's key is log2(0.18): a 0.18 wall
## needs no correction. Stages (file names): mid (0.18 wall), window (0.18 wall + window), dark (0.045 wall: 2
## stops under, clamped to +1.5), step_1 (the wall back to 0.18 without moving: one frame later, part way),
## step_settled (6 s later), jump (the wall at 0.045 and the camera moved 5 m in the same frame: snapped),
## held (hold on, the wall back at 0.18 and the camera jumped: the exposure stays at +1.5), released (hold off and
## a jump: snapped back to 0), stock_mid and stock_window (Godot's own auto exposure on the same two scenes, no
## effect). The effect's readout() is taken at mid, jump, held and released. Prints "BUILD EXPOSURE {json}" with
## the stages, the readouts and the wall values.

const SIZE := 256
const MID := 0.18
const DARK := 0.045
const WINDOW := 9.0

var _viewport: SubViewport
var _camera: Camera3D
var _world: WorldEnvironment
var _wall: MeshInstance3D
var _window: MeshInstance3D
var _out := ""
var _stages := []
var _readouts := {}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: exposure_check.gd -- <out dir>")
		quit(1)
		return
	quit(await _render(args[0]))


## An unshaded box of the given linear brightness (the shader's ALBEDO is linear, unlike a Color).
func _glowing(size: Vector3, at: Vector3) -> MeshInstance3D:
	var shader := Shader.new()
	shader.code = "shader_type spatial;\nrender_mode unshaded;\nuniform float level;\nvoid fragment() { ALBEDO = vec3(level); }\n"
	var material := ShaderMaterial.new()
	material.shader = shader
	var mesh := BoxMesh.new()
	mesh.size = size
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = at
	return instance


func _set_level(instance: MeshInstance3D, level: float) -> void:
	(instance.material_override as ShaderMaterial).set_shader_parameter(&"level", level)


func _save(stage: String) -> void:
	await RenderingServer.frame_post_draw
	_viewport.get_texture().get_image().save_png(_out.path_join(stage + ".png"))
	_stages.append(stage)


## The effect's readout as of a frame drawn after the request.
func _read(effect: AaaAutoExposure, stage: String) -> void:
	var serial := effect.request_readout()
	await _frames(3)
	_readouts[stage] = effect.readout()
	_readouts[stage]["fresh"] = int(_readouts[stage].get("serial", 0)) == serial


func _frames(count: int) -> void:
	for i in count:
		await RenderingServer.frame_post_draw


func _render(out_dir: String) -> int:
	_out = out_dir
	DirAccess.make_dir_recursive_absolute(out_dir)
	_viewport = SubViewport.new()
	_viewport.size = Vector2i(SIZE, SIZE)
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_viewport.own_world_3d = true
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	_world = WorldEnvironment.new()
	_world.environment = environment
	_viewport.add_child(_world)
	_wall = _glowing(Vector3(60.0, 60.0, 0.2), Vector3(0.0, 0.0, -1.0))
	_viewport.add_child(_wall)
	# 3.5 x 3.5 m of a 10 x 10 m view (12 %), up and to the right, where the centre weighting is lower.
	_window = _glowing(Vector3(3.5, 3.5, 0.2), Vector3(2.75, 2.75, 0.0))
	_viewport.add_child(_window)
	_camera = Camera3D.new()
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 10.0
	_camera.position = Vector3(0.0, 0.0, 10.0)
	_viewport.add_child(_camera)
	root.add_child(_viewport)

	var effect := AaaAutoExposure.new()
	effect.key = log(MID) / log(2.0)
	effect.max_brighten = 1.5
	effect.max_darken = 1.5
	effect.speed = 1.0  # slow, so one frame eases visibly even if a frame takes a second
	var compositor := Compositor.new()
	compositor.compositor_effects = [effect]
	_camera.compositor = compositor

	_set_level(_wall, MID)
	_set_level(_window, WINDOW)
	_window.visible = false
	await _frames(4)
	await _save("mid")
	await _read(effect, "mid")
	_window.visible = true
	_camera.position.x += 5.0  # a jump, so the window stage starts from a snapped meter
	await _frames(1)
	_camera.position.x -= 5.0
	await _frames(1)
	await _save("window")
	_window.visible = false
	_set_level(_wall, DARK)
	_camera.position.x += 5.0
	await _frames(1)
	await _save("dark")
	# Back to the mid wall without moving: the exposure eases from +1.5 toward 0.
	_set_level(_wall, MID)
	await _save("step_1")
	await create_timer(6.0).timeout
	await _save("step_settled")
	# A jump and a darker wall in the same frame: snapped to +1.5 at once.
	_set_level(_wall, DARK)
	_camera.position.x -= 5.0
	await _save("jump")
	await _read(effect, "jump")
	# Held: the mid wall again and a jump, which would snap to 0; the exposure stays at +1.5.
	effect.hold = true
	_set_level(_wall, MID)
	_camera.position.x += 5.0
	await _frames(2)
	await _save("held")
	await _read(effect, "held")
	# Released: the next jump snaps to the mid wall's 0.
	effect.hold = false
	_camera.position.x -= 5.0
	await _frames(1)
	await _save("released")
	await _read(effect, "released")

	# Godot's own auto exposure on the mid wall and on the mid wall with the window, no effect.
	_camera.compositor = null
	var stock := CameraAttributesPractical.new()
	stock.auto_exposure_enabled = true
	stock.auto_exposure_speed = 20.0
	_world.camera_attributes = stock
	_set_level(_wall, MID)
	await create_timer(1.5).timeout
	await _save("stock_mid")
	_window.visible = true
	await create_timer(1.5).timeout
	await _save("stock_window")

	print("BUILD EXPOSURE " + JSON.stringify({"stages": _stages, "readouts": _readouts, "mid": MID, "dark": DARK, "window": WINDOW}))
	_viewport.queue_free()
	return 0
