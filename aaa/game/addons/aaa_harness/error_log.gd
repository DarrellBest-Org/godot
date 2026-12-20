extends Logger
## Collects every engine and script error and warning of the run, so a test can fail on them.
## The engine may call a logger from any thread: all state sits behind a mutex.

const KEEP := 200

var _mutex := Mutex.new()
var _errors: Array[Dictionary] = []
var _warnings: Array[Dictionary] = []
var _error_count := 0
var _warning_count := 0


func _log_error(function: String, file: String, line: int, code: String, rationale: String,
		_editor_notify: bool, error_type: int, _script_backtraces: Array[ScriptBacktrace]) -> void:
	var entry := {
		"message": rationale if not rationale.is_empty() else code,
		"code": code, "function": function, "file": file, "line": line,
	}
	_mutex.lock()
	if error_type == ERROR_TYPE_WARNING:
		_warning_count += 1
		if _warnings.size() < KEEP:
			_warnings.append(entry)
	else:
		_error_count += 1
		if _errors.size() < KEEP:
			_errors.append(entry)
	_mutex.unlock()


func error_count() -> int:
	_mutex.lock()
	var count := _error_count
	_mutex.unlock()
	return count


func snapshot() -> Dictionary:
	_mutex.lock()
	var result := {
		"error_count": _error_count, "warning_count": _warning_count,
		"errors": _errors.duplicate(true), "warnings": _warnings.duplicate(true),
	}
	_mutex.unlock()
	return result
