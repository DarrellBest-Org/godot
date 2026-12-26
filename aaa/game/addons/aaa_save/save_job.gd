class_name AaaSaveJob
extends RefCounted
## Handle for one asynchronous save operation executed on `WorkerThreadPool`.
##
## Owns a self-contained `_Worker` with no back-reference to `AaaSaveFile` or `AaaSaveJob`, so dropping either object
## while a task is in flight never invokes a method on a freed instance or leaks memory. Costs nothing when unused:
## no autoload, no scene nodes, and no per-frame allocation while polling.

enum State {
	QUEUED,
	RUNNING,
	DONE,
	FAILED,
}

## Emitted on the main thread once the job finishes (success or failure) during `poll()` or `wait()`.
signal finished(result: Dictionary)

var path := ""
var state: State = State.QUEUED
var result: Dictionary = {}
var snapshot_ms := 0.0
var worker_ms := 0.0
var encode_ms := 0.0
var io_ms := 0.0
var total_ms := 0.0

var _task_id := -1
var _job_id := 0
var _submitted_usec := 0
var _worker: _Worker = null
var _owner_ref: WeakRef = null
var _prev_job: AaaSaveJob = null
# Only a later job keeps its predecessors alive. A weak link lets us splice out a
# cancelled job even after the file object and its queue have been released.
var _next_job: WeakRef = null

static var _next_job_id := 1
static var _active_tasks: Dictionary = {}  # int job_id -> _ActiveTask
static var _shutdown_guard: _ShutdownGuard = null


## Returns the number of worker tasks currently active in the registry (0 when idle).
static func active_task_count() -> int:
	return _active_tasks.size()


static func _create_queued(
	target_path: String, worker_fn: Callable, payload: Dictionary, snap_ms: float,
	owner_ref: WeakRef, prev_job: AaaSaveJob = null
) -> AaaSaveJob:
	var job := AaaSaveJob.new()
	job.path = target_path
	job.state = State.QUEUED
	job.snapshot_ms = snap_ms
	job._submitted_usec = Time.get_ticks_usec()
	job._owner_ref = owner_ref
	job._prev_job = prev_job
	if prev_job != null:
		prev_job._next_job = weakref(job)
	job._worker = _Worker.new(worker_fn, payload)
	return job


static func _create_failed(target_path: String, err: Dictionary, snap_ms: float) -> AaaSaveJob:
	var job := AaaSaveJob.new()
	job.path = target_path
	job.state = State.FAILED
	job.snapshot_ms = snap_ms
	job.total_ms = snap_ms
	job.result = err.duplicate(true)
	if not job.result.has("path"):
		job.result["path"] = target_path
	return job


func is_queued() -> bool:
	return state == State.QUEUED


func is_running() -> bool:
	return state == State.RUNNING


func is_done() -> bool:
	return state == State.DONE or state == State.FAILED


func is_ok() -> bool:
	return state == State.DONE and bool(result.get("ok", false))


func get_error() -> String:
	return String(result.get("error", ""))


func get_error_code() -> String:
	return String(result.get("code", ""))


## Timing breakdown in milliseconds (`snapshot_ms`, `encode_ms`, `io_ms`, `worker_ms`, `total_ms`).
func timings_ms() -> Dictionary:
	return {
		"snapshot_ms": snapshot_ms,
		"encode_ms": encode_ms,
		"io_ms": io_ms,
		"worker_ms": worker_ms,
		"total_ms": total_ms,
	}


## Non-blocking status check on the main thread; returns true once the job has finished.
func poll() -> bool:
	if is_done():
		return true
	var owner: Variant = _owner_ref.get_ref() if _owner_ref != null else null
	if owner != null:
		owner.call(&"poll_async")
	else:
		_pump_detached(false)
	return is_done()


## Blocks until this job finishes (draining any earlier queued jobs first to preserve FIFO order) and returns `result`.
func wait() -> Dictionary:
	if is_done():
		return result
	var owner: Variant = _owner_ref.get_ref() if _owner_ref != null else null
	if owner != null:
		owner.call(&"wait_for", self)
	else:
		_pump_detached(true)
	return result


## Requests cancellation before the atomic rename commits to disk. Queued jobs fail immediately and detach from their
## queue; running jobs abort before renaming `<path>.tmp` so the last good save and backup ring stay intact.
func cancel() -> void:
	if is_done():
		return
	if state == State.QUEUED:
		_cancel_queued()
		var owner: Variant = _owner_ref.get_ref() if _owner_ref != null else null
		if owner != null:
			owner.call(&"_remove_queued_job", self)
		_emit_finished()
		return
	if _worker != null:
		_worker.request_cancel()


func _unlink() -> void:
	var successor: AaaSaveJob = _next_job.get_ref() if _next_job != null else null
	if successor != null:
		successor._prev_job = _prev_job
	if _prev_job != null:
		_prev_job._next_job = _next_job
	_prev_job = null
	_next_job = null


func _cancel_queued() -> void:
	_unlink()
	if _worker != null:
		_worker.clear_payload()
		_worker = null
	state = State.FAILED
	total_ms = (Time.get_ticks_usec() - _submitted_usec) / 1000.0
	result = {"ok": false, "code": "cancelled", "error": "save cancelled before start", "path": path}


func _pump_detached(blocking: bool) -> void:
	var chain: Array[AaaSaveJob] = []
	var cur: AaaSaveJob = self
	while cur != null:
		chain.append(cur)
		cur = cur._prev_job
	for i in range(chain.size() - 1, -1, -1):
		var j := chain[i]
		if j.is_done():
			continue
		if j._prev_job != null and not j._prev_job.is_done():
			return
		if j.state == State.QUEUED:
			j._start_worker()
		if j.state == State.RUNNING:
			if not j._collect_worker(blocking):
				return
			j._unlink()
			j._emit_finished()


func _start_worker() -> void:
	if state != State.QUEUED or _worker == null:
		return
	state = State.RUNNING
	_ensure_shutdown_guard()
	_task_id = WorkerThreadPool.add_task(_Worker.execute.bind(_worker), false, "AaaSaveJob")
	_job_id = _register_active_task(_task_id, _worker)


func _collect_worker(blocking: bool) -> bool:
	if state != State.RUNNING:
		return false
	if _job_id == 0 or not _active_tasks.has(_job_id):
		_task_id = -1
		_job_id = 0
		_worker = null
		state = State.FAILED
		total_ms = (Time.get_ticks_usec() - _submitted_usec) / 1000.0
		result = {
			"ok": false,
			"code": "cancelled",
			"error": "save cancelled on shutdown",
			"path": path,
			"timings_ms": timings_ms(),
		}
		return true
	if not blocking:
		if _worker != null and not _worker.is_finished():
			return false
		if not WorkerThreadPool.is_task_completed(_task_id):
			return false
	var entry := _active_tasks[_job_id] as _ActiveTask
	_active_tasks.erase(_job_id)
	_job_id = 0
	WorkerThreadPool.wait_for_task_completion(_task_id)
	_task_id = -1
	if entry != null:
		entry.task_id = -1
		entry.worker = null
	_release_shutdown_guard_if_idle()
	var raw: Dictionary = _worker.result if _worker != null else {"ok": false, "code": "internal_error", "error": "missing worker"}
	_worker = null
	encode_ms = float(raw.get("encode_ms", 0.0))
	io_ms = float(raw.get("io_ms", 0.0))
	worker_ms = float(raw.get("worker_ms", 0.0))
	total_ms = (Time.get_ticks_usec() - _submitted_usec) / 1000.0
	if raw.get("ok", false):
		state = State.DONE
		result = {
			"ok": true,
			"path": path,
			"sha256": raw["sha256"],
			"bytes": raw["bytes"],
			"format_version": raw["format_version"],
			"header": raw["header"],
			"timings_ms": timings_ms(),
		}
	else:
		state = State.FAILED
		result = raw.duplicate(true)
		if not result.has("path"):
			result["path"] = path
		result["timings_ms"] = timings_ms()
	return true


func _emit_finished() -> void:
	finished.emit(result)


func _notification(what: int) -> void:
	# `self` is already null in GDScript when a RefCounted receives NOTIFICATION_PREDELETE, so never call
	# instance methods here; pass the member integer `_job_id` to the static registry instead.
	if what == NOTIFICATION_PREDELETE and _job_id != 0:
		AaaSaveJob._abort_registered(_job_id)


static func _register_active_task(task_id: int, worker: _Worker) -> int:
	var job_id := _next_job_id
	_next_job_id += 1
	_active_tasks[job_id] = _ActiveTask.new(task_id, worker)
	return job_id


static func _ensure_shutdown_guard() -> void:
	if _shutdown_guard != null and is_instance_valid(_shutdown_guard):
		return
	var loop := Engine.get_main_loop()
	if loop is SceneTree:
		var tree := loop as SceneTree
		if tree.root != null:
			var guard := _ShutdownGuard.new(_on_shutdown_guard)
			guard.name = "_AaaSaveShutdownGuard"
			tree.root.add_child(guard)
			_shutdown_guard = guard


static func _release_shutdown_guard_if_idle() -> void:
	if not _active_tasks.is_empty() or _shutdown_guard == null:
		return
	var guard := _shutdown_guard
	_shutdown_guard = null
	if is_instance_valid(guard):
		guard.on_shutdown = Callable()
		if guard.get_parent() != null:
			guard.get_parent().remove_child(guard)
		guard.free()


static func _on_shutdown_guard() -> void:
	_abort_all_registered(true)


static func _abort_registered(job_id: int) -> void:
	if job_id == 0 or not _active_tasks.has(job_id):
		return
	var entry := _active_tasks[job_id] as _ActiveTask
	_active_tasks.erase(job_id)
	if entry != null:
		if entry.worker != null:
			entry.worker.request_cancel()
		if entry.task_id != -1:
			WorkerThreadPool.wait_for_task_completion(entry.task_id)
			entry.task_id = -1
		if entry.worker != null:
			entry.worker.clear_payload()
			entry.worker = null
	_release_shutdown_guard_if_idle()


static func _abort_all_registered(from_guard: bool = false) -> void:
	if from_guard:
		_shutdown_guard = null
	if _active_tasks.is_empty():
		if not from_guard:
			_release_shutdown_guard_if_idle()
		return
	var ids := _active_tasks.keys()
	for id_v: Variant in ids:
		var entry := _active_tasks.get(id_v, null) as _ActiveTask
		if entry != null and entry.worker != null:
			entry.worker.request_cancel()
	for id_v: Variant in ids:
		var entry := _active_tasks.get(id_v, null) as _ActiveTask
		_active_tasks.erase(id_v)
		if entry != null:
			if entry.task_id != -1:
				WorkerThreadPool.wait_for_task_completion(entry.task_id)
				entry.task_id = -1
			if entry.worker != null:
				entry.worker.clear_payload()
				entry.worker = null
	if not from_guard:
		_release_shutdown_guard_if_idle()


# --- Thumbnail snapshot and lossless PNG codec -------------------------------------------------------------

## Captures an O(1) copy-on-write snapshot of `image` on the main thread without copying pixels or encoding PNG.
static func snapshot_thumbnail(image: Image) -> Dictionary:
	if image == null or image.is_empty() or image.get_width() <= 0 or image.get_height() <= 0:
		return {"ok": false, "code": "invalid_thumbnail", "error": "thumbnail Image must be non-empty"}
	return {
		"ok": true,
		"width": image.get_width(),
		"height": image.get_height(),
		"mipmaps": image.has_mipmaps(),
		"format": image.get_format(),
		"data": image.get_data(),
	}


## Encodes a thumbnail snapshot to lossless PNG bytes (safe to run on a `WorkerThreadPool` thread).
static func encode_thumbnail_png(snap: Dictionary) -> Dictionary:
	var w := int(snap.get("width", 0))
	var h := int(snap.get("height", 0))
	var mipmaps := bool(snap.get("mipmaps", false))
	var fmt := int(snap.get("format", Image.FORMAT_RGBA8))
	var data: PackedByteArray = snap.get("data", PackedByteArray())
	if w <= 0 or h <= 0 or data.is_empty():
		return {"ok": false, "code": "invalid_thumbnail", "error": "thumbnail snapshot is empty"}
	var img := Image.create_from_data(w, h, mipmaps, fmt as Image.Format, data)
	if img == null or img.is_empty():
		return {"ok": false, "code": "invalid_thumbnail", "error": "cannot reconstruct thumbnail Image"}
	var png_bytes := img.save_png_to_buffer()
	if png_bytes.is_empty():
		return {"ok": false, "code": "invalid_thumbnail", "error": "cannot encode thumbnail as PNG"}
	return {"ok": true, "section": {"format": "png", "width": w, "height": h, "data": png_bytes}}


## Decodes a `_thumbnail` section Dictionary back into an `Image`, checking PNG integrity and declared dimensions.
static func decode_thumbnail_section(section_val: Variant) -> Dictionary:
	if section_val is not Dictionary:
		return {"ok": false, "code": "invalid_thumbnail", "error": "thumbnail section must be a Dictionary"}
	var sec := section_val as Dictionary
	if String(sec.get("format", "")) != "png":
		return {"ok": false, "code": "invalid_thumbnail", "error": "unsupported thumbnail format"}
	var w := int(sec.get("width", 0))
	var h := int(sec.get("height", 0))
	var png_v: Variant = sec.get("data", null)
	if w <= 0 or h <= 0 or png_v is not PackedByteArray or (png_v as PackedByteArray).is_empty():
		return {"ok": false, "code": "invalid_thumbnail", "error": "invalid thumbnail dimensions or PNG payload"}
	var img := Image.new()
	if img.load_png_from_buffer(png_v as PackedByteArray) != OK or img.is_empty():
		return {"ok": false, "code": "invalid_thumbnail", "error": "cannot decode thumbnail PNG"}
	if img.get_width() != w or img.get_height() != h:
		return {"ok": false, "code": "invalid_thumbnail", "error": "thumbnail PNG size does not match metadata"}
	return {"ok": true, "image": img, "size": Vector2i(w, h)}


# --- Opt-in debug chart (pure Image, zero idle cost) -------------------------------------------------------

## Renders a two-panel frame-time comparison chart (top: blocking save; bottom: async save) with a budget line in ms.
static func render_frame_time_chart(
	sync_ms: PackedFloat64Array, async_ms: PackedFloat64Array, budget_ms: float = 2.0, width: int = 800, height: int = 360
) -> Image:
	var w := maxi(width, 64)
	var h := maxi(height, 64)
	var img := Image.create_empty(w, h, false, Image.FORMAT_RGBA8)
	img.fill(Color(0.08, 0.09, 0.11, 1.0))
	var pad := 16
	var half := (h - pad * 3) >> 1
	var sync_max := maxf(budget_ms * 2.0, _max_val(sync_ms))
	var async_max := maxf(budget_ms * 2.0, _max_val(async_ms))
	_draw_panel(img, Rect2i(pad, pad, w - pad * 2, half), sync_ms, sync_max, budget_ms, Color(0.92, 0.45, 0.22, 1.0))
	_draw_panel(img, Rect2i(pad, pad * 2 + half, w - pad * 2, half), async_ms, async_max, budget_ms, Color(0.20, 0.80, 0.62, 1.0))
	return img


static func _max_val(vals: PackedFloat64Array) -> float:
	var m := 0.0
	for v in vals:
		if v > m:
			m = v
	return m


static func _draw_panel(
	img: Image, rect: Rect2i, vals: PackedFloat64Array, scale_max: float, budget_ms: float, bar_color: Color
) -> void:
	var bg := Color(0.13, 0.15, 0.18, 1.0)
	var border := Color(0.28, 0.31, 0.36, 1.0)
	var over_color := Color(0.95, 0.24, 0.24, 1.0)
	img.fill_rect(rect, bg)
	var n := vals.size()
	if n > 0 and scale_max > 0.0:
		var bar_w := maxi(1, int(floor(float(rect.size.x - 4) / float(n))))
		for i in n:
			var frac := clampf(vals[i] / scale_max, 0.0, 1.0)
			var bh := maxi(1, int(round(frac * float(rect.size.y - 4))))
			var x0 := rect.position.x + 2 + i * bar_w
			var x1 := mini(rect.position.x + rect.size.x - 2, x0 + maxi(1, bar_w - 1))
			if x0 >= x1:
				continue
			var col := over_color if vals[i] > budget_ms else bar_color
			img.fill_rect(Rect2i(x0, rect.position.y + rect.size.y - 2 - bh, x1 - x0, bh), col)
	if budget_ms > 0.0 and scale_max > 0.0:
		var by := rect.position.y + rect.size.y - 2 - int(round(clampf(budget_ms / scale_max, 0.0, 1.0) * float(rect.size.y - 4)))
		for x in range(rect.position.x + 1, rect.position.x + rect.size.x - 1):
			if ((x - rect.position.x) % 12) < 6:
				img.set_pixel(x, clampi(by, rect.position.y, rect.position.y + rect.size.y - 1), over_color)
	img.fill_rect(Rect2i(rect.position.x, rect.position.y, rect.size.x, 1), border)
	img.fill_rect(Rect2i(rect.position.x, rect.position.y + rect.size.y - 1, rect.size.x, 1), border)


## Registry record for an active `WorkerThreadPool` task that outlives its `AaaSaveJob` handle until joined.
class _ActiveTask extends RefCounted:
	var task_id := -1
	var worker: _Worker = null

	func _init(tid: int, w: _Worker) -> void:
		task_id = tid
		worker = w


## On-demand Node attached to `SceneTree.root` only while a worker task is active, ensuring clean worker cancellation
## and join during `SceneTree` teardown before `WorkerThreadPool` shuts down script threads.
class _ShutdownGuard extends Node:
	var on_shutdown: Callable

	func _init(cb: Callable) -> void:
		on_shutdown = cb
		set_process(false)
		set_physics_process(false)
		set_process_input(false)
		set_process_unhandled_input(false)

	func _notification(what: int) -> void:
		if what == NOTIFICATION_EXIT_TREE or what == NOTIFICATION_PREDELETE:
			if on_shutdown.is_valid():
				var cb := on_shutdown
				on_shutdown = Callable()
				cb.call()


## Self-contained worker object for `WorkerThreadPool`; holds no back-reference to `AaaSaveJob` or `AaaSaveFile`.
class _Worker extends RefCounted:
	var worker_fn: Callable
	var payload: Dictionary
	var result: Dictionary = {}
	var _cancel_mutex := Mutex.new()
	var _cancelled := false
	var _finished := false

	func _init(fn: Callable, data: Dictionary) -> void:
		worker_fn = fn
		payload = data

	func request_cancel() -> void:
		_cancel_mutex.lock()
		_cancelled = true
		_cancel_mutex.unlock()

	func is_cancelled() -> bool:
		_cancel_mutex.lock()
		var c := _cancelled
		_cancel_mutex.unlock()
		return c

	func is_finished() -> bool:
		_cancel_mutex.lock()
		var f := _finished
		_cancel_mutex.unlock()
		return f

	func clear_payload() -> void:
		payload.clear()

	func run() -> void:
		if is_cancelled():
			result = {"ok": false, "code": "cancelled", "error": "save cancelled before start"}
		else:
			result = worker_fn.call(payload, is_cancelled)
		payload.clear()
		worker_fn = Callable()
		_cancel_mutex.lock()
		_finished = true
		_cancel_mutex.unlock()

	static func execute(w: _Worker) -> void:
		if w == null:
			return
		w.run()
