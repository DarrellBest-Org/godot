extends SceneTree
## Headless verification harness and CLI runner for `addons/aaa_motion/anim_audit.gd` (G10):
##
##   Self-check (tests/test_anim_audit.py):
##     godot --headless --path game --script res://addons/aaa_motion/anim_audit_check.gd [-- <work_dir>]
##
##   Audit a scene or folder (`aaa anim-audit <scene or folder>`):
##     godot --headless --path game --script res://addons/aaa_motion/anim_audit_check.gd -- audit <request.json>
##
## Prints one line: BUILD ANIM_AUDIT {json}.

const AnimAudit := preload("res://addons/aaa_motion/anim_audit.gd")

const L1 := 0.46
const L2 := 0.46
const STRIDE_M := 1.0
const SCENE_EXTS := ["tscn", "scn", "glb", "gltf", "fbx"]


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.size() >= 2 and args[0] == "audit":
		var code := _run_audit_request(args[1])
		await process_frame
		quit(code)
		return
	var work_dir := args[0] if not args.is_empty() else ""
	var report := _run_self_check(work_dir)
	await process_frame
	report["orphans"] = int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	print("BUILD ANIM_AUDIT " + JSON.stringify(report))
	quit(0)


# --- CLI audit mode -----------------------------------------------------------------------------------------------


func _run_audit_request(request_path: String) -> int:
	var raw_text := FileAccess.get_file_as_string(request_path)
	var parsed: Variant = JSON.parse_string(raw_text)
	if not (parsed is Dictionary):
		push_error("anim_audit_check: invalid request JSON at %s" % request_path)
		return 1
	var req: Dictionary = parsed as Dictionary
	var target := str(req.get("target", ""))
	var out_path := str(req.get("out", ""))
	var cfg: Dictionary = req.get("config", {}) as Dictionary
	var auditor := AnimAudit.from_dict(cfg)
	var cfg_err := auditor.validate_config()
	if cfg_err != "":
		push_error("anim_audit_check: %s" % cfg_err)
		return 1

	var files: Array[String] = []
	if target.is_empty():
		push_error("anim_audit_check: empty target path")
		return 1
	var dir := DirAccess.open(target)
	if dir != null:
		_collect_scenes(target, files)
		files.sort()
	elif FileAccess.file_exists(target) or ResourceLoader.exists(target):
		files.append(target)
	else:
		push_error("anim_audit_check: target not found: %s" % target)
		return 1

	var t0_usec := Time.get_ticks_usec()
	var mem_before := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var all_clips: Array[Dictionary] = []
	var all_faults: Array[Dictionary] = []
	var load_errors: Array[String] = []

	for path in files:
		var res := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
		if res == null or not (res is PackedScene):
			load_errors.append(path)
			continue
		var inst := (res as PackedScene).instantiate()
		if inst == null:
			load_errors.append(path)
			continue
		var srep := auditor.audit_scene_root(inst, path)
		inst.free()
		for c: Variant in (srep.get("clips", []) as Array):
			all_clips.append(c as Dictionary)
		for f: Variant in (srep.get("faults", []) as Array):
			all_faults.append(f as Dictionary)

	var elapsed_ms := (Time.get_ticks_usec() - t0_usec) / 1000.0
	var mem_after := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var full := {
		"ok": load_errors.is_empty(),
		"passed": load_errors.is_empty() and all_faults.is_empty(),
		"target": target,
		"files_scanned": files.size(),
		"files": files,
		"load_errors": load_errors,
		"clip_count": all_clips.size(),
		"fault_count": all_faults.size(),
		"clips": all_clips,
		"faults": all_faults,
		"summary": AnimAudit._summarize_faults(all_faults),
		"cpu_ms": elapsed_ms,
		"memory_bytes": maxi(0, mem_after - mem_before),
	}
	if out_path != "":
		var wf := FileAccess.open(out_path, FileAccess.WRITE)
		if wf == null:
			push_error("anim_audit_check: cannot write %s" % out_path)
			return 1
		wf.store_string(JSON.stringify(full))
		wf.close()
	print("BUILD ANIM_AUDIT " + JSON.stringify({
		"ok": full["ok"], "passed": full["passed"], "files_scanned": full["files_scanned"],
		"clip_count": full["clip_count"], "fault_count": full["fault_count"],
		"cpu_ms": full["cpu_ms"], "memory_bytes": full["memory_bytes"], "out": out_path,
	}))
	return 0


func _collect_scenes(folder: String, into: Array[String]) -> void:
	var prefix := folder if folder.ends_with("/") else folder + "/"
	var dir := DirAccess.open(prefix)
	if dir == null or dir.file_exists(".gdignore"):
		return
	for sub in dir.get_directories():
		if not sub.begins_with("."):
			_collect_scenes(prefix + sub, into)
	for fname in dir.get_files():
		if fname.get_extension().to_lower() in SCENE_EXTS:
			into.append(prefix + fname)


# --- self-check suite ---------------------------------------------------------------------------------------------


func _run_self_check(work_dir: String) -> Dictionary:
	var skel := _build_humanoid(0)
	var auditor := AnimAudit.new()
	auditor.include_traces = true

	var clean_anim := _build_walk(1.0, 1, {})
	var slide_1cm_anim := _build_walk(1.0, 1, {"slide_m": 0.01})
	var slide_2cm_anim := _build_walk(1.0, 1, {"slide_m": 0.02})
	var pen_anim := _build_walk(1.0, 1, {"penetration_m": 0.04})
	var loop_anim := _build_walk(1.0, 1, {"loop_deg": 18.0})
	var jlim_anim := _build_walk(1.0, 1, {"neck_deg": 110.0})
	var jlim_signed_anim := _build_walk(1.0, 1, {"forearm_hyper_deg": 45.0})
	var pop_rot_anim := _build_walk(1.0, 1, {"pop_rot_deg": 35.0})
	var pop_pos_anim := _build_walk(1.0, 1, {"pop_pos_m": 0.08})

	var clean_rep := auditor.audit_animation(skel, clean_anim, "walk_clean")
	var slide_1cm_rep := auditor.audit_animation(skel, slide_1cm_anim, "walk_slide_1cm")
	var slide_2cm_rep := auditor.audit_animation(skel, slide_2cm_anim, "walk_slide_2cm")
	var pen_rep := auditor.audit_animation(skel, pen_anim, "walk_penetration")
	var loop_rep := auditor.audit_animation(skel, loop_anim, "walk_open_loop")
	var jlim_rep := auditor.audit_animation(skel, jlim_anim, "walk_joint_limit")

	var signed_auditor := AnimAudit.new()
	signed_auditor.joint_limits = {"forearm_l": {"min": [-150.0, -20.0, -20.0], "max": [5.0, 20.0, 20.0]}}
	var jlim_signed_rep := signed_auditor.audit_animation(skel, jlim_signed_anim, "walk_joint_limit_signed")

	var pop_rot_rep := auditor.audit_animation(skel, pop_rot_anim, "walk_pop_rot")
	var pop_pos_rep := auditor.audit_animation(skel, pop_pos_anim, "walk_pop_pos")

	# Clock / FPS invariance: 30, 60, and 144 fps.
	var fps_checks := {}
	for fps_val: float in [30.0, 60.0, 144.0]:
		var fa := AnimAudit.new()
		fa.sample_fps = fps_val
		var rc := fa.audit_animation(skel, clean_anim, "walk_clean")
		var r1 := fa.audit_animation(skel, slide_1cm_anim, "walk_slide_1cm")
		var r2 := fa.audit_animation(skel, slide_2cm_anim, "walk_slide_2cm")
		var rp := fa.audit_animation(skel, pop_rot_anim, "walk_pop_rot")
		fps_checks[str(int(fps_val))] = {
			"clean_passed": rc["passed"],
			"slide_1cm_passed": r1["passed"],
			"slide_2cm_passed": r2["passed"],
			"slide_2cm_kinds": _kinds(r2["faults"]),
			"pop_passed": rp["passed"],
			"pop_kinds": _kinds(rp["faults"]),
		}

	# Edge cases: empty clip, null inputs, NaN/Inf keyframes, invalid config, determinism, two instances, non-mutation.
	var edges := _check_edges(skel, clean_anim, slide_1cm_anim, slide_2cm_anim)

	# Debug mesh (on-demand, zero _process).
	var dbg_good := AnimAudit.build_debug_mesh(clean_rep, 0.0)
	var dbg_bad := AnimAudit.build_debug_mesh(slide_2cm_rep, 0.0)
	var dbg_info := {
		"good_surfaces": dbg_good.get_surface_count(),
		"good_verts": (dbg_good.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size() if dbg_good.get_surface_count() > 0 else 0,
		"bad_surfaces": dbg_bad.get_surface_count(),
		"bad_verts": (dbg_bad.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size() if dbg_bad.get_surface_count() > 0 else 0,
	}

	# In-memory scene audit + optional saved scene for CLI end-to-end test.
	var scene_check := _check_scene(clean_anim, slide_2cm_anim, work_dir)

	# 10 s clip performance and memory benchmark (15 bones and 65 bones at 60 fps).
	var bench := _check_benchmark_10s(skel)

	skel.free()

	return {
		"ok": true,
		"cpu_ms": bench["cpu_ms_65_bones"],
		"memory_bytes": bench["memory_bytes_65_bones"],
		"clean": _strip_traces(clean_rep),
		"slide_1cm": _strip_traces(slide_1cm_rep),
		"slide_2cm": _strip_traces(slide_2cm_rep),
		"penetration": _strip_traces(pen_rep),
		"open_loop": _strip_traces(loop_rep),
		"joint_limit": _strip_traces(jlim_rep),
		"joint_limit_signed": _strip_traces(jlim_signed_rep),
		"pop_rot": _strip_traces(pop_rot_rep),
		"pop_pos": _strip_traces(pop_pos_rep),
		"fps_checks": fps_checks,
		"edges": edges,
		"debug_mesh": dbg_info,
		"scene": scene_check,
		"benchmark_10s": bench,
		"good_trace": clean_rep.get("foot_traces", {}),
		"bad_trace": slide_2cm_rep.get("foot_traces", {}),
		"penetration_trace": pen_rep.get("foot_traces", {}),
	}


func _check_edges(
		skel: Skeleton3D,
		clean_anim: Animation,
		slide_1cm_anim: Animation,
		slide_2cm_anim: Animation,
) -> Dictionary:
	var a := AnimAudit.new()
	var empty_anim := Animation.new()
	empty_anim.length = 0.0
	var r_empty := a.audit_animation(skel, empty_anim, "empty")
	var r_null_skel := a.audit_animation(null, clean_anim, "null_skel")
	var r_null_anim := a.audit_animation(skel, null, "null_anim")

	var bad_cfg := AnimAudit.new()
	bad_cfg.sample_fps = NAN
	var r_nan_cfg := bad_cfg.audit_animation(skel, clean_anim, "bad_cfg")

	var inf_cfg := AnimAudit.new()
	inf_cfg.max_foot_slide_m = INF
	var r_inf_cfg := inf_cfg.audit_animation(skel, clean_anim, "inf_cfg")

	# Non-finite keyframes in position and rotation tracks.
	var nan_anim := _build_walk(1.0, 1, {})
	var t_pos := nan_anim.find_track(NodePath("Skeleton3D:hips"), Animation.TYPE_POSITION_3D)
	if t_pos >= 0:
		nan_anim.position_track_insert_key(t_pos, 0.5, Vector3(0.0, NAN, 0.5))
	var t_rot := nan_anim.find_track(NodePath("Skeleton3D:chest"), Animation.TYPE_ROTATION_3D)
	if t_rot >= 0:
		nan_anim.rotation_track_insert_key(t_rot, 0.25, Quaternion(INF, 0.0, 0.0, 1.0))
	var r_nan_keys := a.audit_animation(skel, nan_anim, "nan_keys")

	# Two independent instances at once with different slide limits.
	var strict_a := AnimAudit.new()
	strict_a.max_foot_slide_m = 0.005
	var loose_a := AnimAudit.new()
	loose_a.max_foot_slide_m = 0.03
	var r_strict := strict_a.audit_animation(skel, slide_1cm_anim, "s1")
	var r_loose := loose_a.audit_animation(skel, slide_2cm_anim, "s2")
	var r_strict_2 := strict_a.audit_animation(skel, slide_1cm_anim, "s1")

	# Determinism (excluding cpu_ms timing jitter).
	var d1 := a.audit_animation(skel, slide_2cm_anim, "det")
	var d2 := a.audit_animation(skel, slide_2cm_anim, "det")
	d1.erase("cpu_ms")
	d2.erase("cpu_ms")
	var deterministic := JSON.stringify(d1) == JSON.stringify(d2)

	# Skeleton pose non-mutation check.
	var test_rot := Quaternion(Vector3.UP, 0.42)
	skel.set_bone_pose_rotation(1, test_rot)
	var before_pos := skel.get_bone_pose_position(0)
	var before_rot := skel.get_bone_pose_rotation(1)
	a.audit_animation(skel, clean_anim, "non_mut")
	var untouched := skel.get_bone_pose_position(0).is_equal_approx(before_pos) and skel.get_bone_pose_rotation(1).is_equal_approx(before_rot)
	skel.reset_bone_poses()

	return {
		"empty_ok": r_empty["ok"] and r_empty["passed"],
		"null_skel_refused": not r_null_skel["ok"],
		"null_anim_refused": not r_null_anim["ok"],
		"nan_cfg_refused": not r_nan_cfg["ok"],
		"inf_cfg_refused": not r_inf_cfg["ok"],
		"nan_keys_caught": not r_nan_keys["passed"] and "non_finite" in _kinds(r_nan_keys["faults"]),
		"two_instances_independent": (not r_strict["passed"]) and r_loose["passed"] and (not r_strict_2["passed"]),
		"deterministic": deterministic,
		"skeleton_untouched": untouched,
	}


func _check_scene(clean_anim: Animation, bad_anim: Animation, work_dir: String) -> Dictionary:
	var holder := Node3D.new()
	holder.name = "Character"
	var skel := _build_humanoid(0)
	holder.add_child(skel)
	skel.owner = holder
	var player := AnimationPlayer.new()
	player.name = "AnimationPlayer"
	var lib := AnimationLibrary.new()
	lib.add_animation(&"walk_clean", clean_anim)
	lib.add_animation(&"walk_slide_2cm", bad_anim)
	player.add_animation_library(&"", lib)
	holder.add_child(player)
	player.owner = holder

	var auditor := AnimAudit.new()
	var srep := auditor.audit_scene_root(holder, "memory://character")
	var saved_path := ""
	if work_dir != "":
		DirAccess.make_dir_recursive_absolute(work_dir)
		var packed := PackedScene.new()
		if packed.pack(holder) == OK:
			saved_path = work_dir.path_join("audit_rig.tscn")
			ResourceSaver.save(packed, saved_path)
	holder.free()
	return {
		"ok": srep["ok"],
		"passed": srep["passed"],
		"clip_count": srep["clip_count"],
		"fault_count": srep["fault_count"],
		"fault_kinds": _kinds(srep["faults"]),
		"saved_scene": saved_path,
	}


func _check_benchmark_10s(skel_15: Skeleton3D) -> Dictionary:
	var walk_10s := _build_walk(10.0, 10, {})
	var auditor := AnimAudit.new()
	auditor.sample_fps = 60.0
	auditor.include_traces = false
	# Warm up once, then measure 15-bone and 65-bone rigs.
	auditor.audit_animation(skel_15, walk_10s, "warm")
	var m0_15 := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var r15 := auditor.audit_animation(skel_15, walk_10s, "walk_10s_15")
	var m1_15 := int(Performance.get_monitor(Performance.MEMORY_STATIC))

	var skel_65 := _build_humanoid(50)
	var m0_65 := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var r65 := auditor.audit_animation(skel_65, walk_10s, "walk_10s_65")
	var m1_65 := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	skel_65.free()
	return {
		"duration_s": 10.0,
		"samples": r65["samples"],
		"passed_15": r15["passed"],
		"passed_65": r65["passed"],
		"cpu_ms_15_bones": r15["cpu_ms"],
		"memory_bytes_15_bones": maxi(0, m1_15 - m0_15),
		"cpu_ms_65_bones": r65["cpu_ms"],
		"memory_bytes_65_bones": maxi(0, m1_65 - m0_65),
		"bone_count_65": 65,
	}


# --- procedural humanoid and analytical root-motion walk ----------------------------------------------------------


func _build_humanoid(extra_bones: int) -> Skeleton3D:
	const BONES := [
		["hips", -1, Vector3(0.0, 0.92, 0.0)],
		["spine", 0, Vector3(0.0, 0.18, 0.0)],
		["chest", 1, Vector3(0.0, 0.22, 0.0)],
		["neck", 2, Vector3(0.0, 0.18, 0.0)],
		["head", 3, Vector3(0.0, 0.10, 0.0)],
		["upper_arm_l", 2, Vector3(0.20, 0.12, 0.0)],
		["forearm_l", 5, Vector3(0.0, -0.28, 0.0)],
		["upper_arm_r", 2, Vector3(-0.20, 0.12, 0.0)],
		["forearm_r", 7, Vector3(0.0, -0.28, 0.0)],
		["thigh_l", 0, Vector3(0.10, 0.0, 0.0)],
		["shin_l", 9, Vector3(0.0, -L1, 0.0)],
		["foot_l", 10, Vector3(0.0, -L2, 0.0)],
		["thigh_r", 0, Vector3(-0.10, 0.0, 0.0)],
		["shin_r", 12, Vector3(0.0, -L1, 0.0)],
		["foot_r", 13, Vector3(0.0, -L2, 0.0)],
	]
	var skel := Skeleton3D.new()
	skel.name = "Skeleton3D"
	for spec: Array in BONES:
		var idx := skel.add_bone(str(spec[0]))
		var parent_id := int(spec[1])
		if parent_id >= 0:
			skel.set_bone_parent(idx, parent_id)
		skel.set_bone_rest(idx, Transform3D(Basis.IDENTITY, spec[2] as Vector3))
	for e in extra_bones:
		var idx := skel.add_bone("extra_%02d" % e)
		var parent_id := 6 if e % 2 == 0 else 8
		skel.set_bone_parent(idx, parent_id)
		skel.set_bone_rest(idx, Transform3D(Basis.IDENTITY, Vector3(0.0, -0.02 * float((e % 5) + 1), 0.0)))
	return skel


## Generates an analytical root-motion walk cycle with exact 2-link leg IK.
## `faults` may specify: slide_m, penetration_m, loop_deg, neck_deg, forearm_hyper_deg, pop_rot_deg, pop_pos_m.
func _build_walk(duration: float, cycles: int, faults: Dictionary) -> Animation:
	var anim := Animation.new()
	anim.length = duration
	anim.loop_mode = Animation.LOOP_LINEAR
	var t_hips := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(t_hips, NodePath("Skeleton3D:hips"))
	anim.track_set_interpolation_type(t_hips, Animation.INTERPOLATION_LINEAR)

	var rot_names := [
		"spine", "chest", "neck", "upper_arm_l", "forearm_l", "upper_arm_r", "forearm_r",
		"thigh_l", "shin_l", "foot_l", "thigh_r", "shin_r", "foot_r",
	]
	var rtracks := {}
	for bname: String in rot_names:
		var tr := anim.add_track(Animation.TYPE_ROTATION_3D)
		anim.track_set_path(tr, NodePath("Skeleton3D:%s" % bname))
		anim.track_set_interpolation_type(tr, Animation.INTERPOLATION_LINEAR)
		rtracks[bname] = tr

	var slide_m := float(faults.get("slide_m", 0.0))
	var pen_m := float(faults.get("penetration_m", 0.0))
	var loop_deg := float(faults.get("loop_deg", 0.0))
	var neck_deg := float(faults.get("neck_deg", 0.0))
	var forearm_hyper := float(faults.get("forearm_hyper_deg", 0.0))
	var pop_rot_deg := float(faults.get("pop_rot_deg", 0.0))
	var pop_pos_m := float(faults.get("pop_pos_m", 0.0))

	var keys := maxi(60, 60 * cycles)
	for k in keys + 1:
		var frac := float(k) / float(keys)
		var t := frac * duration
		var u := fposmod(frac * float(cycles), 1.0)
		var z_hip := STRIDE_M * frac * float(cycles)
		var y_hip := 0.84 + 0.025 * sin(2.0 * TAU * u - PI * 0.5)
		var y_pop := _step_then_ease(frac, 0.30, 0.45, 0.85, pop_pos_m)
		anim.position_track_insert_key(t_hips, t, Vector3(0.0, y_hip + y_pop, z_hip))

		var swing := cos(TAU * u)
		anim.rotation_track_insert_key(rtracks["spine"], t, Quaternion(Vector3.UP, -0.05 * swing))
		anim.rotation_track_insert_key(rtracks["chest"], t, Quaternion(Vector3.UP, -0.08 * swing))
		var neck_ang := deg_to_rad(neck_deg) * _bell(frac, 0.10, 0.90)
		anim.rotation_track_insert_key(rtracks["neck"], t, Quaternion(Vector3.RIGHT, neck_ang))
		anim.rotation_track_insert_key(rtracks["upper_arm_l"], t, Quaternion(Vector3.RIGHT, 0.32 * swing + deg_to_rad(loop_deg) * frac))
		var fl_ang := -0.25 - 0.14 * maxf(-swing, 0.0) + deg_to_rad(forearm_hyper) * _bell(frac, 0.15, 0.85)
		anim.rotation_track_insert_key(rtracks["forearm_l"], t, Quaternion(Vector3.RIGHT, fl_ang))
		anim.rotation_track_insert_key(rtracks["upper_arm_r"], t, Quaternion(Vector3.RIGHT, -0.32 * swing))
		var fr_pop := deg_to_rad(_step_then_ease(frac, 0.40, 0.55, 0.95, pop_rot_deg))
		anim.rotation_track_insert_key(rtracks["forearm_r"], t, Quaternion(Vector3.RIGHT, -0.25 - 0.14 * maxf(swing, 0.0) + fr_pop))

		for leg_idx in 2:
			var tag := "l" if leg_idx == 0 else "r"
			var lu := u if leg_idx == 0 else fposmod(u + 0.5, 1.0)
			var dz := 0.0
			var y_f := 0.0
			if lu <= 0.5:
				dz = 0.25 - STRIDE_M * lu
				y_f = 0.0
				if leg_idx == 0 and slide_m != 0.0 and frac >= 0.05 and frac <= 0.45:
					dz += slide_m * _smoothstep((frac - 0.05) / 0.40)
				elif leg_idx == 0 and slide_m != 0.0 and frac > 0.45:
					dz += slide_m
				if leg_idx == 1 and pen_m != 0.0:
					y_f -= pen_m * _bell(frac, 0.65, 0.85)
			else:
				var s := (lu - 0.5) * 2.0
				y_f = 0.12 * sin(PI * s)
				var move_t := clampf((s - 0.08) / 0.84, 0.0, 1.0)
				var z_advance := STRIDE_M * _smootherstep(move_t)
				dz = -0.25 - STRIDE_M * (lu - 0.5) + z_advance
				if leg_idx == 0 and slide_m != 0.0:
					dz += slide_m * (1.0 - _smootherstep(move_t))
			var dy := y_hip - y_f
			var dist := clampf(sqrt(dy * dy + dz * dz), 0.1, L1 + L2 - 0.002)
			var phi := atan2(dz, dy)
			var delta := acos(clampf((L1 * L1 + dist * dist - L2 * L2) / (2.0 * L1 * dist), -1.0, 1.0))
			var knee := PI - acos(clampf((L1 * L1 + L2 * L2 - dist * dist) / (2.0 * L1 * L2), -1.0, 1.0))
			var thigh_p := -(phi + delta)
			var foot_p := -(thigh_p + knee)
			anim.rotation_track_insert_key(rtracks["thigh_" + tag], t, Quaternion(Vector3.RIGHT, thigh_p))
			anim.rotation_track_insert_key(rtracks["shin_" + tag], t, Quaternion(Vector3.RIGHT, knee))
			anim.rotation_track_insert_key(rtracks["foot_" + tag], t, Quaternion(Vector3.RIGHT, foot_p))

	# Insert a sub-millisecond pre-step key so pops stay discontinuous even at 144 fps.
	if pop_rot_deg != 0.0:
		var t_pre := 0.40 * duration - 0.0001
		var u_pre := fposmod(0.40 * float(cycles), 1.0)
		var sw_pre := cos(TAU * u_pre)
		anim.rotation_track_insert_key(rtracks["forearm_r"], t_pre, Quaternion(Vector3.RIGHT, -0.25 - 0.14 * maxf(sw_pre, 0.0)))
	if pop_pos_m != 0.0:
		var t_pre := 0.30 * duration - 0.0001
		var u_pre := fposmod(0.30 * float(cycles), 1.0)
		var y_pre := 0.84 + 0.025 * sin(2.0 * TAU * u_pre - PI * 0.5)
		anim.position_track_insert_key(t_hips, t_pre, Vector3(0.0, y_pre, STRIDE_M * 0.30 * float(cycles)))
	return anim


static func _smoothstep(x: float) -> float:
	var c := clampf(x, 0.0, 1.0)
	return c * c * (3.0 - 2.0 * c)


static func _smootherstep(x: float) -> float:
	var c := clampf(x, 0.0, 1.0)
	return c * c * c * (c * (c * 6.0 - 15.0) + 10.0)


static func _bell(x: float, a: float, b: float) -> float:
	if x <= a or x >= b:
		return 0.0
	var s := sin(PI * (x - a) / (b - a))
	return s * s


static func _step_then_ease(x: float, step_at: float, ease_a: float, ease_b: float, amp: float) -> float:
	if amp == 0.0 or x < step_at:
		return 0.0
	if x <= ease_a:
		return amp
	if x >= ease_b:
		return 0.0
	return amp * (1.0 - _smoothstep((x - ease_a) / (ease_b - ease_a)))


static func _kinds(faults: Array) -> Array[String]:
	var out: Array[String] = []
	for f: Variant in faults:
		var k := str((f as Dictionary).get("kind", ""))
		if not out.has(k):
			out.append(k)
	return out


static func _strip_traces(rep: Dictionary) -> Dictionary:
	var copy := rep.duplicate()
	copy.erase("foot_traces")
	return copy
