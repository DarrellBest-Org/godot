extends SceneTree
## Headless verification harness and CLI runner for `addons/aaa_motion/anim_audit.gd` (G10):
##
##   Self-check (tests/test_anim_audit.py):
##     godot --headless --path game --script res://addons/aaa_motion/anim_audit_check.gd [-- <work_dir>]
##
##   Audit a scene or folder directly:
##     godot --headless --path game --script res://addons/aaa_motion/anim_audit_check.gd -- audit <request.json>
##
## Prints one line: BUILD ANIM_AUDIT {json}.

const AnimAudit := preload("res://addons/aaa_motion/anim_audit.gd")

const L1 := 0.46
const L2 := 0.46
const STRIDE_M := 1.0
const SCENE_EXTS := ["tscn", "scn", "glb", "gltf", "fbx"]
const MAX_DIR_DEPTH := 64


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


# --- direct audit mode --------------------------------------------------------------------------------------------


func _run_audit_request(request_path: String) -> int:
	if not FileAccess.file_exists(request_path):
		push_error("anim_audit_check: request file not found: %s" % request_path)
		return 1
	var raw_text := FileAccess.get_file_as_string(request_path)
	var parsed: Variant = JSON.parse_string(raw_text)
	if not (parsed is Dictionary):
		push_error("anim_audit_check: invalid request JSON at %s" % request_path)
		return 1
	var req: Dictionary = parsed as Dictionary
	var raw_target: Variant = req.get("target", "")
	var raw_out: Variant = req.get("out", "")
	var raw_cfg: Variant = req.get("config", {})
	if not (raw_target is String) or (raw_target as String).is_empty():
		push_error("anim_audit_check: target must be a non-empty string")
		return 1
	if not (raw_out is String) or not (raw_cfg is Dictionary):
		push_error("anim_audit_check: out must be a string and config must be a Dictionary")
		return 1
	var target: String = raw_target as String
	var out_path: String = raw_out as String
	var auditor := AnimAudit.new()
	var cfg_err := auditor.apply_dict(raw_cfg as Dictionary)
	if cfg_err != "":
		push_error("anim_audit_check: %s" % cfg_err)
		return 1

	var files: Array[String] = []
	var dir := DirAccess.open(target)
	if dir != null:
		_collect_scenes(target, files, 0)
		files.sort()
	elif FileAccess.file_exists(target) or ResourceLoader.exists(target):
		files.append(target)
	else:
		push_error("anim_audit_check: target not found: %s" % target)
		return 1

	var t0_usec := Time.get_ticks_usec()
	var mem_start := int(Performance.get_monitor(Performance.MEMORY_STATIC))
	var mem_peak := mem_start
	var all_clips: Array[Dictionary] = []
	var all_faults: Array[Dictionary] = []
	var load_errors: Array[String] = []
	var all_ok := true
	var all_passed := true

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
		mem_peak = maxi(mem_peak, int(Performance.get_monitor(Performance.MEMORY_STATIC)))
		inst.free()
		all_ok = all_ok and bool(srep.get("ok", false))
		all_passed = all_passed and bool(srep.get("passed", false))
		for c: Variant in (srep.get("clips", []) as Array):
			all_clips.append(c as Dictionary)
		for f: Variant in (srep.get("faults", []) as Array):
			all_faults.append(f as Dictionary)

	var elapsed_ms := (Time.get_ticks_usec() - t0_usec) / 1000.0
	var full := {
		"ok": all_ok and load_errors.is_empty(),
		"passed": all_ok and all_passed and load_errors.is_empty() and all_faults.is_empty(),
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
		"memory_bytes": maxi(0, mem_peak - mem_start),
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


func _collect_scenes(folder: String, into: Array[String], depth: int) -> void:
	if depth > MAX_DIR_DEPTH:
		return
	var prefix := folder if folder.ends_with("/") else folder + "/"
	var dir := DirAccess.open(prefix)
	if dir == null or dir.file_exists(".gdignore"):
		return
	for sub in dir.get_directories():
		if sub.begins_with(".") or dir.is_link(sub):
			continue
		_collect_scenes(prefix + sub, into, depth + 1)
	for fname in dir.get_files():
		if not dir.is_link(fname) and fname.get_extension().to_lower() in SCENE_EXTS:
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

	# Clock / FPS invariance: 30, 60, and 144 fps (recording exact measured 1 cm and 2 cm slides).
	var fps_checks := {}
	for fps_val: float in [30.0, 60.0, 144.0]:
		var fa := AnimAudit.new()
		fa.sample_fps = fps_val
		fa.include_traces = true
		var rc := fa.audit_animation(skel, clean_anim, "walk_clean")
		var r1 := fa.audit_animation(skel, slide_1cm_anim, "walk_slide_1cm")
		var r2 := fa.audit_animation(skel, slide_2cm_anim, "walk_slide_2cm")
		var rp := fa.audit_animation(skel, pop_rot_anim, "walk_pop_rot")
		var tr1: Dictionary = r1.get("foot_traces", {}) as Dictionary
		var tr2: Dictionary = r2.get("foot_traces", {}) as Dictionary
		var fl1: Dictionary = tr1.get("foot_l", {}) as Dictionary
		var fl2: Dictionary = tr2.get("foot_l", {}) as Dictionary
		fps_checks[str(int(fps_val))] = {
			"clean_passed": rc["passed"],
			"slide_1cm_passed": r1["passed"],
			"slide_1cm_measured_m": float(fl1.get("max_slide_m", -1.0)),
			"slide_2cm_passed": r2["passed"],
			"slide_2cm_measured_m": float(fl2.get("max_slide_m", -1.0)),
			"slide_2cm_kinds": _kinds(r2["faults"]),
			"pop_passed": rp["passed"],
			"pop_kinds": _kinds(rp["faults"]),
		}

	# Pure planted-foot 1 cm slide (direct bone translation, zero IK chord error) to verify the measure independently.
	var exact_1cm_skel := Skeleton3D.new()
	exact_1cm_skel.name = "Skeleton3D"
	var ef := exact_1cm_skel.add_bone("foot_l")
	exact_1cm_skel.set_bone_rest(ef, Transform3D.IDENTITY)
	var exact_1cm_anim := Animation.new()
	exact_1cm_anim.length = 1.0
	exact_1cm_anim.loop_mode = Animation.LOOP_NONE
	var ef_tr := exact_1cm_anim.add_track(Animation.TYPE_POSITION_3D)
	exact_1cm_anim.track_set_path(ef_tr, NodePath("Skeleton3D:foot_l"))
	exact_1cm_anim.position_track_insert_key(ef_tr, 0.0, Vector3(0.0, 0.0, 0.0))
	exact_1cm_anim.position_track_insert_key(ef_tr, 1.0, Vector3(0.0, 0.0, 0.01))
	var exact_1cm_rep := auditor.audit_animation(exact_1cm_skel, exact_1cm_anim, "exact_1cm")
	var exact_1cm_tr: Dictionary = (exact_1cm_rep.get("foot_traces", {}) as Dictionary).get("foot_l", {}) as Dictionary
	var exact_1cm_measured_m := float(exact_1cm_tr.get("max_slide_m", -1.0))
	exact_1cm_skel.free()

	# Edge cases + regression checks for every code-review finding.
	var edges := _check_edges(skel, clean_anim, slide_1cm_anim, slide_2cm_anim)
	var regressions := _check_regressions(skel, pen_anim)

	# Debug mesh (on-demand, zero _process) + respects reported ground_penetration faults (no hardcoded 0.005 m).
	var dbg_good := AnimAudit.build_debug_mesh(clean_rep)
	var dbg_bad := AnimAudit.build_debug_mesh(slide_2cm_rep)
	var dbg_pen_hit := AnimAudit.build_debug_mesh(pen_rep)
	var loose_pen_a := AnimAudit.new()
	loose_pen_a.max_penetration_m = 0.06
	loose_pen_a.include_traces = true
	var loose_pen_rep := loose_pen_a.audit_animation(skel, pen_anim, "walk_pen_loose")
	var dbg_pen_ok := AnimAudit.build_debug_mesh(loose_pen_rep)
	var dbg_mat := dbg_pen_hit.surface_get_material(0) if dbg_pen_hit.get_surface_count() > 0 else null
	var dbg_info := {
		"good_surfaces": dbg_good.get_surface_count(),
		"good_verts": (dbg_good.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size() if dbg_good.get_surface_count() > 0 else 0,
		"bad_surfaces": dbg_bad.get_surface_count(),
		"bad_verts": (dbg_bad.surface_get_arrays(0)[Mesh.ARRAY_VERTEX] as PackedVector3Array).size() if dbg_bad.get_surface_count() > 0 else 0,
		"mat_unshaded": dbg_mat is StandardMaterial3D and (dbg_mat as StandardMaterial3D).shading_mode == BaseMaterial3D.SHADING_MODE_UNSHADED,
		"mat_vertex_color": dbg_mat is StandardMaterial3D and (dbg_mat as StandardMaterial3D).vertex_color_use_as_albedo,
		"good_green_plant": _count_color(dbg_good, AnimAudit.DEBUG_COLOR_PLANT),
		"good_red_slide": _count_color(dbg_good, AnimAudit.DEBUG_COLOR_SLIDE),
		"bad_red_slide": _count_color(dbg_bad, AnimAudit.DEBUG_COLOR_SLIDE),
		"pen_fault_magenta": _count_color(dbg_pen_hit, AnimAudit.DEBUG_COLOR_PENETRATION),
		"pen_nonfault_magenta": _count_color(dbg_pen_ok, AnimAudit.DEBUG_COLOR_PENETRATION),
	}

	# Scene & multi-skeleton audit + optional saved scene for CLI/tool end-to-end test.
	var scene_check := _check_scene(clean_anim, slide_2cm_anim, work_dir)

	# 10 s clip performance and peak working-memory benchmark (15 bones and all-65-animated bones at 60 fps).
	var bench := _check_benchmark_10s(skel)

	skel.free()

	var s1_tr: Dictionary = (slide_1cm_rep.get("foot_traces", {}) as Dictionary).get("foot_l", {}) as Dictionary
	var s2_tr: Dictionary = (slide_2cm_rep.get("foot_traces", {}) as Dictionary).get("foot_l", {}) as Dictionary
	return {
		"ok": true,
		"cpu_ms": bench["cpu_ms_65_bones"],
		"memory_bytes": bench["memory_bytes_65_bones"],
		"clean": _strip_traces(clean_rep),
		"slide_1cm": _strip_traces(slide_1cm_rep),
		"slide_1cm_measured_m": float(s1_tr.get("max_slide_m", -1.0)),
		"exact_1cm_passed": exact_1cm_rep["passed"],
		"exact_1cm_measured_m": exact_1cm_measured_m,
		"slide_2cm": _strip_traces(slide_2cm_rep),
		"slide_2cm_measured_m": float(s2_tr.get("max_slide_m", -1.0)),
		"penetration": _strip_traces(pen_rep),
		"open_loop": _strip_traces(loop_rep),
		"joint_limit": _strip_traces(jlim_rep),
		"joint_limit_signed": _strip_traces(jlim_signed_rep),
		"pop_rot": _strip_traces(pop_rot_rep),
		"pop_pos": _strip_traces(pop_pos_rep),
		"fps_checks": fps_checks,
		"edges": edges,
		"regressions": regressions,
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

	# Malformed config dictionaries (Finding 4): must return validation errors without throwing.
	var bad_dicts := [
		{"sample_fps": null},
		{"stride_velocity": [1.0, 2.0]},
		{"foot_bones": "foot_l"},
		{"joint_limits": {"shin_l": {"max_angle_deg": null}}},
		{"joint_limits": {"shin_l": {"min": [null, 0.0, 0.0], "max": [1.0, 1.0, 1.0]}}},
	]
	var all_bad_dicts_refused := true
	for bd: Dictionary in bad_dicts:
		var ba: RefCounted = AnimAudit.from_dict(bd)
		var bres: Dictionary = ba.call(&"audit_animation", skel, clean_anim, "bd") as Dictionary
		if bool(bres.get("ok", false)):
			all_bad_dicts_refused = false

	# Dynamic reload without global `class_name` (as anim_audit_run.gd does in external AAA_PROJECT projects).
	var dynamic_reload_ok := false
	var raw_src := FileAccess.get_file_as_string("res://addons/aaa_motion/anim_audit.gd")
	if not raw_src.is_empty():
		var src_lines := raw_src.split("\n")
		var kept := PackedStringArray()
		for ln in src_lines:
			if not ln.begins_with("class_name "):
				kept.append(ln)
		var dyn := GDScript.new()
		dyn.source_code = "\n".join(kept)
		if dyn.reload() == OK:
			var inst: Object = dyn.new() as Object
			if inst != null:
				var dres: Dictionary = inst.call(&"audit_animation", skel, clean_anim, "dyn") as Dictionary
				dynamic_reload_ok = bool(dres.get("ok", false)) and bool(dres.get("passed", false))

	# Huge clip length (Finding 10): must refuse before allocating multi-GB buffers.
	var huge_anim := Animation.new()
	huge_anim.length = 1.0e8
	var r_huge := a.audit_animation(skel, huge_anim, "huge")

	# Non-finite and degenerate keyframes in position AND rotation tracks (Finding 1): zero Godot ERRORs.
	var nan_anim := _build_walk(1.0, 1, {})
	var t_pos := nan_anim.find_track(NodePath("Skeleton3D:hips"), Animation.TYPE_POSITION_3D)
	if t_pos >= 0:
		nan_anim.position_track_insert_key(t_pos, 0.5, Vector3(0.0, NAN, 0.5))
	var t_chest := nan_anim.find_track(NodePath("Skeleton3D:chest"), Animation.TYPE_ROTATION_3D)
	if t_chest >= 0:
		nan_anim.rotation_track_insert_key(t_chest, 0.25, Quaternion(INF, 0.0, 0.0, 1.0))
	var t_spine := nan_anim.find_track(NodePath("Skeleton3D:spine"), Animation.TYPE_ROTATION_3D)
	if t_spine >= 0:
		nan_anim.rotation_track_insert_key(t_spine, 0.4, Quaternion(0.0, 0.0, 0.0, 0.0))
	var r_nan_keys := a.audit_animation(skel, nan_anim, "nan_keys")
	var nf_bones: Array[String] = []
	for f: Variant in (r_nan_keys["faults"] as Array):
		var fd: Dictionary = f as Dictionary
		if str(fd.get("kind", "")) == "non_finite":
			nf_bones.append(str(fd.get("bone", "")))
	nf_bones.sort()

	# Finite unnormalized rotation key (Finding 1): handled via safe normalized slerp without Godot ERROR.
	var unnorm_anim := _build_walk(1.0, 1, {})
	var t_head := unnorm_anim.add_track(Animation.TYPE_ROTATION_3D)
	unnorm_anim.track_set_path(t_head, NodePath("Skeleton3D:head"))
	unnorm_anim.rotation_track_insert_key(t_head, 0.0, Quaternion(0.0, 0.0, 0.0, 2.0))
	unnorm_anim.rotation_track_insert_key(t_head, 1.0, Quaternion(0.0, 0.0, 0.0, 2.0))
	var r_unnorm := a.audit_animation(skel, unnorm_anim, "unnorm")

	# Track with keys only past anim.length (Finding 5): skipped cleanly without Godot ERROR.
	var past_anim := _build_walk(1.0, 1, {})
	var t_past := past_anim.add_track(Animation.TYPE_ROTATION_3D)
	past_anim.track_set_path(t_past, NodePath("Skeleton3D:head"))
	past_anim.rotation_track_insert_key(t_past, 2.5, Quaternion(Vector3.UP, 0.3))
	var r_past := a.audit_animation(skel, past_anim, "past_len")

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
		"bad_dicts_refused": all_bad_dicts_refused,
		"dynamic_reload_ok": dynamic_reload_ok,
		"huge_duration_refused": not r_huge["ok"],
		"nan_keys_bones": nf_bones,
		"unnorm_rot_passed": r_unnorm["ok"] and r_unnorm["passed"],
		"keys_past_length_passed": r_past["ok"] and r_past["passed"],
		"two_instances_independent": (not r_strict["passed"]) and r_loose["passed"] and (not r_strict_2["passed"]),
		"deterministic": deterministic,
		"skeleton_untouched": untouched,
	}


func _check_regressions(skel: Skeleton3D, _pen_anim: Animation) -> Dictionary:
	# Finding 3: joint bent to (-110 deg X, +1 deg Y) passes [-150, -20, -20]..[5, 20, 20] (no YXZ gimbal flip).
	var deep_flex := _build_walk(1.0, 1, {})
	var t_fl := deep_flex.find_track(NodePath("Skeleton3D:forearm_l"), Animation.TYPE_ROTATION_3D)
	for k in 61:
		var frac := float(k) / 60.0
		var bell := _bell(frac, 0.10, 0.90)
		var q := Quaternion(Vector3.RIGHT, deg_to_rad(-110.0 * bell)) * Quaternion(Vector3.UP, deg_to_rad(1.0 * bell))
		deep_flex.rotation_track_insert_key(t_fl, frac, q.normalized())
	var gimbal_a := AnimAudit.new()
	gimbal_a.joint_limits = {"forearm_l": {"min": [-150.0, -20.0, -20.0], "max": [5.0, 20.0, 20.0]}}
	var r_gimbal := gimbal_a.audit_animation(skel, deep_flex, "deep_flex")

	# Finding 6: 0.01 cm-scale rig and Z-up -90 deg X rig loop closure + loop pos/scale faults.
	var cm_skel := _build_humanoid(0, 100.0)
	var cm_walk := _build_walk(1.0, 1, {"pos_scale": 100.0})
	var cm_xf := Transform3D(Basis.from_scale(Vector3(0.01, 0.01, 0.01)), Vector3.ZERO)
	var r_cm_clean := AnimAudit.new().audit_animation(cm_skel, cm_walk, "cm_clean", cm_xf)
	var cm_bad := _build_walk(1.0, 1, {"pos_scale": 100.0, "loop_pos_y_m": 0.03})
	var r_cm_bad := AnimAudit.new().audit_animation(cm_skel, cm_bad, "cm_bad", cm_xf)
	cm_skel.free()

	var zup_skel := Skeleton3D.new()
	zup_skel.name = "Skeleton3D"
	var zb := zup_skel.add_bone("hips")
	zup_skel.set_bone_rest(zb, Transform3D.IDENTITY)
	var zup_anim := Animation.new()
	zup_anim.length = 1.0
	zup_anim.loop_mode = Animation.LOOP_LINEAR
	var zt := zup_anim.add_track(Animation.TYPE_POSITION_3D)
	zup_anim.track_set_path(zt, NodePath("Skeleton3D:hips"))
	# With skeleton_xform = Rx(-90 deg), local (0, -1, 0) maps to world (0, 0, +1) (horizontal stride).
	zup_anim.position_track_insert_key(zt, 0.0, Vector3(0.0, 0.0, 0.9))
	zup_anim.position_track_insert_key(zt, 1.0, Vector3(0.0, -1.0, 0.9))
	var zup_xf := Transform3D(Basis(Vector3.RIGHT, -PI * 0.5), Vector3.ZERO)
	var r_zup := AnimAudit.new().audit_animation(zup_skel, zup_anim, "zup_root_motion", zup_xf)
	zup_skel.free()

	var loop_pos_anim := _build_walk(1.0, 1, {"loop_pos_y_m": 0.04})
	var r_loop_pos := AnimAudit.new().audit_animation(skel, loop_pos_anim, "loop_pos")
	var loop_scl_anim := _build_walk(1.0, 1, {"loop_scale_delta": 0.2})
	var r_loop_scl := AnimAudit.new().audit_animation(skel, loop_scl_anim, "loop_scl")

	# Finding 7a: in-place walk with stride_velocity and allow_root_motion_xz = false.
	var inplace_anim := _build_walk(1.0, 1, {"in_place": true})
	var inplace_a := AnimAudit.new()
	inplace_a.stride_velocity = Vector3(0.0, 0.0, STRIDE_M)
	inplace_a.allow_root_motion_xz = false
	var r_inplace := inplace_a.audit_animation(skel, inplace_anim, "inplace_clean")

	# Finding 7b: loop-seam foot slide (1.1 cm before seam + 1.1 cm after seam = 2.2 cm total; neither half > 1.5 cm).
	var seam_slide_anim := _build_walk(1.0, 1, {"phase_shift": 0.25, "seam_slide_half_m": 0.011})
	var r_seam_slide := AnimAudit.new().audit_animation(skel, seam_slide_anim, "seam_slide")

	# Finding 7c: multi-root skeleton where bone 0 is stationary root_ik and bone 1 (hips, parent -1) has root motion.
	var multi_root := _build_humanoid(0, 1.0, true)
	var r_multi_root := AnimAudit.new().audit_animation(multi_root, _build_walk(1.0, 1, {}), "multi_root")
	multi_root.free()

	return {
		"gimbal_deep_flex_passed": r_gimbal["passed"] and (r_gimbal["faults"] as Array).is_empty(),
		"cm_scale_clean_passed": r_cm_clean["passed"],
		"cm_scale_bad_kinds": _kinds(r_cm_bad["faults"]),
		"zup_root_motion_passed": r_zup["passed"],
		"loop_pos_kinds": _kinds(r_loop_pos["faults"]),
		"loop_scale_kinds": _kinds(r_loop_scl["faults"]),
		"inplace_stride_passed": r_inplace["passed"],
		"seam_slide_passed": r_seam_slide["passed"],
		"seam_slide_faults": r_seam_slide["faults"],
		"multi_root_passed": r_multi_root["passed"],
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

	# Finding 8: multi-skeleton scene under one AnimationPlayer + player with absolute root_node outside SceneTree.
	var multi := Node3D.new()
	multi.name = "Duo"
	var skel_a := _build_humanoid(0)
	skel_a.name = "SkelA"
	multi.add_child(skel_a)
	var skel_b := _build_humanoid(0)
	skel_b.name = "SkelB"
	multi.add_child(skel_b)
	var m_player := AnimationPlayer.new()
	m_player.name = "DuoPlayer"
	var m_lib := AnimationLibrary.new()
	var combined := _build_walk(1.0, 1, {"skel_node": "SkelA"})
	var bad_b := _build_walk(1.0, 1, {"skel_node": "SkelB", "slide_m": 0.02})
	for ti in bad_b.get_track_count():
		bad_b.copy_track(ti, combined)
	m_lib.add_animation(&"duo_walk", combined)
	m_player.add_animation_library(&"", m_lib)
	multi.add_child(m_player)
	var abs_player := AnimationPlayer.new()
	abs_player.name = "AbsPlayer"
	abs_player.root_node = NodePath("/root/DoesNotExist")
	multi.add_child(abs_player)
	var mrep := auditor.audit_scene_root(multi, "memory://duo")
	var multi_skels: Array[String] = []
	for c: Variant in (mrep["clips"] as Array):
		multi_skels.append(str((c as Dictionary).get("skeleton", "")))
	multi_skels.sort()
	multi.free()

	return {
		"ok": srep["ok"],
		"passed": srep["passed"],
		"clip_count": srep["clip_count"],
		"fault_count": srep["fault_count"],
		"fault_kinds": _kinds(srep["faults"]),
		"saved_scene": saved_path,
		"multi_ok": mrep["ok"],
		"multi_clip_count": mrep["clip_count"],
		"multi_skeletons": multi_skels,
		"multi_fault_count": mrep["fault_count"],
		"multi_fault_kinds": _kinds(mrep["faults"]),
	}


func _check_benchmark_10s(skel_15: Skeleton3D) -> Dictionary:
	var walk_10s_15 := _build_walk(10.0, 10, {})
	var walk_10s_65 := _build_walk(10.0, 10, {"extra_bones": 50})
	var auditor := AnimAudit.new()
	auditor.sample_fps = 60.0
	auditor.include_traces = false
	# Warm up once, then take the best cpu_ms of 3 passes so background load on the machine does not skew timing.
	auditor.audit_animation(skel_15, walk_10s_15, "warm")
	var best_ms_15 := INF
	var r15: Dictionary = {}
	for _pass in 3:
		r15 = auditor.audit_animation(skel_15, walk_10s_15, "walk_10s_15")
		best_ms_15 = minf(best_ms_15, float(r15["cpu_ms"]))

	var skel_65 := _build_humanoid(50)
	auditor.audit_animation(skel_65, walk_10s_65, "warm_65")
	var best_ms_65 := INF
	var r65: Dictionary = {}
	for _pass in 3:
		r65 = auditor.audit_animation(skel_65, walk_10s_65, "walk_10s_65")
		best_ms_65 = minf(best_ms_65, float(r65["cpu_ms"]))
	skel_65.free()
	return {
		"duration_s": 10.0,
		"samples": r65["samples"],
		"tracks_65": walk_10s_65.get_track_count(),
		"passed_15": r15["passed"],
		"passed_65": r65["passed"],
		"cpu_ms_15_bones": best_ms_15,
		"memory_bytes_15_bones": r15["working_memory_bytes"],
		"cpu_ms_65_bones": best_ms_65,
		"memory_bytes_65_bones": r65["working_memory_bytes"],
		"bone_count_65": 65,
	}


# --- procedural humanoid and analytical root-motion walk ----------------------------------------------------------


func _build_humanoid(extra_bones: int, rest_scale: float = 1.0, prepend_static_root: bool = false) -> Skeleton3D:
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
	var offset := 0
	if prepend_static_root:
		var ridx := skel.add_bone("root_ik")
		skel.set_bone_rest(ridx, Transform3D.IDENTITY)
		offset = 1
	for spec: Array in BONES:
		var idx := skel.add_bone(str(spec[0]))
		var parent_id := int(spec[1])
		if parent_id >= 0:
			skel.set_bone_parent(idx, parent_id + offset)
		skel.set_bone_rest(idx, Transform3D(Basis.IDENTITY, (spec[2] as Vector3) * rest_scale))
	for e in extra_bones:
		var idx := skel.add_bone("extra_%02d" % e)
		var parent_id := (6 if e % 2 == 0 else 8) + offset
		skel.set_bone_parent(idx, parent_id)
		skel.set_bone_rest(idx, Transform3D(Basis.IDENTITY, Vector3(0.0, -0.02 * float((e % 5) + 1), 0.0) * rest_scale))
	return skel


## Generates an analytical root-motion (or in-place) walk cycle with exact 2-link leg IK.
func _build_walk(duration: float, cycles: int, opts: Dictionary) -> Animation:
	var anim := Animation.new()
	anim.length = duration
	anim.loop_mode = Animation.LOOP_LINEAR
	var skel_node := str(opts.get("skel_node", "Skeleton3D"))
	var pos_scale := float(opts.get("pos_scale", 1.0))
	var in_place := bool(opts.get("in_place", false))
	var phase_shift := float(opts.get("phase_shift", 0.0))
	var extra_bones := int(opts.get("extra_bones", 0))

	var t_hips := anim.add_track(Animation.TYPE_POSITION_3D)
	anim.track_set_path(t_hips, NodePath("%s:hips" % skel_node))
	anim.track_set_interpolation_type(t_hips, Animation.INTERPOLATION_LINEAR)

	var rot_names := [
		"spine", "chest", "neck", "upper_arm_l", "forearm_l", "upper_arm_r", "forearm_r",
		"thigh_l", "shin_l", "foot_l", "thigh_r", "shin_r", "foot_r",
	]
	for e in extra_bones:
		rot_names.append("extra_%02d" % e)
	var rtracks := {}
	for bname: String in rot_names:
		var tr := anim.add_track(Animation.TYPE_ROTATION_3D)
		anim.track_set_path(tr, NodePath("%s:%s" % [skel_node, bname]))
		anim.track_set_interpolation_type(tr, Animation.INTERPOLATION_LINEAR)
		rtracks[bname] = tr

	var loop_scale_delta := float(opts.get("loop_scale_delta", 0.0))
	var t_chest_scl := -1
	if loop_scale_delta != 0.0:
		t_chest_scl = anim.add_track(Animation.TYPE_SCALE_3D)
		anim.track_set_path(t_chest_scl, NodePath("%s:chest" % skel_node))
		anim.track_set_interpolation_type(t_chest_scl, Animation.INTERPOLATION_LINEAR)

	var slide_m := float(opts.get("slide_m", 0.0))
	var seam_half := float(opts.get("seam_slide_half_m", 0.0))
	var pen_m := float(opts.get("penetration_m", 0.0))
	var loop_deg := float(opts.get("loop_deg", 0.0))
	var loop_pos_y := float(opts.get("loop_pos_y_m", 0.0))
	var neck_deg := float(opts.get("neck_deg", 0.0))
	var forearm_hyper := float(opts.get("forearm_hyper_deg", 0.0))
	var pop_rot_deg := float(opts.get("pop_rot_deg", 0.0))
	var pop_pos_m := float(opts.get("pop_pos_m", 0.0))

	var keys := maxi(60, 60 * cycles)
	for k in keys + 1:
		var frac := float(k) / float(keys)
		var t := frac * duration
		var u := fposmod(frac * float(cycles) + phase_shift, 1.0)
		var z_hip := 0.0 if in_place else STRIDE_M * frac * float(cycles)
		var y_hip := 0.84 + 0.025 * sin(2.0 * TAU * u - PI * 0.5)
		var y_pop := _step_then_ease(frac, 0.30, 0.45, 0.85, pop_pos_m)
		var y_loop := loop_pos_y * frac
		anim.position_track_insert_key(t_hips, t, Vector3(0.0, y_hip + y_pop + y_loop, z_hip) * pos_scale)

		var swing := cos(TAU * u)
		anim.rotation_track_insert_key(rtracks["spine"], t, Quaternion(Vector3.UP, -0.05 * swing))
		anim.rotation_track_insert_key(rtracks["chest"], t, Quaternion(Vector3.UP, -0.08 * swing))
		if t_chest_scl >= 0:
			var sc := 1.0 + loop_scale_delta * frac
			anim.scale_track_insert_key(t_chest_scl, t, Vector3(sc, sc, sc))
		var neck_ang := deg_to_rad(neck_deg) * _bell(frac, 0.10, 0.90)
		anim.rotation_track_insert_key(rtracks["neck"], t, Quaternion(Vector3.RIGHT, neck_ang))
		anim.rotation_track_insert_key(rtracks["upper_arm_l"], t, Quaternion(Vector3.RIGHT, 0.32 * swing + deg_to_rad(loop_deg) * frac))
		var fl_ang := -0.25 - 0.14 * maxf(-swing, 0.0) + deg_to_rad(forearm_hyper) * _bell(frac, 0.15, 0.85)
		anim.rotation_track_insert_key(rtracks["forearm_l"], t, Quaternion(Vector3.RIGHT, fl_ang))
		anim.rotation_track_insert_key(rtracks["upper_arm_r"], t, Quaternion(Vector3.RIGHT, -0.32 * swing))
		var fr_pop := deg_to_rad(_step_then_ease(frac, 0.40, 0.55, 0.95, pop_rot_deg))
		anim.rotation_track_insert_key(rtracks["forearm_r"], t, Quaternion(Vector3.RIGHT, -0.25 - 0.14 * maxf(swing, 0.0) + fr_pop))
		for e in extra_bones:
			var phase_e := 0.06 * sin(TAU * u + float(e) * 0.25)
			anim.rotation_track_insert_key(rtracks["extra_%02d" % e], t, Quaternion(Vector3.RIGHT, phase_e))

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
				elif leg_idx == 0 and slide_m != 0.0 and frac > 0.45 and frac <= 0.50:
					dz += slide_m
				if leg_idx == 0 and seam_half != 0.0:
					# With phase_shift = 0.25, left foot is planted on lu in [0, 0.5] -> frac in [0.75, 1.0] U [0.0, 0.25].
					if frac >= 0.80:
						dz += seam_half * _smoothstep((frac - 0.80) / 0.20)
					elif frac <= 0.20:
						dz += seam_half + seam_half * _smoothstep(frac / 0.20)
					elif frac <= 0.25:
						dz += 2.0 * seam_half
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
				if leg_idx == 0 and seam_half != 0.0:
					dz += (2.0 * seam_half) * (1.0 - _smootherstep(move_t))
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
		var u_pre := fposmod(0.40 * float(cycles) + phase_shift, 1.0)
		var sw_pre := cos(TAU * u_pre)
		anim.rotation_track_insert_key(rtracks["forearm_r"], t_pre, Quaternion(Vector3.RIGHT, -0.25 - 0.14 * maxf(sw_pre, 0.0)))
	if pop_pos_m != 0.0:
		var t_pre := 0.30 * duration - 0.0001
		var u_pre := fposmod(0.30 * float(cycles) + phase_shift, 1.0)
		var y_pre := 0.84 + 0.025 * sin(2.0 * TAU * u_pre - PI * 0.5)
		anim.position_track_insert_key(t_hips, t_pre, Vector3(0.0, y_pre, STRIDE_M * 0.30 * float(cycles)) * pos_scale)
	return anim


## Counts vertices matching `target_col` within 8-bit UNORM quantization tolerance (1.5 / 255):
## Godot's RenderingServer packs Mesh.ARRAY_COLOR as uint8_t(CLAMP(c * 255.0, 0, 255)), which shifts
## non-multiple-of-1/255 floats by up to 1/255 (~0.0039), far above Color.is_equal_approx's 1e-5 epsilon.
static func _count_color(mesh: ArrayMesh, target_col: Color) -> int:
	if mesh.get_surface_count() <= 0:
		return 0
	var colors: PackedColorArray = mesh.surface_get_arrays(0)[Mesh.ARRAY_COLOR]
	const TOL := 1.5 / 255.0
	var hits := 0
	for c in colors:
		if absf(c.r - target_col.r) <= TOL and absf(c.g - target_col.g) <= TOL and absf(c.b - target_col.b) <= TOL:
			hits += 1
	return hits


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
