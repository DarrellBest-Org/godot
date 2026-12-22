extends SceneTree
## Checks octahedral impostors (impostor.gdshader, `aaa impostor`) against the model they stand for.
##
##     godot --headless --path game --script res://addons/aaa_render/impostor_check.gd -- model res://<dir>/m.tscn
##         saves a test model: a trunk, a canopy, a red box toward +X, a blue box toward -Z (so a turned or
##         mirrored frame shows) and an alpha-cut card with holes (so the cut-out survives the bake)
##     godot --path game --script res://addons/aaa_render/impostor_check.gd -- compare <model> <impostor> <dir>
##         (with a renderer) draws both from far off, from directions between the baked frames, under the same sun,
##         and prints "BUILD IMPOSTORCHECK {json}": per view, how well the silhouettes overlap (intersection over
##         union) and the mean colour difference where both cover; pictures (model | impostor) go to <dir>.
##     godot --headless --path game --script res://addons/aaa_render/impostor_check.gd -- canopy res://<dir>/c.tscn
##         saves a leafy test tree: a trunk and CANOPY_CARDS alpha-cut leaf cards filling an ellipsoid (it shades itself)
##     godot --path game --script res://addons/aaa_render/impostor_check.gd -- light <model> <impostor> <dir>
##         (with a renderer) both under a shadow-casting sun behind the camera, to its side, against it and high up,
##         with the shadows on, with them off and with the ambient light alone; prints "BUILD IMPOSTORLIGHT {json}":
##         each one's mean luminance over the pixels it covers, the difference in stops (above 0: the impostor is
##         brighter; "stops_past_shadows": the unshadowed impostor against the shadowed model) and the contrast (stops from its 15th to its 85th percentile block); pictures go to <dir>.
##     godot --path game --script res://addons/aaa_render/impostor_check.gd -- swap <model> <impostor> <dir> <fade>
##         (with a renderer) the model drawn up to a swap distance and the impostor beyond it (visibility ranges,
##         fade "off" = hard swap, "self" = dithered crossfade over the margin), the camera dollying from 0.8 to 1.2
##         times that distance, one picture a frame into <dir>; prints "BUILD IMPOSTORSWAP {json}" (the frames and
##         the distances). `aaa impostor-swap` scores the frames' POP.
##     godot --path game --script res://addons/aaa_render/impostor_check.gd -- bench <model> <impostor> <side> <dir>
##         (with a renderer) side x side copies on a ground plane under a shadow-casting sun, seen from far off,
##         as meshes and then as impostors: prints "BUILD IMPOSTORBENCH {json}" with the GPU time per frame
##         (median of 120 frames) and the triangles drawn; a picture of each goes to <dir>.

const SIZE := 256
## A narrow view from about 20 radii away: impostors stand in for far-off models, where perspective inside the
## model is small (the frames are orthographic). A close wide view measures perspective, not the impostor.
const FOV := 6.0
## Orthographic views: the model this many radii off the camera's centre, in a picture WIDE squares wide.
const OFF_CENTRE := 20.0
const WIDE := 21
## [yaw, pitch, orthographic] in degrees: between frames of a 12 x 12 grid, all round, from higher up, almost from
## the top, and two through an orthographic camera moved sideways (as a directional light's shadow camera is:
## the model off its centre must still be seen along the camera's axis).
const VIEWS := [
	[20.0, 8.0, false], [75.0, 15.0, false], [140.0, 5.0, false], [205.0, 20.0, false], [290.0, 12.0, false],
	[330.0, 50.0, false], [100.0, 85.0, false], [60.0, 10.0, true], [250.0, 30.0, true],
]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() == 2 and args[0] == "model":
		quit(_save_model(args[1]))
	elif args.size() == 2 and args[0] == "shader-model":
		quit(_save_shader_model(args[1]))
	elif args.size() == 2 and args[0] == "canopy":
		quit(_save_canopy(args[1]))
	elif args.size() == 4 and args[0] == "light":
		quit(await _light(args[1], args[2], args[3]))
	elif args.size() == 4 and args[0] == "compare":
		quit(await _compare(args[1], args[2], args[3]))
	elif args.size() == 5 and args[0] == "swap":
		quit(await _swap(args[1], args[2], args[3], args[4]))
	elif args.size() == 5 and args[0] == "bench":
		quit(await _bench(args[1], args[2], int(args[3]), args[4]))
	else:
		push_error("usage: impostor_check.gd -- model <res:// out> | compare <model> <impostor> <dir>")
		quit(1)


func _part(mesh: Mesh, colour: Color, at: Vector3) -> MeshInstance3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = colour
	material.roughness = 0.9
	var part := MeshInstance3D.new()
	part.mesh = mesh
	part.position = at
	part.material_override = material
	return part


func _save_model(path: String) -> int:
	var model := Node3D.new()
	model.name = "ImpostorTestModel"
	var trunk := CylinderMesh.new()
	trunk.top_radius = 0.12
	trunk.bottom_radius = 0.18
	trunk.height = 1.6
	var canopy := SphereMesh.new()
	canopy.radius = 0.7
	canopy.height = 1.2
	var box := BoxMesh.new()
	box.size = Vector3(0.4, 0.4, 0.4)
	var parts: Array[MeshInstance3D] = [
		_part(trunk, Color(0.35, 0.25, 0.18), Vector3(0.0, 0.8, 0.0)),
		_part(canopy, Color(0.25, 0.55, 0.2), Vector3(0.0, 1.9, 0.0)),
		_part(box, Color(0.85, 0.15, 0.1), Vector3(0.65, 1.0, 0.0)),
		_part(box, Color(0.1, 0.2, 0.85), Vector3(0.0, 0.6, -0.65)),
	]
	# A card with square holes, alpha-cut like a foliage card.
	var holes := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			var open := (x / 16 + y / 16) % 2 == 1
			holes.set_pixel(x, y, Color(0.9, 0.8, 0.2, 0.0 if open else 1.0))
	var card_material := StandardMaterial3D.new()
	card_material.albedo_texture = ImageTexture.create_from_image(holes)
	card_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	card_material.alpha_scissor_threshold = 0.5
	card_material.cull_mode = BaseMaterial3D.CULL_DISABLED
	card_material.texture_filter = BaseMaterial3D.TEXTURE_FILTER_NEAREST
	var quad := QuadMesh.new()
	quad.size = Vector2(1.2, 1.2)  # large: its back face (lit through the flipped normal) must count in the score
	var card := MeshInstance3D.new()
	card.mesh = quad
	card.position = Vector3(-0.75, 1.3, 0.2)
	card.rotation_degrees = Vector3(0.0, 30.0, 0.0)
	card.material_override = card_material
	parts.append(card)
	for part in parts:
		model.add_child(part)
		part.owner = model
	var packed := PackedScene.new()
	packed.pack(model)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var error := ResourceSaver.save(packed, path)
	model.free()
	print("BUILD IMPOSTORMODEL " + path)
	return 0 if error == OK else 1


## A red disc on a clear card, drawn by a ShaderMaterial (wind foliage and the like): no BaseMaterial3D fields to read.
func _save_shader_model(path: String) -> int:
	var disc := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			var inside := Vector2(x - 31.5, y - 31.5).length() < 28.0
			disc.set_pixel(x, y, Color(0.9, 0.05, 0.05, 1.0 if inside else 0.0))
	var shader := Shader.new()
	shader.code = """
shader_type spatial;
render_mode cull_disabled;
uniform sampler2D albedo_texture : source_color, filter_nearest;
void fragment() {
	vec4 c = texture(albedo_texture, UV);
	ALBEDO = c.rgb;
	ALPHA = c.a;
	ALPHA_SCISSOR_THRESHOLD = 0.5;
}
"""
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter("albedo_texture", ImageTexture.create_from_image(disc))
	var quad := QuadMesh.new()
	quad.size = Vector2(1.0, 1.0)
	var card := MeshInstance3D.new()
	card.name = "ShaderCard"
	card.mesh = quad
	card.material_override = material
	var model := Node3D.new()
	model.name = "ImpostorShaderModel"
	model.add_child(card)
	card.owner = model
	var packed := PackedScene.new()
	packed.pack(model)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var error := ResourceSaver.save(packed, path)
	model.free()
	print("BUILD IMPOSTORMODEL " + path)
	return 0 if error == OK else 1


const CANOPY_CARDS := 1600
const CANOPY_RADII := Vector3(2.0, 1.5, 2.0)


## A trunk and a canopy of leaf cards (one mesh, seeded), dense enough that most of its leaves are in its own shade.
func _save_canopy(path: String) -> int:
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	# Four leaves on a clear card.
	var leaves := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			var at := Vector2((x % 32) - 15.5, (y % 32) - 15.5)
			var inside := (at / Vector2(9.0, 15.0)).length() < 1.0
			leaves.set_pixel(x, y, Color(0.32, 0.46, 0.16, 1.0 if inside else 0.0))
	leaves.generate_mipmaps()
	var leaf := StandardMaterial3D.new()
	leaf.albedo_texture = ImageTexture.create_from_image(leaves)
	leaf.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
	leaf.cull_mode = BaseMaterial3D.CULL_DISABLED
	leaf.roughness = 0.9
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for _i in CANOPY_CARDS:
		var at := Vector3(rng.randfn(), rng.randfn(), rng.randfn()).normalized() * pow(rng.randf(), 1.0 / 3.0)
		var turn := Basis.from_euler(Vector3(rng.randf(), rng.randf(), rng.randf()) * TAU)
		var middle := Vector3(0.0, 3.2, 0.0) + at * CANOPY_RADII
		for corner: Vector2 in [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 0), Vector2(1, 1), Vector2(0, 1)]:
			tool.set_uv(corner)
			tool.set_normal(turn.z)
			tool.add_vertex(middle + turn * Vector3(corner.x - 0.5, 0.5 - corner.y, 0.0) * 0.4)
	var canopy := MeshInstance3D.new()
	canopy.name = "Canopy"
	canopy.mesh = tool.commit()
	(canopy.mesh as ArrayMesh).surface_set_material(0, leaf)
	var trunk := CylinderMesh.new()
	trunk.top_radius = 0.12
	trunk.bottom_radius = 0.2
	trunk.height = 3.0
	var model := Node3D.new()
	model.name = "ImpostorTestCanopy"
	for part: MeshInstance3D in [canopy, _part(trunk, Color(0.3, 0.22, 0.16), Vector3(0.0, 1.5, 0.0))]:
		model.add_child(part)
		part.owner = model
	var packed := PackedScene.new()
	packed.pack(model)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path.get_base_dir()))
	var error := ResourceSaver.save(packed, path)
	model.free()
	print("BUILD IMPOSTORMODEL " + path)
	return 0 if error == OK else 1


func _viewport(subject: Node3D) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.own_world_3d = true
	viewport.transparent_bg = true
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_CLEAR_COLOR
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.45, 0.5, 0.6)
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 40.0, 0.0)
	sun.light_energy = 1.2
	# Shadows on: the model shadows itself, and the impostor must too, from the surface its frames show; lit on a
	# flat quad it was shadowed in straight-edged wedges where its camera and shadow quads cross (PR 15 review).
	sun.shadow_enabled = true
	viewport.add_child(sun)
	viewport.add_child(subject)
	var camera := Camera3D.new()
	camera.fov = FOV
	viewport.add_child(camera)
	camera.current = true
	return viewport


func _compare(model_path: String, impostor_path: String, out_dir: String) -> int:
	var model := (load(model_path) as PackedScene).instantiate() as Node3D
	var impostor := (load(impostor_path) as PackedScene).instantiate() as Node3D
	var material := ((impostor as MeshInstance3D).mesh as QuadMesh).material as ShaderMaterial
	var center: Vector3 = material.get_shader_parameter("center")
	var radius: float = material.get_shader_parameter("radius")
	var viewports := [_viewport(model), _viewport(impostor)]
	DirAccess.make_dir_recursive_absolute(out_dir)
	var results := []
	for view: Array in VIEWS:
		var direction := Basis.from_euler(Vector3(deg_to_rad(-view[1]), deg_to_rad(view[0]), 0.0)) * Vector3.BACK
		var distance := radius / sin(deg_to_rad(FOV / 2.0)) * 1.05  # the bounding sphere fills the view
		for viewport: SubViewport in viewports:
			var camera := viewport.get_camera_3d()
			camera.look_at_from_position(center + direction * distance, center)
			camera.projection = Camera3D.PROJECTION_ORTHOGONAL if view[2] else Camera3D.PROJECTION_PERSPECTIVE
			camera.size = radius * 2.1
			# Orthographic: a wide picture whose centre is OFF_CENTRE radii to the side, so the model sits near its
			# left edge, as a far tree does in a directional light's shadow cascade. Its square is cropped below.
			viewport.size = Vector2i(SIZE * WIDE, SIZE) if view[2] else Vector2i(SIZE, SIZE)
			if view[2]:
				camera.global_position += camera.global_basis.x * radius * OFF_CENTRE
		await RenderingServer.frame_post_draw
		await RenderingServer.frame_post_draw
		await RenderingServer.frame_post_draw
		var pictures: Array[Image] = []
		for viewport: SubViewport in viewports:
			var picture := viewport.get_texture().get_image()
			picture.convert(Image.FORMAT_RGBA8)
			if view[2]:
				var model_x := int(SIZE * WIDE / 2.0 - OFF_CENTRE / 2.1 * SIZE)
				picture = picture.get_region(Rect2i(model_x - SIZE / 2, 0, SIZE, SIZE))
			pictures.append(picture)
		var both := 0
		var either := 0
		var difference := 0.0
		for y in SIZE:
			for x in SIZE:
				var a := pictures[0].get_pixel(x, y)
				var b := pictures[1].get_pixel(x, y)
				var in_a := a.a > 0.5
				var in_b := b.a > 0.5
				if in_a or in_b:
					either += 1
				if in_a and in_b:
					both += 1
					difference += (absf(a.r - b.r) + absf(a.g - b.g) + absf(a.b - b.b)) / 3.0
		var blocks := _block_difference(pictures[0], pictures[1])
		var pair := Image.create_empty(SIZE * 2, SIZE, false, Image.FORMAT_RGBA8)
		pair.blit_rect(pictures[0], Rect2i(0, 0, SIZE, SIZE), Vector2i.ZERO)
		pair.blit_rect(pictures[1], Rect2i(0, 0, SIZE, SIZE), Vector2i(SIZE, 0))
		pair.save_png(out_dir.path_join("view_%d_%d%s.png" % [int(view[0]), int(view[1]), "_ortho" if view[2] else ""]))
		results.append({
			"yaw": view[0],
			"pitch": view[1],
			"orthographic": view[2],
			"iou": float(both) / float(maxi(either, 1)),
			"colour_difference": difference / float(maxi(both, 1)),
			"colour_difference_blocks": blocks,
			"model_pixels": either,
		})
	print("BUILD IMPOSTORCHECK " + JSON.stringify({"views": results}))
	for viewport: SubViewport in viewports:
		viewport.queue_free()
	await process_frame
	return 0


## The camera's [yaw, pitch] for the lighting check, between the baked frames, and the sun's [name, yaw, pitch]
## relative to the camera's yaw.
const LIGHT_VIEWS := [[20.0, 8.0], [205.0, 14.0]]
const LIGHT_SUNS := [["behind_camera", 15.0, 35.0], ["side", 100.0, 30.0], ["against", 165.0, 35.0], ["high", 60.0, 70.0]]


func _light(model_path: String, impostor_path: String, out_dir: String) -> int:
	var impostor := (load(impostor_path) as PackedScene).instantiate() as Node3D
	var material := ((impostor as MeshInstance3D).mesh as QuadMesh).material as ShaderMaterial
	var center: Vector3 = material.get_shader_parameter("center")
	var radius: float = material.get_shader_parameter("radius")
	var distance := radius / sin(deg_to_rad(FOV / 2.0)) * 1.05
	var model := (load(model_path) as PackedScene).instantiate() as Node3D
	_read_textures_unfiltered(model)
	var viewports := [_viewport(model), _viewport(impostor)]
	var suns: Array[DirectionalLight3D] = []
	for viewport: SubViewport in viewports:
		viewport.use_hdr_2d = true  # linear, unclipped pixels
		viewport.get_camera_3d().far = distance * 2.0
		var sun := viewport.find_children("*", "DirectionalLight3D", false, false)[0] as DirectionalLight3D
		sun.light_energy = 3.0
		# One cascade that reaches past the model, however far off it is, and does not fade out over it.
		sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
		sun.directional_shadow_max_distance = distance + radius * 2.0
		sun.directional_shadow_fade_start = 1.0
		suns.append(sun)
	DirAccess.make_dir_recursive_absolute(out_dir)
	var results := []
	for view: Array in LIGHT_VIEWS:
		var direction := Basis.from_euler(Vector3(deg_to_rad(-view[1]), deg_to_rad(view[0]), 0.0)) * Vector3.BACK
		for viewport: SubViewport in viewports:
			viewport.get_camera_3d().look_at_from_position(center + direction * distance, center)
		var shaded_model := 0.0
		for sun_case: Array in LIGHT_SUNS + [["none", 0.0, 0.0]]:
			for shadows: bool in ([true, false] if sun_case[0] != "none" else [false]):
				for sun in suns:
					sun.visible = sun_case[0] != "none"
					sun.shadow_enabled = shadows
					sun.rotation_degrees = Vector3(-sun_case[2], view[0] + sun_case[1], 0.0)
				for _i in 3:
					await RenderingServer.frame_post_draw
				var name := "%d_%s%s" % [int(view[0]), sun_case[0], "" if shadows else "_unshadowed"]
				var result := {"yaw": view[0], "sun": sun_case[0], "shadows": shadows}
				var stats := []
				for i in 2:
					var picture := (viewports[i] as SubViewport).get_texture().get_image()
					stats.append(_luminance(picture))
					for y in SIZE:
						for x in SIZE:
							picture.set_pixel(x, y, picture.get_pixel(x, y).clamp().linear_to_srgb())
					picture.convert(Image.FORMAT_RGBA8)
					picture.save_png(out_dir.path_join("%s_%s.png" % [name, ["model", "impostor"][i]]))
				result["model"] = stats[0]
				result["impostor"] = stats[1]
				result["stops"] = log(maxf(stats[1]["mean"], 1e-6) / maxf(stats[0]["mean"], 1e-6)) / log(2.0)
				# Past the sun's shadow distance the impostor has only its own shade: it against the shaded model.
				if shadows:
					shaded_model = stats[0]["mean"]
				elif sun_case[0] != "none":
					result["stops_past_shadows"] = log(maxf(stats[1]["mean"], 1e-6) / maxf(shaded_model, 1e-6)) / log(2.0)
				results.append(result)
	print("BUILD IMPOSTORLIGHT " + JSON.stringify({"views": results}))
	for viewport: SubViewport in viewports:
		viewport.queue_free()
	await process_frame
	return 0


## The model this far off reads the small mips of its textures, and a leaf texture on a black background (Poly Haven's
## glTF leaves) goes dark there. Read without mipmaps, a pixel is one true sample of the surface: noisy, but its mean
## over the picture is the model's.
func _read_textures_unfiltered(model: Node3D) -> void:
	for node: MeshInstance3D in model.find_children("*", "MeshInstance3D", true, false):
		for surface in node.mesh.get_surface_count():
			var material := node.get_active_material(surface)
			if material is BaseMaterial3D:
				(material as BaseMaterial3D).texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR


## Mean linear luminance over the covered pixels, how many there are, and the contrast: stops between the 15th and
## the 85th percentile of BLOCK x BLOCK averages (blocks at least half covered).
func _luminance(picture: Image) -> Dictionary:
	var total := 0.0
	var covered := 0
	var blocks := PackedFloat64Array()
	for by in range(0, SIZE, BLOCK):
		for bx in range(0, SIZE, BLOCK):
			var sum := 0.0
			var count := 0
			for y in range(by, by + BLOCK):
				for x in range(bx, bx + BLOCK):
					var c := picture.get_pixel(x, y)
					if c.a > 0.5:
						sum += c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722
						count += 1
			total += sum
			covered += count
			if count * 2 >= BLOCK * BLOCK:
				blocks.append(sum / count)
	blocks.sort()
	var contrast := 0.0
	if blocks.size() > 0:
		var low := blocks[int(blocks.size() * 0.15)]
		contrast = log(maxf(blocks[int(blocks.size() * 0.85)], 1e-6) / maxf(low, 1e-6)) / log(2.0)
	return {"mean": total / maxi(covered, 1), "pixels": covered, "contrast": contrast}


## Frames of the swap dolly, and how far it runs either side of the swap distance.
const SWAP_FRAMES := 90
const SWAP_SPAN := 0.2
## The swap distance in radii: about where a 20 m tree fills a few percent of a 1080p frame at 70 degrees.
const SWAP_RADII := 12.0
## Godot's fade modes: "off" swaps in one frame, "self" dither-fades the impostor in over the margin while the
## model pops, "dependencies" dither-crossfades the impostor out and the model (its visibility children) in.
const FADES := {"off": GeometryInstance3D.VISIBILITY_RANGE_FADE_DISABLED,
		"self": GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF,
		"dependencies": GeometryInstance3D.VISIBILITY_RANGE_FADE_DEPENDENCIES}


func _swap(model_path: String, impostor_path: String, out_dir: String, fade: String) -> int:
	if fade not in FADES:
		push_error("fade must be one of %s" % [FADES.keys()])
		return 1
	var model := (load(model_path) as PackedScene).instantiate() as Node3D
	var impostor := (load(impostor_path) as PackedScene).instantiate() as GeometryInstance3D
	var material := ((impostor as MeshInstance3D).mesh as QuadMesh).material as ShaderMaterial
	var center: Vector3 = material.get_shader_parameter("center")
	var radius: float = material.get_shader_parameter("radius")
	var distance := radius * SWAP_RADII
	var margin := distance * 0.1
	var subject := Node3D.new()
	subject.add_child(model)
	subject.add_child(impostor)
	# One swap distance for the whole model, the way Godot does HLOD: the impostor has the range, and every part
	# of the model has it as visibility_parent, so the parts show exactly while the impostor is hidden by it.
	impostor.visibility_range_begin = distance
	impostor.visibility_range_begin_margin = margin
	impostor.visibility_range_fade_mode = FADES[fade]
	var parts: Array[Node] = model.find_children("*", "GeometryInstance3D", true, false)
	if model is GeometryInstance3D:
		parts.append(model)
	var ground := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2.ONE * distance * 4.0
	ground.mesh = plane
	subject.add_child(ground)
	var viewport := _viewport(subject)
	viewport.size = Vector2i(640, 360)
	viewport.transparent_bg = false
	for part: GeometryInstance3D in parts:
		part.visibility_parent = part.get_path_to(impostor)
	var camera := viewport.get_camera_3d()
	camera.fov = 2.0 * rad_to_deg(atan(radius / distance))  # the bounding sphere fills the frame height at the swap
	camera.far = distance * 4.0
	DirAccess.make_dir_recursive_absolute(out_dir)
	var direction := Vector3(0.6, 0.25, 1.0).normalized()
	var frames: Array[String] = []
	var distances: Array[float] = []
	for i in SWAP_FRAMES + 20:
		var t := clampf(float(i - 20) / float(SWAP_FRAMES - 1), 0.0, 1.0)  # 20 still frames first: shaders, shadows
		var away := distance * lerpf(1.0 - SWAP_SPAN, 1.0 + SWAP_SPAN, t)
		camera.look_at_from_position(center + direction * away, center)
		await RenderingServer.frame_post_draw
		if i < 20:
			continue
		var path := out_dir.path_join("frame_%04d.png" % (i - 20))
		viewport.get_texture().get_image().save_png(path)
		frames.append(path)
		# Distance to the impostor's node origin. Observed (RTX 3080, 2026-12-21): the hard swap lands on the frame
		# this reaches distance + margin; the distance to the nearest point of its custom AABB, which
		# renderer_scene_cull.cpp's _visibility_range_check reads, would put it 16 frames later. Unresolved.
		distances.append(camera.global_position.distance_to(impostor.global_position))
	print("BUILD IMPOSTORSWAP " + JSON.stringify({"frames": frames, "camera_distance": distances,
			"swap_distance": distance, "margin": margin, "fade": fade}))
	return 0


func _bench(model_path: String, impostor_path: String, side: int, out_dir: String) -> int:
	var probe := (load(impostor_path) as PackedScene).instantiate() as MeshInstance3D
	var material := (probe.mesh as QuadMesh).material as ShaderMaterial
	var radius: float = material.get_shader_parameter("radius")
	var center: Vector3 = material.get_shader_parameter("center")
	probe.free()
	var report := {"side": side}
	DirAccess.make_dir_recursive_absolute(out_dir)
	for kind: String in ["mesh", "impostor"]:
		var scene := load(model_path if kind == "mesh" else impostor_path) as PackedScene
		var field := Node3D.new()
		var spacing := radius * 2.5
		for row in side:
			for column in side:
				var copy := scene.instantiate() as Node3D
				copy.position = Vector3((column - side / 2.0) * spacing, 0.0, (row - side / 2.0) * spacing)
				copy.rotation.y = float((row * 7 + column * 13) % 360) * PI / 180.0
				field.add_child(copy)
		var ground := MeshInstance3D.new()
		var plane := PlaneMesh.new()
		plane.size = Vector2.ONE * spacing * (side + 2)
		ground.mesh = plane
		field.add_child(ground)
		var viewport := _viewport(field)
		viewport.size = Vector2i(1280, 720)
		var sun := viewport.find_children("*", "DirectionalLight3D", false, false)[0] as DirectionalLight3D
		sun.shadow_enabled = true
		sun.directional_shadow_max_distance = spacing * side * 3.0
		var camera := viewport.get_camera_3d()
		camera.fov = 40.0
		var extent := spacing * side
		camera.look_at_from_position(Vector3(0.0, extent * 0.35 + center.y, extent * 1.3), Vector3(0.0, center.y, 0.0))
		camera.far = extent * 4.0
		RenderingServer.viewport_set_measure_render_time(viewport.get_viewport_rid(), true)
		for _i in 30:  # warm up: shaders, shadow maps
			await RenderingServer.frame_post_draw
		var times := PackedFloat64Array()
		var triangles := 0
		for _i in 120:
			await RenderingServer.frame_post_draw
			times.append(RenderingServer.viewport_get_measured_render_time_gpu(viewport.get_viewport_rid()))
			triangles = RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
		times.sort()
		report[kind] = {"gpu_ms_median": times[times.size() / 2], "triangles": triangles}
		viewport.get_texture().get_image().save_png(out_dir.path_join("bench_%s.png" % kind))
		viewport.queue_free()
		await process_frame
	print("BUILD IMPOSTORBENCH " + JSON.stringify(report))
	return 0


## Mean colour difference of BLOCK x BLOCK pixel averages (alpha-weighted) where both pictures cover at least a
## quarter of the block (-1 when there is none): sub-pixel detail (a far tree's leaves) shimmers per pixel on the mesh and is filtered on
## the impostor, as anti-aliasing would filter it; the per-pixel score counts that shimmer, this one does not.
const BLOCK := 4


func _block_difference(a: Image, b: Image) -> float:
	var total := 0.0
	var counted := 0
	for by in range(0, SIZE, BLOCK):
		for bx in range(0, SIZE, BLOCK):
			var sums: Array[Color] = [Color(0, 0, 0, 0), Color(0, 0, 0, 0)]
			for y in range(by, by + BLOCK):
				for x in range(bx, bx + BLOCK):
					for i in 2:
						var c := (a if i == 0 else b).get_pixel(x, y)
						sums[i] += Color(c.r * c.a, c.g * c.a, c.b * c.a, c.a)
			var area := float(BLOCK * BLOCK)
			if sums[0].a / area < 0.25 or sums[1].a / area < 0.25:
				continue
			var ca := Vector3(sums[0].r, sums[0].g, sums[0].b) / sums[0].a
			var cb := Vector3(sums[1].r, sums[1].g, sums[1].b) / sums[1].a
			total += ((ca - cb).abs().x + (ca - cb).abs().y + (ca - cb).abs().z) / 3.0
			counted += 1
	return total / float(counted) if counted > 0 else -1.0  # -1: no block both cover, not a perfect score
