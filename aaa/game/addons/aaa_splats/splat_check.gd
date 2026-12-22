extends SceneTree
## Verification and mesh-sampling script for AaaSplatCloud (tests/test_splats.py):
##
##     godot --headless --path game --script res://addons/aaa_splats/splat_check.gd -- \
##         sample <model res://> <out.ply> <count> <seed>
##     godot --path game --script res://addons/aaa_splats/splat_check.gd -- \
##         <work_dir> [<model res://> <scan.splat>]
##
## ``sample`` reads an imported mesh scene's vertices, normals, UVs, indices and albedo textures, samples ``count``
## flat surface Gaussians by area (in-plane sigma = local spacing, normal sigma = 0.1x, opacity 0.95, degree-0 SH)
## and writes a standard binary little-endian 3DGS PLY in the 3DGS frame (+X right, +Y down, +Z forward).
## Render mode draws all synthetic checks at 256 x 256 and, when a model and ``scan.splat`` are given, compares
## the unshaded textured mesh against the splats at 1280 x 720 from two views plus a splat close-up and records
## the WorkerThreadPool CPU sort duration.

const SplatCloud := preload("res://addons/aaa_splats/splat_cloud.gd")
const SIZE := 256
const SCAN_SIZE := Vector2i(1280, 720)
const FOV_DEG := 60.0
const SCAN_FOV_DEG := 40.0
const DIST_M := 4.0
const SH_C0 := 0.28209479177387814
## 2D R2 low-discrepancy steps (plastic constant g = 1.324717957244746): uniform per-triangle coverage without clumps.
const R2_A1 := 0.7548776662466927
const R2_A2 := 0.5698402909980532
## In-plane Gaussian sigma as a fraction of the local sample spacing sqrt(area / count): 0.72 gives FWHM ~ 1.7x spacing,
## closing small-triangle grazing gaps under seeded R2 sampling while keeping texture detail crisp and silhouettes tight.
const SIGMA_SPACING_RATIO := 0.72


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() == 5 and args[0] == "sample":
		quit(_sample_model(args[1], args[2], int(args[3]), int(args[4])))
		return
	if args.size() == 1 or args.size() == 3:
		var model_res: String = args[1] if args.size() == 3 else ""
		var scan_splat: String = args[2] if args.size() == 3 else ""
		quit(await _render(args[0], model_res, scan_splat))
		return
	push_error("usage: splat_check.gd -- sample <model> <out.ply> <count> <seed> | <work_dir> [<model> <scan.splat>]")
	quit(1)


## --- surface sampling to standard 3DGS PLY -------------------------------------------------------------------

func _collect_meshes(node: Node, parent_xform: Transform3D, out: Array) -> void:
	var xform := parent_xform
	if node is Node3D:
		xform = parent_xform * (node as Node3D).transform
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.mesh != null:
			out.append({"node": mi, "xform": xform})
	for child in node.get_children():
		_collect_meshes(child, xform, out)


func _albedo_bytes(mat: Material) -> Dictionary:
	var tint := Color.WHITE
	var tex: Texture2D = null
	if mat is BaseMaterial3D:
		var bm := mat as BaseMaterial3D
		tint = bm.albedo_color
		tex = bm.albedo_texture
	if tex == null:
		return {"w": 0, "h": 0, "data": PackedByteArray(), "tint": tint}
	var img: Image = null
	if DisplayServer.get_name() == "headless" and tex.resource_path != "" and FileAccess.file_exists(tex.resource_path):
		img = Image.load_from_file(ProjectSettings.globalize_path(tex.resource_path))
	if img == null:
		img = tex.get_image()
	if img == null and tex.resource_path != "":
		img = Image.load_from_file(ProjectSettings.globalize_path(tex.resource_path))
	if img == null:
		return {"w": 0, "h": 0, "data": PackedByteArray(), "tint": tint}
	if img.is_compressed():
		img.decompress()
	if img.get_format() != Image.FORMAT_RGBA8:
		img.convert(Image.FORMAT_RGBA8)
	return {"w": img.get_width(), "h": img.get_height(), "data": img.get_data(), "tint": tint}


func _sample_srgb(albedo: Dictionary, uv: Vector2) -> Color:
	var tint: Color = albedo["tint"]
	var w: int = albedo["w"]
	var h: int = albedo["h"]
	if w <= 0 or h <= 0:
		return tint
	var data: PackedByteArray = albedo["data"]
	var u := fposmod(uv.x, 1.0) * float(w) - 0.5
	var v := fposmod(uv.y, 1.0) * float(h) - 0.5
	var x0 := int(floor(u))
	var y0 := int(floor(v))
	var fx := u - float(x0)
	var fy := v - float(y0)
	var ix0 := posmod(x0, w)
	var iy0 := posmod(y0, h)
	var ix1 := (ix0 + 1) % w
	var iy1 := (iy0 + 1) % h
	var o00 := (iy0 * w + ix0) * 4
	var o10 := (iy0 * w + ix1) * 4
	var o01 := (iy1 * w + ix0) * 4
	var o11 := (iy1 * w + ix1) * 4
	var w00 := (1.0 - fx) * (1.0 - fy) / 255.0
	var w10 := fx * (1.0 - fy) / 255.0
	var w01 := (1.0 - fx) * fy / 255.0
	var w11 := fx * fy / 255.0
	var r := data[o00] * w00 + data[o10] * w10 + data[o01] * w01 + data[o11] * w11
	var g := data[o00 + 1] * w00 + data[o10 + 1] * w10 + data[o01 + 1] * w01 + data[o11 + 1] * w11
	var b := data[o00 + 2] * w00 + data[o10 + 2] * w10 + data[o01 + 2] * w01 + data[o11 + 2] * w11
	return Color(r * tint.r, g * tint.g, b * tint.b)


func _sample_model(model_res: String, ply_out: String, count: int, seed_val: int) -> int:
	var packed := load(model_res) as PackedScene
	if packed == null:
		push_error("splat_check: cannot load %s" % model_res)
		return 1
	var scene := packed.instantiate() as Node3D
	var entries := []
	_collect_meshes(scene, Transform3D.IDENTITY, entries)

	var p0s := PackedVector3Array()
	var p1s := PackedVector3Array()
	var p2s := PackedVector3Array()
	var n0s := PackedVector3Array()
	var n1s := PackedVector3Array()
	var n2s := PackedVector3Array()
	var uv0s := PackedVector2Array()
	var uv1s := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var tri_mats := PackedInt32Array()
	var cdf := PackedFloat64Array()
	var albedos: Array[Dictionary] = []
	var total_area := 0.0

	for entry: Dictionary in entries:
		var mi: MeshInstance3D = entry["node"]
		var xform: Transform3D = entry["xform"]
		var norm_basis := xform.basis.inverse().transposed()
		var mesh := mi.mesh
		for s in mesh.get_surface_count():
			var arrays := mesh.surface_get_arrays(s)
			var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
			if verts.is_empty():
				continue
			var norms: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL] if arrays[Mesh.ARRAY_NORMAL] != null else PackedVector3Array()
			var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV] if arrays[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
			var idx: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
			var mat := mi.get_active_material(s)
			var mat_id := albedos.size()
			albedos.append(_albedo_bytes(mat))
			var tri_count := (idx.size() if not idx.is_empty() else verts.size()) / 3
			for t in tri_count:
				var i0 := idx[t * 3] if not idx.is_empty() else t * 3
				var i1 := idx[t * 3 + 1] if not idx.is_empty() else t * 3 + 1
				var i2 := idx[t * 3 + 2] if not idx.is_empty() else t * 3 + 2
				var a := xform * verts[i0]
				var b := xform * verts[i1]
				var c := xform * verts[i2]
				var cross := (b - a).cross(c - a)
				var area := 0.5 * cross.length()
				if area <= 1e-12:
					continue
				var face_n := cross.normalized()
				var na := (norm_basis * norms[i0]).normalized() if i0 < norms.size() else face_n
				var nb := (norm_basis * norms[i1]).normalized() if i1 < norms.size() else face_n
				var nc := (norm_basis * norms[i2]).normalized() if i2 < norms.size() else face_n
				p0s.append(a); p1s.append(b); p2s.append(c)
				n0s.append(na); n1s.append(nb); n2s.append(nc)
				uv0s.append(uvs[i0] if i0 < uvs.size() else Vector2.ZERO)
				uv1s.append(uvs[i1] if i1 < uvs.size() else Vector2.ZERO)
				uv2s.append(uvs[i2] if i2 < uvs.size() else Vector2.ZERO)
				tri_mats.append(mat_id)
				total_area += area
				cdf.append(total_area)
	scene.free()

	if cdf.is_empty() or total_area <= 0.0:
		push_error("splat_check: no triangles in %s" % model_res)
		return 1

	var spacing := sqrt(total_area / float(count))
	var sigma_plane := spacing * SIGMA_SPACING_RATIO
	var log_plane := log(sigma_plane)
	var log_norm := log(sigma_plane * 0.1)
	var logit := log(0.95 / 0.05)

	var floats := PackedFloat32Array()
	floats.resize(count * 14)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_val
	var tri := 0
	var prev_tri := -1
	var tri_k := 0
	var off_u := 0.0
	var off_v := 0.0
	var last_tri := cdf.size() - 1
	for i in count:
		var target := (float(i) + rng.randf()) / float(count) * total_area
		while tri < last_tri and cdf[tri] < target:
			tri += 1
		if tri != prev_tri:
			prev_tri = tri
			tri_k = 0
			off_u = rng.randf()
			off_v = rng.randf()
		var u := fposmod(off_u + float(tri_k) * R2_A1, 1.0)
		var v := fposmod(off_v + float(tri_k) * R2_A2, 1.0)
		tri_k += 1
		if u + v > 1.0:
			u = 1.0 - u
			v = 1.0 - v
		var w0 := 1.0 - u - v
		var w1 := u
		var w2 := v
		var p := w0 * p0s[tri] + w1 * p1s[tri] + w2 * p2s[tri]
		var n := w0 * n0s[tri] + w1 * n1s[tri] + w2 * n2s[tri]
		if n.length_squared() < 1e-10:
			n = (p1s[tri] - p0s[tri]).cross(p2s[tri] - p0s[tri])
		n = n.normalized()
		var uv := w0 * uv0s[tri] + w1 * uv1s[tri] + w2 * uv2s[tri]
		var c := _sample_srgb(albedos[tri_mats[tri]], uv)

		var ref := Vector3.UP if absf(n.y) < 0.9 else Vector3.RIGHT
		var t1 := ref.cross(n).normalized()
		var t2 := n.cross(t1).normalized()
		var q := Basis(t1, t2, n).get_rotation_quaternion().normalized()

		# Write in the standard 3DGS frame (+X right, +Y down, +Z forward): inverse of diag(1, -1, -1) is itself.
		var o := i * 14
		floats[o] = p.x
		floats[o + 1] = -p.y
		floats[o + 2] = -p.z
		floats[o + 3] = (c.r - 0.5) / SH_C0
		floats[o + 4] = (c.g - 0.5) / SH_C0
		floats[o + 5] = (c.b - 0.5) / SH_C0
		floats[o + 6] = logit
		floats[o + 7] = log_plane
		floats[o + 8] = log_plane
		floats[o + 9] = log_norm
		floats[o + 10] = q.w
		floats[o + 11] = q.x
		floats[o + 12] = -q.y
		floats[o + 13] = -q.z

	var header := (
		"ply\nformat binary_little_endian 1.0\nelement vertex %d\n" % count
		+ "property float x\nproperty float y\nproperty float z\n"
		+ "property float f_dc_0\nproperty float f_dc_1\nproperty float f_dc_2\n"
		+ "property float opacity\n"
		+ "property float scale_0\nproperty float scale_1\nproperty float scale_2\n"
		+ "property float rot_0\nproperty float rot_1\nproperty float rot_2\nproperty float rot_3\n"
		+ "end_header\n"
	)
	var out := FileAccess.open(ply_out, FileAccess.WRITE)
	if out == null:
		push_error("splat_check: cannot write %s" % ply_out)
		return 1
	out.store_buffer(header.to_ascii_buffer())
	out.store_buffer(floats.to_byte_array())
	out.close()
	print("BUILD SAMPLE " + JSON.stringify({
		"count": count,
		"triangles": cdf.size(),
		"area_m2": total_area,
		"spacing_mm": spacing * 1000.0,
		"ply": ply_out,
	}))
	return 0


## --- rendered verification -----------------------------------------------------------------------------------

func _unshaded_box(size: Vector3, colour: Color, at: Vector3) -> MeshInstance3D:
	var shader := Shader.new()
	shader.code = "shader_type spatial;\nrender_mode unshaded;\nuniform vec3 tint;\nvoid fragment() { ALBEDO = tint; }\n"
	var material := ShaderMaterial.new()
	material.shader = shader
	material.set_shader_parameter(&"tint", Vector3(colour.r, colour.g, colour.b))
	var mesh := BoxMesh.new()
	mesh.size = size
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = material
	node.position = at
	return node


func _make_unshaded_model(model_res: String) -> Dictionary:
	var packed := load(model_res) as PackedScene
	var scene := packed.instantiate() as Node3D
	var entries := []
	_collect_meshes(scene, Transform3D.IDENTITY, entries)
	var has_aabb := false
	var aabb := AABB()
	for entry: Dictionary in entries:
		var mi: MeshInstance3D = entry["node"]
		var xform: Transform3D = entry["xform"]
		var mesh := mi.mesh
		for s in mesh.get_surface_count():
			var orig := mi.get_active_material(s)
			var unshaded := StandardMaterial3D.new()
			unshaded.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
			unshaded.cull_mode = BaseMaterial3D.CULL_DISABLED
			if orig is BaseMaterial3D:
				var bm := orig as BaseMaterial3D
				unshaded.albedo_color = bm.albedo_color
				unshaded.albedo_texture = bm.albedo_texture
			mi.set_surface_override_material(s, unshaded)
		var local_box := mesh.get_aabb()
		for corner in 8:
			var pt := xform * local_box.get_endpoint(corner)
			if not has_aabb:
				aabb = AABB(pt, Vector3.ZERO)
				has_aabb = true
			else:
				aabb = aabb.expand(pt)
	return {"scene": scene, "aabb": aabb}


func _wait_and_save(viewport: SubViewport, cloud: Node, prev_gen: int, out_path: String) -> void:
	for _i in 600:
		await process_frame
		if int(cloud.get(&"sort_generation")) > prev_gen and not bool(cloud.call(&"is_sorting")):
			break
	for _i in 3:
		await RenderingServer.frame_post_draw
	viewport.get_texture().get_image().save_png(out_path)


func _render(work_dir: String, model_res: String, scan_splat: String) -> int:
	var viewport := SubViewport.new()
	viewport.size = Vector2i(SIZE, SIZE)
	viewport.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	viewport.own_world_3d = true
	viewport.msaa_3d = Viewport.MSAA_DISABLED
	viewport.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color(0.0, 0.0, 0.0)
	environment.tonemap_mode = Environment.TONE_MAPPER_LINEAR
	environment.tonemap_exposure = 1.0
	var world := WorldEnvironment.new()
	world.environment = environment
	viewport.add_child(world)
	var camera := Camera3D.new()
	camera.fov = FOV_DEG
	camera.near = 0.05
	camera.far = 100.0
	viewport.add_child(camera)
	var cloud := SplatCloud.new()
	viewport.add_child(cloud)
	root.add_child(viewport)

	var files := []

	# 1. Isotropic white splat (Gaussian profile + camera maths) and sRGB mid-grey splat (linear light check).
	for stem: String in ["iso", "grey"]:
		camera.look_at_from_position(Vector3(0.0, 0.0, DIST_M), Vector3.ZERO, Vector3.UP)
		if not cloud.load_splats(work_dir.path_join(stem + ".splat")):
			return 1
		var name := stem + ".png"
		await _wait_and_save(viewport, cloud, 0, work_dir.path_join(name))
		files.append(name)

	# 2. Anisotropic splats turned 30 degrees: straight and oblique side (Z rotation), plus 90-degree side (X rotation).
	if not cloud.load_splats(work_dir.path_join("aniso_z30.splat")):
		return 1
	camera.look_at_from_position(Vector3(0.0, 0.0, DIST_M), Vector3.ZERO, Vector3.UP)
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("aniso_z30_straight.png"))
	files.append("aniso_z30_straight.png")
	var side_angle := deg_to_rad(60.0)
	camera.look_at_from_position(Vector3(DIST_M * sin(side_angle), 0.0, DIST_M * cos(side_angle)), Vector3.ZERO, Vector3.UP)
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("aniso_z30_side.png"))
	files.append("aniso_z30_side.png")

	if not cloud.load_splats(work_dir.path_join("aniso_x30.splat")):
		return 1
	camera.look_at_from_position(Vector3(DIST_M, 0.0, 0.0), Vector3.ZERO, Vector3.UP)
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("aniso_x30_side.png"))
	files.append("aniso_x30_side.png")

	# 3. Two overlapping splats: composited back-to-front from front, then re-sorted dynamically from behind.
	camera.look_at_from_position(Vector3(0.0, 0.0, DIST_M), Vector3.ZERO, Vector3.UP)
	if not cloud.load_splats(work_dir.path_join("overlap.splat")):
		return 1
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("overlap_front.png"))
	files.append("overlap_front.png")
	var gen_after_front := cloud.sort_generation
	camera.look_at_from_position(Vector3(0.0, 0.0, -DIST_M), Vector3.ZERO, Vector3.UP)
	await _wait_and_save(viewport, cloud, gen_after_front, work_dir.path_join("overlap_back.png"))
	files.append("overlap_back.png")
	var gen_after_back := cloud.sort_generation

	# 4. Depth test vs ordinary meshes: blue box in front hides the left half; green box behind shows through the right.
	var front_box := _unshaded_box(Vector3(2.5, 3.0, 0.1), Color(0.0, 0.0, 1.0), Vector3(-1.3, 0.0, 1.0))
	var back_box := _unshaded_box(Vector3(2.5, 3.0, 0.1), Color(0.0, 1.0, 0.0), Vector3(1.3, 0.0, -1.0))
	viewport.add_child(front_box)
	viewport.add_child(back_box)
	camera.look_at_from_position(Vector3(0.0, 0.0, DIST_M), Vector3.ZERO, Vector3.UP)
	if not cloud.load_splats(work_dir.path_join("occlude.splat")):
		return 1
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("occlude.png"))
	files.append("occlude.png")
	front_box.queue_free()
	back_box.queue_free()

	# 5. Degree-1 SH view-dependence: colour shifts between front and behind as predicted by the rotated SH.
	if not cloud.load_splats(work_dir.path_join("sh_view.splat")):
		return 1
	camera.look_at_from_position(Vector3(0.0, 0.0, DIST_M), Vector3.ZERO, Vector3.UP)
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("sh_front.png"))
	files.append("sh_front.png")
	camera.look_at_from_position(Vector3(0.0, 0.0, -DIST_M), Vector3.ZERO, Vector3.UP)
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("sh_back.png"))
	files.append("sh_back.png")

	# 6. 50,000 splats: loads, sorts on WorkerThreadPool and draws without an engine error.
	var t0 := Time.get_ticks_msec()
	camera.look_at_from_position(Vector3(0.0, 0.0, DIST_M), Vector3.ZERO, Vector3.UP)
	if not cloud.load_splats(work_dir.path_join("fifty_k.splat")):
		return 1
	await _wait_and_save(viewport, cloud, 0, work_dir.path_join("fifty_k.png"))
	files.append("fifty_k.png")
	var fifty_k_ms := Time.get_ticks_msec() - t0
	var fifty_k_count := cloud.splat_count
	var fifty_k_gen := cloud.sort_generation

	# 7. Real textured Poly Haven scan vs splats at 1280 x 720, mid-grey background, two views + close-up.
	var scan_info := {}
	if model_res != "" and scan_splat != "":
		viewport.size = SCAN_SIZE
		environment.background_color = Color(0.5, 0.5, 0.5)
		camera.fov = SCAN_FOV_DEG
		var built := _make_unshaded_model(model_res)
		var model_node: Node3D = built["scene"]
		var aabb: AABB = built["aabb"]
		viewport.add_child(model_node)
		var center := aabb.get_center()
		var radius := aabb.size.length() * 0.5
		var dist := radius / (0.82 * tan(deg_to_rad(SCAN_FOV_DEG * 0.5)))
		var view_poses := [
			[
				"scan_view1",
				center + Vector3(sin(deg_to_rad(35.0)) * cos(deg_to_rad(24.0)), sin(deg_to_rad(24.0)), cos(deg_to_rad(35.0)) * cos(deg_to_rad(24.0))) * dist,
				center,
			],
			[
				"scan_view2",
				center + Vector3(sin(deg_to_rad(210.0)) * cos(deg_to_rad(18.0)), sin(deg_to_rad(18.0)), cos(deg_to_rad(210.0)) * cos(deg_to_rad(18.0))) * dist,
				center,
			],
		]

		# Render unshaded textured mesh first.
		cloud.visible = false
		model_node.visible = true
		for pose: Array in view_poses:
			camera.look_at_from_position(pose[1], pose[2], Vector3.UP)
			for _i in 3:
				await RenderingServer.frame_post_draw
			var fname: String = pose[0] + "_mesh.png"
			viewport.get_texture().get_image().save_png(work_dir.path_join(fname))
			files.append(fname)

		# Render splats from the exact same cameras, plus one close-up where individual splats are just visible.
		model_node.visible = false
		cloud.visible = true
		if not cloud.load_splats(scan_splat):
			return 1
		var sort_times: Array[float] = []
		var prev_gen := 0
		for pose: Array in view_poses:
			camera.look_at_from_position(pose[1], pose[2], Vector3.UP)
			var fname: String = pose[0] + "_splats.png"
			await _wait_and_save(viewport, cloud, prev_gen, work_dir.path_join(fname))
			prev_gen = cloud.sort_generation
			sort_times.append(cloud.last_sort_ms)
			files.append(fname)

		var close_target := center + Vector3(0.0, aabb.size.y * 0.36, aabb.size.z * 0.35)
		var close_dir := Vector3(0.45, 0.28, 0.85).normalized()
		camera.look_at_from_position(close_target + close_dir * (radius * 0.78), close_target, Vector3.UP)
		await _wait_and_save(viewport, cloud, prev_gen, work_dir.path_join("scan_closeup.png"))
		sort_times.append(cloud.last_sort_ms)
		files.append("scan_closeup.png")
		model_node.queue_free()
		scan_info = {
			"model": model_res,
			"count": cloud.splat_count,
			"sort_ms": sort_times,
			"processor": OS.get_processor_name(),
			"size": [SCAN_SIZE.x, SCAN_SIZE.y],
		}

	print("BUILD SPLATS " + JSON.stringify({
		"files": files,
		"size": SIZE,
		"fov_deg": FOV_DEG,
		"dist_m": DIST_M,
		"overlap_generations": [gen_after_front, gen_after_back],
		"fifty_k_count": fifty_k_count,
		"fifty_k_sort_generation": fifty_k_gen,
		"fifty_k_ms": fifty_k_ms,
		"scan": scan_info,
	}))
	viewport.queue_free()
	return 0
