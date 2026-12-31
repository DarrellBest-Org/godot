@tool
extends EditorPlugin
## Opens the live-edit channel of an editor that `aaa live-edit` or the MCP tool `editor_start` started.
##
## It needs AAA_LIVE_EDIT_TOKEN in the environment and `-- --aaa-live-edit=res://scene.tscn` on the command line, and
## does nothing otherwise, so an editor someone opens by hand never listens. It opens the scene, listens on a free port
## of 127.0.0.1 and prints `LIVE EDIT READY port=N`, or `LIVE EDIT FAIL <reason>` and quits.

const Server := preload("res://addons/aaa_live_edit/live_server.gd")
const Session := preload("res://addons/aaa_live_edit/live_session.gd")
const ARGUMENT := "--aaa-live-edit="
const TOKEN_VARIABLE := "AAA_LIVE_EDIT_TOKEN"
const MIN_TOKEN_LENGTH := 32
## The editor reopens the last session's scenes some time after it starts and makes the last one current. Opening ours
## has to wait until that is over (see addons/aaa_bake/plugin.gd, where it baked the wrong scene).
const STEADY_FRAMES := 60
const MAX_WAIT_FRAMES := 1200

var _server: Server


func _enter_tree() -> void:
	var token := OS.get_environment(TOKEN_VARIABLE)
	OS.unset_environment(TOKEN_VARIABLE)  # games and tools started from this editor must not inherit it
	if token.is_empty():
		return
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with(ARGUMENT):
			_start.call_deferred(argument.trim_prefix(ARGUMENT), token)
			return


func _ready() -> void:
	set_process(false)  # not in _enter_tree: a node with a _process is switched on after that


func _exit_tree() -> void:
	if _server != null:
		_server.stop()
		_server = null


func _process(_delta: float) -> void:
	_server.poll()


func _start(scene_path: String, token: String) -> void:
	if token.length() < MIN_TOKEN_LENGTH:
		return _fail("the token is shorter than %d characters" % MIN_TOKEN_LENGTH)
	if not await _open(scene_path):
		return _fail("the editor did not open %s" % scene_path)
	_server = Server.new(token, Session.new(scene_path))
	var error := _server.listen()
	if error != OK:
		return _fail("cannot listen on 127.0.0.1: %s" % error_string(error))
	set_process(true)
	print("LIVE EDIT READY port=%d" % _server.port())


func _open(scene_path: String) -> bool:
	while EditorInterface.get_resource_filesystem().is_scanning():
		await get_tree().process_frame
	var open_scenes := EditorInterface.get_open_scenes()
	var steady := 0
	for _i in MAX_WAIT_FRAMES:
		await get_tree().process_frame
		var now := EditorInterface.get_open_scenes()
		steady = steady + 1 if now == open_scenes else 0
		open_scenes = now
		if steady >= STEADY_FRAMES:
			break
	EditorInterface.open_scene_from_path(scene_path)
	for _i in MAX_WAIT_FRAMES:
		await get_tree().process_frame
		var root := EditorInterface.get_edited_scene_root()
		if root != null and root.scene_file_path == scene_path:
			return true
	return false


func _fail(reason: String) -> void:
	print("LIVE EDIT FAIL %s" % reason)
	get_tree().quit(1)
