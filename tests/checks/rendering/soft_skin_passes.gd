extends Node3D
# Things that move and things with subsurface scattering are drawn in passes of their own. Two engine builds must give the same pictures: things
# that stand, slide, turn and appear, with and without scattering, before fog, behind glass, and as one kind that shares mesh and material.

const FRAMES := 40
const KEEP := [2, 8, 20, 39]

var _movers: Array[Node3D] = []


func _ready() -> void:
	seed(1)
	var shots := OS.get_environment("SHOTS")
	var kinds := OS.get_environment("KINDS").split(",", false) if OS.has_environment("KINDS") else PackedStringArray(["plain", "msaa", "taa", "fsr2"])
	for kind: String in kinds:
		var view := SubViewport.new()
		view.size = Vector2i(480, 270)
		view.own_world_3d = true
		view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		view.msaa_3d = Viewport.MSAA_4X if kind == "msaa" else Viewport.MSAA_DISABLED
		view.use_taa = kind == "taa"
		if kind == "fsr2":
			view.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2
			view.scaling_3d_scale = 0.67
		add_child(view)
		_movers.clear()
		_fill(view)
		for frame: int in FRAMES:
			_move(frame)
			await RenderingServer.frame_post_draw
			if frame in KEEP and not shots.is_empty():
				view.get_texture().get_image().save_png("%s/%s-%02d.png" % [shots, kind, frame])
		view.queue_free()
		await get_tree().process_frame
	print("OK")
	get_tree().quit()


func _move(frame: int) -> void:
	for i: int in _movers.size():
		_movers[i].position.x = -3.0 + i * 1.5 + 0.03 * frame
		_movers[i].rotation.y = 0.05 * frame * (i + 1)
	if frame == 10:
		_movers[0].visible = false
	if frame == 15:
		_movers[0].visible = true


func _fill(view: SubViewport) -> void:
	var camera := Camera3D.new()
	camera.position = Vector3(0, 1.5, 7)
	view.add_child(camera)
	var lamp := DirectionalLight3D.new()
	lamp.shadow_enabled = true
	lamp.rotation = Vector3(-0.7, 0.6, 0)
	view.add_child(lamp)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.2, 0.3, 0.5)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.4, 0.4, 0.5)
	world.environment.fog_enabled = true
	world.environment.fog_density = 0.03
	view.add_child(world)

	var skin := _paint(Color(0.9, 0.6, 0.5))
	skin.subsurf_scatter_enabled = true
	skin.subsurf_scatter_strength = 1.0
	skin.subsurf_scatter_skin_mode = true
	var wax := _paint(Color(0.8, 0.8, 0.5))
	wax.subsurf_scatter_enabled = true
	wax.subsurf_scatter_strength = 0.6
	var stone := _paint(Color(0.5, 0.5, 0.45))
	var bright := _paint(Color(0.3, 0.6, 0.3))
	bright.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	var glass := _paint(Color(0.6, 0.8, 1.0, 0.35))
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA

	_add(view, BoxMesh.new(), stone, Vector3(0, -1, 0), Vector3(20, 0.2, 20))
	var ball := SphereMesh.new()
	var box := BoxMesh.new()
	for i: int in 6:   # these share a mesh and a material, and some of them move
		_add(view, box, stone, Vector3(i * 1.4 - 3.5, 0, -2.5))
	for i: int in 3:
		_add(view, ball, [skin, wax, bright][i], Vector3(i * 2.4 - 2.4, 2, -1))
	_add(view, box, glass, Vector3(1.2, 0.6, 2.5), Vector3(2, 2, 0.05))
	for i: int in 5:
		_movers.append(_add(view, box if i % 2 == 0 else ball, [stone, skin, skin, wax, bright][i], Vector3(-3.0 + i * 1.5, 0, 0)))


func _paint(colour: Color) -> StandardMaterial3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = colour
	material.roughness = 0.3
	return material


func _add(view: SubViewport, mesh: Mesh, material: Material, at: Vector3, size := Vector3.ONE) -> MeshInstance3D:
	var thing := MeshInstance3D.new()
	thing.mesh = mesh
	thing.material_override = material
	thing.position = at
	thing.scale = size
	view.add_child(thing)
	return thing
