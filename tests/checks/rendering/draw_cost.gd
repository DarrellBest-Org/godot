extends Node3D

# Prints how long the processor takes to draw 12,000 things of 6,000 meshes under a sun. They are made in a shuffled order, so that they lie all
# over memory as they do in a big game. Compare two builds on the same machine; nothing passes or fails.

const MESHES := 6000
const COPIES := 2
const MATERIALS := 400
const SETTLE_FRAMES := 90
const MEASURED_FRAMES := 600

var _frame := 0
var _times: Array[float] = []


func _ready() -> void:
	seed(7)
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)

	var camera := Camera3D.new()
	camera.far = 2000
	add_child(camera)
	camera.look_at_from_position(Vector3(0, 60, 160), Vector3.ZERO)
	var sun := DirectionalLight3D.new()
	sun.rotation = Vector3(-0.8, 0.5, 0)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 600
	add_child(sun)

	var materials: Array[StandardMaterial3D] = []
	for i in MATERIALS:
		var material := StandardMaterial3D.new()
		material.albedo_color = Color.from_hsv(randf(), 0.5, 0.8)
		materials.append(material)

	var things: Array[MeshInstance3D] = []
	for i in MESHES:
		var box := BoxMesh.new()
		box.size = Vector3.ONE * randf_range(0.5, 2)
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, box.get_mesh_arrays())
		var material: Material = materials.pick_random()
		for j in COPIES:
			var thing := MeshInstance3D.new()
			thing.mesh = mesh
			thing.material_override = material
			thing.position = Vector3(randf_range(-120, 120), randf_range(0, 40), randf_range(-150, 100))
			things.append(thing)
	things.shuffle()
	for thing in things:
		add_child(thing)


func _process(_delta: float) -> void:
	_frame += 1
	if _frame <= SETTLE_FRAMES:
		return
	_times.append(RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()))
	if _times.size() < MEASURED_FRAMES:
		return
	_times.sort()
	print("%d draw calls, processor %.2f ms (median), %.2f ms (fastest quarter)" % [RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME), _times[_times.size() / 2], _times[_times.size() / 4]])
	get_tree().quit()
