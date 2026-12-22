class_name AaaSaveMigrations
extends RefCounted
## Registry of single-version save migrations (`n -> n + 1`) as Callables.
##
## Each step callable takes `(sections: Dictionary, header: Dictionary)` (deep copies owned by the step) and returns
## `{"ok": true, "sections": new_sections, "header": new_header}` (omitting either keeps the mutated copy) or
## `{"ok": false, "error": reason}`. Missing steps (`ERR_MISSING_STEP`), newer files (`ERR_NEWER_VERSION`) and
## failing steps (`ERR_STEP_FAILED`) each return their own error code and leave the file on disk untouched.

const ERR_INVALID_VERSION := "invalid_version"
const ERR_NEWER_VERSION := "newer_version"
const ERR_MISSING_STEP := "missing_step"
const ERR_STEP_FAILED := "step_failed"

var _steps: Dictionary[int, Callable] = {}


## Registers a migration callable stepping `from_version -> from_version + 1`.
func register(from_version: int, step: Callable) -> Dictionary:
	if from_version < 1:
		return {"ok": false, "code": ERR_INVALID_VERSION, "error": "from_version must be >= 1"}
	if not step.is_valid():
		return {"ok": false, "code": "invalid_step", "error": "migration callable is not valid"}
	if _steps.has(from_version):
		return {"ok": false, "code": "duplicate_step", "error": "step from version %d already registered" % from_version}
	_steps[from_version] = step
	return {"ok": true}


func has_step(from_version: int) -> bool:
	return _steps.has(from_version)


## Checks whether a complete chain exists from `from_version` to `target_version` without running steps.
func can_migrate(from_version: int, target_version: int) -> Dictionary:
	if from_version < 1 or target_version < 1:
		return {"ok": false, "code": ERR_INVALID_VERSION, "error": "versions must be >= 1"}
	if from_version > target_version:
		return {"ok": false, "code": ERR_NEWER_VERSION, "file_version": from_version,
				"target_version": target_version,
				"error": "save version %d is newer than supported version %d" % [from_version, target_version]}
	for ver in range(from_version, target_version):
		if not _steps.has(ver):
			return {"ok": false, "code": ERR_MISSING_STEP, "from_version": ver, "to_version": ver + 1,
					"error": "missing migration step %d -> %d" % [ver, ver + 1]}
	return {"ok": true}


## Runs all registered steps from `from_version` to `target_version` on deep copies; never mutates inputs on failure.
func migrate(from_version: int, target_version: int, sections: Dictionary, header: Dictionary = {}) -> Dictionary:
	var check := can_migrate(from_version, target_version)
	if not check["ok"]:
		return check
	var cur_sections: Dictionary = sections.duplicate(true)
	var cur_header: Dictionary = header.duplicate(true)
	var steps_run: Array[int] = []
	for ver in range(from_version, target_version):
		var raw: Variant = _steps[ver].call(cur_sections, cur_header)
		if raw is not Dictionary or not (raw as Dictionary).has("ok") or typeof(raw["ok"]) != TYPE_BOOL:
			return {"ok": false, "code": ERR_STEP_FAILED, "from_version": ver, "to_version": ver + 1,
					"error": "migration step %d -> %d returned an invalid result" % [ver, ver + 1]}
		var step_res := raw as Dictionary
		if not step_res["ok"]:
			return {"ok": false, "code": ERR_STEP_FAILED, "from_version": ver, "to_version": ver + 1,
					"error": String(step_res.get("error", "migration step %d -> %d failed" % [ver, ver + 1]))}
		var next_s: Variant = step_res.get("sections", cur_sections)
		var next_h: Variant = step_res.get("header", cur_header)
		if next_s is not Dictionary or next_h is not Dictionary:
			return {"ok": false, "code": ERR_STEP_FAILED, "from_version": ver, "to_version": ver + 1,
					"error": "migration step %d -> %d must return Dictionary sections and header" % [ver, ver + 1]}
		cur_sections = next_s as Dictionary
		cur_header = next_h as Dictionary
		steps_run.append(ver)
	return {"ok": true, "from_version": from_version, "to_version": target_version,
			"steps_run": steps_run, "sections": cur_sections, "header": cur_header}


## Loads `path` via `save_file` and migrates it to `target_version`. Any error leaves the file untouched; when
## `rewrite_on_success` is true and migration ran, atomically writes the migrated save (backing up the old one).
func load_and_migrate(
	save_file: RefCounted, path: String, target_version: int,
	rewrite_on_success: bool = false, fallback_to_backup: bool = true
) -> Dictionary:
	var loaded: Dictionary = save_file.call(&"load_file", path, fallback_to_backup)
	if not loaded["ok"]:
		return loaded
	var file_ver: int = loaded["format_version"]
	var mig := migrate(file_ver, target_version, loaded["sections"], loaded["header"])
	if not mig["ok"]:
		mig.merge({"path": path, "loaded_from": loaded["loaded_from"]}, true)
		return mig
	var rewritten := false
	if rewrite_on_success and file_ver < target_version:
		var saved: Dictionary = save_file.call(&"save_file", path, mig["sections"], mig["header"], target_version)
		if not saved["ok"]:
			return saved
		rewritten = true
	return {"ok": true, "path": path, "loaded_from": loaded["loaded_from"], "used_backup": loaded["used_backup"],
			"original_version": file_ver, "format_version": target_version, "game_version": loaded["game_version"],
			"steps_run": mig["steps_run"], "sections": mig["sections"], "header": mig["header"], "rewritten": rewritten}
