extends Node3D

# Occluders come, go, move, change their shape and are turned off and on, in any order. What they hide must follow.
# The camera looks straight ahead without perspective at a grid of boxes, each with room for one wall in front of it,
# so a box is drawn exactly when nothing stands there.

const SIDE := 12
const ROUNDS := 40
const CHANGES := 14
const WALL := Vector3(1.9, 1.9, 0.2)
const SMALL := Vector3(0.1, 0.1, 0.1)

var _walls: Array[OccluderInstance3D] = []
var _random := RandomNumberGenerator.new()


func _ready() -> void:
	_random.seed = 7
	get_viewport().use_occlusion_culling = true
	RenderingServer.viewport_set_occlusion_rays_per_thread(16384) # So that every box gets rays of its own.
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = SIDE * 2.0
	camera.position.z = 20
	add_child(camera)
	var mesh := BoxMesh.new()
	mesh.size = Vector3.ONE * 0.5
	for i: int in SIDE * SIDE:
		var box := MeshInstance3D.new()
		box.mesh = mesh
		box.position = _place(i)
		add_child(box)
		_walls.append(null)
	var wrong := 0
	for round: int in ROUNDS:
		RenderingServer.viewport_set_occlusion_culling_build_quality(round / 4 % 3)
		for i: int in CHANGES:
			_change(_random.randi() % _walls.size())
		var expected := 0
		for i: int in _walls.size():
			if not _hides(i):
				expected += 1
		# The list follows some frames later, and a box that was in view stays drawn for a few more.
		for i: int in 16:
			await get_tree().process_frame
			OS.delay_msec(4)
		var drawn := RenderingServer.viewport_get_render_info(get_viewport().get_viewport_rid(), RenderingServer.VIEWPORT_RENDER_INFO_TYPE_VISIBLE, RenderingServer.VIEWPORT_RENDER_INFO_OBJECTS_IN_FRAME)
		if drawn != expected:
			wrong += 1
			print("Round %d: %d boxes drawn, %d stand free" % [round, drawn, expected])
	print("%s: %d of %d rounds with the wrong boxes hidden" % ["OK" if wrong == 0 else "FAIL", wrong, ROUNDS])
	get_tree().quit(0 if wrong == 0 else 1)


func _place(i: int) -> Vector3:
	return Vector3(i % SIDE - SIDE / 2.0 + 0.5, i / SIDE - SIDE / 2.0 + 0.5, 0) * 2.0


func _hides(i: int) -> bool:
	var wall := _walls[i]
	return wall != null and wall.visible and wall.position.z > 0 and (wall.occluder as BoxOccluder3D).size == WALL


func _change(i: int) -> void:
	var wall := _walls[i]
	if wall == null:
		wall = OccluderInstance3D.new()
		wall.occluder = BoxOccluder3D.new()
		(wall.occluder as BoxOccluder3D).size = WALL
		wall.position = _place(i) + Vector3(0, 0, 3)
		add_child(wall)
		_walls[i] = wall
		return
	match _random.randi() % 5:
		0:
			wall.free()
			_walls[i] = null
		1:
			wall.visible = not wall.visible
		2:
			wall.position.z = -wall.position.z
		3:
			var box := wall.occluder as BoxOccluder3D
			box.size = SMALL if box.size == WALL else WALL
		4:
			remove_child(wall)
			add_child(wall)
