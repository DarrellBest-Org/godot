class_name AaaCrashReporter
extends RefCounted
## Opt-in, zero-idle-cost crash and error reporter for Godot games.
##
## Efficiency and privacy contract:
## - Free when unused: no autoload and no `_process()` loop; nothing runs until `start_run()` is called.
## - Zero per-frame heap allocation: `record_frame_ms()` writes into a pre-allocated 300-float ring (1.2 KiB)
##   and gates marker flushes to at most 1 write/s (`MIN_FLUSH_INTERVAL_SEC = 1.0 s`), executed off the main
##   thread on `WorkerThreadPool` via atomic write-flush-rename (`active_run.json.tmp` -> `active_run.json`).
## - Non-blocking sends: `start_send_pending()` + `poll_send()` run HTTP uploads on `WorkerThreadPool` without
##   stalling the main thread (`send_pending()` / `wait_send()` are blocking convenience helpers for CLI/tests).
## - Strictly opt-in: `consent_granted` defaults to false; all send calls refuse without opening a socket until
##   `set_consent(true)` is called. `preview_report()` produces the exact scrubbed JSON transmitted.

const ReportLogger := preload("res://addons/aaa_reports/report_logger.gd")

const DEFAULT_STORAGE_DIR := "user://aaa_reports"
const ACTIVE_MARKER := "active_run.json"
const PENDING_DIR := "pending"
const FRAME_RING_SIZE := 300  # 5 s at 60 Hz (1.2 KiB pre-allocated)
const MAX_BREADCRUMBS := 64
const MIN_FLUSH_INTERVAL_SEC := 1.0  # at most 1 periodic write per second
const MAX_LOG_TAIL_LINES := 120
const MAX_LOG_TAIL_BYTES := 16384  # 16 KiB tail cap
const MAX_RESPONSE_BYTES := 65536

var storage_dir := DEFAULT_STORAGE_DIR
var consent_granted := false:
	set(value):
		if not value and _send_job != null:
			_send_job.cancel()
		consent_granted = value
var flush_interval_sec := MIN_FLUSH_INTERVAL_SEC

var _active := false
var _run_id := ""
var _started_utc := ""
var _started_usec := 0
var _version := "0.0.0"
var _build_id := ""
var _scene := ""
var _state: Dictionary = {}
var _settings: Dictionary = {}
var _hardware: Dictionary = {}
var _local_log_path := ""
var _logger: ReportLogger

var _crumbs: Array = []
var _crumb_head := 0
var _crumb_count := 0

var _frame_ring := PackedFloat32Array()
var _frame_idx := 0
var _frame_count := 0
var _frame_total := 0
var _frame_sum := 0.0
var _frame_min := INF
var _frame_max := 0.0

var _last_flush_usec := 0
var _flush_task_id := -1
var _flush_job: _FlushJob
var _flush_count := 0
var _send_task_id := -1
var _send_job: _SendBatchJob


class _FlushJob extends RefCounted:
	## Self-contained atomic writer with no back-reference to AaaCrashReporter.
	var target_path := ""
	var payload: Dictionary = {}
	var ok := false

	func run() -> void:
		var dir := target_path.get_base_dir()
		if not dir.is_empty():
			if FileAccess.file_exists(dir):
				return
			if not DirAccess.dir_exists_absolute(dir) and DirAccess.make_dir_recursive_absolute(dir) != OK:
				return
		var tmp := target_path + ".tmp"
		var file := FileAccess.open(tmp, FileAccess.WRITE)
		if file == null:
			return
		file.store_buffer(JSON.stringify(payload).to_utf8_buffer())
		file.flush()
		var err := file.get_error()
		file.close()
		if err == OK and DirAccess.rename_absolute(tmp, target_path) == OK:
			ok = true
		elif FileAccess.file_exists(tmp):
			DirAccess.remove_absolute(tmp)


class _SendBatchJob extends RefCounted:
	## Self-contained off-main-thread HTTP batch uploader via HTTPClient; no SceneTree dependency.
	var url := ""
	var items: Array[Dictionary] = []  # [{"path": String, "body": PackedByteArray}]
	var timeout_usec := 10_000_000
	var sent := 0
	var failed := 0
	var last_status := 0
	var last_code := ""
	var last_body := ""
	var report_ids: Array[String] = []
	var _gate := Mutex.new()
	var _cancelled := false

	# A request already dispatched may finish. Never resume this batch on a later opt-in.
	func cancel() -> void:
		_gate.lock()
		_cancelled = true
		_gate.unlock()

	func run() -> void:
		var parsed := _parse_url(url)
		if not parsed["ok"]:
			last_code = parsed["code"]
			failed = items.size()
			return
		for item: Dictionary in items:
			var body_bytes: PackedByteArray = item["body"]
			var res := _post_once(parsed, body_bytes, timeout_usec)
			last_status = int(res["status"])
			last_code = str(res["code"])
			last_body = str(res["body"])
			if last_code == "no_consent":
				failed = items.size() - sent
				return
			if bool(res["ok"]):
				sent += 1
				var resp: Variant = JSON.parse_string(last_body)
				var fpath: String = item["path"]
				report_ids.append(str(resp.get("report_id", fpath.get_file())) if resp is Dictionary else fpath.get_file())
				if not fpath.is_empty() and FileAccess.file_exists(fpath):
					DirAccess.remove_absolute(fpath)
			else:
				failed += 1

	func _post_once(parsed: Dictionary, body_bytes: PackedByteArray, limit_usec: int) -> Dictionary:
		var client := HTTPClient.new()
		var tls: TLSOptions = TLSOptions.client() if bool(parsed["tls"]) else null
		var deadline := Time.get_ticks_usec() + limit_usec
		var host: String = parsed["host"]
		var port: int = parsed["port"]
		var path: String = parsed["path"]
		_gate.lock()
		if _cancelled:
			_gate.unlock()
			client.close()
			return {"ok": false, "status": 0, "code": "no_consent", "body": ""}
		var connect_result := client.connect_to_host(host, port, tls)
		_gate.unlock()
		if connect_result != OK:
			return {"ok": false, "status": 0, "code": "connect_failed", "body": ""}
		while Time.get_ticks_usec() < deadline:
			client.poll()
			var st := client.get_status()
			if st == HTTPClient.STATUS_CONNECTED:
				break
			if st in [HTTPClient.STATUS_CANT_RESOLVE, HTTPClient.STATUS_CANT_CONNECT,
					HTTPClient.STATUS_CONNECTION_ERROR, HTTPClient.STATUS_TLS_HANDSHAKE_ERROR,
					HTTPClient.STATUS_DISCONNECTED]:
				return {"ok": false, "status": 0, "code": "connect_error", "body": ""}
			OS.delay_msec(2)
		if client.get_status() != HTTPClient.STATUS_CONNECTED:
			client.close()
			return {"ok": false, "status": 0, "code": "connect_timeout", "body": ""}
		var headers := PackedStringArray(["Content-Type: application/json", "Accept: application/json"])
		_gate.lock()
		if _cancelled:
			_gate.unlock()
			client.close()
			return {"ok": false, "status": 0, "code": "no_consent", "body": ""}
		var request_result := client.request_raw(HTTPClient.METHOD_POST, path, headers, body_bytes)
		_gate.unlock()
		if request_result != OK:
			client.close()
			return {"ok": false, "status": 0, "code": "request_failed", "body": ""}
		while Time.get_ticks_usec() < deadline:
			client.poll()
			if client.get_status() != HTTPClient.STATUS_REQUESTING:
				break
			OS.delay_msec(2)
		if client.get_status() not in [HTTPClient.STATUS_BODY, HTTPClient.STATUS_CONNECTED]:
			client.close()
			return {"ok": false, "status": 0, "code": "response_timeout", "body": ""}
		var status := client.get_response_code()
		var raw := PackedByteArray()
		while client.get_status() == HTTPClient.STATUS_BODY and Time.get_ticks_usec() < deadline:
			client.poll()
			var chunk := client.read_response_body_chunk()
			if chunk.is_empty():
				OS.delay_msec(1)
			elif raw.size() + chunk.size() <= MAX_RESPONSE_BYTES:
				raw.append_array(chunk)
		client.close()
		var ok := status >= 200 and status < 300
		return {"ok": ok, "status": status, "code": "" if ok else "http_%d" % status, "body": raw.get_string_from_utf8()}

	static func _parse_url(raw_url: String) -> Dictionary:
		if raw_url.contains("\r") or raw_url.contains("\n") or raw_url.contains(" ") or raw_url.contains(".."):
			return {"ok": false, "code": "bad_url"}
		var tls := false
		var rest := ""
		if raw_url.begins_with("http://"):
			rest = raw_url.substr(7)
		elif raw_url.begins_with("https://"):
			tls = true
			rest = raw_url.substr(8)
		else:
			return {"ok": false, "code": "bad_url"}
		var slash := rest.find("/")
		var host_port := rest if slash < 0 else rest.substr(0, slash)
		var base_path := "" if slash < 0 else rest.substr(slash).trim_suffix("/")
		var port := 443 if tls else 80
		var host := host_port
		var colon := host_port.rfind(":")
		if colon > 0:
			host = host_port.substr(0, colon)
			port = int(host_port.substr(colon + 1))
		if host.is_empty() or port <= 0 or port > 65535:
			return {"ok": false, "code": "bad_url"}
		var endpoint := base_path if base_path.ends_with("/v1/reports") else base_path + "/v1/reports"
		return {"ok": true, "tls": tls, "host": host, "port": port, "path": endpoint}


func _init(dir: String = DEFAULT_STORAGE_DIR) -> void:
	storage_dir = dir
	_frame_ring.resize(FRAME_RING_SIZE)
	_crumbs.resize(MAX_BREADCRUMBS)
	ReportLogger._ensure_scrub_rules()


## Explicit player opt-in gate. Nothing leaves the machine unless this is set to true.
func set_consent(granted: bool) -> void:
	consent_granted = granted


## Resolved absolute storage path on disk (defaults to `user://aaa_reports`).
func storage_path() -> String:
	return _base_dir()


func _base_dir() -> String:
	return ProjectSettings.globalize_path(storage_dir).simplify_path()


func _marker_path() -> String:
	return _base_dir().path_join(ACTIVE_MARKER)


func _pending_dir() -> String:
	return _base_dir().path_join(PENDING_DIR)


## Starts tracking the current run: collects hardware/settings metadata, attaches Logger, writes active marker.
func start_run(meta: Dictionary = {}, attach_logger: bool = true) -> void:
	if _active:
		end_run()
	_active = true
	_started_usec = Time.get_ticks_usec()
	_started_utc = Time.get_datetime_string_from_system(true) + "Z"
	_run_id = str(meta.get("run_id", "%d-%06x" % [int(Time.get_unix_time_from_system()), randi() & 0xFFFFFF]))
	_version = str(meta.get("version", ProjectSettings.get_setting("application/config/version", "0.0.0")))
	_build_id = str(meta.get("build_id", ""))
	_scene = ReportLogger.scrub_text(str(meta.get("scene", "")))
	var st_v: Variant = ReportLogger.scrub_value(meta.get("state", {}))
	_state = st_v if st_v is Dictionary else {}
	_local_log_path = str(meta.get("log_path", ProjectSettings.get_setting("debug/file_logging/log_path", "")))
	_hardware = _collect_hardware()
	_settings = _collect_default_settings()
	if meta.has("settings") and meta["settings"] is Dictionary:
		for k: Variant in meta["settings"]:
			_settings[str(k)] = ReportLogger.scrub_value(meta["settings"][k])
	_crumb_head = 0
	_crumb_count = 0
	_frame_idx = 0
	_frame_count = 0
	_frame_total = 0
	_frame_sum = 0.0
	_frame_min = INF
	_frame_max = 0.0
	_flush_count = 0
	if attach_logger:
		_logger = ReportLogger.new()
		OS.add_logger(_logger)
	add_breadcrumb("run", "started", {"version": _version, "build_id": _build_id})
	flush_now()


## Marks clean shutdown: waits for in-flight workers, detaches Logger and removes the active run marker.
func end_run() -> void:
	wait_flush()
	if _send_task_id != -1:
		wait_send()
	if _logger != null:
		OS.remove_logger(_logger)
		_logger = null
	_active = false
	var marker := _marker_path()
	if FileAccess.file_exists(marker):
		DirAccess.remove_absolute(marker)


func get_logger() -> ReportLogger:
	return _logger


func flush_count() -> int:
	_reap_flush()
	return _flush_count


## Records one breadcrumb into the fixed-size ring buffer (O(1), bounded memory).
func add_breadcrumb(category: String, message: String, data: Dictionary = {}) -> void:
	var t_ms := int((Time.get_ticks_usec() - _started_usec) / 1000) if _active else 0
	_crumbs[_crumb_head] = {
		"t_ms": t_ms, "category": category, "message": ReportLogger.scrub_text(message.left(256)),
		"data": ReportLogger.scrub_value(data),
	}
	_crumb_head = (_crumb_head + 1) % MAX_BREADCRUMBS
	if _crumb_count < MAX_BREADCRUMBS:
		_crumb_count += 1


func set_scene(scene_path: String) -> void:
	_scene = ReportLogger.scrub_text(scene_path)
	add_breadcrumb("scene", _scene)


func set_state(state_dict: Dictionary) -> void:
	var st_v: Variant = ReportLogger.scrub_value(state_dict)
	_state = st_v if st_v is Dictionary else {}
	add_breadcrumb("state", "updated", _state)


func set_settings(settings_dict: Dictionary) -> void:
	for k: Variant in settings_dict:
		_settings[str(k)] = ReportLogger.scrub_value(settings_dict[k])


## Records one frame duration in ms with zero heap allocation on non-flush frames; flushes at most 1 time/s.
func record_frame_ms(frame_ms: float) -> void:
	_frame_ring[_frame_idx] = frame_ms
	_frame_idx += 1
	if _frame_idx == FRAME_RING_SIZE:
		_frame_idx = 0
	if _frame_count < FRAME_RING_SIZE:
		_frame_count += 1
	_frame_total += 1
	_frame_sum += frame_ms
	if frame_ms < _frame_min:
		_frame_min = frame_ms
	if frame_ms > _frame_max:
		_frame_max = frame_ms
	if not _active:
		return
	if _flush_task_id != -1:
		if not WorkerThreadPool.is_task_completed(_flush_task_id):
			return
		WorkerThreadPool.wait_for_task_completion(_flush_task_id)
		_flush_task_id = -1
		_flush_job = null
		_flush_count += 1
	var now_usec := Time.get_ticks_usec()
	var min_usec := int(maxf(flush_interval_sec, MIN_FLUSH_INTERVAL_SEC) * 1_000_000.0)
	if now_usec - _last_flush_usec >= min_usec:
		_dispatch_flush(now_usec)


## Dispatches one off-main-thread atomic snapshot write if none is in flight (respects 1/s limit unless forced).
func flush_async(force: bool = false) -> bool:
	if not _active:
		return false
	_reap_flush()
	if _flush_task_id != -1:
		return false
	var now_usec := Time.get_ticks_usec()
	var min_usec := int(maxf(flush_interval_sec, MIN_FLUSH_INTERVAL_SEC) * 1_000_000.0)
	if not force and now_usec - _last_flush_usec < min_usec:
		return false
	_dispatch_flush(now_usec)
	return true


## Waits for any in-flight flush, then writes one atomic snapshot off-thread and waits for it to land on disk.
func flush_now() -> bool:
	if not _active:
		return false
	wait_flush()
	_dispatch_flush(Time.get_ticks_usec())
	wait_flush()
	return FileAccess.file_exists(_marker_path())


func wait_flush() -> void:
	if _flush_task_id != -1:
		WorkerThreadPool.wait_for_task_completion(_flush_task_id)
		_flush_task_id = -1
		_flush_job = null
		_flush_count += 1


func _reap_flush() -> void:
	if _flush_task_id != -1 and WorkerThreadPool.is_task_completed(_flush_task_id):
		WorkerThreadPool.wait_for_task_completion(_flush_task_id)
		_flush_task_id = -1
		_flush_job = null
		_flush_count += 1


func _dispatch_flush(now_usec: int) -> void:
	_last_flush_usec = now_usec
	_flush_job = _FlushJob.new()
	_flush_job.target_path = _marker_path()
	_flush_job.payload = _snapshot_active_run()
	_flush_task_id = WorkerThreadPool.add_task(_flush_job.run, false, "AaaCrashReporter flush")


## Checks whether a prior run left an active marker (meaning it crashed). Creates one scrubbed pending crash
## report (breadcrumbs + log tail + engine backtrace), removes the marker only once persisted, and returns it.
func check_previous_run(log_path_override: String = "", active_log_override: String = "") -> Dictionary:
	var marker := _marker_path()
	if not FileAccess.file_exists(marker):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(marker))
	var prev: Dictionary = parsed if parsed is Dictionary else {}
	var log_path := resolve_previous_log_path(log_path_override, str(prev.get("_local_log_path", "")), active_log_override)
	var log_tail := _read_log_tail(log_path)
	var backtrace := extract_backtrace(log_tail)
	var scrubbed_tail := ReportLogger.scrub_text(log_tail)
	var scrubbed_bt := ReportLogger.scrub_text(backtrace)
	var fp := crash_fingerprint(scrubbed_bt, prev)
	var report_id := "crash-%d-%06x" % [int(Time.get_unix_time_from_system()), randi() & 0xFFFFFF]
	var report := {
		"report_id": report_id, "kind": "crash", "fingerprint": fp,
		"version": str(prev.get("version", "0.0.0")), "build_id": str(prev.get("build_id", "")),
		"run_id": str(prev.get("run_id", "")), "started_utc": str(prev.get("started_utc", "")),
		"detected_utc": Time.get_datetime_string_from_system(true) + "Z",
		"scene": ReportLogger.scrub_text(str(prev.get("scene", ""))),
		"state": ReportLogger.scrub_value(prev.get("state", {})),
		"hardware": ReportLogger.scrub_value(prev.get("hardware", {})),
		"settings": ReportLogger.scrub_value(prev.get("settings", {})),
		"frame_times_ms": prev.get("frame_times_ms", {}),
		"breadcrumbs": ReportLogger.scrub_value(prev.get("breadcrumbs", [])),
		"errors": ReportLogger.scrub_value(prev.get("errors", [])),
		"warnings": ReportLogger.scrub_value(prev.get("warnings", [])),
		"error_total": int(prev.get("error_total", 0)),
		"warning_total": int(prev.get("warning_total", 0)),
		"log_tail": scrubbed_tail, "backtrace": scrubbed_bt,
	}
	var job := _FlushJob.new()
	job.target_path = _pending_dir().path_join(report_id + ".json")
	job.payload = report
	job.run()
	if job.ok:
		DirAccess.remove_absolute(marker)
	else:
		report["persisted"] = false
	return report


## Builds an error-summary report from the active run's grouped Logger entries (for opt-in telemetry).
func make_error_report() -> Dictionary:
	var snap := _snapshot_active_run()
	snap.erase("_local_log_path")
	var errs: Array = snap.get("errors", [])
	var fp := str(errs[0]["fingerprint"]) if not errs.is_empty() else ("error|" + _scene).sha256_text().substr(0, 16)
	snap["report_id"] = "err-%d-%06x" % [int(Time.get_unix_time_from_system()), randi() & 0xFFFFFF]
	snap["kind"] = "error"
	snap["fingerprint"] = fp
	return ReportLogger.scrub_value(snap) as Dictionary


## Returns the exact JSON string transmitted for `report` so the game can show the player everything before opt-in.
func preview_report(report: Dictionary) -> String:
	return JSON.stringify(ReportLogger.scrub_value(report), "  ", true)


## Lists pending crash/error reports saved on disk (scrubbed, ready to inspect or send after opt-in).
func pending_reports() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var dir_path := _pending_dir()
	if not DirAccess.dir_exists_absolute(dir_path):
		return out
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return out
	for fname: String in dir.get_files():
		if not fname.ends_with(".json"):
			continue
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(dir_path.path_join(fname)))
		if parsed is Dictionary:
			out.append(parsed)
	return out


## Starts sending all pending reports on WorkerThreadPool without blocking the main thread.
## Returns false with zero network I/O unless `consent_granted` is true (or if already sending / nothing pending).
func start_send_pending(collector_url: String, timeout_s: float = 10.0) -> bool:
	if not consent_granted or _send_task_id != -1:
		return false
	var dir_path := _pending_dir()
	if not DirAccess.dir_exists_absolute(dir_path):
		return false
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return false
	var items: Array[Dictionary] = []
	for fname: String in dir.get_files():
		if not fname.ends_with(".json"):
			continue
		var full := dir_path.path_join(fname)
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(full))
		if parsed is Dictionary:
			items.append({"path": full, "body": preview_report(parsed).to_utf8_buffer()})
	if items.is_empty():
		return false
	_send_job = _SendBatchJob.new()
	_send_job.url = collector_url
	_send_job.items = items
	_send_job.timeout_usec = int(maxf(timeout_s, 0.5) * 1_000_000.0)
	_send_task_id = WorkerThreadPool.add_task(_send_job.run, false, "AaaCrashReporter send")
	return true


## Non-blocking poll for `start_send_pending()`. Returns `{"done": false}` while still in flight.
func poll_send() -> Dictionary:
	if _send_task_id == -1:
		return {"done": true, "ok": true, "sent": 0, "failed": 0, "report_ids": []}
	if not WorkerThreadPool.is_task_completed(_send_task_id):
		return {"done": false}
	return wait_send()


## Waits for an in-flight `start_send_pending()` batch (blocking helper for shutdown or headless tests).
func wait_send() -> Dictionary:
	if _send_task_id == -1:
		return {"done": true, "ok": true, "sent": 0, "failed": 0, "report_ids": []}
	WorkerThreadPool.wait_for_task_completion(_send_task_id)
	var job := _send_job
	_send_task_id = -1
	_send_job = null
	return {
		"done": true, "ok": job.failed == 0, "sent": job.sent, "failed": job.failed,
		"status": job.last_status, "code": job.last_code, "body": job.last_body, "report_ids": job.report_ids,
	}


## Blocking helper to send one report (refuses with zero network I/O unless `consent_granted`).
func send_report(collector_url: String, report: Dictionary, timeout_s: float = 10.0) -> Dictionary:
	if not consent_granted:
		return {"ok": false, "code": "no_consent", "status": 0}
	var job := _SendBatchJob.new()
	job.url = collector_url
	job.items = [{"path": "", "body": preview_report(report).to_utf8_buffer()}]
	job.timeout_usec = int(maxf(timeout_s, 0.5) * 1_000_000.0)
	var tid := WorkerThreadPool.add_task(job.run, false, "AaaCrashReporter send_one")
	WorkerThreadPool.wait_for_task_completion(tid)
	return {"ok": job.sent == 1, "status": job.last_status, "code": job.last_code, "body": job.last_body}


## Blocking convenience helper to send all pending reports (for headless tests; games should use start_send_pending).
func send_pending(collector_url: String, timeout_s: float = 10.0) -> Dictionary:
	if not consent_granted:
		return {"ok": false, "code": "no_consent", "sent": 0, "failed": 0, "report_ids": []}
	if not start_send_pending(collector_url, timeout_s):
		return {"ok": true, "sent": 0, "failed": 0, "report_ids": []}
	return wait_send()


func _snapshot_active_run() -> Dictionary:
	var crumbs_out: Array = []
	var start := (_crumb_head - _crumb_count + MAX_BREADCRUMBS) % MAX_BREADCRUMBS
	for i: int in _crumb_count:
		crumbs_out.append(_crumbs[(start + i) % MAX_BREADCRUMBS])
	var log_snap := _logger.snapshot() if _logger != null else {
		"error_total": 0, "warning_total": 0, "errors": [], "warnings": [],
	}
	return {
		"run_id": _run_id, "version": _version, "build_id": _build_id,
		"started_utc": _started_utc, "updated_utc": Time.get_datetime_string_from_system(true) + "Z",
		"scene": _scene, "state": _state.duplicate(true), "hardware": _hardware.duplicate(true),
		"settings": _settings.duplicate(true), "frame_times_ms": _frame_summary(),
		"breadcrumbs": crumbs_out, "errors": log_snap["errors"], "warnings": log_snap["warnings"],
		"error_total": log_snap["error_total"], "warning_total": log_snap["warning_total"],
		"_local_log_path": _local_log_path,
	}


func _frame_summary() -> Dictionary:
	if _frame_count == 0:
		return {"count": 0, "avg_ms": 0.0, "min_ms": 0.0, "p50_ms": 0.0, "p95_ms": 0.0, "max_ms": 0.0}
	var samples: Array[float] = []
	samples.resize(_frame_count)
	for i: int in _frame_count:
		samples[i] = _frame_ring[i]
	samples.sort()
	return {
		"count": _frame_total,
		"avg_ms": snappedf(_frame_sum / float(_frame_total), 0.001),
		"min_ms": snappedf(_frame_min, 0.001),
		"p50_ms": snappedf(samples[int((samples.size() - 1) * 0.50)], 0.001),
		"p95_ms": snappedf(samples[int((samples.size() - 1) * 0.95)], 0.001),
		"max_ms": snappedf(_frame_max, 0.001),
	}


static func _collect_hardware() -> Dictionary:
	var driver_info := OS.get_video_adapter_driver_info()
	var driver := ", ".join(driver_info) if not driver_info.is_empty() else RenderingServer.get_video_adapter_api_version()
	return {
		"gpu": RenderingServer.get_video_adapter_name(),
		"gpu_vendor": RenderingServer.get_video_adapter_vendor(),
		"driver": driver,
		"os": "%s %s" % [OS.get_name(), OS.get_version()],
		"cpu_threads": OS.get_processor_count(),
		"engine": str(Engine.get_version_info().get("string", "")),
	}


static func _collect_default_settings() -> Dictionary:
	return {
		"renderer": RenderingServer.get_current_rendering_method(),
		"msaa_3d": int(ProjectSettings.get_setting("rendering/anti_aliasing/quality/msaa_3d", 0)),
		"vsync_mode": int(ProjectSettings.get_setting("display/window/vsync/vsync_mode", 0)),
	}


## Selects the previous crashed run's log. Godot's RotatedFileLogger copies `godot.log` to `godot<timestamp>.log`
## and truncates `godot.log` before any GDScript runs, so without an explicit override we skip the active log
## and pick the most recent rotated backup instead.
static func resolve_previous_log_path(
		override_path: String, saved_path: String, active_log_override: String = "") -> String:
	if not override_path.is_empty():
		var ov := ProjectSettings.globalize_path(override_path).simplify_path()
		if FileAccess.file_exists(ov):
			return ov
	var active_raw := active_log_override if not active_log_override.is_empty() \
			else str(ProjectSettings.get_setting("debug/file_logging/log_path", "user://logs/godot.log"))
	var active_log := ProjectSettings.globalize_path(active_raw).simplify_path()
	var saved_resolved := ProjectSettings.globalize_path(saved_path).simplify_path() if not saved_path.is_empty() else ""
	var logs_dir := active_log.get_base_dir()
	var active_name := active_log.get_file()
	var base_prefix := active_name.get_basename()
	var best_rotated := ""
	var best_mtime := -1
	var best_name := ""
	if not logs_dir.is_empty() and DirAccess.dir_exists_absolute(logs_dir):
		var dir := DirAccess.open(logs_dir)
		if dir != null:
			for fname: String in dir.get_files():
				if not fname.ends_with(".log") or fname == active_name:
					continue
				if not base_prefix.is_empty() and not fname.begins_with(base_prefix):
					continue
				var full := logs_dir.path_join(fname)
				var mtime := FileAccess.get_modified_time(full)
				if mtime > best_mtime or (mtime == best_mtime and fname > best_name):
					best_mtime = mtime
					best_name = fname
					best_rotated = full
	if not best_rotated.is_empty():
		return best_rotated
	if not saved_resolved.is_empty() and saved_resolved != active_log and FileAccess.file_exists(saved_resolved):
		return saved_resolved
	if FileAccess.file_exists(active_log):
		var tail := _read_log_tail(active_log)
		if not extract_backtrace(tail).is_empty():
			return active_log
	return ""


static func _read_log_tail(path: String) -> String:
	if path.is_empty() or not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var length := file.get_length()
	if length > MAX_LOG_TAIL_BYTES:
		file.seek(length - MAX_LOG_TAIL_BYTES)
	var text := file.get_buffer(mini(length, MAX_LOG_TAIL_BYTES)).get_string_from_utf8()
	file.close()
	var lines := text.split("\n")
	if lines.size() > MAX_LOG_TAIL_LINES:
		lines = lines.slice(lines.size() - MAX_LOG_TAIL_LINES)
	return "\n".join(lines)


## Extracts Godot's crash handler backtrace block from a log tail, if one was printed.
static func extract_backtrace(log_text: String) -> String:
	var lines := log_text.split("\n")
	var capturing := false
	var out: PackedStringArray = PackedStringArray()
	for line: String in lines:
		var s := line.strip_edges()
		if not capturing:
			if s.begins_with("handle_crash:") or s.begins_with("Dumping the backtrace"):
				capturing = true
				out.append(line)
		else:
			out.append(line)
			if s.begins_with("-- END OF") or (s.begins_with("========") and out.size() > 2):
				break
	return "\n".join(out)


## Stable crash fingerprint: strips randomized bare-hex and 0x ASLR addresses while keeping signal and module+offset.
static func crash_fingerprint(backtrace: String, prev: Dictionary) -> String:
	if not backtrace.is_empty():
		var norm_lines: PackedStringArray = PackedStringArray()
		var re_godot_addr := RegEx.create_from_string("^(\\[\\d+\\]\\s+)(?:0x)?[0-9a-fA-F]{4,16}\\b")
		var re_bracket := RegEx.create_from_string("\\[0x[0-9a-fA-F]+\\]")
		for line: String in backtrace.split("\n"):
			var s := line.strip_edges()
			if s.begins_with("Load address:"):
				continue
			if s.begins_with("handle_crash:") or s.begins_with("["):
				var norm := re_godot_addr.sub(s, "$1<ADDR>", false)
				norm = re_bracket.sub(norm, "[<ADDR>]", true)
				norm_lines.append(norm)
				if norm_lines.size() >= 8:
					break
		if not norm_lines.is_empty():
			return ("crash|" + "\n".join(norm_lines)).sha256_text().substr(0, 16)
	var errs_v: Variant = prev.get("errors", [])
	if errs_v is Array and not (errs_v as Array).is_empty() and (errs_v as Array)[0] is Dictionary:
		return ("crash|" + str((errs_v as Array)[0].get("fingerprint", ""))).sha256_text().substr(0, 16)
	return ("crash|" + str(prev.get("scene", ""))).sha256_text().substr(0, 16)
