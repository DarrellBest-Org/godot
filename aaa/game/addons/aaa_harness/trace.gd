class_name AaaTrace
extends RefCounted
## Low-overhead per-frame CPU timeline tracer for scopes, counters and worker threads.
##
## Records `begin(name)` / `end(name)`, numeric `counter(name, value)` samples and `mark_frame()` boundaries
## into pre-allocated chunked PackedArrays (12 bytes per scope half-event: 8-byte microsecond timestamp plus
## 4-byte packed kind and interned name ID). The main thread records lock-free into its own chunk buffers;
## worker threads record into separate per-thread tracks under a mutex so threads never mix.
##
## Zero cost when unused: not an autoload, runs no `_process`, allocates nothing until `start()` is called,
## and returns immediately on `if not _recording: return` when idle or paused. Multiple independent instances
## can record simultaneously without sharing state.
##
## Binary container written by `save_file()` (`AAAT` v1, little-endian) is converted to standard Trace Event
## Format JSON and a worst-frames / slowest-functions summary by `aaa trace` (`src/aaa_platform/trace.py`).

const MAGIC := "AAAT"
const FORMAT_VERSION := 1

const KIND_BEGIN := 0
const KIND_END := 1
const KIND_FRAME := 2
const KIND_CONTROL := 3

const CONTROL_PAUSE := 0
const CONTROL_RESUME := 1

const DEFAULT_CHUNK_EVENTS := 65536
const WORKER_CHUNK_EVENTS := 8192
const COUNTER_CHUNK_SAMPLES := 4096
const BYTES_PER_EVENT := 12
const BYTES_PER_COUNTER := 20
const DEFAULT_MAX_MEMORY_BYTES := 180 * 1024 * 1024  # 180 MiB cap, strictly below 200 MB
const MAX_NAMES := 524287  # per side; main + worker merged stays <= 1,048,574 < trace.py MAX_NAMES (1,048,576)
const MAX_NAME_CHARS := 512


class _EventChunk extends RefCounted:
	var ts: PackedInt64Array = PackedInt64Array()
	var meta: PackedInt32Array = PackedInt32Array()
	var count := 0


class _CounterChunk extends RefCounted:
	var ts: PackedInt64Array = PackedInt64Array()
	var name_ids: PackedInt32Array = PackedInt32Array()
	var values: PackedFloat64Array = PackedFloat64Array()
	var count := 0


class _ThreadTrack extends RefCounted:
	var raw_tid := 0
	var chunks: Array[_EventChunk] = []
	var cur_ts: PackedInt64Array = PackedInt64Array()
	var cur_meta: PackedInt32Array = PackedInt32Array()
	var cur_idx := 0
	var cur_cap := 0
	var ctr_chunks: Array[_CounterChunk] = []
	var ctr_ts: PackedInt64Array = PackedInt64Array()
	var ctr_name: PackedInt32Array = PackedInt32Array()
	var ctr_val: PackedFloat64Array = PackedFloat64Array()
	var ctr_idx := 0
	var ctr_cap := 0


## True whenever at least one `AaaTrace` instance is currently recording. Checked first by `begin`/`end`/
## `counter`/`mark_frame` and exposed for hot-loop callers (`if AaaTrace.enabled:`) to skip GDScript call
## overhead and string work completely when idle. Pure value types only (no `RefCounted` in static vars).
static var enabled := false
static var _enabled_count := 0

var _recording := false
var _paused := false
var _active := false

var _main_tid := 0
var _start_usec := 0
var _stop_usec := 0
var _chunk_events := DEFAULT_CHUNK_EVENTS
var _max_memory_bytes := DEFAULT_MAX_MEMORY_BYTES
var _allocated_bytes := 0

# Main thread lock-free active buffers and completed chunks.
var _main_chunks: Array[_EventChunk] = []
var _cur_ts: PackedInt64Array = PackedInt64Array()
var _cur_meta: PackedInt32Array = PackedInt32Array()
var _cur_idx := 0
var _cur_cap := 0
var _main_names: Dictionary[String, int] = {}
var _main_id_to_name: PackedStringArray = PackedStringArray()

# Main thread lock-free counter buffers.
var _main_ctr_chunks: Array[_CounterChunk] = []
var _main_ctr_ts: PackedInt64Array = PackedInt64Array()
var _main_ctr_name: PackedInt32Array = PackedInt32Array()
var _main_ctr_val: PackedFloat64Array = PackedFloat64Array()
var _main_ctr_idx := 0
var _main_ctr_cap := 0

var _main_dropped_events := 0
var _main_invalid_values := 0

# Worker thread state guarded by `_worker_mutex`.
var _worker_mutex := Mutex.new()
var _workers: Dictionary[int, _ThreadTrack] = {}
var _worker_names: Dictionary[String, int] = {}
var _worker_id_to_name: PackedStringArray = PackedStringArray()
var _thread_names: Dictionary[int, String] = {}
var _worker_dropped_events := 0
var _worker_invalid_values := 0

# Snapshot-notified listeners: Callable(event_kind: String).
var _listeners: Array[Callable] = []


func _notification(what: int) -> void:
	# Inline without calling any method on `self`: during NOTIFICATION_PREDELETE a RefCounted already has
	# refcount 0, so constructing Variant(self) for a self method call fails init_ref() and becomes Nil.
	if what == NOTIFICATION_PREDELETE and _recording:
		_recording = false
		_enabled_count = maxi(0, _enabled_count - 1)
		enabled = _enabled_count > 0


## Begins a new recording session, clearing any prior data and pre-allocating the first main-thread chunk so
## steady frames allocate nothing. `initial_capacity` is clamped to a safe range within `max_memory_bytes`.
func start(initial_capacity: int = DEFAULT_CHUNK_EVENTS, max_memory_bytes: int = DEFAULT_MAX_MEMORY_BYTES) -> void:
	_reset_storage()
	var cap_bytes := maxi(max_memory_bytes, 16384)
	_max_memory_bytes = cap_bytes
	var max_total_events := maxi(1024, floori(float(cap_bytes) / float(BYTES_PER_EVENT)))
	var max_chunk := maxi(1024, mini(initial_capacity, max_total_events))
	_chunk_events = clampi(DEFAULT_CHUNK_EVENTS, 1024, max_total_events)

	_worker_mutex.lock()
	_main_tid = OS.get_thread_caller_id()
	_thread_names[_main_tid] = "Main"
	_cur_ts = PackedInt64Array()
	_cur_meta = PackedInt32Array()
	_cur_ts.resize(max_chunk)
	_cur_meta.resize(max_chunk)
	_cur_idx = 0
	_cur_cap = max_chunk
	_allocated_bytes = max_chunk * BYTES_PER_EVENT
	_start_usec = Time.get_ticks_usec()
	_stop_usec = _start_usec
	_active = true
	_paused = false
	_set_recording_state(true)
	_worker_mutex.unlock()
	_notify_listeners("started")


## Suspends recording while preserving captured data. Paused wall-clock gaps are excluded from frame and scope
## durations. Updates `_stop_usec` so `save_file()` and `summarize()` while paused capture everything up to pause.
func pause() -> void:
	_worker_mutex.lock()
	if not _recording:
		_worker_mutex.unlock()
		return
	_set_recording_state(false)
	_paused = true
	var now := Time.get_ticks_usec()
	_stop_usec = now
	_append_main_control(now, CONTROL_PAUSE)
	_worker_mutex.unlock()
	_notify_listeners("paused")


## Resumes a paused recording session.
func resume() -> void:
	_worker_mutex.lock()
	if not _active or not _paused:
		_worker_mutex.unlock()
		return
	var now := Time.get_ticks_usec()
	_append_main_control(now, CONTROL_RESUME)
	_paused = false
	_set_recording_state(true)
	_worker_mutex.unlock()
	_notify_listeners("resumed")


## Stops recording cleanly. Safe to call multiple times or when already stopped.
func stop() -> void:
	_worker_mutex.lock()
	if not _active:
		_worker_mutex.unlock()
		return
	if not _paused:
		_stop_usec = Time.get_ticks_usec()
	_set_recording_state(false)
	_paused = false
	_active = false
	_worker_mutex.unlock()
	_notify_listeners("stopped")


## Stops any active recording and releases every allocated buffer back to ~0 bytes.
func clear() -> void:
	var was_active := _active
	if was_active:
		stop()
	_reset_storage()
	_notify_listeners("cleared")


func is_recording() -> bool:
	return _recording


func is_paused() -> bool:
	return _paused


func is_active() -> bool:
	return _active


## Registers a listener `Callable(state: String)` notified on start/pause/resume/stop/clear.
func add_listener(callback: Callable) -> void:
	if not callback.is_valid():
		return
	if callback not in _listeners:
		_listeners.append(callback)


## Unregisters a previously added listener. Safe to call from inside a listener callback.
func remove_listener(callback: Callable) -> void:
	_listeners.erase(callback)


## Assigns a readable name to a thread ID (defaults to the calling thread). Thread-safe.
func set_thread_name(thread_name: String, thread_id: int = -1) -> void:
	if thread_name.is_empty():
		return
	var tid := OS.get_thread_caller_id() if thread_id == -1 else thread_id
	var clipped := thread_name.substr(0, MAX_NAME_CHARS) if thread_name.length() > MAX_NAME_CHARS else thread_name
	_worker_mutex.lock()
	_thread_names[tid] = clipped
	_worker_mutex.unlock()


## Opens a named timing scope on the calling thread. Must be paired with `end(scope_name)` on the same thread.
## Checks the static `enabled` flag first with a minimal stack frame; hot loops may also guard with
## `if AaaTrace.enabled:` to skip the GDScript call and any string construction when idle.
func begin(scope_name: String) -> void:
	if not enabled or not _recording:
		return
	_begin_active(scope_name)


## Closes a timing scope on the calling thread. Passing `scope_name` enables unclosed-scope diagnosis;
## omitting it closes the innermost open scope on the calling thread.
func end(scope_name: String = "") -> void:
	if not enabled or not _recording:
		return
	_end_active(scope_name)


## Records a numeric counter sample on the calling thread. Non-finite values (NaN, +/-Inf) and empty names
## are rejected cleanly and counted in `invalid_values()`.
func counter(counter_name: String, value: float) -> void:
	if not enabled or not _recording:
		return
	_counter_active(counter_name, value)


## Marks the start of a new frame on the main thread (works identically at 30, 60, 144 fps or variable rates).
func mark_frame() -> void:
	if not enabled or not _recording:
		return
	_mark_frame_active()


func _begin_active(scope_name: String) -> void:
	var tid := OS.get_thread_caller_id()
	if tid == _main_tid:
		var name_id: int = _main_names.get(scope_name, 0)
		if name_id == 0:
			if scope_name.is_empty():
				return
			name_id = _intern_main_name(scope_name)
			if name_id == 0:
				return
		var idx := _cur_idx
		if idx >= _cur_cap:
			if not _advance_main_chunk():
				return
			idx = 0
		_cur_ts[idx] = Time.get_ticks_usec()
		_cur_meta[idx] = name_id << 2
		_cur_idx = idx + 1
	else:
		_record_worker(tid, scope_name, KIND_BEGIN)


func _end_active(scope_name: String) -> void:
	var tid := OS.get_thread_caller_id()
	if tid == _main_tid:
		var name_id: int = _main_names.get(scope_name, 0)
		if name_id == 0 and not scope_name.is_empty():
			name_id = _intern_main_name(scope_name)
			if name_id == 0:
				return
		var idx := _cur_idx
		if idx >= _cur_cap:
			if not _advance_main_chunk():
				return
			idx = 0
		_cur_ts[idx] = Time.get_ticks_usec()
		_cur_meta[idx] = (name_id << 2) | KIND_END
		_cur_idx = idx + 1
	else:
		_record_worker(tid, scope_name, KIND_END)


func _counter_active(counter_name: String, value: float) -> void:
	if counter_name.is_empty():
		return
	var tid := OS.get_thread_caller_id()
	if not is_finite(value):
		if tid == _main_tid:
			_main_invalid_values += 1
		else:
			_worker_mutex.lock()
			if _recording:
				_worker_invalid_values += 1
			_worker_mutex.unlock()
		return
	if tid == _main_tid:
		var name_id: int = _main_names.get(counter_name, 0)
		if name_id == 0:
			name_id = _intern_main_name(counter_name)
			if name_id == 0:
				return
		var idx := _main_ctr_idx
		if idx >= _main_ctr_cap:
			if not _advance_main_counter_chunk():
				return
			idx = 0
		_main_ctr_ts[idx] = Time.get_ticks_usec()
		_main_ctr_name[idx] = name_id
		_main_ctr_val[idx] = 0.0 if value == 0.0 else value
		_main_ctr_idx = idx + 1
	else:
		_record_worker_counter(tid, counter_name, 0.0 if value == 0.0 else value)


func _mark_frame_active() -> void:
	var tid := OS.get_thread_caller_id()
	if tid == _main_tid:
		var idx := _cur_idx
		if idx >= _cur_cap:
			if not _advance_main_chunk():
				return
			idx = 0
		_cur_ts[idx] = Time.get_ticks_usec()
		_cur_meta[idx] = KIND_FRAME
		_cur_idx = idx + 1
	else:
		_record_worker(tid, "", KIND_FRAME)


## Total bytes currently allocated by this trace's chunk buffers.
func memory_bytes() -> int:
	_worker_mutex.lock()
	var total := _allocated_bytes
	_worker_mutex.unlock()
	return total


## Total scope/frame/control events recorded across all threads.
func event_count() -> int:
	_worker_mutex.lock()
	var total := _main_event_count()
	for tid: int in _workers:
		total += _track_event_count(_workers[tid])
	_worker_mutex.unlock()
	return total


func dropped_events() -> int:
	_worker_mutex.lock()
	var total := _main_dropped_events + _worker_dropped_events
	_worker_mutex.unlock()
	return total


func invalid_values() -> int:
	_worker_mutex.lock()
	var total := _main_invalid_values + _worker_invalid_values
	_worker_mutex.unlock()
	return total


## Writes the recorded timeline to a compact binary `AAAT` v1 file for `aaa trace` (`src/aaa_platform/trace.py`).
## Call after `stop()` (or while paused).
func save_file(path: String) -> Dictionary:
	if path.is_empty():
		return {"ok": false, "code": "bad_path", "error": "trace output path is empty"}
	if _recording:
		return {"ok": false, "code": "still_recording", "error": "call stop() before save_file()"}
	var dir := path.get_base_dir()
	if not dir.is_empty() and DirAccess.make_dir_recursive_absolute(dir) != OK:
		return {"ok": false, "code": "io_error", "error": "cannot create directory %s" % dir}
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return {"ok": false, "code": "io_error", "error": "cannot open %s for writing" % path}

	_worker_mutex.lock()
	var merged := _merge_name_tables()
	var names: PackedStringArray = merged["names"]
	var remap: PackedInt32Array = merged["worker_remap"]
	var worker_tids := _sorted_worker_tids()
	var has_main := _main_tid != 0 or _main_event_count() > 0 or _main_counter_count() > 0
	var thread_total := (1 if has_main else 0) + worker_tids.size()

	var hdr := StreamPeerBuffer.new()
	hdr.big_endian = false
	hdr.put_data(MAGIC.to_ascii_buffer())
	hdr.put_u32(FORMAT_VERSION)
	hdr.put_u32(0)
	hdr.put_64(_start_usec)
	hdr.put_64(_stop_usec)
	hdr.put_64(_main_tid)
	hdr.put_64(_main_dropped_events + _worker_dropped_events)
	hdr.put_64(_main_invalid_values + _worker_invalid_values)
	hdr.put_u32(names.size())
	for name: String in names:
		var nb := name.to_utf8_buffer()
		hdr.put_u16(nb.size())
		if not nb.is_empty():
			hdr.put_data(nb)
	hdr.put_u32(thread_total)
	file.store_buffer(hdr.data_array)

	var written_events := 0
	var written_counters := 0
	if has_main:
		var m_ev := _main_event_count()
		var m_ctr := _main_counter_count()
		written_events += m_ev
		written_counters += m_ctr
		_write_thread_header(file, _main_tid, String(_thread_names.get(_main_tid, "Main")), m_ev)
		for chunk: _EventChunk in _main_chunks:
			_store_i64_prefix(file, chunk.ts, chunk.count)
		_store_i64_prefix(file, _cur_ts, _cur_idx)
		for chunk: _EventChunk in _main_chunks:
			_store_i32_prefix(file, chunk.meta, chunk.count)
		_store_i32_prefix(file, _cur_meta, _cur_idx)
		_write_u32(file, m_ctr)
		for c_chunk: _CounterChunk in _main_ctr_chunks:
			_store_i64_prefix(file, c_chunk.ts, c_chunk.count)
		_store_i64_prefix(file, _main_ctr_ts, _main_ctr_idx)
		for c_chunk: _CounterChunk in _main_ctr_chunks:
			_store_i32_prefix(file, c_chunk.name_ids, c_chunk.count)
		_store_i32_prefix(file, _main_ctr_name, _main_ctr_idx)
		for c_chunk: _CounterChunk in _main_ctr_chunks:
			_store_f64_prefix(file, c_chunk.values, c_chunk.count)
		_store_f64_prefix(file, _main_ctr_val, _main_ctr_idx)

	for tid: int in worker_tids:
		var track: _ThreadTrack = _workers[tid]
		var w_ev := _track_event_count(track)
		var w_ctr := _track_counter_count(track)
		written_events += w_ev
		written_counters += w_ctr
		var label: String = _thread_names.get(tid, "Worker %d" % tid)
		_write_thread_header(file, tid, label, w_ev)
		for chunk: _EventChunk in track.chunks:
			_store_i64_prefix(file, chunk.ts, chunk.count)
		_store_i64_prefix(file, track.cur_ts, track.cur_idx)
		for chunk: _EventChunk in track.chunks:
			_store_remapped_meta(file, chunk.meta, chunk.count, remap)
		_store_remapped_meta(file, track.cur_meta, track.cur_idx, remap)
		_write_u32(file, w_ctr)
		for c_chunk: _CounterChunk in track.ctr_chunks:
			_store_i64_prefix(file, c_chunk.ts, c_chunk.count)
		_store_i64_prefix(file, track.ctr_ts, track.ctr_idx)
		for c_chunk: _CounterChunk in track.ctr_chunks:
			_store_remapped_ids(file, c_chunk.name_ids, c_chunk.count, remap)
		_store_remapped_ids(file, track.ctr_name, track.ctr_idx, remap)
		for c_chunk: _CounterChunk in track.ctr_chunks:
			_store_f64_prefix(file, c_chunk.values, c_chunk.count)
		_store_f64_prefix(file, track.ctr_val, track.ctr_idx)

	_worker_mutex.unlock()
	file.flush()
	var byte_size := file.get_length()
	file.close()
	return {
		"ok": true,
		"path": path,
		"bytes": byte_size,
		"events": written_events,
		"counters": written_counters,
		"threads": thread_total,
	}


## Reconstructs per-thread nested scopes, frames, unclosed scopes and slowest functions directly in GDScript
## (used by `AaaTraceView` and headless checks). Call after `stop()` or while paused.
## Set `include_spans = true` with `spans_frame >= 0` to materialize spans only for that frame (and bucketed
## by thread ID in `spans_by_tid`), avoiding full-trace span allocations on long recordings.
func summarize(target_fps: float = 60.0, worst_count: int = 10, top_count: int = 20,
		include_spans: bool = false, spans_frame: int = -1) -> Dictionary:
	var fps := target_fps if is_finite(target_fps) and target_fps > 0.0 else 60.0
	var budget_ms := 1000.0 / fps
	var w_limit := maxi(worst_count, 0)
	var t_limit := maxi(top_count, 0)

	_worker_mutex.lock()
	var merged := _merge_name_tables()
	var names: PackedStringArray = merged["names"]
	var remap: PackedInt32Array = merged["worker_remap"]

	var main_ts := _collect_i64(_main_chunks, _cur_ts, _cur_idx)
	var main_meta := _collect_i32(_main_chunks, _cur_meta, _cur_idx)
	var main_ctr := _collect_counters(_main_ctr_chunks, _main_ctr_ts, _main_ctr_name, _main_ctr_val, _main_ctr_idx, PackedInt32Array())
	var raw_threads: Array[Dictionary] = []
	if _main_tid != 0 or main_ts.size() > 0 or (main_ctr["ts"] as PackedInt64Array).size() > 0:
		raw_threads.append({
			"raw_tid": _main_tid,
			"name": _thread_names.get(_main_tid, "Main"),
			"is_main": true,
			"ts": main_ts,
			"meta": main_meta,
			"ctr": main_ctr,
		})
	for tid: int in _sorted_worker_tids():
		var track: _ThreadTrack = _workers[tid]
		var w_ts := _collect_i64(track.chunks, track.cur_ts, track.cur_idx)
		var w_meta := _collect_i32_remapped(track.chunks, track.cur_meta, track.cur_idx, remap)
		var w_ctr := _collect_counters(track.ctr_chunks, track.ctr_ts, track.ctr_name, track.ctr_val, track.ctr_idx, remap)
		raw_threads.append({
			"raw_tid": tid,
			"name": _thread_names.get(tid, "Worker %d" % tid),
			"is_main": false,
			"ts": w_ts,
			"meta": w_meta,
			"ctr": w_ctr,
		})
	var start_us := _start_usec
	var stop_us := _stop_usec if not _recording else Time.get_ticks_usec()
	var dropped := _main_dropped_events + _worker_dropped_events
	var invalid := _main_invalid_values + _worker_invalid_values
	var mem := _allocated_bytes
	_worker_mutex.unlock()

	# Collect pause intervals (paired [start_rel, end_rel] in 64-bit usec) and frame marks from the main thread.
	var pauses := PackedInt64Array()
	var frame_marks := PackedInt64Array()
	if not raw_threads.is_empty() and bool(raw_threads[0]["is_main"]):
		var mts: PackedInt64Array = raw_threads[0]["ts"]
		var mmeta: PackedInt32Array = raw_threads[0]["meta"]
		var pause_open := -1
		for i in mts.size():
			var kind := mmeta[i] & 3
			var nid := mmeta[i] >> 2
			if kind == KIND_FRAME:
				frame_marks.append(mts[i])
			elif kind == KIND_CONTROL:
				if nid == CONTROL_PAUSE and pause_open < 0:
					pause_open = mts[i]
				elif nid == CONTROL_RESUME and pause_open >= 0:
					pauses.append(pause_open - start_us)
					pauses.append(mts[i] - start_us)
					pause_open = -1
		if pause_open >= 0:
			pauses.append(pause_open - start_us)
			pauses.append(maxi(stop_us, pause_open) - start_us)

	# Build frame windows [start_us, end_us, active_us] keeping every explicit mark_frame().
	var frames: Array[Dictionary] = []
	var total_events := 0
	for rt: Dictionary in raw_threads:
		total_events += (rt["ts"] as PackedInt64Array).size()
	if frame_marks.size() > 0:
		for fi in frame_marks.size():
			var f_start := frame_marks[fi]
			var f_end := frame_marks[fi + 1] if fi + 1 < frame_marks.size() else maxi(stop_us, f_start)
			var start_active := _compact_us(f_start - start_us, pauses)
			var active_us := _active_duration_us(f_start - start_us, f_end - start_us, pauses)
			frames.append({
				"frame": frames.size(),
				"start_us": f_start,
				"start_rel_us": f_start - start_us,
				"start_active_us": start_active,
				"end_us": f_end,
				"start_ms": start_active / 1000.0,
				"duration_ms": active_us / 1000.0,
				"over_budget_ms": maxf(0.0, active_us / 1000.0 - budget_ms),
			})
	elif total_events > 0:
		var active_us := _active_duration_us(0, maxi(0, stop_us - start_us), pauses)
		frames.append({
			"frame": 0,
			"start_us": start_us,
			"start_rel_us": 0,
			"start_active_us": 0,
			"end_us": maxi(stop_us, start_us),
			"start_ms": 0.0,
			"duration_ms": active_us / 1000.0,
			"over_budget_ms": maxf(0.0, active_us / 1000.0 - budget_ms),
		})

	var unclosed: Array[Dictionary] = []
	var unmatched: Array[Dictionary] = []
	var scope_stats: Dictionary[String, Dictionary] = {}
	var thread_summaries: Array[Dictionary] = []
	var all_spans: Array[Dictionary] = []
	var spans_by_tid: Dictionary[int, Array] = {}
	var counter_stats: Dictionary[String, Dictionary] = {}
	var total_scopes := 0
	var total_counters := 0
	var nesting_valid := true

	for t_idx in raw_threads.size():
		var rt: Dictionary = raw_threads[t_idx]
		var compact_tid := t_idx + 1
		var t_name: String = rt["name"]
		var ts_arr: PackedInt64Array = rt["ts"]
		var meta_arr: PackedInt32Array = rt["meta"]
		var stack: Array[Dictionary] = []
		var t_scopes := 0
		var t_scope_us := 0
		var tid_spans: Array = []

		for i in ts_arr.size():
			var ev_ts := ts_arr[i]
			var kind := meta_arr[i] & 3
			var nid := meta_arr[i] >> 2
			if kind == KIND_BEGIN:
				var sname := names[nid - 1] if nid >= 1 and nid <= names.size() else "(unknown)"
				var fidx := _frame_for_ts(ev_ts, frames)
				stack.append({
					"name": sname,
					"start_us": ev_ts,
					"children_us": 0,
					"depth": stack.size(),
					"frame": fidx,
				})
			elif kind == KIND_END:
				var ename := names[nid - 1] if nid >= 1 and nid <= names.size() else ""
				if stack.is_empty():
					unmatched.append({"name": ename, "thread": t_name, "tid": compact_tid,
							"ts_ms": _compact_us(ev_ts - start_us, pauses) / 1000.0})
					continue
				var match_idx := stack.size() - 1
				if not ename.is_empty() and String(stack[match_idx]["name"]) != ename:
					match_idx = -1
					for si in range(stack.size() - 1, -1, -1):
						if String(stack[si]["name"]) == ename:
							match_idx = si
							break
					if match_idx < 0:
						unmatched.append({"name": ename, "thread": t_name, "tid": compact_tid,
								"ts_ms": _compact_us(ev_ts - start_us, pauses) / 1000.0})
						continue
					while stack.size() - 1 > match_idx:
						var leaked: Dictionary = stack.pop_back()
						# Roll closed child time under the unwound unclosed scope up to the surviving parent.
						var surv: Dictionary = stack[stack.size() - 1]
						surv["children_us"] = int(surv["children_us"]) + int(leaked["children_us"])
						unclosed.append({
							"name": leaked["name"],
							"thread": t_name,
							"tid": compact_tid,
							"frame": leaked["frame"],
							"start_ms": _compact_us(int(leaked["start_us"]) - start_us, pauses) / 1000.0,
						})
				var opened: Dictionary = stack.pop_back()
				var open_rel := int(opened["start_us"]) - start_us
				var dur_us := _active_duration_us(open_rel, ev_ts - start_us, pauses)
				var child_us: int = opened["children_us"]
				if child_us > dur_us:
					nesting_valid = false
				var self_us := maxi(0, dur_us - child_us)
				if not stack.is_empty():
					var parent: Dictionary = stack[stack.size() - 1]
					parent["children_us"] = int(parent["children_us"]) + dur_us
				else:
					t_scope_us += dur_us
				t_scopes += 1
				total_scopes += 1
				var s_name: String = opened["name"]
				var agg: Dictionary = scope_stats.get(s_name, {})
				if agg.is_empty():
					agg = {"name": s_name, "total_us": 0, "self_us": 0, "max_us": 0, "calls": 0, "threads": {}}
					scope_stats[s_name] = agg
				agg["total_us"] = int(agg["total_us"]) + dur_us
				agg["self_us"] = int(agg["self_us"]) + self_us
				agg["max_us"] = maxi(int(agg["max_us"]), dur_us)
				agg["calls"] = int(agg["calls"]) + 1
				(agg["threads"] as Dictionary)[t_name] = true
				var s_frame: int = opened["frame"]
				if include_spans and (spans_frame < 0 or s_frame == spans_frame):
					var span_dict := {
						"name": s_name,
						"tid": compact_tid,
						"thread": t_name,
						"frame": s_frame,
						"depth": opened["depth"],
						"start_us": _compact_us(open_rel, pauses),
						"dur_us": dur_us,
						"self_us": self_us,
						"children_us": child_us,
					}
					all_spans.append(span_dict)
					tid_spans.append(span_dict)

		while not stack.is_empty():
			var leftover: Dictionary = stack.pop_back()
			var leftover_children: int = leftover["children_us"]
			if not stack.is_empty():
				var parent_rem: Dictionary = stack[stack.size() - 1]
				parent_rem["children_us"] = int(parent_rem["children_us"]) + leftover_children
			else:
				t_scope_us += leftover_children
			unclosed.append({
				"name": leftover["name"],
				"thread": t_name,
				"tid": compact_tid,
				"frame": leftover["frame"],
				"start_ms": _compact_us(int(leftover["start_us"]) - start_us, pauses) / 1000.0,
			})

		if include_spans:
			spans_by_tid[compact_tid] = tid_spans

		thread_summaries.append({
			"tid": compact_tid,
			"raw_tid": rt["raw_tid"],
			"name": t_name,
			"scope_count": t_scopes,
			"event_count": ts_arr.size(),
			"total_scope_ms": t_scope_us / 1000.0,
		})

		var ctr: Dictionary = rt["ctr"]
		var ctr_ts_arr: PackedInt64Array = ctr["ts"]
		var ctr_names: PackedInt32Array = ctr["name_ids"]
		var ctr_vals: PackedFloat64Array = ctr["values"]
		total_counters += ctr_names.size()
		for ci in ctr_names.size():
			var cnid := ctr_names[ci]
			var cname := names[cnid - 1] if cnid >= 1 and cnid <= names.size() else "(unknown)"
			var val := ctr_vals[ci]
			var cts := ctr_ts_arr[ci]
			var c_agg: Dictionary = counter_stats.get(cname, {})
			if c_agg.is_empty():
				counter_stats[cname] = {
					"count": 1, "min": val, "max": val, "mean": val, "last": val, "last_ts": cts,
				}
			else:
				var new_cnt := int(c_agg["count"]) + 1
				var old_mean: float = c_agg["mean"]
				c_agg["count"] = new_cnt
				c_agg["min"] = minf(float(c_agg["min"]), val)
				c_agg["max"] = maxf(float(c_agg["max"]), val)
				# Overflow-safe incremental mean for arbitrary finite float64 values.
				c_agg["mean"] = old_mean + (val / float(new_cnt) - old_mean / float(new_cnt))
				if cts >= int(c_agg["last_ts"]):
					c_agg["last"] = val
					c_agg["last_ts"] = cts

	var counters_out: Dictionary = {}
	for cname: String in counter_stats:
		var c_agg: Dictionary = counter_stats[cname]
		counters_out[cname] = {
			"count": int(c_agg["count"]),
			"min": c_agg["min"],
			"max": c_agg["max"],
			"mean": c_agg["mean"],
			"last": c_agg["last"],
		}

	var top_scopes: Array[Dictionary] = []
	for s_name: String in scope_stats:
		var agg: Dictionary = scope_stats[s_name]
		var calls: int = agg["calls"]
		var t_list: Array = (agg["threads"] as Dictionary).keys()
		t_list.sort()
		top_scopes.append({
			"name": s_name,
			"total_ms": int(agg["total_us"]) / 1000.0,
			"self_ms": int(agg["self_us"]) / 1000.0,
			"max_ms": int(agg["max_us"]) / 1000.0,
			"mean_ms": (int(agg["total_us"]) / 1000.0) / float(maxi(calls, 1)),
			"calls": calls,
			"threads": t_list,
		})
	top_scopes.sort_custom(_cmp_top_scope)
	if top_scopes.size() > t_limit:
		top_scopes.resize(t_limit)

	var frame_durs := PackedFloat64Array()
	var over_budget := 0
	for fr: Dictionary in frames:
		var d: float = fr["duration_ms"]
		frame_durs.append(d)
		if d > budget_ms:
			over_budget += 1
	var worst_frames: Array[Dictionary] = []
	worst_frames.assign(frames)
	worst_frames.sort_custom(_cmp_worst_frame)
	if worst_frames.size() > w_limit:
		worst_frames.resize(w_limit)

	var out := {
		"duration_ms": _active_duration_us(0, maxi(0, stop_us - start_us), pauses) / 1000.0,
		"target_fps": fps,
		"budget_ms": budget_ms,
		"frame_count": frames.size(),
		"frames_over_budget": over_budget,
		"frame_ms": _stats_f64(frame_durs),
		"event_count": total_events,
		"scope_count": total_scopes,
		"counter_count": total_counters,
		"dropped_events": dropped,
		"invalid_values": invalid,
		"memory_bytes": mem,
		"nesting_valid": nesting_valid,
		"threads": thread_summaries,
		"frames": frames,
		"worst_frames": worst_frames,
		"top_scopes": top_scopes,
		"counters": counters_out,
		"unclosed_scopes": unclosed,
		"unmatched_ends": unmatched,
	}
	if include_spans:
		out["spans"] = all_spans
		out["spans_by_tid"] = spans_by_tid
	return out


## Returns only the spans belonging to `frame_index`, pre-bucketed by compact `tid`, so `AaaTraceView` avoids
## allocating span dictionaries for all other frames on long recordings.
func frame_spans(frame_index: int, target_fps: float = 60.0) -> Dictionary:
	var res := summarize(target_fps, 0, 0, true, frame_index)
	return {
		"frame_index": frame_index,
		"spans_by_tid": res.get("spans_by_tid", {}),
		"span_count": (res.get("spans", []) as Array).size(),
	}


# --- internal helpers -----------------------------------------------------------------------------------------

func _set_recording_state(on: bool) -> void:
	if _recording == on:
		return
	_recording = on
	_enabled_count = maxi(0, _enabled_count + (1 if on else -1))
	enabled = _enabled_count > 0


func _reset_storage() -> void:
	_worker_mutex.lock()
	_set_recording_state(false)
	_paused = false
	_active = false
	_main_tid = 0
	_start_usec = 0
	_stop_usec = 0
	_allocated_bytes = 0
	_main_chunks.clear()
	_cur_ts = PackedInt64Array()
	_cur_meta = PackedInt32Array()
	_cur_idx = 0
	_cur_cap = 0
	_main_names.clear()
	_main_id_to_name = PackedStringArray()
	_main_ctr_chunks.clear()
	_main_ctr_ts = PackedInt64Array()
	_main_ctr_name = PackedInt32Array()
	_main_ctr_val = PackedFloat64Array()
	_main_ctr_idx = 0
	_main_ctr_cap = 0
	_main_dropped_events = 0
	_main_invalid_values = 0
	_workers.clear()
	_worker_names.clear()
	_worker_id_to_name = PackedStringArray()
	_thread_names.clear()
	_worker_dropped_events = 0
	_worker_invalid_values = 0
	_worker_mutex.unlock()


func _notify_listeners(event_kind: String) -> void:
	if _listeners.is_empty():
		return
	var snapshot := _listeners.duplicate()
	var dead: Array[Callable] = []
	for cb: Callable in snapshot:
		if cb.is_valid():
			cb.call(event_kind)
		else:
			dead.append(cb)
	for cb: Callable in dead:
		_listeners.erase(cb)


func _intern_main_name(scope_name: String) -> int:
	var key := scope_name if scope_name.length() <= MAX_NAME_CHARS else scope_name.substr(0, MAX_NAME_CHARS)
	var existing: int = _main_names.get(key, 0)
	if existing != 0:
		return existing
	if _main_id_to_name.size() >= MAX_NAMES:
		_main_dropped_events += 1
		return 0
	var new_id := _main_id_to_name.size() + 1
	_main_id_to_name.append(key)
	_main_names[key] = new_id
	return new_id


func _intern_worker_name_locked(scope_name: String) -> int:
	var key := scope_name if scope_name.length() <= MAX_NAME_CHARS else scope_name.substr(0, MAX_NAME_CHARS)
	var existing: int = _worker_names.get(key, 0)
	if existing != 0:
		return existing
	if _worker_id_to_name.size() >= MAX_NAMES:
		_worker_dropped_events += 1
		return 0
	var new_id := _worker_id_to_name.size() + 1
	_worker_id_to_name.append(key)
	_worker_names[key] = new_id
	return new_id


func _advance_main_chunk() -> bool:
	var need := _chunk_events * BYTES_PER_EVENT
	_worker_mutex.lock()
	if _allocated_bytes + need > _max_memory_bytes:
		_main_dropped_events += 1
		_worker_mutex.unlock()
		return false
	_allocated_bytes += need
	_worker_mutex.unlock()

	var finished := _EventChunk.new()
	finished.ts = _cur_ts
	finished.meta = _cur_meta
	finished.count = _cur_idx
	_main_chunks.append(finished)

	_cur_ts = PackedInt64Array()
	_cur_meta = PackedInt32Array()
	_cur_ts.resize(_chunk_events)
	_cur_meta.resize(_chunk_events)
	_cur_idx = 0
	_cur_cap = _chunk_events
	return true


func _advance_main_counter_chunk() -> bool:
	var need := COUNTER_CHUNK_SAMPLES * BYTES_PER_COUNTER
	_worker_mutex.lock()
	if _allocated_bytes + need > _max_memory_bytes:
		_main_dropped_events += 1
		_worker_mutex.unlock()
		return false
	_allocated_bytes += need
	_worker_mutex.unlock()

	if _main_ctr_idx > 0:
		var finished := _CounterChunk.new()
		finished.ts = _main_ctr_ts
		finished.name_ids = _main_ctr_name
		finished.values = _main_ctr_val
		finished.count = _main_ctr_idx
		_main_ctr_chunks.append(finished)

	_main_ctr_ts = PackedInt64Array()
	_main_ctr_name = PackedInt32Array()
	_main_ctr_val = PackedFloat64Array()
	_main_ctr_ts.resize(COUNTER_CHUNK_SAMPLES)
	_main_ctr_name.resize(COUNTER_CHUNK_SAMPLES)
	_main_ctr_val.resize(COUNTER_CHUNK_SAMPLES)
	_main_ctr_idx = 0
	_main_ctr_cap = COUNTER_CHUNK_SAMPLES
	return true


func _append_main_control(ts_usec: int, control_id: int) -> void:
	# Called under `_worker_mutex` from `pause()` / `resume()`.
	if _cur_idx >= _cur_cap:
		var need := _chunk_events * BYTES_PER_EVENT
		if _allocated_bytes + need > _max_memory_bytes:
			_main_dropped_events += 1
			return
		_allocated_bytes += need
		var finished := _EventChunk.new()
		finished.ts = _cur_ts
		finished.meta = _cur_meta
		finished.count = _cur_idx
		_main_chunks.append(finished)
		_cur_ts = PackedInt64Array()
		_cur_meta = PackedInt32Array()
		_cur_ts.resize(_chunk_events)
		_cur_meta.resize(_chunk_events)
		_cur_idx = 0
		_cur_cap = _chunk_events
	_cur_ts[_cur_idx] = ts_usec
	_cur_meta[_cur_idx] = (control_id << 2) | KIND_CONTROL
	_cur_idx += 1


func _record_worker(tid: int, scope_name: String, kind: int) -> void:
	_worker_mutex.lock()
	if not _recording:
		_worker_mutex.unlock()
		return
	var name_id := 0
	if kind == KIND_BEGIN:
		name_id = _worker_names.get(scope_name, 0)
		if name_id == 0:
			if scope_name.is_empty():
				_worker_mutex.unlock()
				return
			name_id = _intern_worker_name_locked(scope_name)
			if name_id == 0:
				_worker_mutex.unlock()
				return
	elif kind == KIND_END and not scope_name.is_empty():
		name_id = _worker_names.get(scope_name, 0)
		if name_id == 0:
			name_id = _intern_worker_name_locked(scope_name)
			if name_id == 0:
				_worker_mutex.unlock()
				return
	var track := _get_or_create_worker_locked(tid)
	if track.cur_idx >= track.cur_cap:
		var need := WORKER_CHUNK_EVENTS * BYTES_PER_EVENT
		if _allocated_bytes + need > _max_memory_bytes:
			_worker_dropped_events += 1
			_worker_mutex.unlock()
			return
		_allocated_bytes += need
		if track.cur_idx > 0:
			var finished := _EventChunk.new()
			finished.ts = track.cur_ts
			finished.meta = track.cur_meta
			finished.count = track.cur_idx
			track.chunks.append(finished)
		track.cur_ts = PackedInt64Array()
		track.cur_meta = PackedInt32Array()
		track.cur_ts.resize(WORKER_CHUNK_EVENTS)
		track.cur_meta.resize(WORKER_CHUNK_EVENTS)
		track.cur_idx = 0
		track.cur_cap = WORKER_CHUNK_EVENTS
	track.cur_ts[track.cur_idx] = Time.get_ticks_usec()
	track.cur_meta[track.cur_idx] = (name_id << 2) | kind
	track.cur_idx += 1
	_worker_mutex.unlock()


func _record_worker_counter(tid: int, counter_name: String, value: float) -> void:
	_worker_mutex.lock()
	if not _recording:
		_worker_mutex.unlock()
		return
	var name_id: int = _worker_names.get(counter_name, 0)
	if name_id == 0:
		name_id = _intern_worker_name_locked(counter_name)
		if name_id == 0:
			_worker_mutex.unlock()
			return
	var track := _get_or_create_worker_locked(tid)
	if track.ctr_idx >= track.ctr_cap:
		var need := COUNTER_CHUNK_SAMPLES * BYTES_PER_COUNTER
		if _allocated_bytes + need > _max_memory_bytes:
			_worker_dropped_events += 1
			_worker_mutex.unlock()
			return
		_allocated_bytes += need
		if track.ctr_idx > 0:
			var finished := _CounterChunk.new()
			finished.ts = track.ctr_ts
			finished.name_ids = track.ctr_name
			finished.values = track.ctr_val
			finished.count = track.ctr_idx
			track.ctr_chunks.append(finished)
		track.ctr_ts = PackedInt64Array()
		track.ctr_name = PackedInt32Array()
		track.ctr_val = PackedFloat64Array()
		track.ctr_ts.resize(COUNTER_CHUNK_SAMPLES)
		track.ctr_name.resize(COUNTER_CHUNK_SAMPLES)
		track.ctr_val.resize(COUNTER_CHUNK_SAMPLES)
		track.ctr_idx = 0
		track.ctr_cap = COUNTER_CHUNK_SAMPLES
	track.ctr_ts[track.ctr_idx] = Time.get_ticks_usec()
	track.ctr_name[track.ctr_idx] = name_id
	track.ctr_val[track.ctr_idx] = value
	track.ctr_idx += 1
	_worker_mutex.unlock()


func _get_or_create_worker_locked(tid: int) -> _ThreadTrack:
	if _workers.has(tid):
		return _workers[tid]
	var track := _ThreadTrack.new()
	track.raw_tid = tid
	_workers[tid] = track
	return track


func _merge_name_tables() -> Dictionary:
	var names := _main_id_to_name.duplicate()
	var lookup: Dictionary[String, int] = {}
	for i in names.size():
		lookup[names[i]] = i + 1
	var remap := PackedInt32Array()
	remap.resize(_worker_id_to_name.size() + 1)
	remap[0] = 0
	for i in _worker_id_to_name.size():
		var w_name := _worker_id_to_name[i]
		var mapped: int = lookup.get(w_name, 0)
		if mapped == 0:
			names.append(w_name)
			mapped = names.size()
			lookup[w_name] = mapped
		remap[i + 1] = mapped
	return {"names": names, "worker_remap": remap}


func _sorted_worker_tids() -> Array[int]:
	var tids: Array[int] = []
	for tid: int in _workers:
		tids.append(tid)
	tids.sort_custom(_cmp_worker_tid)
	return tids


func _cmp_worker_tid(a: int, b: int) -> bool:
	var na: String = _thread_names.get(a, "Worker %d" % a)
	var nb: String = _thread_names.get(b, "Worker %d" % b)
	if na != nb:
		return na < nb
	return a < b


static func _cmp_top_scope(a: Dictionary, b: Dictionary) -> bool:
	if float(a["self_ms"]) != float(b["self_ms"]):
		return float(a["self_ms"]) > float(b["self_ms"])
	if float(a["total_ms"]) != float(b["total_ms"]):
		return float(a["total_ms"]) > float(b["total_ms"])
	return String(a["name"]) < String(b["name"])


static func _cmp_worst_frame(a: Dictionary, b: Dictionary) -> bool:
	if float(a["duration_ms"]) != float(b["duration_ms"]):
		return float(a["duration_ms"]) > float(b["duration_ms"])
	return int(a["frame"]) < int(b["frame"])


func _main_event_count() -> int:
	var n := _cur_idx
	for chunk: _EventChunk in _main_chunks:
		n += chunk.count
	return n


func _main_counter_count() -> int:
	var n := _main_ctr_idx
	for chunk: _CounterChunk in _main_ctr_chunks:
		n += chunk.count
	return n


static func _track_event_count(track: _ThreadTrack) -> int:
	var n := track.cur_idx
	for chunk: _EventChunk in track.chunks:
		n += chunk.count
	return n


static func _track_counter_count(track: _ThreadTrack) -> int:
	var n := track.ctr_idx
	for chunk: _CounterChunk in track.ctr_chunks:
		n += chunk.count
	return n


static func _write_thread_header(file: FileAccess, raw_tid: int, t_name: String, ev_count: int) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_64(raw_tid)
	var nb := t_name.to_utf8_buffer()
	buf.put_u16(nb.size())
	if not nb.is_empty():
		buf.put_data(nb)
	buf.put_u32(ev_count)
	file.store_buffer(buf.data_array)


static func _write_u32(file: FileAccess, value: int) -> void:
	var buf := StreamPeerBuffer.new()
	buf.big_endian = false
	buf.put_u32(value)
	file.store_buffer(buf.data_array)


static func _store_i64_prefix(file: FileAccess, arr: PackedInt64Array, count: int) -> void:
	if count <= 0:
		return
	var view := arr if count == arr.size() else arr.slice(0, count)
	file.store_buffer(view.to_byte_array())


static func _store_i32_prefix(file: FileAccess, arr: PackedInt32Array, count: int) -> void:
	if count <= 0:
		return
	var view := arr if count == arr.size() else arr.slice(0, count)
	file.store_buffer(view.to_byte_array())


static func _store_f64_prefix(file: FileAccess, arr: PackedFloat64Array, count: int) -> void:
	if count <= 0:
		return
	var view := arr if count == arr.size() else arr.slice(0, count)
	file.store_buffer(view.to_byte_array())


static func _store_remapped_meta(file: FileAccess, arr: PackedInt32Array, count: int, remap: PackedInt32Array) -> void:
	if count <= 0:
		return
	var out := PackedInt32Array()
	out.resize(count)
	for i in count:
		var m := arr[i]
		out[i] = (remap[m >> 2] << 2) | (m & 3)
	file.store_buffer(out.to_byte_array())


static func _store_remapped_ids(file: FileAccess, arr: PackedInt32Array, count: int, remap: PackedInt32Array) -> void:
	if count <= 0:
		return
	var out := PackedInt32Array()
	out.resize(count)
	for i in count:
		out[i] = remap[arr[i]]
	file.store_buffer(out.to_byte_array())


static func _collect_i64(chunks: Array[_EventChunk], cur: PackedInt64Array, cur_idx: int) -> PackedInt64Array:
	var total := cur_idx
	for c: _EventChunk in chunks:
		total += c.count
	var out := PackedInt64Array()
	out.resize(total)
	var pos := 0
	for c: _EventChunk in chunks:
		for i in c.count:
			out[pos] = c.ts[i]
			pos += 1
	for i in cur_idx:
		out[pos] = cur[i]
		pos += 1
	return out


static func _collect_i32(chunks: Array[_EventChunk], cur: PackedInt32Array, cur_idx: int) -> PackedInt32Array:
	var total := cur_idx
	for c: _EventChunk in chunks:
		total += c.count
	var out := PackedInt32Array()
	out.resize(total)
	var pos := 0
	for c: _EventChunk in chunks:
		for i in c.count:
			out[pos] = c.meta[i]
			pos += 1
	for i in cur_idx:
		out[pos] = cur[i]
		pos += 1
	return out


static func _collect_i32_remapped(chunks: Array[_EventChunk], cur: PackedInt32Array, cur_idx: int,
		remap: PackedInt32Array) -> PackedInt32Array:
	var total := cur_idx
	for c: _EventChunk in chunks:
		total += c.count
	var out := PackedInt32Array()
	out.resize(total)
	var pos := 0
	for c: _EventChunk in chunks:
		for i in c.count:
			var m := c.meta[i]
			out[pos] = (remap[m >> 2] << 2) | (m & 3)
			pos += 1
	for i in cur_idx:
		var m := cur[i]
		out[pos] = (remap[m >> 2] << 2) | (m & 3)
		pos += 1
	return out


static func _collect_counters(chunks: Array[_CounterChunk], cur_ts: PackedInt64Array, cur_name: PackedInt32Array,
		cur_val: PackedFloat64Array, cur_idx: int, remap: PackedInt32Array) -> Dictionary:
	var total := cur_idx
	for c: _CounterChunk in chunks:
		total += c.count
	var ts_out := PackedInt64Array()
	var nm_out := PackedInt32Array()
	var vl_out := PackedFloat64Array()
	ts_out.resize(total)
	nm_out.resize(total)
	vl_out.resize(total)
	var use_remap := not remap.is_empty()
	var pos := 0
	for c: _CounterChunk in chunks:
		for i in c.count:
			ts_out[pos] = c.ts[i]
			nm_out[pos] = remap[c.name_ids[i]] if use_remap else c.name_ids[i]
			vl_out[pos] = c.values[i]
			pos += 1
	for i in cur_idx:
		ts_out[pos] = cur_ts[i]
		nm_out[pos] = remap[cur_name[i]] if use_remap else cur_name[i]
		vl_out[pos] = cur_val[i]
		pos += 1
	return {"ts": ts_out, "name_ids": nm_out, "values": vl_out}


static func _compact_us(rel_us: int, pauses: PackedInt64Array) -> int:
	return _active_duration_us(0, maxi(0, rel_us), pauses)


static func _active_duration_us(start_rel: int, end_rel: int, pauses: PackedInt64Array) -> int:
	if end_rel <= start_rel:
		return 0
	var paused := 0
	var i := 0
	while i + 1 < pauses.size():
		var lo := maxi(start_rel, pauses[i])
		var hi := mini(end_rel, pauses[i + 1])
		if hi > lo:
			paused += hi - lo
		i += 2
	return maxi(0, (end_rel - start_rel) - paused)


static func _frame_for_ts(ts_us: int, frames: Array[Dictionary]) -> int:
	if frames.is_empty():
		return 0
	var lo := 0
	var hi := frames.size() - 1
	while lo <= hi:
		var mid := (lo + hi) >> 1
		var fr: Dictionary = frames[mid]
		if ts_us < int(fr["start_us"]):
			hi = mid - 1
		elif ts_us >= int(fr["end_us"]) and mid < frames.size() - 1:
			lo = mid + 1
		else:
			return mid
	return clampi(lo, 0, frames.size() - 1)


static func _stats_f64(values: PackedFloat64Array) -> Dictionary:
	if values.is_empty():
		return {}
	var sorted := values.duplicate()
	sorted.sort()
	var total := 0.0
	for v: float in sorted:
		total += v
	return {
		"mean": total / float(sorted.size()),
		"median": _percentile_f64(sorted, 0.5),
		"p95": _percentile_f64(sorted, 0.95),
		"p99": _percentile_f64(sorted, 0.99),
		"max": sorted[sorted.size() - 1],
		"min": sorted[0],
	}


static func _percentile_f64(sorted: PackedFloat64Array, q: float) -> float:
	var pos := q * float(sorted.size() - 1)
	var lo := int(floor(pos))
	var hi := mini(lo + 1, sorted.size() - 1)
	return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - float(lo))
