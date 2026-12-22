extends SceneTree
## Renders AaaAutoExposure's test scene through a sequence of stages and saves a frame per stage, for
## tests/test_exposure.py to measure:
##
##     godot --path game --script res://addons/aaa_render/exposure_check.gd -- <out dir> [threshold]
##
## (Needs a renderer.) An orthographic camera looks at a large unshaded wall of known linear brightness (linear
## tonemap, exposure 1), so the wall's pixel value over its linear value is the exposure the effect applied. A
## "window" (50x the wall, 12 % of the frame, off-centre) can be shown. The effect's key is log2(0.18): a 0.18 wall
## needs no correction. Stages (file names): mid (0.18 wall), window (0.18 wall + window), dark (0.045 wall: 2
## stops under, clamped to +1.5), step_1 (the wall back to 0.18 without moving: one frame later, part way),
## step_settled (6 s later), jump (the wall at 0.045 and the camera moved 5 m in the same frame: snapped),
## held (hold on, the wall back at 0.18 and the camera jumped: the exposure stays at +1.5), released (hold off and
## a jump: snapped back to 0), held_before and held_resized (held at +1.5 on the mid wall, before and after a resize),
## easing_resized (not held, resized while easing slowly from +1.5), stock_mid and stock_window (Godot's own auto exposure on the same two scenes, no
## effect). The effect's readout() is taken at most of them and, with no picture, at held_msaa and held_scaled (as
## held_resized), stopped_start and stopped_end (2 s apart at Engine.time_scale 0) and held_first (held from its first
## frame). Prints "BUILD EXPOSURE {json}" with the stages, the readouts, the wall values and how many render targets
## an effect still keeps state for after six viewports were freed.
##
## With "threshold" it runs the doorway check instead, on an effect with the default speed, clamps and snap
## distance: the wall is dark (THRESHOLD_STOPS under the key) left of x = 0 and lit (as far over it) right of it, and
## the camera, whose view is 10 m wide, walks from x = -10 to 10 in WALK frames and stays there for SETTLE. Every
## frame adds a random offset of up to JITTER metres, so it also steps backwards, but no step reaches snap_distance.
## Then it walks back and hovers: HOVER frames alternating between x = -HOVER_REACH and HOVER_REACH. Each frame's
## camera, game time step (the clock the effect uses), readout and the brightness of the picture's centre pixel are
## recorded. Prints "BUILD THRESHOLD {json}".

const SIZE := 256
const MID := 0.18
const DARK := 0.045
const WINDOW := 9.0
## Threshold run. 1.2 stops stay inside the 1.5 stop clamps, so the target follows every jitter of the camera, and the
## lit side at +1.2 stops applied (the start of the ease) is still under white in the picture.
const THRESHOLD_STOPS := 1.2
## Corridor run: the real corridor and hall of the pool (see build_pool.gd): 6.2 stops under the key and at it, with the
## pool's clamp of 2.5 stops. The jump is 2.5 stops of exposure, and the lit wall is clipped white while the exposure
## is still at the dark side's +2.5, so the picture check skips frames where the centre pixel is white.
const CORRIDOR_DARK_STOPS := 6.2
const CORRIDOR_MAX_BRIGHTEN := 2.5
const WALK := 60
const SETTLE := 240
const RETURN := 14
const HOVER := 240
const JITTER := 0.7
const HOVER_REACH := 0.9

var _viewport: SubViewport
var _camera: Camera3D
var _world: WorldEnvironment
var _wall: MeshInstance3D
var _window: MeshInstance3D
var _out := ""
var _stages := []
var _readouts := {}
var _targets_kept := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() == 2 and args[1] == "threshold":
		quit(await _threshold(THRESHOLD_STOPS, THRESHOLD_STOPS, -1.0))
		return
	if args.size() == 2 and args[1] == "corridor":
		# The pool's corridor-to-hall jump: the corridor meters 6.2 stops under the key, the hall about at it, and the
		# pool's clamp (max_brighten 2.5) is the most the dark side can be brightened.
		quit(await _threshold(CORRIDOR_DARK_STOPS, 0.0, CORRIDOR_MAX_BRIGHTEN))
		return
	if args.size() != 1:
		push_error("usage: exposure_check.gd -- <out dir> [threshold|corridor]")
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


## Darkens the wall and jumps (the exposure snaps to +1.5), then puts the mid wall back (target 0) in the next frame.
func _snap_then_mid(effect: AaaAutoExposure, hold: bool) -> void:
	effect.hold = false
	_set_level(_wall, DARK)
	_camera.position.x = 5.0 - _camera.position.x
	await _frames(2)
	effect.hold = hold
	_set_level(_wall, MID)


## A resize, MSAA or 3D scale change makes the viewport drop its buffers; the exposure must not notice.
func _recreated_buffers(effect: AaaAutoExposure) -> void:
	await _snap_then_mid(effect, true)
	await _frames(2)
	await _save("held_before")
	await _read(effect, "held_before")
	_viewport.size = Vector2i(SIZE, SIZE) * 5 / 4
	await _frames(1)
	await _save("held_resized")
	await _read(effect, "held_resized")
	await _snap_then_mid(effect, true)
	_viewport.msaa_3d = Viewport.MSAA_4X
	await _read(effect, "held_msaa")
	await _snap_then_mid(effect, true)
	_viewport.scaling_3d_scale = 0.5
	await _read(effect, "held_scaled")
	_viewport.msaa_3d = Viewport.MSAA_DISABLED
	_viewport.scaling_3d_scale = 1.0
	# Not held, but easing so slowly that these few frames hardly move it.
	effect.speed = 0.1
	await _snap_then_mid(effect, false)
	_viewport.size = Vector2i(SIZE, SIZE)
	await _save("easing_resized")
	await _read(effect, "easing_resized")
	effect.speed = 1.0


## At Engine.time_scale 0 the game stands still, and so does the easing.
func _time_stopped(effect: AaaAutoExposure) -> void:
	await _snap_then_mid(effect, false)
	Engine.time_scale = 0.0
	await _read(effect, "stopped_start")
	await create_timer(2.0, true, false, true).timeout
	await _read(effect, "stopped_end")
	Engine.time_scale = 1.0


## A viewport on the same world with its own camera and `effect`; free it when done.
func _second_viewport(effect: AaaAutoExposure) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = Vector2i(64, 64)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.world_3d = _viewport.find_world_3d()
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 10.0
	camera.position = Vector3(0.0, 0.0, 10.0)
	camera.compositor = Compositor.new()
	camera.compositor.compositor_effects = [effect]
	viewport.add_child(camera)
	root.add_child(viewport)
	return viewport


## Held from its first frame there is nothing to keep yet: it meters once, then holds that.
func _held_first_frame() -> void:
	var effect := AaaAutoExposure.new()
	effect.key = log(MID) / log(2.0)
	effect.hold = true
	_set_level(_wall, DARK)
	var viewport := _second_viewport(effect)
	await _frames(2)
	_set_level(_wall, MID)
	await _read(effect, "held_first")
	viewport.free()


## One effect used by many short-lived viewports keeps state only for those that live.
func _freed_viewports() -> void:
	var effect := AaaAutoExposure.new()
	for i in 6:
		var viewport := _second_viewport(effect)
		await _frames(2)
		viewport.free()
		await _frames(2)
	_targets_kept = effect._last.size()


## The viewport, its environment (linear tonemap, exposure 1, black background) and the camera.
func _make_view() -> void:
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
	_camera = Camera3D.new()
	_camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	_camera.size = 10.0
	_camera.position = Vector3(0.0, 0.0, 10.0)
	_viewport.add_child(_camera)
	root.add_child(_viewport)


## The game time the effect adapts by (see AaaAutoExposure._render_callback), in seconds.
func _game_time() -> float:
	return (Engine.get_physics_frames() + Engine.get_physics_interpolation_fraction()) / Engine.physics_ticks_per_second


func _threshold(dark_stops: float, lit_stops: float, max_brighten: float) -> int:
	_make_view()
	# At most one physics tick a frame and no more than 60 frames a second: a frame steps the game by under two ticks
	# (1/30 s), however slowly it renders, so a software renderer eases in the same small steps as a real GPU.
	Engine.max_physics_steps_per_frame = 1
	Engine.max_fps = 60
	var dark := MID * pow(2.0, -dark_stops)
	var lit := MID * pow(2.0, lit_stops)
	for side in [[-30.0, dark], [30.0, lit]]:
		var half := _glowing(Vector3(60.0, 60.0, 0.2), Vector3(side[0], 0.0, -1.0))
		_set_level(half, side[1])
		_viewport.add_child(half)
	var effect := AaaAutoExposure.new()
	effect.key = log(MID) / log(2.0)
	if max_brighten >= 0.0:
		effect.max_brighten = max_brighten
	# What the exposure should be on each wall: the key over the wall, held to the clamps.
	var start := minf(dark_stops, effect.max_brighten)
	var end := clampf(-lit_stops, -effect.max_darken, effect.max_brighten)
	var compositor := Compositor.new()
	compositor.compositor_effects = [effect]
	_camera.compositor = compositor

	var random := RandomNumberGenerator.new()
	random.seed = 1
	var path: Array[float] = []
	for i in WALK + SETTLE:
		path.append(lerpf(-10.0, 10.0, minf(i / float(WALK), 1.0)) + random.randf_range(-JITTER, JITTER))
	for i in RETURN:
		path.append(lerpf(10.0, 0.0, (i + 1) / float(RETURN)))
	for i in HOVER:
		path.append(HOVER_REACH if i % 2 == 0 else -HOVER_REACH)

	_camera.position.x = path[0]
	await _frames(4)
	var frames := []
	var before := _game_time()
	for x in path:
		_camera.position.x = x
		var serial := effect.request_readout()
		await RenderingServer.frame_post_draw
		var now := _game_time()
		var readout := effect.readout()
		var centre := _viewport.get_texture().get_image().get_pixel(SIZE / 2, SIZE / 2)
		frames.append({"x": x, "seconds": now - before, "stops": readout.get("exposure_stops"),
			"target": readout.get("target_stops"), "fresh": int(readout.get("serial", 0)) == serial,
			"srgb": centre.g})
		before = now
	print("BUILD THRESHOLD " + JSON.stringify({"frames": frames, "walk": WALK, "settle": SETTLE, "hover": HOVER,
		"dark": dark, "lit": lit, "gap": start - end, "start": start, "end": end, "speed": effect.speed,
		"snap_distance": effect.snap_distance, "ticks_per_second": Engine.physics_ticks_per_second}))
	_viewport.queue_free()
	return 0


func _render(out_dir: String) -> int:
	_out = out_dir
	DirAccess.make_dir_recursive_absolute(out_dir)
	_make_view()
	_wall = _glowing(Vector3(60.0, 60.0, 0.2), Vector3(0.0, 0.0, -1.0))
	_viewport.add_child(_wall)
	# 3.5 x 3.5 m of a 10 x 10 m view (12 %), up and to the right, where the centre weighting is lower.
	_window = _glowing(Vector3(3.5, 3.5, 0.2), Vector3(2.75, 2.75, 0.0))
	_viewport.add_child(_window)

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

	await _recreated_buffers(effect)
	await _time_stopped(effect)
	await _held_first_frame()
	await _freed_viewports()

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

	print("BUILD EXPOSURE " + JSON.stringify({"stages": _stages, "readouts": _readouts, "targets_kept": _targets_kept,
		"mid": MID, "dark": DARK, "window": WINDOW}))
	_viewport.queue_free()
	return 0
