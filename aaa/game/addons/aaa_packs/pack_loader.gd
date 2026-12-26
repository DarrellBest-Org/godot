class_name AaaPackLoader
extends RefCounted
## Signed, checksummed, folder-sandboxed add-on pack loader (T18).
##
## Verifies a pack's RSA-2048 RSASSA-PKCS1-v1_5 SHA-256 manifest signature (compatible with Python
## ``aaa_platform.patch``), streams the archive to verify its exact byte length and SHA-256 digest,
## inspects every entry path inside the ``.pck`` (V2/V3/V4) or ``.zip`` directory table to ensure no
## entry escapes ``<allowed_root>/<pack_id>/`` (nor sets removal/delta/encrypted-directory flags), and
## only then mounts it via ``ProjectSettings.load_resource_pack``.
##
## Zero idle cost: extends ``RefCounted`` with no autoload, no ``_process`` and no per-frame allocation.
## Multiple independent instances may coexist with separate public keys, game versions and registries.

const SIGN_ALGORITHM := "rsa-sha256-pkcs1v15"
const MANIFEST_FORMAT_VERSION := 1

const PCK_MAGIC := 0x43504447  # "GDPC"
const PCK_V2 := 2
const PCK_V3 := 3
const PCK_V4 := 4
const PCK_FLAG_DIR_ENCRYPTED := 1
const PCK_FLAG_SPARSE_BUNDLE := 4
const PCK_FILE_REMOVAL := 2
const PCK_FILE_DELTA := 4

const ZIP_LOCAL_MAGIC := 0x04034B50  # "PK\x03\x04"
const ZIP_EMPTY_MAGIC := 0x06054B50  # "PK\x05\x06"

const HASH_CHUNK_BYTES := 262144  # 256 KiB streaming read buffer
const DEFAULT_MAX_MANIFEST_BYTES := 262144  # 256 KiB
const DEFAULT_MAX_ENTRIES := 100000
const DEFAULT_MAX_PATH_BYTES := 1024
const ZIP_MAX_PATH_BYTES := 255  # Godot ZipArchive::try_open_pack uses char filename_inzip[256]

## Emitted after a pack has been verified, mounted and recorded in the registry.
signal pack_mounted(info: Dictionary)
## Emitted after a mount attempt is rejected (before ProjectSettings.load_resource_pack is called).
signal pack_rejected(manifest_path: String, code: String, message: String)
## Emitted after a pack record is removed from this loader's registry.
signal pack_unregistered(pack_id: String)

## Trusted RSA public key used to verify ``.aaapack.json`` manifest signatures.
var public_key: CryptoKey = null
## Required ``game_version`` in pack manifests; empty accepts any version string.
var game_version: String = ""
## Root res:// subfolder under which every pack's own folder (``<allowed_root>/<pack_id>/``) must live.
var allowed_root: String = "packs"
## Hard caps checked before any allocation on untrusted manifests or archives.
var max_manifest_bytes: int = DEFAULT_MAX_MANIFEST_BYTES
var max_entries: int = DEFAULT_MAX_ENTRIES
var max_path_bytes: int = DEFAULT_MAX_PATH_BYTES

var _crypto: Crypto = Crypto.new()
var _mounted: Dictionary = {}  # pack_id: String -> info: Dictionary
var _last_error: Dictionary = {}


## Loads an RSA public key from a PEM string (SPKI ``PUBLIC KEY`` or PKCS#1 ``RSA PUBLIC KEY``).
func set_public_key_pem(pem: String) -> Error:
	if pem.is_empty():
		public_key = null
		return ERR_INVALID_PARAMETER
	var key := CryptoKey.new()
	var err: Error = key.load_from_string(pem, true)
	if err != OK:
		return err
	public_key = key
	return OK


## Loads an RSA public key from a PEM file on disk.
func load_public_key(path: String) -> Error:
	if path.is_empty() or not FileAccess.file_exists(path):
		return ERR_FILE_NOT_FOUND
	var key := CryptoKey.new()
	var err: Error = key.load(path, true)
	if err != OK:
		return err
	public_key = key
	return OK


## Verifies signature, archive SHA-256, game version and folder sandbox without mounting the archive.
func verify_pack(manifest_path: String) -> Dictionary:
	return _verify_internal(manifest_path)


## Verifies a signed pack manifest and archive, then mounts the archive via ``ProjectSettings.load_resource_pack``.
##
## Returns ``{"ok": true, "pack_id": ..., "load_ms": ..., "verify_ms": ..., "inspect_ms": ..., "mount_ms": ...}``
## on success, or ``{"ok": false, "code": ..., "error": ...}`` on refusal without touching ``ProjectSettings``.
func mount_pack(manifest_path: String, replace_files: bool = true) -> Dictionary:
	var t_start: int = Time.get_ticks_usec()
	var verified: Dictionary = _verify_internal(manifest_path)
	if not bool(verified.get("ok", false)):
		var err_code: String = String(verified.get("code", "invalid_pack"))
		var err_msg: String = String(verified.get("error", "pack verification failed"))
		_last_error = {"manifest": manifest_path, "code": err_code, "error": err_msg}
		pack_rejected.emit(manifest_path, err_code, err_msg)
		return verified

	var archive_path: String = String(verified.get("archive_path", ""))
	var t_mount_start: int = Time.get_ticks_usec()
	var mounted_ok: bool = ProjectSettings.load_resource_pack(archive_path, replace_files, 0)
	var t_end: int = Time.get_ticks_usec()
	if not mounted_ok:
		var fail := _err("mount_failed", "ProjectSettings.load_resource_pack failed for %s" % archive_path)
		_last_error = {"manifest": manifest_path, "code": "mount_failed", "error": String(fail["error"])}
		pack_rejected.emit(manifest_path, "mount_failed", String(fail["error"]))
		return fail

	var mount_ms: float = float(t_end - t_mount_start) / 1000.0
	var load_ms: float = float(t_end - t_start) / 1000.0
	var info: Dictionary = {
		"ok": true,
		"pack_id": String(verified["pack_id"]),
		"version": String(verified["version"]),
		"game_version": String(verified["game_version"]),
		"allowed_folder": String(verified["allowed_folder"]),
		"manifest_path": manifest_path,
		"archive_path": archive_path,
		"archive_size": int(verified["archive_size"]),
		"archive_sha256": String(verified["archive_sha256"]),
		"entry_count": int(verified["entry_count"]),
		"verify_ms": float(verified["verify_ms"]),
		"inspect_ms": float(verified["inspect_ms"]),
		"mount_ms": mount_ms,
		"load_ms": load_ms,
	}
	# Complete internal state mutation before emitting so re-entrant listeners always see consistent state.
	_mounted[String(info["pack_id"])] = info.duplicate(true)
	_last_error = {}
	pack_mounted.emit(info.duplicate(true))
	return info


## Returns a sorted array of deep-copied info dictionaries for every pack currently registered.
func get_mounted_packs() -> Array[Dictionary]:
	var ids: Array[String] = []
	for key: Variant in _mounted.keys():
		ids.append(String(key))
	ids.sort()
	var out: Array[Dictionary] = []
	for pack_id: String in ids:
		var entry: Variant = _mounted.get(pack_id)
		if entry is Dictionary:
			out.append((entry as Dictionary).duplicate(true))
	return out


## Returns true if ``pack_id`` is currently recorded as mounted in this loader instance.
func is_mounted(pack_id: String) -> bool:
	return _mounted.has(pack_id)


## Returns a deep copy of the mounted pack's info dictionary, or ``{}`` if not mounted.
func get_pack_info(pack_id: String) -> Dictionary:
	if not _mounted.has(pack_id):
		return {}
	return (_mounted[pack_id] as Dictionary).duplicate(true)


## Returns the last rejection dictionary (``{manifest, code, error}``) or ``{}`` after a clean mount.
func get_last_error() -> Dictionary:
	return _last_error.duplicate(true)


## Removes ``pack_id`` from this loader's registry (note: Godot's PackedData cannot unmount loaded packs).
func unregister_pack(pack_id: String) -> bool:
	if not _mounted.has(pack_id):
		return false
	_mounted.erase(pack_id)
	pack_unregistered.emit(pack_id)
	return true


## Clears all entries from this loader's registry safely (snapshot keys before emitting).
func clear_registry() -> void:
	var ids: Array[String] = []
	for key: Variant in _mounted.keys():
		ids.append(String(key))
	ids.sort()
	_mounted.clear()
	for pack_id: String in ids:
		pack_unregistered.emit(pack_id)


## Signs a raw manifest JSON string with an RSA private ``CryptoKey`` and returns a ``.aaapack.json`` envelope.
static func sign_raw_manifest_json(canonical_json: String, private_key: CryptoKey) -> Dictionary:
	if private_key == null or private_key.is_public_only():
		return _err("bad_key", "signing requires a private RSA CryptoKey")
	var digest: PackedByteArray = _sha256_bytes(canonical_json.to_utf8_buffer())
	var crypto := Crypto.new()
	var sig: PackedByteArray = crypto.sign(HashingContext.HASH_SHA256, digest, private_key)
	if sig.is_empty():
		return _err("sign_failed", "Crypto.sign returned an empty signature")
	return {
		"ok": true,
		"envelope": {
			"algorithm": SIGN_ALGORITHM,
			"manifest_json": canonical_json,
			"signature_b64": Marshalls.raw_to_base64(sig),
		},
	}


## Signs a manifest dictionary with an RSA private ``CryptoKey`` and returns a ``.aaapack.json`` envelope.
static func sign_manifest(manifest: Dictionary, private_key: CryptoKey) -> Dictionary:
	return sign_raw_manifest_json(JSON.stringify(manifest, "", true), private_key)


## Computes the SHA-256 hex digest and exact byte size of a file by streaming in 256 KiB chunks.
static func hash_file(path: String) -> Dictionary:
	if path.is_empty() or not FileAccess.file_exists(path):
		return _err("missing_file", "file not found: %s" % path)
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return _err("io_error", "cannot open file: %s" % path)
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	var total: int = file.get_length()
	var rem: int = total
	while rem > 0:
		var step: int = mini(rem, HASH_CHUNK_BYTES)
		var chunk: PackedByteArray = file.get_buffer(step)
		if chunk.is_empty():
			file.close()
			return _err("io_error", "unexpected short read on %s" % path)
		ctx.update(chunk)
		rem -= chunk.size()
	file.close()
	var digest: PackedByteArray = ctx.finish()
	return {"ok": true, "size": total, "digest": digest, "sha256": digest.hex_encode()}


## Validates that ``raw_path`` stays strictly inside ``allowed_folder + "/"`` both before and after simplification.
static func normalize_and_check_scope(raw_path: String, allowed_folder: String, path_cap: int = DEFAULT_MAX_PATH_BYTES) -> Dictionary:
	var folder: String = allowed_folder.trim_prefix("/").trim_suffix("/")
	if folder.is_empty() or folder.find("..") >= 0 or folder.find("\\") >= 0 or folder.find(":") >= 0:
		return _err("scope_violation", "invalid allowed_folder: %s" % allowed_folder)
	if raw_path.is_empty():
		return _err("scope_violation", "empty pack entry path")
	var utf8: PackedByteArray = raw_path.to_utf8_buffer()
	if utf8.size() > path_cap:
		return _err("scope_violation", "pack entry path exceeds %d bytes" % path_cap)
	for i: int in range(utf8.size()):
		var b: int = utf8[i]
		if b < 32:
			return _err("scope_violation", "control byte in pack entry path")
	if raw_path.find("\\") >= 0:
		return _err("scope_violation", "backslash not permitted in pack entry path")

	var stripped: String = raw_path.trim_prefix("res://")
	if stripped.find("://") >= 0 or stripped.find(":") >= 0 or stripped.begins_with("/"):
		return _err("scope_violation", "forbidden scheme or absolute path: %s" % raw_path)
	var segments: PackedStringArray = stripped.split("/")
	for seg_i: int in range(segments.size()):
		var seg: String = segments[seg_i]
		if seg.is_empty() or seg == "." or seg == "..":
			return _err("scope_violation", "path traversal or empty segment in: %s" % raw_path)

	var simplified: String = raw_path.simplify_path().trim_prefix("res://").trim_prefix("/")
	var prefix: String = folder + "/"
	if not stripped.begins_with(prefix) or stripped.length() <= prefix.length():
		return _err("scope_violation", "pack entry %s escapes folder %s" % [raw_path, prefix])
	if not simplified.begins_with(prefix) or simplified.length() <= prefix.length():
		return _err("scope_violation", "simplified pack entry %s escapes folder %s" % [simplified, prefix])
	return {"ok": true, "path": stripped}


## Validates a trailing-slash ZIP directory entry against ``allowed_folder`` so ZipArchive cannot clobber outside paths.
static func validate_zip_dir_scope(raw_dir: String, allowed_folder: String) -> Dictionary:
	var folder: String = allowed_folder.trim_prefix("/").trim_suffix("/")
	if folder.is_empty() or folder.find("..") >= 0 or folder.find("\\") >= 0 or folder.find(":") >= 0:
		return _err("scope_violation", "invalid allowed_folder: %s" % allowed_folder)
	if not raw_dir.ends_with("/"):
		return _err("scope_violation", "expected trailing slash on directory entry: %s" % raw_dir)
	var utf8: PackedByteArray = raw_dir.to_utf8_buffer()
	if utf8.size() > ZIP_MAX_PATH_BYTES:
		return _err("limit_exceeded", "ZIP directory entry exceeds %d UTF-8 bytes" % ZIP_MAX_PATH_BYTES)
	for i: int in range(utf8.size()):
		if utf8[i] < 32:
			return _err("scope_violation", "control byte in ZIP directory entry")
	if raw_dir.find("\\") >= 0:
		return _err("scope_violation", "backslash not permitted in ZIP directory entry")
	var trimmed: String = raw_dir.substr(0, raw_dir.length() - 1)
	if trimmed.is_empty() or trimmed.find("://") >= 0 or trimmed.find(":") >= 0 or trimmed.begins_with("/"):
		return _err("scope_violation", "forbidden scheme or absolute path in ZIP directory entry: %s" % raw_dir)
	var segments: PackedStringArray = trimmed.split("/")
	for seg_i: int in range(segments.size()):
		var seg: String = segments[seg_i]
		if seg.is_empty() or seg == "." or seg == "..":
			return _err("scope_violation", "path traversal or empty segment in ZIP directory entry: %s" % raw_dir)
	var simplified: String = raw_dir.simplify_path().trim_prefix("res://").trim_prefix("/").trim_suffix("/")
	var prefix: String = folder + "/"
	var raw_ok: bool = trimmed == folder or trimmed.begins_with(prefix)
	var simp_ok: bool = simplified == folder or simplified.begins_with(prefix)
	if not raw_ok or not simp_ok:
		return _err("scope_violation", "ZIP directory entry %s escapes folder %s" % [raw_dir, prefix])
	return {"ok": true, "path": trimmed}


## Inspects every entry path in a Godot ``.pck`` (V2/V3/V4) or ``.zip`` archive without mounting it.
static func inspect_archive_entries(
	archive_path: String,
	entry_cap: int = DEFAULT_MAX_ENTRIES,
	path_cap: int = DEFAULT_MAX_PATH_BYTES
) -> Dictionary:
	if archive_path.is_empty() or not FileAccess.file_exists(archive_path):
		return _err("missing_archive", "pack archive not found: %s" % archive_path)
	var file := FileAccess.open(archive_path, FileAccess.READ)
	if file == null:
		return _err("io_error", "cannot open archive: %s" % archive_path)
	var file_len: int = file.get_length()
	if file_len < 4:
		file.close()
		return _err("truncated", "pack archive smaller than 4 bytes")
	var magic: int = file.get_32()
	if magic == ZIP_LOCAL_MAGIC or magic == ZIP_EMPTY_MAGIC:
		var ext: String = archive_path.get_extension().to_lower()
		if ext != "zip" and ext != "pcz":
			file.close()
			return _err("bad_pack", "ZIP pack must use .zip or .pcz extension: %s" % archive_path.get_file())
		# Refuse ZIP/PCK polyglots: PackedSourcePCK checks EOF - 4 for GDPC before ZipArchive runs.
		file.seek(file_len - 4)
		var tail_magic: int = file.get_32()
		file.close()
		if tail_magic == PCK_MAGIC:
			return _err("scope_violation", "ZIP/PCK polyglot with trailing GDPC footer refused")
		return _inspect_zip(archive_path, entry_cap)
	if magic != PCK_MAGIC:
		file.close()
		return _err("bad_pack", "unsupported archive format (expected GDPC .pck or .zip)")
	var res := _inspect_pck(file, file_len, entry_cap, path_cap)
	file.close()
	return res


func _verify_internal(manifest_path: String) -> Dictionary:
	var t0: int = Time.get_ticks_usec()
	if public_key == null:
		return _err("no_key", "public_key must be configured before mounting packs")
	if manifest_path.is_empty() or not FileAccess.file_exists(manifest_path):
		return _err("missing_manifest", "pack manifest not found: %s" % manifest_path)

	var mf := FileAccess.open(manifest_path, FileAccess.READ)
	if mf == null:
		return _err("io_error", "cannot open manifest: %s" % manifest_path)
	var mf_len: int = mf.get_length()
	if mf_len <= 0 or mf_len > max_manifest_bytes:
		mf.close()
		return _err("limit_exceeded", "manifest size %d out of bounds (1..%d)" % [mf_len, max_manifest_bytes])
	var mf_bytes: PackedByteArray = mf.get_buffer(mf_len)
	mf.close()
	if mf_bytes.size() != mf_len or not _is_valid_utf8(mf_bytes):
		return _err("bad_manifest", "manifest is truncated or invalid UTF-8")

	var parsed_env: Dictionary = _parse_json_dict_quiet(mf_bytes.get_string_from_utf8())
	if not bool(parsed_env.get("ok", false)):
		return _err("bad_manifest", "manifest envelope must be a valid JSON object")
	var env: Dictionary = parsed_env["data"] as Dictionary
	if String(env.get("algorithm", "")) != SIGN_ALGORITHM:
		return _err("bad_manifest", "unsupported signing algorithm")
	var raw_manifest_v: Variant = env.get("manifest_json")
	var sig_b64_v: Variant = env.get("signature_b64")
	if typeof(raw_manifest_v) != TYPE_STRING or typeof(sig_b64_v) != TYPE_STRING:
		return _err("bad_manifest", "manifest_json and signature_b64 must be strings")
	var raw_manifest: String = String(raw_manifest_v)
	var sig_b64: String = String(sig_b64_v)
	if raw_manifest.is_empty() or sig_b64.is_empty() or not _is_valid_base64(sig_b64):
		return _err("bad_signature", "empty or malformed base64 signature")

	var sig_bytes: PackedByteArray = Marshalls.base64_to_raw(sig_b64)
	if sig_bytes.is_empty():
		return _err("bad_signature", "signature_b64 decoded to empty bytes")
	var manifest_digest: PackedByteArray = _sha256_bytes(raw_manifest.to_utf8_buffer())
	if not _crypto.verify(HashingContext.HASH_SHA256, manifest_digest, sig_bytes, public_key):
		return _err("bad_signature", "RSA signature verification failed")

	var parsed_m: Dictionary = _parse_json_dict_quiet(raw_manifest)
	if not bool(parsed_m.get("ok", false)):
		return _err("bad_manifest", "signed manifest_json must decode to a valid JSON object")
	var m: Dictionary = parsed_m["data"] as Dictionary

	var fmt_ver: int = _json_nonneg_int(m.get("format_version"))
	if fmt_ver != MANIFEST_FORMAT_VERSION:
		return _err("bad_manifest", "unsupported manifest format_version")
	var pack_id: String = String(m.get("pack_id", ""))
	if not _is_safe_pack_id(pack_id):
		return _err("bad_manifest", "invalid pack_id: %s" % pack_id)
	var pack_ver: String = String(m.get("version", ""))
	if pack_ver.is_empty():
		return _err("bad_manifest", "pack version must be non-empty")
	var m_game_ver: String = String(m.get("game_version", ""))
	if not game_version.is_empty() and m_game_ver != game_version:
		return _err("version_mismatch", "pack targets game %s, running %s" % [m_game_ver, game_version])

	var root_clean: String = allowed_root.trim_prefix("/").trim_suffix("/")
	var expected_folder: String = pack_id if root_clean.is_empty() else "%s/%s" % [root_clean, pack_id]
	var allowed_folder: String = String(m.get("allowed_folder", "")).trim_prefix("/").trim_suffix("/")
	if allowed_folder != expected_folder:
		return _err("scope_violation", "pack folder %s does not match required %s" % [allowed_folder, expected_folder])

	var archive_name: String = String(m.get("archive", ""))
	if archive_name.is_empty() or archive_name.find("/") >= 0 or archive_name.find("\\") >= 0 or archive_name.find("..") >= 0:
		return _err("scope_violation", "unsafe archive filename: %s" % archive_name)
	var expected_size: int = _json_nonneg_int(m.get("archive_size"))
	var expected_entries: int = _json_nonneg_int(m.get("entry_count"))
	if expected_size < 0 or expected_entries < 0 or expected_entries > max_entries:
		return _err("bad_manifest", "invalid archive_size or entry_count")
	var expected_sha_hex: String = String(m.get("archive_sha256", "")).to_lower()
	var expected_sha: PackedByteArray = _hex_to_bytes(expected_sha_hex)
	if expected_sha.size() != 32:
		return _err("bad_manifest", "archive_sha256 must be 64 hex characters")

	var archive_path: String = manifest_path.get_base_dir().path_join(archive_name)
	var hashed: Dictionary = hash_file(archive_path)
	if not bool(hashed.get("ok", false)):
		return hashed
	if int(hashed["size"]) != expected_size:
		return _err("truncated", "archive size mismatch: expected %d, got %d" % [expected_size, int(hashed["size"])])
	var actual_digest: PackedByteArray = hashed["digest"] as PackedByteArray
	if not _crypto.constant_time_compare(expected_sha, actual_digest):
		return _err("bad_checksum", "archive SHA-256 mismatch")
	var t_verify_done: int = Time.get_ticks_usec()

	var inspected: Dictionary = inspect_archive_entries(archive_path, max_entries, max_path_bytes)
	if not bool(inspected.get("ok", false)):
		return inspected
	var raw_entries: Array = inspected["entries"]
	if raw_entries.size() != expected_entries:
		return _err("bad_pack", "archive entry count %d does not match manifest %d" % [raw_entries.size(), expected_entries])
	for i: int in range(raw_entries.size()):
		var scope_res: Dictionary = normalize_and_check_scope(String(raw_entries[i]), allowed_folder, max_path_bytes)
		if not bool(scope_res.get("ok", false)):
			return scope_res
	var raw_dirs: Array = inspected.get("dir_entries", [])
	for d_i: int in range(raw_dirs.size()):
		var dir_res: Dictionary = validate_zip_dir_scope(String(raw_dirs[d_i]), allowed_folder)
		if not bool(dir_res.get("ok", false)):
			return dir_res
	var t_inspect_done: int = Time.get_ticks_usec()

	return {
		"ok": true,
		"pack_id": pack_id,
		"version": pack_ver,
		"game_version": m_game_ver,
		"allowed_folder": allowed_folder,
		"archive_path": archive_path,
		"archive_size": expected_size,
		"archive_sha256": expected_sha_hex,
		"entry_count": raw_entries.size(),
		"verify_ms": float(t_verify_done - t0) / 1000.0,
		"inspect_ms": float(t_inspect_done - t_verify_done) / 1000.0,
	}


static func _inspect_zip(archive_path: String, entry_cap: int) -> Dictionary:
	var zr := ZIPReader.new()
	if zr.open(archive_path) != OK:
		return _err("bad_pack", "cannot open ZIP pack: %s" % archive_path)
	var raw_files: PackedStringArray = zr.get_files()
	zr.close()
	var entries: Array[String] = []
	var dir_entries: Array[String] = []
	for i: int in range(raw_files.size()):
		var p: String = raw_files[i]
		if p.to_utf8_buffer().size() > ZIP_MAX_PATH_BYTES:
			return _err("limit_exceeded", "ZIP entry path exceeds %d UTF-8 bytes" % ZIP_MAX_PATH_BYTES)
		if p.ends_with("/"):
			dir_entries.append(p)
			continue
		entries.append(p)
		if entries.size() > entry_cap:
			return _err("limit_exceeded", "ZIP pack exceeds entry cap %d" % entry_cap)
	return {"ok": true, "entries": entries, "dir_entries": dir_entries}


static func _inspect_pck(file: FileAccess, file_len: int, entry_cap: int, path_cap: int) -> Dictionary:
	if file_len < 100:
		return _err("truncated", "PCK header truncated")
	var fmt_ver: int = file.get_32()
	if fmt_ver != PCK_V2 and fmt_ver != PCK_V3 and fmt_ver != PCK_V4:
		return _err("bad_pack", "unsupported PCK format version %d" % fmt_ver)
	var _ver_major: int = file.get_32()
	var _ver_minor: int = file.get_32()
	var _ver_patch: int = file.get_32()
	var pack_flags: int = file.get_32()
	if (pack_flags & PCK_FLAG_DIR_ENCRYPTED) != 0:
		return _err("scope_violation", "encrypted PCK directories cannot be scope-verified and are refused")
	if (pack_flags & PCK_FLAG_SPARSE_BUNDLE) != 0:
		return _err("scope_violation", "sparse bundle PCKs are refused")
	var _file_base: int = file.get_64()

	if fmt_ver == PCK_V3 or fmt_ver == PCK_V4:
		var dir_offset: int = file.get_64()
		if dir_offset < 0 or file_len < 4 or dir_offset > file_len - 4:
			return _err("truncated", "PCK directory offset out of bounds")
		file.seek(dir_offset)
	else:
		# V2: 16 reserved u32 values (64 bytes) directly precede the directory table.
		if file.get_position() > file_len - 68:
			return _err("truncated", "PCK V2 header truncated")
		file.seek(file.get_position() + 64)

	var file_count: int = file.get_32()
	if file_count < 0 or file_count > entry_cap:
		return _err("limit_exceeded", "PCK entry count %d exceeds cap %d" % [file_count, entry_cap])

	var entries: Array[String] = []
	for _i: int in range(file_count):
		if file.get_position() > file_len - 4:
			return _err("truncated", "PCK truncated inside directory entry header")
		var sl: int = file.get_32()
		var rem_bytes: int = file_len - file.get_position()
		if sl <= 0 or sl > path_cap or sl > rem_bytes - 36:
			return _err("limit_exceeded", "PCK entry path length %d out of bounds" % sl)
		var path_raw: PackedByteArray = file.get_buffer(sl)
		var trim_end: int = path_raw.size()
		while trim_end > 0 and path_raw[trim_end - 1] == 0:
			trim_end -= 1
		if trim_end == 0:
			return _err("scope_violation", "empty PCK entry path")
		var trimmed: PackedByteArray = path_raw.slice(0, trim_end)
		for b_i: int in range(trimmed.size()):
			if trimmed[b_i] == 0:
				return _err("scope_violation", "embedded NUL byte in PCK entry path")
		if not _is_valid_utf8(trimmed):
			return _err("bad_pack", "invalid UTF-8 in PCK entry path")
		var entry_path: String = trimmed.get_string_from_utf8()
		var _ofs: int = file.get_64()
		var _sz: int = file.get_64()
		var _md5: PackedByteArray = file.get_buffer(16)
		var fflags: int = file.get_32()
		if (fflags & PCK_FILE_REMOVAL) != 0:
			return _err("scope_violation", "PCK file removal entry refused: %s" % entry_path)
		if (fflags & PCK_FILE_DELTA) != 0:
			return _err("scope_violation", "PCK file delta entry refused: %s" % entry_path)
		entries.append(entry_path)

	return {"ok": true, "entries": entries, "dir_entries": []}


static func _parse_json_dict_quiet(text: String) -> Dictionary:
	var jp := JSON.new()
	if jp.parse(text) != OK:
		return {"ok": false}
	if typeof(jp.data) != TYPE_DICTIONARY:
		return {"ok": false}
	return {"ok": true, "data": jp.data}


static func _is_valid_base64(text: String) -> bool:
	var raw: PackedByteArray = text.to_ascii_buffer()
	var n: int = raw.size()
	if n == 0 or (n % 4) != 0:
		return false
	var pad_started: bool = false
	var pad_count: int = 0
	for i: int in range(n):
		var c: int = raw[i]
		if c == 61:  # '='
			pad_started = true
			pad_count += 1
			if pad_count > 2 or i < n - 2:
				return false
		else:
			if pad_started:
				return false
			var ok_char: bool = (
				(c >= 65 and c <= 90)
				or (c >= 97 and c <= 122)
				or (c >= 48 and c <= 57)
				or c == 43
				or c == 47
			)
			if not ok_char:
				return false
	return true


static func _sha256_bytes(data: PackedByteArray) -> PackedByteArray:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	if not data.is_empty():
		ctx.update(data)
	return ctx.finish()


static func _json_nonneg_int(val: Variant) -> int:
	var t: int = typeof(val)
	if t == TYPE_INT:
		var iv: int = int(val)
		return iv if iv >= 0 else -1
	if t == TYPE_FLOAT:
		var fv: float = float(val)
		if not is_finite(fv) or fv < 0.0 or fv != floor(fv) or fv > 9007199254740991.0:
			return -1
		return int(fv)
	return -1


static func _is_safe_pack_id(pack_id: String) -> bool:
	var bytes: PackedByteArray = pack_id.to_utf8_buffer()
	if bytes.is_empty() or bytes.size() > 64:
		return false
	for i: int in range(bytes.size()):
		var c: int = bytes[i]
		var is_alnum: bool = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
		var is_sep: bool = i > 0 and (c == 45 or c == 95)  # '-' or '_'
		if not is_alnum and not is_sep:
			return false
	return true


static func _hex_to_bytes(hex: String) -> PackedByteArray:
	var raw: PackedByteArray = hex.to_ascii_buffer()
	if raw.is_empty() or (raw.size() % 2) != 0:
		return PackedByteArray()
	var out := PackedByteArray()
	out.resize(raw.size() >> 1)
	for i: int in range(0, raw.size(), 2):
		var hi: int = _hex_nibble(raw[i])
		var lo: int = _hex_nibble(raw[i + 1])
		if hi < 0 or lo < 0:
			return PackedByteArray()
		out[i >> 1] = (hi << 4) | lo
	return out


static func _hex_nibble(b: int) -> int:
	if b >= 48 and b <= 57:
		return b - 48
	if b >= 97 and b <= 102:
		return b - 87
	if b >= 65 and b <= 70:
		return b - 55
	return -1


static func _is_valid_utf8(b: PackedByteArray) -> bool:
	var i: int = 0
	var n: int = b.size()
	while i < n:
		var c: int = b[i]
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


static func _err(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "error": message}
