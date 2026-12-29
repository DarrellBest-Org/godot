extends SceneTree
## Platform runner for `aaa anim-audit <scene or folder>` (G10).
## Ships with `aaa_platform/gdscripts/` so it runs on any Godot project (`AAA_PROJECT`) via `Godot.run_tool`:
##
##     godot --headless --path <project> --script anim_audit_run.gd -- <request.json>
##
## Loads `res://addons/aaa_motion/anim_audit.gd` when present in the project, or compiles the platform's own
## `anim_audit.gd` from `request["auditor_script"]`. Prints one line: BUILD ANIM_AUDIT {json}.

const SCENE_EXTS := ["tscn", "scn", "glb", "gltf", "fbx"]
const MAX_DIR_DEPTH := 64


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		push_error("usage: anim_audit_run.gd -- <request.json>")
		quit(1)
		return
	var code := _run_request(args[0])
	await process_frame
	quit(code)


func _run_request(request_path: String) -> int:
	if not FileAccess.file_exists(request_path):
		push_error("anim_audit_run: request file not found: %s" % request_path)
		return 1
	var raw_text := FileAccess.get_file_as_string(request_path)
	var parsed: Variant = JSON.parse_string(raw_text)
	if not (parsed is Dictionary):
		push_error("anim_audit_run: invalid request JSON at %s" % request_path)
		return 1
	var req: Dictionary = parsed as Dictionary
	var raw_target: Variant = req.get("target", "")
	var raw_out: Variant = req.get("out", "")
	var raw_cfg: Variant = req.get("config", {})
	var raw_script: Variant = req.get("auditor_script", "")
	if not (raw_target is String) or (raw_target as String).is_empty():
		push_error("anim_audit_run: target must be a non-empty string")
		return 1
	if not (raw_out is String):
		push_error("anim_audit_run: out must be a string")
		return 1
	if not (raw_cfg is Dictionary):
		push_error("anim_audit_run: config must be a JSON object")
		return 1

	var target: String = raw_target as String
	var out_path: String = raw_out as String
	var cfg: Dictionary = raw_cfg as Dictionary
	var script_path: String = raw_script as String if raw_script is String else ""

	var audit_script := _load_auditor_script(script_path)
	if audit_script == null:
		push_error("anim_audit_run: could not load anim_audit.gd")
		return 1
	var auditor: Object = audit_script.new() as Object
	if auditor == null:
		push_error("anim_audit_run: failed to instantiate AaaAnimAudit")
		return 1
	var cfg_err: String = str(auditor.call(&"apply_dict", cfg))
	if cfg_err != "":
		push_error("anim_audit_run: %s" % cfg_err)
		return 1

	var files: Array[String] = []
	var dir := DirAccess.open(target)
	if dir != null:
		_collect_scenes(target, files, 0)
		files.sort()
	elif FileAccess.file_exists(target) or ResourceLoader.exists(target):
		files.append(target)
	else:
		push_error("anim_audit_run: target not found: %s" % target)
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
		var srep_var: Variant = auditor.call(&"audit_scene_root", inst, path)
		mem_peak = maxi(mem_peak, int(Performance.get_monitor(Performance.MEMORY_STATIC)))
		inst.free()
		if not (srep_var is Dictionary):
			load_errors.append(path)
			continue
		var srep: Dictionary = srep_var as Dictionary
		all_ok = all_ok and bool(srep.get("ok", false))
		all_passed = all_passed and bool(srep.get("passed", false))
		for c: Variant in (srep.get("clips", []) as Array):
			all_clips.append(c as Dictionary)
		for f: Variant in (srep.get("faults", []) as Array):
			all_faults.append(f as Dictionary)

	var elapsed_ms := (Time.get_ticks_usec() - t0_usec) / 1000.0
	var summary := {
		"foot_slide": 0, "ground_penetration": 0, "loop_mismatch": 0,
		"joint_limit": 0, "pop": 0, "non_finite": 0,
	}
	for fd: Dictionary in all_faults:
		var k: String = str(fd.get("kind", ""))
		summary[k] = int(summary.get(k, 0)) + 1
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
		"summary": summary,
		"cpu_ms": elapsed_ms,
		"memory_bytes": maxi(0, mem_peak - mem_start),
	}
	if out_path != "":
		var wf := FileAccess.open(out_path, FileAccess.WRITE)
		if wf == null:
			push_error("anim_audit_run: cannot write %s" % out_path)
			return 1
		wf.store_string(JSON.stringify(full))
		wf.close()
	print("BUILD ANIM_AUDIT " + JSON.stringify({
		"ok": full["ok"], "passed": full["passed"], "files_scanned": full["files_scanned"],
		"clip_count": full["clip_count"], "fault_count": full["fault_count"],
		"load_errors": load_errors.size(), "cpu_ms": full["cpu_ms"],
		"memory_bytes": full["memory_bytes"], "out": out_path,
	}))
	return 0


func _load_auditor_script(fallback_path: String) -> GDScript:
	const IN_PROJECT := "res://addons/aaa_motion/anim_audit.gd"
	if ResourceLoader.exists(IN_PROJECT):
		var loaded: Resource = load(IN_PROJECT)
		if loaded is GDScript:
			return loaded as GDScript
	if fallback_path != "" and FileAccess.file_exists(fallback_path):
		var src := FileAccess.get_file_as_string(fallback_path)
		if not src.is_empty():
			# Strip top-level `class_name` so dynamic reload never conflicts with or depends on ScriptServer's
			# global class cache in external projects.
			var lines := src.split("\n")
			var filtered := PackedStringArray()
			for line in lines:
				if not line.begins_with("class_name "):
					filtered.append(line)
			var gd := GDScript.new()
			gd.source_code = "\n".join(filtered)
			var err := gd.reload()
			if err == OK:
				return gd
			push_error("anim_audit_run: reload failed (%d) for %s" % [err, fallback_path])
	return null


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
