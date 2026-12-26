extends SceneTree
## Headless verification harness for ``addons/aaa_packs/`` (``tests/test_patch.py``):
##
##     godot --headless --path game --script res://addons/aaa_packs/pack_check.gd -- <work_dir>
##
## Prints one JSON line ``BUILD PACKS {json}`` with correctness, refusal, scope sandbox, re-entrancy,
## multi-instance, debug-view and budget measurements (``load_ms``, ``cpu_ms``, ``memory_bytes``).

const PackLoader := preload("res://addons/aaa_packs/pack_loader.gd")
const PackDebugView := preload("res://addons/aaa_packs/pack_debug_view.gd")


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	var args: PackedStringArray = OS.get_cmdline_user_args()
	if args.size() != 1:
		push_error("usage: pack_check.gd -- <work_dir>")
		quit(1)
		return
	var work_dir: String = args[0]
	DirAccess.make_dir_recursive_absolute(work_dir)
	var report: Dictionary = _run_all(work_dir)
	print("BUILD PACKS " + JSON.stringify(report))
	await process_frame
	quit(0 if bool(report.get("ok", false)) else 1)


func _run_all(work_dir: String) -> Dictionary:
	var mem_before: int = OS.get_static_memory_usage()
	var t_cpu_start: int = Time.get_ticks_usec()

	var crypto := Crypto.new()
	var key_a: CryptoKey = crypto.generate_rsa(2048)
	var key_b: CryptoKey = crypto.generate_rsa(2048)
	var pub_a_pem: String = key_a.save_to_string(true)
	var pub_b_pem: String = key_b.save_to_string(true)

	var python_pack: Dictionary = _check_python_pack(work_dir)
	var godot_pck: Dictionary = _check_godot_pck_and_budget(work_dir, key_a, pub_a_pem)
	var zip_pack: Dictionary = _check_zip_pack(work_dir, key_a, pub_a_pem)
	var refusals: Dictionary = _check_refusals(work_dir, key_a, key_b, pub_a_pem)
	var reentrancy: Dictionary = _check_reentrancy(work_dir, key_a, pub_a_pem)
	var two_instances: Dictionary = _check_two_instances(work_dir, key_a, key_b, pub_a_pem, pub_b_pem)
	var debug_view: Dictionary = _check_debug_view(work_dir, key_a, pub_a_pem)

	var cpu_ms: float = float(Time.get_ticks_usec() - t_cpu_start) / 1000.0
	var mem_after: int = OS.get_static_memory_usage()
	var memory_bytes: int = maxi(0, mem_after - mem_before)

	var all_ok: bool = (
		(bool(python_pack.get("ok", false)) or bool(python_pack.get("skipped", false)))
		and bool(godot_pck.get("ok", false))
		and bool(zip_pack.get("ok", false))
		and bool(refusals.get("ok", false))
		and bool(reentrancy.get("ok", false))
		and bool(two_instances.get("ok", false))
		and bool(debug_view.get("ok", false))
	)
	return {
		"ok": all_ok,
		"cpu_ms": snappedf(cpu_ms, 0.01),
		"load_ms": float(godot_pck.get("worst_load_ms", -1.0)),
		"median_load_ms": float(godot_pck.get("median_load_ms", -1.0)),
		"memory_bytes": memory_bytes,
		"python_pack": python_pack,
		"godot_pck": godot_pck,
		"zip_pack": zip_pack,
		"refusals": refusals,
		"reentrancy": reentrancy,
		"two_instances": two_instances,
		"debug_view": debug_view,
	}


func _check_python_pack(work_dir: String) -> Dictionary:
	var pub_path: String = work_dir.path_join("py_pub.pem")
	var manifest_path: String = work_dir.path_join("py_dlc.aaapack.json")
	if not FileAccess.file_exists(pub_path) or not FileAccess.file_exists(manifest_path):
		return {"ok": false, "skipped": true, "error": "missing Python-generated py_pub.pem or py_dlc.aaapack.json"}
	var loader := PackLoader.new()
	loader.game_version = "1.0.0"
	var key_err: Error = loader.load_public_key(pub_path)
	if key_err != OK:
		return {"ok": false, "error": "load_public_key failed: %d" % int(key_err)}
	var res: Dictionary = loader.mount_pack(manifest_path)
	if not bool(res.get("ok", false)):
		return res
	var text_path := "res://packs/py_dlc/hello.txt"
	var bin_path := "res://packs/py_dlc/sub/data.bin"
	var text_exists: bool = FileAccess.file_exists(text_path)
	var text_val: String = FileAccess.get_file_as_string(text_path) if text_exists else ""
	var bin_bytes: PackedByteArray = FileAccess.get_file_as_bytes(bin_path) if FileAccess.file_exists(bin_path) else PackedByteArray()
	return {
		"ok": text_exists and text_val == "hello from python signed pck" and bin_bytes.size() == 256,
		"text": text_val,
		"bin_size": bin_bytes.size(),
		"load_ms": snappedf(float(res.get("load_ms", -1.0)), 0.01),
		"entry_count": int(res.get("entry_count", 0)),
	}


func _check_godot_pck_and_budget(work_dir: String, priv_key: CryptoKey, pub_pem: String) -> Dictionary:
	# Build a realistic 1 MiB, 50-file pack using Godot's own PCKPacker (V4 format) and mount it 5 times.
	var pck_path: String = work_dir.path_join("gd_dlc.pck")
	var packer := PCKPacker.new()
	if packer.pck_start(pck_path) != OK:
		return {"ok": false, "error": "PCKPacker.pck_start failed"}

	var payload_chunk := PackedByteArray()
	payload_chunk.resize(20480)  # 20 KiB x 50 files = 1,024,000 bytes (~1 MiB)
	for i: int in range(payload_chunk.size()):
		payload_chunk[i] = (i * 37 + 13) & 0xFF
	for f_idx: int in range(50):
		var data: PackedByteArray = payload_chunk.duplicate()
		data[0] = f_idx & 0xFF
		var target := "res://packs/gd_dlc/assets/file_%02d.bin" % f_idx
		if packer.add_file_from_buffer(target, data) != OK:
			return {"ok": false, "error": "PCKPacker.add_file_from_buffer failed"}
	if packer.flush(false) != OK:
		return {"ok": false, "error": "PCKPacker.flush failed"}

	var manifest_path: String = _write_signed_manifest(work_dir, pck_path, "gd_dlc", "1.0.0", "1.0.0", 50, priv_key)
	var loader := PackLoader.new()
	loader.game_version = "1.0.0"
	loader.set_public_key_pem(pub_pem)

	var times: Array[float] = []
	var last_res: Dictionary = {}
	for _run_i: int in range(5):
		last_res = loader.mount_pack(manifest_path, true)
		if not bool(last_res.get("ok", false)):
			return last_res
		times.append(float(last_res.get("load_ms", 0.0)))
	times.sort()
	var median_ms: float = times[times.size() >> 1]
	var worst_ms: float = times[times.size() - 1]

	var first_bytes: PackedByteArray = FileAccess.get_file_as_bytes("res://packs/gd_dlc/assets/file_00.bin")
	var last_bytes: PackedByteArray = FileAccess.get_file_as_bytes("res://packs/gd_dlc/assets/file_49.bin")
	var content_ok: bool = (
		first_bytes.size() == 20480
		and first_bytes[0] == 0
		and last_bytes.size() == 20480
		and last_bytes[0] == 49
	)
	return {
		"ok": content_ok and loader.is_mounted("gd_dlc"),
		"archive_size": int(last_res.get("archive_size", 0)),
		"entry_count": int(last_res.get("entry_count", 0)),
		"median_load_ms": snappedf(median_ms, 0.01),
		"worst_load_ms": snappedf(worst_ms, 0.01),
		"content_ok": content_ok,
	}


func _check_zip_pack(work_dir: String, priv_key: CryptoKey, pub_pem: String) -> Dictionary:
	var zip_path: String = work_dir.path_join("zip_dlc.zip")
	var zp := ZIPPacker.new()
	if zp.open(zip_path) != OK:
		return {"ok": false, "error": "ZIPPacker.open failed"}
	zp.start_file("packs/zip_dlc/note.txt")
	zp.write_file("zip pack ok".to_utf8_buffer())
	zp.close_file()
	zp.close()

	var manifest_path: String = _write_signed_manifest(work_dir, zip_path, "zip_dlc", "1.2.0", "1.0.0", 1, priv_key)
	var loader := PackLoader.new()
	loader.game_version = "1.0.0"
	loader.set_public_key_pem(pub_pem)
	var res: Dictionary = loader.mount_pack(manifest_path, true)
	var text: String = FileAccess.get_file_as_string("res://packs/zip_dlc/note.txt") if FileAccess.file_exists("res://packs/zip_dlc/note.txt") else ""
	return {
		"ok": bool(res.get("ok", false)) and text == "zip pack ok",
		"text": text,
		"load_ms": snappedf(float(res.get("load_ms", -1.0)), 0.01),
	}


func _check_refusals(work_dir: String, key_a: CryptoKey, key_b: CryptoKey, pub_a_pem: String) -> Dictionary:
	var loader := PackLoader.new()
	loader.game_version = "1.0.0"
	loader.set_public_key_pem(pub_a_pem)
	var cases: Dictionary = {}

	# Base good PCK for tamper tests.
	var good_pck: String = work_dir.path_join("good_ref.pck")
	_make_simple_pck(good_pck, {"res://packs/good_ref/a.txt": "ok".to_utf8_buffer()})
	var good_mf: String = _write_signed_manifest(work_dir, good_pck, "good_ref", "1.0.0", "1.0.0", 1, key_a)

	# 1. Bad signature (flip byte in signature_b64).
	var env_bad_sig: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(good_mf)) as Dictionary
	var sig_raw: PackedByteArray = Marshalls.base64_to_raw(String(env_bad_sig["signature_b64"]))
	sig_raw[0] = sig_raw[0] ^ 0xFF
	env_bad_sig["signature_b64"] = Marshalls.raw_to_base64(sig_raw)
	var bad_sig_mf: String = work_dir.path_join("bad_sig.aaapack.json")
	_write_text(bad_sig_mf, JSON.stringify(env_bad_sig))
	cases["bad_signature"] = _compact_err(loader.mount_pack(bad_sig_mf))

	# 2. Tampered manifest JSON without re-signing.
	var env_tamper: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(good_mf)) as Dictionary
	env_tamper["manifest_json"] = String(env_tamper["manifest_json"]).replace("1.0.0", "9.9.9")
	var tamper_mf: String = work_dir.path_join("tamper_mf.aaapack.json")
	_write_text(tamper_mf, JSON.stringify(env_tamper))
	cases["tampered_manifest"] = _compact_err(loader.mount_pack(tamper_mf))

	# 3. Signed by wrong key (key_b).
	var wrong_key_mf: String = _write_signed_manifest(
		work_dir, good_pck, "good_ref", "1.0.0", "1.0.0", 1, key_b, "wrong_key.aaapack.json"
	)
	cases["wrong_key"] = _compact_err(loader.mount_pack(wrong_key_mf))

	# 4. Wrong game_version.
	var wrong_ver_mf: String = _write_signed_manifest(
		work_dir, good_pck, "good_ref", "1.0.0", "2.0.0", 1, key_a, "wrong_ver.aaapack.json"
	)
	cases["wrong_game_version"] = _compact_err(loader.mount_pack(wrong_ver_mf))

	# 5. Tampered archive byte (after signing).
	var tam_pck: String = work_dir.path_join("tam_pck.pck")
	var tam_bytes: PackedByteArray = FileAccess.get_file_as_bytes(good_pck)
	_write_bytes(tam_pck, tam_bytes)
	var tam_pck_mf: String = _write_signed_manifest(work_dir, tam_pck, "tam_pck", "1.0.0", "1.0.0", 1, key_a)
	tam_bytes[tam_bytes.size() - 1] = tam_bytes[tam_bytes.size() - 1] ^ 0x55
	_write_bytes(tam_pck, tam_bytes)
	cases["tampered_archive"] = _compact_err(loader.mount_pack(tam_pck_mf))

	# 6. Truncated archive.
	var trunc_pck: String = work_dir.path_join("trunc_pck.pck")
	_write_bytes(trunc_pck, FileAccess.get_file_as_bytes(good_pck))
	var trunc_mf: String = _write_signed_manifest(work_dir, trunc_pck, "trunc_pck", "1.0.0", "1.0.0", 1, key_a)
	var cut_bytes: PackedByteArray = FileAccess.get_file_as_bytes(trunc_pck).slice(0, 64)
	_write_bytes(trunc_pck, cut_bytes)
	cases["truncated_archive"] = _compact_err(loader.mount_pack(trunc_mf))

	# 7. Scope escape: file outside pack's own folder (res://outside_escape.txt).
	var esc_pck: String = work_dir.path_join("esc_out.pck")
	_make_simple_pck(esc_pck, {"res://outside_escape.txt": "nope".to_utf8_buffer()})
	var esc_mf: String = _write_signed_manifest(work_dir, esc_pck, "esc_out", "1.0.0", "1.0.0", 1, key_a)
	cases["scope_outside"] = _compact_err(loader.mount_pack(esc_mf))
	var outside_not_mounted: bool = not FileAccess.file_exists("res://outside_escape.txt")

	# 8. Scope escape via sibling prefix (packs/evil_extra/sneak.txt for pack_id="evil").
	var sib_pck: String = work_dir.path_join("evil.pck")
	_make_simple_pck(sib_pck, {"res://packs/evil_extra/sneak.txt": "nope".to_utf8_buffer()})
	var sib_mf: String = _write_signed_manifest(work_dir, sib_pck, "evil", "1.0.0", "1.0.0", 1, key_a)
	cases["scope_sibling_prefix"] = _compact_err(loader.mount_pack(sib_mf))
	var sibling_not_mounted: bool = not FileAccess.file_exists("res://packs/evil_extra/sneak.txt")

	# 9. Scope escape via .. traversal inside a ZIP archive.
	var trav_zip: String = work_dir.path_join("trav.zip")
	var tz := ZIPPacker.new()
	tz.open(trav_zip)
	tz.start_file("packs/trav/../escape_zip.txt")
	tz.write_file("nope".to_utf8_buffer())
	tz.close_file()
	tz.close()
	var trav_mf: String = _write_signed_manifest(work_dir, trav_zip, "trav", "1.0.0", "1.0.0", 1, key_a)
	cases["scope_traversal"] = _compact_err(loader.mount_pack(trav_mf))
	var trav_not_mounted: bool = not FileAccess.file_exists("res://packs/escape_zip.txt")

	# 10. PCK file removal flag targeting an engine/game file.
	var rem_pck: String = work_dir.path_join("rem_pck.pck")
	var rpack := PCKPacker.new()
	rpack.pck_start(rem_pck)
	rpack.add_file_removal("res://project.godot")
	rpack.flush(false)
	var rem_mf: String = _write_signed_manifest(work_dir, rem_pck, "rem_pck", "1.0.0", "1.0.0", 1, key_a)
	cases["scope_removal_flag"] = _compact_err(loader.mount_pack(rem_mf))

	# 11. Crafted PCK header claiming 0x7FFFFFFF entries (must refuse before allocating).
	var huge_pck: String = work_dir.path_join("huge_cnt.pck")
	var hb := StreamPeerBuffer.new()
	hb.put_u32(PackLoader.PCK_MAGIC)
	hb.put_u32(PackLoader.PCK_V2)
	hb.put_u32(4)
	hb.put_u32(0)
	hb.put_u32(0)
	hb.put_u32(2)
	hb.put_u64(104)
	for _z: int in range(16):
		hb.put_u32(0)
	hb.put_u32(0x7FFFFFFF)
	_write_bytes(huge_pck, hb.data_array)
	var huge_mf: String = _write_signed_manifest(work_dir, huge_pck, "huge_cnt", "1.0.0", "1.0.0", 1, key_a)
	cases["huge_entry_count"] = _compact_err(loader.mount_pack(huge_mf))

	# 12. ZIP/PCK polyglot: valid ZIP with in-scope entry + hidden PCK + GDPC footer in ZIP comment.
	var poly_zip: String = work_dir.path_join("poly.zip")
	var pz := ZIPPacker.new()
	pz.open(poly_zip)
	pz.start_file("packs/poly/a.txt")
	pz.write_file("safe".to_utf8_buffer())
	pz.close_file()
	pz.close()
	var poly_hidden_pck: String = work_dir.path_join("poly_hidden.pck")
	_make_simple_pck(poly_hidden_pck, {"res://poly_escape.txt": "pwned".to_utf8_buffer()})
	var poly_zip_bytes: PackedByteArray = FileAccess.get_file_as_bytes(poly_zip)
	var hidden_bytes: PackedByteArray = FileAccess.get_file_as_bytes(poly_hidden_pck)
	var trailer_buf := StreamPeerBuffer.new()
	trailer_buf.put_data(hidden_bytes)
	trailer_buf.put_u64(hidden_bytes.size())
	trailer_buf.put_u32(PackLoader.PCK_MAGIC)
	var trailer: PackedByteArray = trailer_buf.data_array
	var clen: int = trailer.size()
	poly_zip_bytes[poly_zip_bytes.size() - 2] = clen & 0xFF
	poly_zip_bytes[poly_zip_bytes.size() - 1] = (clen >> 8) & 0xFF
	poly_zip_bytes.append_array(trailer)
	_write_bytes(poly_zip, poly_zip_bytes)
	var poly_mf: String = _write_signed_manifest(work_dir, poly_zip, "poly", "1.0.0", "1.0.0", 1, key_a)
	cases["scope_zip_pck_polyglot"] = _compact_err(loader.mount_pack(poly_mf))
	var poly_not_mounted: bool = not FileAccess.file_exists("res://poly_escape.txt")

	# 13. Trailing-slash ZIP entry targeting an outside game file (project.godot/).
	var tslash_zip: String = work_dir.path_join("tslash.zip")
	var tsz := ZIPPacker.new()
	tsz.open(tslash_zip)
	tsz.start_file("packs/tslash/a.txt")
	tsz.write_file("ok".to_utf8_buffer())
	tsz.close_file()
	tsz.start_file("project.godot/")
	tsz.close_file()
	tsz.close()
	var tslash_mf: String = _write_signed_manifest(work_dir, tslash_zip, "tslash", "1.0.0", "1.0.0", 1, key_a)
	cases["scope_zip_trailing_slash"] = _compact_err(loader.mount_pack(tslash_mf))

	# 14. In-scope ZIP entry path >= 256 bytes (would overflow ZipArchive's char filename_inzip[256]).
	var long_zip: String = work_dir.path_join("longpath.zip")
	var lz := ZIPPacker.new()
	lz.open(long_zip)
	var long_name: String = "packs/longpath/" + "a".repeat(245) + ".txt"
	lz.start_file(long_name)
	lz.write_file("x".to_utf8_buffer())
	lz.close_file()
	lz.close()
	var long_mf: String = _write_signed_manifest(work_dir, long_zip, "longpath", "1.0.0", "1.0.0", 1, key_a)
	cases["zip_path_too_long"] = _compact_err(loader.mount_pack(long_mf))

	# 15. V4 PCK with dir_offset near INT64_MAX (would overflow signed int64 on dir_offset + 4).
	var ovf_pck: String = work_dir.path_join("ovf_v4.pck")
	var ob := StreamPeerBuffer.new()
	ob.put_u32(PackLoader.PCK_MAGIC)
	ob.put_u32(PackLoader.PCK_V4)
	ob.put_u32(4)
	ob.put_u32(0)
	ob.put_u32(0)
	ob.put_u32(2)
	ob.put_u64(104)
	ob.put_u64(0x7FFFFFFFFFFFFFFE)
	for _oz: int in range(16):
		ob.put_u32(0)
	_write_bytes(ovf_pck, ob.data_array)
	var ovf_mf: String = _write_signed_manifest(work_dir, ovf_pck, "ovf_v4", "1.0.0", "1.0.0", 1, key_a)
	cases["pck_v4_dir_offset_overflow"] = _compact_err(loader.mount_pack(ovf_mf))

	# 16. Empty path, malformed outer JSON (must not emit Godot ERROR:), signed NaN JSON, negative & fractional size.
	cases["empty_path"] = _compact_err(loader.mount_pack(""))
	var bad_outer_mf: String = work_dir.path_join("bad_outer.aaapack.json")
	_write_text(bad_outer_mf, "{not valid json")
	cases["malformed_outer_json"] = _compact_err(loader.mount_pack(bad_outer_mf))

	var bad_num_mf: String = work_dir.path_join("bad_num_manifest.aaapack.json")
	var bad_num_signed: Dictionary = PackLoader.sign_manifest(
		{
			"allowed_folder": "packs/nan_pack",
			"archive": "good_ref.pck",
			"archive_sha256": String(PackLoader.hash_file(good_pck)["sha256"]),
			"archive_size": -5,
			"entry_count": 1,
			"format_version": 1,
			"game_version": "1.0.0",
			"pack_id": "nan_pack",
			"version": "1.0.0",
		},
		key_a
	)
	_write_text(bad_num_mf, JSON.stringify(bad_num_signed["envelope"]))
	cases["negative_size"] = _compact_err(loader.mount_pack(bad_num_mf))

	var frac_mf: String = work_dir.path_join("frac_size.aaapack.json")
	var frac_signed: Dictionary = PackLoader.sign_manifest(
		{
			"allowed_folder": "packs/frac_pack",
			"archive": "good_ref.pck",
			"archive_sha256": String(PackLoader.hash_file(good_pck)["sha256"]),
			"archive_size": 1.5,
			"entry_count": 1,
			"format_version": 1,
			"game_version": "1.0.0",
			"pack_id": "frac_pack",
			"version": "1.0.0",
		},
		key_a
	)
	_write_text(frac_mf, JSON.stringify(frac_signed["envelope"]))
	cases["fractional_size"] = _compact_err(loader.mount_pack(frac_mf))

	var nan_raw_mf: String = work_dir.path_join("nan_raw.aaapack.json")
	var nan_signed: Dictionary = PackLoader.sign_raw_manifest_json("{\"archive_size\":NaN,\"format_version\":1}", key_a)
	_write_text(nan_raw_mf, JSON.stringify(nan_signed["envelope"]))
	cases["nan_json"] = _compact_err(loader.mount_pack(nan_raw_mf))

	var expected_codes: Dictionary = {
		"bad_signature": "bad_signature",
		"tampered_manifest": "bad_signature",
		"wrong_key": "bad_signature",
		"wrong_game_version": "version_mismatch",
		"tampered_archive": "bad_checksum",
		"truncated_archive": "truncated",
		"scope_outside": "scope_violation",
		"scope_sibling_prefix": "scope_violation",
		"scope_traversal": "scope_violation",
		"scope_removal_flag": "scope_violation",
		"huge_entry_count": "limit_exceeded",
		"scope_zip_pck_polyglot": "scope_violation",
		"scope_zip_trailing_slash": "scope_violation",
		"zip_path_too_long": "limit_exceeded",
		"pck_v4_dir_offset_overflow": "truncated",
		"empty_path": "missing_manifest",
		"malformed_outer_json": "bad_manifest",
		"negative_size": "bad_manifest",
		"fractional_size": "bad_manifest",
		"nan_json": "bad_manifest",
	}
	var all_matched: bool = outside_not_mounted and sibling_not_mounted and trav_not_mounted and poly_not_mounted
	for name: String in expected_codes:
		var got: Dictionary = cases[name] as Dictionary
		if bool(got.get("ok", true)) or String(got.get("code", "")) != String(expected_codes[name]):
			all_matched = false
	return {
		"ok": all_matched,
		"cases": cases,
		"outside_not_mounted": outside_not_mounted,
		"sibling_not_mounted": sibling_not_mounted,
		"trav_not_mounted": trav_not_mounted,
		"poly_not_mounted": poly_not_mounted,
	}


func _check_reentrancy(work_dir: String, key_a: CryptoKey, pub_a_pem: String) -> Dictionary:
	var pck_path: String = work_dir.path_join("reent.pck")
	_make_simple_pck(pck_path, {"res://packs/reent/item.txt": "reentrant".to_utf8_buffer()})
	var mf_path: String = _write_signed_manifest(work_dir, pck_path, "reent", "1.0.0", "1.0.0", 1, key_a)

	var loader := PackLoader.new()
	loader.game_version = "1.0.0"
	loader.set_public_key_pem(pub_a_pem)
	var state: Dictionary = {"saw_mounted": false, "unregistered_inside": false, "unreg_events": 0}
	loader.pack_mounted.connect(func(info: Dictionary) -> void:
		var pid: String = String(info.get("pack_id", ""))
		state["saw_mounted"] = loader.is_mounted(pid) and loader.get_mounted_packs().size() == 1
		state["unregistered_inside"] = loader.unregister_pack(pid)
	)
	loader.pack_unregistered.connect(func(_pid: String) -> void:
		state["unreg_events"] = int(state["unreg_events"]) + 1
	)
	var res: Dictionary = loader.mount_pack(mf_path)
	return {
		"ok": (
			bool(res.get("ok", false))
			and bool(state["saw_mounted"])
			and bool(state["unregistered_inside"])
			and int(state["unreg_events"]) == 1
			and not loader.is_mounted("reent")
		),
		"state": state,
	}


func _check_two_instances(
	work_dir: String,
	key_a: CryptoKey,
	key_b: CryptoKey,
	pub_a_pem: String,
	pub_b_pem: String
) -> Dictionary:
	var pck_a: String = work_dir.path_join("inst_a.pck")
	var pck_b: String = work_dir.path_join("inst_b.pck")
	_make_simple_pck(pck_a, {"res://packs/inst_a/a.txt": "A".to_utf8_buffer()})
	_make_simple_pck(pck_b, {"res://packs/inst_b/b.txt": "B".to_utf8_buffer()})
	var mf_a: String = _write_signed_manifest(work_dir, pck_a, "inst_a", "1.0.0", "1.0.0", 1, key_a)
	var mf_b: String = _write_signed_manifest(work_dir, pck_b, "inst_b", "2.0.0", "2.0.0", 1, key_b)

	var loader_a := PackLoader.new()
	loader_a.game_version = "1.0.0"
	loader_a.set_public_key_pem(pub_a_pem)

	var loader_b := PackLoader.new()
	loader_b.game_version = "2.0.0"
	loader_b.set_public_key_pem(pub_b_pem)

	var a_ok: Dictionary = loader_a.mount_pack(mf_a)
	var a_reject_b: Dictionary = loader_a.mount_pack(mf_b)
	var b_ok: Dictionary = loader_b.mount_pack(mf_b)
	var b_reject_a: Dictionary = loader_b.mount_pack(mf_a)

	return {
		"ok": (
			bool(a_ok.get("ok", false))
			and not bool(a_reject_b.get("ok", true))
			and bool(b_ok.get("ok", false))
			and not bool(b_reject_a.get("ok", true))
			and loader_a.is_mounted("inst_a")
			and not loader_a.is_mounted("inst_b")
			and loader_b.is_mounted("inst_b")
			and not loader_b.is_mounted("inst_a")
		),
	}


func _check_debug_view(work_dir: String, key_a: CryptoKey, pub_a_pem: String) -> Dictionary:
	var pck_path: String = work_dir.path_join("dbg_pack.pck")
	_make_simple_pck(pck_path, {"res://packs/dbg_pack/ui.txt": "shown".to_utf8_buffer()})
	var mf_path: String = _write_signed_manifest(work_dir, pck_path, "dbg_pack", "1.0.0", "1.0.0", 1, key_a)

	var loader := PackLoader.new()
	loader.game_version = "1.0.0"
	loader.set_public_key_pem(pub_a_pem)

	var view := PackDebugView.new()
	view.bind(loader)
	root.add_child(view)
	var idle_processing: bool = view.is_processing() or view.is_physics_processing()
	loader.mount_pack(mf_path)
	var text_after_mount: String = view.summary_text()

	# Leave tree, mutate loader while detached, re-enter tree and confirm clean refresh & no duplicate signals.
	root.remove_child(view)
	loader.mount_pack("")
	root.add_child(view)
	var text_after_reenter: String = view.summary_text()
	var idle_after_reenter: bool = view.is_processing() or view.is_physics_processing()

	root.remove_child(view)
	view.free()
	# Emitting after the debug view is freed must not error.
	loader.unregister_pack("dbg_pack")

	return {
		"ok": (
			not idle_processing
			and not idle_after_reenter
			and text_after_mount.find("dbg_pack v1.0.0") >= 0
			and text_after_reenter.find("missing_manifest") >= 0
		),
		"idle_processing": idle_processing or idle_after_reenter,
	}


func _make_simple_pck(pck_path: String, files: Dictionary) -> void:
	var packer := PCKPacker.new()
	packer.pck_start(pck_path)
	for target: Variant in files.keys():
		packer.add_file_from_buffer(String(target), files[target] as PackedByteArray)
	packer.flush(false)


func _write_signed_manifest(
	work_dir: String,
	archive_path: String,
	pack_id: String,
	pack_version: String,
	game_ver: String,
	entry_count: int,
	priv_key: CryptoKey,
	manifest_filename: String = ""
) -> String:
	var hashed: Dictionary = PackLoader.hash_file(archive_path)
	var manifest: Dictionary = {
		"allowed_folder": "packs/" + pack_id,
		"archive": archive_path.get_file(),
		"archive_sha256": String(hashed["sha256"]),
		"archive_size": int(hashed["size"]),
		"entry_count": entry_count,
		"format_version": 1,
		"game_version": game_ver,
		"pack_id": pack_id,
		"version": pack_version,
	}
	var signed: Dictionary = PackLoader.sign_manifest(manifest, priv_key)
	var fname: String = manifest_filename if not manifest_filename.is_empty() else (archive_path.get_file().get_basename() + ".aaapack.json")
	var out_path: String = work_dir.path_join(fname)
	_write_text(out_path, JSON.stringify(signed["envelope"]))
	return out_path


func _write_text(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()


func _write_bytes(path: String, bytes: PackedByteArray) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(bytes)
	f.close()


func _compact_err(res: Dictionary) -> Dictionary:
	return {"ok": bool(res.get("ok", false)), "code": String(res.get("code", ""))}
