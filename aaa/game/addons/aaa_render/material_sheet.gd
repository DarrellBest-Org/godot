extends SceneTree
## Draws one flat panel per material under fixed lights for `aaa material-sheet` (R10).
##
##     godot --path game --script res://addons/aaa_render/material_sheet.gd -- <request.json>
##
## The request: `out` (folder), `panel` (pixels a side), `lights` (name: `direction` towards the sun, `sun`, `sky`),
## `materials` (id: `albedo`, `normal`, `arm` as res:// paths, the same as absolute paths under `files`, and `regions`,
## name: [u, v, span], from the texture's upper left) and `source_region` (the one of the regions to draw once more
## from the files as downloaded, before import compresses them). A panel is one region of the maps on a square facing +Z, seen
## straight on without perspective, so a pixel always covers the same texels. Writes <id>_<light>_<region>.png,
## <id>_<light>_source.png and scene.json.
## blender_scripts/material_sheet_render.py path-traces the same panels.

const SKY := "shader_type sky;\nuniform float energy;\nvoid sky() {\n\tCOLOR = vec3(energy);\n}\n"

const SOURCE := "source"
const SKY_FRAMES := 8  # for a new sky to reach the reflections


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	var request: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0])) if args.size() == 1 else null
	if not request is Dictionary:
		push_error("usage: material_sheet.gd -- <request.json>")
		quit(1)
		return
	var out := String(request["out"])
	var stage := stage_of(Vector2i.ONE * int(request["panel"]))
	var view: SubViewport = stage["view"]
	root.add_child(view)
	var materials := {}
	for id: String in request["materials"]:
		var maps: Dictionary = request["materials"][id]
		materials[id] = {"": surface(maps), SOURCE: surface(maps["files"])}
		if null in materials[id].values():
			quit(1)
			return
	var drawn := 0
	for light: String in request["lights"]:
		_light(stage, request["lights"][light])
		await _draw(SKY_FRAMES)
		for id: String in materials:
			var regions: Dictionary = request["materials"][id]["regions"]
			for region: String in regions.keys() + [SOURCE]:
				var material: StandardMaterial3D = materials[id][SOURCE if region == SOURCE else ""]
				(stage["quad"] as MeshInstance3D).material_override = material
				var at: Array = regions[request["source_region"] if region == SOURCE else region]
				material.uv1_offset = Vector3(at[0], at[1], 0.0)
				material.uv1_scale = Vector3(at[2], at[2], 1.0)
				await _draw(3)
				if not save(view, out.path_join("%s_%s_%s.png" % [id, light, region])):
					quit(1)
					return
				drawn += 1
	var file := FileAccess.open(out.path_join("scene.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify({
		"engine": Engine.get_version_info()["string"], "gpu": RenderingServer.get_video_adapter_name(),
		"api_version": RenderingServer.get_video_adapter_api_version(), "panels": drawn,
	}, "\t"))
	file.close()
	print("BUILD MATERIAL_SHEET %d panels" % drawn)
	quit(0)


## Writes the viewport's picture. False, with an error, if the file could not be written.
static func save(view: SubViewport, path: String) -> bool:
	var error := view.get_texture().get_image().save_png(path)
	if error != OK:
		push_error("cannot write %s: %s" % [path, error_string(error)])
	return error == OK


## A viewport with one square that fills its height (`quad`), a sun without shadows (`sun`) and an even sky (`sky`).
static func stage_of(size: Vector2i) -> Dictionary:
	var view := SubViewport.new()
	view.size = size
	view.own_world_3d = true
	view.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var quad := MeshInstance3D.new()
	quad.mesh = QuadMesh.new()
	(quad.mesh as QuadMesh).size = Vector2(float(size.x) / size.y, 1.0)
	view.add_child(quad)
	var camera := Camera3D.new()
	camera.projection = Camera3D.PROJECTION_ORTHOGONAL
	camera.size = 1.0
	# Godot takes the direction to the viewer from the camera's position, without perspective too: from close by, the
	# highlight would slide over the panel.
	camera.position = Vector3(0.0, 0.0, 200.0)
	camera.near = 199.0
	camera.far = 201.0
	view.add_child(camera)
	var sun := DirectionalLight3D.new()
	view.add_child(sun)
	var sky := ShaderMaterial.new()
	sky.shader = Shader.new()
	sky.shader.code = SKY
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_SKY
	world.environment.sky = Sky.new()
	world.environment.sky.sky_material = sky
	# The other modes spread a changed sky's reflections over many frames, and a panel would keep the last light's.
	world.environment.sky.radiance_size = Sky.RADIANCE_SIZE_256
	world.environment.sky.process_mode = Sky.PROCESS_MODE_REALTIME
	world.environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	view.add_child(world)
	return {"view": view, "quad": quad, "sun": sun, "sky": sky}


## The maps as a StandardMaterial3D, wired as Poly Haven means them (arm: occlusion, roughness, metal), or null.
static func surface(maps: Dictionary) -> StandardMaterial3D:
	var textures := {}
	for map: String in ["albedo", "normal", "arm"]:
		textures[map] = _texture(maps[map])
		if textures[map] == null:
			push_error("no texture at %s" % maps[map])
			return null
	var material := StandardMaterial3D.new()
	material.albedo_texture = textures["albedo"]
	material.normal_enabled = true
	material.normal_texture = textures["normal"]
	material.ao_enabled = true
	material.ao_texture = textures["arm"]
	material.roughness_texture = textures["arm"]
	material.roughness_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_GREEN
	material.metallic = 1.0
	material.metallic_texture = textures["arm"]
	material.metallic_texture_channel = BaseMaterial3D.TEXTURE_CHANNEL_BLUE
	return material


## An imported texture, or for a path outside the project the image file itself, uncompressed.
static func _texture(path: String) -> Texture2D:
	if path.begins_with("res://"):
		return load(path) as Texture2D
	var image := Image.load_from_file(path)
	if image == null or image.generate_mipmaps() != OK:
		return null
	return ImageTexture.create_from_image(image)


func _light(stage: Dictionary, light: Dictionary) -> void:
	var sun: DirectionalLight3D = stage["sun"]
	var towards := Vector3(light["direction"][0], light["direction"][1], light["direction"][2])
	sun.visible = float(light["sun"]) > 0.0
	sun.light_energy = float(light["sun"])
	sun.look_at_from_position(towards, Vector3.ZERO)
	(stage["sky"] as ShaderMaterial).set_shader_parameter(&"energy", float(light["sky"]))


func _draw(frames: int) -> void:
	for i in frames:
		await RenderingServer.frame_post_draw
