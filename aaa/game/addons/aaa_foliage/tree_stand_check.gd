extends SceneTree
## Places tree stands headless and prints where the trees stand as one JSON line, for tests:
##
##     godot --headless --path game --script res://addons/aaa_foliage/tree_stand_check.gd
##
## Or films one tree of a stand handing over to its impostor (needs a renderer):
##
##     godot --path game --script res://addons/aaa_foliage/tree_stand_check.gd -- swap <model> <impostor> <dir> <radii> <sun yaw>
##
## The camera backs away through the swap distance (`radii` times the tree's size; the tree fills the picture there), one
## picture a frame, with the sun `sun yaw` degrees round from behind the camera (180: the leaves are lit from behind),
## then does it again with the mesh all the way: what the second film does not show is the handover's own.
## Then the mesh and the impostor from the same place, at the swap distance. Prints "BUILD STANDSWAP {json}".
##
## Or measures how much of a far card of scattered leaves the leaf shader draws (needs a renderer), by `cut_spread`:
##
##     godot --path game --script res://addons/aaa_foliage/tree_stand_check.gd -- cover
##
## Prints "BUILD LEAFCOVER {json}": the share the leaves cover, and the share drawn from near and far.
##
## Or measures the shadow one tree throws on the ground, halfway through its handover (needs a renderer):
##
##     godot --path game --script res://addons/aaa_foliage/tree_stand_check.gd -- shadow <model> <impostor>
##
## Prints "BUILD STANDSHADOW {json}": the light the ground loses under the mesh alone, the impostor alone and the two
## halfway, as a share of the picture. Seen from straight above, with the tree itself hidden.

const SWAP_FRAMES := 60
const SWAP_SPAN := 0.2
const CARD_PIXELS := 1024
const LEAF_PIXELS := 24


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() == 6 and args[0] == "swap":
		await _swap(args[1], args[2], args[3], float(args[4]), float(args[5]))
		quit(0)
		return
	if args == PackedStringArray(["cover"]):
		await _leaf_cover()
		quit(0)
		return
	if args.size() == 3 and args[0] == "shadow":
		await _shadow(args[1], args[2])
		quit(0)
		return
	var stats := {}
	for name: String in ["a", "b", "other", "crowded"]:
		var stand := AaaTreeStand.new()
		stand.models = [_model("leaves_x"), _model("bark")]
		stand.region = Vector2(20.0, 10.0)
		stand.count = 12 if name != "crowded" else 500
		stand.spacing = 1.5
		stand.stand_seed = 5 if name != "other" else 6
		stand.keep_out = [AABB(Vector3(-2.0, 0.0, -5.0), Vector3(4.0, 1.0, 10.0))] as Array[AABB]
		stand.cast_shadows = false
		root.add_child(stand)
		var trees := []
		for entry in stand.placements():
			var at := (entry[0] as Transform3D).origin
			trees.append([snappedf(at.x, 0.0001), snappedf(at.z, 0.0001), entry[1]])
		var leafy := 0
		var shadows := 0
		for tree in stand.get_children(true):
			var part := tree as MeshInstance3D
			leafy += int(part.get_surface_override_material(0) is ShaderMaterial)
			shadows += int(part.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
		stats[name] = {"trees": trees, "built": stand.get_child_count(true), "leafy": leafy, "shadows": shadows}
	stats["impostors"] = await _impostors_for_viewers()
	stats["gloss"] = _gloss()
	stats["white"] = _white_colours()
	stats["thinning"] = _thinning()
	stats["presets"] = await _presets()
	stats["mid_lod"] = await _mid_lod()
	print("BUILD STAND " + JSON.stringify(stats))
	quit(0)


## Impostors built for one tree, by where cameras can be: anywhere, a box inside the swap distance, a box across it, and
## that near box again on the "low" preset, which brings the swap closer.
func _impostors_for_viewers() -> Dictionary:
	var stand := AaaTreeStand.new()
	stand.models = [load("res://foliage/trees/searsia_lucida_a.glb")] as Array[PackedScene]
	stand.far_models = [load("res://foliage/trees/searsia_lucida_a_far.tscn")] as Array[PackedScene]
	stand.region = Vector2.ZERO
	stand.count = 1
	stand.far_radii = 12.0
	root.add_child(stand)
	var out := {"anywhere": _impostor_count(stand)}
	var middle := stand.swap_point(0)
	var reach := stand.swap_distance(0)
	for entry: Array in [["near", 0.4], ["across", 1.5]]:
		stand.viewers = AABB(middle - Vector3.ONE * 0.5, Vector3(reach * entry[1], 1.0, 1.0))
		await process_frame
		await process_frame
		out[entry[0]] = _impostor_count(stand)
	stand.viewers = AABB(middle - Vector3.ONE * 0.5, Vector3(reach * 0.4, 1.0, 1.0))
	AaaQuality.apply("low", root, null)
	await process_frame
	await process_frame
	out["near_low"] = _impostor_count(stand)
	AaaQuality.apply("high", root, null)
	await process_frame
	out["near_high_again"] = _impostor_count(stand)
	return out


## Roughness and specular of a tree's leaves and of its impostor's.
func _gloss() -> Dictionary:
	var stand := AaaTreeStand.new()
	stand.models = [load("res://foliage/trees/searsia_lucida_a.glb")] as Array[PackedScene]
	stand.far_models = [load("res://foliage/trees/searsia_lucida_a_far.tscn")] as Array[PackedScene]
	stand.region = Vector2.ZERO
	stand.count = 1
	root.add_child(stand)
	var out := {}
	var parts: Array[Node] = []
	for tree in stand.get_children(true):
		parts.append_array([tree] + tree.find_children("*", "MeshInstance3D", true, false))
	for part: MeshInstance3D in parts.filter(func(node: Node) -> bool: return node is MeshInstance3D):
		for surface in part.mesh.get_surface_count():
			var material := part.get_active_material(surface) as ShaderMaterial
			var kind := "far" if part.mesh is QuadMesh else "near"
			if material == null or (kind == "near" and material.shader != AaaTreeStand.LEAF_SHADER):
				continue
			out[kind] = [&"roughness", &"specular", &"crown_shade", &"least_facing"].map(
				func(parameter: StringName) -> Variant: return material.get_shader_parameter(parameter))
	return out


func _impostor_count(stand: AaaTreeStand) -> int:
	return stand.get_children(true).filter(func(node: Node) -> bool:
		return node is MeshInstance3D and node.mesh is QuadMesh and not node.is_queued_for_deletion()).size()


## Whether AaaGroundCover drops a mesh's vertex colours: all white, and one vertex off white.
func _white_colours() -> Array[bool]:
	var out: Array[bool] = []
	for odd: Color in [Color.WHITE, Color(1.0, 0.5, 1.0)]:
		var arrays := BoxMesh.new().get_mesh_arrays()
		var colours := PackedColorArray()
		colours.resize((arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size())
		colours.fill(Color.WHITE)
		colours[3] = odd
		arrays[Mesh.ARRAY_COLOR] = colours
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		out.append(AaaGroundCover._without_white(mesh).surface_get_format(0) & Mesh.ARRAY_FORMAT_COLOR == 0)
	return out


## What AaaCoverData keeps of 1000 instances at three densities, by index (written into each one's position), and
## whether full density hands back the stored buffer as it is.
func _thinning() -> Dictionary:
	var cover := AaaCoverData.new()
	var buffer := PackedFloat32Array()
	buffer.resize(1000 * AaaCoverData.STRIDE)
	for k in 1000:
		buffer[k * AaaCoverData.STRIDE] = 1.0
		buffer[k * AaaCoverData.STRIDE + 3] = float(k)
	cover.keys = ["leaf@0"]
	cover.buffers = [buffer]
	var out := {"whole": cover.thinned(0, 1.0, 1.0) == buffer}
	for density: float in [0.75, 0.45]:
		var kept := []
		var thinned := cover.thinned(0, density, 1.5)
		for k in thinned.size() / AaaCoverData.STRIDE:
			kept.append(int(thinned[k * AaaCoverData.STRIDE + 3]))
		out[str(density)] = {"kept": kept, "size": thinned[0]}
	return out


## One tree's swap distance and one vine's drawn leaves under each preset, on nodes already in the scene.
func _presets() -> Dictionary:
	var stand := AaaTreeStand.new()
	stand.models = [load("res://foliage/trees/searsia_lucida_a.glb")] as Array[PackedScene]
	stand.far_models = [load("res://foliage/trees/searsia_lucida_a_far.tscn")] as Array[PackedScene]
	stand.region = Vector2.ZERO
	stand.count = 1
	root.add_child(stand)
	var growth := AaaCoverData.new()
	var buffer := PackedFloat32Array()
	buffer.resize(1000 * AaaCoverData.STRIDE)
	growth.keys = ["contact@0"]
	growth.buffers = [buffer]
	var vine := AaaVine.new()
	vine.growth = growth
	root.add_child(vine)
	var out := {}
	for preset: String in ["high", "medium", "low", "high"]:
		AaaQuality.apply(preset, root, null)
		await process_frame
		await process_frame
		var drawn := 0
		for node in vine.get_children(true):
			if node is MultiMeshInstance3D and not node.is_queued_for_deletion():
				drawn += (node as MultiMeshInstance3D).multimesh.instance_count
		out[preset] = {"distance": stand.swap_distance(0), "drawn": drawn}
	stand.queue_free()
	vine.queue_free()
	return out


## Three-tier LOD (near -> mid -> far), fruit shader routing, null-safe swap_point, and realistic 100-tree load check.
func _mid_lod() -> Dictionary:
	# Verify swap_point() does not crash when neither mid_models nor far_models is set.
	var bare := AaaTreeStand.new()
	bare.models = [_model("leaves_near")] as Array[PackedScene]
	bare.region = Vector2.ZERO
	bare.count = 1
	root.add_child(bare)
	var bare_point := bare.swap_point(0)
	bare.queue_free()

	# Verify fruit material routes to FRUIT_SHADER (alpha-scissor, repeat_disable), not TWIGS_SHADER or LEAF_SHADER.
	var fruited := AaaTreeStand.new()
	fruited.models = [_model("toyon_fruit")] as Array[PackedScene]
	fruited.far_models = [load("res://foliage/trees/searsia_lucida_a_far.tscn")] as Array[PackedScene]
	fruited.region = Vector2.ZERO
	fruited.count = 1
	root.add_child(fruited)
	var fruit_shader_ok := false
	for child in fruited.get_children(true):
		if child is MeshInstance3D and child.mesh is BoxMesh:
			var ov := (child as MeshInstance3D).get_surface_override_material(0) as ShaderMaterial
			fruit_shader_ok = ov != null and ov.shader == AaaTreeStand.FRUIT_SHADER
	fruited.queue_free()

	var stand := AaaTreeStand.new()
	stand.models = [_model("leaves_near")] as Array[PackedScene]
	stand.mid_models = [_model("leaves_mid")] as Array[PackedScene]
	stand.far_models = [load("res://foliage/trees/searsia_lucida_a_far.tscn")] as Array[PackedScene]
	stand.region = Vector2.ZERO
	stand.count = 1
	stand.mid_radii = 5.0
	stand.far_radii = 12.0
	root.add_child(stand)
	var mid_d := stand.mid_distance(0)
	var far_d := stand.swap_distance(0)
	var center := stand.swap_point(0)
	# Inspect complementary dissolve parameters on near vs mid so both never draw at 100% opacity together.
	var near_dissolve_w := -1.0
	var near_dissolve_in := -1.0
	var mid_dissolve_w := -1.0
	var mid_dissolve_in := -1.0
	for child in stand.get_children(true):
		if child is MeshInstance3D and (child as MeshInstance3D).mesh is BoxMesh:
			var part := child as MeshInstance3D
			var mat_name := part.mesh.surface_get_material(0).resource_name
			var d_out: Vector4 = part.get_instance_shader_parameter(&"dissolve")
			var d_in: float = part.get_instance_shader_parameter(&"dissolve_in")
			if mat_name == "leaves_near":
				near_dissolve_w = d_out.w
				near_dissolve_in = d_in
			elif mat_name == "leaves_mid":
				mid_dissolve_w = d_out.w
				mid_dissolve_in = d_in
	var out := {
		"mid_distance": mid_d,
		"far_distance": far_d,
		"bare_swap_point_ok": bare_point.is_finite(),
		"fruit_shader_ok": fruit_shader_ok,
		"near_dissolve_w": near_dissolve_w,
		"near_dissolve_in": near_dissolve_in,
		"mid_dissolve_w": mid_dissolve_w,
		"mid_dissolve_in": mid_dissolve_in,
		"processing": stand.is_processing() or stand.is_physics_processing(),
		"anywhere": _mid_count(stand),
	}
	# Viewers strictly inside mid_distance * (1 - FAR_MARGIN): mid mesh is not instantiated.
	stand.viewers = AABB(center - Vector3.ONE * 0.5, Vector3(mid_d * 0.4, 1.0, 1.0))
	await process_frame
	await process_frame
	out["near_only"] = _mid_count(stand)
	# Viewers spanning the mid band: mid mesh is built.
	stand.viewers = AABB(center + Vector3(mid_d * 1.1, -0.5, -0.5), Vector3(1.0, 1.0, 1.0))
	await process_frame
	await process_frame
	out["mid_band"] = _mid_count(stand)
	# Preset scaling: LOW shortens mid_distance below HIGH.
	AaaQuality.apply("low", root, null)
	await process_frame
	out["low_mid_distance"] = stand.mid_distance(0)
	AaaQuality.apply("high", root, null)
	await process_frame
	stand.queue_free()
	await process_frame

	# Realistic load: 100 real scanned/grown trees with 3-tier LOD, measuring build time, memory, and 60 idle frames.
	var tree_scene: PackedScene = load("res://foliage/trees/searsia_lucida_a.glb")
	var far_scene: PackedScene = load("res://foliage/trees/searsia_lucida_a_far.tscn")
	var mem_before := OS.get_static_memory_usage()
	var t0 := Time.get_ticks_usec()
	var grove := AaaTreeStand.new()
	grove.models = [tree_scene] as Array[PackedScene]
	grove.mid_models = [tree_scene] as Array[PackedScene]
	grove.far_models = [far_scene] as Array[PackedScene]
	grove.region = Vector2(120.0, 120.0)
	grove.count = 100
	grove.spacing = 4.0
	root.add_child(grove)
	var build_ms := float(Time.get_ticks_usec() - t0) / 1000.0
	var mem_after := OS.get_static_memory_usage()
	var f0 := Time.get_ticks_usec()
	for _i in 60:
		await process_frame
	var frame_ms := float(Time.get_ticks_usec() - f0) / 60000.0
	var mem_idle := OS.get_static_memory_usage()
	out["load_100"] = {
		"trees": grove.placements().size(),
		"build_ms": snappedf(build_ms, 0.01),
		"idle_ms_per_frame": snappedf(frame_ms, 0.001),
		"mem_kb": int((mem_after - mem_before) / 1024),
		"idle_mem_delta_kb": int((mem_idle - mem_after) / 1024),
		"processing": grove.is_processing() or grove.is_physics_processing(),
	}
	grove.queue_free()
	return out


func _mid_count(stand: AaaTreeStand) -> int:
	return stand.get_children(true).filter(func(node: Node) -> bool:
		if node is not MeshInstance3D or node.is_queued_for_deletion():
			return false
		var m := (node as MeshInstance3D).mesh
		return m != null and m.get_surface_count() > 0 and m.surface_get_material(0).resource_name == "leaves_mid").size()


func _swap(model: String, impostor: String, folder: String, radii: float, sun_yaw: float) -> void:
	DirAccess.make_dir_recursive_absolute(folder)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.62, 0.68, 0.75)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.45, 0.5, 0.6)
	environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	var world := WorldEnvironment.new()
	world.environment = environment
	root.add_child(world)
	root.size = Vector2i(640, 360)
	root.msaa_3d = Viewport.MSAA_4X
	var stand := AaaTreeStand.new()
	stand.models = [load(model)] as Array[PackedScene]
	stand.far_models = [load(impostor)] as Array[PackedScene]
	stand.region = Vector2.ZERO
	stand.count = 1
	stand.far_radii = radii
	stand.cast_shadows = false
	stand.wind_amplitude = 0.0
	stand.tint_a = Color(0.58, 0.74, 0.50)
	stand.tint_b = Color(0.76, 0.70, 0.42)
	stand.transmission = 0.95
	root.add_child(stand)
	var distance := stand.swap_distance(0)
	var middle := stand.swap_point(0)
	var direction := Vector3(0.6, 0.12, 1.0).normalized()
	var sun := DirectionalLight3D.new()
	sun.light_energy = 2.0
	sun.rotation_degrees = Vector3(-30.0, rad_to_deg(atan2(direction.x, direction.z)) + sun_yaw, 0.0)
	root.add_child(sun)
	var camera := Camera3D.new()
	camera.fov = 2.0 * rad_to_deg(atan(1.0 / radii))
	camera.far = distance * 4.0
	root.add_child(camera)
	camera.make_current()
	var frames := {"swap": [], "mesh": []}
	var distances: Array[float] = []
	var triangles: Array[int] = []
	for i in SWAP_FRAMES * 2 + 20:
		var film: String = "swap" if i < SWAP_FRAMES + 10 else "mesh"
		if film == "mesh":
			stand.far_radii = 60.0
			i -= SWAP_FRAMES + 10
		# Ten still frames come first: shaders.
		var t := clampf(float(i - 10) / float(SWAP_FRAMES - 1), 0.0, 1.0)
		var away := distance * lerpf(1.0 - SWAP_SPAN, 1.0 + SWAP_SPAN, t)
		camera.look_at_from_position(middle + direction * away, middle)
		await RenderingServer.frame_post_draw
		if i < 10:
			continue
		frames[film].append(folder.path_join("%s_%04d.png" % [film, i - 10]))
		root.get_texture().get_image().save_png(frames[film][-1])
		if film == "mesh":
			continue
		distances.append(away)
		triangles.append(root.get_render_info(Viewport.RENDER_INFO_TYPE_VISIBLE, Viewport.RENDER_INFO_PRIMITIVES_IN_FRAME))
	camera.look_at_from_position(middle + direction * distance, middle)
	var pair := {}
	for kind: String in ["mesh", "impostor"]:
		stand.far_radii = 60.0 if kind == "mesh" else 1.0
		for _i in 4:
			await RenderingServer.frame_post_draw
		pair[kind] = folder.path_join(kind + ".png")
		root.get_texture().get_image().save_png(pair[kind])
	print("BUILD STANDSWAP " + JSON.stringify({"frames": frames, "distance": distances, "triangles": triangles,
			"swap_distance": distance, "margin": distance * AaaTreeStand.FAR_MARGIN, "pair": pair}))


func _shadow(model: String, impostor: String) -> void:
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	var world := WorldEnvironment.new()
	world.environment = environment
	root.add_child(world)
	root.size = Vector2i(512, 512)
	root.mesh_lod_threshold = 0.0  # the whole mesh, not the engine's thinned one
	var stand := AaaTreeStand.new()
	stand.models = [load(model)] as Array[PackedScene]
	stand.far_models = [load(impostor)] as Array[PackedScene]
	stand.region = Vector2.ZERO
	stand.count = 1
	stand.max_lean = 0.0
	stand.wind_amplitude = 0.0
	root.add_child(stand)
	var radii := stand.far_radii
	var distance := stand.swap_distance(0)
	var middle := stand.swap_point(0)
	var white := StandardMaterial3D.new()
	white.specular_mode = BaseMaterial3D.SPECULAR_DISABLED
	var plane := PlaneMesh.new()
	plane.size = Vector2.ONE * distance * 4.0
	plane.material = white
	var ground := MeshInstance3D.new()
	ground.mesh = plane
	root.add_child(ground)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 30.0, 0.0)
	sun.light_energy = 0.8
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	sun.directional_shadow_max_distance = distance * 1.5
	root.add_child(sun)
	var camera := Camera3D.new()
	camera.fov = 2.0 * rad_to_deg(atan(2.0 / radii))
	camera.far = distance * 4.0
	root.add_child(camera)
	camera.make_current()
	camera.look_at_from_position(middle + Vector3.UP * distance, middle, Vector3.FORWARD)
	var light := {}
	for kind: String in ["open", "mesh", "impostor", "handover"]:
		stand.visible = kind != "open"
		stand.far_radii = {"mesh": radii * 5.0, "impostor": radii * 0.2}.get(kind, radii)
		for node in stand.get_children(true) + stand.find_children("*", "GeometryInstance3D", true, false):
			var part := node as GeometryInstance3D
			if part != null and part.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF:
				part.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
		for _i in 6:
			await RenderingServer.frame_post_draw
		var seen := root.get_texture().get_image()
		seen.srgb_to_linear()
		seen.convert(Image.FORMAT_RF)
		light[kind] = Array(seen.get_data().to_float32_array()).reduce(func(sum: float, v: float) -> float: return sum + v, 0.0)
	var lost := {}
	for kind: String in ["mesh", "impostor", "handover"]:
		lost[kind] = 1.0 - light[kind] / light["open"]
	print("BUILD STANDSHADOW ", JSON.stringify(lost))


## One card, a leaf in every fourth cell of its texture, seen square on from where it is 900 and 40 pixels wide.
func _leaf_cover() -> void:
	var picture := Image.create_empty(CARD_PIXELS, CARD_PIXELS, false, Image.FORMAT_RGBA8)
	picture.fill(Color(1.0, 1.0, 1.0, 0.0))
	var step := LEAF_PIXELS * 2
	var leaves := 0
	for y in CARD_PIXELS / step:
		for x in CARD_PIXELS / step:
			picture.fill_rect(Rect2i(x * step, y * step, LEAF_PIXELS, LEAF_PIXELS), Color.WHITE)
			leaves += 1
	picture.generate_mipmaps()
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color.WHITE
	var world := WorldEnvironment.new()
	world.environment = environment
	root.add_child(world)
	root.size = Vector2i(900, 900)
	root.msaa_3d = Viewport.MSAA_4X
	root.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED  # it blurs finished pixels and loses light
	var material := ShaderMaterial.new()
	material.shader = AaaTreeStand.LEAF_SHADER
	material.set_shader_parameter(&"instanced", false)
	material.set_shader_parameter(&"wind_amplitude", 0.0)
	material.set_shader_parameter(&"albedo_texture", ImageTexture.create_from_image(picture))
	var quad := QuadMesh.new()
	quad.material = material
	var card := MeshInstance3D.new()
	card.mesh = quad
	root.add_child(card)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.position.z = 5.0
	root.add_child(camera)
	camera.make_current()
	var whole := 0.0
	var out := {"leaves": float(leaves * LEAF_PIXELS * LEAF_PIXELS) / float(CARD_PIXELS * CARD_PIXELS)}
	for spread: float in [0.0, 1.0]:
		material.set_shader_parameter(&"cut_spread", spread)
		for wide: float in [900.0, 40.0]:
			camera.size = 900.0 / wide
			for i in 6:
				await RenderingServer.frame_post_draw
			var seen := root.get_texture().get_image()
			seen.srgb_to_linear()
			var light := 0.0
			for y in seen.get_height():
				for x in seen.get_width():
					var green := seen.get_pixel(x, y).g
					light += green
					# The first picture, near: its brightest pixel is all leaf.
					if out.size() == 1:
						whole = maxf(whole, green)
			out["%d_%d" % [int(spread), int(wide)]] = light / (whole * wide * wide)
	print("BUILD LEAFCOVER ", JSON.stringify(out))


func _model(material_name: String) -> PackedScene:
	var part := MeshInstance3D.new()
	var box := BoxMesh.new()
	var material := StandardMaterial3D.new()
	material.resource_name = material_name
	box.material = material
	part.mesh = box
	var scene := PackedScene.new()
	scene.pack(part)
	part.free()
	return scene
