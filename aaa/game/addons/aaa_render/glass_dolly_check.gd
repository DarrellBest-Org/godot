extends SceneTree
## Finds the frames where Godot's back-to-front sorting swaps two overlapping panes of glass_surface.gdshader (R17):
##
##     godot --path game --script res://addons/aaa_render/glass_dolly_check.gd -- <out dir> <dolly.json>
##
## (Needs a renderer.) dolly.json: {"size": [w, h], "backdrop", "backdrop_size", "backdrop_z", "sky", "panes" as in
## glass_check.gd, "fov": degrees, "from": [x, y, z], "to": [x, y, z], "frames": N,
## "aim": [x, y, z]   optional: the camera turns to keep looking at this point,
## "sorter": true     optional: AaaGlassSorter sorts the panes instead of Godot,
## "swap": {"frame": F, "panes": [a, b]}   optional: from frame F on, a and b change places in the drawing order}
##
## A pop is the change that a new drawing order makes to one frame, so each frame is drawn twice from the same camera:
## as it is sorted, and in the order of the frame before (held by the materials' render_priority, which outranks
## depth). Motion is the same in both, so any difference is the pop itself. Writes <frame>.f32 and <frame>_held.f32
## (rows of linear RGB 32-bit floats). Where the order is new, <frame>_pinned.f32 is the new order held by priority:
## it must equal <frame>.f32, or the order worked out here is not the one Godot draws.
## Prints "BUILD GLASSDOLLY {json}": "changes", the frames whose order differs from the frame before, and
## "orders", every frame's pane numbers, farthest first.

const Check := preload("res://addons/aaa_render/glass_check.gd")

var _viewport: SubViewport
var _camera: Camera3D
var _panes: Array[MeshInstance3D] = []
var _sorter: AaaGlassSorter


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		push_error("usage: glass_dolly_check.gd -- <out dir> <dolly.json>")
		quit(1)
		return
	var config: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	DirAccess.make_dir_recursive_absolute(args[0])
	_build(config)
	var from := _vector(config["from"])
	var to := _vector(config["to"])
	var frames := int(config["frames"])
	var changes: Array[int] = []
	var orders := []
	var before: Array[int] = []
	for i in frames:
		_camera.position = from.lerp(to, float(i) / float(frames - 1))
		var swapped: bool = config.has("swap") and i >= int(config["swap"]["frame"])
		if config.has("aim"):
			_camera.look_at(_vector(config["aim"]))
		var order := _by_distance() if _sorter == null else _by_sorter()
		if swapped:
			_swap(order, config["swap"]["panes"])
		if i == 0:
			before = order
		# Without a swap the engine sorts on its own; a swap needs priorities to force it.
		_hold(order if swapped else [])
		await _draw(args[0].path_join("%d.f32" % i))
		_hold(before)
		await _draw(args[0].path_join("%d_held.f32" % i))
		if order != before:
			changes.append(i)
			_hold(order)
			await _draw(args[0].path_join("%d_pinned.f32" % i))
		before = order
		orders.append(order)
	print("BUILD GLASSDOLLY " + JSON.stringify({"frames": frames, "panes": _panes.size(), "changes": changes,
			"orders": orders}))
	quit(0)


func _build(config: Dictionary) -> void:
	_viewport = SubViewport.new()
	_viewport.size = Vector2i(int(config["size"][0]), int(config["size"][1]))
	_viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	_viewport.own_world_3d = true
	_viewport.use_hdr_2d = true
	_viewport.add_child(Check.world(config["sky"]))
	_viewport.add_child(Check.backdrop(config))
	for each: Dictionary in config["panes"]:
		var pane := Check.pane(each)
		_viewport.add_child(pane)
		_panes.append(pane)
	_camera = Camera3D.new()
	_camera.fov = config["fov"]
	_viewport.add_child(_camera)
	root.add_child(_viewport)
	if config.get("sorter", false):
		_sorter = AaaGlassSorter.new()
		_viewport.add_child(_sorter)


## Pane numbers, farthest first, as Godot's perspective cameras sort them: by the distance to each one's centre.
func _by_distance() -> Array[int]:
	var order: Array[int] = []
	order.assign(range(_panes.size()))
	var eye := _camera.position
	order.sort_custom(func(a: int, b: int) -> bool:
		return eye.distance_squared_to(_panes[a].position) > eye.distance_squared_to(_panes[b].position))
	return order


func _by_sorter() -> Array[int]:
	_sorter.sort_now()
	var order: Array[int] = []
	for pane in _sorter.order():
		order.append(_panes.find(pane))
	return order


func _swap(order: Array[int], pair: Array) -> void:
	var a := order.find(int(pair[0]))
	var b := order.find(int(pair[1]))
	order[a] = int(pair[1])
	order[b] = int(pair[0])


## Draws the panes in this order whatever their depth. An empty order gives the sorting back to Godot.
func _hold(order: Array) -> void:
	for i in _panes.size():
		_panes[i].material_override.render_priority = order.find(i) if order else 0


func _draw(path: String) -> void:
	for i in 2:
		await RenderingServer.frame_post_draw
	var image := _viewport.get_texture().get_image()
	image.convert(Image.FORMAT_RGBF)
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_buffer(image.get_data())


func _vector(values: Array) -> Vector3:
	return Vector3(values[0], values[1], values[2])
