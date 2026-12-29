class_name AaaTable
extends RefCounted
## Compact binary game-data table reader with sub-microsecond key lookups and atomic live reload.
##
## Loads an ``ATAB`` v1 binary pack compiled by ``aaa data build`` (``src/aaa_platform/tables.py``).
## Columns live in contiguous C++ packed arrays (`PackedInt64Array`, `PackedFloat64Array`,
## `PackedByteArray`, `PackedInt32Array`, and offset-indexed UTF-8 blobs) with a pre-built key index
## (open-addressing DJB2 hash table for `string` keys, sorted `PackedInt64Array` + native `bsearch`
## for `int` keys), so 100,000 rows load in tens of milliseconds and lookups complete under 1 us.
##
## Live reload (`reload()`, `reload_if_changed()`): the entire new file is checksummed, parsed and
## validated into temporary stores before swapping. Any error (missing, truncated, flipped byte,
## bad schema, NaN/Inf float, removed table) leaves the previous table and all sibling handles
## completely untouched and emits no signal.
##
## Zero idle cost: plain `RefCounted` with no autoload, no `_process`, and no per-frame allocations.
## Multiple independent `AaaTable` instances coexist without shared mutable state, and sibling table
## handles share pack storage via `WeakRef` so dropping handles leaves zero reference cycles.

const TableSchema := preload("res://addons/aaa_data/table_schema.gd")

## Emitted after a successful `reload()` or `reload_if_changed()` once all handles hold the new data.
signal reloaded(generation: int)


class _TableStore extends RefCounted:
	var schema: TableSchema = null
	var row_count: int = 0
	var key_index: int = -1
	var is_int_key: bool = false
	var key_delimited: bool = false
	# String-key index (pre-built open-addressing linear-probing table)
	var hash_cap: int = 0
	var hash_mask: int = 0
	var hash_rows: PackedInt32Array = PackedInt32Array()
	var hash_vals: PackedInt32Array = PackedInt32Array()
	var key_strings: PackedStringArray = PackedStringArray()
	# Int-key index (sorted ascending for native C++ bsearch)
	var sorted_int_keys: PackedInt64Array = PackedInt64Array()
	var sorted_int_rows: PackedInt32Array = PackedInt32Array()
	# Column arrays parallel to schema columns (index -> typed Packed*Array or null for strings)
	var col_types: PackedInt32Array = PackedInt32Array()
	var col_ints: Array[PackedInt64Array] = []
	var col_floats: Array[PackedFloat64Array] = []
	var col_bools: Array[PackedByteArray] = []
	var col_i32s: Array[PackedInt32Array] = []
	var col_str_offsets: Array[PackedInt32Array] = []
	var col_str_blobs: Array[PackedByteArray] = []


class _TablePack extends RefCounted:
	var path: String = ""
	var sha256: String = ""
	var mtime: int = 0
	var file_size: int = 0
	var generation: int = 0
	var last_load_ms: float = 0.0
	var tables: Dictionary = {}  # String -> _TableStore
	var table_order: PackedStringArray = PackedStringArray()
	var handles: Array[WeakRef] = []
	var reloading: bool = false


var _pack: _TablePack = null
var _table_name: String = ""
# Direct store reference cached on the handle so hot-path lookups avoid dictionary indirection.
var _store: _TableStore = null


## Loads an `.aaatab` binary pack from `path` and binds this handle to `table_name` (or the first
## table when `table_name` is empty). If this handle already holds data and the new file fails
## validation, the previous data is kept intact.
func load_file(path: String, table_name: String = "") -> Dictionary:
	if _pack != null and _pack.reloading:
		return _err("reload_in_progress", "cannot load while a reload callback is in progress")
	var parsed: Dictionary = _parse_pack_file(path)
	if not parsed["ok"]:
		return parsed
	var new_tables: Dictionary = parsed["tables"] as Dictionary
	var new_order: PackedStringArray = parsed["order"] as PackedStringArray
	if new_order.is_empty():
		return _err("empty_pack", "table pack '%s' contains no tables" % path)
	var chosen: String = table_name if not table_name.is_empty() else new_order[0]
	if not new_tables.has(chosen):
		return _err("missing_table", "table '%s' not found in '%s'" % [chosen, path])

	var old_pack: _TablePack = _pack
	var pack := _TablePack.new()
	pack.path = path
	pack.sha256 = String(parsed["sha256"])
	pack.mtime = int(parsed["mtime"])
	pack.file_size = int(parsed["file_size"])
	pack.generation = 1
	pack.last_load_ms = float(parsed["load_ms"])
	pack.tables = new_tables
	pack.table_order = new_order
	pack.handles.append(weakref(self))

	_pack = pack
	_table_name = chosen
	_store = new_tables[chosen] as _TableStore
	if old_pack != null:
		_snapshot_live_handles(old_pack)
	return {
		"ok": true,
		"path": path,
		"table": chosen,
		"tables": Array(new_order),
		"row_count": _store.row_count,
		"generation": pack.generation,
		"sha256": pack.sha256,
		"load_ms": pack.last_load_ms,
	}


## Reloads the `.aaatab` file from disk atomically across this handle and all sibling handles from
## `get_table()`. On any error the old data and generation stay untouched and `reloaded` is not emitted.
func reload() -> Dictionary:
	if _pack == null or _pack.path.is_empty():
		return _err("not_loaded", "no table file loaded to reload")
	if _pack.reloading:
		return _err("reload_in_progress", "reload already in progress")

	var parsed: Dictionary = _parse_pack_file(_pack.path)
	if not parsed["ok"]:
		return parsed
	var new_tables: Dictionary = parsed["tables"] as Dictionary
	var new_order: PackedStringArray = parsed["order"] as PackedStringArray

	# Verify every live handle's table still exists before mutating anything.
	var live_handles: Array[AaaTable] = _snapshot_live_handles(_pack)
	if not new_tables.has(_table_name):
		return _err("missing_table", "table '%s' missing from reloaded file '%s'" % [_table_name, _pack.path])
	for handle_idx: int in range(live_handles.size()):
		var h: AaaTable = live_handles[handle_idx]
		if not new_tables.has(h._table_name):
			return _err("missing_table", "sibling table '%s' missing from reloaded file '%s'" % [h._table_name, _pack.path])

	# Atomic swap of pack state and every live handle's cached store pointer before any signal fires.
	_pack.reloading = true
	_pack.tables = new_tables
	_pack.table_order = new_order
	_pack.sha256 = String(parsed["sha256"])
	_pack.mtime = int(parsed["mtime"])
	_pack.file_size = int(parsed["file_size"])
	_pack.last_load_ms = float(parsed["load_ms"])
	_pack.generation += 1
	var gen: int = _pack.generation
	for sync_idx: int in range(live_handles.size()):
		var h: AaaTable = live_handles[sync_idx]
		h._store = new_tables[h._table_name] as _TableStore

	for emit_idx: int in range(live_handles.size()):
		var h: AaaTable = live_handles[emit_idx]
		h.reloaded.emit(gen)
	_pack.reloading = false

	return {
		"ok": true,
		"reloaded": true,
		"path": _pack.path,
		"table": _table_name,
		"row_count": _store.row_count,
		"generation": gen,
		"sha256": _pack.sha256,
		"load_ms": _pack.last_load_ms,
	}


## Checks file size, modification time, and the 32-byte SHA-256 trailer; calls `reload()` whenever any
## of them differ (catching same-second, same-size rebuilds and packed resources where mtime is 0).
## Keeps old data intact on any failure.
func reload_if_changed() -> Dictionary:
	if _pack == null or _pack.path.is_empty():
		return _err("not_loaded", "no table file loaded to reload")
	if _pack.reloading:
		return _err("reload_in_progress", "reload already in progress")
	if not FileAccess.file_exists(_pack.path):
		return _err("not_found", "table file does not exist: %s" % _pack.path)
	var mtime: int = FileAccess.get_modified_time(_pack.path)
	var f: FileAccess = FileAccess.open(_pack.path, FileAccess.READ)
	if f == null:
		return _err("io_error", "cannot open table file: %s" % _pack.path)
	var sz: int = f.get_length()
	var trailer_hex: String = ""
	if sz >= TableSchema.PREAMBLE_SIZE + TableSchema.SHA256_SIZE:
		f.seek(sz - TableSchema.SHA256_SIZE)
		trailer_hex = f.get_buffer(TableSchema.SHA256_SIZE).hex_encode()
	f.close()
	if mtime == _pack.mtime and sz == _pack.file_size and trailer_hex == _pack.sha256:
		return {"ok": true, "reloaded": false, "generation": _pack.generation, "sha256": _pack.sha256}
	return reload()


func is_loaded() -> bool:
	return _store != null


func table_name() -> String:
	return _table_name


func file_path() -> String:
	return "" if _pack == null else _pack.path


func sha256() -> String:
	return "" if _pack == null else _pack.sha256


func generation() -> int:
	return 0 if _pack == null else _pack.generation


func last_load_ms() -> float:
	return 0.0 if _pack == null else _pack.last_load_ms


func schema() -> TableSchema:
	return null if _store == null else _store.schema


func row_count() -> int:
	return 0 if _store == null else _store.row_count


func table_names() -> PackedStringArray:
	return PackedStringArray() if _pack == null else _pack.table_order.duplicate()


func has_table(name: String) -> bool:
	return _pack != null and _pack.tables.has(name)


## Returns a sibling `AaaTable` handle bound to `name` in the same pack (or `null` if absent).
## Sibling handles share memory with zero duplication and update atomically on `reload()`.
func get_table(name: String) -> AaaTable:
	if _pack == null or not _pack.tables.has(name):
		return null
	if name == _table_name:
		return self
	var live: Array[AaaTable] = _snapshot_live_handles(_pack)
	for h_idx: int in range(live.size()):
		if live[h_idx]._table_name == name:
			return live[h_idx]
	var handle := AaaTable.new()
	handle._pack = _pack
	handle._table_name = name
	handle._store = _pack.tables[name] as _TableStore
	_pack.handles.append(weakref(handle))
	return handle


func column_index(col_name: String) -> int:
	if _store == null:
		return -1
	return _store.schema.column_index(col_name)


# --- Fast key lookup --------------------------------------------------------------------------------------

## Returns the zero-based row index for a `String` key, or `-1` if not found.
func find_row_str(key: String) -> int:
	var st: _TableStore = _store
	if st == null or st.row_count == 0 or st.is_int_key:
		return -1
	var h: int = key.hash() & 0x7FFFFFFF
	var slot: int = h & st.hash_mask
	var row: int = st.hash_rows[slot]
	if row >= 0:
		if row < st.row_count and st.hash_vals[slot] == h:
			if st.key_delimited:
				if st.key_strings[row] == key:
					return row
			elif _read_blob_string(st, st.key_index, row) == key:
				return row
		var remaining: int = st.hash_cap - 1
		while remaining > 0:
			slot = (slot + 1) & st.hash_mask
			row = st.hash_rows[slot]
			if row < 0:
				return -1
			if row < st.row_count and st.hash_vals[slot] == h:
				if st.key_delimited:
					if st.key_strings[row] == key:
						return row
				elif _read_blob_string(st, st.key_index, row) == key:
					return row
			remaining -= 1
	return -1


## Returns the zero-based row index for an `int` key using native C++ binary search, or `-1` if not found.
func find_row_int(key: int) -> int:
	var st: _TableStore = _store
	if st == null or st.row_count == 0 or not st.is_int_key:
		return -1
	var pos: int = st.sorted_int_keys.bsearch(key)
	if pos < st.row_count and st.sorted_int_keys[pos] == key:
		var row: int = st.sorted_int_rows[pos]
		return row if row >= 0 and row < st.row_count else -1
	return -1


## Returns the zero-based row index for `key` (`String` or `int`), or `-1` if missing or wrong type.
func find_row(key: Variant) -> int:
	var st: _TableStore = _store
	if st == null or st.row_count == 0:
		return -1
	if st.is_int_key:
		if typeof(key) != TYPE_INT:
			return -1
		return find_row_int(int(key))
	if typeof(key) != TYPE_STRING:
		return -1
	return find_row_str(String(key))


func has_key(key: Variant) -> bool:
	return find_row(key) >= 0


# --- Typed column accessors by row index (zero-allocation hot path) ---------------------------------------

func get_int_at(row: int, col_idx: int, default_value: int = 0) -> int:
	var st: _TableStore = _store
	if st == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return default_value
	if st.col_types[col_idx] != TableSchema.ColumnType.INT:
		return default_value
	return st.col_ints[col_idx][row]


func get_float_at(row: int, col_idx: int, default_value: float = 0.0) -> float:
	var st: _TableStore = _store
	if st == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return default_value
	if st.col_types[col_idx] != TableSchema.ColumnType.FLOAT:
		return default_value
	return st.col_floats[col_idx][row]


func get_bool_at(row: int, col_idx: int, default_value: bool = false) -> bool:
	var st: _TableStore = _store
	if st == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return default_value
	if st.col_types[col_idx] != TableSchema.ColumnType.BOOL:
		return default_value
	return st.col_bools[col_idx][row] != 0


func get_string_at(row: int, col_idx: int, default_value: String = "") -> String:
	var st: _TableStore = _store
	if st == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return default_value
	var ctype: int = st.col_types[col_idx]
	if ctype == TableSchema.ColumnType.STRING:
		if col_idx == st.key_index and st.key_delimited:
			return st.key_strings[row]
		return _read_blob_string(st, col_idx, row)
	if ctype == TableSchema.ColumnType.ENUM:
		var ev_idx: int = st.col_i32s[col_idx][row]
		var values: PackedStringArray = st.schema._enum_view(col_idx)
		if ev_idx < 0 or ev_idx >= values.size():
			return default_value
		return values[ev_idx]
	return default_value


func get_enum_index_at(row: int, col_idx: int) -> int:
	var st: _TableStore = _store
	if st == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return -1
	if st.col_types[col_idx] != TableSchema.ColumnType.ENUM:
		return -1
	var ev_idx: int = st.col_i32s[col_idx][row]
	var values: PackedStringArray = st.schema._enum_view(col_idx)
	return ev_idx if ev_idx >= 0 and ev_idx < values.size() else -1


## Returns the resolved zero-based row index in the target table for a `ref` cell, or `-1` if empty.
func get_ref_row_at(row: int, col_idx: int) -> int:
	var st: _TableStore = _store
	if st == null or _pack == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return -1
	if st.col_types[col_idx] != TableSchema.ColumnType.REF:
		return -1
	var target_row: int = st.col_i32s[col_idx][row]
	if target_row < 0:
		return -1
	var target_name: String = st.schema.ref_target(col_idx)
	if not _pack.tables.has(target_name):
		return -1
	var target_store: _TableStore = _pack.tables[target_name] as _TableStore
	return target_row if target_row < target_store.row_count else -1


func get_value_at(row: int, col_idx: int) -> Variant:
	return _value_of_store(_pack, _store, row, col_idx)


# --- Convenience by-key accessors (`col` may be a `String` column name or `int` column index) -------------

func get_int(key: Variant, col: Variant, default_value: int = 0) -> int:
	var row: int = find_row(key)
	if row < 0:
		return default_value
	return get_int_at(row, _resolve_col(col), default_value)


func get_float(key: Variant, col: Variant, default_value: float = 0.0) -> float:
	var row: int = find_row(key)
	if row < 0:
		return default_value
	return get_float_at(row, _resolve_col(col), default_value)


func get_bool(key: Variant, col: Variant, default_value: bool = false) -> bool:
	var row: int = find_row(key)
	if row < 0:
		return default_value
	return get_bool_at(row, _resolve_col(col), default_value)


func get_string(key: Variant, col: Variant, default_value: String = "") -> String:
	var row: int = find_row(key)
	if row < 0:
		return default_value
	return get_string_at(row, _resolve_col(col), default_value)


func get_value(key: Variant, col: Variant, default_value: Variant = null) -> Variant:
	var row: int = find_row(key)
	if row < 0:
		return default_value
	var col_idx: int = _resolve_col(col)
	if col_idx < 0:
		return default_value
	var v: Variant = get_value_at(row, col_idx)
	return default_value if v == null else v


func get_row_at(row: int) -> Dictionary:
	return _row_dict_of_store(_pack, _store, row)


func get_row(key: Variant) -> Dictionary:
	var row: int = find_row(key)
	if row < 0:
		return {}
	return _row_dict_of_store(_pack, _store, row)


## Returns the target row index for a `ref` column on the row matching `key`, or `-1` if missing/empty.
func resolve_ref_row(key: Variant, col: Variant) -> int:
	var row: int = find_row(key)
	if row < 0:
		return -1
	return get_ref_row_at(row, _resolve_col(col))


## Returns the sibling `AaaTable` targeted by `ref` column `col`, or `null`.
func resolve_ref_table(col: Variant) -> AaaTable:
	var st: _TableStore = _store
	if st == null:
		return null
	var col_idx: int = _resolve_col(col)
	if col_idx < 0 or col_idx >= st.col_types.size() or st.col_types[col_idx] != TableSchema.ColumnType.REF:
		return null
	return get_table(st.schema.ref_target(col_idx))


## Follows a `ref` column on the row matching `key` and returns the target table's row Dictionary (or `{}`).
func resolve_ref(key: Variant, col: Variant) -> Dictionary:
	var st: _TableStore = _store
	if st == null or _pack == null:
		return {}
	var col_idx: int = _resolve_col(col)
	if col_idx < 0 or col_idx >= st.col_types.size() or st.col_types[col_idx] != TableSchema.ColumnType.REF:
		return {}
	var row: int = find_row(key)
	if row < 0:
		return {}
	var target_row: int = st.col_i32s[col_idx][row]
	if target_row < 0:
		return {}
	var target_name: String = st.schema.ref_target(col_idx)
	if not _pack.tables.has(target_name):
		return {}
	return _row_dict_of_store(_pack, _pack.tables[target_name] as _TableStore, target_row)


## Returns all keys in row order.
func keys() -> Array:
	var st: _TableStore = _store
	if st == null or st.row_count == 0:
		return []
	var out: Array = []
	out.resize(st.row_count)
	for r_idx: int in range(st.row_count):
		out[r_idx] = _key_of_store(st, r_idx)
	return out


## Diagnostic summary for inspection / debug overlays (called on demand only; zero idle cost).
func summary() -> Dictionary:
	if _pack == null or _store == null:
		return {"loaded": false}
	var per_table: Dictionary = {}
	for t_idx: int in range(_pack.table_order.size()):
		var tname: String = _pack.table_order[t_idx]
		var tst: _TableStore = _pack.tables[tname] as _TableStore
		per_table[tname] = {
			"rows": tst.row_count,
			"columns": tst.schema.column_count(),
			"key": tst.schema.key_column,
			"index_kind": tst.schema.index_kind,
		}
	return {
		"loaded": true,
		"path": _pack.path,
		"table": _table_name,
		"generation": _pack.generation,
		"sha256": _pack.sha256,
		"file_size": _pack.file_size,
		"last_load_ms": _pack.last_load_ms,
		"tables": per_table,
	}


# --- Internal parsing and helpers -------------------------------------------------------------------------

func _resolve_col(col: Variant) -> int:
	if typeof(col) == TYPE_INT:
		return int(col)
	if typeof(col) == TYPE_STRING and _store != null:
		return _store.schema.column_index(String(col))
	return -1


static func _read_blob_string(st: _TableStore, col_idx: int, row: int) -> String:
	var offsets: PackedInt32Array = st.col_str_offsets[col_idx]
	var blob: PackedByteArray = st.col_str_blobs[col_idx]
	var start: int = offsets[row]
	var stop: int = offsets[row + 1]
	if start < 0 or stop < start or stop > blob.size():
		return ""
	if start == stop:
		return ""
	return blob.slice(start, stop).get_string_from_utf8()


static func _value_of_store(pack: _TablePack, st: _TableStore, row: int, col_idx: int) -> Variant:
	if st == null or row < 0 or row >= st.row_count or col_idx < 0 or col_idx >= st.col_types.size():
		return null
	var ctype: int = st.col_types[col_idx]
	match ctype:
		TableSchema.ColumnType.INT:
			return st.col_ints[col_idx][row]
		TableSchema.ColumnType.FLOAT:
			return st.col_floats[col_idx][row]
		TableSchema.ColumnType.BOOL:
			return st.col_bools[col_idx][row] != 0
		TableSchema.ColumnType.STRING:
			if col_idx == st.key_index and st.key_delimited:
				return st.key_strings[row]
			return _read_blob_string(st, col_idx, row)
		TableSchema.ColumnType.ENUM:
			var ev_idx: int = st.col_i32s[col_idx][row]
			var values: PackedStringArray = st.schema._enum_view(col_idx)
			return "" if ev_idx < 0 or ev_idx >= values.size() else values[ev_idx]
		TableSchema.ColumnType.REF:
			var target_row: int = st.col_i32s[col_idx][row]
			if target_row < 0 or pack == null:
				return null
			var target_name: String = st.schema.ref_target(col_idx)
			if not pack.tables.has(target_name):
				return null
			var target_store: _TableStore = pack.tables[target_name] as _TableStore
			return _key_of_store(target_store, target_row)
	return null


static func _row_dict_of_store(pack: _TablePack, st: _TableStore, row: int) -> Dictionary:
	if st == null or row < 0 or row >= st.row_count:
		return {}
	var out: Dictionary = {}
	var names: PackedStringArray = st.schema.column_names()
	for c_idx: int in range(names.size()):
		out[names[c_idx]] = _value_of_store(pack, st, row, c_idx)
	return out


static func _key_of_store(st: _TableStore, row: int) -> Variant:
	if row < 0 or row >= st.row_count:
		return null
	if st.is_int_key:
		return st.col_ints[st.key_index][row]
	if st.key_delimited:
		return st.key_strings[row]
	return _read_blob_string(st, st.key_index, row)


static func _snapshot_live_handles(pack: _TablePack) -> Array[AaaTable]:
	var live: Array[AaaTable] = []
	var kept_refs: Array[WeakRef] = []
	for ref_idx: int in range(pack.handles.size()):
		var wr: WeakRef = pack.handles[ref_idx]
		var obj: Variant = wr.get_ref()
		if obj != null and obj is AaaTable and (obj as AaaTable)._pack == pack:
			live.append(obj as AaaTable)
			kept_refs.append(wr)
	pack.handles = kept_refs
	return live


static func _parse_pack_file(path: String) -> Dictionary:
	if path.is_empty():
		return _err("bad_path", "table path is empty")
	if not FileAccess.file_exists(path):
		return _err("not_found", "table file does not exist: %s" % path)
	var t0: int = Time.get_ticks_usec()
	var mtime: int = FileAccess.get_modified_time(path)
	var f: FileAccess = FileAccess.open(path, FileAccess.READ)
	if f == null:
		return _err("io_error", "cannot open table file: %s" % path)
	var raw_len: int = f.get_length()
	if raw_len == 0:
		f.close()
		return _err("truncated", "table file is empty: %s" % path)
	if raw_len < TableSchema.PREAMBLE_SIZE + TableSchema.SHA256_SIZE:
		f.close()
		return _err("truncated", "table file too short (%d bytes)" % raw_len)
	if raw_len > TableSchema.MAX_PACK_BYTES:
		f.close()
		return _err("limit_exceeded", "table file %d bytes exceeds cap %d" % [raw_len, TableSchema.MAX_PACK_BYTES])

	# Validate the 24-byte preamble before allocating the full file buffer.
	var preamble: PackedByteArray = f.get_buffer(TableSchema.PREAMBLE_SIZE)
	if preamble.size() != TableSchema.PREAMBLE_SIZE:
		f.close()
		return _err("truncated", "failed to read preamble from %s" % path)
	if preamble.slice(0, 4).get_string_from_ascii() != TableSchema.MAGIC:
		f.close()
		return _err("bad_magic", "not an ATAB table file (bad magic)")
	var version: int = preamble.decode_u32(4)
	var flags: int = preamble.decode_u32(8)
	var table_count: int = preamble.decode_u32(12)
	var schema_len: int = preamble.decode_u32(16)
	var reserved: int = preamble.decode_u32(20)
	if version != TableSchema.VERSION:
		f.close()
		return _err("unsupported_version", "unsupported ATAB version %d" % version)
	if flags != 0 or reserved != 0:
		f.close()
		return _err("unsupported_flags", "unsupported header flags %d / reserved %d" % [flags, reserved])
	if table_count > TableSchema.MAX_TABLES:
		f.close()
		return _err("limit_exceeded", "table_count %d exceeds cap %d" % [table_count, TableSchema.MAX_TABLES])
	if schema_len > TableSchema.MAX_SCHEMA_BYTES:
		f.close()
		return _err("limit_exceeded", "schema_len %d exceeds cap %d" % [schema_len, TableSchema.MAX_SCHEMA_BYTES])

	var body_len: int = raw_len - TableSchema.SHA256_SIZE
	if TableSchema.PREAMBLE_SIZE + schema_len > body_len:
		f.close()
		return _err("truncated", "truncated inside schema block")

	# Single-copy read: body and 32-byte trailer read directly without duplicating the full file in RAM.
	f.seek(0)
	var body_bytes: PackedByteArray = f.get_buffer(body_len)
	var expected_sha: PackedByteArray = f.get_buffer(TableSchema.SHA256_SIZE)
	f.close()
	if body_bytes.size() != body_len or expected_sha.size() != TableSchema.SHA256_SIZE:
		return _err("truncated", "short read on %s" % path)

	var actual_sha: PackedByteArray = _sha256_bytes(body_bytes)
	if actual_sha != expected_sha:
		return _err("checksum_mismatch", "SHA-256 verification failed for %s" % path)

	var schema_text: String = body_bytes.slice(TableSchema.PREAMBLE_SIZE, TableSchema.PREAMBLE_SIZE + schema_len).get_string_from_utf8()
	var json := JSON.new()
	if json.parse(schema_text) != OK or typeof(json.data) != TYPE_DICTIONARY:
		return _err("invalid_schema", "corrupt schema JSON in %s" % path)
	var schema_root: Dictionary = json.data as Dictionary
	var tables_v: Variant = schema_root.get("tables", null)
	if typeof(tables_v) != TYPE_ARRAY:
		return _err("invalid_schema", "schema JSON missing 'tables' array")
	var tables_meta: Array = tables_v as Array
	if tables_meta.size() != table_count:
		return _err("invalid_schema", "schema table count %d != header %d" % [tables_meta.size(), table_count])

	var pos: int = TableSchema.PREAMBLE_SIZE + schema_len
	var parsed_tables: Dictionary = {}
	var order: PackedStringArray = PackedStringArray()
	var delim_str: String = String.chr(TableSchema.KEY_DELIM_BYTE)

	for t_idx: int in range(table_count):
		var meta_v: Variant = tables_meta[t_idx]
		if typeof(meta_v) != TYPE_DICTIONARY:
			return _err("invalid_schema", "table #%d schema entry is not an object" % t_idx)
		var sch_res: Dictionary = TableSchema.from_dict(meta_v as Dictionary)
		if not sch_res["ok"]:
			return sch_res
		var sch: TableSchema = sch_res["schema"] as TableSchema
		if parsed_tables.has(sch.table_name):
			return _err("duplicate_table", "duplicate table '%s' in pack" % sch.table_name)

		var store := _TableStore.new()
		store.schema = sch
		store.row_count = sch.row_count
		store.key_index = sch.key_index
		store.is_int_key = sch.index_kind == "int_sorted"
		store.key_delimited = sch.key_delimited

		var n: int = sch.row_count
		if store.is_int_key:
			var k_bytes: int = n * 8
			var r_bytes: int = n * 4
			if pos + k_bytes + r_bytes > body_len:
				return _err("truncated", "table '%s': truncated int key index" % sch.table_name)
			if n > 0:
				store.sorted_int_keys = body_bytes.slice(pos, pos + k_bytes).to_int64_array()
				pos += k_bytes
				store.sorted_int_rows = body_bytes.slice(pos, pos + r_bytes).to_int32_array()
				pos += r_bytes
		else:
			var cap: int = sch.hash_capacity
			store.hash_cap = cap
			store.hash_mask = cap - 1 if cap > 0 else 0
			var h_bytes: int = cap * 4
			if pos + h_bytes * 2 > body_len:
				return _err("truncated", "table '%s': truncated string hash index" % sch.table_name)
			if cap > 0:
				store.hash_rows = body_bytes.slice(pos, pos + h_bytes).to_int32_array()
				pos += h_bytes
				store.hash_vals = body_bytes.slice(pos, pos + h_bytes).to_int32_array()
				pos += h_bytes

		var col_count: int = sch.column_count()
		store.col_types.resize(col_count)
		store.col_ints.resize(col_count)
		store.col_floats.resize(col_count)
		store.col_bools.resize(col_count)
		store.col_i32s.resize(col_count)
		store.col_str_offsets.resize(col_count)
		store.col_str_blobs.resize(col_count)

		for c_idx: int in range(col_count):
			var ctype: int = sch.column_type(c_idx)
			store.col_types[c_idx] = ctype
			match ctype:
				TableSchema.ColumnType.INT:
					var need_i: int = n * 8
					if pos + need_i > body_len:
						return _err("truncated", "table '%s': truncated int column #%d" % [sch.table_name, c_idx])
					store.col_ints[c_idx] = PackedInt64Array() if n == 0 else body_bytes.slice(pos, pos + need_i).to_int64_array()
					pos += need_i
				TableSchema.ColumnType.FLOAT:
					var need_f: int = n * 8
					if pos + need_f > body_len:
						return _err("truncated", "table '%s': truncated float column #%d" % [sch.table_name, c_idx])
					var f_arr: PackedFloat64Array = PackedFloat64Array() if n == 0 else body_bytes.slice(pos, pos + need_f).to_float64_array()
					pos += need_f
					for f_val: float in f_arr:
						if not is_finite(f_val):
							return _err("non_finite", "table '%s': non-finite float in column #%d" % [sch.table_name, c_idx])
					store.col_floats[c_idx] = f_arr
				TableSchema.ColumnType.BOOL:
					if pos + n > body_len:
						return _err("truncated", "table '%s': truncated bool column #%d" % [sch.table_name, c_idx])
					store.col_bools[c_idx] = PackedByteArray() if n == 0 else body_bytes.slice(pos, pos + n)
					pos += n
				TableSchema.ColumnType.ENUM, TableSchema.ColumnType.REF:
					var need_e: int = n * 4
					if pos + need_e > body_len:
						return _err("truncated", "table '%s': truncated i32 column #%d" % [sch.table_name, c_idx])
					var i32_arr: PackedInt32Array = PackedInt32Array() if n == 0 else body_bytes.slice(pos, pos + need_e).to_int32_array()
					pos += need_e
					if ctype == TableSchema.ColumnType.ENUM:
						var ev_limit: int = sch.enum_values(c_idx).size()
						for ev_val: int in i32_arr:
							if ev_val < -1 or ev_val >= ev_limit:
								return _err("corrupt_column", "table '%s': enum index %d out of range in column #%d" % [sch.table_name, ev_val, c_idx])
					store.col_i32s[c_idx] = i32_arr
				TableSchema.ColumnType.STRING:
					if pos + 4 > body_len:
						return _err("truncated", "table '%s': truncated string header #%d" % [sch.table_name, c_idx])
					var blob_len: int = body_bytes.decode_u32(pos)
					pos += 4
					if blob_len > TableSchema.MAX_BLOB_BYTES:
						return _err("limit_exceeded", "table '%s': string blob %d exceeds cap" % [sch.table_name, blob_len])
					if c_idx == sch.key_index and sch.key_delimited:
						if pos + blob_len > body_len:
							return _err("truncated", "table '%s': truncated key blob" % sch.table_name)
						if n == 0:
							if blob_len != 0:
								return _err("corrupt_column", "table '%s': empty key column has non-zero blob" % sch.table_name)
							store.key_strings = PackedStringArray()
						else:
							var k_blob: PackedByteArray = body_bytes.slice(pos, pos + blob_len)
							store.key_strings = k_blob.get_string_from_utf8().split(delim_str, true)
							if store.key_strings.size() != n:
								return _err("corrupt_column", "table '%s': key count %d != row_count %d" % [sch.table_name, store.key_strings.size(), n])
						pos += blob_len
					else:
						var off_bytes: int = (n + 1) * 4
						if pos + off_bytes + blob_len > body_len:
							return _err("truncated", "table '%s': truncated string column #%d" % [sch.table_name, c_idx])
						var offsets: PackedInt32Array = body_bytes.slice(pos, pos + off_bytes).to_int32_array()
						pos += off_bytes
						if offsets.size() != n + 1 or offsets[0] != 0 or offsets[n] != blob_len:
							return _err("corrupt_column", "table '%s': corrupt string offsets in column #%d" % [sch.table_name, c_idx])
						for off_idx: int in range(n):
							if offsets[off_idx] > offsets[off_idx + 1]:
								return _err("corrupt_column", "table '%s': decreasing offsets in column #%d" % [sch.table_name, c_idx])
						store.col_str_offsets[c_idx] = offsets
						store.col_str_blobs[c_idx] = PackedByteArray() if blob_len == 0 else body_bytes.slice(pos, pos + blob_len)
						pos += blob_len

		# Binary search requires a strictly sorted index pointing at its own key column.
		if store.is_int_key:
			var ids: PackedInt64Array = store.col_ints[store.key_index]
			var keys_by_id: PackedInt64Array = store.sorted_int_keys
			var rows_by_id: PackedInt32Array = store.sorted_int_rows
			for key_pos: int in range(n):
				var key_row: int = rows_by_id[key_pos]
				if key_row < 0 or key_row >= n or ids[key_row] != keys_by_id[key_pos]:
					return _err("corrupt_column", "table '%s': mismatched integer index" % sch.table_name)
				if key_pos > 0 and keys_by_id[key_pos - 1] >= keys_by_id[key_pos]:
					return _err("corrupt_column", "table '%s': unsorted integer keys" % sch.table_name)

		parsed_tables[sch.table_name] = store
		order.append(sch.table_name)

	if pos != body_len:
		return _err("trailing_data", "unexpected %d trailing bytes in %s" % [body_len - pos, path])

	# Verify every ref column's target table exists in the pack and every target row index is in bounds.
	for check_idx: int in range(order.size()):
		var chk_store: _TableStore = parsed_tables[order[check_idx]] as _TableStore
		for col_chk: int in range(chk_store.schema.column_count()):
			if chk_store.col_types[col_chk] == TableSchema.ColumnType.REF:
				var tgt: String = chk_store.schema.ref_target(col_chk)
				if not parsed_tables.has(tgt):
					return _err("invalid_schema", "table '%s': ref target '%s' missing from pack" % [chk_store.schema.table_name, tgt])
				var tgt_rows: int = (parsed_tables[tgt] as _TableStore).row_count
				var ref_arr: PackedInt32Array = chk_store.col_i32s[col_chk]
				for ref_val: int in ref_arr:
					if ref_val < -1 or ref_val >= tgt_rows:
						return _err("corrupt_column", "table '%s': ref index %d out of range for '%s'" % [chk_store.schema.table_name, ref_val, tgt])

	var load_ms: float = snappedf((Time.get_ticks_usec() - t0) / 1000.0, 0.01)
	return {
		"ok": true,
		"tables": parsed_tables,
		"order": order,
		"sha256": actual_sha.hex_encode(),
		"mtime": mtime,
		"file_size": raw_len,
		"load_ms": load_ms,
	}


static func _sha256_bytes(bytes: PackedByteArray) -> PackedByteArray:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	if not bytes.is_empty():
		ctx.update(bytes)
	return ctx.finish()


static func _err(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "error": message}
