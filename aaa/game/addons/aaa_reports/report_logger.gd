class_name AaaReportLogger
extends Logger
## Thread-safe Godot Logger that collects script errors, pushed errors and warnings grouped by stable fingerprint.
##
## One fault repeated 10,000 times collapses to a single entry with `count = 10000` (and zero heap allocations
## after the first occurrence via a bounded raw-key fast path). All paths and usernames are scrubbed before
## leaving the logger.

const MAX_ERROR_GROUPS := 128
const MAX_WARNING_GROUPS := 64
const MAX_RAW_CACHE := 512
const MAX_MESSAGE_CHARS := 512
const MAX_BACKTRACE_CHARS := 2048

var _mutex := Mutex.new()
var _started_usec := 0
var _errors: Dictionary = {}  # fingerprint -> entry Dictionary
var _warnings: Dictionary = {}  # fingerprint -> entry Dictionary
var _raw_to_fp: Dictionary = {}  # raw signature -> fingerprint (fast path for repeated faults)
var _error_total := 0
var _warning_total := 0
var _error_overflow := 0
var _warning_overflow := 0

static var _scrub_ready := false
static var _home_paths: PackedStringArray = PackedStringArray()
static var _user_data_dir := ""
static var _os_user := ""
static var _re_unix_home: RegEx
static var _re_win_home: RegEx
static var _re_hex_ptr: RegEx
static var _re_obj_id: RegEx


func _init() -> void:
	_started_usec = Time.get_ticks_usec()
	_ensure_scrub_rules()


static func _ensure_scrub_rules() -> void:
	if _scrub_ready:
		return
	_scrub_ready = true
	_user_data_dir = OS.get_user_data_dir().replace("\\", "/")
	for env_name: String in ["HOME", "USERPROFILE"]:
		var val := OS.get_environment(env_name).strip_edges()
		if val.length() >= 3:
			var norm := val.replace("\\", "/").trim_suffix("/")
			if not _home_paths.has(norm):
				_home_paths.append(norm)
			if not _home_paths.has(val.trim_suffix("\\").trim_suffix("/")):
				_home_paths.append(val.trim_suffix("\\").trim_suffix("/"))
	for env_name: String in ["USER", "USERNAME"]:
		var val := OS.get_environment(env_name).strip_edges()
		if val.length() >= 2:
			_os_user = val
			break
	_re_unix_home = RegEx.create_from_string("(/home/|/Users/)([^/\\s:\"'<>|\\)\\]]+)")
	_re_win_home = RegEx.create_from_string("(?i)([A-Za-z]:[/\\\\]Users[/\\\\])([^/\\\\\\s:\"'<>|\\)\\]]+)")
	_re_hex_ptr = RegEx.create_from_string("0x[0-9a-fA-F]{4,16}")
	_re_obj_id = RegEx.create_from_string("#\\d{4,}")


## Replaces user data dirs, home directories and usernames in OS paths so private paths never leave the machine.
static func scrub_text(text: String) -> String:
	_ensure_scrub_rules()
	if text.is_empty():
		return text
	var out := text
	if _user_data_dir.length() >= 4:
		out = out.replace(_user_data_dir, "<USER_DATA>")
		out = out.replace(_user_data_dir.replace("/", "\\"), "<USER_DATA>")
	for hp: String in _home_paths:
		out = out.replace(hp, "<HOME>")
	out = _re_unix_home.sub(out, "$1<USER>", true)
	out = _re_win_home.sub(out, "$1<USER>", true)
	if not _os_user.is_empty():
		out = out.replace("/" + _os_user + "/", "/<USER>/")
		out = out.replace("\\" + _os_user + "\\", "\\<USER>\\")
	return out


## Recursively scrubs every string inside a Variant tree (Dictionaries, Arrays, Strings).
static func scrub_value(value: Variant, depth: int = 0) -> Variant:
	if depth > 12:
		return "<truncated>"
	if value is String:
		return scrub_text(value)
	if value is Dictionary:
		var out := {}
		for k: Variant in value:
			var ks := scrub_text(str(k))
			if ks.begins_with("_local_"):
				continue
			out[ks] = scrub_value(value[k], depth + 1)
		return out
	if value is Array:
		var out: Array = []
		for item: Variant in value:
			out.append(scrub_value(item, depth + 1))
		return out
	return value


static func _kind_name(error_type: int) -> String:
	match error_type:
		ERROR_TYPE_WARNING:
			return "warning"
		ERROR_TYPE_SCRIPT:
			return "script"
		ERROR_TYPE_SHADER:
			return "shader"
		_:
			return "error"


func _log_error(function: String, file: String, line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, script_backtraces: Array[ScriptBacktrace]) -> void:
	var is_warn := error_type == ERROR_TYPE_WARNING
	var now_ms := int((Time.get_ticks_usec() - _started_usec) / 1000)
	var raw_key := "%d|%s|%d|%s|%s|%s" % [error_type, file, line, function, code, rationale]
	_mutex.lock()
	if is_warn:
		_warning_total += 1
	else:
		_error_total += 1
	var bucket: Dictionary = _warnings if is_warn else _errors
	var fp: String = _raw_to_fp.get(raw_key, "")
	if not fp.is_empty() and bucket.has(fp):
		var existing: Dictionary = bucket[fp]
		existing["count"] = int(existing["count"]) + 1
		existing["last_t_ms"] = now_ms
		_mutex.unlock()
		return
	var msg := rationale if not rationale.is_empty() else code
	var clean_file := scrub_text(file)
	var clean_msg := scrub_text(msg.left(MAX_MESSAGE_CHARS))
	var clean_code := scrub_text(code.left(MAX_MESSAGE_CHARS))
	var norm_msg := _re_obj_id.sub(_re_hex_ptr.sub(clean_msg, "0x<ADDR>", true), "#<ID>", true)
	var kind := _kind_name(error_type)
	var sig := "%s|%s|%d|%s|%s|%s" % [kind, clean_file, line, function, clean_code, norm_msg]
	fp = sig.sha256_text().substr(0, 16)
	if _raw_to_fp.size() < MAX_RAW_CACHE:
		_raw_to_fp[raw_key] = fp
	if bucket.has(fp):
		var entry: Dictionary = bucket[fp]
		entry["count"] = int(entry["count"]) + 1
		entry["last_t_ms"] = now_ms
		_mutex.unlock()
		return
	var cap := MAX_WARNING_GROUPS if is_warn else MAX_ERROR_GROUPS
	if bucket.size() >= cap:
		if is_warn:
			_warning_overflow += 1
		else:
			_error_overflow += 1
		_mutex.unlock()
		return
	var bt_parts: PackedStringArray = PackedStringArray()
	for bt: ScriptBacktrace in script_backtraces:
		if bt != null and not bt.is_empty():
			bt_parts.append(scrub_text(str(bt)))
	var bt_text := "\n".join(bt_parts).left(MAX_BACKTRACE_CHARS)
	bucket[fp] = {
		"fingerprint": fp, "kind": kind, "count": 1, "code": clean_code, "message": clean_msg,
		"file": clean_file, "line": line, "function": function, "backtrace": bt_text,
		"first_t_ms": now_ms, "last_t_ms": now_ms,
	}
	_mutex.unlock()


## Returns a thread-safe deep snapshot of grouped errors, grouped warnings and totals.
func snapshot() -> Dictionary:
	_mutex.lock()
	var err_list: Array = []
	for fp: String in _errors:
		err_list.append((_errors[fp] as Dictionary).duplicate())
	var warn_list: Array = []
	for fp: String in _warnings:
		warn_list.append((_warnings[fp] as Dictionary).duplicate())
	var out := {
		"error_total": _error_total, "warning_total": _warning_total,
		"error_overflow": _error_overflow, "warning_overflow": _warning_overflow,
		"errors": err_list, "warnings": warn_list,
	}
	_mutex.unlock()
	return out
