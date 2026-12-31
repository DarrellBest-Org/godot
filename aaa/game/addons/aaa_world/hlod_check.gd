extends SceneTree
## A generic world cell to build an HLOD proxy from, and the proxy held against it (`aaa hlod`).
##
##     aaa build res://addons/aaa_world/hlod_check.gd -- textures res://<dir>
##     aaa build res://addons/aaa_world/hlod_check.gd -- cell res://<dir>
##         a 128 m cell, <dir>/cell.tscn, made here from nothing (no third-party asset): eight buildings of one wall panel
##         with a recessed window, one mirrored; ground, road markings, roofs, crates and lamps (MultiMeshes), awnings
##         seen from both sides, leaf cards, one hydrant standing alone. The textures come first, to be imported
##     godot --path game --script res://addons/aaa_world/hlod_check.gd -- compare <cell> <proxy> <out dir> [distance m]
##         (with a renderer) both from the same cameras round the cell, 500 m from its middle, a pixel as large as
##         at 1440p and 75 degrees; pictures (cell | proxy) go to <out dir>. Prints "BUILD HLODCHECK {json}": per view how
##         well the silhouettes overlap (intersection over union), the light over the cell in stops (above 0: the proxy is
##         brighter), and the draw calls and triangles of each, in view and in the shadow pass

const CELL := 128.0
const PANEL := Vector3(4.0, 3.0, 0.2)
const SIZE := 640
## [yaw, pitch] in degrees: along the streets, across the corners, from a hill and from the air.
const VIEWS := [[0.0, 4.0], [50.0, 8.0], [135.0, 15.0], [230.0, 30.0], [300.0, 60.0]]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() == 2 and args[0] == "textures":
		quit(_save_textures(args[1]))
	elif args.size() == 2 and args[0] == "cell":
		quit(_save_cell(args[1]))
	elif args.size() in [4, 5] and args[0] == "compare":
		quit(await _compare(args[1], args[2], args[3], float(args[4]) if args.size() == 5 else 500.0))
	else:
		push_error("usage: hlod_check.gd -- textures <res:// dir> | cell <res:// dir> | compare <cell> <proxy> <dir> [m]")
		quit(1)


# --- the cell -----------------------------------------------------------------------------------------------------


func _save_textures(dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir))
	var rng := RandomNumberGenerator.new()
	rng.seed = 459
	var brick := Image.create_empty(256, 256, false, Image.FORMAT_RGB8)
	var tones := PackedFloat32Array()
	for _i in 16 * 9:
		tones.append(rng.randf_range(0.8, 1.15))
	for y in 256:
		for x in 256:
			var row := y / 16
			var along := (x + (16 if row % 2 == 1 else 0)) % 256
			var mortar := y % 16 < 2 or along % 32 < 2
			var tone := tones[row * 8 + along / 32]
			brick.set_pixel(x, y, Color(0.62, 0.6, 0.56) if mortar else Color(0.56 * tone, 0.27 * tone, 0.2 * tone))
	var asphalt := Image.create_empty(128, 128, false, Image.FORMAT_RGB8)
	for y in 128:
		for x in 128:
			var grey := rng.randf_range(0.18, 0.3)
			asphalt.set_pixel(x, y, Color(grey, grey, grey * 1.04))
	var leaves := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			var inside := (Vector2((x % 16) - 7.5, (y % 16) - 7.5) / Vector2(5.0, 7.5)).length() < 1.0
			leaves.set_pixel(x, y, Color(0.3, 0.46, 0.15, 1.0 if inside else 0.0))
	for pair: Array in [[brick, "brick"], [asphalt, "asphalt"], [leaves, "leaves"]]:
		var error := (pair[0] as Image).save_png(ProjectSettings.globalize_path("%s/%s.png" % [dir, pair[1]]))
		if error != OK:
			return 1
	print("BUILD HLODTEXTURES " + dir)
	return 0


func _material(dir: String, name: String, colour: Color, setup := Callable()) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = colour
	material.roughness = 0.9
	if setup.is_valid():
		setup.call(material)
	return _saved(material, "%s/%s.tres" % [dir, name]) as StandardMaterial3D


func _saved(resource: Resource, path: String) -> Resource:
	ResourceSaver.save(resource, path)
	return ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_REPLACE)


## A quad seen from the side its normal points to: corner, then the sides to its right and up.
func _quad(tool: SurfaceTool, corner: Vector3, right: Vector3, up: Vector3) -> void:
	tool.set_normal(right.cross(up).normalized())
	for at: Vector2 in [Vector2(0, 0), Vector2(1, 1), Vector2(1, 0), Vector2(0, 0), Vector2(0, 1), Vector2(1, 1)]:
		tool.set_uv(Vector2(at.x * right.length(), -at.y * up.length()))
		tool.add_vertex(corner + right * at.x + up * at.y)


## A wall panel, its outside toward +Z: brick round a window set back 15 cm, and the glass.
func _panel(brick: Material, glass: Material) -> ArrayMesh:
	var wall := SurfaceTool.new()
	wall.begin(Mesh.PRIMITIVE_TRIANGLES)
	var low := Vector2(1.2, 0.9)
	var high := Vector2(2.8, 2.4)
	var x := Vector3.RIGHT
	var y := Vector3.UP
	# Three by three without the middle: no corner lies on another quad's edge, where a simplifier may not touch it.
	var columns := [0.0, low.x, high.x, PANEL.x]
	var rows := [0.0, low.y, high.y, PANEL.y]
	for column in 3:
		for row in 3:
			if column != 1 or row != 1:
				_quad(wall, Vector3(columns[column], rows[row], 0.0),
						x * (columns[column + 1] - columns[column]), y * (rows[row + 1] - rows[row]))
	var back := Vector3(0.0, 0.0, -0.15)
	var wide := x * (high.x - low.x)
	var tall := y * (high.y - low.y)
	_quad(wall, Vector3(low.x, low.y, 0.0) + back, -back, wide)
	_quad(wall, Vector3(low.x, high.y, 0.0) + back, wide, -back)
	_quad(wall, Vector3(low.x, low.y, 0.0), back, tall)
	_quad(wall, Vector3(high.x, low.y, 0.0) + back, -back, tall)
	wall.set_material(brick)
	var mesh := wall.commit()
	var pane := SurfaceTool.new()
	pane.begin(Mesh.PRIMITIVE_TRIANGLES)
	_quad(pane, Vector3(low.x, low.y, 0.0) + back, wide, tall)
	pane.set_material(glass)
	return pane.commit(mesh)


func _save_cell(dir: String) -> int:
	var metres := func(texture: String, side: float) -> Callable:
		return func(material: StandardMaterial3D) -> void:
			material.albedo_texture = load("%s/%s.png" % [dir, texture])
			material.uv1_scale = Vector3.ONE / side
	var brick := _material(dir, "brick", Color.WHITE, metres.call("brick", 2.0))
	var glass := _material(dir, "glass", Color(0.08, 0.11, 0.14), func(m: StandardMaterial3D) -> void: m.roughness = 0.1)
	var asphalt := _material(dir, "asphalt", Color.WHITE, metres.call("asphalt", 0.25))
	var roofing := _material(dir, "roofing", Color(0.5, 0.49, 0.46))
	var paint := _material(dir, "paint", Color(0.9, 0.9, 0.86))
	var metal := _material(dir, "metal", Color(0.6, 0.61, 0.63), func(m: StandardMaterial3D) -> void:
		m.metallic = 1.0
		m.roughness = 0.4)
	var lamp := _material(dir, "lamp", Color(0.9, 0.85, 0.7), func(m: StandardMaterial3D) -> void:
		m.emission_enabled = true
		m.emission = Color(1.0, 0.8, 0.5)
		m.emission_energy_multiplier = 3.0)
	var cloth := _material(dir, "cloth", Color(0.1, 0.25, 0.65), func(m: StandardMaterial3D) -> void:
		m.cull_mode = BaseMaterial3D.CULL_DISABLED)
	var leaf := _material(dir, "leaf", Color.WHITE, func(m: StandardMaterial3D) -> void:
		m.albedo_texture = load(dir + "/leaves.png")
		m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
		m.cull_mode = BaseMaterial3D.CULL_DISABLED)
	var red := _material(dir, "red", Color(0.8, 0.06, 0.05))

	var panel_mesh := _saved(_panel(brick, glass), dir + "/panel.res") as ArrayMesh
	var panel_scene := PackedScene.new()
	var panel := MeshInstance3D.new()
	panel.name = "Panel"
	panel.mesh = panel_mesh
	panel_scene.pack(panel)
	panel.free()
	panel_scene = _saved(panel_scene, dir + "/panel.tscn") as PackedScene

	var cell := Node3D.new()
	cell.name = "Cell"
	var ground := PlaneMesh.new()
	ground.size = Vector2(CELL, CELL)
	ground.subdivide_width = 31
	ground.subdivide_depth = 31
	_add(cell, cell, "Ground", ground, asphalt, Vector3(CELL / 2.0, 0.0, CELL / 2.0))
	var stripe := PlaneMesh.new()
	stripe.size = Vector2(0.6, 3.0)
	var stripes: Array[Transform3D] = []
	for i in 21:
		stripes.append(Transform3D(Basis.IDENTITY, Vector3(CELL / 2.0, 0.01, 4.0 + i * 6.0)))
	_scatter(cell, "Markings", stripe, paint, stripes)

	# Eight blocks on both sides of a street: [corner x, corner z, panels wide, panels deep, floors].
	var plan := [[8, 6, 6, 5, 4], [38, 6, 5, 5, 7], [8, 36, 6, 6, 3], [38, 38, 5, 4, 5],
			[72, 6, 7, 5, 6], [104, 8, 4, 6, 8], [72, 66, 6, 7, 4], [100, 70, 5, 6, 5]]
	for number in plan.size():
		var block: Array = plan[number]
		var house := Node3D.new()
		house.name = "House%d" % number
		cell.add_child(house)
		house.owner = cell
		house.position = Vector3(block[0], 0.0, block[1])
		var wide: float = block[2] * PANEL.x
		var deep: float = block[3] * PANEL.x
		if number == 3:  # built the other way round
			house.scale.x = -1.0
			house.position.x += wide
		for floor_number: int in block[4]:
			for side: Array in [[Vector3(0, 0, deep), 0.0, block[2]], [Vector3(wide, 0, deep), 90.0, block[3]],
					[Vector3(wide, 0, 0), 180.0, block[2]], [Vector3.ZERO, 270.0, block[3]]]:
				var turn := Basis(Vector3.UP, deg_to_rad(side[1]))
				for i: int in side[2]:
					var copy := panel_scene.instantiate() as Node3D
					copy.name = "Panel_%d_%d_%d" % [floor_number, int(side[1]), i]
					house.add_child(copy)
					copy.owner = cell
					copy.transform = Transform3D(turn, side[0] + turn.x * PANEL.x * i + Vector3.UP * PANEL.y * floor_number)
		var roof := BoxMesh.new()
		roof.size = Vector3(wide + 0.4, 0.5, deep + 0.4)
		_add(cell, house, "Roof", roof, roofing, Vector3(wide / 2.0, block[4] * PANEL.y + 0.25, deep / 2.0))
		var awning := QuadMesh.new()
		awning.size = Vector2(6.0, 2.5)
		var shade := _add(cell, house, "Awning", awning, cloth, Vector3(wide / 2.0, 2.8, deep + 1.0))
		shade.rotation_degrees.x = -65.0

	var rng := RandomNumberGenerator.new()
	rng.seed = 459
	var crate := BoxMesh.new()
	crate.size = Vector3.ONE
	var crates: Array[Transform3D] = []
	for i in 40:
		var size := rng.randf_range(0.6, 1.6)
		var at := Vector3(rng.randf_range(10.0, 60.0), size / 2.0, rng.randf_range(100.0, 122.0))
		crates.append(Transform3D(Basis(Vector3.UP, rng.randf() * TAU).scaled(Vector3.ONE * size), at))
	_scatter(cell, "Crates", crate, roofing, crates)
	var pole := CylinderMesh.new()
	pole.top_radius = 0.08
	pole.bottom_radius = 0.12
	pole.height = 7.0
	var globe := SphereMesh.new()
	globe.radius = 0.4
	globe.height = 0.8
	var poles: Array[Transform3D] = []
	var globes: Array[Transform3D] = []
	for i in 12:
		var foot := Vector3(CELL / 2.0 + (4.5 if i % 2 == 0 else -4.5), 0.0, 6.0 + i * 10.0)
		poles.append(Transform3D(Basis.IDENTITY, foot + Vector3.UP * 3.5))
		globes.append(Transform3D(Basis.IDENTITY, foot + Vector3.UP * 7.3))
	_scatter(cell, "Poles", pole, metal, poles)
	_scatter(cell, "Globes", globe, lamp, globes)
	var card := QuadMesh.new()
	card.size = Vector2(3.0, 3.0)
	var cards: Array[Transform3D] = []
	for tree in 8:
		var foot := Vector3(14.0 + tree * 6.0, 4.0, 84.0 + (tree % 3) * 4.0)
		for i in 14:
			var way := Vector3(rng.randfn(), rng.randfn(), rng.randfn()).normalized() * 1.6
			cards.append(Transform3D(Basis.from_euler(Vector3(rng.randf(), rng.randf(), rng.randf()) * TAU), foot + way))
	_scatter(cell, "Leaves", card, leaf, cards)
	var hydrant := CylinderMesh.new()
	hydrant.top_radius = 0.3
	hydrant.bottom_radius = 0.35
	hydrant.height = 1.4
	_add(cell, cell, "Hydrant", hydrant, red, Vector3(CELL - 3.0, 0.7, CELL - 3.0))
	var left_out := _add(cell, cell, "Bird", crate, red, Vector3(20.0, 40.0, 20.0))
	left_out.add_to_group(&"aaa_no_hlod", true)

	var packed := PackedScene.new()
	packed.pack(cell)
	var error := ResourceSaver.save(packed, dir + "/cell.tscn")
	cell.free()
	print("BUILD HLODCELL %s/cell.tscn" % dir)
	return 0 if error == OK else 1


func _add(cell: Node, parent: Node, name: String, mesh: Mesh, material: Material, at: Vector3) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.name = name
	node.mesh = mesh
	node.material_override = material
	node.position = at
	parent.add_child(node)
	node.owner = cell
	return node


## The buffer is written whole: without a renderer Godot keeps nothing that set_instance_transform is given.
func _scatter(cell: Node, name: String, mesh: Mesh, material: Material, at: Array[Transform3D]) -> void:
	var many := MultiMesh.new()
	many.transform_format = MultiMesh.TRANSFORM_3D
	many.mesh = mesh
	many.instance_count = at.size()
	var buffer := PackedFloat32Array()
	for place in at:
		for row in 3:
			buffer.append_array([place.basis.x[row], place.basis.y[row], place.basis.z[row], place.origin[row]])
	many.buffer = buffer
	var node := MultiMeshInstance3D.new()
	node.name = name
	node.multimesh = many
	node.material_override = material
	cell.add_child(node)
	node.owner = cell


# --- near against far ---------------------------------------------------------------------------------------------


func _viewport(subject: Node3D) -> SubViewport:
	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.own_world_3d = true
	viewport.transparent_bg = true
	viewport.msaa_3d = Viewport.MSAA_4X
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(viewport)
	var environment := Environment.new()
	environment.background_mode = Environment.BG_CLEAR_COLOR
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = Color(0.45, 0.5, 0.6)
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 40.0, 0.0)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 800.0
	viewport.add_child(sun)
	viewport.add_child(subject)
	var camera := Camera3D.new()
	camera.near = 10.0
	camera.far = 2000.0
	viewport.add_child(camera)
	camera.current = true
	return viewport


func _compare(cell_path: String, proxy_path: String, out_dir: String, distance: float) -> int:
	var viewports: Array[SubViewport] = []
	for path: String in [cell_path, proxy_path]:
		viewports.append(_viewport((load(path) as PackedScene).instantiate() as Node3D))
	DirAccess.make_dir_recursive_absolute(out_dir)
	var pixel := 2.0 * distance * tan(deg_to_rad(75.0 / 2.0)) / 1440.0
	var results := []
	for view: Array in VIEWS:
		var way := Basis.from_euler(Vector3(deg_to_rad(-view[1]), deg_to_rad(view[0]), 0.0)) * Vector3.BACK
		var middle := Vector3(CELL / 2.0, 8.0, CELL / 2.0)
		for viewport in viewports:
			var camera := viewport.get_camera_3d()
			camera.fov = rad_to_deg(2.0 * atan(pixel * SIZE / 2.0 / distance))
			camera.look_at_from_position(middle + way * distance, middle)
		for _i in 4:
			await RenderingServer.frame_post_draw
		var result := {"yaw": view[0], "pitch": view[1]}
		var pictures: Array[Image] = []
		for i in 2:
			var rid := viewports[i].get_viewport_rid()
			var cost := {}
			for pass_name: String in ["visible", "shadow"]:
				var kind := RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE if pass_name == "visible" \
						else RenderingServer.VIEWPORT_RENDER_INFO_TYPE_SHADOW
				cost[pass_name + "_draws"] = RenderingServer.viewport_get_render_info(
						rid, kind, RenderingServer.VIEWPORT_RENDER_INFO_DRAW_CALLS_IN_FRAME)
				cost[pass_name + "_triangles"] = RenderingServer.viewport_get_render_info(
						rid, kind, RenderingServer.VIEWPORT_RENDER_INFO_PRIMITIVES_IN_FRAME)
			result["cell" if i == 0 else "proxy"] = cost
			var picture := viewports[i].get_texture().get_image()
			picture.convert(Image.FORMAT_RGBA8)
			pictures.append(picture)
		result.merge(_difference(pictures[0], pictures[1]))
		var pair := Image.create_empty(SIZE * 2, SIZE, false, Image.FORMAT_RGBA8)
		for i in 2:
			pair.blit_rect(pictures[i], Rect2i(0, 0, SIZE, SIZE), Vector2i(SIZE * i, 0))
			pictures[i].save_png(out_dir.path_join("%s_%d_%d.png" % ["cell" if i == 0 else "proxy", view[0], view[1]]))
		pair.save_png(out_dir.path_join("pair_%d_%d.png" % [view[0], view[1]]))
		results.append(result)
	print("BUILD HLODCHECK " + JSON.stringify({"distance": distance, "pixel_m": pixel, "views": results}))
	for viewport in viewports:
		viewport.queue_free()
	await process_frame
	return 0


func _difference(a: Image, b: Image) -> Dictionary:
	var both := 0
	var either := 0
	var light := [0.0, 0.0]
	for y in SIZE:
		for x in SIZE:
			var p := a.get_pixel(x, y)
			var q := b.get_pixel(x, y)
			if p.a > 0.5 or q.a > 0.5:
				either += 1
			if p.a > 0.5 and q.a > 0.5:
				both += 1
				light[0] += p.srgb_to_linear().get_luminance()
				light[1] += q.srgb_to_linear().get_luminance()
	return {
		"iou": float(both) / maxi(either, 1), "pixels": either,
		"stops": log(maxf(light[1], 1e-6) / maxf(light[0], 1e-6)) / log(2.0),
	}
