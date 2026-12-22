extends SceneTree
## Renders IES light verification frames for tests/test_ies.py (feature R15):
##
## Floor verification (default):
##     godot --path game --script res://addons/aaa_render/ies_check.gd -- <out dir> <spot.json> [<omni.json>]
##
## Prints "BUILD IES {json}". Light 2.0 m above a white matte floor (y = 0) with inverse-square attenuation (2.0) and
## 50 m range; top-down orthographic camera, 600 x 600 px covering 6 x 6 m (100 px/m, +X right, -Z up).
##
## Architectural wall-graze showcase:
##     godot --path game --script res://addons/aaa_render/ies_check.gd -- showcase <out dir> <narrow.json> <batwing.json> <street.json>
##
## Prints "BUILD IES SHOWCASE {json}". A 6 x 3 m warm plaster wall with floor, 1280 x 720, eye-height camera facing the
## wall, one downward-aimed warm SpotLight3D near the wall top at identical energy across four shots: plain.png (no
## projector), narrow.png, batwing.png and street.png.

const IesLight := preload("res://addons/aaa_render/ies_light.gd")
const SIZE := Vector2i(600, 600)
const PIXELS_PER_METER := 100.0
const LIGHT_HEIGHT_M := 2.0
const LIGHT_RANGE_M := 50.0
const TARGET_PEAK_ENERGY := 2.8  # ~0.70 linear at nadir (y = 0, H = 2 m), bright and unclipped

const SHOWCASE_SIZE := Vector2i(1280, 720)
const SHOWCASE_ENERGY := 3.2
const SHOWCASE_SPOT_ANGLE := 78.0
const SHOWCASE_LIGHT_COLOR := Color(1.0, 0.90, 0.76)  # warm ~3300 K interior fixture


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() >= 1 and args[0] == "showcase":
		if args.size() != 5:
			push_error("usage: ies_check.gd -- showcase <out dir> <narrow.json> <batwing.json> <street.json>")
			quit(1)
			return
		await _run_showcase(args[1], args[2], args[3], args[4])
		return
	if args.size() < 2 or args.size() > 3:
		push_error("usage: ies_check.gd -- <out dir> <spot.json> [<omni.json>]")
		quit(1)
		return
	await _run_floor_check(args[0], args[1], args[2] if args.size() >= 3 else "")


func _run_floor_check(out_dir: String, spot_json: String, omni_json: String) -> void:
	DirAccess.make_dir_recursive_absolute(out_dir)
	root.size = SIZE

	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color.BLACK
	world.environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	world.environment.tonemap_exposure = 1.0
	root.add_child(world)

	var white := _matte_material(Color.WHITE)
	root.add_child(_box(Vector3(20.0, 0.2, 20.0), Vector3(0.0, -0.1, 0.0), white))

	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = SIZE.y / PIXELS_PER_METER
	camera.far = 30.0
	root.add_child(camera)
	camera.look_at_from_position(Vector3(0.0, 8.0, 0.0), Vector3.ZERO, Vector3(0.0, 0.0, -1.0))

	var stats: Dictionary = {
		"height_m": LIGHT_HEIGHT_M,
		"range_m": LIGHT_RANGE_M,
		"pixels_per_meter": PIXELS_PER_METER,
		"size": [SIZE.x, SIZE.y],
	}

	var spot := SpotLight3D.new()
	spot.name = "Spot"
	spot.position = Vector3(0.0, LIGHT_HEIGHT_M, 0.0)
	spot.rotation_degrees = Vector3(-90.0, 0.0, 0.0)  # local -Z down (-Y), +X right (+X), +Y up (-Z)
	spot.spot_range = LIGHT_RANGE_M
	var spot_ies := IesLight.new()
	spot_ies.name = "SpotIes"
	spot_ies.profile_path = spot_json
	spot_ies.energy_scale = TARGET_PEAK_ENERGY / _peak_candela(spot_json)
	spot.add_child(spot_ies)
	root.add_child(spot)
	if not spot_ies.apply():
		push_error("failed to apply spot IES profile")
		quit(1)
		return
	await _shoot(out_dir.path_join("spot.png"))
	stats["spot"] = {
		"energy": spot.light_energy,
		"spot_angle": spot.spot_angle,
		"spot_attenuation": spot.spot_attenuation,
		"spot_angle_attenuation": spot.spot_angle_attenuation,
		"shadow_enabled": spot.shadow_enabled,
		"state": spot_ies.aaa_get_state()["ies_light"]["SpotIes"],
	}

	if not omni_json.is_empty():
		spot.visible = false
		var omni := OmniLight3D.new()
		omni.name = "Omni"
		omni.position = Vector3(0.0, LIGHT_HEIGHT_M, 0.0)
		omni.omni_range = LIGHT_RANGE_M
		var omni_ies := IesLight.new()
		omni_ies.name = "OmniIes"
		omni_ies.profile_path = omni_json
		omni_ies.energy_scale = TARGET_PEAK_ENERGY / _peak_candela(omni_json)
		omni.add_child(omni_ies)
		root.add_child(omni)
		if not omni_ies.apply():
			push_error("failed to apply omni IES profile")
			quit(1)
			return
		await _shoot(out_dir.path_join("omni.png"))
		stats["omni"] = {
			"energy": omni.light_energy,
			"omni_attenuation": omni.omni_attenuation,
			"shadow_enabled": omni.shadow_enabled,
			"state": omni_ies.aaa_get_state()["ies_light"]["OmniIes"],
		}

	print("BUILD IES " + JSON.stringify(stats))
	quit(0)


func _run_showcase(out_dir: String, narrow_json: String, batwing_json: String, street_json: String) -> void:
	DirAccess.make_dir_recursive_absolute(out_dir)
	root.size = SHOWCASE_SIZE

	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.02, 0.019, 0.018)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.035, 0.032, 0.028)
	world.environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	world.environment.tonemap_exposure = 1.0
	root.add_child(world)

	# 6 m wide x 3 m high warm plaster wall (front face at z = 0) and matte floor (top face at y = 0).
	# Shadows are kept enabled on the light (required by Godot's projector path), while the backdrop planes skip
	# self-shadowing so steep wall grazing shows no shadow-map acne bands.
	var plaster := _matte_material(Color(0.78, 0.73, 0.65))
	var floor_mat := _matte_material(Color(0.46, 0.43, 0.39))
	var wall := _box(Vector3(6.0, 3.0, 0.2), Vector3(0.0, 1.5, -0.1), plaster)
	wall.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var floor_mesh := _box(Vector3(10.0, 0.2, 8.0), Vector3(0.0, -0.1, 3.5), floor_mat)
	floor_mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(wall)
	root.add_child(floor_mesh)

	# Eye-height camera facing the plaster wall so the 6 m wall fills the width and the floor shows below.
	var camera := Camera3D.new()
	camera.fov = 50.0
	camera.far = 30.0
	root.add_child(camera)
	camera.look_at_from_position(Vector3(0.0, 1.55, 3.3), Vector3(0.0, 1.30, 0.0), Vector3.UP)

	var spot := SpotLight3D.new()
	spot.name = "ShowcaseSpot"
	spot.position = Vector3(0.0, 2.78, 0.35)  # close to the wall top, aimed straight down
	spot.rotation_degrees = Vector3(-90.0, 0.0, 0.0)
	spot.light_color = SHOWCASE_LIGHT_COLOR
	spot.light_energy = SHOWCASE_ENERGY
	spot.spot_range = 18.0
	spot.spot_angle = SHOWCASE_SPOT_ANGLE
	spot.spot_attenuation = 2.0
	spot.spot_angle_attenuation = 1.0
	spot.shadow_enabled = true
	root.add_child(spot)

	await _shoot(out_dir.path_join("plain.png"))
	var frames := {"plain": {"energy": spot.light_energy, "spot_angle": spot.spot_angle}}

	var ies := IesLight.new()
	ies.name = "ShowcaseIes"
	spot.add_child(ies)
	var profiles := [["narrow", narrow_json], ["batwing", batwing_json], ["street", street_json]]
	for entry: Array in profiles:
		var label := String(entry[0])
		var json_path := String(entry[1])
		ies.energy_scale = SHOWCASE_ENERGY / _peak_candela(json_path)
		ies.profile_path = json_path
		if not ies.apply():
			push_error("failed to apply showcase profile %s" % label)
			quit(1)
			return
		await _shoot(out_dir.path_join(label + ".png"))
		frames[label] = {
			"energy": spot.light_energy,
			"spot_angle": spot.spot_angle,
			"state": ies.aaa_get_state()["ies_light"]["ShowcaseIes"],
		}

	print("BUILD IES SHOWCASE " + JSON.stringify({"size": [SHOWCASE_SIZE.x, SHOWCASE_SIZE.y], "frames": frames}))
	quit(0)


static func _matte_material(albedo: Color) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = albedo
	mat.roughness = 1.0
	mat.metallic = 0.0
	mat.metallic_specular = 0.0
	return mat


static func _box(size: Vector3, at: Vector3, material: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mesh.material = material
	node.mesh = mesh
	node.position = at
	return node


static func _peak_candela(json_path: String) -> float:
	var data: Variant = JSON.parse_string(FileAccess.get_file_as_string(json_path))
	return float((data as Dictionary)["peak_candela"])


func _shoot(path: String) -> void:
	for _i in 12:
		await process_frame
	await RenderingServer.frame_post_draw
	root.get_texture().get_image().save_png(path)
