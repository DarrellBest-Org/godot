extends Node3D

# A height map collider that is hidden collides with nothing, so it must not be drawn when it moves. When it is shown again, it must know
# the ground of where it is by then. This moves a hidden one over 4,000 things and times the processor against one that stands still, then
# lets particles fall on a roof that the collider only came over while it was hidden.

const FRAMES := 60

var _frame := 0
var _roofs := GPUParticlesCollisionHeightField3D.new()
var _still: Array[float] = []
var _moving: Array[float] = []
var _fallen_through: Array[int] = []


func _ready() -> void:
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	var camera := Camera3D.new()
	add_child(camera)
	camera.look_at_from_position(Vector3(0, -2, 6), Vector3(0, -2, 0))
	# All behind the camera, so that only the height map draws them.
	var box := BoxMesh.new()
	for i in 4000:
		var thing := MeshInstance3D.new()
		var material := StandardMaterial3D.new()
		thing.mesh = box
		thing.material_override = material
		thing.scale = Vector3.ONE * (0.2 + 0.0001 * i)
		thing.position = Vector3(i % 40 - 20, 0, 30 + i / 40 * 0.4)
		add_child(thing)
	_roofs.size = Vector3(60, 20, 60)
	_roofs.position = Vector3(0, 0, 50)
	_roofs.visible = false
	add_child(_roofs)

	var roof := MeshInstance3D.new()
	var plate := BoxMesh.new()
	plate.size = Vector3(12, 0.2, 12)
	roof.mesh = plate
	add_child(roof)
	var rain := GPUParticles3D.new()
	var fall := ParticleProcessMaterial.new()
	fall.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_BOX
	fall.emission_box_extents = Vector3(2, 0.5, 2)
	fall.gravity = Vector3(0, -20, 0)
	fall.collision_mode = ParticleProcessMaterial.COLLISION_HIDE_ON_CONTACT
	rain.process_material = fall
	var drop := QuadMesh.new()
	drop.size = Vector2(0.2, 0.2)
	var red := StandardMaterial3D.new()
	red.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	red.albedo_color = Color.RED
	red.billboard_mode = BaseMaterial3D.BILLBOARD_ENABLED
	drop.material = red
	rain.draw_pass_1 = drop
	rain.amount = 400
	rain.lifetime = 1.0
	rain.fixed_fps = 60
	rain.position = Vector3(0, 2, 0)
	rain.visibility_aabb = AABB(Vector3(-20, -30, -20), Vector3(40, 60, 40))
	add_child(rain)


## Drops in the picture, all of which lies under the roof.
func _drops() -> int:
	var picture := get_viewport().get_texture().get_image()
	var count := 0
	for x in range(0, picture.get_width(), 2):
		for y in range(picture.get_height() / 2, picture.get_height(), 2):
			var p := picture.get_pixel(x, y)
			if p.r > 0.8 and p.g < 0.2 and p.b < 0.2:
				count += 1
	return count


func _median(times: Array[float]) -> float:
	times.sort()
	return times[times.size() / 2]


func _process(_delta: float) -> void:
	_frame += 1
	var time := RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()) + RenderingServer.get_frame_setup_time_cpu()
	if _frame > 60 and _frame <= 60 + FRAMES:
		_still.append(time)
	elif _frame > 70 + FRAMES and _frame <= 70 + 2 * FRAMES:
		_moving.append(time)
	if _frame > 60 + FRAMES and _frame <= 70 + 2 * FRAMES:
		_roofs.position.x = sin(_frame)
	elif _frame == 71 + 2 * FRAMES:
		_fallen_through.append(_drops())   # none to stop them: there must be some
		_roofs.position = Vector3.ZERO
	elif _frame == 75 + 2 * FRAMES:
		_roofs.visible = true
	elif _frame == 75 + 5 * FRAMES:
		_fallen_through.append(_drops())
		_report()


func _report() -> void:
	var still := _median(_still)
	var moving := _median(_moving)
	print("Hidden and still %.2f ms, hidden and moving %.2f ms. Drops under the roof: %d without the collider, %d after it was shown." %
			[still, moving, _fallen_through[0], _fallen_through[1]])
	var faults := PackedStringArray()
	if moving > still + maxf(1.0, still):
		faults.append("a hidden height map is drawn when it moves")
	if _fallen_through[0] == 0:
		faults.append("no drops to test with")
	if _fallen_through[1] > 0:
		faults.append("drops fall through the roof: the height map is not that of where it was shown")
	print("OK" if faults.is_empty() else "FAIL: " + ", ".join(faults))
	get_tree().quit(0 if faults.is_empty() else 1)
