extends Node3D
# SCENE hall|street|unit, LIGHTS n, MODES comma list of stock,off,ml,ref ; OUT dir, FRAMES, MOVE frames to record, VIEW
var rng := RandomNumberGenerator.new()
var cam := Camera3D.new()
var lights: Array[Light3D] = []
var walkers: Array[Node3D] = []

func env(k: String, d: String) -> String:
	return OS.get_environment(k) if OS.has_environment(k) else d

func noise_mat(c: Color, rough: float, metal := 0.0, scale := 0.5, bump := 0.6) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = c
	m.roughness = rough
	m.metallic = metal
	m.uv1_triplanar = true
	m.uv1_world_triplanar = true
	m.uv1_scale = Vector3.ONE * scale
	var n := FastNoiseLite.new()
	n.frequency = 0.03
	n.fractal_octaves = 5
	n.seed = int(c.r * 1000.0)
	var img := n.get_seamless_image(256, 256)
	img.convert(Image.FORMAT_RGBA8)
	var b: Image = img.duplicate()
	b.bump_map_to_normal_map(bump * 4.0)
	b.generate_mipmaps()
	m.normal_enabled = true
	m.normal_texture = ImageTexture.create_from_image(b)
	for y in 256:
		for x in 256:
			var v := 0.7 + 0.3 * img.get_pixel(x, y).r
			img.set_pixel(x, y, Color(v, v, v))
	img.generate_mipmaps()
	m.albedo_texture = ImageTexture.create_from_image(img)
	return m

func add(mesh: Mesh, mat: Material, pos: Vector3, rot := Vector3.ZERO) -> MeshInstance3D:
	var i := MeshInstance3D.new()
	i.mesh = mesh
	i.material_override = mat
	i.position = pos
	i.rotation = rot
	add_child(i)
	return i

func box(size: Vector3, mat: Material, pos: Vector3, rot := Vector3.ZERO) -> MeshInstance3D:
	var m := BoxMesh.new()
	m.size = size
	return add(m, mat, pos, rot)

func cyl(r: float, h: float, mat: Material, pos: Vector3, rot := Vector3.ZERO) -> MeshInstance3D:
	var m := CylinderMesh.new()
	m.top_radius = r
	m.bottom_radius = r
	m.height = h
	m.radial_segments = 20
	return add(m, mat, pos, rot)

func glow(c: Color, e: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = Color.BLACK
	m.emission_enabled = true
	m.emission = c
	m.emission_energy_multiplier = e
	return m

func light(l: Light3D, c: Color, e: float, pos: Vector3, rot := Vector3.ZERO) -> void:
	l.light_color = c
	l.light_energy = e
	l.shadow_enabled = true
	l.position = pos
	l.rotation = rot
	add_child(l)
	lights.append(l)

func hall() -> void:
	var wall := noise_mat(Color(0.75, 0.66, 0.38), 0.75)
	var floor_m := noise_mat(Color(0.5, 0.42, 0.26), 0.55, 0.0, 0.8)
	var ceil := noise_mat(Color(0.8, 0.78, 0.7), 0.9)
	var wood := noise_mat(Color(0.35, 0.2, 0.1), 0.4)
	var steel := noise_mat(Color(0.6, 0.62, 0.65), 0.3, 1.0)
	box(Vector3(40, 0.2, 60), floor_m, Vector3(0, -0.1, -28))
	box(Vector3(40, 0.2, 60), ceil, Vector3(0, 2.9, -28))
	for x in [-20.0, 20.0]:
		box(Vector3(0.2, 3, 60), wall, Vector3(x, 1.4, -28))
	box(Vector3(40, 3, 0.2), wall, Vector3(0, 1.4, -58))
	box(Vector3(40, 3, 0.2), wall, Vector3(0, 1.4, 2))
	var tube := glow(Color(1.0, 0.95, 0.82), 6.0)
	for ix in range(-6, 7):
		for iz in 19:
			var p := Vector3(ix * 3.0, 2.76, 0.5 - iz * 3.0)
			var a := AreaLight3D.new()
			a.area_size = Vector2(0.16, 1.2)
			a.area_range = 7.0
			light(a, Color(1.0, 0.93, 0.76), 2.0, p, Vector3(-PI / 2, 0, 0))
			box(Vector3(0.16, 0.03, 1.2), tube, p + Vector3(0, 0.03, 0))
			if rng.randf() < 0.22 and absf(p.x) > 1.0:
				box(Vector3(0.2, 2.8, 3.0) if rng.randf() < 0.5 else Vector3(3.0, 2.8, 0.2), wall, Vector3(p.x + 1.5, 1.4, p.z - 1.5))
			elif rng.randf() < 0.22:
				box(Vector3(0.4, 2.8, 0.4), wall, Vector3(p.x + 1.5, 1.4, p.z - 1.5))
	for i in 60:
		var p := Vector3(rng.randf_range(-9, 9), 0, rng.randf_range(-30, -3))
		var r := Vector3(0, rng.randf() * TAU, 0)
		match i % 3:
			0: # Table.
				box(Vector3(1.4, 0.05, 0.7), wood, p + Vector3(0, 0.75, 0), r)
				for s in [Vector3(0.6, 0.37, 0.28), Vector3(-0.6, 0.37, 0.28), Vector3(0.6, 0.37, -0.28), Vector3(-0.6, 0.37, -0.28)]:
					cyl(0.025, 0.74, steel, p + Basis.from_euler(r) * s)
			1:
				box(Vector3(0.5, 0.5, 0.5), wood, p + Vector3(0, 0.25, 0), r)
			2:
				cyl(0.2, 0.8, steel, p + Vector3(0, 0.4, 0))
	cam.position = Vector3(0.6, 1.6, 0.8)
	cam.rotation = Vector3(-0.12, 0.12, 0)

func street(count: int) -> void:
	var road := noise_mat(Color(0.12, 0.12, 0.13), 0.35, 0.0, 0.4)
	var side := noise_mat(Color(0.35, 0.34, 0.33), 0.8)
	var bricks := [noise_mat(Color(0.36, 0.2, 0.15), 0.85), noise_mat(Color(0.42, 0.38, 0.32), 0.8), noise_mat(Color(0.22, 0.25, 0.28), 0.7)]
	var steel := noise_mat(Color(0.25, 0.26, 0.28), 0.4, 1.0)
	var paint := [noise_mat(Color(0.5, 0.05, 0.05), 0.25), noise_mat(Color(0.1, 0.2, 0.4), 0.25), noise_mat(Color(0.6, 0.6, 0.6), 0.25)]
	var rubber := noise_mat(Color(0.03, 0.031, 0.03), 0.9)
	box(Vector3(9, 0.2, 130), road, Vector3(0, -0.1, -58))
	for s in [-1.0, 1.0]:
		box(Vector3(3.5, 0.35, 130), side, Vector3(s * 6.25, 0.0, -58))
		var z := 4.0
		while z > -118.0:
			var w := rng.randf_range(7, 12)
			var h := rng.randf_range(8, 16)
			var b: Material = bricks[rng.randi() % 3]
			box(Vector3(6, h, w), b, Vector3(s * 11.4, h / 2, z - w / 2))
			for fl in int(h / 3.2):
				box(Vector3(0.5, 0.15, w), side, Vector3(s * 8.3, 3.1 + fl * 3.2, z - w / 2))
				for k in int(w / 2.2):
					box(Vector3(0.25, 1.4, 0.18), side, Vector3(s * 8.35, 4.6 + fl * 3.2, z - 0.8 - k * 2.2))
			z -= w + 0.05
	for i in 14:
		var s := 1.0 if i % 2 else -1.0
		var p := Vector3(s * 3.4, 0, -4.0 - i * 6.5)
		var m: Material = paint[i % 3]
		box(Vector3(1.8, 0.6, 4.2), m, p + Vector3(0, 0.65, 0))
		box(Vector3(1.5, 0.55, 2.1), m, p + Vector3(0, 1.2, 0.2))
		for q in [Vector3(0.85, 0.33, 1.3), Vector3(-0.85, 0.33, 1.3), Vector3(0.85, 0.33, -1.3), Vector3(-0.85, 0.33, -1.3)]:
			cyl(0.33, 0.22, rubber, p + q, Vector3(0, 0, PI / 2))
	# Awnings, bins and railings.
	for i in 70:
		var s := 1.0 if i % 2 else -1.0
		var z := -i * 1.6
		if i % 5 == 0:
			box(Vector3(1.4, 0.06, 2.6), paint[i % 3], Vector3(s * 7.7, 2.6, z), Vector3(0, 0, s * -0.25))
		if i % 4 == 0:
			cyl(0.28, 0.9, steel, Vector3(s * 7.6, 0.62, z + 0.8))
		cyl(0.025, 1.0, steel, Vector3(s * 4.7, 0.67, z))
		if i % 2 == 0:
			box(Vector3(0.04, 0.04, 3.2), steel, Vector3(s * 4.7, 1.15, z - 0.8))
	var pal := [Color(1.0, 0.25, 0.15), Color(0.2, 0.75, 1.0), Color(1.0, 0.3, 0.8), Color(0.35, 1.0, 0.5), Color(1.0, 0.75, 0.3), Color(0.5, 0.4, 1.0)]
	var n := 0
	for i in 32: # Street lamps.
		var s := 1.0 if i % 2 else -1.0
		var z := -2.0 - (i / 2) * 7.5 - (3.7 if i % 2 else 0.0)
		cyl(0.06, 5.0, steel, Vector3(s * 5.0, 2.6, z))
		box(Vector3(1.0, 0.06, 0.1), steel, Vector3(s * 4.6, 5.1, z))
		var l := SpotLight3D.new()
		l.spot_range = 11.0
		l.spot_angle = 62.0
		l.light_size = 0.15
		light(l, Color(1.0, 0.72, 0.42), 9.0, Vector3(s * 4.15, 5.0, z), Vector3(-PI / 2, 0, 0))
		box(Vector3(0.3, 0.05, 0.3), glow(Color(1.0, 0.72, 0.42), 12), Vector3(s * 4.15, 5.05, z))
		n += 1
	var bulb := SphereMesh.new()
	bulb.radius = 0.05
	bulb.height = 0.1
	bulb.radial_segments = 12
	bulb.rings = 6
	while n < count:
		var s := 1.0 if n % 2 else -1.0
		var z := -rng.randf() * 114.0 + 2.0
		var c: Color = pal[rng.randi() % 6]
		if n % 3 == 0: # Signs.
			var a := AreaLight3D.new()
			a.area_size = Vector2(1.6, 0.5)
			a.area_range = 7.0
			var y := rng.randf_range(2.9, 6.5)
			light(a, c, 3.0, Vector3(s * 7.95, y, z), Vector3(0, s * PI / 2, 0))
			box(Vector3(0.06, 0.5, 1.6), glow(c, 4.0), Vector3(s * 8.0, y, z))
		else: # Bulbs.
			var o := OmniLight3D.new()
			o.omni_range = 5.0
			o.light_size = 0.05
			var p := Vector3(s * rng.randf_range(4.9, 7.6), rng.randf_range(0.5, 3.2), z)
			light(o, c, 1.1, p)
			add(bulb, glow(c, 8.0), p)
		n += 1
	var cloth := [noise_mat(Color(0.5, 0.45, 0.4), 0.8), noise_mat(Color(0.2, 0.3, 0.35), 0.8)]
	for i in 6: # People, roughly.
		var w := Node3D.new()
		w.position = Vector3([-6.2, 5.8, -1.6, 1.4, -5.6, 6.6][i], 0.17 if absf([-6.2, 5.8, -1.6, 1.4, -5.6, 6.6][i]) > 4.5 else 0.0, [-5.0, -7.0, -7.5, -5.0, -12.0, -13.0][i])
		add_child(w)
		walkers.append(w)
		var parts := [[Vector3(0, 1.62, 0), 0.12, 0.26], [Vector3(0, 1.15, 0), 0.19, 0.75], [Vector3(-0.1, 0.42, 0), 0.075, 0.85], [Vector3(0.1, 0.42, 0), 0.075, 0.85]]
		for p in parts:
			var c := CapsuleMesh.new()
			c.radius = p[1]
			c.height = p[2]
			var m := add(c, cloth[i % 2], p[0])
			m.reparent(w, false)
	cam.position = Vector3(-0.8, 2.0, 3.0)
	cam.rotation = Vector3(-0.07, -0.05, 0)

func unit() -> void:
	# Every kind of light and material that takes a path of its own.
	var grey := noise_mat(Color(0.6, 0.6, 0.6), 0.5)
	box(Vector3(24, 0.2, 16), grey, Vector3(0, -0.1, -4))
	box(Vector3(24, 6, 0.2), grey, Vector3(0, 3, -9))
	var mats: Array[StandardMaterial3D] = []
	for i in 9:
		var m := StandardMaterial3D.new()
		m.albedo_color = Color(0.8, 0.5, 0.3)
		m.roughness = 0.35
		mats.append(m)
	mats[1].metallic = 1.0
	mats[2].clearcoat_enabled = true
	mats[3].rim_enabled = true
	mats[4].backlight_enabled = true
	mats[4].backlight = Color(0.5, 0.5, 0.5)
	mats[5].anisotropy_enabled = true
	mats[5].anisotropy = 0.8
	mats[6].diffuse_mode = BaseMaterial3D.DIFFUSE_TOON
	mats[6].specular_mode = BaseMaterial3D.SPECULAR_TOON
	mats[7].transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mats[7].albedo_color.a = 0.6
	mats[8].specular_mode = BaseMaterial3D.SPECULAR_DISABLED
	for i in 9:
		var s := SphereMesh.new()
		s.radius = 0.55
		s.height = 1.1
		add(s, mats[i], Vector3(-6.0 + i * 1.5, 0.55, -3.0 - (i % 2) * 1.5))
	for i in 6:
		cyl(0.1, 2.5, grey, Vector3(-6.0 + i * 2.4, 1.25, -1.2))
	var img := Image.create(64, 64, false, Image.FORMAT_RGBA8)
	for y in 64:
		for x in 64:
			img.set_pixel(x, y, Color(1, 0.2, 0.1) if (x / 8 + y / 8) % 2 else Color(0.1, 0.4, 1))
	var tex := ImageTexture.create_from_image(img)
	var o := OmniLight3D.new()
	o.omni_range = 9
	o.light_size = 0.1
	light(o, Color(1, 0.8, 0.6), 2, Vector3(-5, 3, 0.5))
	var o2 := OmniLight3D.new()
	o2.omni_range = 9
	o2.light_projector = tex
	light(o2, Color.WHITE, 3, Vector3(5.5, 3, -5))
	var sp := SpotLight3D.new()
	sp.spot_range = 14
	sp.spot_angle = 30
	sp.light_projector = tex
	light(sp, Color.WHITE, 12, Vector3(0, 5, 3), Vector3(-0.8, 0, 0))
	var ar := AreaLight3D.new()
	ar.area_size = Vector2(2, 1)
	ar.area_range = 10
	light(ar, Color(0.5, 0.8, 1), 4, Vector3(3, 4, 1), Vector3(-0.9, 0.3, 0))
	var ns := OmniLight3D.new() # No shadow.
	ns.omni_range = 5
	light(ns, Color(0.4, 1, 0.4), 1.0, Vector3(-2, 1.5, -7))
	ns.shadow_enabled = false
	var hs := OmniLight3D.new() # Half a shadow.
	hs.omni_range = 6
	light(hs, Color(1, 0.4, 1), 1.0, Vector3(1.5, 1.6, 0.5))
	hs.shadow_opacity = 0.5
	var ma := SpotLight3D.new() # Leaves out a layer: stays with the scene shader.
	ma.spot_range = 10
	light(ma, Color(1, 1, 0.5), 5, Vector3(-7, 4, 1), Vector3(-0.9, -0.5, 0))
	ma.light_cull_mask = 0xFFFFD
	cam.position = Vector3(0, 2.6, 5.5)
	cam.rotation = Vector3(-0.2, 0, 0)

func bulbs() -> void:
	# Lights inside of closed meshes, as lamps have them. Back faces, the default, front faces and both sides culled or not.
	var grey := StandardMaterial3D.new()
	grey.albedo_color = Color(0.7, 0.7, 0.7)
	box(Vector3(24, 0.2, 10), grey, Vector3(0, -0.1, -2))
	for i in 5:
		var s := SphereMesh.new()
		s.radius = 0.25
		s.height = 0.5
		var m := StandardMaterial3D.new()
		m.cull_mode = [BaseMaterial3D.CULL_BACK, BaseMaterial3D.CULL_BACK, BaseMaterial3D.CULL_FRONT, BaseMaterial3D.CULL_DISABLED, BaseMaterial3D.CULL_BACK][i]
		var p := Vector3(-6.0 + i * 3.0, 1.2, -2.0)
		var mi := add(s, m, p)
		if i == 1:
			mi.scale = Vector3(-1, 1, 1)
		if i == 4:
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_DOUBLE_SIDED
		var o := OmniLight3D.new()
		o.omni_range = 1.9
		light(o, Color(1, 0.8, 0.6), 3, p)
		box(Vector3(0.2, 0.5, 0.2), grey, p + Vector3(0.5, -0.95, 0.5))
	cam.position = Vector3(0, 3.5, 4.5)
	cam.rotation = Vector3(-0.55, 0, 0)

func models() -> void:
	# Diffuse models side by side, and a light with reversed shadow faces over a one-sided plane.
	var sh := Shader.new()
	sh.code = "shader_type spatial; uniform float r = 0.9; void fragment() { ALBEDO = vec3(0.7); ROUGHNESS = r; }"
	for i in 6:
		var m: Material
		if i < 4:
			var b := StandardMaterial3D.new()
			b.albedo_color = Color(0.7, 0.7, 0.7)
			b.roughness = 0.1 if i % 2 else 0.9
			b.diffuse_mode = BaseMaterial3D.DIFFUSE_BURLEY if i < 2 else BaseMaterial3D.DIFFUSE_LAMBERT
			m = b
		else:
			var c := ShaderMaterial.new()
			c.shader = sh
			c.set_shader_parameter("r", 0.1 if i % 2 else 0.9)
			m = c
		var x := -5.0 + i * 2.0
		box(Vector3(1.9, 0.2, 10), m, Vector3(x, -0.1, -2))
		box(Vector3(0.3, 0.6, 0.3), m, Vector3(x + 0.4, 0.3, -1))
		var o := OmniLight3D.new()
		o.omni_range = 5
		light(o, Color(1, 0.9, 0.8), 1.0, Vector3(x, 1.5, -2))
		o.light_size = 0.02
	var p := PlaneMesh.new()
	p.size = Vector2(1, 1)
	add(p, StandardMaterial3D.new(), Vector3(-3, 0.8, 1.2))
	var r := OmniLight3D.new()
	r.omni_range = 4
	r.shadow_reverse_cull_face = true
	light(r, Color(0.3, 0.6, 1), 3.0, Vector3(-3, 2.0, 1.2))
	cam.position = Vector3(0, 4.5, 5)
	cam.rotation = Vector3(-0.75, 0, 0)

func set_mode(mode: String) -> void:
	var on := mode.begins_with("ml") or mode.begins_with("ref")
	ProjectSettings.set_setting("rendering/ray_tracing/many_lights/enabled", on)
	ProjectSettings.set_setting("rendering/ray_tracing/many_lights/samples_per_pixel", int(env("REF", "64")) if mode.begins_with("ref") else int(env("SAMPLES", "2")))
	ProjectSettings.set_setting("rendering/ray_tracing/many_lights/denoise", mode.begins_with("ml") and not mode.ends_with("raw"))
	for l in lights:
		if not l.has_meta("shadow"):
			l.set_meta("shadow", l.shadow_enabled)
		l.shadow_enabled = l.get_meta("shadow") and not mode.ends_with("noshadow")

func frame() -> void:
	await RenderingServer.frame_post_draw

func save(name_: String) -> void:
	var img := get_viewport().get_texture().get_image()
	img.save_png(env("OUT", "/tmp/ml") + "/" + name_ + ".png")

func _ready() -> void:
	rng.seed = 7
	cam.fov = 70
	add_child(cam)
	var which := env("SCENE", "hall")
	match which:
		"hall": hall()
		"street": street(int(env("LIGHTS", "500")))
		"unit": unit()
		"bulbs": bulbs()
		"models": models()
	var we := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.004, 0.006, 0.012)
	e.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	e.ambient_light_color = Color(0.5, 0.55, 0.7) if which != "hall" else Color(0.9, 0.78, 0.5)
	e.ambient_light_energy = float(env("AMBIENT", "0.25" if which == "hall" else "0.04"))
	e.tonemap_mode = Environment.TONE_MAPPER_AGX
	e.tonemap_exposure = float(env("EXPOSURE", "1.0"))
	e.ssr_enabled = env("SUN", "") != ""
	if env("SUN", "") != "":
		var sun := DirectionalLight3D.new()
		sun.shadow_enabled = true
		sun.rotation = Vector3(-0.8, 0.6, 0)
		add_child(sun)
	if env("MSAA", "") != "":
		get_viewport().msaa_3d = Viewport.MSAA_2X
	we.environment = e
	add_child(we)
	var vp := get_viewport()
	vp.positional_shadow_atlas_size = int(env("ATLAS", "8192"))
	DirAccess.make_dir_recursive_absolute(env("OUT", "/tmp/ml"))
	print("lights ", lights.size())
	var speed := float(env("SPEED", "1.0"))
	if env("SUBDIV", "") != "":
		for q in 4: # 5: 256 shadows per quadrant.
			vp.set_positional_shadow_atlas_quadrant_subdiv(q, int(env("SUBDIV", "5")) as Viewport.PositionalShadowAtlasQuadrantSubdiv)
	var start := cam.transform
	var vprid := vp.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(vprid, true)
	for mode in env("MODES", "ml").split(","):
		set_mode(mode)
		cam.transform = start
		var n := int(env("FRAMES", "24"))
		if mode.begins_with("ref"):
			n = int(env("REF_FRAMES", "3"))
		var ms := 0.0
		for i in n:
			var t := Time.get_ticks_msec()
			await frame()
			ms = Time.get_ticks_msec() - t
		print("%s %s last frame %d ms, draw calls %d, primitives %d, video mem %.1f MB" % [which, mode, ms, RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME), RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME), RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED) / 1048576.0])
		save(which + "_" + mode)
		for i in int(env("MOVE", "0")):
			cam.position = start.origin + start.basis * Vector3(0, 0, -0.05 * i * speed)
			cam.rotation.y = start.basis.get_euler().y + 0.12 * sin(i * 0.05) * speed
			for k in walkers.size():
				if not walkers[k].has_meta("z"):
					walkers[k].set_meta("z", walkers[k].position.z)
				walkers[k].position.z = walkers[k].get_meta("z") + i * (0.05 if k % 2 else -0.05) * float(env("WALK", "0"))
			if env("FLICKER", "0") == "1":
				for k in lights.size():
					lights[k].visible = not (k % 5 == 0 and (i / 6 + k) % 3 == 0)
			await frame()
			save("%s_%s_%03d" % [which, mode, i])
	if env("STRESS", "") != "":
		await stress(e)
	get_tree().quit()

func shot(name_: String, n := 6) -> void:
	for i in n:
		await frame()
	save("stress_" + name_)
	print("stress ", name_)

func stress(e: Environment) -> void:
	var vp := get_viewport()
	if env("STRESS", "") in ["2", "3"]:
		cam.projection = Camera3D.PROJECTION_ORTHOGONAL
		cam.size = 9
		set_mode("off")
		await shot("ortho_off", 16)
		set_mode("ref")
		await shot("ortho_ref", 3)
		if env("STRESS", "") == "3":
			return
		cam.projection = Camera3D.PROJECTION_PERSPECTIVE
		e.volumetric_fog_enabled = true
		await shot("fog_ref", 40)
		set_mode("off")
		await shot("fog_off", 40)
		set_mode("ref")
		await shot("fog_ref2", 40)
		return
	set_mode("ref")
	await shot("ref", 3)
	set_mode("ml")
	await shot("before", 24)
	e.volumetric_fog_enabled = true
	await shot("fog", 8)
	set_mode("off")
	await shot("fog_off", 8)
	set_mode("ml")
	e.volumetric_fog_enabled = false
	vp.use_taa = true
	await shot("taa", 24)
	vp.use_taa = false
	vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR2
	vp.scaling_3d_scale = 0.6
	await shot("fsr2", 24)
	vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
	vp.scaling_3d_scale = 1.0
	get_window().size = Vector2i(500, 301)
	await shot("resized", 24)
	var sv := SubViewport.new()
	sv.size = Vector2i(320, 180)
	sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	add_child(sv)
	var c2 := Camera3D.new()
	sv.add_child(c2)
	c2.global_transform = cam.global_transform
	c2.fov = cam.fov
	await shot("two_views", 24)
	sv.get_texture().get_image().save_png(env("OUT", "/tmp/ml") + "/stress_second.png")
	sv.queue_free()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.size = 9
	await shot("ortho", 24)
	set_mode("ref")
	await shot("ortho_ref", 3)
	set_mode("off")
	await shot("ortho_off", 3)
	set_mode("ml")
	cam.projection = Camera3D.PROJECTION_PERSPECTIVE
	for l in lights:
		l.visible = false
	await shot("dark")
	for l in lights:
		l.visible = true
	get_window().size = Vector2i(640, 360)
	await shot("after", 24)
