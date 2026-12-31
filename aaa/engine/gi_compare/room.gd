extends Node3D
## A sunlit room with a hole in the ceiling and small props, seen by one camera: the picture that bounce light changes
## are measured with. `run.sh` starts it. Settings come from the environment:
##   GI_OUT     file to write, without the extension
##   GI_GATHER  1: final gather (ray traced or screen space), 0: light probes only
##   GI_SUN     0 turns the sun off, which leaves the sky in the ceiling hole
##   GI_FRAMES  frames to settle before the picture
##   GI_INSET   1 makes the probes' box smaller than the room, so that walls and ceiling lie outside it
##   GI_MARGIN  ProbeGIVolume.geometry_margin in metres
##   GI_METHOD  probes (the default; needs our engine), or what stock Godot has: sdfgi, voxelgi, none
##   GI_SKY_LINEAR  1 hands the sky's colour over already linear, to tell a colour space fault from a lighting one
##   GI_PERF    seconds to record GPU pass times for after the picture (start Godot with --gpu-profile)
## Beside the picture it writes GI_OUT.json: what is in the room, for `cycles_room.py`, and what drew it.

const DEFAULTS: Dictionary[String, String] = {
	"GI_METHOD": "probes",
	"GI_GATHER": "1",
	"GI_SUN": "1",
	"GI_FRAMES": "200",
	"GI_INSET": "0",
	"GI_MARGIN": "10",
	"GI_SKY_LINEAR": "0",
	"GI_PERF": "0",
	"GI_OUT": "/tmp/gi_compare",
}
const SKY := Color(0.45, 0.55, 0.7)
const SKY_AMBIENT := 0.4
const SUN_ENERGY := 3.0
const SUN_DEGREES := Vector3(-62, -25, 0)
const GREY := Color(0.75, 0.75, 0.75)
const WHITE := Color(0.8, 0.8, 0.8)
const WOOD := Color(0.6, 0.45, 0.3)
const COLORS: Array[Color] = [Color(0.8, 0.1, 0.1), Color(0.1, 0.3, 0.8), Color(0.85, 0.7, 0.1), Color(0.2, 0.6, 0.25)]

## Everything with a surface, as it was added.
var _shapes: Array[Dictionary] = []


func _ready() -> void:
	var method := _option("GI_METHOD")
	var environment := _add_sky(method)
	_add_shell()
	_add_props()
	var sunny := _option("GI_SUN") == "1"
	if sunny:
		_add_sun()
	var camera := _add_camera()
	var volume := _add_method(method, environment)
	if method != "none" and volume == null and method != "sdfgi":
		push_error("This engine cannot run GI_METHOD=%s." % method)
		get_tree().quit(1)
		return
	var gather := _option("GI_GATHER") == "1"
	ProjectSettings.set_setting("rendering/ray_tracing/final_gather", gather)
	ProjectSettings.set_setting("rendering/global_illumination/probe_gi/screen_space_gather", gather)
	for i in int(_option("GI_FRAMES")):
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var out := _option("GI_OUT")
	get_viewport().get_texture().get_image().save_png(out + ".png")
	if method == "probes":
		print("TRIANGLES ", volume.call("get_triangle_count"))
	var report := {
		"room": _describe(camera, sunny),
		"method": method,
		"engine": Engine.get_version_info(),
		"adapter": {
			"name": RenderingServer.get_video_adapter_name(),
			"type": RenderingServer.get_video_adapter_type(),
			"api": RenderingServer.get_video_adapter_api_version(),
			"driver": OS.get_video_adapter_driver_info(),
		},
		"size": [get_viewport().size.x, get_viewport().size.y],
		"settings": _settings(),
		"perf": await _measure_passes(float(_option("GI_PERF"))),
	}
	FileAccess.open(out + ".json", FileAccess.WRITE).store_string(JSON.stringify(report, "  "))
	get_tree().quit()


## Null when no time was asked for. run.sh puts the harness's own recorder beside this script.
func _measure_passes(seconds: float) -> Variant:
	if seconds <= 0.0:
		return null
	var recorder: RefCounted = load("res://perf_recorder.gd").new()
	await recorder.call("record", get_tree(), get_viewport(), seconds)
	return recorder.call("summary", true)


## What this run used, defaults filled in. `report.py` only compares the times of runs that agree on it.
func _settings() -> Dictionary:
	var settings := {}
	for variable in DEFAULTS:
		if variable not in ["GI_METHOD", "GI_OUT"]:
			settings[variable] = _option(variable)
	settings["vsync"] = DisplayServer.window_get_vsync_mode()
	settings["renderer"] = RenderingServer.get_current_rendering_method()
	settings["ray_tracing"] = ProjectSettings.get_setting("rendering/ray_tracing/enabled", false)
	return settings


## The room in Godot's units and axes. Colours are as written above (sRGB): the reader converts them itself.
func _describe(camera: Camera3D, sunny: bool) -> Dictionary:
	var basis := camera.global_basis
	var toward_sun := Basis.from_euler(SUN_DEGREES * PI / 180.0).z
	return {
		"shapes": _shapes,
		"sky": _rgb(SKY),
		"sun": {"energy": SUN_ENERGY, "toward": _xyz(toward_sun)} if sunny else null,
		"camera": {
			"position": _xyz(camera.global_position), "fov": camera.fov,
			"x": _xyz(basis.x), "y": _xyz(basis.y), "z": _xyz(basis.z),
		},
	}


func _xyz(v: Vector3) -> Array[float]:
	return [v.x, v.y, v.z]


func _rgb(c: Color) -> Array[float]:
	return [c.r, c.g, c.b]


func _option(variable: String) -> String:
	var value := OS.get_environment(variable)
	return value if value != "" else DEFAULTS[variable]


func _add_sky(method: String) -> Environment:
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = SKY.srgb_to_linear() if _option("GI_SKY_LINEAR") == "1" else SKY
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	environment.ambient_light_color = SKY
	# The probes' box holds the whole room, so there the ambient light plays no part. The stock methods do read it: they get
	# the sky as bright as it is.
	environment.ambient_light_energy = SKY_AMBIENT if method == "probes" else 1.0
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	var world := WorldEnvironment.new()
	world.environment = environment
	add_child(world)
	return environment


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
	sun.rotation_degrees = SUN_DEGREES
	sun.light_energy = SUN_ENERGY
	sun.shadow_enabled = true
	add_child(sun)


func _add_camera() -> Camera3D:
	var camera := Camera3D.new()
	camera.position = Vector3(0.66, 1.5, -0.2)
	camera.fov = 75
	add_child(camera)
	camera.look_at(Vector3(0, 0.75, -4))
	camera.current = true
	return camera


func _add_method(method: String, environment: Environment) -> Node3D:
	match method:
		"probes":
			return _add_probes()
		"voxelgi":
			return _add_voxels()
		"sdfgi":
			environment.sdfgi_enabled = true
			environment.sdfgi_use_occlusion = true  # Meant for rooms: without it more light comes through the walls.
	return null


## By name: stock Godot has no such class, and must still be able to load this script.
func _add_probes() -> Node3D:
	if not ClassDB.class_exists("ProbeGIVolume"):
		return null
	var inset := _option("GI_INSET") == "1"
	var volume: Node3D = ClassDB.instantiate("ProbeGIVolume")
	volume.position = Vector3(0, 1.97 if inset else 2.0, 0)
	volume.set("size", Vector3(9.6, 3.7, 9.6) if inset else Vector3(10.4, 4.4, 10.4))
	volume.set("probe_counts", Vector3i(9, 5, 9))
	volume.set("hysteresis", 0.95)
	volume.set("geometry_margin", float(_option("GI_MARGIN")))
	add_child(volume)
	return volume


func _add_voxels() -> VoxelGI:
	var voxels := VoxelGI.new()
	voxels.position = Vector3(0, 2, 0)
	voxels.size = Vector3(10.8, 4.8, 10.8)
	voxels.subdiv = VoxelGI.SUBDIV_256
	add_child(voxels)
	voxels.bake()
	return voxels


func _add_box(size: Vector3, center: Vector3, color: Color) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size
	_shapes.append({"size": _xyz(size), "at": _xyz(center), "color": _rgb(color)})
	_add_mesh(mesh, center, color)


func _add_ball(diameter: float, center: Vector3, color: Color) -> void:
	var mesh := SphereMesh.new()
	mesh.radius = diameter * 0.5
	mesh.height = diameter
	_shapes.append({"diameter": diameter, "at": _xyz(center), "color": _rgb(color)})
	_add_mesh(mesh, center, color)


func _add_mesh(mesh: Mesh, center: Vector3, color: Color) -> void:
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	instance.position = center
	add_child(instance)
