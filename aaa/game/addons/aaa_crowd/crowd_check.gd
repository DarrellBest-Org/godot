extends SceneTree
## Verification harness for aaa_crowd (G20, step 1), run by aaa/tests/test_crowd.py:
##   godot --headless --path game --script res://addons/aaa_crowd/crowd_check.gd [-- bad_vertices|bad_texture]
##   godot --path game --script res://addons/aaa_crowd/crowd_check.gd -- render <out_dir>
##   godot --path game --script res://addons/aaa_crowd/crowd_check.gd -- plaza <out_dir>

const VatBake := preload("res://addons/aaa_crowd/vat_bake.gd")
const CrowdSim := preload("res://addons/aaa_crowd/crowd_sim.gd")
const Crowd := preload("res://addons/aaa_crowd/crowd.gd")
const VAT_SHADER := preload("res://addons/aaa_crowd/crowd_vat.gdshader")

const JOINT_Y := 0.5
const SWING_ROOT_AMP := 0.3
const SWING_UPPER_AMP := 0.8
const BAKE_FPS := 30.0
const WALK_STRIDE_SPEED := 1.4


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var args := OS.get_cmdline_user_args()
	if not args.is_empty():
		match args[0]:
			"bad_vertices":
				_check_bad_limit(10, VatBake.DEFAULT_MAX_TEXTURE_SIZE)
				return
			"bad_texture":
				_check_bad_limit(VatBake.DEFAULT_MAX_VERTICES, 16)
				return
			"render":
				quit(await _check_render(args[1]))
				return
			"plaza":
				quit(await _check_plaza(args[1]))
				return
			"doors":
				var door_rep := _check_doors()
				print("BUILD CROWDDOORS %s" % JSON.stringify(door_rep))
				quit(0)
				return
	var report := {
		"vat": _check_vat(),
		"sim": _check_sim(),
		"async": _check_async_and_timing(),
		"drop_queued": _check_drop_while_queued(),
		"order_max_err_mm": _check_order_independence(),
		"crowd": _check_crowd_node(),
	}
	print("BUILD CROWD %s" % JSON.stringify(report))
	quit(0)


# --- 1. Two-surface, two-bone skinned strip fixture -------------------------------------------------------------


func _build_strip_rig(two_surface: bool = true) -> Dictionary:
	var holder := Node3D.new()
	var skeleton := Skeleton3D.new()
	skeleton.name = "Skeleton3D"
	var b0 := skeleton.add_bone("root")
	skeleton.set_bone_rest(b0, Transform3D.IDENTITY)
	var b1 := skeleton.add_bone("upper")
	skeleton.set_bone_parent(b1, b0)
	skeleton.set_bone_rest(b1, Transform3D(Basis.IDENTITY, Vector3(0.0, JOINT_Y, 0.0)))
	holder.add_child(skeleton)

	var mesh := ArrayMesh.new()
	var surf_verts: Array[PackedVector3Array] = []
	var surf_weights: Array[PackedFloat32Array] = []
	var bands: Array = [[0, 4, Color(0.85, 0.15, 0.15), 0.6, 0.1, true], [4, 8, Color(0.15, 0.35, 0.90), 0.35, 0.2, false]] if two_surface else [[0, 8, Color.WHITE, 1.0, 0.0, false]]

	var tex_img := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	tex_img.fill(Color.WHITE)
	var alb_tex := ImageTexture.create_from_image(tex_img)
	var nrm_img := Image.create_empty(4, 4, false, Image.FORMAT_RGBA8)
	nrm_img.fill(Color(0.5, 0.5, 1.0, 1.0))
	var nrm_tex := ImageTexture.create_from_image(nrm_img)

	for band in bands:
		var r0: int = band[0]
		var r1: int = band[1]
		var verts := PackedVector3Array()
		var norms := PackedVector3Array()
		var uvs := PackedVector2Array()
		var bones := PackedInt32Array()
		var weights := PackedFloat32Array()
		var indices := PackedInt32Array()
		var rows := r1 - r0 + 1
		for ri in rows:
			var y := float(r0 + ri) / 8.0
			var w1 := clampf((y - 0.25) / 0.5, 0.0, 1.0)
			for c in 2:
				verts.append(Vector3(-0.1 if c == 0 else 0.1, y, 0.0))
				norms.append(Vector3.BACK)
				uvs.append(Vector2(float(c), y))
				bones.append_array(PackedInt32Array([0, 1, 0, 0]))
				weights.append_array(PackedFloat32Array([1.0 - w1, w1, 0.0, 0.0]))
		for ri in rows - 1:
			var a := ri * 2
			indices.append_array(PackedInt32Array([a, a + 2, a + 3, a, a + 3, a + 1]))
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = verts
		arrays[Mesh.ARRAY_NORMAL] = norms
		arrays[Mesh.ARRAY_TEX_UV] = uvs
		arrays[Mesh.ARRAY_BONES] = bones
		arrays[Mesh.ARRAY_WEIGHTS] = weights
		arrays[Mesh.ARRAY_INDEX] = indices
		var s_idx := mesh.get_surface_count()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		var mat := StandardMaterial3D.new()
		mat.albedo_color = band[2]
		mat.roughness = band[3]
		mat.metallic = band[4]
		if band[5]:
			mat.albedo_texture = alb_tex
			mat.normal_enabled = true
			mat.normal_texture = nrm_tex
			mat.normal_scale = 0.75
		mesh.surface_set_material(s_idx, mat)
		surf_verts.append(verts)
		surf_weights.append(weights)

	var mesh_inst := MeshInstance3D.new()
	mesh_inst.mesh = mesh
	mesh_inst.skin = skeleton.create_skin_from_rest_transforms()
	skeleton.add_child(mesh_inst)

	var player := AnimationPlayer.new()
	var lib := AnimationLibrary.new()
	var swing := Animation.new()
	swing.length = 1.0
	swing.loop_mode = Animation.LOOP_LINEAR
	for bone_spec: Array in [["Skeleton3D:root", Vector3.BACK, SWING_ROOT_AMP], ["Skeleton3D:upper", Vector3.RIGHT, SWING_UPPER_AMP]]:
		var tr := swing.add_track(Animation.TYPE_ROTATION_3D)
		swing.track_set_path(tr, NodePath(bone_spec[0]))
		swing.track_set_interpolation_type(tr, Animation.INTERPOLATION_LINEAR)
		for k: Array in [[0.0, 0.0], [0.25, 1.0], [0.5, 0.0], [0.75, -1.0], [1.0, 0.0]]:
			swing.rotation_track_insert_key(tr, k[0], Quaternion(bone_spec[1], k[1] * float(bone_spec[2])))
	lib.add_animation(&"swing", swing)
	var bend := Animation.new()
	bend.length = 0.5
	bend.loop_mode = Animation.LOOP_NONE
	var tb := bend.add_track(Animation.TYPE_ROTATION_3D)
	bend.track_set_path(tb, NodePath("Skeleton3D:upper"))
	bend.track_set_interpolation_type(tb, Animation.INTERPOLATION_LINEAR)
	bend.rotation_track_insert_key(tb, 0.0, Quaternion.IDENTITY)
	bend.rotation_track_insert_key(tb, 0.5, Quaternion(Vector3.BACK, 1.0))
	lib.add_animation(&"bend", bend)
	player.add_animation_library(&"", lib)
	holder.add_child(player)
	root.add_child(holder)
	return {"holder": holder, "skeleton": skeleton, "mesh": mesh_inst, "player": player, "surf_verts": surf_verts, "surf_weights": surf_weights}


## Independent analytical two-bone forward kinematics and LBS (no Skeleton3D or AaaVatBake).
static func _analytic_swing(rest_p: Vector3, w0: float, w1: float, t: float) -> Dictionary:
	var u := fposmod(t, 1.0)
	var wave := u / 0.25 if u < 0.25 else (1.0 - (u - 0.25) / 0.25 if u < 0.5 else (-(u - 0.5) / 0.25 if u < 0.75 else -(1.0 - (u - 0.75) / 0.25)))
	var r0 := Basis(Vector3.BACK, wave * SWING_ROOT_AMP)
	var r1 := r0 * Basis(Vector3.RIGHT, wave * SWING_UPPER_AMP)
	var p1 := r0 * Vector3(0.0, JOINT_Y, 0.0) + r1 * (rest_p - Vector3(0.0, JOINT_Y, 0.0))
	return {"position": (r0 * rest_p) * w0 + p1 * w1, "normal": (r0 * Vector3.BACK * w0 + r1 * Vector3.BACK * w1).normalized()}


func _check_vat() -> Dictionary:
	var rig := _build_strip_rig(true)
	var skeleton: Skeleton3D = rig["skeleton"]
	var player: AnimationPlayer = rig["player"]
	var surf_verts: Array[PackedVector3Array] = rig["surf_verts"]
	var surf_weights: Array[PackedFloat32Array] = rig["surf_weights"]
	var vat_a: VatBake = VatBake.bake(rig["mesh"], skeleton, player, BAKE_FPS, PackedStringArray(["swing", "bend"]), {"swing": 1.4, "bend": 0.0})
	var vat_b: VatBake = VatBake.bake(rig["mesh"], skeleton, player, BAKE_FPS, PackedStringArray(["swing", "bend"]), {"swing": 1.4, "bend": 0.0})
	var swing_frames: int = vat_a.clips[0]["frame_count"]

	var inv_r0 := skeleton.get_bone_global_rest(0).affine_inverse()
	var inv_r1 := skeleton.get_bone_global_rest(1).affine_inverse()
	var sample_frames: Array[int] = [0, 3, 6, 9, 12, 15, 18, 21, 24, 27]
	var max_surf_err: Array[float] = [0.0, 0.0]
	var max_skel := 0.0
	var max_nrm := 0.0
	for f in sample_frames:
		var t := float(f) / float(swing_frames)
		skeleton.reset_bone_poses()
		player.assigned_animation = "swing"
		player.seek(t, true, true)
		var m0 := skeleton.get_bone_global_pose(0) * inv_r0
		var m1 := skeleton.get_bone_global_pose(1) * inv_r1
		for surf in 2:
			var verts := surf_verts[surf]
			var weights := surf_weights[surf]
			for v in verts.size():
				var w0 := weights[v * 4]
				var w1 := weights[v * 4 + 1]
				var s := vat_a.sample_surface_vertex(surf, v, 0, t)
				var ref := _analytic_swing(verts[v], w0, w1, t)
				max_surf_err[surf] = maxf(max_surf_err[surf], (s["position"] as Vector3).distance_to(ref["position"]))
				max_skel = maxf(max_skel, (s["position"] as Vector3).distance_to((m0 * verts[v]) * w0 + (m1 * verts[v]) * w1))
				max_nrm = maxf(max_nrm, (s["normal"] as Vector3).distance_to(ref["normal"]))

	var interior_sum := 0.0
	var seam_step := 0.0
	var seam_interp := 0.0
	for f in swing_frames - 1:
		var step_max := 0.0
		for v in vat_a.vertex_count:
			var pa := vat_a.positions.get_pixel(v, f)
			var pb := vat_a.positions.get_pixel(v, f + 1)
			step_max = maxf(step_max, Vector3(pa.r - pb.r, pa.g - pb.g, pa.b - pb.b).length())
		interior_sum += step_max
	for v in vat_a.vertex_count:
		var pl := vat_a.positions.get_pixel(v, swing_frames - 1)
		var pf := vat_a.positions.get_pixel(v, 0)
		seam_step = maxf(seam_step, Vector3(pl.r - pf.r, pl.g - pf.g, pl.b - pf.b).length())
		var p0: Vector3 = vat_a.sample_vertex(v, 0, 0.0)["position"]
		seam_interp = maxf(seam_interp, maxf(p0.distance_to(vat_a.sample_vertex(v, 0, 0.9999)["position"]),
				p0.distance_to(vat_a.sample_vertex(v, 0, 0.0001)["position"])))

	# Verify AaaCrowd assigns per-surface materials with individual vertex offsets and BaseMaterial3D carryover.
	var probe_crowd := Crowd.new()
	root.add_child(probe_crowd)
	probe_crowd.add_body_type((rig["mesh"] as MeshInstance3D).mesh, vat_a)
	var mats := probe_crowd.body_materials(0)
	var m0_tint: Color = mats[0].get_shader_parameter(&"albedo_tint")
	var m1_tint: Color = mats[1].get_shader_parameter(&"albedo_tint")
	var mat_check := {
		"surface_materials": mats.size(),
		"offsets": [mats[0].get_shader_parameter(&"vat_vertex_offset"), mats[1].get_shader_parameter(&"vat_vertex_offset")],
		"m0_tint": [m0_tint.r, m0_tint.g, m0_tint.b],
		"m1_tint": [m1_tint.r, m1_tint.g, m1_tint.b],
		"m0_roughness": mats[0].get_shader_parameter(&"roughness"),
		"m1_roughness": mats[1].get_shader_parameter(&"roughness"),
		"m0_metallic": mats[0].get_shader_parameter(&"metallic"),
		"m1_metallic": mats[1].get_shader_parameter(&"metallic"),
		"m0_has_albedo_tex": mats[0].get_shader_parameter(&"albedo_texture") != null,
		"m0_normal_map": mats[0].get_shader_parameter(&"use_normal_map") == true and mats[0].get_shader_parameter(&"normal_texture") != null,
		"m1_normal_map": mats[1].get_shader_parameter(&"use_normal_map") == true,
	}
	probe_crowd.free()

	var out := {
		"vertex_count": vat_a.vertex_count, "surface_offsets": Array(vat_a.surface_offsets),
		"frame_count": vat_a.frame_count, "clip_count": vat_a.clips.size(),
		"format_half": vat_a.positions.get_format() == Image.FORMAT_RGBAH and vat_a.normals.get_format() == Image.FORMAT_RGBAH,
		"frames_checked": sample_frames.size(),
		"max_pos_err_surf0_mm": max_surf_err[0] * 1000.0,
		"max_pos_err_surf1_mm": max_surf_err[1] * 1000.0,
		"max_pos_err_skel_mm": max_skel * 1000.0, "max_nrm_err": max_nrm,
		"seam_step_m": seam_step, "mean_interior_step_m": interior_sum / float(swing_frames - 1),
		"seam_interp_err_mm": seam_interp * 1000.0, "hash_a": _vat_hash(vat_a), "hash_b": _vat_hash(vat_b),
		"err_vertices": VatBake.check_limits(20000, 30, 1, 16384, 4096),
		"err_texture": VatBake.check_limits(2048, 5000, 1, 16384, 4096),
		"materials": mat_check,
	}
	(rig["holder"] as Node).free()
	return out


func _check_bad_limit(max_verts: int, max_tex: int) -> void:
	var rig := _build_strip_rig(true)
	var vat: VatBake = VatBake.bake(rig["mesh"], rig["skeleton"], rig["player"], BAKE_FPS, PackedStringArray(["swing", "bend"]), {}, max_verts, max_tex)
	(rig["holder"] as Node).free()
	quit(0 if vat == null else 2)


static func _vat_hash(vat: VatBake) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	ctx.update(vat.positions.get_data())
	ctx.update(vat.normals.get_data())
	ctx.update(JSON.stringify(vat.clips).to_utf8_buffer())
	return ctx.finish().hex_encode()


# --- 2. 1,000-agent crossing, WorkerThreadPool equivalence & main-thread frame timing ---------------------------


func _make_crossing_sim(seed_value: int) -> Dictionary:
	var sim := CrowdSim.new(seed_value)
	sim.add_circle_obstacle(Vector2(0.0, -5.0), 1.2)
	sim.add_circle_obstacle(Vector2(0.0, 5.0), 1.2)
	sim.add_segment_obstacle(Vector2(-1.5, -0.8), Vector2(1.5, -0.8), 0.15)
	sim.add_segment_obstacle(Vector2(0.0, 10.5), Vector2(0.0, 13.0), 0.15)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_value * 31 + 7
	var starts := PackedVector2Array()
	for stream in 2:
		var side := -1.0 if stream == 0 else 1.0
		var goal_x := 26.0 if stream == 0 else -26.0
		for idx in 500:
			var p := Vector2(side * (4.0 + float(idx % 20) * 1.05 + rng.randf_range(-0.12, 0.12)),
					-13.2 + float(idx / 20) * 1.1 + rng.randf_range(-0.12, 0.12))
			sim.add_agent(p, Vector2(goal_x, p.y), rng.randf_range(1.2, 1.6), 0.3, idx % 2, rng.randf_range(0.92, 1.08))
			starts.append(p)
	return {"sim": sim, "starts": starts}


func _check_sim() -> Dictionary:
	const STEPS := 600
	var built := _make_crossing_sim(42)
	var sim: CrowdSim = built["sim"]
	var starts: PackedVector2Array = built["starts"]
	var n := sim.count
	var overlap_steps := 0
	var obs_pens := 0
	var nans := 0
	var max_stride_err := 0.0
	var g_dist := PackedFloat32Array()
	var p_cyc := PackedFloat32Array()
	g_dist.resize(n)
	p_cyc.resize(n)
	var step_ms := PackedFloat64Array()
	step_ms.resize(STEPS)

	for s in STEPS:
		var prev := sim.positions.duplicate()
		var t0 := Time.get_ticks_usec()
		sim.step()
		step_ms[s] = float(Time.get_ticks_usec() - t0) * 0.001
		var grid := {}
		var inv := 1.0 / 0.7
		for i in n:
			var p := sim.positions[i]
			var v := sim.velocities[i]
			var asp := sim.anim_speeds[i]
			if not (is_finite(p.x) and is_finite(p.y) and is_finite(v.x) and is_finite(v.y) and is_finite(sim.headings[i]) and is_finite(sim.phases[i]) and is_finite(asp)):
				nans += 1
				continue
			var d := p.distance_to(prev[i])
			var gs := d / sim.fixed_dt
			g_dist[i] += d
			p_cyc[i] += sim.fixed_dt * asp / sim.clip_durations[0]
			if gs > 0.2:
				max_stride_err = maxf(max_stride_err, absf(asp * sim.clip_stride_speeds[0] - gs) / gs)
			obs_pens += int(_penetrates_obstacle(p, sim.radii[i], sim))
			var k := Vector2i(floori(p.x * inv), floori(p.y * inv))
			if not grid.has(k):
				grid[k] = []
			(grid[k] as Array).append(i)
		for i in n:
			overlap_steps += int(_has_overlap_5cm(i, sim, grid, inv))

	var min_prog := INF
	var worst_id := 0
	var sum_prog := 0.0
	var pos_prog := 0
	var max_int_err := 0.0
	for i in n:
		var prog := starts[i].distance_to(sim.goals[i]) - sim.positions[i].distance_to(sim.goals[i])
		if prog < min_prog:
			min_prog = prog
			worst_id = i
		sum_prog += prog
		pos_prog += int(prog > 0.0)
		if g_dist[i] > 0.5:
			max_int_err = maxf(max_int_err, absf(p_cyc[i] * sim.clip_stride_speeds[0] * sim.clip_durations[0] - g_dist[i]) / g_dist[i])
	# Where the streams meet a few are carried backwards for a while; nobody may be held there for good. So run on.
	var hash_a := sim.state_hash()
	for _s in 1200:
		sim.step()
	var held: Array = []
	for i in n:
		var whole := starts[i].distance_to(sim.goals[i])
		if sim.positions[i].distance_to(sim.goals[i]) > 0.25 * whole:
			held.append([i, snappedf(sim.positions[i].x, 0.01), snappedf(sim.positions[i].y, 0.01)])
	var sim_b: CrowdSim = _make_crossing_sim(42)["sim"]
	for _s in STEPS:
		sim_b.step()
	var sim_other: CrowdSim = _make_crossing_sim(99)["sim"]
	for _s in 30:
		sim_other.step()
	var stats_ms := _timing_summary(step_ms)
	return {
		"agents": n, "steps": STEPS, "overlap_5cm_steps": overlap_steps, "overlap_5cm_fraction": float(overlap_steps) / float(n * STEPS),
		"obstacle_penetrations": obs_pens, "nan_count": nans, "min_progress_m": min_prog, "mean_progress_m": sum_prog / float(n),
		"worst_agent": [worst_id, starts[worst_id].x, starts[worst_id].y, sim.positions[worst_id].x, sim.positions[worst_id].y],
		"positive_progress": pos_prog, "max_stride_rel_err": max_stride_err, "max_integrated_stride_err": max_int_err,
		"steps_later": STEPS + 1200, "held": held, "hash_a": hash_a, "hash_b": sim_b.state_hash(), "hash_other": sim_other.state_hash(),
		"step_ms_mean": stats_ms["mean"], "step_ms_p95": stats_ms["p95"], "step_ms_max": stats_ms["max"],
	}


func _check_async_and_timing() -> Dictionary:
	# 1. Exact state_hash equivalence between direct synchronous step() and WorkerThreadPool async stepping.
	const EQ_STEPS := 60
	var sim_sync: CrowdSim = _make_crossing_sim(77)["sim"]
	var sim_async: CrowdSim = _make_crossing_sim(77)["sim"]
	for s in EQ_STEPS:
		sim_sync.step()
		sim_async.start_step_async()
		if s == 20:
			# Verify an external mutation waits cleanly for the in-flight worker step before modifying state.
			sim_sync.set_goal(0, Vector2(30.0, 4.0))
			sim_async.set_goal(0, Vector2(30.0, 4.0))
		else:
			sim_async.wait_for_step()
	var sync_hash := sim_sync.state_hash()
	var async_hash := sim_async.state_hash()

	# 2. Machine-independent interpolation check on a small crowd with explicit worker wait and fixed half-step.
	var rig := _build_strip_rig(false)
	var vat: VatBake = VatBake.bake(rig["mesh"], rig["skeleton"], rig["player"], BAKE_FPS, PackedStringArray(["swing"]), {"swing": 1.4})
	var strip_mesh: Mesh = (rig["mesh"] as MeshInstance3D).mesh
	(rig["holder"] as Node).free()

	var interp_mid_ok := false
	var small := Crowd.new()
	small.auto_step = false
	small.use_distance_lod = false
	small.threaded = true
	root.add_child(small)
	small.add_body_type(strip_mesh, vat)
	small.sim.configure_clips(vat.clips)
	for i in 4:
		small.sim.add_agent(Vector2(float(i) * 2.0, 0.0), Vector2(float(i) * 2.0, 20.0), 1.4)
	for _w in 5:
		small.sim.step()
	small.sync_multimeshes()
	# Queue one async step, wait deterministically for it to finish, then drive half a fixed step by hand.
	small.advance(small.sim.fixed_dt)
	while small.sim.is_step_running() and not small.sim.is_step_done():
		OS.delay_usec(100)
	small.advance(small.sim.fixed_dt * 0.5)
	var sp0 := small.sim.prev_positions[0]
	var sp1 := small.sim.positions[0]
	if sp0.distance_to(sp1) > 0.01:
		var sbuf := small.body_multimesh(0).buffer
		var sdrawn := Vector2(sbuf[3], sbuf[11])
		var sd0 := sdrawn.distance_to(sp0)
		var sd1 := sdrawn.distance_to(sp1)
		if sd0 > 1e-4 and sd1 > 1e-4 and absf((sd0 + sd1) - sp0.distance_to(sp1)) < 1e-3:
			interp_mid_ok = true
	small.sim.wait_for_step()
	small.free()

	# 3. Main-thread frame time for 1,000 agents (60 frames at 60 Hz): synchronous vs WorkerThreadPool async.
	var results := {}
	for mode: String in ["sync", "async"]:
		var crowd := Crowd.new()
		crowd.auto_step = false
		crowd.use_distance_lod = false
		crowd.threaded = (mode == "async")
		root.add_child(crowd)
		crowd.add_body_type(strip_mesh, vat)
		crowd.add_body_type(strip_mesh, vat)
		crowd.sim = _make_crossing_sim(42)["sim"]
		crowd.sim.configure_clips(vat.clips)
		# Warm up 10 steps so agents are at full crossing density.
		for _w in 10:
			crowd.sim.step()
		crowd.sync_multimeshes()
		const FRAMES := 60
		var frame_ms := PackedFloat64Array()
		frame_ms.resize(FRAMES)
		var start_steps := crowd.sim.step_index
		for f in FRAMES:
			var t0 := Time.get_ticks_usec()
			crowd.advance(1.0 / 60.0)
			var elapsed_us := Time.get_ticks_usec() - t0
			frame_ms[f] = float(elapsed_us) * 0.001
			if mode == "async" and elapsed_us < 16667:
				OS.delay_usec(16667 - elapsed_us)
		crowd.sim.wait_for_step()
		var summary := _timing_summary(frame_ms)
		summary["steps_completed"] = crowd.sim.step_index - start_steps
		results[mode] = summary
		crowd.free()

	return {
		"sync_hash": sync_hash,
		"async_hash": async_hash,
		"interp_mid_ok": interp_mid_ok,
		"sync_main": results["sync"],
		"async_main": results["async"],
	}


## Verifies dropping AaaCrowdSim while a worker step is queued or running neither errors nor leaks.
func _check_drop_while_queued() -> Dictionary:
	var base_mem := 0
	for r in 20:
		var sim := CrowdSim.new(r + 1)
		for i in 400:
			sim.add_agent(Vector2(float(i % 20), float(i / 20)), Vector2(20.0 - float(i % 20), 20.0 - float(i / 20)))
		sim.start_step_async()
		if r % 2 == 0:
			OS.delay_usec(500)
		sim = null
		if r == 4:
			base_mem = OS.get_static_memory_usage()
	var end_mem := OS.get_static_memory_usage()
	return {"rounds": 20, "mem_delta_mb": float(end_mem - base_mem) / 1048576.0}


static func _timing_summary(samples: PackedFloat64Array) -> Dictionary:
	var arr := Array(samples)
	arr.sort()
	var total := 0.0
	for v: float in arr:
		total += v
	return {
		"mean": total / float(arr.size()),
		"p95": arr[int(arr.size() * 0.95)],
		"max": arr[arr.size() - 1],
	}


static func _has_overlap_5cm(i: int, sim: CrowdSim, grid: Dictionary, inv: float) -> bool:
	var pi := sim.positions[i]
	var ri := sim.radii[i]
	var cx := floori(pi.x * inv)
	var cz := floori(pi.y * inv)
	for dz in range(-1, 2):
		for dx in range(-1, 2):
			var cell: Variant = grid.get(Vector2i(cx + dx, cz + dz))
			if cell == null:
				continue
			for j: int in cell:
				if j != i and pi.distance_squared_to(sim.positions[j]) < pow(ri + sim.radii[j] - 0.05, 2.0):
					return true
	return false


static func _penetrates_obstacle(p: Vector2, r: float, sim: CrowdSim) -> bool:
	for c in sim.circle_centers.size():
		if p.distance_to(sim.circle_centers[c]) < r + sim.circle_radii[c] - 0.001:
			return true
	for s in sim.segment_starts.size():
		var a := sim.segment_starts[s]
		var ab := sim.segment_ends[s] - a
		var t := clampf((p - a).dot(ab) / maxf(ab.length_squared(), 1e-10), 0.0, 1.0)
		if p.distance_to(a + ab * t) < r + sim.segment_radii[s] - 0.001:
			return true
	return false


func _check_order_independence() -> float:
	var specs: Array[Array] = []
	var rng := RandomNumberGenerator.new()
	rng.seed = 123
	for i in 40:
		var side := -1.0 if i < 20 else 1.0
		var z := -3.0 + float((i % 20) / 5) * 1.5
		specs.append([Vector2(side * (2.0 + float(i % 5) * 0.9), z), Vector2(-side * 10.0, z), rng.randf_range(1.2, 1.6), rng.randf()])
	var fwd := CrowdSim.new(1)
	var rev := CrowdSim.new(1)
	for s in specs:
		fwd.add_agent(s[0], s[1], s[2], 0.3, 0, 1.0, Color.WHITE, 0.0, 0, s[3])
	for i in range(specs.size() - 1, -1, -1):
		var s := specs[i]
		rev.add_agent(s[0], s[1], s[2], 0.3, 0, 1.0, Color.WHITE, 0.0, 0, s[3])
	for _k in 20:
		fwd.step()
		rev.step()
	var err := 0.0
	for i in specs.size():
		err = maxf(err, fwd.positions[i].distance_to(rev.positions[specs.size() - 1 - i]))
	return err * 1000.0


# --- 3. AaaCrowd MultiMesh, distance LOD and handover checks ----------------------------------------------------


static func _inst_world(crowd: Crowd, b: PackedFloat32Array) -> Transform3D:
	return crowd.global_transform * Transform3D(
		Basis(Vector3(b[0], b[4], b[8]), Vector3(b[1], b[5], b[9]), Vector3(b[2], b[6], b[10])),
		Vector3(b[3], b[7], b[11]),
	)


func _check_crowd_node() -> Dictionary:
	var rig := _build_strip_rig(true)
	var vat: VatBake = VatBake.bake(rig["mesh"], rig["skeleton"], rig["player"], BAKE_FPS, PackedStringArray(["swing", "bend"]), {"swing": 1.4, "bend": 0.0})
	var strip_mesh: Mesh = (rig["mesh"] as MeshInstance3D).mesh
	(rig["holder"] as Node).free()

	var crowd := Crowd.new()
	crowd.auto_step = false
	crowd.threaded = false
	crowd.position = Vector3(3.0, 0.5, -2.0)
	crowd.rotation = Vector3(0.0, 0.4, 0.0)
	root.add_child(crowd)
	crowd.add_body_type(strip_mesh, vat)
	crowd.add_body_type(strip_mesh, vat)
	crowd.sim.configure_clips(vat.clips)
	for i in 12:
		crowd.sim.add_agent(Vector2(float(i) * 1.1, 0.0), Vector2(float(i) * 1.1, 15.0), 1.4, 0.3, i % 2,
				0.88 + 0.02 * i, Color(0.3 + 0.05 * i, 0.6, 0.9 - 0.04 * i, 1.0))
	crowd.advance(crowd.sim.fixed_dt * 10.0, crowd.global_position)
	var b0 := crowd.body_multimesh(0).buffer
	var pre_xf := _inst_world(crowd, b0)
	var actor := Node3D.new()
	root.add_child(actor)
	crowd.hand_over(0, actor)
	var vis_during: int = crowd.stats()["visible"]
	var ho_pos := actor.global_position.distance_to(pre_xf.origin) * 1000.0
	var ho_hdg := absf(wrapf(atan2(actor.global_basis.z.x, actor.global_basis.z.z) - atan2(pre_xf.basis.z.x, pre_xf.basis.z.z), -PI, PI))

	actor.global_position = pre_xf.origin + Vector3(2.4, 0.15, -1.7)
	actor.global_basis = Basis(Vector3.UP, 1.23)
	crowd.advance(crowd.sim.fixed_dt * 4.0, crowd.global_position)
	crowd.take_back(0)
	var vis_after: int = crowd.stats()["visible"]
	var post_xf := _inst_world(crowd, crowd.body_multimesh(0).buffer)
	var tb_pos := post_xf.origin.distance_to(actor.global_position) * 1000.0
	var tb_hdg := absf(wrapf(atan2(post_xf.basis.z.x, post_xf.basis.z.z) - atan2(actor.global_basis.z.x, actor.global_basis.z.z), -PI, PI))

	var lod := Crowd.new()
	lod.auto_step = false
	lod.threaded = false
	root.add_child(lod)
	lod.add_body_type(strip_mesh, vat)
	lod.sim.configure_clips(vat.clips)
	for x: float in [10.0, 50.0, 100.0]:
		lod.sim.add_agent(Vector2(x, 0.0), Vector2(x, 60.0), 1.4)
	for _w in 25:
		lod.sim.step()
	lod.sync_multimeshes(Vector3.ZERO)
	var refreshed := 0
	var lod_last := {}
	for _t in 8:
		lod.sim.step()
		lod_last = lod.sync_multimeshes(Vector3.ZERO)
		refreshed += int(lod_last["refreshed"])
	var lb := lod.body_multimesh(0).buffer
	var out := {
		"body0_visible": crowd.body_multimesh(0).visible_instance_count, "body1_visible": crowd.body_multimesh(1).visible_instance_count,
		"inst0_height": b0[5], "inst0_tint": [b0[12], b0[13], b0[14]], "visible_during_handover": vis_during, "visible_after_takeback": vis_after,
		"handover_pos_err_mm": ho_pos, "handover_heading_err_rad": ho_hdg, "takeback_pos_err_mm": tb_pos, "takeback_heading_err_rad": tb_hdg,
		"lod_visible": lod_last["visible"], "lod_slowed": lod_last["slowed"], "lod_hidden": lod_last["hidden"],
		"lod_total_refreshed_8ticks": refreshed, "lod_speed_ratio": lb[Crowd.STRIDE + 18] / maxf(lb[18], 1e-5),
	}
	actor.free()
	crowd.free()
	lod.free()
	return out


# --- 4. Rendered VAT shader & two-surface check -----------------------------------------------------------------


func _check_render(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var rig1 := _build_strip_rig(false)
	var vat1: VatBake = VatBake.bake(rig1["mesh"], rig1["skeleton"], rig1["player"], BAKE_FPS, PackedStringArray(["swing", "bend"]), {"swing": 1.4, "bend": 0.0})
	var mesh1: Mesh = (rig1["mesh"] as MeshInstance3D).mesh
	(rig1["holder"] as Node).free()

	var rig2 := _build_strip_rig(true)
	var vat2: VatBake = VatBake.bake(rig2["mesh"], rig2["skeleton"], rig2["player"], BAKE_FPS, PackedStringArray(["swing", "bend"]), {"swing": 1.4, "bend": 0.0})
	var mesh2: Mesh = (rig2["mesh"] as MeshInstance3D).mesh
	(rig2["holder"] as Node).free()

	var vp := SubViewport.new()
	vp.size = Vector2i(128, 128)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color.BLACK
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	vp.add_child(world)
	var light := DirectionalLight3D.new()
	light.light_energy = 0.45
	vp.add_child(light)
	var cam := Camera3D.new()
	cam.projection = Camera3D.PROJECTION_ORTHOGONAL
	cam.size = 2.4
	cam.position = Vector3(0.0, 0.5, 3.0)
	vp.add_child(cam)

	var mat := ShaderMaterial.new()
	mat.shader = VAT_SHADER
	mat.set_shader_parameter(&"roughness", 1.0)
	mat.set_shader_parameter(&"specular", 0.0)
	vat1.apply(mat)
	var multi := MultiMesh.new()
	multi.transform_format = MultiMesh.TRANSFORM_3D
	multi.use_colors = true
	multi.use_custom_data = true
	multi.mesh = mesh1
	multi.instance_count = 1
	var inst := MultiMeshInstance3D.new()
	inst.multimesh = multi
	inst.material_override = mat
	vp.add_child(inst)
	root.add_child(vp)

	var shots: Array[Array] = [
		["rest", Transform3D.IDENTITY, VatBake.pack_custom(0, 0.0, 1.0, 0, 0.0)],
		["swing_peak", Transform3D.IDENTITY, VatBake.pack_custom(0, 0.25, 1.0, 0, 0.0)],
		["seam_before", Transform3D.IDENTITY, VatBake.pack_custom(0, 0.9995, 1.0, 0, 0.0)],
		["seam_after", Transform3D.IDENTITY, VatBake.pack_custom(0, 0.0005, 1.0, 0, 0.0)],
		["bend_end", Transform3D.IDENTITY, VatBake.pack_custom(1, 1.0, 1.0, 0, 0.0)],
		["crossfade", Transform3D.IDENTITY, VatBake.pack_custom(0, 0.25, 1.0, 1, 0.5)],
		["non_uniform_rot", Transform3D(Basis(Vector3.UP, 0.5).scaled_local(Vector3(1.0, 2.5, 1.0)), Vector3(0.0, -0.6, 0.0)), VatBake.pack_custom(0, 0.25, 1.0, 0, 0.0)],
		["uniform_rot", Transform3D(Basis(Vector3.UP, 0.5), Vector3.ZERO), VatBake.pack_custom(0, 0.25, 1.0, 0, 0.0)],
	]
	var files := {}
	for shot in shots:
		multi.set_instance_transform(0, shot[1])
		multi.set_instance_color(0, Color.WHITE)
		multi.set_instance_custom_data(0, shot[2])
		for _f in 3:
			await RenderingServer.frame_post_draw
		var path := out_dir.path_join("%s.png" % shot[0])
		vp.get_texture().get_image().save_png(path)
		files[shot[0]] = path

	# Multi-surface render check through AaaCrowd (per-surface materials on mesh, no material_override).
	inst.visible = false
	var crowd2 := Crowd.new()
	crowd2.auto_step = false
	crowd2.threaded = false
	crowd2.use_distance_lod = false
	vp.add_child(crowd2)
	crowd2.add_body_type(mesh2, vat2)
	crowd2.sim.configure_clips(vat2.clips)
	crowd2.sim.add_agent(Vector2.ZERO, Vector2(0.0, 10.0), 1.4, 0.3, 0, 1.0, Color.WHITE, 0.0, 0, 0.0)
	for pair: Array in [["multisurf_rest", 0.0], ["multisurf_peak", 0.25]]:
		crowd2.sim.phases[0] = pair[1]
		crowd2.sim.headings[0] = 0.0
		crowd2.sync_multimeshes()
		for _f in 3:
			await RenderingServer.frame_post_draw
		var path := out_dir.path_join("%s.png" % pair[0])
		vp.get_texture().get_image().save_png(path)
		files[pair[0]] = path

	print("BUILD CROWDRENDER %s" % JSON.stringify({"files": files}))
	return 0


# --- 5. 15-bone capsule walker and 300-walker 1280x720 plaza pictures -------------------------------------------


func _build_walker_rig(width_scale: float) -> Dictionary:
	# 15-bone upright humanoid skeleton facing +Z (no rigged person .glb exists under aaa/game).
	const BONES: Array = [
		["hips", -1, Vector3(0.0, 0.97, 0.0)],
		["spine", 0, Vector3(0.0, 0.16, 0.0)],
		["chest", 1, Vector3(0.0, 0.23, 0.0)],
		["neck", 2, Vector3(0.0, 0.16, 0.0)],
		["head", 3, Vector3(0.0, 0.12, 0.0)],
		["upper_arm_l", 2, Vector3(0.21, 0.11, 0.0)],
		["forearm_l", 5, Vector3(0.0, -0.28, 0.0)],
		["upper_arm_r", 2, Vector3(-0.21, 0.11, 0.0)],
		["forearm_r", 7, Vector3(0.0, -0.28, 0.0)],
		["thigh_l", 0, Vector3(0.10, 0.0, 0.0)],
		["shin_l", 9, Vector3(0.0, -0.46, 0.0)],
		["foot_l", 10, Vector3(0.0, -0.46, 0.0)],
		["thigh_r", 0, Vector3(-0.10, 0.0, 0.0)],
		["shin_r", 12, Vector3(0.0, -0.46, 0.0)],
		["foot_r", 13, Vector3(0.0, -0.46, 0.0)],
	]
	var holder := Node3D.new()
	var skeleton := Skeleton3D.new()
	skeleton.name = "Skeleton3D"
	for b_spec: Array in BONES:
		var idx := skeleton.add_bone(b_spec[0])
		if int(b_spec[1]) >= 0:
			skeleton.set_bone_parent(idx, int(b_spec[1]))
		var offset: Vector3 = b_spec[2]
		if idx in [5, 7]:
			offset.x *= width_scale
		skeleton.set_bone_rest(idx, Transform3D(Basis.IDENTITY, offset))
	holder.add_child(skeleton)

	# Three surfaces: 0 = skin, 1 = jacket/top (full instance tint), 2 = trousers/shoes.
	var bufs: Array[Dictionary] = [_new_surf_buf(), _new_surf_buf(), _new_surf_buf()]
	var sx := 0.21 * width_scale
	# Surface 0: head, neck, forearms/hands
	_add_capsule(bufs[0], Vector3(0.0, 1.59, 0.0), Vector3(0.0, 1.74, 0.0), 0.102, 4)
	_add_capsule(bufs[0], Vector3(0.0, 1.49, 0.0), Vector3(0.0, 1.59, 0.0), 0.054, 3)
	_add_capsule(bufs[0], Vector3(sx, 1.19, 0.0), Vector3(sx, 0.92, 0.0), 0.043 * sqrt(width_scale), 6)
	_add_capsule(bufs[0], Vector3(-sx, 1.19, 0.0), Vector3(-sx, 0.92, 0.0), 0.043 * sqrt(width_scale), 8)
	# Surface 1: pelvis, spine, chest, upper arms/sleeves
	_add_capsule(bufs[1], Vector3(0.0, 0.96, 0.0), Vector3(0.0, 1.15, 0.0), 0.132 * width_scale, 0)
	_add_capsule(bufs[1], Vector3(0.0, 1.13, 0.0), Vector3(0.0, 1.36, 0.0), 0.152 * width_scale, 1)
	_add_capsule(bufs[1], Vector3(0.0, 1.31, 0.0), Vector3(0.0, 1.49, 0.0), 0.162 * width_scale, 2)
	_add_capsule(bufs[1], Vector3(sx, 1.46, 0.0), Vector3(sx, 1.20, 0.0), 0.054 * sqrt(width_scale), 5)
	_add_capsule(bufs[1], Vector3(-sx, 1.46, 0.0), Vector3(-sx, 1.20, 0.0), 0.054 * sqrt(width_scale), 7)
	# Surface 2: thighs, shins, and feet (sole touching y = 0.0)
	_add_capsule(bufs[2], Vector3(0.10, 0.95, 0.0), Vector3(0.10, 0.52, 0.0), 0.076 * sqrt(width_scale), 9)
	_add_capsule(bufs[2], Vector3(0.10, 0.50, 0.0), Vector3(0.10, 0.07, 0.0), 0.056 * sqrt(width_scale), 10)
	var left_sole_vert: int = (bufs[2]["verts"] as PackedVector3Array).size() + 20
	_add_capsule(bufs[2], Vector3(0.10, 0.042, 0.0), Vector3(0.10, 0.042, 0.14), 0.042, 11)
	_add_capsule(bufs[2], Vector3(-0.10, 0.95, 0.0), Vector3(-0.10, 0.52, 0.0), 0.076 * sqrt(width_scale), 12)
	_add_capsule(bufs[2], Vector3(-0.10, 0.50, 0.0), Vector3(-0.10, 0.07, 0.0), 0.056 * sqrt(width_scale), 13)
	var right_sole_vert: int = (bufs[2]["verts"] as PackedVector3Array).size() + 20
	_add_capsule(bufs[2], Vector3(-0.10, 0.042, 0.0), Vector3(-0.10, 0.042, 0.14), 0.042, 14)

	var mesh := ArrayMesh.new()
	var surf_mats := [
		[Color(0.84, 0.66, 0.54), 0.65],
		[Color(0.94, 0.94, 0.94), 0.84],
		[Color(0.28, 0.31, 0.37), 0.80],
	]
	for s in 3:
		var b := bufs[s]
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = b["verts"]
		arrays[Mesh.ARRAY_NORMAL] = b["norms"]
		arrays[Mesh.ARRAY_TEX_UV] = b["uvs"]
		arrays[Mesh.ARRAY_BONES] = b["bones"]
		arrays[Mesh.ARRAY_WEIGHTS] = b["weights"]
		arrays[Mesh.ARRAY_INDEX] = b["indices"]
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		var mat := StandardMaterial3D.new()
		mat.albedo_color = surf_mats[s][0]
		mat.roughness = surf_mats[s][1]
		mesh.surface_set_material(s, mat)

	var mesh_inst := MeshInstance3D.new()
	mesh_inst.mesh = mesh
	mesh_inst.skin = skeleton.create_skin_from_rest_transforms()
	skeleton.add_child(mesh_inst)

	# Physically foot-locked 1.0 s walk cycle (1.40 m stride) solved via exact 2-link analytical leg IK.
	var walk := Animation.new()
	walk.length = 1.0
	walk.loop_mode = Animation.LOOP_LINEAR
	var t_hips_pos := walk.add_track(Animation.TYPE_POSITION_3D)
	walk.track_set_path(t_hips_pos, NodePath("Skeleton3D:hips"))
	var rot_tracks := {}
	for b_name: String in ["spine", "chest", "upper_arm_l", "forearm_l", "upper_arm_r", "forearm_r",
			"thigh_l", "shin_l", "foot_l", "thigh_r", "shin_r", "foot_r"]:
		var tr := walk.add_track(Animation.TYPE_ROTATION_3D)
		walk.track_set_path(tr, NodePath("Skeleton3D:%s" % b_name))
		walk.track_set_interpolation_type(tr, Animation.INTERPOLATION_LINEAR)
		rot_tracks[b_name] = tr
	const KEYS := 30
	const L1 := 0.46
	const L2 := 0.46
	const H_ANKLE := 0.05
	for k in KEYS + 1:
		var u := float(k) / float(KEYS)
		# Upright human hip bob: 0.90 m at heel strike, 0.962 m at mid-stance (near-straight stance leg).
		var y_hip := 0.931 + 0.031 * sin(2.0 * TAU * u - PI * 0.5)
		walk.position_track_insert_key(t_hips_pos, u, Vector3(0.0, y_hip, 0.0))
		# Counter-twist torso and natural arm swing (arms down at sides, never T-pose).
		var swing := cos(TAU * u)
		walk.rotation_track_insert_key(rot_tracks["spine"], u, Quaternion(Vector3.UP, -0.05 * swing))
		walk.rotation_track_insert_key(rot_tracks["chest"], u, Quaternion(Vector3.UP, -0.08 * swing))
		walk.rotation_track_insert_key(rot_tracks["upper_arm_l"], u, Quaternion(Vector3.RIGHT, 0.38 * swing) * Quaternion(Vector3.BACK, 0.08))
		walk.rotation_track_insert_key(rot_tracks["forearm_l"], u, Quaternion(Vector3.RIGHT, -0.25 - 0.18 * maxf(-swing, 0.0)))
		walk.rotation_track_insert_key(rot_tracks["upper_arm_r"], u, Quaternion(Vector3.RIGHT, -0.38 * swing) * Quaternion(Vector3.BACK, -0.08))
		walk.rotation_track_insert_key(rot_tracks["forearm_r"], u, Quaternion(Vector3.RIGHT, -0.25 - 0.18 * maxf(swing, 0.0)))
		for leg: Array in [["l", u], ["r", fposmod(u + 0.5, 1.0)]]:
			var tag: String = leg[0]
			var lu: float = leg[1]
			var z_a: float
			var y_a: float
			if lu <= 0.5:
				z_a = 0.35 - WALK_STRIDE_SPEED * lu
				y_a = H_ANKLE
			else:
				var s := (lu - 0.5) * 2.0
				z_a = lerpf(-0.35, 0.35, 0.5 - 0.5 * cos(PI * s))
				y_a = H_ANKLE + 0.11 * sin(PI * s)
			var dy := y_hip - y_a
			var dist := clampf(sqrt(dy * dy + z_a * z_a), 0.1, L1 + L2 - 0.002)
			var phi := atan2(z_a, dy)
			var delta := acos(clampf((L1 * L1 + dist * dist - L2 * L2) / (2.0 * L1 * dist), -1.0, 1.0))
			var knee := PI - acos(clampf((L1 * L1 + L2 * L2 - dist * dist) / (2.0 * L1 * L2), -1.0, 1.0))
			var thigh_p := -(phi + delta)
			var foot_p := -(thigh_p + knee)
			walk.rotation_track_insert_key(rot_tracks["thigh_" + tag], u, Quaternion(Vector3.RIGHT, thigh_p))
			walk.rotation_track_insert_key(rot_tracks["shin_" + tag], u, Quaternion(Vector3.RIGHT, knee))
			walk.rotation_track_insert_key(rot_tracks["foot_" + tag], u, Quaternion(Vector3.RIGHT, foot_p))

	var player := AnimationPlayer.new()
	var lib := AnimationLibrary.new()
	lib.add_animation(&"walk", walk)
	player.add_animation_library(&"", lib)
	holder.add_child(player)
	root.add_child(holder)
	return {"holder": holder, "skeleton": skeleton, "mesh": mesh_inst, "player": player, "left_sole": left_sole_vert, "right_sole": right_sole_vert}


static func _new_surf_buf() -> Dictionary:
	return {
		"verts": PackedVector3Array(), "norms": PackedVector3Array(), "uvs": PackedVector2Array(),
		"bones": PackedInt32Array(), "weights": PackedFloat32Array(), "indices": PackedInt32Array(),
	}


static func _add_capsule(buf: Dictionary, p_a: Vector3, p_b: Vector3, radius: float, bone_id: int, segs: int = 8) -> void:
	var verts: PackedVector3Array = buf["verts"]
	var norms: PackedVector3Array = buf["norms"]
	var uvs: PackedVector2Array = buf["uvs"]
	var bones: PackedInt32Array = buf["bones"]
	var weights: PackedFloat32Array = buf["weights"]
	var indices: PackedInt32Array = buf["indices"]

	var axis := p_b - p_a
	var length := axis.length()
	var u := axis / length if length > 1e-5 else Vector3.UP
	var ref := Vector3.RIGHT if absf(u.x) < 0.8 else Vector3.FORWARD
	var rz := ref.cross(u).normalized()
	var rx := u.cross(rz).normalized()
	# Ring specification: [anchor point, axial offset, radial scale, axial normal component, radial normal component]
	var ring_defs: Array[Array] = [
		[p_a, -radius, 0.0, -1.0, 0.0],
		[p_a, -radius * 0.707, radius * 0.707, -0.707, 0.707],
		[p_a, 0.0, radius, 0.0, 1.0],
		[p_b, 0.0, radius, 0.0, 1.0],
		[p_b, radius * 0.707, radius * 0.707, 0.707, 0.707],
		[p_b, radius, 0.0, 1.0, 0.0],
	]
	var base := verts.size()
	var cols := segs + 1
	for r_idx in ring_defs.size():
		var rd := ring_defs[r_idx]
		var anchor: Vector3 = rd[0]
		var ax_off: float = rd[1]
		var rad: float = rd[2]
		var n_ax: float = rd[3]
		var n_rad: float = rd[4]
		for s in cols:
			var ang := float(s) / float(segs) * TAU
			var radial := rx * cos(ang) + rz * sin(ang)
			verts.append(anchor + u * ax_off + radial * rad)
			norms.append((u * n_ax + radial * n_rad).normalized())
			uvs.append(Vector2(float(s) / float(segs), float(r_idx) / float(ring_defs.size() - 1)))
			bones.append_array(PackedInt32Array([bone_id, 0, 0, 0]))
			weights.append_array(PackedFloat32Array([1.0, 0.0, 0.0, 0.0]))
	for r_idx in ring_defs.size() - 1:
		for s in segs:
			var a := base + r_idx * cols + s
			var b := a + 1
			var c := a + cols + 1
			var d := a + cols
			indices.append_array(PackedInt32Array([a, b, c, a, c, d]))
	buf["verts"] = verts
	buf["norms"] = norms
	buf["uvs"] = uvs
	buf["bones"] = bones
	buf["weights"] = weights
	buf["indices"] = indices


func _check_plaza(out_dir: String) -> int:
	DirAccess.make_dir_recursive_absolute(out_dir)
	var builds: Array[float] = [0.86, 1.00, 1.16]
	var meshes: Array[Mesh] = []
	var vats: Array[VatBake] = []
	var left_sole_verts: Array[int] = []
	var bone_count := 0
	var max_arm_x := 0.0
	var ankle_z_range := 0.0

	for b_idx in builds.size():
		var rig := _build_walker_rig(builds[b_idx])
		bone_count = (rig["skeleton"] as Skeleton3D).get_bone_count()
		var vat: VatBake = VatBake.bake(rig["mesh"], rig["skeleton"], rig["player"], BAKE_FPS, PackedStringArray(["walk"]), {"walk": WALK_STRIDE_SPEED})
		meshes.append((rig["mesh"] as MeshInstance3D).mesh)
		vats.append(vat)
		left_sole_verts.append(int(rig["left_sole"]))
		if b_idx == 1:
			# Measure arm lateral span across all frames (T-pose would exceed 0.65 m) and ankle stride swing.
			for f in vat.frame_count:
				for v in vat.vertex_count:
					var c := vat.positions.get_pixel(v, f)
					max_arm_x = maxf(max_arm_x, absf(c.r))
			var z_min := INF
			var z_max := -INF
			for f in vat.frame_count:
				var p: Vector3 = vat.sample_surface_vertex(2, int(rig["left_sole"]), 0, float(f) / float(vat.frame_count))["position"]
				z_min = minf(z_min, p.z)
				z_max = maxf(z_max, p.z)
			ankle_z_range = z_max - z_min
		(rig["holder"] as Node).free()

	var vp := SubViewport.new()
	vp.size = Vector2i(1280, 720)
	vp.own_world_3d = true
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	vp.positional_shadow_atlas_size = 2048
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	var sky := Sky.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.28, 0.52, 0.82)
	sky_mat.sky_horizon_color = Color(0.74, 0.81, 0.88)
	sky_mat.ground_horizon_color = Color(0.60, 0.58, 0.54)
	sky_mat.ground_bottom_color = Color(0.50, 0.48, 0.45)
	sky.sky_material = sky_mat
	env.sky = sky
	env.tonemap_mode = Environment.TONE_MAPPER_ACES
	var world := WorldEnvironment.new()
	world.environment = env
	vp.add_child(world)

	var sun := DirectionalLight3D.new()
	sun.light_energy = 1.25
	sun.light_color = Color(1.0, 0.95, 0.86)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 70.0
	sun.rotation_degrees = Vector3(-36.0, 34.0, 0.0)
	vp.add_child(sun)

	# Paved stone plaza ground + four stone pillars matching simulation circle obstacles.
	var tile_img := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
	tile_img.fill(Color(0.58, 0.56, 0.52))
	for py in 64:
		for px in 64:
			if px < 2 or py < 2 or (px == 32 and py < 32) or (px == 0 and py >= 32) or py == 32:
				tile_img.set_pixel(px, py, Color(0.46, 0.44, 0.41))
			elif ((px / 32) + (py / 32)) % 2 == 0:
				tile_img.set_pixel(px, py, Color(0.54, 0.52, 0.49))
	var floor_node := MeshInstance3D.new()
	var floor_mesh := BoxMesh.new()
	floor_mesh.size = Vector3(120.0, 0.2, 90.0)
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_texture = ImageTexture.create_from_image(tile_img)
	floor_mat.uv1_scale = Vector3(40.0, 30.0, 1.0)
	floor_mat.roughness = 0.92
	floor_node.mesh = floor_mesh
	floor_node.material_override = floor_mat
	floor_node.position = Vector3(0.0, -0.1, 0.0)
	vp.add_child(floor_node)

	var pillars: Array[Array] = [
		[Vector2(-5.0, -4.5), 1.0], [Vector2(5.0, -4.5), 1.0],
		[Vector2(-5.0, 4.5), 1.0], [Vector2(5.0, 4.5), 1.0],
	]
	var pillar_mat := StandardMaterial3D.new()
	pillar_mat.albedo_color = Color(0.74, 0.71, 0.65)
	pillar_mat.roughness = 0.85
	for p_spec in pillars:
		var cyl := CylinderMesh.new()
		cyl.top_radius = p_spec[1]
		cyl.bottom_radius = p_spec[1]
		cyl.height = 5.5
		var p_node := MeshInstance3D.new()
		p_node.mesh = cyl
		p_node.material_override = pillar_mat
		var c2: Vector2 = p_spec[0]
		p_node.position = Vector3(c2.x, 2.75, c2.y)
		vp.add_child(p_node)

	var crowd := Crowd.new()
	crowd.auto_step = false
	crowd.threaded = false
	crowd.use_distance_lod = false
	vp.add_child(crowd)
	for b_idx in builds.size():
		crowd.add_body_type(meshes[b_idx], vats[b_idx])
		# Keep skin mostly natural while jackets/tops take full per-instance clothing colour.
		var mats := crowd.body_materials(b_idx)
		mats[0].set_shader_parameter(&"tint_strength", 0.22)
		mats[1].set_shader_parameter(&"tint_strength", 1.0)
		mats[2].set_shader_parameter(&"tint_strength", 0.42)
	crowd.sim.reset(2026)
	crowd.sim.configure_clips(vats[0].clips)
	for p_spec in pillars:
		crowd.sim.add_circle_obstacle(p_spec[0], p_spec[1])

	const PALETTE: Array[Color] = [
		Color(0.20, 0.32, 0.54), Color(0.68, 0.26, 0.22), Color(0.28, 0.46, 0.30), Color(0.76, 0.58, 0.24),
		Color(0.46, 0.22, 0.36), Color(0.22, 0.48, 0.50), Color(0.32, 0.34, 0.38), Color(0.80, 0.76, 0.68),
		Color(0.54, 0.36, 0.24), Color(0.36, 0.44, 0.62),
	]
	var rng := RandomNumberGenerator.new()
	rng.seed = 901
	for stream in 2:
		var side := -1.0 if stream == 0 else 1.0
		var goal_x := 42.0 if stream == 0 else -42.0
		var row_shift := 0.0 if stream == 0 else 1.12
		for idx in 150:
			var col := idx % 15
			var row := idx / 15
			var pos := Vector2(side * (6.0 + float(col) * 2.0 + rng.randf_range(-0.12, 0.12)),
					-10.1 + row_shift + float(row) * 2.25 + rng.randf_range(-0.12, 0.12))
			var tint := PALETTE[rng.randi() % PALETTE.size()]
			tint = Color(clampf(tint.r * rng.randf_range(0.88, 1.12), 0.05, 0.95),
					clampf(tint.g * rng.randf_range(0.88, 1.12), 0.05, 0.95),
					clampf(tint.b * rng.randf_range(0.88, 1.12), 0.05, 0.95), 1.0)
			crowd.sim.add_agent(pos, Vector2(goal_x, pos.y), rng.randf_range(1.2, 1.55), 0.3,
					idx % builds.size(), rng.randf_range(0.88, 1.12), tint)

	# Advance 210 steps so both streams actively cross around all four pillars, then track full stances over 60 steps.
	for _s in 210:
		crowd.sim.step()
	var prev_phases := crowd.sim.phases.duplicate()
	var stance_active := {}  # agent_id -> Vector2 planted world foot XZ
	var stance_h0 := {}  # agent_id -> float heading at touchdown
	var stance_dh := {}  # agent_id -> float max heading delta during stance
	var stance_max := {}  # agent_id -> float max slide during stance (metres)
	var stance_steps := {}  # agent_id -> int steps spent in stance
	var completed_slides := {}  # agent_id -> float completed stance slide (metres)
	var completed_dh := {}  # agent_id -> float completed stance max heading delta (rad)
	for _s in 60:
		crowd.sim.step()
		for i in crowd.sim.count:
			if completed_slides.has(i):
				continue
			var p_old := prev_phases[i]
			var ph := crowd.sim.phases[i]
			var in_stance := ph >= 0.06 and ph <= 0.44
			if not stance_active.has(i):
				# Begin tracking only on a fresh stance entry (touchdown) so every sample covers a full stance.
				if p_old < 0.06 and in_stance:
					var body := crowd.sim.body_types[i]
					var local_f: Vector3 = vats[body].sample_surface_vertex(2, left_sole_verts[body], 0, ph)["position"]
					var h := crowd.sim.headings[i]
					var ch := cos(h)
					var sh := sin(h)
					stance_active[i] = crowd.sim.positions[i] + Vector2(ch * local_f.x + sh * local_f.z, -sh * local_f.x + ch * local_f.z)
					stance_h0[i] = h
					stance_dh[i] = 0.0
					stance_max[i] = 0.0
					stance_steps[i] = 1
			elif in_stance:
				var body := crowd.sim.body_types[i]
				var local_f: Vector3 = vats[body].sample_surface_vertex(2, left_sole_verts[body], 0, ph)["position"]
				var h := crowd.sim.headings[i]
				var ch := cos(h)
				var sh := sin(h)
				var world_f := crowd.sim.positions[i] + Vector2(ch * local_f.x + sh * local_f.z, -sh * local_f.x + ch * local_f.z)
				stance_max[i] = maxf(float(stance_max[i]), world_f.distance_to(stance_active[i] as Vector2))
				stance_dh[i] = maxf(float(stance_dh[i]), absf(wrapf(h - float(stance_h0[i]), -PI, PI)))
				stance_steps[i] = int(stance_steps[i]) + 1
			else:
				if int(stance_steps[i]) >= 8:
					completed_slides[i] = float(stance_max[i])
					completed_dh[i] = float(stance_dh[i])
				stance_active.erase(i)
		prev_phases = crowd.sim.phases.duplicate()

	# Sample 10 walkers spanning front, middle and rear rows across both streams that completed a >= 8-step stance.
	var sampled_slides: Array[float] = []
	var sampled_ids: Array[int] = []
	var sampled_dhs: Array[float] = []
	for stream in 2:
		var picked := 0
		for offset in 150:
			var i := stream * 150 + ((offset * 19) % 150)
			if completed_slides.has(i):
				sampled_slides.append(float(completed_slides[i]))
				sampled_ids.append(i)
				sampled_dhs.append(float(completed_dh[i]))
				picked += 1
				if picked == 5:
					break
	var all_slides := Array(completed_slides.values())
	all_slides.sort()
	var median_slide: float = all_slides[all_slides.size() / 2] if not all_slides.is_empty() else 0.0
	var p90_slide: float = all_slides[int(all_slides.size() * 0.9)] if not all_slides.is_empty() else 0.0

	# Phase spread across all 300 walkers (proving per-instance phases differ, not locked in lockstep/T-pose).
	var phase_bins := {}
	var ph_mean := 0.0
	for i in crowd.sim.count:
		var ph := crowd.sim.phases[i]
		ph_mean += ph
		phase_bins[int(floor(ph * 30.0)) % 30] = true
	ph_mean /= float(crowd.sim.count)
	var ph_var := 0.0
	for i in crowd.sim.count:
		var diff := crowd.sim.phases[i] - ph_mean
		ph_var += diff * diff
	var phase_std := sqrt(ph_var / float(crowd.sim.count))

	crowd.sync_multimeshes()
	var cam := Camera3D.new()
	cam.fov = 48.0
	vp.add_child(cam)
	root.add_child(vp)

	var views: Array[Array] = [
		["plaza_overview", Vector3(0.0, 12.5, 24.5), Vector3(0.0, 1.0, 0.0)],
		["plaza_closeup", Vector3(-2.0, 2.8, 12.5), Vector3(0.0, 1.0, 0.5)],
	]
	var files := {}
	for view in views:
		cam.look_at_from_position(view[1], view[2], Vector3.UP)
		for _f in 4:
			await RenderingServer.frame_post_draw
		var path := out_dir.path_join("%s.png" % view[0])
		vp.get_texture().get_image().save_png(path)
		files[view[0]] = path

	var max_slide := 0.0
	for sl in sampled_slides:
		max_slide = maxf(max_slide, sl)
	print("BUILD CROWDPLAZA %s" % JSON.stringify({
		"files": files,
		"walkers": crowd.sim.count,
		"bone_count": bone_count,
		"body_types": builds.size(),
		"max_arm_x_m": max_arm_x,
		"ankle_z_range_m": ankle_z_range,
		"distinct_phase_bins": phase_bins.size(),
		"phase_std": phase_std,
		"sampled_agents": sampled_slides.size(),
		"sampled_ids": sampled_ids,
		"sampled_dhs_rad": sampled_dhs,
		"sampled_slides_m": sampled_slides,
		"max_foot_slide_m": max_slide,
		"median_foot_slide_m": median_slide,
		"p90_foot_slide_m": p90_slide,
		"completed_stances": completed_slides.size(),
	}))
	return 0


# --- 6. Doorway throughput, deadlock-freedom, multi-door, room and invariance checks ----------------------------


func _run_door_trial(sim: CrowdSim, max_steps: int) -> Dictionary:
	var n := sim.count
	var crossed := PackedInt32Array()
	crossed.resize(n)
	crossed.fill(-1)
	var door_uses := PackedInt32Array()
	door_uses.resize(sim.door_count)
	var prev_y := PackedFloat32Array()
	prev_y.resize(n)
	for i in n:
		prev_y[i] = sim.positions[i].y
	var obs_pens := 0
	var overlap_steps := 0
	var nans := 0
	var steps_run := 0
	var all_crossed := false
	for s in max_steps:
		sim.step()
		steps_run = s + 1
		var done := 0
		for i in n:
			var p := sim.positions[i]
			if not (is_finite(p.x) and is_finite(p.y)):
				nans += 1
				continue
			if _penetrates_obstacle(p, sim.radii[i], sim):
				obs_pens += 1
			if (prev_y[i] <= 0.0 and p.y > 0.0) or (prev_y[i] >= 0.0 and p.y < 0.0):
				for d in sim.door_count:
					if absf(p.x - sim.door_centers[d].x) <= sim.door_widths[d] * 0.5 + 0.5:
						door_uses[d] += 1
			prev_y[i] = p.y
			var want_pos := sim.goals[i].y > 0.0
			if crossed[i] < 0 and ((want_pos and p.y > 1.0) or (not want_pos and p.y < -1.0)):
				crossed[i] = steps_run
			if crossed[i] >= 0:
				done += 1
			for j in range(i + 1, n):
				var min_d := sim.radii[i] + sim.radii[j] - 0.05
				if p.distance_squared_to(sim.positions[j]) < min_d * min_d:
					overlap_steps += 2
		if done == n:
			all_crossed = true
			break
	var not_crossed := 0
	var last_step := 0
	for i in n:
		if crossed[i] < 0:
			not_crossed += 1
		else:
			last_step = maxi(last_step, crossed[i])
	var agent_steps := maxi(n * steps_run, 1)
	return {
		"n": n,
		"crossed": n - not_crossed,
		"not_crossed": not_crossed,
		"all_crossed": all_crossed,
		"cross_sec": float(last_step if all_crossed else steps_run) * sim.fixed_dt,
		"steps_run": steps_run,
		"obs_pens": obs_pens,
		"nans": nans,
		"overlap_5cm_fraction": float(overlap_steps) / float(agent_steps),
		"door_count": sim.door_count,
		"door_uses": Array(door_uses),
	}


func _make_single_door_sim(seed_v: int, width: float, south_n: int, north_n: int, spread: float) -> CrowdSim:
	var sim := CrowdSim.new(seed_v)
	sim.add_segment_obstacle(Vector2(-30.0, 0.0), Vector2(-width * 0.5, 0.0), 0.1)
	sim.add_segment_obstacle(Vector2(width * 0.5, 0.0), Vector2(30.0, 0.0), 0.1)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_v * 7 + int(round(width * 100.0))
	for i in south_n:
		var exact_headon := south_n == 1 and north_n == 1 and seed_v == 1
		var y0 := -6.0 if (south_n == 1 and north_n == 1) else rng.randf_range(-9.0, -3.0)
		var x0 := 0.0 if exact_headon else rng.randf_range(-spread, spread)
		var gx := 0.0 if exact_headon else rng.randf_range(-3.0, 3.0)
		sim.add_agent(Vector2(x0, y0), Vector2(gx, 9.0))
	for i in north_n:
		var exact_headon := south_n == 1 and north_n == 1 and seed_v == 1
		var y0 := 6.0 if (south_n == 1 and north_n == 1) else rng.randf_range(3.0, 9.0)
		var x0 := 0.0 if exact_headon else rng.randf_range(-spread, spread)
		var gx := 0.0 if exact_headon else rng.randf_range(-3.0, 3.0)
		sim.add_agent(Vector2(x0, y0), Vector2(gx, -9.0))
	return sim


func _make_two_door_sim(seed_v: int, width: float, per_side: int) -> CrowdSim:
	var sim := CrowdSim.new(seed_v)
	var hw := width * 0.5
	sim.add_segment_obstacle(Vector2(-30.0, 0.0), Vector2(-4.0 - hw, 0.0), 0.1)
	sim.add_segment_obstacle(Vector2(-4.0 + hw, 0.0), Vector2(4.0 - hw, 0.0), 0.1)
	sim.add_segment_obstacle(Vector2(4.0 + hw, 0.0), Vector2(30.0, 0.0), 0.1)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_v * 19 + 3
	for _i in per_side:
		sim.add_agent(Vector2(rng.randf_range(-7.5, 7.5), rng.randf_range(-9.0, -3.0)), Vector2(rng.randf_range(-7.0, 7.0), 9.0))
		sim.add_agent(Vector2(rng.randf_range(-7.5, 7.5), rng.randf_range(3.0, 9.0)), Vector2(rng.randf_range(-7.0, 7.0), -9.0))
	return sim


func _make_room_sim(seed_v: int, width: float, leave_n: int, enter_n: int) -> CrowdSim:
	var sim := CrowdSim.new(seed_v)
	var hw := width * 0.5
	sim.add_segment_obstacle(Vector2(-4.0, 0.0), Vector2(-hw, 0.0), 0.1)
	sim.add_segment_obstacle(Vector2(hw, 0.0), Vector2(4.0, 0.0), 0.1)
	sim.add_segment_obstacle(Vector2(-4.0, 0.0), Vector2(-4.0, 8.0), 0.1)
	sim.add_segment_obstacle(Vector2(4.0, 0.0), Vector2(4.0, 8.0), 0.1)
	sim.add_segment_obstacle(Vector2(-4.0, 8.0), Vector2(4.0, 8.0), 0.1)
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_v * 29 + 11
	for i in leave_n:
		var gx := -3.0 + float(i % 5) * 1.5 + rng.randf_range(-0.15, 0.15)
		var gy := 1.6 + float(i / 5) * 1.25 + rng.randf_range(-0.15, 0.15)
		sim.add_agent(Vector2(gx, gy), Vector2(rng.randf_range(-3.0, 3.0), -10.0))
	for i in enter_n:
		var sx := rng.randf_range(-4.0, 4.0)
		var sy := rng.randf_range(-10.0, -3.0)
		var tx := -3.0 + float(i % 5) * 1.5 + rng.randf_range(-0.15, 0.15)
		var ty := 1.8 + float(i / 5) * 1.2 + rng.randf_range(-0.15, 0.15)
		sim.add_agent(Vector2(sx, sy), Vector2(tx, ty))
	return sim


func _summarize_trials(trials: Array[Dictionary]) -> Dictionary:
	var min_s := INF
	var max_s := 0.0
	var sum_s := 0.0
	var total_not := 0
	var total_pens := 0
	var total_nans := 0
	var max_ov := 0.0
	var doors_seen := 0
	for tr in trials:
		var cs: float = tr["cross_sec"]
		min_s = minf(min_s, cs)
		max_s = maxf(max_s, cs)
		sum_s += cs
		total_not += int(tr["not_crossed"])
		total_pens += int(tr["obs_pens"])
		total_nans += int(tr["nans"])
		max_ov = maxf(max_ov, float(tr["overlap_5cm_fraction"]))
		doors_seen = int(tr["door_count"])
	return {
		"seeds": trials.size(),
		"door_count": doors_seen,
		"not_crossed": total_not,
		"min_sec": min_s,
		"mean_sec": sum_s / float(maxi(trials.size(), 1)),
		"max_sec": max_s,
		"obs_pens": total_pens,
		"nans": total_nans,
		"max_overlap_5cm": max_ov,
	}


func _check_doors() -> Dictionary:
	const SEEDS: Array[int] = [1, 2, 3, 4, 5]
	const WIDTHS: Array[float] = [0.9, 1.2, 1.6]
	var cases: Array[Array] = [
		["10_one_way", 10, 0, 2.5, 2400],
		["1v1", 1, 1, 0.5, 1800],
		["5v5", 5, 5, 3.0, 3000],
		["20v20", 20, 20, 4.0, 5400],
	]
	var matrix := {}
	for w in WIDTHS:
		var w_key := "%.1f" % w
		matrix[w_key] = {}
		for spec in cases:
			var trials: Array[Dictionary] = []
			for sd in SEEDS:
				var sim := _make_single_door_sim(sd, w, int(spec[1]), int(spec[2]), float(spec[3]))
				trials.append(_run_door_trial(sim, int(spec[4])))
			(matrix[w_key] as Dictionary)[spec[0]] = _summarize_trials(trials)

	# Two doors in one long wall (20 vs 20 across 5 seeds), verifying both doors actually carry walkers across y = 0.
	var two_trials: Array[Dictionary] = []
	var both_doors_used := true
	for sd in SEEDS:
		var sim := _make_two_door_sim(sd, 1.2, 20)
		var tr := _run_door_trial(sim, 3600)
		var uses: Array = tr["door_uses"]
		if uses.size() < 2 or int(uses[0]) < 5 or int(uses[1]) < 5:
			both_doors_used = false
		two_trials.append(tr)
	var two_doors := _summarize_trials(two_trials)
	two_doors["both_doors_used"] = both_doors_used

	# Room with one door: 25 leave while 25 enter (tested at both 1.2 m and 0.9 m over 5 seeds each).
	var room_12_trials: Array[Dictionary] = []
	var room_09_trials: Array[Dictionary] = []
	for sd in SEEDS:
		room_12_trials.append(_run_door_trial(_make_room_sim(sd, 1.2, 25, 25), 5400))
		room_09_trials.append(_run_door_trial(_make_room_sim(sd, 0.9, 25, 25), 5400))

	# Explicit add_door(), worker-thread equivalence, state_hash sensitivity, and order-independence with doors.
	var exp_sim := CrowdSim.new(11)
	var d_id := exp_sim.add_door(Vector2(-0.5, 0.0), Vector2(0.5, 0.0))
	exp_sim.add_agent(Vector2(0.0, -4.0), Vector2(0.0, 4.0))
	exp_sim.add_agent(Vector2(0.1, 4.0), Vector2(0.0, -4.0))
	var h_before := exp_sim.state_hash()
	exp_sim.door_holder[d_id] = 1
	var h_holder_changed := exp_sim.state_hash()

	var sync_d := _make_single_door_sim(3, 0.9, 5, 5, 2.5)
	var async_d := _make_single_door_sim(3, 0.9, 5, 5, 2.5)
	for _s in 180:
		sync_d.step()
		async_d.start_step_async()
		async_d.wait_for_step()

	var ord_specs: Array[Array] = []
	var orng := RandomNumberGenerator.new()
	orng.seed = 404
	for i in 10:
		var side := -1.0 if i < 5 else 1.0
		ord_specs.append([Vector2(orng.randf_range(-2.5, 2.5), side * orng.randf_range(3.0, 7.0)),
				Vector2(orng.randf_range(-2.0, 2.0), -side * 8.0), orng.randf_range(1.25, 1.55), orng.randf()])
	var fwd := CrowdSim.new(1)
	var rev := CrowdSim.new(1)
	for s_sim in [fwd, rev]:
		s_sim.add_segment_obstacle(Vector2(-30.0, 0.0), Vector2(-0.6, 0.0), 0.1)
		s_sim.add_segment_obstacle(Vector2(0.6, 0.0), Vector2(30.0, 0.0), 0.1)
	for sp in ord_specs:
		fwd.add_agent(sp[0], sp[1], sp[2], 0.3, 0, 1.0, Color.WHITE, 0.0, 0, sp[3])
	for i in range(ord_specs.size() - 1, -1, -1):
		var sp := ord_specs[i]
		rev.add_agent(sp[0], sp[1], sp[2], 0.3, 0, 1.0, Color.WHITE, 0.0, 0, sp[3])
	for _s in 180:
		fwd.step()
		rev.step()
	var door_ord_err := 0.0
	for i in ord_specs.size():
		door_ord_err = maxf(door_ord_err, fwd.positions[i].distance_to(rev.positions[ord_specs.size() - 1 - i]))

	return {
		"matrix": matrix,
		"two_doors_1.2": two_doors,
		"room_25v25_1.2": _summarize_trials(room_12_trials),
		"room_25v25_0.9": _summarize_trials(room_09_trials),
		"explicit_door_id": d_id,
		"explicit_door_count": exp_sim.door_count,
		"hash_includes_door": h_before != h_holder_changed,
		"async_eq": sync_d.state_hash() == async_d.state_hash(),
		"door_order_max_err_mm": door_ord_err * 1000.0,
	}
