extends Node3D
## A sunlit room with a hole in the ceiling and small props, seen by one camera: the picture that bounce light changes
## are measured with. `run.sh` starts it. Settings come from the environment:
##   GI_OUT     file to write, without the extension
##   GI_GATHER  1: final gather (ray traced or screen space), 0: light probes only
##   GI_SUN     0 turns the sun off, which leaves the sky in the ceiling hole
##   GI_FRAMES  frames to settle before the picture
##   GI_INSET   1 makes the probes' box smaller than the room, so that walls and ceiling lie outside it
##   GI_MARGIN  ProbeGIVolume.geometry_margin in metres

const GREY := Color(0.75, 0.75, 0.75)
const WHITE := Color(0.8, 0.8, 0.8)
const WOOD := Color(0.6, 0.45, 0.3)
const COLORS: Array[Color] = [Color(0.8, 0.1, 0.1), Color(0.1, 0.3, 0.8), Color(0.85, 0.7, 0.1), Color(0.2, 0.6, 0.25)]


func _ready() -> void:
	_add_sky()
	_add_shell()
	_add_props()
	if _option("GI_SUN", "1") == "1":
		_add_sun()
	_add_camera()
	var volume := _add_probes()
	var gather := _option("GI_GATHER", "1") == "1"
	ProjectSettings.set_setting("rendering/ray_tracing/final_gather", gather)
	ProjectSettings.set_setting("rendering/global_illumination/probe_gi/screen_space_gather", gather)
	for i in int(_option("GI_FRAMES", "200")):
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	get_viewport().get_texture().get_image().save_png(_option("GI_OUT", "/tmp/gi_compare") + ".png")
	print("TRIANGLES ", volume.get_triangle_count())
	get_tree().quit()


func _option(variable: String, default: String) -> String:
	var value := OS.get_environment(variable)
	return value if value != "" else default


func _add_sky() -> void:
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.45, 0.55, 0.7)
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = environment.background_color
	environment.ambient_light_energy = 0.4
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	add_child(world)


## 10 x 4 x 10 m, a 4 x 4 m hole in the ceiling, a red wall on the left and a green one on the right.
func _add_shell() -> void:
	_add_box(Vector3(10.4, 0.2, 10.4), Vector3(0, -0.1, 0), GREY)
	_add_box(Vector3(0.2, 4, 10), Vector3(-5.1, 2, 0), Color(0.8, 0.15, 0.1))
	_add_box(Vector3(0.2, 4, 10), Vector3(5.1, 2, 0), Color(0.15, 0.7, 0.2))
	for z: float in [-5.1, 5.1]:
		_add_box(Vector3(10, 4, 0.2), Vector3(0, 2, z), GREY)
	for side: float in [-3.7, 3.7]:
		_add_box(Vector3(10.4, 0.2, 3), Vector3(0, 4.1, side), GREY)
		_add_box(Vector3(3, 0.2, 4.4), Vector3(side, 4.1, 0), GREY)


## A table, shelves with books, balls, steps and a thin red board: contacts, small gaps and thin things.
func _add_props() -> void:
	_add_box(Vector3(1.2, 1.6, 1.2), Vector3(-2.8, 0.8, -2.5), GREY)
	_add_ball(1.6, Vector3(2.6, 0.8, -2.6), Color(0.8, 0.75, 0.6))
	_add_box(Vector3(1.6, 0.06, 0.9), Vector3(0.2, 0.75, -3.2), WOOD)
	for x: float in [-0.5, 0.9]:
		for z: float in [-3.55, -2.85]:
			_add_box(Vector3(0.06, 0.72, 0.06), Vector3(x, 0.36, z), WOOD)
	for i in 3:
		_add_box(Vector3(2.0, 0.04, 0.35), Vector3(0.2, 1.5 + i * 0.4, -4.82), WHITE)
	for i in 12:
		_add_box(Vector3(0.05, 0.22 + 0.02 * (i % 4), 0.2), Vector3(-0.6 + i * 0.06, 1.65, -4.82), COLORS[i % 4])
	for i in 6:
		_add_ball(0.28, Vector3(-1.4 + i * 0.5, 0.14, -1.9 - 0.15 * (i % 2)), COLORS[i % 4] if i % 2 else WHITE)
	_add_box(Vector3(0.5, 0.35, 0.4), Vector3(0.2, 0.96, -3.2), WHITE)
	_add_box(Vector3(0.02, 1.2, 0.9), Vector3(1.7, 0.6, -3.0), Color(0.85, 0.1, 0.1))
	for i in 5:
		_add_box(Vector3(1.4, 0.12, 0.3), Vector3(-1.6, 0.06 + i * 0.12, -4.4 - i * 0.12), WHITE)


func _add_sun() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-62, -25, 0)
	sun.light_energy = 3.0
	sun.shadow_enabled = true
	add_child(sun)


func _add_camera() -> void:
	var camera := Camera3D.new()
	camera.position = Vector3(0.66, 1.5, -0.2)
	camera.fov = 75
	add_child(camera)
	camera.look_at(Vector3(0, 0.75, -4))
	camera.current = true


func _add_probes() -> ProbeGIVolume:
	var inset := _option("GI_INSET", "0") == "1"
	var volume := ProbeGIVolume.new()
	volume.position = Vector3(0, 1.97 if inset else 2.0, 0)
	volume.size = Vector3(9.6, 3.7, 9.6) if inset else Vector3(10.4, 4.4, 10.4)
	volume.probe_counts = Vector3i(9, 5, 9)
	volume.hysteresis = 0.95
	volume.geometry_margin = float(_option("GI_MARGIN", "10"))
	add_child(volume)
	return volume


func _add_box(size: Vector3, center: Vector3, color: Color) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size
	_add_mesh(mesh, center, color)


func _add_ball(diameter: float, center: Vector3, color: Color) -> void:
	var mesh := SphereMesh.new()
	mesh.radius = diameter * 0.5
	mesh.height = diameter
	_add_mesh(mesh, center, color)


func _add_mesh(mesh: Mesh, center: Vector3, color: Color) -> void:
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = center
	add_child(instance)
