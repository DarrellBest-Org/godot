extends Node3D
# Culling must not change the picture: the same views of a VirtualMultiMeshInstance3D with culling off, by the frustum
# only, and on. A wall hides part of the rocks, every frame is a fresh view, and a second viewport looks from behind.
# Compare with `compare.py cull DIR`. User arguments: out=DIR mesh=FILE.glb side=N steps=N scale=F msaa skew xray

# A boulder of about half a million triangles, so that the check needs no assets.
func _make_rock() -> ArrayMesh:
	const RINGS := 500
	var noise := FastNoiseLite.new()
	noise.seed = 3
	noise.frequency = 0.6
	noise.fractal_octaves = 6
	var points := PackedVector3Array()
	var uvs := PackedVector2Array()
	var indices := PackedInt32Array()
	for j in RINGS + 1:
		for i in RINGS + 1:
			var n := Vector3.UP.rotated(Vector3.RIGHT, PI * j / RINGS).rotated(Vector3.UP, TAU * (i % RINGS) / RINGS)
			points.append(n * (2.0 + 0.9 * noise.get_noise_3dv(n * 2.0)))
			uvs.append(Vector2(i, j) / RINGS)
			if i < RINGS and j < RINGS:
				var a := j * (RINGS + 1) + i
				indices.append_array([a, a + 1, a + RINGS + 1, a + 1, a + RINGS + 2, a + RINGS + 1])
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = points
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices
	var tool := SurfaceTool.new()
	tool.create_from_arrays(arrays)
	tool.generate_normals()
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.55, 0.48, 0.38)
	tool.set_material(material)
	return tool.commit()

# The first surface of a model's first mesh, without automatic LODs.
func _load_mesh(path: String) -> ArrayMesh:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	if doc.append_from_file(path, state) != OK:
		return null
	var root := doc.generate_scene(state)
	var mesh: Mesh = root.find_children("*", "MeshInstance3D", true, false)[0].mesh
	var plain := ArrayMesh.new()
	plain.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, mesh.surface_get_arrays(0))
	plain.surface_set_material(0, mesh.surface_get_material(0))
	root.free()
	return plain

func _setup_world() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	var sky := Sky.new()
	sky.sky_material = ProceduralSkyMaterial.new()
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-35, -140, 0)
	sun.shadow_enabled = true
	add_child(sun)

func _arg(key: String, fallback: String) -> String:
	for a in OS.get_cmdline_user_args():
		if a.begins_with(key + "="):
			return a.substr(key.length() + 1)
	return fallback

func _box(size: Vector3, at: Vector3, color: Color) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	node.mesh = box
	node.position = at
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	node.material_override = m
	add_child(node)
	return node

func _ready() -> void:
	var flags := OS.get_cmdline_user_args()
	var out := _arg("out", "/tmp/cull")
	DirAccess.make_dir_recursive_absolute(out)
	var side := int(_arg("side", "5"))
	if "msaa" in flags:
		get_viewport().msaa_3d = Viewport.MSAA_4X
	get_viewport().scaling_3d_scale = float(_arg("scale", "1"))
	var path := _arg("mesh", "")
	var mesh := _load_mesh(path) if path else _make_rock()
	var vm := VirtualMesh.new()
	if mesh == null or vm.create_from_mesh(mesh) != OK:
		printerr("CULL FAIL: no mesh")
		get_tree().quit(1)
		return
	_setup_world()
	var aabb := mesh.get_aabb()
	var node := VirtualMultiMeshInstance3D.new()
	node.virtual_mesh = vm
	node.stats_enabled = true
	var spacing := maxf(aabb.size.x, aabb.size.z) * 0.6
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var xforms: Array[Transform3D] = []
	for z in side:
		for x in side:
			var s := rng.randf_range(0.6, 1.3)
			xforms.append(Transform3D(Basis(Vector3.UP, rng.randf() * TAU).scaled(Vector3(s, s, s)), Vector3(x * spacing, -aabb.position.y * s, z * spacing) - aabb.get_center() * Vector3(1, 0, 1)))
	node.instance_transforms = xforms
	if "skew" in flags: # Turned copies in an unevenly scaled node.
		node.scale = Vector3(1.0, 0.5, 1.6)
	if "xray" in flags: # Shows through walls: must not be culled by them.
		var m := StandardMaterial3D.new()
		m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		m.albedo_color = Color(0.1, 0.9, 1.0)
		m.no_depth_test = true
		vm.material = m
	add_child(node)
	var center := Vector3(spacing * (side - 1) * 0.5, 0, spacing * (side - 1) * 0.5)
	var high := aabb.size.y * 1.3
	_box(Vector3(spacing * (side + 4), 0.2, spacing * (side + 4)), center + Vector3(0, -0.1, 0), Color(0.32, 0.29, 0.24))
	# A wall along the front with a gap.
	_box(Vector3(spacing * side * 0.55, high * 1.4, 1.0), Vector3(-spacing * 0.4 + spacing * side * 0.2, high * 0.7, -spacing), Color(0.6, 0.2, 0.15))
	var cam := Camera3D.new()
	cam.fov = 60.0
	cam.far = 4000.0
	add_child(cam)
	var sub := SubViewport.new()
	sub.size = Vector2i(640, 360)
	sub.world_3d = get_viewport().find_world_3d()
	sub.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(sub)
	var cam2 := Camera3D.new()
	cam2.far = 4000.0
	sub.add_child(cam2)
	cam2.look_at_from_position(center + Vector3(spacing * side, high * 3.0, spacing * side), center, Vector3.UP)

	var steps := int(_arg("steps", "16"))
	var modes := {"off": [false, false], "frustum": [true, false], "on": [true, true]}
	var result := {}
	for mode in _arg("modes", "off,frustum,on").split(","):
		node.frustum_culling = modes[mode][0]
		node.occlusion_culling = modes[mode][1]
		result[mode] = []
		cam.look_at_from_position(center, center + Vector3(0, 0, 1), Vector3.UP)
		for k in int(_arg("warm", "8")):
			await RenderingServer.frame_post_draw
		for i in steps:
			# Big jumps: along the wall and past its end, turning, one frame per view.
			var t := i / float(steps - 1)
			var at := Vector3(lerpf(-spacing, spacing * side, t), high * (0.4 + 0.5 * absf(sin(t * 9.0))), -spacing * (1.6 + 0.8 * sin(t * 5.0)))
			cam.look_at_from_position(at, center + Vector3(sin(t * 12.0) * spacing * side * 0.6, 0, 0), Vector3.UP)
			await RenderingServer.frame_post_draw
			get_viewport().get_texture().get_image().save_png("%s/%s_%02d.png" % [out, mode, i])
			if i % 5 == 0:
				sub.get_texture().get_image().save_png("%s/%s_second_%02d.png" % [out, mode, i])
			result[mode].append([node.get_drawn_triangle_count(), node.get_cut_triangle_count(), node.get_drawn_error_pixels()])
		print("CULL ", mode, " ", result[mode])
	var f := FileAccess.open(out + "/cull.json", FileAccess.WRITE)
	f.store_string(JSON.stringify(result))
	f.close()
	get_tree().quit()
