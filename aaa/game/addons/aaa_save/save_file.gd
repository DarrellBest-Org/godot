class_name AaaSaveFile
extends RefCounted
## Versioned, checksummed, atomic save-file container with backup rotation and cloud-copy hooks.
##
## Binary layout (little-endian):
##   Header block:
##     [4B magic "AAAS"][u32 format_version][u16 game_ver_len][game_ver UTF-8]
##     [u32 header_len][header_json UTF-8 (sorted keys)][u32 section_count][32B header_sha256]
##   Repeated section_count times (sorted by UTF-8 name):
##     [u16 name_len][name UTF-8][u32 codec][u32 raw_len][u32 comp_len][32B section_sha256][comp_bytes]
##
## `header_sha256` covers every byte from magic through section_count, letting `read_header()` verify and inspect
## metadata (Unix time in s, play time in s, label, thumbnail size in px) without loading any section body.
## Each `section_sha256` covers section metadata + compressed bytes and is verified before decompression.
## Payloads encode plain Variant values only (no `str_to_var`, `bytes_to_var`, Objects, Callables, Signals,
## RIDs or NaN floats), bounds-checked against remaining bytes and hard size caps before any allocation.

const SaveJob := preload("res://addons/aaa_save/save_job.gd")

const MAGIC := "AAAS"
const THUMBNAIL_SECTION := "_thumbnail"
const CODEC_DEFLATE := 1  # zlib (RFC 1950), matches FileAccess.COMPRESSION_DEFLATE
const CODEC_ZSTD := 2  # Zstandard, matches FileAccess.COMPRESSION_ZSTD
const DEFAULT_BACKUP_COUNT := 3
const _WRITE_CHUNK_BYTES := 1048576  # 1 MiB chunks for responsive cancellation on async writes

const MAX_GAME_VERSION_BYTES := 256
const MAX_SECTION_NAME_BYTES := 256
const MAX_SECTIONS := 256
const MAX_HEADER_BYTES := 262144  # 256 KiB
const MAX_SECTION_BYTES := 33554432  # 32 MiB
const MAX_STRING_BYTES := 8388608  # 8 MiB
const MAX_COLLECTION_LEN := 1000000
const MAX_DEPTH := 64

enum _Tag {
	NIL, BOOL, INT, FLOAT, STRING, VECTOR2, VECTOR2I, RECT2, RECT2I, VECTOR3, VECTOR3I,
	TRANSFORM2D, VECTOR4, VECTOR4I, PLANE, QUATERNION, AABB, BASIS, TRANSFORM3D, PROJECTION,
	COLOR, STRING_NAME, NODE_PATH, DICTIONARY, ARRAY, PACKED_BYTE, PACKED_INT32, PACKED_INT64,
	PACKED_FLOAT32, PACKED_FLOAT64, PACKED_STRING, PACKED_VECTOR2, PACKED_VECTOR3, PACKED_COLOR, PACKED_VECTOR4,
}

const _F64_COUNTS := {
	_Tag.FLOAT: 1, _Tag.VECTOR2: 2, _Tag.RECT2: 4, _Tag.VECTOR3: 3, _Tag.TRANSFORM2D: 6, _Tag.VECTOR4: 4,
	_Tag.PLANE: 4, _Tag.QUATERNION: 4, _Tag.AABB: 6, _Tag.BASIS: 9, _Tag.TRANSFORM3D: 12,
	_Tag.PROJECTION: 16, _Tag.COLOR: 4,
}
const _I32_COUNTS := {_Tag.VECTOR2I: 2, _Tag.RECT2I: 4, _Tag.VECTOR3I: 3, _Tag.VECTOR4I: 4}

## Cloud-copy hook: emitted after a save is flushed and atomically renamed into place.
signal cloud_upload_ready(path: String, sha256: String, byte_size: int, header: Dictionary)
## Cloud-copy hook: emitted before reading a save so a cloud adapter can pull newer copies first.
signal cloud_pull_requested(path: String)
## Cloud-copy hook: emitted after a save (or fallback backup) is verified and loaded.
signal save_loaded(path: String, sha256: String, used_backup: bool)

var game_version := "0.1.0"
var format_version := 1
var backup_count := DEFAULT_BACKUP_COUNT
var compression_codec := CODEC_ZSTD
var max_header_bytes := MAX_HEADER_BYTES
var max_section_bytes := MAX_SECTION_BYTES

var _active_job: SaveJob = null
var _save_queue: Array[SaveJob] = []
var _shutting_down := false


static func backup_path(path: String, index: int) -> String:
	return "%s.bak.%d" % [path, index]


static func temp_path(path: String) -> String:
	return path + ".tmp"


## SHA-256 hex digest of a file on disk without decoding it (for cloud sync checks), or "" if missing.
static func file_sha256(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	var rem := file.get_length()
	while rem > 0:
		var chunk := file.get_buffer(mini(rem, 65536))
		if chunk.is_empty():
			break
		ctx.update(chunk)
		rem -= chunk.size()
	file.close()
	return ctx.finish().hex_encode()


## Writes `sections`, `header` and optional `thumbnail` to a temporary file, flushes it, rotates backups of the
## previous good file, and atomically renames the temporary file over `path`.
func save_file(
	path: String, sections: Dictionary, header: Dictionary = {}, version: int = -1, thumbnail: Image = null
) -> Dictionary:
	if _shutting_down:
		return _err("shutting_down", "cannot submit a save during shutdown")
	wait_all()
	var prepared := _prepare_payload(path, sections, header, version, thumbnail, false)
	if not prepared["ok"]:
		return prepared
	var res := _execute_save_payload(prepared["payload"], Callable())
	if not res["ok"]:
		return res
	cloud_upload_ready.emit(path, res["sha256"], res["bytes"], (res["header"] as Dictionary).duplicate(true))
	return {"ok": true, "path": path, "sha256": res["sha256"], "bytes": res["bytes"],
			"format_version": res["format_version"], "header": res["header"]}


## Snapshots `sections`, `header` and optional `thumbnail` on the main thread (O(1) copy-on-write for packed arrays
## and image bytes) and queues encoding, compression, checksumming and atomic disk I/O on `WorkerThreadPool`.
## Multiple calls execute strictly in FIFO order, one worker task at a time; produces bytes identical to `save_file()`.
## Set `clone_sections = false` only when transferring ownership of a detached snapshot that the caller
## will not mutate while the save runs, including any packed arrays in the snapshot.
func save_file_async(
	path: String, sections: Dictionary, header: Dictionary = {}, version: int = -1,
	thumbnail: Image = null, clone_sections: bool = true
) -> SaveJob:
	if _shutting_down:
		return SaveJob._create_failed(path, _err("shutting_down", "cannot submit a save during shutdown"), 0.0)
	var t0 := Time.get_ticks_usec()
	var prepared := _prepare_payload(path, sections, header, version, thumbnail, clone_sections)
	var snap_ms := (Time.get_ticks_usec() - t0) / 1000.0
	if not prepared["ok"]:
		return SaveJob._create_failed(path, prepared, snap_ms)
	var prev: SaveJob = _save_queue[_save_queue.size() - 1] if not _save_queue.is_empty() else _active_job
	var job := SaveJob._create_queued(path, _worker_callable(), prepared["payload"], snap_ms, weakref(self), prev)
	_save_queue.append(job)
	_pump_queue()
	return job


## Non-blocking main-thread poll: collects any finished worker task, emits `cloud_upload_ready` and `job.finished`,
## and starts the next queued save. Returns the number of jobs completed; zero cost when no saves are pending.
func poll_async() -> int:
	if _active_job == null and _save_queue.is_empty():
		return 0
	var completed := 0
	while _active_job != null and _finalize_active(false):
		completed += 1
		_pump_queue()
	if _active_job == null and not _save_queue.is_empty():
		_pump_queue()
	return completed


## Blocks until every running and queued async save has finished in FIFO order, returning their result dictionaries.
func wait_all() -> Array[Dictionary]:
	var results: Array[Dictionary] = []
	if _active_job == null and _save_queue.is_empty():
		return results
	_pump_queue()
	while _active_job != null:
		var job := _active_job
		_finalize_active(true)
		results.append(job.result)
		_pump_queue()
	return results


## Blocks until `target` finishes, draining any earlier queued jobs first to preserve FIFO order.
func wait_for(target: SaveJob) -> Dictionary:
	if target == null:
		return _err("invalid_job", "target save job is null")
	_pump_queue()
	while not target.is_done() and _active_job != null:
		_finalize_active(true)
		_pump_queue()
	return target.result


## Cancels all queued jobs immediately and asks any running job to abort before renaming `<path>.tmp`.
func cancel_pending() -> int:
	# Callbacks can inspect siblings, wait for a job or submit a new save. Finish cancelling
	# the original batch before notifying any of them.
	var queued := _save_queue
	_save_queue = []
	var count := queued.size()
	if _active_job != null:
		_active_job.cancel()
		count += 1
	for job in queued:
		job._cancel_queued()
	for job in queued:
		job._emit_finished()
	return count


## Cancels all queued jobs and waits for any running worker task to abort cleanly before shutdown.
## Saves submitted by callbacks during shutdown fail with `shutting_down`. The instance can be reused afterwards.
func shutdown() -> void:
	if _shutting_down:
		return
	_shutting_down = true
	cancel_pending()
	if _active_job != null:
		_finalize_active(true)
	_shutting_down = false


func has_pending_saves() -> bool:
	return _active_job != null or not _save_queue.is_empty()


func pending_save_count() -> int:
	return (1 if _active_job != null else 0) + _save_queue.size()


## Reads and verifies only the preamble and JSON header without loading or decompressing section bodies.
func read_header(path: String, fallback_to_backup: bool = false) -> Dictionary:
	return _with_backups(path, fallback_to_backup, func(p: String) -> Dictionary:
		return _read_container_cfg(p, false, false, max_header_bytes, max_section_bytes))


## Reads and verifies the header and `_thumbnail` section without decompressing or loading other sections.
## Only falls back to backups when the file is missing or damaged, never when an intact save simply has no thumbnail.
func read_thumbnail(path: String, fallback_to_backup: bool = true) -> Dictionary:
	return _with_backups(path, fallback_to_backup, func(p: String) -> Dictionary:
		return _read_thumbnail_from_file(p, max_header_bytes, max_section_bytes),
		PackedStringArray(["no_thumbnail"]))


## Decodes the `_thumbnail` section from a `load_file()` result (or raw sections Dictionary) into an `Image`.
static func extract_thumbnail(loaded_or_sections: Dictionary) -> Dictionary:
	var secs: Dictionary = loaded_or_sections["sections"] if loaded_or_sections.get("sections") is Dictionary else loaded_or_sections
	if not secs.has(THUMBNAIL_SECTION):
		return _err("no_thumbnail", "save contains no thumbnail")
	return SaveJob.decode_thumbnail_section(secs[THUMBNAIL_SECTION])


## Loads and verifies every section of `path`, falling back from `.bak.1` to `.bak.N` when damaged.
func load_file(path: String, fallback_to_backup: bool = true) -> Dictionary:
	cloud_pull_requested.emit(path)
	var res := _with_backups(path, fallback_to_backup, func(p: String) -> Dictionary:
		return _read_container_cfg(p, true, true, max_header_bytes, max_section_bytes))
	if res["ok"]:
		save_loaded.emit(res["loaded_from"], res["sha256"], res["used_backup"])
	return res


func _remove_queued_job(job: SaveJob) -> void:
	_save_queue.erase(job)


func _pump_queue() -> void:
	if _active_job != null:
		return
	while not _save_queue.is_empty():
		var next := _save_queue.pop_front() as SaveJob
		if next.is_done():
			continue
		_active_job = next
		_active_job._start_worker()
		return


func _finalize_active(blocking: bool) -> bool:
	if _active_job == null:
		return false
	if not _active_job._collect_worker(blocking):
		return false
	var done_job := _active_job
	_active_job = null
	done_job._unlink()
	if done_job.is_ok() and not cloud_upload_ready.get_connections().is_empty():
		var res := done_job.result
		cloud_upload_ready.emit(done_job.path, res["sha256"], res["bytes"], (res["header"] as Dictionary).duplicate(true))
	done_job._emit_finished()
	return true


func _prepare_payload(
	path: String, sections: Dictionary, raw_header: Dictionary, version: int, thumbnail: Image, deep_copy: bool
) -> Dictionary:
	if path.is_empty():
		return _err("invalid_path", "save path must not be empty")
	var ver := format_version if version < 0 else version
	if ver < 1:
		return _err("invalid_version", "format_version must be >= 1")
	if game_version.length() > MAX_GAME_VERSION_BYTES or (game_version.length() > 64 and game_version.to_utf8_buffer().size() > MAX_GAME_VERSION_BYTES):
		return _err("invalid_header", "game_version exceeds %d bytes" % MAX_GAME_VERSION_BYTES)
	if _godot_codec(compression_codec) < 0:
		return _err("invalid_codec", "unsupported compression codec %d" % compression_codec)
	var thumb_snap := {}
	var effective_header := raw_header
	if thumbnail != null:
		if sections.has(THUMBNAIL_SECTION):
			return _err("invalid_section", "section '%s' is reserved when thumbnail is provided" % THUMBNAIL_SECTION, THUMBNAIL_SECTION)
		thumb_snap = SaveJob.snapshot_thumbnail(thumbnail)
		if not thumb_snap["ok"]:
			return thumb_snap
		# Generated dimensions may have a different type from the caller's header values.
		effective_header = {}
		effective_header.assign(raw_header)
		effective_header["thumbnail_size"] = [int(thumb_snap["width"]), int(thumb_snap["height"])]
	var hdr_res := _validate_header(effective_header, true)
	if not hdr_res["ok"]:
		return hdr_res
	var validated_hdr: Dictionary = hdr_res["header"]
	if max_header_bytes < 512 or String(validated_hdr["label"]).length() > (max_header_bytes >> 3):
		var header_bytes := JSON.stringify(validated_hdr, "", true).to_utf8_buffer()
		if header_bytes.size() > max_header_bytes:
			return _err("limit_exceeded", "JSON header exceeds %d bytes" % max_header_bytes)
	var total_sections := sections.size() + (1 if thumbnail != null else 0)
	if total_sections > MAX_SECTIONS:
		return _err("limit_exceeded", "section count exceeds %d" % MAX_SECTIONS)
	for key: Variant in sections:
		if typeof(key) != TYPE_STRING:
			return _err("invalid_section", "section names must be 1..%d UTF-8 bytes" % MAX_SECTION_NAME_BYTES)
		var skey := String(key)
		if skey.is_empty() or skey.length() > MAX_SECTION_NAME_BYTES or (skey.length() > 64 and skey.to_utf8_buffer().size() > MAX_SECTION_NAME_BYTES):
			return _err("invalid_section", "section names must be 1..%d UTF-8 bytes" % MAX_SECTION_NAME_BYTES)
	# Duplicate the whole dictionary so packed arrays at the top level get the same
	# copy-on-write snapshot as nested ones. A thumbnail needs an untyped container.
	var sections_copy := sections.duplicate(true) if deep_copy else sections
	if thumbnail != null and (not deep_copy or sections_copy.is_typed()):
		var with_thumbnail := {}
		with_thumbnail.assign(sections_copy)
		sections_copy = with_thumbnail
	return {"ok": true, "payload": {
		"path": path,
		"ver": ver,
		"game_version": game_version,
		"backup_count": backup_count,
		"compression_codec": compression_codec,
		"max_header_bytes": max_header_bytes,
		"max_section_bytes": max_section_bytes,
		"sections": sections_copy,
		"header": validated_hdr,
		"thumbnail_snap": thumb_snap,
	}}


static func _worker_callable() -> Callable:
	return _execute_save_payload


static func _execute_save_payload(payload: Dictionary, cancel_check: Callable = Callable()) -> Dictionary:
	var t_start := Time.get_ticks_usec()
	if _is_cancelled(cancel_check):
		return _err("cancelled", "save cancelled before encode")
	var path: String = payload["path"]
	var ver: int = payload["ver"]
	var gv: String = payload["game_version"]
	var bak_count: int = payload["backup_count"]
	var codec: int = payload["compression_codec"]
	var hdr_cap: int = payload["max_header_bytes"]
	var sec_cap: int = payload["max_section_bytes"]
	var sections: Dictionary = payload["sections"]
	var header: Dictionary = payload["header"]
	var thumb_snap: Dictionary = payload["thumbnail_snap"]

	var t_enc := Time.get_ticks_usec()
	if not thumb_snap.is_empty():
		var thumb_enc := SaveJob.encode_thumbnail_png(thumb_snap)
		if not thumb_enc["ok"]:
			return thumb_enc
		sections[THUMBNAIL_SECTION] = thumb_enc["section"]
	var built := _build_container_cfg(sections, header, ver, gv, codec, hdr_cap, sec_cap, cancel_check)
	var encode_ms := (Time.get_ticks_usec() - t_enc) / 1000.0
	if not built["ok"]:
		return built

	var t_io := Time.get_ticks_usec()
	var container: PackedByteArray = built["bytes"]
	var commit := _commit_container_cfg(path, container, bak_count, hdr_cap, sec_cap, cancel_check)
	var io_ms := (Time.get_ticks_usec() - t_io) / 1000.0
	if not commit["ok"]:
		return commit
	return {
		"ok": true,
		"path": path,
		"sha256": built["sha256"],
		"bytes": container.size(),
		"format_version": ver,
		"header": built["header"],
		"encode_ms": encode_ms,
		"io_ms": io_ms,
		"worker_ms": (Time.get_ticks_usec() - t_start) / 1000.0,
	}


func _with_backups(
	path: String, fallback: bool, reader: Callable, stop_codes: PackedStringArray = PackedStringArray()
) -> Dictionary:
	var primary: Dictionary = reader.call(path)
	if primary["ok"] or stop_codes.has(String(primary.get("code", ""))):
		primary.merge({"path": path, "loaded_from": path, "used_backup": false, "backup_index": 0}, true)
		if not primary["ok"]:
			primary["failed_backups"] = []
		return primary
	var failed: Array[Dictionary] = []
	if fallback and backup_count > 0:
		for idx in range(1, backup_count + 1):
			var bak := backup_path(path, idx)
			if not FileAccess.file_exists(bak):
				continue
			var res: Dictionary = reader.call(bak)
			if res["ok"] or stop_codes.has(String(res.get("code", ""))):
				res.merge({"path": path, "loaded_from": bak, "used_backup": true, "backup_index": idx,
						"primary_error": primary, "failed_backups": failed}, true)
				return res
			failed.append({"backup_index": idx, "path": bak, "code": res["code"],
					"error": res["error"], "section": res.get("section", "")})
	return {"ok": false, "path": path, "code": primary["code"], "error": primary["error"],
			"section": primary.get("section", ""), "primary_error": primary, "failed_backups": failed}


static func _build_container_cfg(
	sections: Dictionary, raw_header: Dictionary, ver: int, gv: String, codec: int,
	hdr_cap: int, sec_cap: int, cancel_check: Callable = Callable()
) -> Dictionary:
	if ver < 1:
		return _err("invalid_version", "format_version must be >= 1")
	var gv_bytes := gv.to_utf8_buffer()
	if gv_bytes.size() > MAX_GAME_VERSION_BYTES:
		return _err("invalid_header", "game_version exceeds %d bytes" % MAX_GAME_VERSION_BYTES)
	var hdr_res := _validate_header(raw_header, true)
	if not hdr_res["ok"]:
		return hdr_res
	var header_bytes := JSON.stringify(hdr_res["header"], "", true).to_utf8_buffer()
	if header_bytes.size() > hdr_cap:
		return _err("limit_exceeded", "JSON header exceeds %d bytes" % hdr_cap)
	var names: Array[String] = []
	for key: Variant in sections:
		if typeof(key) != TYPE_STRING or String(key).is_empty() or String(key).to_utf8_buffer().size() > MAX_SECTION_NAME_BYTES:
			return _err("invalid_section", "section names must be 1..%d UTF-8 bytes" % MAX_SECTION_NAME_BYTES)
		names.append(String(key))
	if names.size() > MAX_SECTIONS:
		return _err("limit_exceeded", "section count exceeds %d" % MAX_SECTIONS)
	names.sort()
	var g_codec := _godot_codec(codec)
	if g_codec < 0:
		return _err("invalid_codec", "unsupported compression codec %d" % codec)

	var out := StreamPeerBuffer.new()
	out.put_data(MAGIC.to_ascii_buffer())
	out.put_u32(ver)
	out.put_u16(gv_bytes.size())
	if not gv_bytes.is_empty():
		out.put_data(gv_bytes)
	out.put_u32(header_bytes.size())
	if not header_bytes.is_empty():
		out.put_data(header_bytes)
	out.put_u32(names.size())
	out.put_data(_sha256_chunks([out.data_array]))

	for sec_name in names:
		if _is_cancelled(cancel_check):
			return _err("cancelled", "save cancelled during encode")
		var val_buf := StreamPeerBuffer.new()
		var enc_err := _encode_variant(val_buf, sections[sec_name], 0)
		if enc_err != "":
			return _err("encode_error", "section '%s': %s" % [sec_name, enc_err], sec_name)
		var raw_bytes := val_buf.data_array
		if raw_bytes.size() > sec_cap:
			return _err("limit_exceeded", "section '%s' exceeds %d bytes" % [sec_name, sec_cap], sec_name)
		if _is_cancelled(cancel_check):
			return _err("cancelled", "save cancelled before compress")
		var comp_bytes := PackedByteArray() if raw_bytes.is_empty() else raw_bytes.compress(g_codec)
		if comp_bytes.size() > sec_cap:
			return _err("limit_exceeded", "compressed section '%s' exceeds cap" % sec_name, sec_name)
		var meta := StreamPeerBuffer.new()
		var nb := sec_name.to_utf8_buffer()
		meta.put_u16(nb.size())
		meta.put_data(nb)
		meta.put_u32(codec)
		meta.put_u32(raw_bytes.size())
		meta.put_u32(comp_bytes.size())
		var meta_bytes := meta.data_array
		out.put_data(meta_bytes)
		out.put_data(_sha256_chunks([meta_bytes, comp_bytes]))
		if not comp_bytes.is_empty():
			out.put_data(comp_bytes)

	if _is_cancelled(cancel_check):
		return _err("cancelled", "save cancelled before hash")
	var final_bytes := out.data_array
	return {"ok": true, "bytes": final_bytes, "header": hdr_res["header"],
			"sha256": _sha256_chunks([final_bytes]).hex_encode()}


static func _commit_container_cfg(
	path: String, container: PackedByteArray, bak_count: int, hdr_cap: int, sec_cap: int, cancel_check: Callable
) -> Dictionary:
	# Prepare phase: write temporary files only; cancelling or failing here leaves `path` and all backups untouched.
	if _is_cancelled(cancel_check):
		return _err("cancelled", "save cancelled before write")
	var dir := path.get_base_dir()
	if dir != "" and DirAccess.make_dir_recursive_absolute(dir) != OK:
		return _err("io_error", "cannot create directory %s" % dir)
	var tmp := temp_path(path)
	var write_res := _write_and_flush_chunked(tmp, container, cancel_check)
	if not write_res["ok"]:
		return write_res
	if _is_cancelled(cancel_check):
		_remove_if_exists(tmp)
		return _err("cancelled", "save cancelled before backup preparation")

	var need_backup: bool = (
		bak_count > 0
		and FileAccess.file_exists(path)
		and bool(_read_container_cfg(path, true, false, hdr_cap, sec_cap)["ok"])
	)
	var bak1 := backup_path(path, 1)
	var bak1_tmp := bak1 + ".tmp"
	if need_backup:
		var copy_res := _copy_file_chunked(path, bak1_tmp, cancel_check)
		if not copy_res["ok"]:
			_remove_if_exists(bak1_tmp)
			_remove_if_exists(tmp)
			return copy_res
	if _is_cancelled(cancel_check):
		if need_backup:
			_remove_if_exists(bak1_tmp)
		_remove_if_exists(tmp)
		return _err("cancelled", "save cancelled before commit")

	# Commit point: all payloads are flushed on disk; perform metadata renames without mid-commit cancellation.
	if need_backup:
		for idx in range(bak_count, 1, -1):
			var older := backup_path(path, idx - 1)
			if FileAccess.file_exists(older) and DirAccess.rename_absolute(older, backup_path(path, idx)) != OK:
				_remove_if_exists(bak1_tmp)
				_remove_if_exists(tmp)
				return _err("io_error", "cannot rotate backup %s" % older)
		if DirAccess.rename_absolute(bak1_tmp, bak1) != OK:
			_remove_if_exists(bak1_tmp)
			_remove_if_exists(tmp)
			return _err("io_error", "cannot install backup %s" % bak1)
	if DirAccess.rename_absolute(tmp, path) != OK:
		_remove_if_exists(tmp)
		return _err("io_error", "cannot rename %s to %s" % [tmp, path])
	return {"ok": true}


static func _read_container_cfg(
	path: String, read_sections: bool, decode_body: bool, hdr_cap: int, sec_cap: int
) -> Dictionary:
	if not FileAccess.file_exists(path):
		return _err("not_found", "save file does not exist: %s" % path)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _err("io_error", "cannot open save file: %s" % path)
	var file_ctx: HashingContext = null
	if decode_body:
		file_ctx = HashingContext.new()
		file_ctx.start(HashingContext.HASH_SHA256)
	var hdr := _parse_header_from_file_cfg(file, file_ctx, hdr_cap)
	if not hdr["ok"] or not read_sections:
		file.close()
		return hdr
	var file_len := file.get_length()
	var sections := {}
	for idx in int(hdr["section_count"]):
		var sec := _read_section_cfg(file, file_len, idx, file_ctx, decode_body, sec_cap)
		if not sec["ok"]:
			file.close()
			return sec
		if decode_body:
			var name: String = sec["name"]
			if sections.has(name):
				file.close()
				return _err("duplicate_section", "duplicate section '%s'" % name, name)
			sections[name] = sec["value"]
	var trailing := file_len - file.get_position()
	file.close()
	if trailing != 0:
		return _err("trailing_data", "unexpected %d trailing bytes" % trailing)
	if not decode_body:
		return {"ok": true}
	return {"ok": true, "format_version": hdr["format_version"], "game_version": hdr["game_version"],
			"header": hdr["header"], "sections": sections, "sha256": file_ctx.finish().hex_encode()}


static func _read_thumbnail_from_file(path: String, hdr_cap: int, sec_cap: int) -> Dictionary:
	if not FileAccess.file_exists(path):
		return _err("not_found", "save file does not exist: %s" % path)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _err("io_error", "cannot open save file: %s" % path)
	var hdr := _parse_header_from_file_cfg(file, null, hdr_cap)
	if not hdr["ok"]:
		file.close()
		return hdr
	var file_len := file.get_length()
	var target_bytes := THUMBNAIL_SECTION.to_utf8_buffer()
	for idx in int(hdr["section_count"]):
		var sec_start := file.get_position()
		if file_len - sec_start < 2:
			file.close()
			return _err("truncated", "truncated before section #%d" % idx, "#%d" % idx)
		var name_len := file.get_16()
		if name_len < 1 or name_len > MAX_SECTION_NAME_BYTES:
			file.close()
			return _err("invalid_section", "invalid section name length %d" % name_len, "#%d" % idx)
		if file_len - file.get_position() < name_len + 44:
			file.close()
			return _err("truncated", "truncated in section #%d metadata" % idx, "#%d" % idx)
		var name_bytes := file.get_buffer(name_len)
		var label := _safe_label(name_bytes, idx)
		var _codec := file.get_32()
		var raw_len := file.get_32()
		var comp_len := file.get_32()
		file.seek(file.get_position() + 32)  # skip sha256 when skipping unrelated sections
		if raw_len > sec_cap or comp_len > sec_cap:
			file.close()
			return _err("limit_exceeded", "section '%s' length exceeds cap %d" % [label, sec_cap], label)
		if comp_len > file_len - file.get_position():
			file.close()
			return _err("truncated", "section '%s' truncated" % label, label)
		if name_bytes != target_bytes:
			file.seek(file.get_position() + comp_len)
			continue
		file.seek(sec_start)
		var sec := _read_section_cfg(file, file_len, idx, null, true, sec_cap)
		file.close()
		if not sec["ok"]:
			return sec
		var decoded := SaveJob.decode_thumbnail_section(sec["value"])
		if not decoded["ok"]:
			return decoded
		var sz: Vector2i = decoded["size"]
		var hdr_sz: Array = hdr["header"]["thumbnail_size"]
		if (int(hdr_sz[0]) > 0 or int(hdr_sz[1]) > 0) and (int(hdr_sz[0]) != sz.x or int(hdr_sz[1]) != sz.y):
			return _err("invalid_thumbnail", "header thumbnail_size does not match decoded image", THUMBNAIL_SECTION)
		return {"ok": true, "image": decoded["image"], "size": sz, "header": hdr["header"],
				"format_version": hdr["format_version"], "game_version": hdr["game_version"]}
	file.close()
	return _err("no_thumbnail", "save contains no thumbnail")


static func _parse_header_from_file_cfg(file: FileAccess, file_ctx: HashingContext, hdr_cap: int) -> Dictionary:
	var file_len := file.get_length()
	if file_len < 50:  # 4 magic + 4 ver + 2 gv_len + 4 hdr_len + 4 sec_cnt + 32 sha256
		return _err("truncated", "file too short (%d bytes) for header" % file_len)
	if file.get_buffer(4) != MAGIC.to_ascii_buffer():
		return _err("bad_magic", "not a save container (bad magic)")
	var ver := file.get_32()
	var gv_len := file.get_16()
	if gv_len > MAX_GAME_VERSION_BYTES:
		return _err("limit_exceeded", "game_version length %d exceeds cap" % gv_len)
	if file_len - file.get_position() < gv_len + 40:
		return _err("truncated", "truncated inside game_version")
	var gv_bytes := file.get_buffer(gv_len) if gv_len > 0 else PackedByteArray()
	var hdr_len := file.get_32()
	if hdr_len > hdr_cap:
		return _err("limit_exceeded", "header length %d exceeds cap %d" % [hdr_len, hdr_cap])
	if file_len - file.get_position() < hdr_len + 36:
		return _err("truncated", "truncated inside JSON header")
	var hdr_bytes := file.get_buffer(hdr_len) if hdr_len > 0 else PackedByteArray()
	var sec_count := file.get_32()
	if sec_count > MAX_SECTIONS:
		return _err("limit_exceeded", "section count %d exceeds cap %d" % [sec_count, MAX_SECTIONS])
	var hdr_end := file.get_position()
	var expected_sha := file.get_buffer(32)
	file.seek(0)
	var prefix := file.get_buffer(hdr_end)
	file.seek(hdr_end + 32)
	if _sha256_chunks([prefix]) != expected_sha:
		return _err("header_checksum_mismatch", "header checksum verification failed")
	if file_ctx != null:
		file_ctx.update(prefix)
		file_ctx.update(expected_sha)
	if ver < 1:
		return _err("invalid_version", "format_version must be >= 1")
	if not _is_valid_utf8(gv_bytes) or not _is_valid_utf8(hdr_bytes):
		return _err("invalid_utf8", "invalid UTF-8 in header")
	var json := JSON.new()
	if json.parse(hdr_bytes.get_string_from_utf8()) != OK or json.data is not Dictionary:
		return _err("invalid_header", "header is not a valid JSON object")
	var validated := _validate_header(json.data as Dictionary, false)
	if not validated["ok"]:
		return validated
	return {"ok": true, "format_version": ver, "game_version": gv_bytes.get_string_from_utf8(),
			"header": validated["header"], "section_count": sec_count}


static func _read_section_cfg(
	file: FileAccess, file_len: int, index: int, file_ctx: HashingContext, decode_body: bool, sec_cap: int
) -> Dictionary:
	var sec_start := file.get_position()
	if file_len - sec_start < 2:
		return _err("truncated", "truncated before section #%d" % index, "#%d" % index)
	var name_len := file.get_16()
	if name_len < 1 or name_len > MAX_SECTION_NAME_BYTES:
		return _err("invalid_section", "invalid section name length %d" % name_len, "#%d" % index)
	if file_len - file.get_position() < name_len + 44:
		return _err("truncated", "truncated in section #%d metadata" % index, "#%d" % index)
	var name_bytes := file.get_buffer(name_len)
	var label := _safe_label(name_bytes, index)
	var codec := file.get_32()
	var raw_len := file.get_32()
	var comp_len := file.get_32()
	var meta_end := file.get_position()
	var expected_sha := file.get_buffer(32)
	if raw_len > sec_cap or comp_len > sec_cap:
		return _err("limit_exceeded", "section '%s' length exceeds cap %d" % [label, sec_cap], label)
	if comp_len > file_len - file.get_position():
		return _err("truncated", "section '%s' truncated" % label, label)
	var comp_bytes := file.get_buffer(comp_len) if comp_len > 0 else PackedByteArray()
	var after_pos := file.get_position()
	file.seek(sec_start)
	var meta_bytes := file.get_buffer(meta_end - sec_start)
	file.seek(after_pos)
	if _sha256_chunks([meta_bytes, comp_bytes]) != expected_sha:
		return _err("section_checksum_mismatch", "section '%s' checksum failed" % label, label)
	if file_ctx != null:
		file_ctx.update(meta_bytes)
		file_ctx.update(expected_sha)
		if not comp_bytes.is_empty():
			file_ctx.update(comp_bytes)
	if not decode_body:
		return {"ok": true}
	if not _is_valid_utf8(name_bytes):
		return _err("invalid_utf8", "section name is not valid UTF-8", label)
	var sec_name := name_bytes.get_string_from_utf8()
	var g_codec := _godot_codec(codec)
	if g_codec < 0:
		return _err("invalid_codec", "unknown codec %d" % codec, sec_name)
	var raw_bytes := PackedByteArray()
	if raw_len == 0:
		if comp_len != 0:
			return _err("corrupt_section", "empty section carries compressed bytes", sec_name)
	else:
		if comp_bytes.is_empty():
			return _err("corrupt_section", "non-empty section has no compressed bytes", sec_name)
		raw_bytes = comp_bytes.decompress(raw_len, g_codec)
		if raw_bytes.size() != raw_len:
			return _err("decompress_failed", "decompression length mismatch", sec_name)
	var buf := StreamPeerBuffer.new()
	buf.data_array = raw_bytes
	var decoded := _decode_variant(buf, 0, sec_cap)
	if not decoded["ok"]:
		return _err(decoded["code"], "section '%s': %s" % [sec_name, decoded["error"]], sec_name)
	if buf.get_position() != buf.get_size():
		return _err("trailing_data", "trailing bytes in section '%s'" % sec_name, sec_name)
	return {"ok": true, "name": sec_name, "value": decoded["value"]}


static func _copy_file_chunked(src_path: String, dst_path: String, cancel_check: Callable) -> Dictionary:
	var src := FileAccess.open(src_path, FileAccess.READ)
	if src == null:
		return _err("io_error", "cannot open %s for backup copy" % src_path)
	var dst := FileAccess.open(dst_path, FileAccess.WRITE)
	if dst == null:
		src.close()
		return _err("io_error", "cannot open %s for writing" % dst_path)
	var total := src.get_length()
	var copied := 0
	while copied < total:
		if _is_cancelled(cancel_check):
			src.close()
			dst.close()
			_remove_if_exists(dst_path)
			return _err("cancelled", "save cancelled during backup copy")
		var chunk := src.get_buffer(mini(_WRITE_CHUNK_BYTES, total - copied))
		if chunk.is_empty():
			break
		dst.store_buffer(chunk)
		copied += chunk.size()
	dst.flush()
	var src_err := src.get_error()
	var dst_err := dst.get_error()
	src.close()
	dst.close()
	if copied != total or (src_err != OK and src_err != ERR_FILE_EOF) or dst_err != OK:
		_remove_if_exists(dst_path)
		return _err("io_error", "backup copy failed for %s (%d/%d bytes)" % [src_path, copied, total])
	return {"ok": true}


static func _write_and_flush_chunked(path: String, bytes: PackedByteArray, cancel_check: Callable) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return _err("io_error", "cannot open %s for writing" % path)
	if not cancel_check.is_valid():
		file.store_buffer(bytes)
	else:
		var total := bytes.size()
		var pos := 0
		while pos < total:
			if _is_cancelled(cancel_check):
				file.close()
				_remove_if_exists(path)
				return _err("cancelled", "save cancelled during write")
			var end := mini(pos + _WRITE_CHUNK_BYTES, total)
			file.store_buffer(bytes if pos == 0 and end == total else bytes.slice(pos, end))
			pos = end
	file.flush()
	var err := file.get_error()
	file.close()
	if err != OK:
		_remove_if_exists(path)
		return _err("io_error", "write error %d on %s" % [err, path])
	return {"ok": true}


static func _is_cancelled(cancel_check: Callable) -> bool:
	return cancel_check.is_valid() and bool(cancel_check.call())


static func _remove_if_exists(path: String) -> void:
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


static func _validate_header(raw: Dictionary, use_defaults: bool) -> Dictionary:
	if not use_defaults:
		for req: String in ["time", "play_time", "label", "thumbnail_size"]:
			if not raw.has(req):
				return _err("invalid_header", "missing header field '%s'" % req)
	var t_v: Variant = raw.get("time", int(Time.get_unix_time_from_system()))
	if (typeof(t_v) != TYPE_INT and (use_defaults or typeof(t_v) != TYPE_FLOAT)) or not is_finite(float(t_v)) or float(t_v) != floor(float(t_v)):
		return _err("invalid_header", "header.time must be an int (Unix seconds)")
	var p_v: Variant = raw.get("play_time", 0.0)
	if (typeof(p_v) != TYPE_FLOAT and typeof(p_v) != TYPE_INT) or not is_finite(float(p_v)) or float(p_v) < 0.0:
		return _err("invalid_header", "header.play_time must be finite and >= 0 (seconds)")
	var label_v: Variant = raw.get("label", "")
	if typeof(label_v) != TYPE_STRING:
		return _err("invalid_header", "header.label must be a String")
	var tv: Variant = raw.get("thumbnail_size", [0, 0])
	var thumb: Array = []
	if tv is Vector2i and (tv as Vector2i).x >= 0 and (tv as Vector2i).y >= 0:
		thumb = [(tv as Vector2i).x, (tv as Vector2i).y]
	elif tv is Array and (tv as Array).size() == 2:
		var w: Variant = tv[0]
		var h: Variant = tv[1]
		if typeof(w) in [TYPE_INT, TYPE_FLOAT] and typeof(h) in [TYPE_INT, TYPE_FLOAT]:
			if is_finite(float(w)) and is_finite(float(h)) and float(w) >= 0.0 and float(h) >= 0.0 and float(w) == floor(float(w)) and float(h) == floor(float(h)):
				thumb = [int(w), int(h)]
	if thumb.is_empty():
		return _err("invalid_header", "header.thumbnail_size must be [width, height] non-negative ints (px)")
	var pt := float(p_v)
	return {"ok": true, "header": {
		"label": String(label_v), "play_time": 0.0 if pt == 0.0 else pt, "thumbnail_size": thumb, "time": int(t_v),
	}}


# --- Plain Variant canonical binary codec (no str_to_var, no bytes_to_var, no objects) ---------------------

static func _encode_variant(buf: StreamPeerBuffer, v: Variant, depth: int) -> String:
	if depth > MAX_DEPTH:
		return "nesting depth exceeds %d" % MAX_DEPTH
	match typeof(v):
		TYPE_NIL: buf.put_u8(_Tag.NIL)
		TYPE_BOOL:
			buf.put_u8(_Tag.BOOL)
			buf.put_u8(1 if v else 0)
		TYPE_INT:
			buf.put_u8(_Tag.INT)
			buf.put_64(v)
		TYPE_FLOAT: return _put_f64s(buf, _Tag.FLOAT, [v])
		TYPE_STRING: return _put_str_tag(buf, _Tag.STRING, v)
		TYPE_STRING_NAME: return _put_str_tag(buf, _Tag.STRING_NAME, String(v))
		TYPE_NODE_PATH: return _put_str_tag(buf, _Tag.NODE_PATH, String(v))
		TYPE_VECTOR2: return _put_f64s(buf, _Tag.VECTOR2, [v.x, v.y])
		TYPE_VECTOR2I: _put_i32s(buf, _Tag.VECTOR2I, [v.x, v.y])
		TYPE_RECT2: return _put_f64s(buf, _Tag.RECT2, [v.position.x, v.position.y, v.size.x, v.size.y])
		TYPE_RECT2I: _put_i32s(buf, _Tag.RECT2I, [v.position.x, v.position.y, v.size.x, v.size.y])
		TYPE_VECTOR3: return _put_f64s(buf, _Tag.VECTOR3, [v.x, v.y, v.z])
		TYPE_VECTOR3I: _put_i32s(buf, _Tag.VECTOR3I, [v.x, v.y, v.z])
		TYPE_TRANSFORM2D: return _put_f64s(buf, _Tag.TRANSFORM2D, [v.x.x, v.x.y, v.y.x, v.y.y, v.origin.x, v.origin.y])
		TYPE_VECTOR4: return _put_f64s(buf, _Tag.VECTOR4, [v.x, v.y, v.z, v.w])
		TYPE_VECTOR4I: _put_i32s(buf, _Tag.VECTOR4I, [v.x, v.y, v.z, v.w])
		TYPE_PLANE: return _put_f64s(buf, _Tag.PLANE, [v.normal.x, v.normal.y, v.normal.z, v.d])
		TYPE_QUATERNION: return _put_f64s(buf, _Tag.QUATERNION, [v.x, v.y, v.z, v.w])
		TYPE_AABB: return _put_f64s(buf, _Tag.AABB, [v.position.x, v.position.y, v.position.z, v.size.x, v.size.y, v.size.z])
		TYPE_BASIS: return _put_f64s(buf, _Tag.BASIS, [v.x.x, v.x.y, v.x.z, v.y.x, v.y.y, v.y.z, v.z.x, v.z.y, v.z.z])
		TYPE_TRANSFORM3D:
			var b: Basis = v.basis
			return _put_f64s(buf, _Tag.TRANSFORM3D, [b.x.x, b.x.y, b.x.z, b.y.x, b.y.y, b.y.z, b.z.x, b.z.y, b.z.z,
					v.origin.x, v.origin.y, v.origin.z])
		TYPE_PROJECTION:
			return _put_f64s(buf, _Tag.PROJECTION, [v.x.x, v.x.y, v.x.z, v.x.w, v.y.x, v.y.y, v.y.z, v.y.w,
					v.z.x, v.z.y, v.z.z, v.z.w, v.w.x, v.w.y, v.w.z, v.w.w])
		TYPE_COLOR: return _put_f64s(buf, _Tag.COLOR, [v.r, v.g, v.b, v.a])
		TYPE_ARRAY:
			if v.size() > MAX_COLLECTION_LEN:
				return "Array exceeds %d items" % MAX_COLLECTION_LEN
			_put_tag_len(buf, _Tag.ARRAY, v.size())
			for item: Variant in v:
				var e := _encode_variant(buf, item, depth + 1)
				if e != "":
					return e
		TYPE_DICTIONARY: return _encode_dict(buf, v, depth)
		TYPE_PACKED_BYTE_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_BYTE, v.size())
			if not v.is_empty():
				buf.put_data(v)
		TYPE_PACKED_INT32_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_INT32, v.size())
			if not v.is_empty():
				buf.put_data((v as PackedInt32Array).to_byte_array())
		TYPE_PACKED_INT64_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_INT64, v.size())
			if not v.is_empty():
				buf.put_data((v as PackedInt64Array).to_byte_array())
		TYPE_PACKED_FLOAT32_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_FLOAT32, v.size())
			for x: float in v:
				if is_nan(x):
					return "NaN float is not allowed"
				buf.put_float(0.0 if x == 0.0 else x)
		TYPE_PACKED_FLOAT64_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_FLOAT64, v.size())
			for x: float in v:
				if is_nan(x):
					return "NaN float is not allowed"
				buf.put_double(0.0 if x == 0.0 else x)
		TYPE_PACKED_STRING_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_STRING, v.size())
			for s: String in v:
				var e := _put_str(buf, s)
				if e != "":
					return e
		TYPE_PACKED_VECTOR2_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_VECTOR2, v.size())
			for p: Vector2 in v:
				var e := _put_f64_raw(buf, [p.x, p.y])
				if e != "":
					return e
		TYPE_PACKED_VECTOR3_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_VECTOR3, v.size())
			for p: Vector3 in v:
				var e := _put_f64_raw(buf, [p.x, p.y, p.z])
				if e != "":
					return e
		TYPE_PACKED_COLOR_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_COLOR, v.size())
			for c: Color in v:
				var e := _put_f64_raw(buf, [c.r, c.g, c.b, c.a])
				if e != "":
					return e
		TYPE_PACKED_VECTOR4_ARRAY:
			_put_tag_len(buf, _Tag.PACKED_VECTOR4, v.size())
			for p: Vector4 in v:
				var e := _put_f64_raw(buf, [p.x, p.y, p.z, p.w])
				if e != "":
					return e
		_: return "unsupported Variant type %s" % type_string(typeof(v))
	return ""


static func _encode_dict(buf: StreamPeerBuffer, dict: Dictionary, depth: int) -> String:
	if dict.size() > MAX_COLLECTION_LEN:
		return "Dictionary exceeds %d entries" % MAX_COLLECTION_LEN
	_put_tag_len(buf, _Tag.DICTIONARY, dict.size())
	var keys := dict.keys()
	if keys.size() > 1:
		var t0 := typeof(keys[0])
		var uniform := (t0 == TYPE_STRING or t0 == TYPE_INT) and keys.all(func(k: Variant) -> bool: return typeof(k) == t0)
		if uniform:
			keys.sort()
		else:
			var keyed: Array[Array] = []
			for k: Variant in keys:
				var kb := StreamPeerBuffer.new()
				var ke := _encode_variant(kb, k, depth + 1)
				if ke != "":
					return ke
				keyed.append([k, kb.data_array])
			keyed.sort_custom(func(a: Array, b: Array) -> bool: return _bytes_less(a[1], b[1]))
			for pair in keyed:
				buf.put_data(pair[1])
				var ve := _encode_variant(buf, dict[pair[0]], depth + 1)
				if ve != "":
					return ve
			return ""
	for k: Variant in keys:
		var ke := _encode_variant(buf, k, depth + 1)
		if ke != "":
			return ke
		var ve := _encode_variant(buf, dict[k], depth + 1)
		if ve != "":
			return ve
	return ""


static func _decode_variant(buf: StreamPeerBuffer, depth: int, sec_cap: int = MAX_SECTION_BYTES) -> Dictionary:
	if depth > MAX_DEPTH:
		return _err("limit_exceeded", "nesting depth exceeds %d" % MAX_DEPTH)
	if buf.get_size() - buf.get_position() < 1:
		return _err("truncated", "unexpected end of payload")
	var tag := buf.get_u8()
	if _F64_COUNTS.has(tag):
		return _decode_f64_type(tag, buf)
	if _I32_COUNTS.has(tag):
		return _decode_i32_type(tag, buf)
	if tag >= _Tag.PACKED_BYTE and tag <= _Tag.PACKED_VECTOR4:
		return _decode_packed(tag, buf, sec_cap)
	match tag:
		_Tag.NIL: return {"ok": true, "value": null}
		_Tag.BOOL:
			if buf.get_size() - buf.get_position() < 1:
				return _err("truncated", "truncated bool")
			var b := buf.get_u8()
			return _err("corrupt_value", "invalid bool byte %d" % b) if b > 1 else {"ok": true, "value": b == 1}
		_Tag.INT:
			return _err("truncated", "truncated int64") if buf.get_size() - buf.get_position() < 8 else {"ok": true, "value": buf.get_64()}
		_Tag.STRING: return _get_str(buf)
		_Tag.STRING_NAME:
			var s := _get_str(buf)
			return s if not s["ok"] else {"ok": true, "value": StringName(s["value"])}
		_Tag.NODE_PATH:
			var s := _get_str(buf)
			return s if not s["ok"] else {"ok": true, "value": NodePath(s["value"])}
		_Tag.ARRAY:
			var n := _read_count(buf, 1, MAX_COLLECTION_LEN)
			if n < 0:
				return _err("limit_exceeded", "Array length out of bounds")
			var arr := []
			for i in n:
				var item := _decode_variant(buf, depth + 1, sec_cap)
				if not item["ok"]:
					return item
				arr.append(item["value"])
			return {"ok": true, "value": arr}
		_Tag.DICTIONARY:
			var n := _read_count(buf, 2, MAX_COLLECTION_LEN)
			if n < 0:
				return _err("limit_exceeded", "Dictionary length out of bounds")
			var dict := {}
			for i in n:
				var k := _decode_variant(buf, depth + 1, sec_cap)
				if not k["ok"]:
					return k
				var val := _decode_variant(buf, depth + 1, sec_cap)
				if not val["ok"]:
					return val
				dict[k["value"]] = val["value"]
			return {"ok": true, "value": dict}
		_: return _err("unknown_tag", "unsupported or unknown Variant tag %d" % tag)


static func _decode_f64_type(tag: int, buf: StreamPeerBuffer) -> Dictionary:
	var f := _get_f64s(buf, _F64_COUNTS[tag])
	if not f["ok"]:
		return f
	var a: Array[float] = f["v"]
	match tag:
		_Tag.FLOAT: return {"ok": true, "value": a[0]}
		_Tag.VECTOR2: return {"ok": true, "value": Vector2(a[0], a[1])}
		_Tag.RECT2: return {"ok": true, "value": Rect2(a[0], a[1], a[2], a[3])}
		_Tag.VECTOR3: return {"ok": true, "value": Vector3(a[0], a[1], a[2])}
		_Tag.TRANSFORM2D: return {"ok": true, "value": Transform2D(Vector2(a[0], a[1]), Vector2(a[2], a[3]), Vector2(a[4], a[5]))}
		_Tag.VECTOR4: return {"ok": true, "value": Vector4(a[0], a[1], a[2], a[3])}
		_Tag.PLANE: return {"ok": true, "value": Plane(a[0], a[1], a[2], a[3])}
		_Tag.QUATERNION: return {"ok": true, "value": Quaternion(a[0], a[1], a[2], a[3])}
		_Tag.AABB: return {"ok": true, "value": AABB(Vector3(a[0], a[1], a[2]), Vector3(a[3], a[4], a[5]))}
		_Tag.BASIS: return {"ok": true, "value": Basis(Vector3(a[0], a[1], a[2]), Vector3(a[3], a[4], a[5]), Vector3(a[6], a[7], a[8]))}
		_Tag.TRANSFORM3D:
			return {"ok": true, "value": Transform3D(
				Basis(Vector3(a[0], a[1], a[2]), Vector3(a[3], a[4], a[5]), Vector3(a[6], a[7], a[8])),
				Vector3(a[9], a[10], a[11]))}
		_Tag.PROJECTION:
			return {"ok": true, "value": Projection(
				Vector4(a[0], a[1], a[2], a[3]), Vector4(a[4], a[5], a[6], a[7]),
				Vector4(a[8], a[9], a[10], a[11]), Vector4(a[12], a[13], a[14], a[15]))}
		_Tag.COLOR: return {"ok": true, "value": Color(a[0], a[1], a[2], a[3])}
	return _err("unknown_tag", "unknown float tag %d" % tag)


static func _decode_i32_type(tag: int, buf: StreamPeerBuffer) -> Dictionary:
	var v := _get_i32s(buf, _I32_COUNTS[tag])
	if not v["ok"]:
		return v
	var a: Array[int] = v["v"]
	match tag:
		_Tag.VECTOR2I: return {"ok": true, "value": Vector2i(a[0], a[1])}
		_Tag.RECT2I: return {"ok": true, "value": Rect2i(a[0], a[1], a[2], a[3])}
		_Tag.VECTOR3I: return {"ok": true, "value": Vector3i(a[0], a[1], a[2])}
		_Tag.VECTOR4I: return {"ok": true, "value": Vector4i(a[0], a[1], a[2], a[3])}
	return _err("unknown_tag", "unknown int tag %d" % tag)


static func _decode_packed(tag: int, buf: StreamPeerBuffer, sec_cap: int) -> Dictionary:
	const ITEM_BYTES := {
		_Tag.PACKED_BYTE: 1, _Tag.PACKED_INT32: 4, _Tag.PACKED_INT64: 8, _Tag.PACKED_FLOAT32: 4, _Tag.PACKED_FLOAT64: 8,
		_Tag.PACKED_STRING: 4, _Tag.PACKED_VECTOR2: 16, _Tag.PACKED_VECTOR3: 24, _Tag.PACKED_COLOR: 32, _Tag.PACKED_VECTOR4: 32,
	}
	var cap := sec_cap if tag == _Tag.PACKED_BYTE else MAX_COLLECTION_LEN
	var n := _read_count(buf, ITEM_BYTES[tag], cap)
	if n < 0:
		return _err("limit_exceeded", "packed array length out of bounds")
	match tag:
		_Tag.PACKED_BYTE:
			return {"ok": true, "value": PackedByteArray() if n == 0 else buf.get_data(n)[1]}
		_Tag.PACKED_INT32:
			return {"ok": true, "value": PackedInt32Array() if n == 0 else (buf.get_data(n * 4)[1] as PackedByteArray).to_int32_array()}
		_Tag.PACKED_INT64:
			return {"ok": true, "value": PackedInt64Array() if n == 0 else (buf.get_data(n * 8)[1] as PackedByteArray).to_int64_array()}
		_Tag.PACKED_FLOAT32:
			var out := PackedFloat32Array()
			out.resize(n)
			for i in n:
				var x := buf.get_float()
				if is_nan(x):
					return _err("nan_float", "NaN in PackedFloat32Array")
				out[i] = x
			return {"ok": true, "value": out}
		_Tag.PACKED_FLOAT64:
			var out := PackedFloat64Array()
			out.resize(n)
			for i in n:
				var x := buf.get_double()
				if is_nan(x):
					return _err("nan_float", "NaN in PackedFloat64Array")
				out[i] = x
			return {"ok": true, "value": out}
		_Tag.PACKED_STRING:
			var out := PackedStringArray()
			out.resize(n)
			for i in n:
				var s := _get_str(buf)
				if not s["ok"]:
					return s
				out[i] = s["value"]
			return {"ok": true, "value": out}
		_Tag.PACKED_VECTOR2:
			var out := PackedVector2Array()
			out.resize(n)
			for i in n:
				var f := _get_f64s(buf, 2)
				if not f["ok"]:
					return f
				out[i] = Vector2(f["v"][0], f["v"][1])
			return {"ok": true, "value": out}
		_Tag.PACKED_VECTOR3:
			var out := PackedVector3Array()
			out.resize(n)
			for i in n:
				var f := _get_f64s(buf, 3)
				if not f["ok"]:
					return f
				out[i] = Vector3(f["v"][0], f["v"][1], f["v"][2])
			return {"ok": true, "value": out}
		_Tag.PACKED_COLOR:
			var out := PackedColorArray()
			out.resize(n)
			for i in n:
				var f := _get_f64s(buf, 4)
				if not f["ok"]:
					return f
				out[i] = Color(f["v"][0], f["v"][1], f["v"][2], f["v"][3])
			return {"ok": true, "value": out}
		_Tag.PACKED_VECTOR4:
			var out := PackedVector4Array()
			out.resize(n)
			for i in n:
				var f := _get_f64s(buf, 4)
				if not f["ok"]:
					return f
				out[i] = Vector4(f["v"][0], f["v"][1], f["v"][2], f["v"][3])
			return {"ok": true, "value": out}
	return _err("unknown_tag", "unknown packed tag %d" % tag)


static func _put_tag_len(buf: StreamPeerBuffer, tag: int, count: int) -> void:
	buf.put_u8(tag)
	buf.put_u32(count)


static func _put_str_tag(buf: StreamPeerBuffer, tag: int, text: String) -> String:
	buf.put_u8(tag)
	return _put_str(buf, text)


static func _put_f64s(buf: StreamPeerBuffer, tag: int, values: Array) -> String:
	buf.put_u8(tag)
	return _put_f64_raw(buf, values)


static func _put_f64_raw(buf: StreamPeerBuffer, values: Array) -> String:
	for x: float in values:
		if is_nan(x):
			return "NaN float is not allowed"
		buf.put_double(0.0 if x == 0.0 else x)
	return ""


static func _put_i32s(buf: StreamPeerBuffer, tag: int, values: Array) -> void:
	buf.put_u8(tag)
	for x: int in values:
		buf.put_32(x)


static func _put_str(buf: StreamPeerBuffer, text: String) -> String:
	var raw := text.to_utf8_buffer()
	if raw.size() > MAX_STRING_BYTES:
		return "String exceeds %d bytes" % MAX_STRING_BYTES
	buf.put_u32(raw.size())
	if not raw.is_empty():
		buf.put_data(raw)
	return ""


static func _read_count(buf: StreamPeerBuffer, min_elem_bytes: int, max_len: int) -> int:
	if buf.get_size() - buf.get_position() < 4:
		return -1
	var count := buf.get_u32()
	var rem := buf.get_size() - buf.get_position()
	return -1 if count > max_len or count * min_elem_bytes > rem else count


static func _get_f64s(buf: StreamPeerBuffer, count: int) -> Dictionary:
	if buf.get_size() - buf.get_position() < count * 8:
		return _err("truncated", "truncated float64")
	var out: Array[float] = []
	for i in count:
		var x := buf.get_double()
		if is_nan(x):
			return _err("nan_float", "NaN float in save payload")
		out.append(x)
	return {"ok": true, "v": out}


static func _get_i32s(buf: StreamPeerBuffer, count: int) -> Dictionary:
	if buf.get_size() - buf.get_position() < count * 4:
		return _err("truncated", "truncated int32")
	var out: Array[int] = []
	for i in count:
		out.append(buf.get_32())
	return {"ok": true, "v": out}


static func _get_str(buf: StreamPeerBuffer) -> Dictionary:
	var n := _read_count(buf, 1, MAX_STRING_BYTES)
	if n < 0:
		return _err("limit_exceeded", "String length out of bounds")
	if n == 0:
		return {"ok": true, "value": ""}
	var raw: PackedByteArray = buf.get_data(n)[1]
	return _err("invalid_utf8", "invalid UTF-8 string") if not _is_valid_utf8(raw) else {"ok": true, "value": raw.get_string_from_utf8()}


static func _is_valid_utf8(b: PackedByteArray) -> bool:
	var i := 0
	var n := b.size()
	while i < n:
		var c := b[i]
		if c < 0x80:
			i += 1
		elif c >= 0xC2 and c <= 0xDF:
			if i + 1 >= n or (b[i + 1] & 0xC0) != 0x80:
				return false
			i += 2
		elif c >= 0xE0 and c <= 0xEF:
			if i + 2 >= n or (b[i + 1] & 0xC0) != 0x80 or (b[i + 2] & 0xC0) != 0x80:
				return false
			if (c == 0xE0 and b[i + 1] < 0xA0) or (c == 0xED and b[i + 1] >= 0xA0):
				return false
			i += 3
		elif c >= 0xF0 and c <= 0xF4:
			if i + 3 >= n or (b[i + 1] & 0xC0) != 0x80 or (b[i + 2] & 0xC0) != 0x80 or (b[i + 3] & 0xC0) != 0x80:
				return false
			if (c == 0xF0 and b[i + 1] < 0x90) or (c == 0xF4 and b[i + 1] > 0x8F):
				return false
			i += 4
		else:
			return false
	return true


static func _sha256_chunks(chunks: Array[PackedByteArray]) -> PackedByteArray:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for chunk in chunks:
		if not chunk.is_empty():
			ctx.update(chunk)
	return ctx.finish()


static func _bytes_less(a: PackedByteArray, b: PackedByteArray) -> bool:
	for i in mini(a.size(), b.size()):
		if a[i] != b[i]:
			return a[i] < b[i]
	return a.size() < b.size()


static func _godot_codec(codec: int) -> int:
	return FileAccess.COMPRESSION_DEFLATE if codec == CODEC_DEFLATE else (FileAccess.COMPRESSION_ZSTD if codec == CODEC_ZSTD else -1)


static func _safe_label(name_bytes: PackedByteArray, index: int) -> String:
	for b in name_bytes:
		if b < 32 or b > 126:
			return "#%d" % index
	return name_bytes.get_string_from_ascii()


static func _err(code: String, message: String, section: String = "") -> Dictionary:
	return {"ok": false, "code": code, "error": message} if section == "" else {"ok": false, "code": code, "error": message, "section": section}
