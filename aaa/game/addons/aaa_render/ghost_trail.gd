extends SceneTree
## The anti-aliasing test scene (P1): a thin bright bar sliding across a dark background at a set speed, seen
## through an orthographic camera, once per anti-aliasing mode. Temporal AA blends in earlier frames, so a moving
## bar drags a trail; `aaa ghost-trail` measures it in pixels against the same pose drawn with no AA (no history).
##
##     godot --path game --script res://addons/aaa_render/ghost_trail.gd -- <dir> <pixels per frame> <mode,...> [alpha]
##
## Modes: off, taa, fxaa, smaa. For each, FRAMES frames of motion, then the last frame (moving.png), then the bar
## held still for SETTLE frames (settled.png: the history caught up). Prints "BUILD GHOSTTRAIL {json}" with the
## pictures and where the bar is (its left and right edge and its top and bottom, in pixels).

const SIZE := Vector2i(640, 360)
const PIXELS_PER_METRE := 40.0  # an orthographic view 9 m high in 360 pixels
const BAR := Vector2(0.1, 4.0)  # metres: 4 pixels wide, 160 high
const FRAMES := 40
## Still frames before settled.png: a multiple of Godot's 16 TAA jitter phases, so the settled frame has the moving
## frame's jitter offset; floor.png comes 16 frames later again (same phase) and gives the noise floor.
const SETTLE := 64
## Frames after floor.png, so a mode takes a multiple of 16 and each starts at the same jitter phase. Just uncovered pixels
## have few samples yet, and how far the stripes behind the bar are off then depends on the phase: with TAA second it
## read as 14 pixels of trail, with TAA first as 0.
const REST := 8


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() not in [3, 4] or args[1].to_float() <= 0.0:
		push_error("usage: ghost_trail.gd -- <dir> <pixels per frame> <mode,...>")
		quit(1)
		return
	var step := args[1].to_float() / PIXELS_PER_METRE
	var viewport := _viewport()
	var bar := viewport.find_child("Bar", true, false) as MeshInstance3D
	if args.size() == 4 and args[3] == "alpha":
		# Transparent materials draw no motion vectors in Godot, so TAA reprojects the history behind them wrongly.
		var material := (bar.mesh as BoxMesh).material as StandardMaterial3D
		material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		material.albedo_color.a = 0.99
	var results := {}
	for mode in args[2].split(","):
		if not _set_mode(viewport, mode):
			push_error("ghost_trail: unknown mode %s (off, taa, fxaa, smaa; taa needs Forward+)" % mode)
			quit(1)
			return
		var folder := args[0].path_join(mode)
		DirAccess.make_dir_recursive_absolute(folder)
		# Every speed ends with the bar 30 % right of centre (fast ones start off-screen), so the trail behind it
		# has the same room to show.
		var start := float(SIZE.x) / PIXELS_PER_METRE * 0.3 - step * (FRAMES - 1)
		for i in FRAMES:
			bar.position.x = start + step * i
			await RenderingServer.frame_post_draw
		viewport.get_texture().get_image().save_png(folder.path_join("moving.png"))
		for i in SETTLE:
			await RenderingServer.frame_post_draw
		viewport.get_texture().get_image().save_png(folder.path_join("settled.png"))
		for i in 16:
			await RenderingServer.frame_post_draw
		viewport.get_texture().get_image().save_png(folder.path_join("floor.png"))
		for i in REST:
			await RenderingServer.frame_post_draw
		var centre := float(SIZE.x) / 2.0 + bar.position.x * PIXELS_PER_METRE
		results[mode] = {"moving": folder.path_join("moving.png"), "settled": folder.path_join("settled.png"),
				"floor": folder.path_join("floor.png"), "start_px": float(SIZE.x) / 2.0 + start * PIXELS_PER_METRE,
				"bar_left": centre - BAR.x * PIXELS_PER_METRE / 2.0, "bar_right": centre + BAR.x * PIXELS_PER_METRE / 2.0,
				"bar_top": float(SIZE.y) / 2.0 - BAR.y * PIXELS_PER_METRE / 2.0,
				"bar_bottom": float(SIZE.y) / 2.0 + BAR.y * PIXELS_PER_METRE / 2.0}
	print("BUILD GHOSTTRAIL " + JSON.stringify({"pixels_per_frame": args[1].to_float(), "modes": results}))
	quit(0)


func _set_mode(viewport: SubViewport, mode: String) -> bool:
	if mode == "taa" and RenderingServer.get_current_rendering_method() != "forward_plus":
		return false  # Godot's TAA is Forward+ only: elsewhere it is silently off and would read as no trail
	viewport.use_taa = mode == "taa"
	match mode:
		"off", "taa":
			viewport.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
		"fxaa":
			viewport.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA
		"smaa":
			viewport.screen_space_aa = Viewport.SCREEN_SPACE_AA_SMAA
		_:
			return false
	return true


func _viewport() -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = SIZE
	viewport.own_world_3d = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.08, 0.08, 0.08)
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	# A striped board behind the bar: TAA clamps its history to the colours around each pixel, so over a flat
	# background a trail is clamped away at once; over detail (as in a real scene) the clamp is wide and it shows.
	var board := MeshInstance3D.new()
	var quad := QuadMesh.new()
	quad.size = Vector2(SIZE) / PIXELS_PER_METRE
	var stripes := StandardMaterial3D.new()
	stripes.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	stripes.albedo_texture = _stripes()
	stripes.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
	quad.material = stripes
	board.mesh = quad
	board.position.z = -1.0
	viewport.add_child(board)
	var bar := MeshInstance3D.new()
	bar.name = "Bar"
	var box := BoxMesh.new()
	box.size = Vector3(BAR.x, BAR.y, 0.1)
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = Color(0.9, 0.9, 0.9)
	box.material = material
	bar.mesh = box
	viewport.add_child(bar)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = float(SIZE.y) / PIXELS_PER_METRE  # keep_height: the size is the view's height in metres
	camera.position = Vector3(0, 0, 5)
	viewport.add_child(camera)
	camera.current = true
	return viewport


## Vertical stripes one screen pixel per texel (the board is exactly the view), 3 pixels dark, 3 light.
func _stripes() -> ImageTexture:
	var image := Image.create(SIZE.x, 8, false, Image.FORMAT_RGB8)
	for x in SIZE.x:
		var value := 0.15 if (x / 3) % 2 == 0 else 0.45
		for y in 8:
			image.set_pixel(x, y, Color(value, value, value))
	return ImageTexture.create_from_image(image)
