extends CanvasLayer
## Walk around the pool slice as a player: a start screen, a pause screen, and one key that takes the platform's own
## picture features away and brings them back, so the difference is seen from the same spot.
## The start screen stays up until the hall is loaded and every fixed view has been drawn once, so the shaders are built
## there and not while walking.

const SCENE := "res://slices/pool/pool.tscn"
const Quality := preload("res://addons/aaa_render/quality_presets.gd")
const Tour := preload("res://walk/tour.gd")
const QUALITIES: PackedStringArray = ["low", "medium", "high"]
const FRAMES_PER_VIEW := 3
const CAPTION_SECONDS := 6.0
## The size the screens are laid out for; they are scaled to the window. The window's own stretch would do it too, but it
## also halves what the mirrors take for the picture's resolution.
const LAYOUT_HEIGHT := 720.0
const RAY_TRACING := "rendering/ray_tracing/enabled"
const HELP := "Mouse  look around        W A S D  walk        Shift  run        Space  jump\n" \
	+ "E  use the lamp switch        F  flashlight        Tab  our features on or off        Esc  pause"

var _level: Node3D
var _started := false
var _features := true
var _compositor: Compositor
## The mirrors, and the parent each one goes back to: taken out of the tree they cost nothing.
var _mirrors: Dictionary[Node, Node] = {}
var _quality := QUALITIES.size() - 1
var _caption_left := 0.0

@onready var _ui: Control = $Ui
@onready var _menu: Control = $Ui/Menu
@onready var _status: Label = $Ui/Menu/Rows/Status
@onready var _start: Button = $Ui/Menu/Rows/Start
@onready var _quality_button: Button = $Ui/Menu/Rows/Quality
@onready var _rays: Button = $Ui/Menu/Rows/RayTracing
@onready var _quit: Button = $Ui/Menu/Rows/Quit
@onready var _caption: Label = $Ui/Caption


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ENABLED)
	get_viewport().size_changed.connect(_fit)
	_fit()
	$Ui/Menu/Rows/Help.text = HELP
	_caption.visible = false
	_start.pressed.connect(_resume)
	_quality_button.pressed.connect(_next_quality)
	_rays.pressed.connect(_switch_ray_tracing)
	_quit.pressed.connect(get_tree().quit)
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--quality=") and argument.get_slice("=", 1) in QUALITIES:
			_quality = QUALITIES.find(argument.get_slice("=", 1))
	_rays.text = "Ray tracing (experimental): %s" % ("on" if _ray_tracing_on() else "off")
	_show_quality()
	_set_busy(true)
	_load.call_deferred()


func _process(delta: float) -> void:
	if _caption_left > 0.0:
		_caption_left -= delta
		_caption.visible = _caption_left > 0.0 and not _menu.visible
		_caption.text = "Our features: %s        %d frames per second" % [
			"ON" if _features else "OFF (Tab brings them back)", roundi(Engine.get_frames_per_second())]


## Before the level sees it: Esc is this screen's, not the slice's own pause.
func _input(event: InputEvent) -> void:
	if not _started:
		return
	if event.is_action_pressed(&"pause"):
		get_viewport().set_input_as_handled()
		if _menu.visible:
			_resume()
		else:
			_pause()
	elif not _menu.visible and event is InputEventKey and event.is_pressed() and not event.is_echo() \
			and (event as InputEventKey).physical_keycode == KEY_TAB:
		get_viewport().set_input_as_handled()
		_set_features(not _features)
		_caption_left = CAPTION_SECONDS


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT and _started and not _menu.visible:
		_pause()


func _fit() -> void:
	var window := get_viewport().get_visible_rect().size
	var zoom := window.y / LAYOUT_HEIGHT
	_ui.scale = Vector2(zoom, zoom)
	_ui.size = window / zoom


func _load() -> void:
	ResourceLoader.load_threaded_request(SCENE)
	var progress := []
	while ResourceLoader.load_threaded_get_status(SCENE, progress) == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
		_status.text = "Loading the swimming hall: %d%%" % roundi(float(progress[0]) * 100.0)
		await get_tree().process_frame
	var packed := ResourceLoader.load_threaded_get(SCENE) as PackedScene
	if packed == null:
		_status.text = "The hall could not be loaded."
		_quit.disabled = false
		return
	_status.text = "Building the hall"
	await _frames(2)
	_level = packed.instantiate() as Node3D
	get_tree().root.add_child(_level)
	get_tree().paused = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_compositor = _world_environment().compositor
	for node in _level.find_children("*", "Node3D", true, false):
		if node is AaaPlanarReflection:
			_mirrors[node] = node.get_parent()
	Quality.apply(QUALITIES[_quality], get_viewport(), _world_environment().environment)
	await _draw_every_view()
	_started = true
	_status.text = "Ready"
	_set_busy(false)
	if "--tour" in OS.get_cmdline_user_args():
		_walk_the_tour()
	else:
		_start.grab_focus()


## The hall shown by itself, then the end: for a recording (--write-movie FILE --fixed-fps 60 ... -- --tour).
func _walk_the_tour() -> void:
	_resume()
	var tour := Tour.new(_level.get_node("Player") as Player)
	_level.add_child(tour)
	tour.finished.connect(get_tree().quit)
	print("Tour starts at frame %d, %.0f s" % [Engine.get_process_frames(), tour.seconds()])


## Draws each fixed view, then the player's, behind the opaque start screen.
func _draw_every_view() -> void:
	var player := _level.get_node("Player/Head/Camera") as Camera3D
	var views := _level.get_node("Views").get_children()
	for i in views.size():
		_status.text = "Preparing the graphics: %d of %d" % [i + 1, views.size()]
		(views[i] as Camera3D).make_current()
		await _frames(FRAMES_PER_VIEW)
	player.make_current()
	await _frames(FRAMES_PER_VIEW)


func _frames(count: int) -> void:
	for i in count:
		await get_tree().process_frame


func _world_environment() -> WorldEnvironment:
	return _level.get_node("Lighting/WorldEnvironment") as WorldEnvironment


func _set_busy(busy: bool) -> void:
	for button: Button in [_start, _quality_button, _rays]:
		button.disabled = busy


func _pause() -> void:
	get_tree().paused = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_start.text = "CONTINUE"
	_status.text = "Paused"
	($Ui/Menu/Back as ColorRect).color.a = 0.6
	_menu.visible = true
	_start.grab_focus()


func _resume() -> void:
	_menu.visible = false
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	get_tree().paused = false


func _next_quality() -> void:
	_quality = (_quality + 1) % QUALITIES.size()
	_show_quality()
	Quality.apply(QUALITIES[_quality], get_viewport(), _world_environment().environment)


func _show_quality() -> void:
	_quality_button.text = "Quality: %s" % QUALITIES[_quality]


## Off is the same scene as standard Godot would draw it: none of our picture effects (auto exposure, film grade, lens,
## sun shafts, motion blur) and no mirrored puddles. Baked light and materials stay.
func _set_features(on: bool) -> void:
	_features = on
	_world_environment().compositor = _compositor if on else null
	for mirror in _mirrors:
		if on:
			_mirrors[mirror].add_child(mirror)
		else:
			_mirrors[mirror].remove_child(mirror)


func _exit_tree() -> void:
	if not _features:
		for mirror in _mirrors:
			mirror.free()


func _ray_tracing_on() -> bool:
	return ProjectSettings.get_setting(RAY_TRACING, false)


## The engine reads this setting once, at the start: write it beside the game and start again.
func _switch_ray_tracing() -> void:
	var path := OS.get_executable_path().get_base_dir().path_join("override.cfg")
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		_status.text = "Could not write %s" % path
		return
	file.store_string("[rendering]\n\nray_tracing/enabled=%s\n" % str(not _ray_tracing_on()))
	file.close()
	OS.set_restart_on_exit(true)
	get_tree().quit()
