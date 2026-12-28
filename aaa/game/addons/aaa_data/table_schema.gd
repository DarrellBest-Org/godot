class_name AaaTableSchema
extends RefCounted
## Schema and binary-format constants for compiled game data tables (`*.aaatab`).
##
## Shared between the binary table reader (`table.gd`) and callers inspecting column names, types,
## enum sets, foreign-key targets and numeric bounds. Costs nothing when unused (plain `RefCounted`).

const MAGIC := "ATAB"
const VERSION := 1
const PREAMBLE_SIZE := 24
const SHA256_SIZE := 32
const KEY_DELIM_BYTE := 31

const MAX_TABLES := 256
const MAX_COLUMNS := 512
const MAX_ROWS := 10000000
const MAX_HASH_CAPACITY := 33554432
const MAX_SCHEMA_BYTES := 4194304  # 4 MiB
const MAX_BLOB_BYTES := 268435456  # 256 MiB
const MAX_PACK_BYTES := 536870912  # 512 MiB

enum ColumnType {
	UNKNOWN = 0,
	INT = 1,
	FLOAT = 2,
	BOOL = 3,
	STRING = 4,
	ENUM = 5,
	REF = 6,
}

const _TYPE_BY_NAME := {
	"int": ColumnType.INT,
	"float": ColumnType.FLOAT,
	"bool": ColumnType.BOOL,
	"string": ColumnType.STRING,
	"enum": ColumnType.ENUM,
	"ref": ColumnType.REF,
}

const _NAME_BY_TYPE := {
	ColumnType.INT: "int",
	ColumnType.FLOAT: "float",
	ColumnType.BOOL: "bool",
	ColumnType.STRING: "string",
	ColumnType.ENUM: "enum",
	ColumnType.REF: "ref",
}

## Table name in the pack.
var table_name: String = ""
## Name of the unique key column (`int` or `string`).
var key_column: String = ""
## Zero-based index of the key column.
var key_index: int = -1
## Number of rows stored in the binary table.
var row_count: int = 0
## Key index layout: `"str_hash"` or `"int_sorted"`.
var index_kind: String = ""
## Open-addressing hash slot count (power of 2 for non-empty `"str_hash"`, else 0).
var hash_capacity: int = 0
## Whether the string key column is stored delimited by byte `0x1F` for bulk C++ splitting.
var key_delimited: bool = false

var _col_names: PackedStringArray = PackedStringArray()
var _col_types: PackedInt32Array = PackedInt32Array()
var _col_required: PackedByteArray = PackedByteArray()
var _col_specs: Array[Dictionary] = []
var _col_enums: Array[PackedStringArray] = []
var _col_targets: PackedStringArray = PackedStringArray()
var _name_to_index: Dictionary = {}


static func parse_type(name: String) -> int:
	if _TYPE_BY_NAME.has(name):
		return int(_TYPE_BY_NAME[name])
	return ColumnType.UNKNOWN


static func type_name_of(col_type: int) -> String:
	if _NAME_BY_TYPE.has(col_type):
		return String(_NAME_BY_TYPE[col_type])
	return "unknown"


static func is_power_of_two(n: int) -> bool:
	return n > 0 and (n & (n - 1)) == 0


## Validates and constructs an `AaaTableSchema` from a decoded JSON Dictionary.
## Returns `{"ok": true, "schema": AaaTableSchema}` or `{"ok": false, "code": String, "error": String}`.
static func from_dict(raw: Dictionary) -> Dictionary:
	var name_v: Variant = raw.get("name", null)
	if typeof(name_v) != TYPE_STRING or String(name_v).is_empty():
		return _err("invalid_schema", "table schema needs a non-empty string 'name'")
	var t_name: String = String(name_v)

	var key_v: Variant = raw.get("key", null)
	if typeof(key_v) != TYPE_STRING or String(key_v).is_empty():
		return _err("invalid_schema", "table '%s': missing key column name" % t_name)
	var k_name: String = String(key_v)

	var ki_v: Variant = raw.get("key_index", -1)
	if not _is_int_json(ki_v):
		return _err("invalid_schema", "table '%s': key_index must be an int" % t_name)
	var k_idx: int = int(ki_v)

	var rc_v: Variant = raw.get("row_count", 0)
	if not _is_int_json(rc_v):
		return _err("invalid_schema", "table '%s': row_count must be an int" % t_name)
	var r_count: int = int(rc_v)
	if r_count < 0 or r_count > MAX_ROWS:
		return _err("limit_exceeded", "table '%s': row_count %d out of bounds" % [t_name, r_count])

	var ik_v: Variant = raw.get("index_kind", "")
	if typeof(ik_v) != TYPE_STRING:
		return _err("invalid_schema", "table '%s': index_kind must be a string" % t_name)
	var idx_kind: String = String(ik_v)
	if idx_kind != "str_hash" and idx_kind != "int_sorted":
		return _err("invalid_schema", "table '%s': unsupported index_kind '%s'" % [t_name, idx_kind])

	var hc_v: Variant = raw.get("hash_capacity", 0)
	if not _is_int_json(hc_v):
		return _err("invalid_schema", "table '%s': hash_capacity must be an int" % t_name)
	var h_cap: int = int(hc_v)
	if idx_kind == "int_sorted":
		if h_cap != 0:
			return _err("invalid_schema", "table '%s': int_sorted table must have hash_capacity 0" % t_name)
	else:
		if r_count == 0:
			if h_cap != 0:
				return _err("invalid_schema", "table '%s': empty str_hash table must have hash_capacity 0" % t_name)
		else:
			if h_cap < r_count or h_cap > MAX_HASH_CAPACITY or not is_power_of_two(h_cap):
				return _err("limit_exceeded", "table '%s': invalid hash_capacity %d" % [t_name, h_cap])

	var kd_v: Variant = raw.get("key_delimited", false)
	if typeof(kd_v) != TYPE_BOOL:
		return _err("invalid_schema", "table '%s': key_delimited must be bool" % t_name)
	var k_delim: bool = bool(kd_v)

	var cols_v: Variant = raw.get("columns", null)
	if typeof(cols_v) != TYPE_ARRAY:
		return _err("invalid_schema", "table '%s': missing columns array" % t_name)
	var cols_arr: Array = cols_v as Array
	if cols_arr.is_empty() or cols_arr.size() > MAX_COLUMNS:
		return _err("limit_exceeded", "table '%s': column count %d out of bounds" % [t_name, cols_arr.size()])

	var schema := AaaTableSchema.new()
	schema.table_name = t_name
	schema.key_column = k_name
	schema.key_index = k_idx
	schema.row_count = r_count
	schema.index_kind = idx_kind
	schema.hash_capacity = h_cap
	schema.key_delimited = k_delim

	for col_idx: int in range(cols_arr.size()):
		var c_entry: Variant = cols_arr[col_idx]
		if typeof(c_entry) != TYPE_DICTIONARY:
			return _err("invalid_schema", "table '%s': column #%d must be an object" % [t_name, col_idx])
		var c_dict: Dictionary = c_entry as Dictionary
		var cn_v: Variant = c_dict.get("name", null)
		var ct_v: Variant = c_dict.get("type", null)
		if typeof(cn_v) != TYPE_STRING or String(cn_v).is_empty():
			return _err("invalid_schema", "table '%s': column #%d missing name" % [t_name, col_idx])
		var c_name: String = String(cn_v)
		if schema._name_to_index.has(c_name):
			return _err("invalid_schema", "table '%s': duplicate column '%s'" % [t_name, c_name])
		if typeof(ct_v) != TYPE_STRING:
			return _err("invalid_schema", "table '%s': column '%s' missing type" % [t_name, c_name])
		var c_type: int = parse_type(String(ct_v))
		if c_type == ColumnType.UNKNOWN:
			return _err("invalid_schema", "table '%s': column '%s' has unknown type '%s'" % [t_name, c_name, String(ct_v)])

		var req_v: Variant = c_dict.get("required", true)
		if typeof(req_v) != TYPE_BOOL:
			return _err("invalid_schema", "table '%s': column '%s' required must be bool" % [t_name, c_name])

		var enum_vals: PackedStringArray = PackedStringArray()
		if c_type == ColumnType.ENUM:
			var ev_v: Variant = c_dict.get("values", null)
			if typeof(ev_v) != TYPE_ARRAY or (ev_v as Array).is_empty():
				return _err("invalid_schema", "table '%s': enum column '%s' needs non-empty values" % [t_name, c_name])
			var ev_arr: Array = ev_v as Array
			for ev_idx: int in range(ev_arr.size()):
				if typeof(ev_arr[ev_idx]) != TYPE_STRING or String(ev_arr[ev_idx]).is_empty():
					return _err("invalid_schema", "table '%s': enum column '%s' has invalid value" % [t_name, c_name])
				enum_vals.append(String(ev_arr[ev_idx]))

		var target_name: String = ""
		if c_type == ColumnType.REF:
			var tgt_v: Variant = c_dict.get("target", null)
			if typeof(tgt_v) != TYPE_STRING or String(tgt_v).is_empty():
				return _err("invalid_schema", "table '%s': ref column '%s' needs target table" % [t_name, c_name])
			target_name = String(tgt_v)

		schema._name_to_index[c_name] = col_idx
		schema._col_names.append(c_name)
		schema._col_types.append(c_type)
		schema._col_required.append(1 if bool(req_v) else 0)
		schema._col_specs.append(c_dict.duplicate(true))
		schema._col_enums.append(enum_vals)
		schema._col_targets.append(target_name)

	if k_idx < 0 or k_idx >= schema._col_names.size() or schema._col_names[k_idx] != k_name:
		return _err("invalid_schema", "table '%s': key_index %d does not match key '%s'" % [t_name, k_idx, k_name])
	var k_type: int = schema._col_types[k_idx]
	if idx_kind == "int_sorted" and k_type != ColumnType.INT:
		return _err("invalid_schema", "table '%s': int_sorted requires an int key column" % t_name)
	if idx_kind == "str_hash" and k_type != ColumnType.STRING:
		return _err("invalid_schema", "table '%s': str_hash requires a string key column" % t_name)

	return {"ok": true, "schema": schema}


func column_count() -> int:
	return _col_names.size()


func column_names() -> PackedStringArray:
	return _col_names.duplicate()


func has_column(col_name: String) -> bool:
	return _name_to_index.has(col_name)


func column_index(col_name: String) -> int:
	if _name_to_index.has(col_name):
		return int(_name_to_index[col_name])
	return -1


func column_type(col_idx: int) -> int:
	if col_idx < 0 or col_idx >= _col_types.size():
		return ColumnType.UNKNOWN
	return _col_types[col_idx]


func column_type_name(col_idx: int) -> String:
	return type_name_of(column_type(col_idx))


func is_required(col_idx: int) -> bool:
	if col_idx < 0 or col_idx >= _col_required.size():
		return false
	return _col_required[col_idx] != 0


func column_spec(col_idx: int) -> Dictionary:
	if col_idx < 0 or col_idx >= _col_specs.size():
		return {}
	return _col_specs[col_idx].duplicate(true)


func enum_values(col_idx: int) -> PackedStringArray:
	return _enum_view(col_idx).duplicate()


# Internal read-only access avoids allocating a copy for every cell read.
func _enum_view(col_idx: int) -> PackedStringArray:
	if col_idx < 0 or col_idx >= _col_enums.size():
		return PackedStringArray()
	return _col_enums[col_idx]


func ref_target(col_idx: int) -> String:
	if col_idx < 0 or col_idx >= _col_targets.size():
		return ""
	return _col_targets[col_idx]


func to_dict() -> Dictionary:
	var cols: Array[Dictionary] = []
	for col_idx: int in range(_col_specs.size()):
		cols.append(_col_specs[col_idx].duplicate(true))
	return {
		"name": table_name,
		"key": key_column,
		"key_index": key_index,
		"row_count": row_count,
		"index_kind": index_kind,
		"hash_capacity": hash_capacity,
		"key_delimited": key_delimited,
		"columns": cols,
	}


static func _is_int_json(v: Variant) -> bool:
	var t: int = typeof(v)
	if t == TYPE_INT:
		return true
	if t == TYPE_FLOAT:
		var f: float = float(v)
		return is_finite(f) and f == floor(f)
	return false


static func _err(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "error": message}
