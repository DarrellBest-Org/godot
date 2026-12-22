extends RefCounted
## Materials, particle dust/crumbs, immediate impact crack decals, wall-foot rubble, and shader/pipeline prewarming
## for AaaFractureBody.
##
## Uses the rubble kit's concrete and weathering shader (`addons/aaa_rubble/rubble_common.gdshaderinc` and
## `rubble_kit.gdshader`) plus `rubble_field.gd` so fresh concrete breaks and the small rubble piled at a wall's foot
## read as one material. Particle systems are never created when running headless.

const RubbleField := preload("res://addons/aaa_rubble/rubble_field.gd")
const VoronoiFracture := preload("res://addons/aaa_destruction/voronoi_fracture.gd")
const CONCRETE_SHADER := "res://addons/aaa_destruction/fracture_concrete.gdshader"

const DUST_COLOR := Color(0.76, 0.74, 0.70)
const FRESH_SOILING := 0.20
const FRESH_DUST := 0.42
const FRESH_GRIME := 0.20

static var _dust_texture: ImageTexture
static var _crack_texture: ImageTexture
static var _crumb_mesh: Mesh
static var _dust_quad: QuadMesh
static var _burst_scale_tex: CurveTexture
static var _puff_scale_tex: CurveTexture
static var _crumb_scale_tex: CurveTexture
static var _burst_ramp_tex: GradientTexture1D
static var _puff_ramp_tex: GradientTexture1D
static var _mat_cache: Dictionary[String, ShaderMaterial] = {}


## Shared broken-concrete material for cut faces (rubble_common.gdshaderinc concrete + exposed aggregate + chipped rim).
static func inner_concrete_material(concrete_color: Color = Color(0.6, 0.59, 0.56), wetness: float = 0.0,
		floor_y: float = 0.0) -> ShaderMaterial:
	var key := "in_%s_%.2f_%.2f" % [concrete_color.to_html(false), wetness, floor_y]
	if _mat_cache.has(key):
		return _mat_cache[key]
	var mat := ShaderMaterial.new()
	mat.shader = load(CONCRETE_SHADER)
	mat.set_shader_parameter(&"concrete_color", concrete_color)
	mat.set_shader_parameter(&"broken_amount", 1.0)
	mat.set_shader_parameter(&"dust_color", Color(0.66, 0.64, 0.60))
	mat.set_shader_parameter(&"dust", FRESH_DUST)
	mat.set_shader_parameter(&"grime", FRESH_GRIME)
	mat.set_shader_parameter(&"soiling", FRESH_SOILING)
	mat.set_shader_parameter(&"wetness", wetness)
	mat.set_shader_parameter(&"floor_y", floor_y)
	_mat_cache[key] = mat
	return mat


## Shared cast-concrete material for unbroken outer wall faces, matching the same concrete paste and pinholes.
static func outer_concrete_material(concrete_color: Color = Color(0.56, 0.55, 0.52), wetness: float = 0.0,
		floor_y: float = 0.0) -> ShaderMaterial:
	var key := "out_%s_%.2f_%.2f" % [concrete_color.to_html(false), wetness, floor_y]
	if _mat_cache.has(key):
		return _mat_cache[key]
	var mat := ShaderMaterial.new()
	mat.shader = load(CONCRETE_SHADER)
	mat.set_shader_parameter(&"concrete_color", concrete_color)
	mat.set_shader_parameter(&"broken_amount", 0.0)
	mat.set_shader_parameter(&"dust_color", Color(0.60, 0.58, 0.54))
	mat.set_shader_parameter(&"dust", 0.22)
	mat.set_shader_parameter(&"grime", 0.14)
	mat.set_shader_parameter(&"soiling", 0.16)
	mat.set_shader_parameter(&"wetness", wetness)
	mat.set_shader_parameter(&"floor_y", floor_y)
	_mat_cache[key] = mat
	return mat


## Rubble kit material (`rubble_kit.gdshader`) tuned to match `inner_concrete_material` for wall-foot rubble.
static func foot_rubble_material(wetness: float = 0.0) -> ShaderMaterial:
	var key := "foot_%.2f" % wetness
	if _mat_cache.has(key):
		return _mat_cache[key]
	var mat := RubbleField._kit_material() as ShaderMaterial
	mat.set_shader_parameter(&"dust_color", Color(0.66, 0.64, 0.60))
	mat.set_shader_parameter(&"dust", FRESH_DUST)
	mat.set_shader_parameter(&"grime", FRESH_GRIME)
	mat.set_shader_parameter(&"soiling", FRESH_SOILING)
	mat.set_shader_parameter(&"wetness", wetness)
	_mat_cache[key] = mat
	return mat


## True when particle rendering is unavailable (headless test runs or servers).
static func is_headless() -> bool:
	return DisplayServer.get_name() == "headless"


## Builds all shared textures, fragment meshes, and materials, and (when a renderer is active) draws each shader,
## decal, MultiMesh, and GPUParticles3D pipeline once in a tiny 16x16 SubViewport matching the host viewport's AA/HDR
## state so the first break in a process pays no shader-compile hitch. Frees everything it adds before returning.
static func prewarm(parent: Node = null) -> void:
	var inner_mat := inner_concrete_material()
	var outer_mat := outer_concrete_material()
	var foot_mat := foot_rubble_material()
	_get_dust_texture()
	_get_crack_texture()
	_get_dust_quad()
	_get_crumb_mesh()
	_get_burst_scale_tex()
	_get_puff_scale_tex()
	_get_crumb_scale_tex()
	_get_burst_ramp_tex()
	_get_puff_ramp_tex()
	if is_headless():
		return
	var tree := Engine.get_main_loop() as SceneTree
	var host := parent if parent != null else (tree.root if tree != null else null)
	if host == null or tree == null:
		return

	var vp := SubViewport.new()
	vp.name = "_AaaFracturePrewarm"
	vp.size = Vector2i(16, 16)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var ref_vp := host.get_viewport()
	if ref_vp != null:
		vp.msaa_3d = ref_vp.msaa_3d
		vp.screen_space_aa = ref_vp.screen_space_aa
		vp.use_hdr_2d = ref_vp.use_hdr_2d
		vp.use_taa = ref_vp.use_taa
		vp.scaling_3d_mode = ref_vp.scaling_3d_mode

	var world_env := WorldEnvironment.new()
	var ref_env: Environment = ref_vp.world_3d.environment if ref_vp != null and ref_vp.world_3d != null else null
	if ref_env != null:
		world_env.environment = ref_env
	else:
		var sky := Sky.new()
		sky.sky_material = ProceduralSkyMaterial.new()
		world_env.environment = Environment.new()
		world_env.environment.background_mode = Environment.BG_SKY
		world_env.environment.sky = sky
		world_env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
		world_env.environment.tonemap_mode = Environment.TONE_MAPPER_AGX
	vp.add_child(world_env)

	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	vp.add_child(sun)
	sun.look_at_from_position(Vector3(-2.0, 3.0, 2.0), Vector3(0.0, 0.0, -2.0))

	var cam := Camera3D.new()
	vp.add_child(cam)
	cam.look_at_from_position(Vector3.ZERO, Vector3(0.0, 0.0, -2.0))

	var stage := Node3D.new()
	stage.position = Vector3(0.0, 0.0, -2.0)
	vp.add_child(stage)

	# 1. Fracture concrete shader (both default outer and cast-concrete outer + relieved broken cut surface).
	var sample_chunks := VoronoiFracture.fracture(Vector3(0.4, 0.4, 0.2), 2, 1, {}, {"amplitude": 0.01, "step": 0.1}, false)
	if not sample_chunks.is_empty():
		for omat in [null, outer_mat]:
			var mi := MeshInstance3D.new()
			mi.mesh = VoronoiFracture.chunk_mesh(sample_chunks[0], omat, inner_mat, true)
			mi.set_instance_shader_parameter(&"chunk_origin", sample_chunks[0]["center_of_mass"] as Vector3)
			stage.add_child(mi)

	# 2. Crack & dust-bed Decal pipeline over a tiny box.
	var box_mi := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = Vector3(0.5, 0.5, 0.1)
	box_mi.mesh = bm
	stage.add_child(box_mi)
	var decal := make_crack_decal(Vector3(0.0, 0.0, 0.05), Vector3(0.5, 0.5, 0.1))
	stage.add_child(decal)
	var dust_decal := Decal.new()
	dust_decal.texture_albedo = _get_dust_texture()
	dust_decal.cull_mask &= ~(RubbleField.DEBRIS_LAYER | RubbleField.CRUMB_LAYER)
	dust_decal.size = Vector3(0.5, 0.25, 0.5)
	dust_decal.normal_fade = 0.35
	dust_decal.upper_fade = 0.15
	dust_decal.lower_fade = 0.15
	stage.add_child(dust_decal)

	# 3. Rubble kit MultiMesh pipelines (large shadow caster, medium unshadowed, small faded) and contact-blot shader.
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.use_custom_data = true
	mm.mesh = _get_crumb_mesh()
	mm.instance_count = 1
	mm.buffer = PackedFloat32Array([
		0.1, 0.0, 0.0, 0.0,  0.0, 0.1, 0.0, 0.0,  0.0, 0.0, 0.1, 0.0,
		0.6, 0.59, 0.56, 1.0,  0.0, 0.5, 0.0, 0.05,
	])
	for mode in [0, 1, 2]:
		var mmi := MultiMeshInstance3D.new()
		mmi.multimesh = mm
		mmi.material_override = foot_mat
		mmi.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if mode == 0
				else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
		if mode == 1:
			mmi.visibility_range_end = 50.0
		elif mode == 2:
			mmi.visibility_range_end = 15.0
			mmi.visibility_range_end_margin = 2.0
			mmi.visibility_range_fade_mode = GeometryInstance3D.VISIBILITY_RANGE_FADE_SELF
		stage.add_child(mmi)

	var cquad := PlaneMesh.new()
	cquad.size = Vector2(0.2, 0.2)
	var cmat := ShaderMaterial.new()
	cmat.shader = load(RubbleField.CONTACT_SHADER)
	cquad.material = cmat
	var cmm := MultiMesh.new()
	cmm.transform_format = MultiMesh.TRANSFORM_3D
	cmm.use_colors = true
	cmm.mesh = cquad
	cmm.instance_count = 1
	cmm.buffer = PackedFloat32Array([
		1.0, 0.0, 0.0, 0.0,  0.0, 1.0, 0.0, 0.0,  0.0, 0.0, 1.0, 0.0,
		1.0, 1.0, 1.0, 0.8,
	])
	var cmmi := MultiMeshInstance3D.new()
	cmmi.multimesh = cmm
	cmmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	stage.add_child(cmmi)

	# 4. Exact GPUParticles3D pipelines for hit dust, crumbs, and landing puffs.
	host.add_child(vp)
	spawn_hit_burst(stage, Vector3(0.0, 0.0, -2.0), Vector3(0.0, 0.0, 1.0), 0.5)
	spawn_landing_puff(stage, Vector3(0.0, 0.0, -2.0), 0.35)
	await tree.process_frame
	await tree.process_frame
	await RenderingServer.frame_post_draw
	if is_instance_valid(vp):
		if vp.get_parent() == host:
			host.remove_child(vp)
		vp.free()


## Radiating concrete crack and spall decal placed on the struck face of `_intact` while chunks prepare in a thread.
static func make_crack_decal(local_hit: Vector3, wall_size: Vector3) -> Decal:
	var half := wall_size * 0.5
	var clamped := Vector3(
		clampf(local_hit.x, -half.x, half.x),
		clampf(local_hit.y, -half.y, half.y),
		clampf(local_hit.z, -half.z, half.z),
	)
	var dx := absf(absf(clamped.x) - half.x)
	var dy := absf(absf(clamped.y) - half.y)
	var dz := absf(absf(clamped.z) - half.z)
	var normal := Vector3.BACK
	if dz <= dx and dz <= dy:
		normal = Vector3.BACK if local_hit.z >= 0.0 else Vector3.FORWARD
		clamped.z = half.z * signf(normal.z)
	elif dx <= dy:
		normal = Vector3.RIGHT if local_hit.x >= 0.0 else Vector3.LEFT
		clamped.x = half.x * signf(normal.x)
	else:
		normal = Vector3.UP if local_hit.y >= 0.0 else Vector3.DOWN
		clamped.y = half.y * signf(normal.y)
	var decal := Decal.new()
	decal.name = "CrackDecal"
	decal.texture_albedo = _get_crack_texture()
	var span := clampf(minf(wall_size.x, wall_size.y) * 0.45, 0.35, 1.3)
	decal.size = Vector3(span, 0.25, span)
	decal.albedo_mix = 0.92
	decal.normal_fade = 0.4
	# Decal projects along local -Y, so align local +Y with the struck face normal.
	var up := normal
	var ref := Vector3.RIGHT if absf(up.dot(Vector3.RIGHT)) < 0.9 else Vector3.FORWARD
	var x_axis := up.cross(ref).normalized()
	decal.transform = Transform3D(Basis(x_axis, up, x_axis.cross(up).normalized()), clamped)
	return decal


## Spawns a one-shot concrete dust cloud and small flying concrete crumbs at `world_pos`. Returns null headless.
static func spawn_hit_burst(parent: Node3D, world_pos: Vector3, blast_dir: Vector3, scale_m: float = 1.0) -> Node3D:
	if is_headless() or parent == null:
		return null
	var root := Node3D.new()
	root.name = "FractureBurst"
	root.set_meta(&"aaa_fx_ttl", 3.0)
	parent.add_child(root)
	root.global_transform = Transform3D(Basis.IDENTITY, world_pos)
	var dir := blast_dir.normalized() if blast_dir.length_squared() > 1e-4 else Vector3.UP

	# Soft light-coloured concrete dust cloud that billows out and thins over ~2.4 s.
	var dust := GPUParticles3D.new()
	dust.name = "Dust"
	dust.amount = 54
	dust.lifetime = 2.4
	dust.one_shot = true
	dust.explosiveness = 0.88
	dust.preprocess = 0.22
	dust.fixed_fps = 60
	dust.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	dust.visibility_aabb = AABB(Vector3(-4.5, -4.5, -4.5), Vector3(9.0, 9.0, 9.0))
	var dpm := ParticleProcessMaterial.new()
	dpm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_SPHERE
	dpm.emission_sphere_radius = clampf(scale_m * 0.55, 0.20, 1.0)
	dpm.direction = dir
	dpm.spread = 58.0
	dpm.initial_velocity_min = 2.0
	dpm.initial_velocity_max = 5.6
	dpm.gravity = Vector3(0.0, -0.35, 0.0)
	dpm.damping_min = 1.6
	dpm.damping_max = 2.8
	dpm.angle_min = 0.0
	dpm.angle_max = 360.0
	dpm.angular_velocity_min = -28.0
	dpm.angular_velocity_max = 28.0
	dpm.scale_min = 0.95 * scale_m
	dpm.scale_max = 1.85 * scale_m
	dpm.scale_curve = _get_burst_scale_tex()
	dpm.color_ramp = _get_burst_ramp_tex()
	dust.process_material = dpm
	dust.draw_pass_1 = _get_dust_quad()
	root.add_child(dust)
	dust.emitting = true

	# Small angular concrete crumbs thrown outward with gravity.
	var crumbs := GPUParticles3D.new()
	crumbs.name = "Crumbs"
	crumbs.amount = 72
	crumbs.lifetime = 1.5
	crumbs.one_shot = true
	crumbs.explosiveness = 0.92
	crumbs.preprocess = 0.12
	crumbs.fixed_fps = 60
	crumbs.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	crumbs.visibility_aabb = AABB(Vector3(-5.0, -5.0, -5.0), Vector3(10.0, 10.0, 10.0))
	var cpm := ParticleProcessMaterial.new()
	cpm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_SPHERE
	cpm.emission_sphere_radius = clampf(scale_m * 0.45, 0.15, 0.8)
	cpm.direction = dir
	cpm.spread = 55.0
	cpm.initial_velocity_min = 2.6
	cpm.initial_velocity_max = 6.8
	cpm.gravity = Vector3(0.0, -9.8, 0.0)
	cpm.angular_velocity_min = -240.0
	cpm.angular_velocity_max = 240.0
	cpm.scale_min = 0.020
	cpm.scale_max = 0.058
	cpm.scale_curve = _get_crumb_scale_tex()
	crumbs.process_material = cpm
	crumbs.draw_pass_1 = _get_crumb_mesh()
	root.add_child(crumbs)
	crumbs.emitting = true
	return root


## Spawns a lighter, low-cost dust puff where a heavy broken piece lands. Returns null headless.
static func spawn_landing_puff(parent: Node3D, world_pos: Vector3, extent_m: float = 0.35) -> Node3D:
	if is_headless() or parent == null:
		return null
	var root := Node3D.new()
	root.name = "LandingPuff"
	root.set_meta(&"aaa_fx_ttl", 2.0)
	parent.add_child(root)
	root.global_transform = Transform3D(Basis.IDENTITY, world_pos)
	var dust := GPUParticles3D.new()
	dust.name = "Puff"
	dust.amount = 12
	dust.lifetime = 1.6
	dust.one_shot = true
	dust.explosiveness = 0.9
	dust.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	dust.visibility_aabb = AABB(Vector3(-2.5, -1.5, -2.5), Vector3(5.0, 3.0, 5.0))
	var pm := ParticleProcessMaterial.new()
	pm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_RING
	pm.emission_ring_axis = Vector3.UP
	pm.emission_ring_height = 0.04
	pm.emission_ring_radius = clampf(extent_m * 0.45, 0.08, 0.35)
	pm.emission_ring_inner_radius = 0.02
	pm.direction = Vector3(0.0, 0.35, 0.0)
	pm.spread = 80.0
	pm.initial_velocity_min = 0.5
	pm.initial_velocity_max = 1.6
	pm.gravity = Vector3(0.0, -0.22, 0.0)
	pm.damping_min = 2.0
	pm.damping_max = 3.2
	pm.angle_min = 0.0
	pm.angle_max = 360.0
	pm.scale_min = clampf(extent_m * 0.7, 0.25, 0.65)
	pm.scale_max = clampf(extent_m * 1.15, 0.4, 0.95)
	pm.scale_curve = _get_puff_scale_tex()
	pm.color_ramp = _get_puff_ramp_tex()
	dust.process_material = pm
	dust.draw_pass_1 = _get_dust_quad()
	root.add_child(dust)
	dust.emitting = true
	return root


## Configures a wall-foot concrete `RubbleField` with `aaa_defer_generate` set so its data can be prepared off the
## main thread via `prepare_offline_data()` and applied incrementally via `apply_prepared_step()`.
static func make_deferred_foot_rubble(local_origin: Vector3, width_m: float, depth_m: float,
		rng_seed: int, concrete_color: Color, wetness: float) -> Node3D:
	var field := RubbleField.new()
	field.name = "FootRubble"
	field.set_meta(&"aaa_defer_generate", true)
	field.seed = rng_seed + 307
	field.footprint = Vector2(maxf(width_m, 1.4), maxf(depth_m, 1.4))
	field.peak_height = 0.17
	field.lumpiness = 0.65
	field.fragment_count = 3000
	field.size_min = 0.015
	field.size_max = 0.16
	field.size_exponent = 2.25
	field.large_size = 0.095
	field.small_size = 0.038
	field.spill = 0.32
	field.far_range = 0.0
	field.skip_covered = true
	field.contact_min_size = 0.02
	field.kind_shares = PackedFloat32Array([1.0, 0.0, 0.0, 0.0])
	field.concrete_color = concrete_color
	field.material = foot_rubble_material(wetness)
	field.wetness = wetness
	field.dust_bed = true
	field.dust_color = Color(0.48, 0.46, 0.43)
	field.collision_min_height = 0.08
	field.position = local_origin
	return field


static func _get_dust_quad() -> QuadMesh:
	if _dust_quad != null:
		return _dust_quad
	var mat := StandardMaterial3D.new()
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_PER_PIXEL
	mat.diffuse_mode = BaseMaterial3D.DIFFUSE_LAMBERT_WRAP
	mat.vertex_color_use_as_albedo = true
	mat.albedo_color = Color(0.84, 0.82, 0.78)
	mat.albedo_texture = _get_dust_texture()
	mat.roughness = 1.0
	mat.metallic_specular = 0.0
	mat.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	mat.billboard_keep_scale = true
	mat.particles_anim_h_frames = 1
	mat.particles_anim_v_frames = 1
	mat.particles_anim_loop = false
	_dust_quad = QuadMesh.new()
	_dust_quad.size = Vector2(0.85, 0.85)
	_dust_quad.material = mat
	return _dust_quad


static func _get_dust_texture() -> ImageTexture:
	if _dust_texture != null:
		return _dust_texture
	const SZ := 64
	var noise := FastNoiseLite.new()
	noise.seed = 91
	noise.frequency = 0.065
	noise.fractal_octaves = 3
	var img := Image.create_empty(SZ, SZ, false, Image.FORMAT_RGBA8)
	for py in SZ:
		for px in SZ:
			var u := (px + 0.5) / SZ * 2.0 - 1.0
			var v := (py + 0.5) / SZ * 2.0 - 1.0
			var r := sqrt(u * u + v * v)
			var wisp := noise.get_noise_2d(px, py) * 0.5 + 0.5
			var radial := pow(clampf(1.0 - r, 0.0, 1.0), 1.7)
			var alpha := clampf(radial * lerpf(0.55, 1.15, wisp), 0.0, 1.0)
			var shade := lerpf(0.88, 1.0, wisp)
			img.set_pixel(px, py, Color(shade, shade, shade, alpha))
	_dust_texture = ImageTexture.create_from_image(img)
	return _dust_texture


static func _get_crack_texture() -> ImageTexture:
	if _crack_texture != null:
		return _crack_texture
	const SZ := 64
	var img := Image.create_empty(SZ, SZ, false, Image.FORMAT_RGBA8)
	img.fill(Color(0.0, 0.0, 0.0, 0.0))
	var rng := RandomNumberGenerator.new()
	rng.seed = 409
	var cx := SZ * 0.5
	var cy := SZ * 0.5
	for py in SZ:
		for px in SZ:
			var r := Vector2(px - cx, py - cy).length() / (SZ * 0.45)
			if r < 0.45:
				var a := pow(clampf(1.0 - r / 0.45, 0.0, 1.0), 2.0) * 0.55
				img.set_pixel(px, py, Color(0.76, 0.74, 0.70, a))
	for arm in 7:
		var angle := TAU * arm / 7.0 + rng.randf_range(-0.28, 0.28)
		var pos := Vector2(cx, cy)
		var reach := rng.randf_range(0.36, 0.48) * SZ
		var walked := 0.0
		while walked < reach:
			var step_len := rng.randf_range(1.5, 3.0)
			angle += rng.randf_range(-0.32, 0.32)
			var nxt := pos + Vector2(cos(angle), sin(angle)) * step_len
			_draw_crack_segment(img, pos, nxt, lerpf(1.4, 0.55, walked / reach))
			pos = nxt
			walked += step_len
	_crack_texture = ImageTexture.create_from_image(img)
	return _crack_texture


static func _draw_crack_segment(img: Image, a: Vector2, b: Vector2, width: float) -> void:
	var steps := maxi(ceili(a.distance_to(b) * 2.0), 1)
	var sz := img.get_width()
	var rad := ceili(width + 1.2)
	for s in steps + 1:
		var p := a.lerp(b, float(s) / steps)
		var ix := roundi(p.x)
		var iy := roundi(p.y)
		for dy in range(-rad, rad + 1):
			for dx in range(-rad, rad + 1):
				var px := ix + dx
				var py := iy + dy
				if px < 0 or py < 0 or px >= sz or py >= sz:
					continue
				var d := Vector2(px - p.x, py - p.y).length()
				if d <= width:
					var dark := clampf(1.0 - d / maxf(width, 0.4), 0.25, 1.0)
					img.set_pixel(px, py, Color(0.10, 0.09, 0.08, maxf(img.get_pixel(px, py).a, dark * 0.92)))
				elif d <= width + 1.1:
					var old := img.get_pixel(px, py)
					if old.a < 0.45:
						img.set_pixel(px, py, Color(0.78, 0.76, 0.72, maxf(old.a, 0.45)))


static func _get_crumb_mesh() -> Mesh:
	if _crumb_mesh != null:
		return _crumb_mesh
	var rng := RandomNumberGenerator.new()
	rng.seed = 17
	var meshes := RubbleField._fragment_meshes(rng)
	var mesh := meshes[0].duplicate() as ArrayMesh
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.62, 0.60, 0.56)
	mat.roughness = 0.94
	mesh.surface_set_material(0, mat)
	_crumb_mesh = mesh
	return _crumb_mesh


static func _get_burst_scale_tex() -> CurveTexture:
	if _burst_scale_tex == null:
		_burst_scale_tex = _dust_scale_curve(0.55, 2.1)
	return _burst_scale_tex


static func _get_puff_scale_tex() -> CurveTexture:
	if _puff_scale_tex == null:
		_puff_scale_tex = _dust_scale_curve(0.4, 1.55)
	return _puff_scale_tex


static func _get_crumb_scale_tex() -> CurveTexture:
	if _crumb_scale_tex == null:
		var curve := Curve.new()
		curve.add_point(Vector2(0.0, 1.0))
		curve.add_point(Vector2(0.75, 0.9))
		curve.add_point(Vector2(1.0, 0.0))
		_crumb_scale_tex = CurveTexture.new()
		_crumb_scale_tex.curve = curve
	return _crumb_scale_tex


static func _get_burst_ramp_tex() -> GradientTexture1D:
	if _burst_ramp_tex == null:
		_burst_ramp_tex = _dust_color_ramp(0.68)
	return _burst_ramp_tex


static func _get_puff_ramp_tex() -> GradientTexture1D:
	if _puff_ramp_tex == null:
		_puff_ramp_tex = _dust_color_ramp(0.32)
	return _puff_ramp_tex


static func _dust_scale_curve(start_s: float, end_s: float) -> CurveTexture:
	var curve := Curve.new()
	curve.max_value = maxf(end_s, 1.0)
	curve.add_point(Vector2(0.0, start_s))
	curve.add_point(Vector2(0.25, lerpf(start_s, end_s, 0.55)))
	curve.add_point(Vector2(1.0, end_s))
	var tex := CurveTexture.new()
	tex.curve = curve
	return tex


static func _dust_color_ramp(peak_alpha: float) -> GradientTexture1D:
	var grad := Gradient.new()
	grad.offsets = PackedFloat32Array([0.0, 0.08, 0.45, 0.78, 1.0])
	grad.colors = PackedColorArray([
		Color(1.0, 1.0, 1.0, peak_alpha * 0.65),
		Color(1.0, 1.0, 1.0, peak_alpha),
		Color(0.97, 0.96, 0.95, peak_alpha * 0.50),
		Color(0.94, 0.93, 0.92, peak_alpha * 0.14),
		Color(0.92, 0.91, 0.90, 0.0),
	])
	var tex := GradientTexture1D.new()
	tex.gradient = grad
	return tex
