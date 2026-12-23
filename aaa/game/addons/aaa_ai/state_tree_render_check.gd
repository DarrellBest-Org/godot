extends SceneTree
## Small example scene for the state trees: one `AaaStateTreeExampleGuard` patrols, hears a noise, sees an intruder,
## chases, loses and searches for them, and goes back. Draws it with the debug label at each stage:
##
##     godot --path game --script res://addons/aaa_ai/state_tree_render_check.gd -- <out dir>
##
## (Needs a renderer; prints "BUILD STATE_TREE_RENDER {json}".) Saves a 1280 x 720 picture a stage and `sheet.png` with
## all of them and the guard's history.

const FRAME := 1.0 / 60.0
const SIZE := Vector2i(1280, 720)
const CELL := Vector2i(960, 540)
const FOOTER := 500
## Seconds into a state at which to draw it.
const STAGES: Array[Array] = [["walk", 1.5], ["go", 2.5], ["inspect", 0.7], ["chase", 0.5], ["sweep", 1.2], ["return", 1.5]]
const TITLES: Array[String] = [
	"patrol: walks its beat", "a noise (yellow ring): goes to look", "nothing there: looks round",
	"sees the intruder (red): chases", "loses them: searches where last seen", "gives up: walks back",
]
const NOISE_AT := Vector3(1.0, 0.0, -2.0)
const FLIGHT: Array[Vector3] = [Vector3(-3.0, 0.0, -4.5), Vector3(-6.0, 0.0, -4.6),
		Vector3(-7.5, 0.0, -2.0), Vector3(-40.0, 0.0, 0.0)]
const FLIGHT_SPEED := 5.5

var _guard: AaaStateTreeExampleGuard
var _intruder: Node3D
var _cone: MeshInstance3D


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: state_tree_render_check.gd -- <out dir>")
		quit(1)
		return
	DirAccess.make_dir_recursive_absolute(args[0])
	root.size = SIZE
	_build_scene()

	var manager := AaaStateTreeManager.new()
	manager.random_seed = 3
	root.add_child(manager)
	manager.set_process(false)
	_guard.run = manager.add(_guard, AaaStateTreeExampleGuard.build_tree())
	manager.set_process(false)  # stepped by hand below, so the pictures do not depend on the machine
	var label := AaaStateTreeLabel.new()
	label.show_values = [&"sees_target", &"energy"]
	label.run = _guard.run
	_guard.add_child(label)

	var ring := _shape(TorusMesh.new(), Color(1.0, 0.85, 0.1), NOISE_AT + Vector3.UP * 0.1)
	ring.visible = false
	var pictures: Array[Image] = []
	var stages: Array[Dictionary] = []
	var time := 0.0
	var leg := 0
	while stages.size() < STAGES.size() and time < 60.0:
		time += FRAME
		if not ring.visible and time > 2.6:
			ring.visible = true
			_guard.hear(NOISE_AT)
		if leg == 0 and _guard.run.is_in("inspect") and _guard.run.time_in_state() > 0.8:
			_intruder.position = FLIGHT[0]
			_intruder.visible = true
			leg = 1
		elif leg > 0 and leg < FLIGHT.size() and (leg > 1 or _guard.run.is_in("chase")):
			_intruder.position = _intruder.position.move_toward(FLIGHT[leg], FLIGHT_SPEED * FRAME)
			if _intruder.position.is_equal_approx(FLIGHT[leg]):
				leg += 1
		_guard.advance(FRAME)
		manager.step(FRAME)
		var stage := STAGES[stages.size()]
		if _guard.run.is_in(stage[0]) and _guard.run.time_in_state() >= stage[1]:
			(_cone.material_override as StandardMaterial3D).albedo_color = \
					Color(1.0, 0.25, 0.15, 0.3) if _guard.run.values[&"sees_target"] else Color(0.4, 0.8, 1.0, 0.22)
			for i in 4:
				await process_frame
			await RenderingServer.frame_post_draw
			var picture := root.get_texture().get_image()
			picture.save_png(args[0].path_join("%d_%s.png" % [stages.size() + 1, stage[0]]))
			pictures.append(picture)
			var at := root.get_camera_3d().unproject_position(label.global_position)
			stages.append({"time": snappedf(time, 0.01), "path": _guard.run.active_path(), "label": label.text,
					"label_at": [at.x, at.y]})

	var history := _guard.run.history()
	await _save_sheet(pictures, stages, history, args[0].path_join("sheet.png"))
	print("BUILD STATE_TREE_RENDER " + JSON.stringify({"stages": stages, "history": history}))
	quit(0)


func _build_scene() -> void:
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.13, 0.15, 0.18)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.75, 0.82, 0.95)
	world.environment.ambient_light_energy = 0.5
	root.add_child(world)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-55.0, 35.0, 0.0)
	sun.shadow_enabled = true
	root.add_child(sun)
	var camera := Camera3D.new()
	camera.fov = 52.0
	root.add_child(camera)
	camera.look_at_from_position(Vector3(-4.8, 14.5, 13.0), Vector3(-4.8, 0.0, -1.2))

	var ground := PlaneMesh.new()
	ground.size = Vector2(80.0, 80.0)
	_shape(ground, Color(0.30, 0.33, 0.32), Vector3.ZERO)
	_guard = AaaStateTreeExampleGuard.new()
	_guard.beat = [Vector3(-1.0, 0.0, 3.5), Vector3(-7.0, 0.0, 3.5)]
	_guard.position = _guard.beat[0] - Vector3(0.5, 0.0, 0.0)
	_guard.walls = [AABB(Vector3(-5.2, 0.0, -4.0), Vector3(0.4, 1.8, 4.0))]
	root.add_child(_guard)
	for wall in _guard.walls:
		var box := BoxMesh.new()
		box.size = wall.size
		_shape(box, Color(0.62, 0.58, 0.52), wall.get_center())
	for post in _guard.beat:
		var disc := CylinderMesh.new()
		disc.top_radius = 0.3
		disc.bottom_radius = 0.3
		disc.height = 0.04
		_shape(disc, Color(0.35, 0.65, 0.9), post)
	_shape(CapsuleMesh.new(), Color(0.2, 0.5, 0.95), Vector3.UP, _guard)
	var nose := BoxMesh.new()
	nose.size = Vector3(0.25, 0.2, 0.5)
	_shape(nose, Color(0.95, 0.95, 0.95), Vector3(0.0, 1.5, 0.5), _guard)
	_cone = _shape(_sight_mesh(), Color(0.4, 0.8, 1.0, 0.22), Vector3.UP * 0.06, _guard)

	_intruder = Node3D.new()
	_intruder.position = Vector3(0.0, 0.0, 60.0)
	_intruder.visible = false
	root.add_child(_intruder)
	_shape(CapsuleMesh.new(), Color(0.9, 0.2, 0.15), Vector3.UP, _intruder)
	_guard.target = _intruder


func _shape(mesh: Mesh, color: Color, at: Vector3, parent: Node = root) -> MeshInstance3D:
	var shape := MeshInstance3D.new()
	shape.mesh = mesh
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	if color.a < 1.0:
		material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		material.cull_mode = BaseMaterial3D.CULL_DISABLED
		shape.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	shape.material_override = material
	shape.position = at
	parent.add_child(shape)
	return shape


## The guard's field of view, flat on the ground (walls do not cut it).
func _sight_mesh() -> Mesh:
	var half := acos(AaaStateTreeExampleGuard.SIGHT_COSINE)
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in 24:
		tool.add_vertex(Vector3.ZERO)
		for side: int in [i, i + 1]:
			var angle := lerpf(-half, half, side / 24.0)
			tool.add_vertex(Vector3(sin(angle), 0.0, cos(angle)) * AaaStateTreeExampleGuard.SIGHT_RANGE)
	return tool.commit()


func _save_sheet(pictures: Array[Image], stages: Array[Dictionary], history: Array[Dictionary], path: String) -> void:
	var rows := ceili(pictures.size() / 2.0)
	var sheet := SubViewport.new()
	sheet.size = Vector2i(CELL.x * 2, CELL.y * rows + FOOTER)
	sheet.disable_3d = true
	sheet.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	root.add_child(sheet)
	for i in pictures.size():
		var corner := Vector2(CELL.x * (i % 2), CELL.y * (i / 2))
		var view := TextureRect.new()
		view.texture = ImageTexture.create_from_image(pictures[i])
		view.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		view.position = corner
		view.size = CELL
		sheet.add_child(view)
		_write(sheet, "%d.  %.1f s   %s" % [i + 1, stages[i]["time"], TITLES[i]], corner + Vector2(16.0, CELL.y - 46.0), 26)
	var lines: Array[String] = ["history():"]
	for entry in history:
		lines.append("%5.1f s   %s   <   %s" % [entry["time"], entry["to"], entry["reason"]])
	_write(sheet, "\n".join(lines), Vector2(24.0, CELL.y * rows + 12.0), 22)
	for i in 3:
		await process_frame
	await RenderingServer.frame_post_draw
	sheet.get_texture().get_image().save_png(path)


func _write(on: Node, text: String, at: Vector2, size: int) -> void:
	var label := Label.new()
	label.text = text
	label.position = at
	label.add_theme_font_size_override("font_size", size)
	label.add_theme_color_override("font_outline_color", Color.BLACK)
	label.add_theme_constant_override("outline_size", 8)
	on.add_child(label)
