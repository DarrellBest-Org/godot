extends RefCounted
## A loopback-only control channel for a running game: newline-delimited JSON over TCP on 127.0.0.1.
## Request: {"id": 1, "op": "state", ...}. Reply: {"id": 1, "ok": true, "result": {...}} or
## {"id": 1, "ok": false, "error": {"code": "...", "message": "..."}}. One request runs at a time per
## connection, in order, so an input that takes two seconds answers after two seconds.

const MAX_HOLD_SECONDS := 10.0
const MAX_LINE := 65536
const OPS: PackedStringArray = [
	"status", "state", "views", "capture", "input", "look", "place", "route", "explore", "perf", "pause", "resume",
	"reset", "tree", "get", "set", "set_shader", "quality", "log", "quit", "spot", "report", "capture_at", "seams",
	"events", "device", "bindings", "lighting", "exposure", "frames",
]

var _harness: Node
var _server := TCPServer.new()
var _peer: StreamPeerTCP
var _buffer := ""
var _busy := false


## The run's shared secret: from the environment of the process that started the game, or made up here and
## printed for whoever started it by hand. Requests without it are refused, so other local users and
## processes cannot drive the game through the open port.
var _token := OS.get_environment("AAA_CONTROL_TOKEN")


func _init(harness: Node) -> void:
	_harness = harness
	if _token.is_empty():
		_token = Crypto.new().generate_random_bytes(16).hex_encode()
		print("HARNESS CONTROL token=%s (set AAA_CONTROL_TOKEN to choose it)" % _token)


func listen(port: int) -> Error:
	return _server.listen(port, "127.0.0.1")


func poll() -> void:
	# A new client takes over only between requests, so a reply never reaches a client that did not ask.
	if not _busy and _server.is_connection_available():
		if _peer != null:
			_peer.disconnect_from_host()
		_peer = _server.take_connection()
		_buffer = ""
	if _peer == null:
		return
	_peer.poll()
	if _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		_peer = null
		_harness.release_all()  # a client that vanished must not leave a key held down
		return
	var available := _peer.get_available_bytes()
	if available > 0:
		_buffer += _peer.get_utf8_string(available)
		if _buffer.length() > MAX_LINE:
			_buffer = ""
			_reply(null, false, _error("too_long", "request longer than %d bytes" % MAX_LINE))
	if _busy:
		return
	var newline := _buffer.find("\n")
	if newline >= 0:
		var line := _buffer.substr(0, newline)
		_buffer = _buffer.substr(newline + 1)
		_handle(line)


func _handle(line: String) -> void:
	var request: Variant = JSON.parse_string(line)
	if not request is Dictionary or not (request as Dictionary).get("op") is String:
		_reply(null, false, _error("bad_request", "expected a JSON object with an 'op' string"))
		return
	var id: Variant = request.get("id")
	if str(request.get("token", "")) != _token:
		_reply(id, false, _error("bad_token", "this run needs its control token"))
		return
	_busy = true
	var result: Dictionary = await _dispatch(request)
	_busy = false
	if result.has("replied"):
		return
	if result.is_empty():  # a script error ends an op early and hands back nothing; every op answers something
		_reply(id, false, _error("op_failed", "'%s' stopped on a script error: check its arguments, see `log`" % request["op"]))
	elif result.has("error"):
		_reply(id, false, result["error"])
	else:
		_reply(id, true, result)


func _dispatch(r: Dictionary) -> Dictionary:
	var tree: SceneTree = _harness.get_tree()
	match r["op"]:
		"status":
			var status: Dictionary = _harness.describe_run()
			status["ready"] = _harness.ready_for_commands
			status["ops"] = Array(OPS)
			status["can_capture"] = _harness.can_capture()
			status["paused"] = tree.paused
			status["quality_presets"] = Array(_harness.Quality.names())
			return status
		"state":
			return _harness.collect_state()
		"views":
			var names: Array[String] = []
			for view: Camera3D in _harness.views():
				names.append(view.name)
			return {"views": names}
		"capture":
			var shot: Dictionary = await _harness.capture(str(r.get("path", "")), str(r.get("view", "")))
			return {"error": _error("capture_failed", shot["error"])} if shot.has("error") else shot
		"input":
			var action := StringName(str(r.get("action", "")))
			if not InputMap.has_action(action):
				return {"error": _error("unknown_action", "no input action '%s'" % action)}
			var seconds := clampf(float(r.get("seconds", 0.1)), 0.02, MAX_HOLD_SECONDS)
			await _harness.tap_action(action, seconds, clampf(float(r.get("strength", 1.0)), 0.0, 1.0))
			return {"action": String(action), "seconds": seconds, "released": true}
		"device":
			var seconds := clampf(float(r.get("seconds", 0.1)), 0.02, MAX_HOLD_SECONDS)
			var pressed: Dictionary = await _harness.device_input(r, seconds)
			return {"error": _error("unknown_control", pressed["error"])} if pressed.has("error") else pressed
		"bindings":
			return _harness.bindings()
		"look":
			var body: Node3D = _harness.player()
			if body == null:
				return {"error": _error("no_player", "no node in group aaa_player")}
			body.call(&"look", deg_to_rad(float(r.get("yaw_degrees", 0.0))), deg_to_rad(float(r.get("pitch_degrees", 0.0))))
			await tree.physics_frame
			return _harness.collect_state()
		"place":
			var body: Node3D = _harness.player()
			var at: Variant = r.get("position")
			if body == null or not at is Array or (at as Array).size() != 3:
				return {"error": _error("bad_request", "place needs a player and position [x, y, z]")}
			body.call(&"place", Vector3(at[0], at[1], at[2]), float(r.get("yaw_degrees", 0.0)))
			await tree.physics_frame
			return _harness.collect_state()
		"route":
			return await _harness.run_route(str(r.get("name", "")))
		"explore":
			return await _harness.run_explore(
				float(r.get("minutes", 1.0)),
				int(r.get("seed", 0)),
				float(r.get("cell_size", 1.5)),
				float(r.get("fall_depth", 6.0)),
				bool(r.get("stop_when_explored", false)),
			)
		"perf":
			if r.has("receipt"):
				var measured: Dictionary = await _harness.record_perf_receipt(
						str(r["receipt"]), clampf(float(r.get("seconds", 3.0)), 0.2, 120.0))
				return {"error": _error("bad_path", measured["error"])} if measured.has("error") else measured
			var recorder := _harness.PerfRecorder.new() as RefCounted
			await recorder.call(&"record", tree, _harness.get_viewport(), clampf(float(r.get("seconds", 3.0)), 0.2, 120.0))
			return recorder.call(&"summary", bool(r.get("samples", false)))
		"pause", "resume":
			tree.paused = r["op"] == "pause"
			return {"paused": tree.paused}
		"reset":
			_harness.release_all()
			_harness.restore_lighting()  # an environment in its own file stays loaded, and altered, over a reload
			tree.paused = false
			var error := tree.reload_current_scene()
			if error != OK:
				return {"error": _error("reset_failed", error_string(error))}
			await tree.scene_changed
			await _harness.wait_frames(10)
			return _harness.collect_state()
		"tree":
			var root := _node(str(r.get("node", ".")))
			if root == null:
				return {"error": _error("no_node", "no node at %s" % r.get("node"))}
			return {"tree": _describe(root, clampi(int(r.get("depth", 2)), 0, 6))}
		"get":
			var node := _node(str(r.get("node", ".")))
			var property := str(r.get("property", ""))
			if node == null or not property.get_slice(":", 0) in node:
				return {"error": _error("no_property", "no %s on %s" % [property, r.get("node")])}
			return {"value": var_to_str(node.get_indexed(property))}
		"set", "set_shader":
			var kind := "set-shader" if r["op"] == "set_shader" else "set"
			var target := str(r.get("resource" if kind == "set-shader" else "node", ""))
			var key := str(r.get("parameter" if kind == "set-shader" else "property", ""))
			var failed: String = _harness.set_value(kind, target, key, str(r.get("value", "")))
			return {"error": _error("set_failed", failed)} if not failed.is_empty() else {"set": key}
		"quality":
			if not _harness.set_quality(str(r.get("preset", ""))):
				return {"error": _error("unknown_preset", "presets: %s" % ", ".join(_harness.Quality.names()))}
			return {"quality": _harness.quality}
		"lighting":
			return await _lighting(r)
		"frames":
			var taken: Dictionary = await _harness.capture_frames(str(r.get("path", "frames")), str(r.get("view", "")),
				int(r.get("count", 30)), float(r.get("step", 0.0)), int(r.get("settle", 0)))
			if taken.has("error"):
				return {"error": _error("frames_failed", taken["error"])}
			return taken
		"exposure":
			# Each AaaAutoExposure's state, read on a frame drawn after this request (and after `hold` is set).
			if not _harness.can_capture():
				return {"error": _error("no_renderer", "this run is headless: nothing is metered")}
			return {"effects": await _harness.read_exposure(r.get("hold"))}
		"log":
			return _harness.log_snapshot()
		"spot":
			if r.has("spot"):
				var placed: String = _harness.place_at_spot(str(r["spot"]))
				if not placed.is_empty():
					return {"error": _error("bad_spot", placed)}
				await tree.physics_frame
			return {"spot": _harness.describe_spot()}
		"report":
			var filed: Dictionary = await _harness.file_report(str(r.get("note", "")), str(r.get("name", "")).validate_filename())
			return {"error": _error("bad_name", filed["error"])} if filed.has("error") else filed
		"seams":
			return {"seams": _harness.seams()}
		"events":
			return _harness.events(str(r.get("category", "")), int(r.get("since", 0)))
		"capture_at":
			var at: Variant = r.get("position")
			var angles: Variant = r.get("rotation_degrees", [0, 0, 0])
			if not at is Array or (at as Array).size() != 3 or not angles is Array or (angles as Array).size() != 3:
				return {"error": _error("bad_request", "capture_at needs position [x,y,z] and rotation_degrees [x,y,z]")}
			var shot: Dictionary = await _harness.capture_at(str(r.get("path", "")), Vector3(at[0], at[1], at[2]),
					Vector3(angles[0], angles[1], angles[2]), float(r.get("fov", 0.0)))
			return {"error": _error("capture_failed", shot["error"])} if shot.has("error") else shot
		"quit":
			# Answer before quitting: finish() ends the process, so nothing after it would be sent.
			_reply(r.get("id"), true, {"quitting": true})
			_harness.release_all()
			_harness.finish()
			return {"replied": true}
	return {"error": _error("unknown_op", "ops: %s" % ", ".join(OPS))}


## The `lighting` op: the manifest and state (no field), `begin` (a view), `toggle` with `on`, `restore`, or `mode`.
func _lighting(r: Dictionary) -> Dictionary:
	var result: Dictionary
	if r.has("begin"):
		result = await _harness.begin_lighting_view(str(r["begin"]))
		if result.has("error"):
			return {"error": _error("no_view" if _harness.can_capture() else "no_renderer", result["error"])}
		return result
	if r.has("restore"):
		result = {"probes_refreshed": _harness.restore_lighting()}
	elif r.has("toggle"):
		result = _harness.switch_lighting(str(r["toggle"]), bool(r.get("on", true)))
		if result.has("error"):
			return {"error": _error("bad_toggle", result["error"])}
	elif r.has("mode"):
		result = _harness.set_lighting(str(r["mode"]))
		if result.has("error"):
			return {"error": _error("bad_mode", result["error"])}
	else:
		return {"toggles": _harness.lighting().manifest(), "state": _harness.lighting().state(_harness.exposure_effects())}
	# The probes re-render (8 frames), so the next capture shows the new lighting.
	await _harness.wait_frames(maxi(10, mini(int(r.get("settle_frames", 0)), 600)))
	return result


func _node(path: String) -> Node:
	var scene: Node = _harness.get_tree().current_scene
	return scene.get_node_or_null(path) if scene != null else null


func _describe(node: Node, depth: int) -> Dictionary:
	var entry := {"name": String(node.name), "type": node.get_class()}
	if node is Node3D:
		var at := (node as Node3D).global_position
		entry["position"] = [snappedf(at.x, 0.001), snappedf(at.y, 0.001), snappedf(at.z, 0.001)]
	if depth > 0 and node.get_child_count() > 0:
		var children: Array[Dictionary] = []
		for child in node.get_children():
			children.append(_describe(child, depth - 1))
		entry["children"] = children
	elif node.get_child_count() > 0:
		entry["child_count"] = node.get_child_count()
	return entry


func _reply(id: Variant, ok: bool, body: Dictionary) -> void:
	if _peer == null or _peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		return
	var message := {"id": id, "ok": ok}
	message["result" if ok else "error"] = body
	_peer.put_data((JSON.stringify(message) + "\n").to_utf8_buffer())


static func _error(code: String, message: String) -> Dictionary:
	return {"code": code, "message": message}
