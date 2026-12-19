extends Node
## The runtime test harness: an autoload that lets a command line or an agent drive a running game, look at
## what it rendered and measure it. It is game-agnostic. A scene opts in through groups:
##
## - `aaa_view`: Camera3D nodes, the fixed viewpoints (the node name is the stable file name).
## - `aaa_route`: a node whose Node3D children are checkpoints (see route_runner.gd).
## - `aaa_player`: the player body, with `look(yaw, pitch)`, `place(position, yaw_degrees)`, `get_camera()`.
## - `aaa_state`: nodes with `aaa_get_state() -> Dictionary`, merged into one state for assertions.
##
## It does nothing unless the game was started with an `--aaa-...` user argument, and only in debug builds
## or exports with the `aaa_harness` feature, so release builds carry no test interface.
##
## Arguments (after `--`): --aaa-artifacts=DIR --aaa-run-id=ID --aaa-revision=SHA --aaa-quality=NAME
## --aaa-warmup=FRAMES --aaa-set=NODEPATH:PROPERTY=VALUE --aaa-set-shader=RES_PATH:PARAM=VALUE
## --aaa-shots --aaa-route[=NAME] --aaa-perf=SECONDS --aaa-smoke=SECONDS --aaa-control-port=PORT
## Steps run in that order; the process exits 0 if all passed, 1 otherwise. With a control port it stays
## up until told to quit. Everything it writes goes under the artifacts directory.

const ErrorLog := preload("res://addons/aaa_harness/error_log.gd")
const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")
const RouteRunner := preload("res://addons/aaa_harness/route_runner.gd")
const ControlServer := preload("res://addons/aaa_harness/control_server.gd")
# Preloaded, not global class names: those exist only after an import has built the class cache, and an
# autoload that fails to compile on a fresh clone leaves the game running with no harness.
const Quality := preload("res://addons/aaa_render/quality_presets.gd")
const Values := preload("res://addons/aaa_core/values.gd")

const VERSION := "0.1.0"
const SETTLE_FRAMES := 12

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
var _started_usec := 0
var _load_ms := 0.0
var _control: ControlServer


## True when a test is driving the game: the player then accepts synthetic mouse motion without capture.
func is_automated() -> bool:
	return _automated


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


func _run() -> void:
	await _wait_for_scene()
	set_quality(_args.get("quality", Quality.DEFAULT))
	for override in _overrides:
		var applied := _apply_override(override)
		if not applied.is_empty():
			_steps.append({"step": "override", "ok": false, "reason": applied})
	await wait_frames(int(_args.get("warmup", "30")))
	_load_ms = (Time.get_ticks_usec() - _started_usec) / 1000.0
	ready_for_commands = true
	print("HARNESS READY run=%s load_ms=%d renderer=%s" % [run_id, int(_load_ms), _renderer_name()])

	if _args.has("shots"):
		_steps.append(await _step_shots())
	if _args.has("route") or _args.has("perf"):
		_steps.append_array(await _step_route_and_perf())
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
	var ok := not shots.is_empty()
	print("SHOTS %s %d views" % ["OK" if ok else "FAIL", shots.size()])
	return {"step": "shots", "ok": ok, "shots": shots,
			"reason": "" if ok else "no Camera3D in group aaa_view"}


func _step_route_and_perf() -> Array[Dictionary]:
	var steps: Array[Dictionary] = []
	var recorder: PerfRecorder = null
	if _args.has("perf"):
		recorder = PerfRecorder.new()
		recorder.start(get_viewport())
		get_tree().process_frame.connect(recorder.sample)
	if _args.has("route"):
		var result := await run_route(_args["route"])
		print("ROUTE %s %s %ss %s" % ["OK" if result["ok"] else "FAIL", result.get("route", ""),
				result.get("seconds", 0), result.get("reason", "")])
		result["step"] = "route"
		steps.append(result)
	else:
		await get_tree().create_timer(maxf(float(_args["perf"]), 0.1), true, false, true).timeout
	if recorder != null:
		get_tree().process_frame.disconnect(recorder.sample)
		var summary := recorder.summary(true)
		summary["step"] = "perf"
		summary["ok"] = summary["frames"] > 0
		summary["during"] = "route" if _args.has("route") else "idle"
		summary["load_ms"] = _load_ms
		write_json("perf.json", {"run": describe_run(), "perf": summary})
		summary.erase("samples")
		var frame: Dictionary = summary["frame_ms"]
		print("PERF frames=%d median_ms=%.2f p95_ms=%.2f max_ms=%.2f gpu_median_ms=%.2f load_ms=%d" % [
			summary["frames"], frame.get("median", 0.0), frame.get("p95", 0.0), frame.get("max", 0.0),
			(summary["render_gpu_ms"] as Dictionary).get("median", 0.0), int(_load_ms)])
		steps.append(summary)
	return steps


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


## Saves the rendered frame to `relative_path` under the artifacts directory, from the named fixed view or
## (empty name) from wherever the game camera is. Returns the shot's metadata, or {"error": reason}.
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
		camera = null
		for view in views():
			if view.name == view_name:
				camera = view
		if camera == null:
			return {"error": "no view named %s" % view_name}
		camera.make_current()
	if camera == null:
		return {"error": "no active camera"}
	await wait_frames(SETTLE_FRAMES)
	await RenderingServer.frame_post_draw
	var image := viewport.get_texture().get_image()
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


func release_all() -> void:
	for action in InputMap.get_actions():
		if not String(action).begins_with("ui_") and Input.is_action_pressed(action):
			send_action(action, false)


func collect_state() -> Dictionary:
	var state := {}
	for node in get_tree().get_nodes_in_group(&"aaa_state"):
		if node.has_method(&"aaa_get_state"):
			state.merge(node.call(&"aaa_get_state"), true)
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


func describe_run() -> Dictionary:
	var size := get_viewport().get_visible_rect().size
	return {
		"run_id": run_id, "revision": revision, "harness": VERSION, "artifacts": artifacts_dir,
		"project": ProjectSettings.get_setting("application/config/name"),
		"scene": get_tree().current_scene.scene_file_path if get_tree().current_scene != null else "",
		"engine": Engine.get_version_info()["string"],
		"debug_build": OS.is_debug_build(),
		"renderer": _renderer_name(),
		"resolution": [int(size.x), int(size.y)], "quality": quality, "load_ms": _load_ms,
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
		material.set_shader_parameter(key, value)
		return ""
	var scene := get_tree().current_scene
	var node := scene.get_node_or_null(target) if scene != null else null
	if node == null:
		return "no node at %s" % target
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


func _wait_for_scene() -> void:
	while get_tree().current_scene == null or not get_tree().current_scene.is_node_ready():
		await get_tree().process_frame


func _renderer_name() -> String:
	return "%s on %s" % [RenderingServer.get_current_rendering_method(), RenderingServer.get_video_adapter_name()]
