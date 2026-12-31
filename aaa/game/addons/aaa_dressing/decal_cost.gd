extends SceneTree
## What many decals cost the GPU, after proving that they are all drawn (`aaa decal-gate --cost`):
##
##     godot --gpu-profile --disable-vsync --path game --script res://addons/aaa_dressing/decal_cost.gd -- <request.json>
##
## The request: `out` (folder), `count`, `width`, `height`, `rounds`, `seconds`, `textures` (absolute PNG paths).
## Godot draws at most `rendering/limits/cluster_builder/max_clustered_elements` decals (default 512) and drops the
## rest without a word, so the first picture gives each decal its own flat colour and counts the colours that arrive.
## Then the real textures go on and the same view is timed with the decals shown and hidden, in turn, `rounds` times:
## Godot has no decal pass (they are read in the opaque pass, and sorted into the cluster grid before it), so their
## cost is the difference. Writes `cost.json`, `ids.png` and `view.png`.

const PerfRecorder := preload("res://addons/aaa_harness/perf_recorder.gd")

const LEVELS := 16  # steps a channel in the identity colours, far enough apart to survive 8 bits
const SEEN_PIXELS := 16  # in a picture 1440 pixels high; fewer in a smaller one, at least 4
const SETTLE_FRAMES := 12  # frames in flight when the decals are switched, whose timings belong to the other side
const MOST_IN_ONE := 500  # AaaDecalScatter.count's limit

var _decals: Array[Decal] = []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: decal_cost.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	var count := int(request["count"])
	# Drawn in a viewport of its own: a window is shrunk to fit a small screen.
	var view := SubViewport.new()
	view.size = Vector2i(int(request["width"]), int(request["height"]))
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	view.own_world_3d = true
	root.add_child(view)
	root.disable_3d = true
	var environment := _level(view)
	var textures: Array[Texture2D] = []
	for path: String in request["textures"]:
		var image := Image.load_from_file(path)
		if image == null:
			push_error("cannot read %s" % path)
			quit(1)
			return
		image.generate_mipmaps()
		textures.append(ImageTexture.create_from_image(image))
	var scatters := await _scatter(view, count, textures)

	# 1. Which decals reach the picture. At half size none can lie under another whole, as solid colours would; the real
	# textures are mostly clear, so there overlapping decals are all seen.
	var sizes := PackedVector3Array()
	for decal in _decals:
		sizes.append(decal.size)
		decal.size *= Vector3(0.5, 1.0, 0.5)
	var white := Image.create(8, 8, false, Image.FORMAT_RGBA8)
	white.fill(Color.WHITE)
	var flat := ImageTexture.create_from_image(white)
	for i in _decals.size():
		_decals[i].texture_albedo = flat
		_decals[i].modulate = _identity(i)
	environment.ambient_light_energy = 1.0
	await _draw(6)
	var picture := view.get_texture().get_image()
	picture.save_png(out.path_join("ids.png"))
	var pixels := _count_identities(picture, view.get_camera_3d())
	var least := maxi(4, roundi(SEEN_PIXELS * pow(view.size.y / 1440.0, 2.0)))
	var drawn := 0
	var fewest := 0
	for i in _decals.size():
		var seen: int = pixels[i]
		if seen >= least:
			drawn += 1
			fewest = seen if fewest == 0 else mini(fewest, seen)

	# 2. What they cost.
	for instance: MeshInstance3D in view.find_children("*", "MeshInstance3D", true, false):
		((instance.mesh as BoxMesh).material as StandardMaterial3D).albedo_color = Color(0.62, 0.6, 0.56)
	var rng := RandomNumberGenerator.new()
	rng.seed = 1
	for i in _decals.size():
		var decal := _decals[i]
		decal.size = sizes[i]
		decal.texture_albedo = textures[rng.randi_range(0, textures.size() - 1)]
		decal.modulate = Color.WHITE
	environment.ambient_light_energy = 0.7
	await _draw(6)
	view.get_texture().get_image().save_png(out.path_join("view.png"))
	var rounds := []
	for round_index in int(request["rounds"]):
		var pair := {}
		# Which side goes first alternates, so a clock that drifts one way does not favour a side.
		for shown: bool in ([true, false] if round_index % 2 == 0 else [false, true]):
			for scatter: AaaDecalScatter in scatters:
				scatter.visible = shown
			await _draw(SETTLE_FRAMES)
			var recorder := PerfRecorder.new()
			await recorder.record(self, view, float(request["seconds"]))
			var summary := recorder.summary(false)
			var passes := {}
			for row: Dictionary in summary["passes_gpu_ms"]:
				passes[row["pass"]] = row["median"]
			pair["shown" if shown else "hidden"] = {
				"gpu_total_ms": summary["gpu_total_ms"].get("median"), "gpu_frames": summary["gpu_frames"], "passes": passes,
			}
		rounds.append(pair)
	var file := FileAccess.open(out.path_join("cost.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"vendor": RenderingServer.get_video_adapter_vendor(), "device_type": _device_type(),
		"driver_info": Array(OS.get_video_adapter_driver_info()),
		"software": RenderingServer.get_video_adapter_type() == RenderingDevice.DEVICE_TYPE_CPU,
		"api_version": RenderingServer.get_video_adapter_api_version(), "size": [view.size.x, view.size.y],
		"asked": count, "placed": _decals.size(), "drawn": drawn, "fewest_pixels": fewest,
		"limit": int(ProjectSettings.get_setting("rendering/limits/cluster_builder/max_clustered_elements")),
		"rounds": rounds,
	}, "\t"))
	file.close()
	print("BUILD DECAL_COST %d of %d drawn" % [drawn, count])
	quit(0)


func _device_type() -> String:
	match RenderingServer.get_video_adapter_type():
		RenderingDevice.DEVICE_TYPE_DISCRETE_GPU:
			return "discrete"
		RenderingDevice.DEVICE_TYPE_INTEGRATED_GPU:
			return "integrated"
		RenderingDevice.DEVICE_TYPE_VIRTUAL_GPU:
			return "virtual"
		RenderingDevice.DEVICE_TYPE_CPU:
			return "cpu"
		_:
			return "other"


## A floor and a wall behind it that fill the view.
func _level(view: SubViewport) -> Environment:
	var world := WorldEnvironment.new()
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color.WHITE
	world.environment = environment
	view.add_child(world)
	var plaster := StandardMaterial3D.new()
	plaster.albedo_color = Color.BLACK  # nobody's identity
	plaster.metallic_specular = 0.0
	for part: Array in [["Floor", Vector3(30.0, 0.2, 14.0), Vector3(0.0, -0.1, 0.0)], ["Wall", Vector3(30.0, 12.0, 0.2), Vector3(0.0, 6.0, -7.1)]]:
		var group := Node3D.new()
		group.name = part[0]
		view.add_child(group)
		var box := BoxMesh.new()
		box.size = part[1]
		box.material = plaster
		var instance := MeshInstance3D.new()
		instance.mesh = box
		instance.position = part[2]
		group.add_child(instance)
	var camera := Camera3D.new()
	camera.fov = 41.0
	view.add_child(camera)
	camera.look_at_from_position(Vector3(0.0, 6.5, 8.5), Vector3(0.0, 2.65, -5.0))
	camera.make_current()
	return environment


## Two thirds of the decals on the wall, the rest on the floor, inside what the camera sees.
func _scatter(view: SubViewport, count: int, textures: Array[Texture2D]) -> Array[AaaDecalScatter]:
	var on_wall := ceili(count * 2.0 / 3.0)
	var jobs := []
	for part: Array in [["Wall", on_wall, Vector3(0.0, 3.7, -6.9), Vector3(16.0, 6.2, 0.3)], ["Floor", count - on_wall, Vector3(0.0, 0.0, -3.4), Vector3(9.4, 0.4, 5.8)]]:
		# Side by side strips, as one scatter holds MOST_IN_ONE.
		var strips := ceili(float(part[1]) / MOST_IN_ONE)
		for strip in strips:
			var region: Vector3 = part[3]
			region.x /= strips  # the box ends inside the wall: its far side takes none
			@warning_ignore("integer_division")
			var share: int = int(part[1]) * (strip + 1) / strips - int(part[1]) * strip / strips
			jobs.append([part[0], share, part[2] + Vector3(region.x * (strip + 0.5 - strips / 2.0), 0.0, 0.0), region])
	var scatters: Array[AaaDecalScatter] = []
	for i in jobs.size():
		var scatter := AaaDecalScatter.new()
		scatter.textures = textures
		scatter.target = NodePath("../" + String(jobs[i][0]))
		scatter.surfaces = AaaDecalScatter.Surfaces.WALLS if jobs[i][0] == "Wall" else AaaDecalScatter.Surfaces.FLOORS
		scatter.count = jobs[i][1]
		scatter.position = jobs[i][2]
		scatter.region = jobs[i][3]
		scatter.width_range = Vector2(0.25, 0.35)
		scatter.spacing = 0.26
		scatter.scatter_seed = 100 + i
		view.add_child(scatter)
		scatters.append(scatter)
	await process_frame
	await process_frame
	for scatter in scatters:
		_decals.append_array(scatter._decals())
	return scatters


## Decal i's colour. Black, the level's own, is nobody's.
func _identity(i: int) -> Color:
	var code := i + 1
	@warning_ignore("integer_division")
	return Color8(code % LEVELS * 17, code / LEVELS % LEVELS * 17, code / LEVELS / LEVELS * 17)


## How many pixels hold each decal's own colour. A blend of two decals at an edge can look like a third one's colour, so
## a pixel counts only where that decal lies on the screen.
func _count_identities(picture: Image, camera: Camera3D) -> PackedInt32Array:
	var centres := PackedVector2Array()
	var reaches := PackedFloat32Array()
	for decal in _decals:
		var centre := camera.unproject_position(decal.global_position)
		var reach := 0.0
		for corner: Vector2 in [Vector2(1, 1), Vector2(1, -1), Vector2(-1, 1), Vector2(-1, -1)]:
			var at := decal.global_transform * Vector3(corner.x * decal.size.x / 2.0, 0.0, corner.y * decal.size.z / 2.0)
			reach = maxf(reach, centre.distance_to(camera.unproject_position(at)))
		centres.append(centre)
		reaches.append(reach + 1.0)
	picture.convert(Image.FORMAT_RGB8)
	var bytes := picture.get_data()
	var width := picture.get_width()
	var found := PackedInt32Array()
	found.resize(_decals.size())
	for at in range(0, bytes.size(), 3):
		var r := bytes[at]
		var g := bytes[at + 1]
		var b := bytes[at + 2]
		if r | g | b == 0 or (r + 1) % 17 > 2 or (g + 1) % 17 > 2 or (b + 1) % 17 > 2:
			continue
		@warning_ignore("integer_division")
		var index := (r + 1) / 17 + ((g + 1) / 17 + (b + 1) / 17 * LEVELS) * LEVELS - 1
		if index < 0 or index >= found.size():
			continue
		@warning_ignore("integer_division")
		var pixel := Vector2(at / 3 % width, at / 3 / width)
		if pixel.distance_to(centres[index]) <= reaches[index]:
			found[index] += 1
	return found


func _draw(frames: int) -> void:
	for frame in frames:
		await RenderingServer.frame_post_draw
