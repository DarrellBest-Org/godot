extends Node
## The runtime test harness: an autoload that lets a command line or an agent drive a running game, look at
## what it rendered and measure it. It is game-agnostic. A scene opts in through groups:
##
## - `aaa_view`: Camera3D nodes, the fixed viewpoints (the node name is the stable file name: no two alike).
## - `aaa_route`: a node whose Node3D children are checkpoints (see route_runner.gd).
## - `aaa_camera_path`: camera paths for fly-throughs and trailers (see addons/aaa_cinematics/camera_path.gd).
## - `aaa_player`: the player body, with `look(yaw, pitch)` and `place(position, yaw_degrees)`.
## - `aaa_seam`: Node3D thresholds for the seam test; the node's -Z is the crossing direction.
## - `aaa_state`: nodes with `aaa_get_state() -> Dictionary`, merged into one state for assertions.
##
## It does nothing unless the game was started with an `--aaa-...` user argument, and only in debug builds
## or exports with the `aaa_harness` feature, so release builds carry no test interface.
##
## Arguments (after `--`): --aaa-artifacts=DIR --aaa-run-id=ID --aaa-revision=SHA --aaa-quality=NAME
## --aaa-warmup=FRAMES --aaa-set=NODEPATH:PROPERTY=VALUE --aaa-set-shader=RES_PATH:PARAM=VALUE
## --aaa-shots --aaa-camera-path[=NAME] --aaa-route[=NAME] --aaa-perf=SECONDS --aaa-smoke=SECONDS --aaa-control-port=PORT
## --aaa-spot=X,Y,Z,YAW[,PITCH] --aaa-exposure-hud (draws each AaaAutoExposure's readout on screen, every frame:
## for recordings that must show the exposure, such as P4's walk video)
## --aaa-camera-samples=N (with --aaa-camera-path: the frames are samples of a clip's frames, N each)
## --aaa-camera-fstop=F (with --aaa-camera-samples: each sample from its own point on the lens)
## Game systems log what they did with `Harness.record_event(category, data)` (no-op unless automated); a test
## reads them back with the `events` control op or from events.json. Steps run in that order; the process exits 0 if all passed, 1 otherwise. With a control port it stays
## up until told to quit. Everything it writes goes under the artifacts directory.

const ErrorLog := preload("res://addons/aaa_harness/error_log.gd")
const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")
const CAMERA_CLEARANCE := 0.25  # metres a camera path keeps from collision geometry
const RouteRunner := preload("res://addons/aaa_harness/route_runner.gd")
const Explorer := preload("res://addons/aaa_harness/explorer.gd")
const LightingToggles := preload("res://addons/aaa_harness/lighting_toggles.gd")
const ControlServer := preload("res://addons/aaa_harness/control_server.gd")
# Preloaded, not global class names: those exist only after an import has built the class cache, and an
# autoload that fails to compile on a fresh clone leaves the game running with no harness.
const Quality := preload("res://addons/aaa_render/quality_presets.gd")
const Values := preload("res://addons/aaa_core/values.gd")

const VERSION := "0.1.0"
const SETTLE_FRAMES := 12
## An exposure this close to its target (stops) has settled; reads (of a frame or more each) before giving up on it.
const EXPOSURE_SETTLED_STOPS := 0.02
const EXPOSURE_SETTLE_READS := 300
const MAX_EVENTS := 20000
## Names a test can use for pad controls (indices work too).
const PAD_BUTTON_NAMES := {
	"a": JOY_BUTTON_A, "b": JOY_BUTTON_B, "x": JOY_BUTTON_X, "y": JOY_BUTTON_Y, "back": JOY_BUTTON_BACK,
	"guide": JOY_BUTTON_GUIDE, "start": JOY_BUTTON_START, "left_stick": JOY_BUTTON_LEFT_STICK,
	"right_stick": JOY_BUTTON_RIGHT_STICK, "left_shoulder": JOY_BUTTON_LEFT_SHOULDER,
	"right_shoulder": JOY_BUTTON_RIGHT_SHOULDER, "dpad_up": JOY_BUTTON_DPAD_UP, "dpad_down": JOY_BUTTON_DPAD_DOWN,
	"dpad_left": JOY_BUTTON_DPAD_LEFT, "dpad_right": JOY_BUTTON_DPAD_RIGHT,
}
const MOUSE_BUTTON_NAMES := {
	"left": MOUSE_BUTTON_LEFT, "right": MOUSE_BUTTON_RIGHT, "middle": MOUSE_BUTTON_MIDDLE,
	"wheel_up": MOUSE_BUTTON_WHEEL_UP, "wheel_down": MOUSE_BUTTON_WHEEL_DOWN,
}
const PAD_AXIS_NAMES := {
	"left_x": JOY_AXIS_LEFT_X, "left_y": JOY_AXIS_LEFT_Y, "right_x": JOY_AXIS_RIGHT_X,
	"right_y": JOY_AXIS_RIGHT_Y, "trigger_left": JOY_AXIS_TRIGGER_LEFT, "trigger_right": JOY_AXIS_TRIGGER_RIGHT,
}

var run_id := ""
var artifacts_dir := ""
var revision := ""
var quality := ""
var ready_for_commands := false

var _args: Dictionary[String, String] = {}
var _overrides: Array[String] = []
var _automated := false
var _log: ErrorLog
var _steps: Array[Dictionary] = []
var _held_controls: Dictionary[String, Dictionary] = {}  # device requests mid-hold, by their spec
var _started_usec := 0
var _load_ms := 0.0
var _first_frame_ms := 0.0
var _control: ControlServer
var _lighting: LightingToggles
var _lighting_view: Dictionary = {}  # what begin_lighting_view changed: the camera and pause to go back to
var _events: Array[Dictionary] = []
var _events_dropped := 0
var _engine_sha256 := ""


## True when a test is driving the game: the player then accepts synthetic mouse motion without capture.
func is_automated() -> bool:
	return _automated


## Runs before the engine loads the main scene, so a scene that takes long to load is not taken for a harness that
## failed to load.
func _init() -> void:
	_size_the_movie()
	for raw in OS.get_cmdline_user_args():
		if raw.begins_with("--aaa-") and (OS.is_debug_build() or OS.has_feature("aaa_harness")):
			_print_starting("harness loaded")
			return


## A recording as large as the run asks. Godot's Movie Maker takes a movie's size from the project settings (the
## base viewport size, or these window size overrides) when it starts, just after the autoloads are made, never from
## `--resolution`, and scales every frame to it: a 4K run of a 1280x720 project recorded 1280x720. Set in memory only.
## Godot ignores the override for a project whose stretch mode is "viewport": its movie stays the base size.
func _size_the_movie() -> void:
	if not OS.has_feature("movie"):  # Movie Maker is on (the engine keeps `--write-movie` out of the arguments)
		return
	for raw in OS.get_cmdline_user_args():
		if raw.begins_with("--aaa-resolution="):
			var wanted := raw.trim_prefix("--aaa-resolution=").split("x")
			if wanted.size() == 2 and wanted[0].to_int() > 0 and wanted[1].to_int() > 0:
				ProjectSettings.set_setting("display/window/size/window_width_override", wanted[0].to_int())
				ProjectSettings.set_setting("display/window/size/window_height_override", wanted[1].to_int())


func _enter_tree() -> void:
	_started_usec = Time.get_ticks_usec()
	process_mode = Node.PROCESS_MODE_ALWAYS
	for raw in OS.get_cmdline_user_args():
		if not raw.begins_with("--aaa-"):
			continue
		var pair := raw.trim_prefix("--aaa-").split("=", true, 1)
		if pair[0] == "set" or pair[0] == "set-shader":
			_overrides.append("%s=%s" % [pair[0], pair[1] if pair.size() > 1 else ""])
		else:
			_args[pair[0]] = pair[1] if pair.size() > 1 else ""
	if _args.is_empty() and _overrides.is_empty():
		return
	if not (OS.is_debug_build() or OS.has_feature("aaa_harness")):
		push_warning("aaa_harness: ignored, this build has no test interface")
		_args.clear()
		return
	_automated = true
	_log = ErrorLog.new()
	OS.add_logger(_log)


func _ready() -> void:
	if not _automated:
		set_process(false)
		return
	run_id = _args.get("run-id", "run-%d" % int(Time.get_unix_time_from_system()))
	revision = _args.get("revision", "")
	artifacts_dir = _args.get("artifacts", OS.get_user_data_dir().path_join("aaa").path_join(run_id))
	artifacts_dir = ProjectSettings.globalize_path(artifacts_dir).simplify_path()
	DirAccess.make_dir_recursive_absolute(artifacts_dir)
	_run.call_deferred()


func _process(_delta: float) -> void:
	if _control != null:
		_control.poll()
	if _exposure_hud != null:
		_update_exposure_hud()


func _run() -> void:
	await _wait_for_scene()
	_print_starting("scene loaded")
	var first_frame := get_tree().process_frame if DisplayServer.get_name() == "headless" else RenderingServer.frame_post_draw
	first_frame.connect(func() -> void: _first_frame_ms = Time.get_ticks_usec() / 1000.0, CONNECT_ONE_SHOT)
	fit_resolution()
	set_quality(_args.get("quality", Quality.DEFAULT))
	for override in _overrides:
		var applied := _apply_override(override)
		if not applied.is_empty():
			_steps.append({"step": "override", "ok": false, "reason": applied})
	if _args.has("spot"):
		var placed := place_at_spot(_args["spot"])
		if not placed.is_empty():
			_steps.append({"step": "spot", "ok": false, "reason": placed})
	if _args.has("exposure-hud"):
		_add_exposure_hud()
	await _warm_up(int(_args.get("warmup", "30")))
	_load_ms = (Time.get_ticks_usec() - _started_usec) / 1000.0
	ready_for_commands = true
	print("HARNESS READY run=%s load_ms=%d renderer=%s" % [run_id, int(_load_ms), _renderer_name()])

	if _args.has("shots"):
		_steps.append(await _step_shots())
	if _args.has("camera-path"):
		_steps.append(await _step_camera_path(_args["camera-path"]))
	if _args.has("route") or _args.has("perf"):
		_steps.append_array(await _step_route_and_perf())
	if _args.has("explore"):
		_steps.append(await _step_explore())
	if _args.has("smoke"):
		_steps.append(await _step_smoke(float(_args["smoke"])))
	if _args.has("control-port"):
		_control = ControlServer.new(self)
		var error := _control.listen(int(_args["control-port"]))
		if error == OK:
			print("HARNESS CONTROL port=%s" % _args["control-port"])
			return
		_steps.append({"step": "control", "ok": false, "reason": "cannot listen: %s" % error_string(error)})
	finish()


## Writes result.json, prints the verdict and quits with exit code 0 (pass) or 1.
func finish() -> void:
	var errors := _log.snapshot()
	var passed: bool = errors["error_count"] == 0
	for step in _steps:
		passed = passed and step["ok"]
	var result := {
		"status": "pass" if passed else "fail",
		"run": describe_run(),
		"steps": _steps,
		"log": errors,
	}
	write_json("result.json", result)
	write_json("events.json", events())
	print("HARNESS RESULT %s errors=%d steps=%d artifacts=%s" % [
		result["status"], errors["error_count"], _steps.size(), artifacts_dir])
	get_tree().quit(0 if passed else 1)


# --- steps ---------------------------------------------------------------------------------------------

func _step_shots() -> Dictionary:
	if not can_capture():
		print("SHOTS BLOCKED no renderer (headless)")
		return {"step": "shots", "ok": false, "status": "blocked", "reason": "no renderer: run with a display"}
	var shots: Array[Dictionary] = []
	for view in views():
		shots.append(await capture("shots/%s.png" % view.name, view.name))
	var reasons: Array[String] = []
	for shot in shots:
		if shot.has("error") and shot["error"] not in reasons:
			reasons.append(shot["error"])
	if shots.is_empty():
		reasons.append("no Camera3D in group aaa_view")
	var ok := reasons.is_empty()
	print("SHOTS %s %d views %s" % ["OK" if ok else "FAIL", shots.size(), "; ".join(reasons)])
	return {"step": "shots", "ok": ok, "shots": shots, "reason": "; ".join(reasons)}


## Plays a camera path or a sequence of them (the first in group aaa_camera_path when no name is given), each shot
## on its own camera, frame by frame in game time (a recording's fixed steps make it exact), and writes every
## frame's pose, fov and focus distance to camera_path.json. A sequence cuts: the next shot's first pose is the
## frame after the last shot's final pose. A shot is known by its own name whichever take of it plays; the take
## that played is in "take" ("" for the shot itself).
func _step_camera_path(path_name: String) -> Dictionary:
	var path: Node3D = null
	for node in get_tree().get_nodes_in_group(&"aaa_camera_path"):
		if path_name.is_empty() or node.name == path_name:
			path = node
			break
	if path == null:
		print("CAMERA PATH FAIL no path %s" % path_name)
		return {"step": "camera_path", "ok": false, "reason": "no camera path %s in group aaa_camera_path" % path_name}
	var shots: Array = path.call(&"shots") if path.has_method(&"shots") else [path]
	for shot: Node3D in shots:
		shot.call(&"rebuild")
	var cannot: String = path.call(&"problem")
	if not cannot.is_empty():
		print("CAMERA PATH FAIL %s %s" % [path.name, cannot])
		return {"step": "camera_path", "ok": false, "path": String(path.name), "reason": cannot}
	# Clearance: a 0.25 m sphere at the camera must touch no collision shape, or the frame looks through a wall.
	var probe := PhysicsShapeQueryParameters3D.new()
	var ball := SphereShape3D.new()
	ball.radius = CAMERA_CLEARANCE
	probe.shape = ball
	var players: Array[RID] = []
	for body in get_tree().get_nodes_in_group(&"aaa_player"):
		if body is CollisionObject3D:
			players.append(body.get_rid())
	probe.exclude = players  # the player standing at the start is not a wall
	var frames: Array = []
	var blocked: Array = []
	var keys: Array = []
	var played: Array = []
	var clock := 0.0  # sequence time at the start of the shot being played
	var length := 0.0
	var camera_before := get_viewport().get_camera_3d()  # made current again after: later steps are the player's
	var preroll := maxi(int(_args.get("camera-preroll", "0")), 0)
	# Accumulation (--aaa-camera-samples, see recording.py): the run draws several frames per frame of the clip and
	# those are averaged. AaaMotionBlur then smears each over its whole step, so the samples meet (at its
	# 180 degrees a fast move shows as a row of copies), up to its `max_blur`. One that is off (0) stays off.
	# With --aaa-camera-fstop, in a shot with `focus` keys, each sample also looks from its own point on the lens
	# (accumulated depth of field). AaaMotionBlur and TAA would take those hops for motion and smear them, and
	# AaaDepthOfField would blur a second time: all three are off in such a shot.
	var samples := int(_args.get("camera-samples", "0"))
	var f_stop := float(_args.get("camera-fstop", "0")) if samples > 0 else 0.0
	var through_lens := func(shot: Node3D) -> bool: return f_stop > 0.0 and shot.call(&"lens_at", &"focus", 0.0) > 0.0
	if f_stop > 0.0:
		var lens_shots := shots.filter(through_lens)
		var why := "" if not lens_shots.is_empty() else "--camera-fstop needs a shot with `focus` keys"
		for shot: Node3D in lens_shots:
			if (shot.call(&"camera") as Camera3D).projection != Camera3D.PROJECTION_PERSPECTIVE:
				why = "shot %s: --camera-fstop needs a perspective camera" % shot.name
		if not why.is_empty():
			print("CAMERA PATH FAIL %s %s" % [path.name, why])
			return {"step": "camera_path", "ok": false, "path": String(path.name), "reason": why}
	var taa_before := get_viewport().use_taa
	var shutters := {}
	var real_time_lenses: Array[CompositorEffect] = []
	# Each path frame's number and shot, written as it is drawn: recording.py averages the samples while the run goes on.
	var noted: FileAccess = null
	if samples > 0:
		noted = FileAccess.open(artifacts_dir.path_join("camera_frames.txt"), FileAccess.WRITE)
		for effect in _effects_where(func(e: CompositorEffect) -> bool: return e.get(&"shutter_angle") != null):
			if effect.get(&"shutter_angle") > 0.0:
				shutters[effect] = effect.get(&"shutter_angle")
	if f_stop > 0.0:
		real_time_lenses = _effects_where(func(e: CompositorEffect) -> bool:
				return e.enabled and e.get(&"f_stop") != null and e.get(&"focus_distance") != null)
	for shot: Node3D in shots:
		var total: float = shot.call(&"duration")
		var camera: Camera3D = shot.call(&"camera")
		# A take played as part of its sequence goes by its shot's name; played alone it is a path like any other.
		var as_take := shot != path and shot.has_meta(&"take_of")
		var shot_name := str(shot.get_meta(&"take_of")) if as_take else String(shot.name)
		var seconds := 0.0
		var drawn := 0  # this shot's frames so far
		var by_lens: bool = through_lens.call(shot)
		for effect: CompositorEffect in shutters:
			effect.set(&"shutter_angle", 0.0 if by_lens else 360.0)
		for effect in real_time_lenses:
			effect.enabled = not by_lens
		get_viewport().use_taa = taa_before and not by_lens
		var at_start := true
		while at_start or seconds < total:
			# Before this frame's nodes process and render: the pose shows this frame. Also before the very first
			# pose: a step before this one may have handed over after its frame was drawn.
			await get_tree().process_frame
			if at_start:
				camera.make_current()  # the cut, when this is not the first shot
			else:
				seconds = minf(seconds + get_process_delta_time(), total)
				if total - seconds < 1e-9:
					seconds = total  # summed steps end a rounding error short: no extra frame for it
			shot.call(&"pose_camera", seconds)
			if at_start:
				# Pre-roll: the first pose drawn some frames before the shot begins, so exposure, fog and other
				# history settle on the new view. A recording's clip leaves these frames out (see "clip").
				for frame in preroll:
					await get_tree().process_frame
					shot.call(&"pose_camera", seconds)
			at_start = false
			var pose := camera.global_transform
			probe.transform = Transform3D(Basis(), pose.origin)
			var hits := camera.get_world_3d().direct_space_state.intersect_shape(probe, 1)
			if not hits.is_empty():
				blocked.append({"time": snappedf(clock + seconds, 0.001), "shot": shot_name,
						"collider": String((hits[0]["collider"] as Node).get_path())})
			# What the camera really has on: the distances its depth of field keeps sharp between ([] when off).
			var lens := camera.attributes as CameraAttributesPractical
			var sharp: Array = []
			if lens != null and lens.dof_blur_near_enabled and lens.dof_blur_far_enabled:
				sharp = [lens.dof_blur_near_distance, lens.dof_blur_far_distance]
			frames.append({"time": clock + seconds, "shot": shot_name, "position": [pose.origin.x,
					pose.origin.y, pose.origin.z], "forward": [-pose.basis.z.x, -pose.basis.z.y, -pose.basis.z.z],
					"fov": camera.fov, "focus": shot.call(&"lens_at", &"focus", seconds), "sharp": sharp,
					# The number of the frame that shows this pose, which is its file in a recording: Godot's count of
					# process frames (not of frames drawn, which stops while a window is minimized). Measured: the
					# file with this number is the first to show a shot's first pose, with and without steps before.
					"drawn": Engine.get_process_frames()})
			if noted != null:
				noted.store_line("%d %s" % [frames[-1]["drawn"], shot_name])
				noted.flush()
			if shot.get(&"shake") > 0.0:  # handheld: what the hand added (degrees: pitch, yaw, roll) and the aim without it
				var wander: Vector3 = shot.call(&"shake_at", seconds)
				var aim: Vector3 = -(shot.call(&"steady", seconds) as Transform3D).basis.z
				frames[-1]["wander"] = [wander.x, wander.y, wander.z]
				frames[-1]["steady_forward"] = [aim.x, aim.y, aim.z]
			if shot.call(&"aim_target") != null:  # a shot that follows a target: the point it aimed at this frame
				var point: Vector3 = shot.call(&"aim_point")
				frames[-1]["aim_target"] = [point.x, point.y, point.z]
			if by_lens:
				frames[-1]["sharp"] = []  # the real-time blur goes off
				var point: Vector2 = shot.call(&"aim_through_lens", seconds, drawn % samples, f_stop)
				frames[-1]["lens_point"] = [point.x, point.y]
			if samples > 0:
				frames[-1]["shutter_angle"] = shutters.keys()[0].get(&"shutter_angle") if not shutters.is_empty() else 0.0
			drawn += 1
		var index := 0
		for key: Node3D in shot.call(&"keys"):
			var at: float = shot.call(&"key_time", index)
			var reached: Transform3D = shot.call(&"steady", at)  # where the path is and aims (at its target, if it follows one), whatever a handheld shot adds
			index += 1
			keys.append({"name": String(key.name), "shot": shot_name, "time": clock + at,
					"pose_position": [reached.origin.x, reached.origin.y, reached.origin.z],
					"pose_forward": [-reached.basis.z.x, -reached.basis.z.y, -reached.basis.z.z],
					"position": [key.global_position.x, key.global_position.y, key.global_position.z],
					"forward": [-key.global_basis.z.x, -key.global_basis.z.y, -key.global_basis.z.z],
					"fov": shot.call(&"lens_at", &"fov", at) if shot.call(&"lens_at", &"fov", at) > 0.0 else camera.fov,
					"focus": shot.call(&"lens_at", &"focus", at), "hold": maxf(float(key.get_meta(&"hold", 0.0)), 0.0)})
		played.append({"path": shot_name, "take": String(shot.name) if as_take else "",
				"start": clock, "seconds": total, "length_m": shot.call(&"length"),
				"speed": shot.call(&"cruise_speed"), "ease_seconds": shot.get(&"ease_seconds"),
				"shake": shot.get(&"shake"),
				"aim_frame": [shot.get(&"aim_frame").x, shot.get(&"aim_frame").y],
				"aim_at": String((shot.call(&"aim_target") as Node).get_path()) if shot.call(&"aim_target") != null else ""})
		clock += total
		length += shot.call(&"length")
	await get_tree().process_frame  # the last pose is drawn before the camera goes back
	for shot: Node3D in shots:
		shot.call(&"release_camera")  # depth of field from focus keys does not outlive the step
	if camera_before != null and is_instance_valid(camera_before):
		camera_before.make_current()
	for effect: CompositorEffect in shutters:
		effect.set(&"shutter_angle", shutters[effect])
	for effect in real_time_lenses:
		effect.enabled = true
	get_viewport().use_taa = taa_before
	# speed and ease_seconds are the first shot's: one path has no other. A frame's time is path time: each shot's
	# last frame is a partial step, so after a cut the clip runs up to one frame behind per shot (the list index
	# is the clip frame).
	write_json("camera_path.json", {"path": String(path.name), "seconds": clock, "length_m": length,
			"speed": shots[0].call(&"cruise_speed"), "ease_seconds": shots[0].get(&"ease_seconds"), "shots": played,
			"keys": keys, "frames": frames, "blocked": blocked, "preroll_frames": preroll,
			"full_shutters": shutters.size(), "after": {"projection": shots[0].call(&"camera").projection,
			"shutters_restored": shutters.keys().all(func(e: CompositorEffect) -> bool:
					return e.get(&"shutter_angle") == shutters[e]), "taa_restored": get_viewport().use_taa == taa_before}})
	var ok := blocked.is_empty()
	print("CAMERA PATH %s %s %d shots %.2fs %.2fm %d frames, %d inside geometry" % ["OK" if ok else "FAIL", path.name,
			shots.size(), clock, length, frames.size(), blocked.size()])
	return {"step": "camera_path", "ok": ok, "path": String(path.name), "shots": shots.size(),
			"seconds": snappedf(clock, 0.001), "length_m": snappedf(length, 0.001), "frames": frames.size(),
			"file": "camera_path.json", "blocked_frames": blocked.size(), "first_blocked": blocked[0] if not ok else {},
			"reason": "" if ok else "the camera is within %s m of collision geometry in %d frames, from %ss (%s)" % [
				CAMERA_CLEARANCE, blocked.size(), blocked[0]["time"] if not ok else 0, blocked[0]["collider"] if not ok else ""]}


func _step_route_and_perf() -> Array[Dictionary]:
	var steps: Array[Dictionary] = []
	var recorder: PerfRecorder = null
	if _args.has("perf"):
		recorder = PerfRecorder.new()
	if _args.has("route"):
		if recorder != null:
			recorder.start(get_viewport())
			get_tree().process_frame.connect(recorder.sample)
		var result := await run_route(_args["route"])
		print("ROUTE %s %s %ss %s" % ["OK" if result["ok"] else "FAIL", result.get("route", ""),
				result.get("seconds", 0), result.get("reason", "")])
		result["step"] = "route"
		steps.append(result)
		if recorder != null:
			get_tree().process_frame.disconnect(recorder.sample)
	else:
		await recorder.record(get_tree(), get_viewport(), maxf(float(_args["perf"]), 0.1))
	if recorder != null:
		var summary := recorder.summary(true)
		summary["step"] = "perf"
		summary["ok"] = summary["frames"] > 0
		summary["reason"] = "" if summary["ok"] else "no frame was recorded"
		summary["during"] = "route" if _args.has("route") else "idle"
		summary["load_ms"] = _load_ms
		# From process start (the engine's clock) to the first frame drawn with the scene loaded; load_ms counts from
		# the harness's start and holds its warm-up frames.
		summary["first_frame_ms"] = _first_frame_ms
		summary["conditions"] = _perf_conditions(summary["during"], float(_args["perf"]))
		if _args.has("route"):
			summary["conditions"]["route_actual"] = steps[0].get("route", "")
			summary["conditions"]["route_ok"] = steps[0]["ok"]
		write_perf_receipt("perf.json", summary)
		summary.erase("samples")
		var frame: Dictionary = summary["frame_ms"]
		print("PERF frames=%d median_ms=%.2f p95_ms=%.2f max_ms=%.2f gpu_median_ms=%.2f load_ms=%d" % [
			summary["frames"], frame.get("median", 0.0), frame.get("p95", 0.0), frame.get("max", 0.0),
			(summary["render_gpu_ms"] as Dictionary).get("median", 0.0), int(_load_ms)])
		steps.append(summary)
	return steps


## Records `seconds` of the current view into a receipt that `aaa perf-receipt` can check, as an idle `--perf` run does.
func record_perf_receipt(relative_path: String, seconds: float) -> Dictionary:
	if safe_path(relative_path).is_empty():
		return {"error": "path must stay inside the artifacts directory: %s" % relative_path}
	var recorder := PerfRecorder.new()
	await recorder.record(get_tree(), get_viewport(), seconds)
	var summary := recorder.summary(true)
	summary["ok"] = summary["frames"] > 0
	summary["during"] = "idle"
	summary["conditions"] = _perf_conditions("idle", seconds)
	if can_capture():  # after the recording: reading the exposure back would add to its times
		summary["conditions"]["lighting"] = lighting_conditions(get_viewport().get_camera_3d(), await read_exposure())
	write_perf_receipt(relative_path, summary)
	summary.erase("samples")
	summary["path"] = safe_path(relative_path)
	return summary


func _perf_conditions(during: String, seconds: float) -> Dictionary:
	return {
		"during": during, "route": _args.get("route", ""), "seconds": seconds,
		"spot": _args.get("spot", ""), "overrides": _overrides,
		"vsync": can_capture() and DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED,
		"max_fps": Engine.max_fps,
	}


## Writes a finished recording with the engine, GPU and driver it came from.
func write_perf_receipt(relative_path: String, summary: Dictionary) -> void:
	var run := describe_run()
	run["display_server"] = DisplayServer.get_name()
	run["rendering_driver"] = RenderingServer.get_current_rendering_driver_name()
	if can_capture():
		# Driver probing and hashing can block. The recorder has stopped and its samples are final.
		run["hardware"]["gpu_driver"] = Array(OS.get_video_adapter_driver_info())
		if _engine_sha256.is_empty():
			_engine_sha256 = FileAccess.get_sha256(OS.get_executable_path())
		run["engine_sha256"] = _engine_sha256
	write_json(relative_path, {"run": run, "perf": summary})


func _step_explore() -> Dictionary:
	var minutes := maxf(float(_args.get("explore", "1")), 0.01)
	var explore_seed := int(_args.get("explore-seed", "0"))
	var cell := maxf(float(_args.get("explore-cell", "1.5")), 0.5)
	var fall := maxf(float(_args.get("explore-fall-depth", "6.0")), 1.0)
	var stop_covered := _args.has("explore-stop-covered")
	var result := await run_explore(minutes, explore_seed, cell, fall, stop_covered)
	write_json("explore.json", result)
	var cov: Dictionary = result.get("coverage", {})
	print("EXPLORE %s faults=%d visited=%d area_m2=%.1f game_s=%.1f cpu_ms=%.3f" % [
		"OK" if result["ok"] else "FAIL",
		int(result.get("fault_count", 0)),
		int(cov.get("visited_count", 0)),
		float(cov.get("covered_area_m2", 0.0)),
		float(result.get("game_seconds", 0.0)),
		float(result.get("cpu_ms", 0.0)),
	])
	var summary := result.duplicate(false)
	summary["step"] = "explore"
	summary["explore_json"] = safe_path("explore.json")
	if cov.has("trail"):
		var compact_cov := cov.duplicate(false)
		compact_cov.erase("trail")
		compact_cov.erase("visited_cells")
		compact_cov.erase("hazard_cells")
		summary["coverage"] = compact_cov
	return summary


func _step_smoke(seconds: float) -> Dictionary:
	var before := _log.error_count()
	await get_tree().create_timer(seconds, true, false, true).timeout
	var errors := _log.error_count()
	var ok := errors == 0
	print("SMOKE %s seconds=%s errors=%d" % ["OK" if ok else "FAIL", seconds, errors])
	return {"step": "smoke", "ok": ok, "seconds": seconds, "errors_during": errors - before,
			"reason": "" if ok else "%d errors in the log" % errors}


# --- operations shared by the steps and the control server -----------------------------------------------

func can_capture() -> bool:
	return DisplayServer.get_name() != "headless"


func views() -> Array[Camera3D]:
	var found: Array[Camera3D] = []
	for node in get_tree().get_nodes_in_group(&"aaa_view"):
		if node is Camera3D:
			found.append(node)
	found.sort_custom(func(a: Camera3D, b: Camera3D) -> bool: return a.name.naturalnocasecmp_to(b.name) < 0)
	return found


func player() -> Node3D:
	return get_tree().get_first_node_in_group(&"aaa_player") as Node3D


## Where the player stands and looks, as the text `--aaa-spot=` takes: "x,y,z,yaw,pitch" (meters, degrees).
## A bug report carries it so whoever reads the report can open the game at that exact place.
func describe_spot() -> String:
	var body := player()
	if body == null:
		return ""
	var camera := get_viewport().get_camera_3d()
	var pitch := camera.global_rotation_degrees.x if camera != null and body.is_ancestor_of(camera) else 0.0
	var at := body.global_position
	# Snapping then adding 0.0 turns -0.0 into 0.0, so a level look never prints as "-0.00".
	var values := [at.x, at.y, at.z, body.global_rotation_degrees.y, pitch].map(
			func(v: float) -> float: return snappedf(v, 0.001) + 0.0)
	return "%.3f,%.3f,%.3f,%.2f,%.2f" % values


## Puts the player at a spot from describe_spot(). Returns "" or the reason it could not.
func place_at_spot(spot: String) -> String:
	var parts := spot.split(",")
	if parts.size() < 4 or parts.size() > 5:
		return "bad spot '%s': expected x,y,z,yaw[,pitch]" % spot
	for part in parts:
		if not part.strip_edges().is_valid_float():
			return "bad spot '%s': %s is not a number" % [spot, part]
	var body := player()
	if body == null:
		return "no node in group aaa_player"
	body.call(&"place", Vector3(parts[0].to_float(), parts[1].to_float(), parts[2].to_float()), parts[3].to_float())
	if parts.size() == 5 and body.has_method(&"look"):
		body.call(&"look", 0.0, deg_to_rad(parts[4].to_float()))
	return ""


## A bug report: where the player is and looks, the frame they see, the game state and the error log, plus
## the command that reopens the game at that spot. Written to reports/<name>/ under the artifacts directory.
func file_report(note: String, name: String) -> Dictionary:
	var folder := "reports/%s" % (name if not name.is_empty() else Time.get_datetime_string_from_system(true).replace(":", "-"))
	if safe_path(folder).is_empty():
		return {"error": "bad report name: %s" % name}
	var spot := describe_spot()
	var report := {
		"note": note, "spot": spot, "run": describe_run(), "state": collect_state(), "log": _log.snapshot(),
		"reproduce": "aaa playtest%s --spot=%s" % [_scene_flag(), spot],
	}
	if can_capture():
		var shot: Dictionary = await capture(folder + "/frame.png")
		report["frame"] = shot.get("path", shot.get("error", ""))
	write_json(folder + "/report.json", report)
	report["path"] = safe_path(folder + "/report.json")
	return report


## " --scene res://..." when the running scene is not the project's main scene, else "".
func _scene_flag() -> String:
	var scene := get_tree().current_scene
	var main: String = ProjectSettings.get_setting("application/run/main_scene", "")
	if scene == null or scene.scene_file_path.is_empty() or ResourceUID.ensure_path(main) == scene.scene_file_path:
		return ""
	return " --scene %s" % scene.scene_file_path


## Renders a frame from an arbitrary camera pose (a temporary camera with the current camera's settings),
## without moving the player: for agent-chosen viewpoints and the seam test.
func capture_at(relative_path: String, at: Vector3, rotation_degrees: Vector3, fov: float = 0.0) -> Dictionary:
	var current := get_viewport().get_camera_3d()
	if current == null:
		return {"error": "no active camera to copy settings from"}
	var temporary := current.duplicate(0) as Camera3D
	for child in temporary.get_children():
		child.free()
	temporary.name = "AaaCaptureCamera"
	get_tree().current_scene.add_child(temporary)
	temporary.global_position = at
	temporary.global_rotation_degrees = rotation_degrees
	if fov > 0.0:
		temporary.fov = fov
	temporary.add_to_group(&"aaa_view")
	var shot := await capture(relative_path, temporary.name)
	temporary.remove_from_group(&"aaa_view")
	current.make_current()
	temporary.queue_free()
	return shot


## Saves `count` consecutive rendered frames (frame_0000.png ...) into `relative_dir` from the named view (empty:
## the game camera), moving the camera `step` metres along its view direction between frames (0: still). Frames
## follow one another with nothing skipped, so temporal effects (TAA jitter, grain, probe updates, LOD swaps)
## show as they play. The camera is put back afterwards (and the camera that was current, if any, is current again).
## A game camera that a player rig moves every frame fights the dolly: use a view. Returns the paths, or
## {"error": reason}.
func capture_frames(relative_dir: String, view_name: String, count: int, step: float, settle := 0) -> Dictionary:
	if not can_capture():
		return {"error": "no renderer: this run is headless"}
	var folder := safe_path(relative_dir)
	if folder.is_empty():
		return {"error": "path must stay inside the artifacts directory: %s" % relative_dir}
	if count < 3 or count > 600:
		return {"error": "count must be 3 to 600"}
	if settle < 0 or settle > 300:
		return {"error": "settle must be 0 to 300 frames"}
	var viewport := get_viewport()
	var previous := viewport.get_camera_3d()
	var camera := previous
	if not view_name.is_empty():
		var named := views().filter(func(view: Camera3D) -> bool: return view.name == view_name)
		if named.size() != 1:
			return {"error": "%s named %s" % ["no view" if named.is_empty() else "%d views are" % named.size(), view_name]}
		camera = named[0]
		camera.make_current()
	if camera == null:
		return {"error": "no active camera"}
	DirAccess.make_dir_recursive_absolute(folder)
	await wait_frames(SETTLE_FRAMES)
	# AaaAutoExposure adapted to the view during the settle frames; from here it is held, so its adaptation is not
	# counted as flicker (TSTAB) or lag (GHOST). Stock CameraAttributes auto exposure is not touched.
	var held: Array[bool] = []
	var effects := exposure_effects()
	for effect in effects:
		held.append(bool(effect.get(&"hold")))
		effect.set(&"hold", true)
	# The pose after settling: a game camera may have moved during the settle frames.
	var start := camera.global_transform
	var forward := -start.basis.z.normalized()
	var paths: Array[String] = []
	var failed := ""
	for i in count:
		camera.global_position = start.origin + forward * step * i
		await RenderingServer.frame_post_draw
		var image := viewport.get_texture().get_image()
		var path := folder.path_join("frame_%04d.png" % i)
		if image == null or image.is_empty() or image.save_png(path) != OK:
			failed = "cannot read or write frame %d" % i
			break
		paths.append(path)
	# GHOST: hold the last pose until temporal history (TAA, SSR, GI accumulation) catches up, then save that
	# frame; the last moving frame minus this one is what history still lagged under motion.
	# A second settled frame one frame later gives the noise floor (grain, jitter) GHOST cannot go below.
	var settled: Array[String] = []
	var settled_error := ""
	if failed.is_empty() and settle > 0:
		await wait_frames(settle)
		for name in ["settled.png", "settled_next.png"]:
			await RenderingServer.frame_post_draw
			var still := viewport.get_texture().get_image()
			var path := folder.path_join(name)
			if still == null or still.is_empty() or still.save_png(path) != OK:
				settled_error = "cannot read or write %s" % name  # the moving frames still count
				settled.clear()
				break
			settled.append(path)
	for index in effects.size():
		effects[index].set(&"hold", held[index])
	camera.global_transform = start
	if previous != null and previous != camera:
		previous.make_current()
	if not failed.is_empty():
		return {"error": failed}
	return {"frames": paths, "settled": settled, "settled_error": settled_error, "view": view_name, "step": step,
			"run_id": run_id, "revision": revision}


## Thresholds marked for the seam test (Marker3D or any Node3D in group aaa_seam): where each one is and
## which way it is crossed (the node's -Z), as the pose a camera crossing it would have.
func seams() -> Array[Dictionary]:
	var found: Array[Dictionary] = []
	for node in get_tree().get_nodes_in_group(&"aaa_seam"):
		var marker := node as Node3D
		if marker == null:
			continue
		var at := marker.global_position
		var angles := marker.global_rotation_degrees
		var forward := -marker.global_basis.z.normalized()
		found.append({
			"name": String(marker.name), "node": String(marker.get_path()), "position": [at.x, at.y, at.z],
			"rotation_degrees": [angles.x, angles.y, angles.z], "direction": [forward.x, forward.y, forward.z],
		})
	return found


## Saves the rendered frame to `relative_path` under the artifacts directory, from the named fixed view or
## (empty name) from wherever the game camera is. Returns the shot's metadata (with each AaaAutoExposure's readout of
## that frame as `exposure`), or {"error": reason}.
func capture(relative_path: String, view_name: String = "") -> Dictionary:
	if not can_capture():
		return {"error": "no renderer: this run is headless"}
	var path := safe_path(relative_path)
	if path.is_empty():
		return {"error": "path must stay inside the artifacts directory: %s" % relative_path}
	var viewport := get_viewport()
	var previous := viewport.get_camera_3d()
	var camera := previous
	if not view_name.is_empty():
		var named := views().filter(func(view: Camera3D) -> bool: return view.name == view_name)
		if named.size() != 1:
			return {"error": "%s named %s" % ["no view" if named.is_empty() else "%d views are" % named.size(), view_name]}
		camera = named[0]
		camera.make_current()
	if camera == null:
		return {"error": "no active camera"}
	await wait_frames(SETTLE_FRAMES)
	var effects := exposure_effects()
	var serials: Array[int] = []
	for effect in effects:  # read on the frame that is saved
		serials.append(effect.call(&"request_readout"))
	await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
	var exposure: Array = []
	for i in effects.size():  # only effects that drew this frame answer (not ones on other viewports)
		var readout: Dictionary = effects[i].call(&"readout")
		if int(readout.get("serial", 0)) >= serials[i]:
			exposure.append(readout)
	if previous != null and previous != camera:
		previous.make_current()
	if image == null or image.is_empty():
		return {"error": "the viewport returned no image"}
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var error := image.save_png(path)
	if error != OK:
		return {"error": "cannot write %s: %s" % [path, error_string(error)]}
	var origin := camera.global_position
	var angles := camera.global_rotation_degrees
	var shot := {
		"path": path, "view": view_name, "run_id": run_id, "revision": revision,
		"time_utc": Time.get_datetime_string_from_system(true),
		"width": image.get_width(), "height": image.get_height(), "quality": quality,
		"camera": {"position": [origin.x, origin.y, origin.z], "rotation_degrees": [angles.x, angles.y, angles.z],
				"fov": camera.fov, "near": camera.near, "far": camera.far},
		"exposure": exposure, "lighting": lighting_conditions(camera, exposure),
	}
	write_json(relative_path.get_basename() + ".json", shot)
	return shot


func run_route(route_name: String) -> Dictionary:
	var routes := get_tree().get_nodes_in_group(&"aaa_route")
	var route: Node = null
	for candidate in routes:
		if route_name.is_empty() or candidate.name == route_name:
			route = candidate
			break
	if route == null:
		return {"ok": false, "route": route_name, "reason": "no route named '%s' in group aaa_route" % route_name}
	if player() == null:
		return {"ok": false, "route": route_name, "reason": "no node in group aaa_player"}
	var runner := RouteRunner.new()
	add_child(runner)
	runner.begin.call_deferred(self, route, player())
	var result: Dictionary = await runner.finished
	release_all()
	return result


func run_explore(minutes: float, explore_seed: int = 0, cell_size: float = 1.5, fall_depth: float = 6.0,
		stop_when_explored: bool = false) -> Dictionary:
	if player() == null:
		return {"ok": false, "reason": "no node in group aaa_player", "fault_count": 0, "faults": []}
	var safe_minutes := clampf(minutes if is_finite(minutes) else 1.0, 0.01, 240.0)
	var bot := Explorer.new()
	bot.max_seconds = safe_minutes * 60.0
	bot.explore_seed = explore_seed
	bot.cell_size = clampf(cell_size if is_finite(cell_size) else 1.5, 0.5, 10.0)
	bot.fall_depth = clampf(fall_depth if is_finite(fall_depth) else 6.0, 1.0, 200.0)
	bot.stop_when_explored = stop_when_explored
	bot.scene_flag = _scene_flag()
	bot.coverage_map_path = safe_path("coverage_map_raw.png")
	add_child(bot)
	bot.begin.call_deferred(self, player(), _log)
	var result: Dictionary = await bot.finished
	release_all()
	return result


## Holds `action` for `seconds`, then releases it. Goes through the input system like a key press.
func tap_action(action: StringName, seconds: float, strength: float = 1.0) -> void:
	send_action(action, true, strength)
	await get_tree().create_timer(seconds, true, false, true).timeout
	send_action(action, false)


func send_action(action: StringName, pressed: bool, strength: float = 1.0) -> void:
	var event := InputEventAction.new()
	event.action = action
	event.pressed = pressed
	event.strength = strength if pressed else 0.0
	Input.parse_input_event(event)


## Presses a real device control (a key, a pad button, a stick direction or a mouse button) for `seconds`,
## then releases it; a mouse motion is sent once (its release is a motion of zero). Unlike tap_action this goes through the project's bindings, so it tests them: the result
## names every action the event triggered. Returns {"error": ...} for a control it cannot name.
func device_input(spec: Dictionary, seconds: float) -> Dictionary:
	var event := device_event(spec, true)
	if event == null:
		return {"error": "unknown control %s (device key, pad_button, pad_axis, mouse_button or mouse_motion)" % JSON.stringify(spec)}
	var actions: Array[String] = []
	for action in InputMap.get_actions():
		if not String(action).begins_with("ui_") and event.is_action_pressed(action):
			actions.append(String(action))
	var held := JSON.stringify(spec)
	_held_controls[held] = spec
	Input.parse_input_event(event)
	await get_tree().create_timer(seconds, true, false, true).timeout
	if _held_controls.erase(held):  # a reset or quit while holding has released it already
		Input.parse_input_event(device_event(spec, false))
	await get_tree().physics_frame
	return {"control": describe_event(event), "seconds": seconds, "actions": actions, "released": true}


## The InputEvent for a control spec, pressed or released (a stick returns to center). Null if unknown.
static func device_event(spec: Dictionary, pressed: bool) -> InputEvent:
	match str(spec.get("device", "")):
		"key":
			var keycode := OS.find_keycode_from_string(str(spec.get("key", "")))
			if keycode == KEY_NONE:
				return null
			var key := InputEventKey.new()
			key.physical_keycode = keycode
			key.keycode = keycode
			key.pressed = pressed
			return key
		"pad_button":
			var index := _pad_index(spec.get("button"), PAD_BUTTON_NAMES, JOY_BUTTON_MAX)
			if index < 0:
				return null
			var button := InputEventJoypadButton.new()
			button.button_index = index as JoyButton
			button.pressed = pressed
			button.pressure = 1.0 if pressed else 0.0
			return button
		"pad_axis":
			var axis := _pad_index(spec.get("axis"), PAD_AXIS_NAMES, JOY_AXIS_MAX)
			if axis < 0:
				return null
			var motion := InputEventJoypadMotion.new()
			motion.axis = axis as JoyAxis
			motion.axis_value = clampf(float(spec.get("value", 1.0)), -1.0, 1.0) if pressed else 0.0
			return motion
		"mouse_button":
			var index := _pad_index(spec.get("button", "left"), MOUSE_BUTTON_NAMES, 10)
			if index < 1:
				return null
			var mouse := InputEventMouseButton.new()
			mouse.button_index = index as MouseButton
			mouse.pressed = pressed
			return mouse
		"mouse_motion":
			# A mouse moved by x, y of the screen's pixels, as the OS reports it: the window's stretch then scales
			# `relative` and keeps `screen_relative`, as for a real mouse.
			var moved := InputEventMouseMotion.new()
			var pixels := Vector2(float(spec.get("x", 0.0)), float(spec.get("y", 0.0))) if pressed else Vector2.ZERO
			moved.relative = pixels
			moved.screen_relative = pixels
			return moved
	return null


static func _pad_index(value: Variant, names: Dictionary, limit: int) -> int:
	if value is String:
		return int(names.get(value.to_lower(), -1))
	if value is int or value is float:
		var index := int(value)
		return index if index >= 0 and index < limit else -1
	return -1


## Every gameplay action (not ui_*) with its bindings, and which have no keyboard or mouse binding and which
## no controller binding: what a remapping screen, a Steam Deck check or a port needs to know.
func bindings() -> Dictionary:
	var actions := {}
	var no_keyboard: Array[String] = []
	var no_pad: Array[String] = []
	for action in InputMap.get_actions():
		var name := String(action)
		if name.begins_with("ui_"):
			continue
		var events: Array[Dictionary] = []
		var keyboard := false
		var pad := false
		for event in InputMap.action_get_events(action):
			var described := describe_event(event)
			events.append(described)
			keyboard = keyboard or described["device"] in ["key", "mouse_button"]
			pad = pad or described["device"] in ["pad_button", "pad_axis"]
		actions[name] = events
		if not keyboard:
			no_keyboard.append(name)
		if not pad:
			no_pad.append(name)
	no_keyboard.sort()
	no_pad.sort()
	return {"actions": actions, "no_keyboard_or_mouse": no_keyboard, "no_controller": no_pad}


static func describe_event(event: InputEvent) -> Dictionary:
	if event is InputEventKey:
		var key := event as InputEventKey
		var code := key.physical_keycode if key.physical_keycode != KEY_NONE else key.keycode
		return {"device": "key", "key": OS.get_keycode_string(code)}
	if event is InputEventJoypadButton:
		var index := (event as InputEventJoypadButton).button_index
		return {"device": "pad_button", "button": _pad_name(PAD_BUTTON_NAMES, index)}
	if event is InputEventJoypadMotion:
		var motion := event as InputEventJoypadMotion
		return {"device": "pad_axis", "axis": _pad_name(PAD_AXIS_NAMES, motion.axis), "value": motion.axis_value}
	if event is InputEventMouseButton:
		return {"device": "mouse_button", "button": (event as InputEventMouseButton).button_index}
	if event is InputEventMouseMotion:
		var motion := (event as InputEventMouseMotion).screen_relative
		return {"device": "mouse_motion", "x": motion.x, "y": motion.y}
	return {"device": event.get_class()}


static func _pad_name(names: Dictionary, index: int) -> Variant:
	for name: String in names:
		if names[name] == index:
			return name
	return index


func release_all() -> void:
	for action in InputMap.get_actions():
		if not String(action).begins_with("ui_") and Input.is_action_pressed(action):
			send_action(action, false)
	# Raw device state (Input.get_joy_axis, is_physical_key_pressed) is not an action: release each control a
	# device request still holds, so a reset or quit mid-hold leaves no stick pushed.
	for spec: Dictionary in _held_controls.values():
		Input.parse_input_event(device_event(spec, false))
	_held_controls.clear()


## Logs what a game system did (a footstep, a zone change, a sound) for tests to check. Each event gets its
## index, category, the physics frame and the game time in seconds. Nothing is kept unless a test drives the game.
func record_event(category: String, data: Dictionary) -> void:
	if not _automated:
		return
	var event := data.duplicate()
	event["index"] = _events_dropped + _events.size()
	event["category"] = category
	event["frame"] = Engine.get_physics_frames()
	event["time"] = Time.get_ticks_usec() / 1000000.0
	_events.append(event)
	if _events.size() > MAX_EVENTS:
		# Drop the oldest tenth at once: popping one event at a time shifts the whole array on every event.
		var drop := MAX_EVENTS / 10
		_events = _events.slice(drop)
		_events_dropped += drop


## Events from index `since` on, optionally of one category. `next` is the index to ask from next time.
func events(category: String = "", since: int = 0) -> Dictionary:
	var found: Array[Dictionary] = []
	for event in _events:
		if event["index"] >= since and (category.is_empty() or event["category"] == category):
			found.append(event)
	return {"events": found, "next": _events_dropped + _events.size(), "dropped": _events_dropped}


func collect_state() -> Dictionary:
	var state := {}
	for node in get_tree().get_nodes_in_group(&"aaa_state"):
		if node.has_method(&"aaa_get_state"):
			# One level deep: several nodes of a kind (two rubble piles) each add their entry under one key.
			var part: Dictionary = node.call(&"aaa_get_state")
			for key: Variant in part:
				if state.get(key) is Dictionary and part[key] is Dictionary:
					(state[key] as Dictionary).merge(part[key], true)
				else:
					state[key] = part[key]
	var scene := get_tree().current_scene
	state["scene"] = scene.scene_file_path if scene != null else ""
	state["paused"] = get_tree().paused
	state["errors"] = _log.error_count()
	state["frame"] = Engine.get_process_frames()
	return state


func set_quality(preset: String) -> bool:
	var environment: Environment = null
	var camera := get_viewport().get_camera_3d()
	if camera != null and camera.get_world_3d() != null:
		environment = camera.get_world_3d().environment
	if not Quality.apply(preset, get_viewport(), environment):
		push_error("aaa_harness: unknown quality preset '%s'" % preset)
		return false
	quality = preset
	return true


## The lighting switches of this scene (see lighting_toggles.gd).
func lighting() -> LightingToggles:
	if _lighting == null:
		_lighting = LightingToggles.new(get_viewport())
	return _lighting


## The lighting A/B: switches one feature of the manifest off or on. The exposure is held from the first call on, where
## it is at that moment, so every frame of the A/B shares it. Reflection probes that update once are drawn again on each
## switch (see refresh_probes), or their reflections would still show the light that is gone. restore_lighting() puts
## all of it back.
func switch_lighting(toggle: String, on: bool) -> Dictionary:
	if not lighting().has_switch(toggle):
		return {"error": "no lighting switch named '%s'" % toggle}
	var held := lighting().hold_exposure(exposure_effects())
	var changed := lighting().switch(toggle, on)
	var world := get_viewport().find_world_3d()
	var environment: Environment = world.environment if world != null else null
	return {
		"toggle": toggle, "on": on, "changed": changed, "auto_exposure_held": held, "probes_refreshed": refresh_probes(),
		"tonemap_exposure": environment.tonemap_exposure if environment != null else 1.0,
	}


## What two sides of a lighting A/B must share, all but `off` (the features switched off): scene, camera, pause, and the
## exposure in use, from `readouts` of the AaaAutoExposure effects that drew the frame.
func lighting_conditions(camera: Camera3D, readouts: Array) -> Dictionary:
	var stops: Array = []
	for readout: Dictionary in readouts:
		if readout.get("served", true):
			stops.append({"stops": readout.get("exposure_stops"), "hold": readout.get("hold")})
	var world := get_viewport().find_world_3d()
	var environment: Environment = world.environment if world != null else null
	if camera != null and camera.environment != null:
		environment = camera.environment
	var attributes: CameraAttributes = world.camera_attributes if world != null else null
	if camera != null and camera.attributes != null:
		attributes = camera.attributes
	var scene := get_tree().current_scene
	return {
		"off": lighting().switched_off(), "scene": scene.scene_file_path if scene != null else "",
		"paused": get_tree().paused,
		"camera": {} if camera == null else {"path": str(camera.get_path()),
				"transform": var_to_str(camera.global_transform), "projection": camera.projection, "fov": camera.fov,
				"size": camera.size, "near": camera.near, "far": camera.far},
		"exposure": {
			"effects": stops, "tonemap": environment.tonemap_exposure if environment != null else 1.0,
			"auto": attributes != null and attributes.auto_exposure_enabled,
			"multiplier": attributes.exposure_multiplier if attributes != null else 1.0,
			"sensitivity": attributes.exposure_sensitivity if attributes != null else 100.0,
		},
	}


## The bake's own A/B (Afterlight): "sky_only" switches the baked light off, leaving the real-time lights and the sky;
## "baked" switches it back on. Returns the mode, the lightmaps in the scene and the exposure in use, or
## {"error": ...} for an unknown mode.
func set_lighting(mode: String) -> Dictionary:
	if mode not in ["baked", "sky_only"]:
		return {"error": "mode must be baked or sky_only, not '%s'" % mode}
	var result := switch_lighting("baked_light", mode == "baked")
	result["lighting"] = mode
	result["lightmaps"] = get_tree().root.find_children("*", "LightmapGI", true, false).size()
	return result


## Looks through one view until restore_lighting(), with the game paused so nothing moves between the two sides of an
## A/B, and holds the exposure once it has settled there. Returns {"error": ...} without such a view.
func begin_lighting_view(view_name: String) -> Dictionary:
	if not can_capture():
		return {"error": "no renderer: this run is headless"}
	restore_lighting()
	var camera := get_viewport().get_camera_3d()
	var previous := camera
	if not view_name.is_empty():
		var named := views().filter(func(view: Camera3D) -> bool: return view.name == view_name)
		if named.size() != 1:
			return {"error": "%s named %s" % ["no view" if named.is_empty() else "%d views are" % named.size(), view_name]}
		camera = named[0]
	if camera == null:
		return {"error": "no active camera"}
	_lighting_view = {"camera": previous, "paused": get_tree().paused}
	get_tree().paused = true
	camera.make_current()
	await wait_frames(SETTLE_FRAMES)
	var effects: Array = []
	var settled := false
	for i in EXPOSURE_SETTLE_READS:
		effects = await read_exposure()
		settled = effects.all(_exposure_has_settled)
		if settled:
			break
	var held := lighting().hold_exposure(exposure_effects())
	return {"view": view_name, "auto_exposure_held": held, "exposure_settled": settled, "exposure": effects}


## An effect that draws nothing in this view (not served) has nothing to settle.
static func _exposure_has_settled(readout: Dictionary) -> bool:
	var gap := float(readout.get("exposure_stops", 0.0)) - float(readout.get("target_stops", 0.0))
	return not readout["served"] or absf(gap) < EXPOSURE_SETTLED_STOPS


## Puts back every lighting switch, the exposure, and what begin_lighting_view changed. Returns the probes refreshed.
func restore_lighting() -> int:
	lighting().restore()
	if not _lighting_view.is_empty():
		if is_instance_valid(_lighting_view["camera"]):
			(_lighting_view["camera"] as Camera3D).make_current()
		get_tree().paused = _lighting_view["paused"]
		_lighting_view = {}
	return refresh_probes()


## Collected readouts of every AaaAutoExposure, each marked `served` (false: its viewport drew no frame in time, the
## values are from an older request or empty). Optionally sets `hold` on all first.
func read_exposure(set_hold: Variant = null) -> Array:
	var effects := exposure_effects()
	var serials: Array[int] = []
	for effect in effects:
		if set_hold != null:
			effect.set(&"hold", bool(set_hold))
		serials.append(effect.call(&"request_readout"))
	var readouts: Array = []
	for frame in 30:
		await RenderingServer.frame_post_draw
		readouts.clear()
		var all_served := true
		for i in effects.size():
			var readout: Dictionary = effects[i].call(&"readout")
			readout["served"] = int(readout.get("serial", 0)) >= serials[i]
			all_served = all_served and readout["served"]
			readouts.append(readout)
		if all_served:
			break
	return readouts


var _exposure_hud: Label


## A label at the bottom-left of the game (its own CanvasLayer, drawn into captures and recordings; the top-left
## is where contact sheets print the time).
func _add_exposure_hud() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 128
	_exposure_hud = Label.new()
	_exposure_hud.anchor_top = 1.0
	_exposure_hud.anchor_bottom = 1.0
	_exposure_hud.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_exposure_hud.offset_left = 16
	_exposure_hud.offset_bottom = -12
	_exposure_hud.add_theme_font_size_override(&"font_size", 22)
	_exposure_hud.add_theme_color_override(&"font_outline_color", Color.BLACK)
	_exposure_hud.add_theme_constant_override(&"outline_size", 6)
	layer.add_child(_exposure_hud)
	add_child(layer)


## Shows last frame's readout and asks for this frame's (one GPU readback a frame: recordings only).
func _update_exposure_hud() -> void:
	var lines: PackedStringArray = []
	var effects := exposure_effects()
	for effect in effects:
		var readout: Dictionary = effect.call(&"readout")
		if readout.has("error"):
			lines.append("exposure: %s" % readout["error"])
		elif readout.has("exposure_stops"):
			lines.append("exposure %+.2f stops (target %+.2f)   metered %.2f log2   key %.2f" % [
				readout["exposure_stops"], readout["target_stops"], readout["metered_log2"], readout["key"]])
		effect.call(&"request_readout")
	if effects.is_empty():
		lines.append("exposure: no AaaAutoExposure")
	elif lines.is_empty():
		lines.append("exposure: waiting for the first readout")
	_exposure_hud.text = "\n".join(lines)


## Every AaaAutoExposure in use: on WorldEnvironment and Camera3D compositors (the effect has no node of its own).
func exposure_effects() -> Array[CompositorEffect]:
	return _effects_where(func(effect: CompositorEffect) -> bool: return effect.has_method(&"request_readout"))


## The compositor effects of the world and of every camera that `wanted` accepts, each once.
func _effects_where(wanted: Callable) -> Array[CompositorEffect]:
	var effects: Array[CompositorEffect] = []
	for node in get_tree().root.find_children("*", "", true, false):
		var compositor: Compositor = null
		if node is WorldEnvironment:
			compositor = (node as WorldEnvironment).compositor
		elif node is Camera3D:
			compositor = (node as Camera3D).compositor
		if compositor == null:
			continue
		for effect in compositor.compositor_effects:
			if effect != null and effect not in effects and wanted.call(effect):
				effects.append(effect)
	return effects


## Re-renders every reflection probe that updates once (they keep whatever light they first saw) by running it in
## UPDATE_ALWAYS for the next frames, then back. Returns how many were queued.
func refresh_probes() -> int:
	var probes: Array[ReflectionProbe] = []
	for node in get_tree().root.find_children("*", "ReflectionProbe", true, false):
		var probe := node as ReflectionProbe
		if probe.update_mode == ReflectionProbe.UPDATE_ONCE:
			probe.update_mode = ReflectionProbe.UPDATE_ALWAYS
			probes.append(probe)
	if not probes.is_empty():
		_restore_probes.call_deferred(probes)
	return probes.size()


## A probe in UPDATE_ALWAYS renders one cube face a frame: 8 frames cover all six, then they go back to once.
func _restore_probes(probes: Array[ReflectionProbe]) -> void:
	for frame in 8:
		await get_tree().process_frame
	for probe in probes:
		if is_instance_valid(probe):
			probe.update_mode = ReflectionProbe.UPDATE_ONCE


## Renders at exactly the size the run asked for (`--aaa-resolution=WxH`), even when the window could not get it:
## a window taller than the screen is shrunk to fit (a 3840x2160 run on a 2560x1440 screen came up 3840x1421 and
## captured that), so a 4K check measured another size. The root window then draws the 3D view at the size asked
## and scales it down to the window. A project with its own stretch mode is left alone (the run warns instead).
func fit_resolution() -> void:
	var wanted := String(_args.get("resolution", "")).split("x")
	if wanted.size() != 2:
		return
	var size := Vector2i(wanted[0].to_int(), wanted[1].to_int())
	var window := get_window()
	# Set even when the window has the size now: Windows may shrink it later, and at an equal size the scale is 1.
	if size.x <= 0 or size.y <= 0 or window.content_scale_mode != Window.CONTENT_SCALE_MODE_DISABLED:
		return
	window.content_scale_mode = Window.CONTENT_SCALE_MODE_VIEWPORT
	window.content_scale_aspect = Window.CONTENT_SCALE_ASPECT_KEEP
	window.content_scale_size = size
	if window.size != size:
		print("HARNESS RESOLUTION window %dx%d, rendering %dx%d" % [window.size.x, window.size.y, size.x, size.y])


func describe_run() -> Dictionary:
	var size := get_viewport().get_visible_rect().size
	return {
		"run_id": run_id, "revision": revision, "harness": VERSION, "artifacts": artifacts_dir,
		"project": ProjectSettings.get_setting("application/config/name"),
		"scene": get_tree().current_scene.scene_file_path if get_tree().current_scene != null else "",
		"engine": Engine.get_version_info()["string"],
		"engine_hash": Engine.get_version_info()["hash"],
		"debug_build": OS.is_debug_build(),
		"renderer": _renderer_name(),
		"resolution": [int(size.x), int(size.y)], "quality": quality, "load_ms": _load_ms,
		# The real window size: "resolution" is the stretch base size when the project stretches.
		"window_size": [get_window().size.x, get_window().size.y],
		# The pixels the 3D view renders and captures hold (fit_resolution keeps it at the size asked).
		"render_size": [get_viewport().get_texture().get_width(), get_viewport().get_texture().get_height()],
		"hardware": {
			"gpu": RenderingServer.get_video_adapter_name(),
			"gpu_vendor": RenderingServer.get_video_adapter_vendor(),
			"gpu_api": RenderingServer.get_video_adapter_api_version(),
			"gpu_is_software": RenderingServer.get_video_adapter_type() == RenderingDevice.DEVICE_TYPE_CPU,
			"cpu": OS.get_processor_name(), "cpu_threads": OS.get_processor_count(),
			"os": "%s %s" % [OS.get_name(), OS.get_version()],
			"memory_bytes": OS.get_memory_info().get("physical", 0),
		},
		"time_utc": Time.get_datetime_string_from_system(true),
	}


func log_snapshot() -> Dictionary:
	return _log.snapshot()


func wait_frames(count: int) -> void:
	for _i in count:
		await get_tree().process_frame


## The absolute path for `relative_path` under the artifacts directory, or "" if it would leave it.
func safe_path(relative_path: String) -> String:
	if relative_path.is_absolute_path() or relative_path.contains(".."):
		return ""
	return artifacts_dir.path_join(relative_path).simplify_path()


func write_json(relative_path: String, data: Dictionary) -> void:
	var path := safe_path(relative_path)
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		push_error("aaa_harness: cannot write %s" % path)
		return
	file.store_string(JSON.stringify(data, "  "))


## Sets a node property or a shader parameter by text. Returns "" on success, else the reason.
func set_value(kind: String, target: String, key: String, value_text: String) -> String:
	var value: Variant = str_to_var(value_text)
	if value == null and value_text != "null":
		value = value_text
	if kind == "set-shader":
		if not ResourceLoader.exists(target):
			return "no resource at %s" % target
		var material := load(target) as ShaderMaterial
		if material == null:
			return "%s is not a ShaderMaterial" % target
		if not ("shader_parameter/" + key) in material:
			return "%s has no shader parameter %s" % [target, key]
		material.set_shader_parameter(key, value)
		return ""
	var scene := get_tree().current_scene
	var node := scene.get_node_or_null(target) if scene != null else null
	if node == null:
		return "no node at %s" % target
	if key.begins_with("metadata/"):  # metadata need not exist yet: a test may add a key's fov or focus
		node.set(key, value)
		return ""
	if not key.get_slice(":", 0) in node:
		return "%s has no property %s" % [target, key]
	var converted := Values.coerce(value, node.get_indexed(key))
	if converted.has("error"):
		return "%s.%s: %s" % [target, key, converted["error"]]
	node.set_indexed(key, converted["value"])
	return ""


func _apply_override(override: String) -> String:
	var kind := override.get_slice("=", 0)
	var rest := override.substr(kind.length() + 1)
	var split := rest.rfind(":", rest.find("="))
	var equals := rest.find("=")
	if split < 0 or equals < 0:
		return "bad --aaa-%s, expected TARGET:NAME=VALUE: %s" % [kind, rest]
	return set_value(kind, rest.substr(0, split), rest.substr(split + 1, equals - split - 1), rest.substr(equals + 1))


## Draws the first frames. They compile the pipelines, which takes minutes on a software renderer, so each frame is
## reported, at most one line a second.
func _warm_up(frames: int) -> void:
	var reported := Time.get_ticks_msec()
	for i in frames:
		await get_tree().process_frame
		if Time.get_ticks_msec() - reported >= 1000:
			reported = Time.get_ticks_msec()
			_print_starting("warm-up frame %d of %d" % [i + 1, frames])


## A sign of life for the readiness watchdog (ReadyWatch in process.py), which stops a game that goes silent before
## HARNESS READY. Print it only when something was achieved, never from a loop that waits.
func _print_starting(what: String) -> void:
	print("HARNESS STARTING %s at_ms=%d" % [what, Time.get_ticks_msec()])


func _wait_for_scene() -> void:
	while get_tree().current_scene == null or not get_tree().current_scene.is_node_ready():
		await get_tree().process_frame


func _renderer_name() -> String:
	return "%s on %s" % [RenderingServer.get_current_rendering_method(), RenderingServer.get_video_adapter_name()]
