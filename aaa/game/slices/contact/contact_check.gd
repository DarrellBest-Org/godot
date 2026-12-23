extends SceneTree
## Renders the contact-shadow test scene (contact_scene.gd) and saves the frames, for tests/test_contact_shadows.py and
## tools to measure:
##
##     godot --path game --script res://slices/contact/contact_check.gd -- <out dir> [cases.json]
##
## (Needs a renderer.) Every case is one frame: its shadow map, its AaaContactShadows (or none) and its light. Without a
## file it draws CASES; a file holds a list of the same dictionaries, to try settings. Prints "BUILD CONTACT {json}":
## the files, each contact patch and the open floor as pixels [x, y, width, height], the work of the cases that count it,
## and each case's median GPU time over the later half of its frames (real on a GPU, meaningless on llvmpipe; ask for 60
## frames or more, and do not count in the same case).

const SIZE := Vector2i(960, 540)
## How much further off than ContactScene's near camera most cases look from: 11.8 m, in the pool sun's third cascade,
## where a shadow texel is centimetres wide.
const FAR := 3.0

## name; effect: properties of AaaContactShadows (missing: no compositor at all); sun, viewport: properties to set;
## count: count the effect's work (AaaContactShadows.count_work; slow); frames: how many to draw (5) before the picture;
## grow: draw at half size first, then resize; tight: AaaShadowTuning on the sun; elevation: the sun's, in degrees; atlas: shadow atlas size; light: "sun" (default), "none", "omni" or "spot"; reference: the fine shadow map.
const CASES: Array[Dictionary] = [
	{"name": "off"},
	{"name": "zero", "effect": {"strength": 0.0}},
	{"name": "on", "effect": {}, "count": true},
	{"name": "every_pixel", "effect": {"cull": false}, "count": true},
	{"name": "medium", "effect": {"quality": AaaContactShadows.Quality.MEDIUM}, "count": true},
	{"name": "low_quality", "effect": {"quality": AaaContactShadows.Quality.LOW}, "count": true},
	{"name": "half", "effect": {"resolution_scale": 0.5}, "count": true},
	{"name": "grown", "effect": {}, "grow": true},
	{"name": "wide_blur", "effect": {"blur": 3.0}, "count": true},
	{"name": "wide_blur_every_pixel", "effect": {"blur": 3.0, "cull": false}},
	{"name": "mask", "effect": {"show_shadow": true}},
	{"name": "reference", "reference": true},
	{"name": "shade", "light": "none"},
	{"name": "near_off", "times": 1.0},
	{"name": "near_on", "times": 1.0, "effect": {}, "count": true},
	{"name": "near_every_pixel", "times": 1.0, "effect": {"cull": false}, "count": true},
	{"name": "near_reference", "times": 1.0, "reference": true},
	{"name": "msaa_off", "viewport": {"msaa_3d": Viewport.MSAA_4X}},
	{"name": "msaa_on", "viewport": {"msaa_3d": Viewport.MSAA_4X}, "effect": {}, "count": true},
	{"name": "msaa_every_pixel", "viewport": {"msaa_3d": Viewport.MSAA_4X}, "effect": {"cull": false}},
	{"name": "low_off", "viewport": {"scaling_3d_scale": 0.75}, "atlas": 2048},
	{"name": "low_on", "viewport": {"scaling_3d_scale": 0.75}, "atlas": 2048, "effect": {}},
	{"name": "tight_off", "tight": true},
	{"name": "tight_on", "tight": true, "effect": {}},
	{"name": "bare_off", "props": false},
	{"name": "bare_on", "props": false, "effect": {}, "count": true},
	{"name": "bare_msaa_off", "props": false, "viewport": {"msaa_3d": Viewport.MSAA_4X}},
	{"name": "bare_msaa_on", "props": false, "viewport": {"msaa_3d": Viewport.MSAA_4X}, "effect": {}},
	{"name": "omni_off", "light": "omni"},
	{"name": "omni_on", "light": "omni", "effect": {}},
	{"name": "omni_every_pixel", "light": "omni", "effect": {"cull": false}},
	{"name": "spot_off", "light": "spot"},
	{"name": "spot_on", "light": "spot", "effect": {}},
]

var _work := {}
var _gpu_ms := {}


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty() or args.size() > 2:
		push_error("usage: contact_check.gd -- <out dir> [cases.json]")
		quit(1)
		return
	var cases: Array = CASES
	if args.size() == 2:
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
		if not parsed is Array:
			push_error("contact_check: %s is not a JSON list" % args[1])
			quit(1)
			return
		cases = parsed
	DirAccess.make_dir_recursive_absolute(args[0])
	var files := []
	for case: Dictionary in cases:
		files.append(await _draw(case, args[0]))
	var scene := ContactScene.new()
	var patches := {}
	for times: float in [1.0, FAR]:
		scene.view_from(times)
		var here := {"open": _numbers(scene.pixels_of(ContactScene.OPEN_FLOOR, SIZE))}
		for contact in ContactScene.CONTACTS:
			here[contact] = _numbers(scene.pixels_of(ContactScene.CONTACTS[contact], SIZE))
		patches["near" if times == 1.0 else "far"] = here
	scene.free()
	print("BUILD CONTACT " + JSON.stringify({"files": files, "size": [SIZE.x, SIZE.y], "patches": patches,
		"work": _work, "gpu_ms": _gpu_ms, "quality": _quality()}))
	quit(0)


## What AaaContactShadows.quality sets and reads: by default, by preset, after a change of its own, and if a scene saves it.
func _quality() -> Dictionary:
	var contact := AaaContactShadows.new()
	var found := {"default": contact.quality, "presets": {}}
	for preset in AaaContactShadows.PRESETS:
		contact.quality = preset
		found["presets"][preset] = [contact.quality, contact.steps, contact.resolution_scale, contact.blur]
	contact.steps = 20
	found["custom"] = contact.quality
	for property in contact.get_property_list():
		if property["name"] == "quality":
			found["stored"] = property["usage"] & PROPERTY_USAGE_STORAGE
	return found


## One case in a viewport of its own, so nothing carries over from the last.
func _draw(case: Dictionary, out_dir: String) -> String:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	var scene := ContactScene.new()
	viewport.add_child(scene)
	root.add_child(viewport)
	var times := float(case.get("times", FAR))
	scene.view_from(times)
	var light: Light3D = scene.sun
	match case.get("light", "sun"):
		"none":
			scene.sun.visible = false
		"omni", "spot":
			scene.sun.visible = false
			light = _lamp(case["light"])
			scene.add_child(light)
	if case.has("elevation"):
		var level := Vector3(ContactScene.TO_SUN.x, 0.0, ContactScene.TO_SUN.z).normalized()
		var up := deg_to_rad(case["elevation"])
		scene.sun.basis = Basis.looking_at(-(level * cos(up) + Vector3.UP * sin(up)))
	if not case.get("props", true):
		for prop in scene.props:
			prop.visible = false
	var atlas := int(case.get("atlas", 4096))
	if case.get("reference", false):
		# Every texel about a millimetre, so next to no bias is needed and the shadow starts at the contact.
		atlas = 16384
		scene.sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
		scene.sun.directional_shadow_max_distance = 4.0 * times + 5.0
		scene.sun.shadow_bias = 0.02
		scene.sun.shadow_normal_bias = 1.0
		scene.sun.shadow_blur = 0.5
		scene.sun.light_angular_distance = 0.0
	RenderingServer.directional_shadow_atlas_set_size(atlas, case.get("atlas_16_bits", atlas <= 8192))
	RenderingServer.directional_soft_shadow_filter_set_quality(int(case.get("filter", 3)))
	if case.get("tight", false):
		AaaShadowTuning.tighten(scene.sun)
	# The engine's own contact shadows (fork master only; stock and aaa/4.7 ignore these). Measure one case per process:
	# toggling the setting between cases in one process gave order-dependent frames.
	ProjectSettings.set_setting("rendering/lights_and_shadows/contact_shadow/enabled", case.get("engine", false))
	if case.get("engine", false):
		ProjectSettings.set_setting("rendering/lights_and_shadows/contact_shadow/shadow_length", int(case.get("length", 2)))
		light.set("shadow_contact_shadows_allow", true)
	_set_all(light, case.get("sun", {}))
	_set_all(viewport, case.get("viewport", {}))
	var contact: AaaContactShadows = null
	if case.has("effect"):
		contact = AaaContactShadows.new()
		contact.count_work = case.get("count", false)
		contact.follow(light)
		contact.fill_from(scene.environment)
		_set_all(contact, case["effect"])
		var compositor := Compositor.new()
		compositor.compositor_effects = [contact]
		scene.camera.compositor = compositor
	if case.get("grow", false):
		viewport.size = SIZE / 2
		for i in 2:
			await RenderingServer.frame_post_draw
		viewport.size = SIZE
	RenderingServer.viewport_set_measure_render_time(viewport.get_viewport_rid(), true)
	var frames := int(case.get("frames", 5))
	var times_ms: Array[float] = []
	for i in frames:
		await RenderingServer.frame_post_draw
		if i >= frames / 2:
			times_ms.append(RenderingServer.viewport_get_measured_render_time_gpu(viewport.get_viewport_rid()))
	times_ms.sort()
	_gpu_ms[case["name"]] = times_ms[times_ms.size() / 2]
	if contact != null and contact.count_work:
		_work[case["name"]] = contact.work
	var file := "%s.png" % case["name"]
	viewport.get_texture().get_image().save_png(out_dir.path_join(file))
	viewport.queue_free()
	await process_frame
	return file


func _lamp(kind: String) -> Light3D:
	var at := Vector3(-1.2, 1.1, -1.4)
	if kind == "omni":
		var omni := OmniLight3D.new()
		omni.omni_range = 8.0
		omni.position = at
		omni.light_energy = 6.0
		omni.shadow_enabled = true
		return omni
	var spot := SpotLight3D.new()
	spot.spot_range = 8.0
	spot.spot_angle = 50.0
	spot.light_energy = 6.0
	spot.shadow_enabled = true
	spot.look_at_from_position(at, Vector3(0.3, 0.0, 0.2))
	return spot


func _set_all(target: Object, properties: Dictionary) -> void:
	for property: String in properties:
		target.set(property, properties[property])


func _numbers(patch: Rect2i) -> Array:
	return [patch.position.x, patch.position.y, patch.size.x, patch.size.y]
