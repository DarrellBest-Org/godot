"""Game data tables: schema validation, CSV/JSON loading, and compact ``ATAB`` binary compilation.

Authors keep game data in spreadsheets (CSV, RFC 4180) or JSON files, described by a manifest JSON.
``check_tables()`` validates types, ranges, enums, duplicate keys, finiteness and cross-table ``ref``
links, naming every error by ``(file, table, row, column, code, message)``.
``build_tables()`` writes one deterministic, columnar ``.aaatab`` binary pack with a pre-built key index
and trailing SHA-256 checksum for fast loading and sub-microsecond lookups in ``addons/aaa_data/table.gd``.

Binary layout (``ATAB`` v1, all integers little-endian):

- 24-byte preamble: ``"ATAB"`` (4 B), ``version`` (u32 = 1), ``flags`` (u32 = 0),
  ``table_count`` (u32), ``schema_len`` (u32), ``reserved`` (u32 = 0).
- ``schema_len`` bytes: canonical UTF-8 JSON (sorted keys) listing every table's schema, row count and
  index layout (``"str_hash"`` or ``"int_sorted"``).
- Per table (in schema order):
  - Key index:
    - ``int_sorted``: ``N`` int64 sorted keys, then ``N`` int32 row indices.
    - ``str_hash``: ``cap`` int32 row indices (``-1`` = empty), then ``cap`` int32 31-bit DJB2 hashes
      matching Godot's ``String.hash() & 0x7FFFFFFF``.
  - Columns (in schema column order):
    - ``int``: ``N`` int64 values.
    - ``float``: ``N`` finite IEEE-754 float64 values.
    - ``bool``: ``N`` uint8 bytes (0 or 1).
    - ``enum``: ``N`` int32 indices into ``values`` (``-1`` if optional and empty).
    - ``ref``: ``N`` int32 resolved row indices in the target table (``-1`` if optional and empty).
    - ``string``:
      - Delimited key column (``key_delimited = true``): ``u32 blob_len`` + UTF-8 keys joined by ``0x1F``.
      - Otherwise: ``u32 blob_len`` + ``(N + 1)`` int32 byte offsets + ``blob_len`` UTF-8 bytes.
- 32-byte trailer: SHA-256 of every byte preceding the trailer.
"""

from __future__ import annotations

import csv
import hashlib
import json
import math
import struct
import tempfile
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from aaa_platform.errors import AaaError

MAGIC = b"ATAB"
VERSION = 1
PREAMBLE_STRUCT = struct.Struct("<4sIIIII")
PREAMBLE_SIZE = PREAMBLE_STRUCT.size  # 24 bytes
SHA256_SIZE = 32
KEY_DELIM = "\x1f"

VALID_TYPES = frozenset({"int", "float", "bool", "string", "enum", "ref"})
KEY_TYPES = frozenset({"int", "string"})

INT64_MIN = -(1 << 63)
INT64_MAX = (1 << 63) - 1
MAX_TABLES = 256
MAX_COLUMNS = 512
MAX_ROWS = 10_000_000
MAX_SCHEMA_BYTES = 4_194_304  # 4 MiB, matches AaaTableSchema.MAX_SCHEMA_BYTES
MAX_BLOB_BYTES = 268_435_456  # 256 MiB, matches AaaTableSchema.MAX_BLOB_BYTES
MAX_PACK_BYTES = 536_870_912  # 512 MiB, matches AaaTableSchema.MAX_PACK_BYTES
MAX_ERRORS = 500

_CSV_TRUE = frozenset({"true", "1", "yes"})
_CSV_FALSE = frozenset({"false", "0", "no"})


@dataclass(frozen=True)
class ColumnSpec:
    name: str
    col_type: str
    required: bool = True
    min_value: int | float | None = None
    max_value: int | float | None = None
    min_length: int | None = None
    max_length: int | None = None
    values: tuple[str, ...] = ()
    target: str = ""
    default: Any = None
    has_default: bool = False

    def to_binary_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {"name": self.name, "type": self.col_type, "required": self.required}
        if self.min_value is not None:
            out["min"] = self.min_value
        if self.max_value is not None:
            out["max"] = self.max_value
        if self.min_length is not None:
            out["min_length"] = self.min_length
        if self.max_length is not None:
            out["max_length"] = self.max_length
        if self.col_type == "enum":
            out["values"] = list(self.values)
        if self.col_type == "ref":
            out["target"] = self.target
        return out


@dataclass(frozen=True)
class TableSpec:
    name: str
    source: Path
    source_label: str
    fmt: str  # "csv" or "json"
    key: str
    key_index: int
    columns: tuple[ColumnSpec, ...]

    @property
    def key_column(self) -> ColumnSpec:
        return self.columns[self.key_index]


@dataclass(frozen=True)
class TableError:
    file: str
    table: str
    row: int
    column: str
    code: str
    message: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "file": self.file,
            "table": self.table,
            "row": self.row,
            "column": self.column,
            "code": self.code,
            "message": self.message,
        }


@dataclass(frozen=True)
class ParsedTable:
    spec: TableSpec
    row_count: int
    columns: dict[str, list[Any]]
    key_to_row: dict[Any, int]
    row_numbers: list[int]


@dataclass(frozen=True)
class LoadedTable:
    name: str
    key: str
    key_index: int
    row_count: int
    columns: tuple[dict[str, Any], ...]
    data: dict[str, list[Any]]
    index_kind: str
    hash_capacity: int
    key_delimited: bool

    def row(self, index: int) -> dict[str, Any]:
        return {col["name"]: self.data[col["name"]][index] for col in self.columns}


@dataclass(frozen=True)
class LoadedPack:
    version: int
    sha256: str
    tables: dict[str, LoadedTable]
    order: tuple[str, ...]


def godot_string_hash31(text: str) -> int:
    """31-bit DJB2 hash over Unicode code points matching Godot 4.7 ``String.hash() & 0x7FFFFFFF``."""
    h = 5381
    for ch in text:
        code = ord(ch)
        if code == 0:
            break
        h = ((h << 5) + h + code) & 0xFFFFFFFF
    return h & 0x7FFFFFFF


def _next_pow2(value: int) -> int:
    cap = 8
    while cap < value:
        cap <<= 1
    return cap


def _reject_json_constant(token: str) -> Any:
    raise ValueError(f"non-finite JSON number {token!r}")


def _is_valid_utf8_str(text: str) -> bool:
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        return False
    return True


def _safe_finite_float(value: Any) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        num = float(value)
    except OverflowError:
        return None
    return num if math.isfinite(num) else None


def _parse_manifest(manifest_path: Path, readable: Callable[[Path], Path] | None = None) -> list[TableSpec]:
    try:
        is_file = manifest_path.is_file()
    except ValueError as exc:
        raise AaaError("bad_path", f"Invalid manifest path {manifest_path}: {exc}.") from None
    if not is_file:
        raise AaaError("bad_path", f"Table manifest not found: {manifest_path}.")
    try:
        raw = json.loads(manifest_path.read_text(encoding="utf-8"), parse_constant=_reject_json_constant)
    except (OSError, ValueError) as exc:
        raise AaaError("bad_manifest", f"Cannot read table manifest {manifest_path}: {exc}.") from None
    if not isinstance(raw, dict) or not isinstance(raw.get("tables"), list) or not raw["tables"]:
        raise AaaError(
            "bad_manifest", f"Manifest {manifest_path} must be a JSON object with a non-empty 'tables' list."
        )
    entries = raw["tables"]
    if len(entries) > MAX_TABLES:
        raise AaaError("bad_manifest", f"Manifest {manifest_path} has {len(entries)} tables (max {MAX_TABLES}).")

    seen_names: set[str] = set()
    specs: list[TableSpec] = []
    for idx, entry in enumerate(entries):
        if not isinstance(entry, dict):
            raise AaaError("bad_manifest", f"Manifest table entry #{idx} must be an object.")
        name = entry.get("name")
        if not isinstance(name, str) or not name or "\x00" in name or not _is_valid_utf8_str(name):
            raise AaaError("bad_manifest", f"Manifest table entry #{idx} needs a non-empty valid UTF-8 string 'name'.")
        if name in seen_names:
            raise AaaError("bad_manifest", f"Duplicate table name {name!r} in manifest.")
        seen_names.add(name)

        src_raw = entry.get("source")
        if not isinstance(src_raw, str) or not src_raw or "\x00" in src_raw or not _is_valid_utf8_str(src_raw):
            raise AaaError("bad_manifest", f"Table {name!r} needs a non-empty valid UTF-8 'source' path without NUL.")
        src_path = Path(src_raw)
        if not src_path.is_absolute():
            src_path = manifest_path.parent / src_path
        src_path = readable(src_path) if readable is not None else src_path.resolve()

        fmt_raw = entry.get("format")
        if fmt_raw is None:
            ext = src_path.suffix.lower()
            if ext == ".csv":
                fmt = "csv"
            elif ext == ".json":
                fmt = "json"
            else:
                raise AaaError("bad_manifest", f"Table {name!r}: cannot infer format from {src_raw!r}; set 'format'.")
        elif fmt_raw in ("csv", "json"):
            fmt = str(fmt_raw)
        else:
            raise AaaError("bad_manifest", f"Table {name!r}: unsupported format {fmt_raw!r} (expected csv or json).")

        cols_raw = entry.get("columns")
        if not isinstance(cols_raw, list) or not cols_raw or len(cols_raw) > MAX_COLUMNS:
            raise AaaError("bad_manifest", f"Table {name!r} must define 1..{MAX_COLUMNS} columns.")
        columns = tuple(_parse_column(name, c) for c in cols_raw)
        col_names = [c.name for c in columns]
        if len(set(col_names)) != len(col_names):
            raise AaaError("bad_manifest", f"Table {name!r} has duplicate column names.")

        key_name = entry.get("key")
        if not isinstance(key_name, str) or key_name not in col_names:
            raise AaaError("bad_manifest", f"Table {name!r}: 'key' must name one of its columns.")
        key_index = col_names.index(key_name)
        key_col = columns[key_index]
        if key_col.col_type not in KEY_TYPES:
            raise AaaError("bad_manifest", f"Table {name!r}: key column {key_name!r} must be 'string' or 'int'.")
        if not key_col.required:
            raise AaaError("bad_manifest", f"Table {name!r}: key column {key_name!r} must be required.")

        specs.append(TableSpec(name, src_path, src_raw, fmt, key_name, key_index, columns))

    # Validate ref targets exist in the manifest.
    table_map = {s.name: s for s in specs}
    for spec in specs:
        for col in spec.columns:
            if col.col_type == "ref" and col.target not in table_map:
                raise AaaError(
                    "bad_manifest",
                    f"Table {spec.name!r}, column {col.name!r}: ref target table {col.target!r} is not in manifest.",
                )

    specs.sort(key=lambda s: s.name)
    return specs


def _parse_column(table_name: str, raw: Any) -> ColumnSpec:
    if not isinstance(raw, dict):
        raise AaaError("bad_manifest", f"Table {table_name!r}: column entry must be an object.")
    name = raw.get("name")
    col_type = raw.get("type")
    if not isinstance(name, str) or not name or "\x00" in name or not _is_valid_utf8_str(name):
        raise AaaError("bad_manifest", f"Table {table_name!r}: column needs a non-empty valid UTF-8 string 'name'.")
    if not isinstance(col_type, str) or col_type not in VALID_TYPES:
        raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: unknown type {col_type!r}.")

    required = raw.get("required", True)
    if not isinstance(required, bool):
        raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: 'required' must be bool.")

    min_v = raw.get("min")
    max_v = raw.get("max")
    min_f: float | None = None
    max_f: float | None = None
    if min_v is not None:
        min_f = _safe_finite_float(min_v)
        if min_f is None:
            raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: 'min' must be a finite number.")
        if col_type not in ("int", "float"):
            raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: 'min' only applies to int/float.")
    if max_v is not None:
        max_f = _safe_finite_float(max_v)
        if max_f is None:
            raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: 'max' must be a finite number.")
        if col_type not in ("int", "float"):
            raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: 'max' only applies to int/float.")
    if min_f is not None and max_f is not None and min_f > max_f:
        raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: min ({min_v}) > max ({max_v}).")

    min_len = raw.get("min_length")
    max_len = raw.get("max_length")
    if min_len is not None and (isinstance(min_len, bool) or not isinstance(min_len, int) or min_len < 0):
        raise AaaError(
            "bad_manifest", f"Table {table_name!r}, column {name!r}: 'min_length' must be a non-negative int."
        )
    if max_len is not None and (isinstance(max_len, bool) or not isinstance(max_len, int) or max_len < 0):
        raise AaaError(
            "bad_manifest", f"Table {table_name!r}, column {name!r}: 'max_length' must be a non-negative int."
        )
    if min_len is not None and max_len is not None and min_len > max_len:
        raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: min_length > max_length.")

    values: tuple[str, ...] = ()
    if col_type == "enum":
        vals_raw = raw.get("values")
        if (
            not isinstance(vals_raw, list)
            or not vals_raw
            or not all(isinstance(v, str) and v and _is_valid_utf8_str(v) for v in vals_raw)
            or len(set(vals_raw)) != len(vals_raw)
        ):
            raise AaaError(
                "bad_manifest", f"Table {table_name!r}, column {name!r}: enum needs a unique non-empty string 'values'."
            )
        values = tuple(vals_raw)

    target = ""
    if col_type == "ref":
        target_raw = raw.get("target")
        if not isinstance(target_raw, str) or not target_raw or not _is_valid_utf8_str(target_raw):
            raise AaaError("bad_manifest", f"Table {table_name!r}, column {name!r}: ref needs a 'target' table name.")
        target = target_raw

    has_default = "default" in raw
    default = raw.get("default")
    if required and has_default and default is None:
        raise AaaError(
            "bad_manifest", f"Table {table_name!r}, column {name!r}: required column cannot default to null."
        )
    return ColumnSpec(
        name=name,
        col_type=col_type,
        required=required,
        min_value=min_v,
        max_value=max_v,
        min_length=min_len,
        max_length=max_len,
        values=values,
        target=target,
        default=default,
        has_default=has_default,
    )


def _add_error(errors: list[TableError], err: TableError) -> bool:
    if len(errors) < MAX_ERRORS:
        errors.append(err)
        return True
    return False


def _load_raw_rows(spec: TableSpec, errors: list[TableError]) -> list[tuple[int, dict[str, Any]]] | None:
    """Loads raw rows as ``[(row_number, {col: value}), ...]`` or records errors and returns ``None``."""
    label = spec.source_label
    if not spec.source.is_file():
        _add_error(errors, TableError(label, spec.name, 0, "", "missing_file", f"Source file not found: {spec.source}"))
        return None
    if spec.fmt == "csv":
        return _load_csv_rows(spec, errors)
    return _load_json_rows(spec, errors)


def _load_csv_rows(spec: TableSpec, errors: list[TableError]) -> list[tuple[int, dict[str, Any]]] | None:
    label = spec.source_label
    try:
        with spec.source.open("r", encoding="utf-8-sig", newline="") as fh:
            reader = csv.reader(fh, strict=True)
            try:
                header = next(reader)
            except StopIteration:
                _add_error(
                    errors, TableError(label, spec.name, 1, "", "empty_file", "CSV file is empty (missing header row)")
                )
                return None

            if not header or (len(header) == 1 and not header[0].strip()):
                _add_error(
                    errors, TableError(label, spec.name, 1, "", "empty_file", "CSV file is empty (missing header row)")
                )
                return None

            if len(set(header)) != len(header):
                seen: set[str] = set()
                for col_name in header:
                    if col_name in seen:
                        _add_error(
                            errors,
                            TableError(
                                label, spec.name, 1, col_name, "duplicate_column", f"Duplicate CSV column {col_name!r}"
                            ),
                        )
                    seen.add(col_name)
                return None

            schema_names = {c.name for c in spec.columns}
            header_set = set(header)
            header_ok = True
            for col in spec.columns:
                if col.name not in header_set and (col.required and not col.has_default):
                    _add_error(
                        errors,
                        TableError(
                            label,
                            spec.name,
                            1,
                            col.name,
                            "missing_column",
                            f"Required column {col.name!r} missing from CSV header",
                        ),
                    )
                    header_ok = False
            for col_name in header:
                if col_name not in schema_names:
                    _add_error(
                        errors,
                        TableError(
                            label,
                            spec.name,
                            1,
                            col_name,
                            "unknown_column",
                            f"Column {col_name!r} is not declared in schema",
                        ),
                    )
                    header_ok = False
            if not header_ok:
                return None

            rows: list[tuple[int, dict[str, Any]]] = []
            width = len(header)
            for row_num, cells in enumerate(reader, start=2):
                if len(rows) >= MAX_ROWS:
                    _add_error(
                        errors,
                        TableError(label, spec.name, row_num, "", "limit_exceeded", f"Row count exceeds {MAX_ROWS}"),
                    )
                    return None
                if len(cells) != width:
                    _add_error(
                        errors,
                        TableError(
                            label,
                            spec.name,
                            row_num,
                            "",
                            "column_count_mismatch",
                            f"Expected {width} columns, got {len(cells)}",
                        ),
                    )
                    continue
                rows.append((row_num, dict(zip(header, cells, strict=True))))
            return rows
    except (OSError, UnicodeDecodeError, csv.Error) as exc:
        _add_error(errors, TableError(label, spec.name, 0, "", "invalid_source", f"Cannot read CSV: {exc}"))
        return None


def _load_json_rows(spec: TableSpec, errors: list[TableError]) -> list[tuple[int, dict[str, Any]]] | None:
    label = spec.source_label
    try:
        text = spec.source.read_text(encoding="utf-8-sig")
    except (OSError, UnicodeDecodeError) as exc:
        _add_error(errors, TableError(label, spec.name, 0, "", "invalid_source", f"Cannot read JSON: {exc}"))
        return None
    if not text.strip():
        _add_error(errors, TableError(label, spec.name, 0, "", "empty_file", "JSON file is empty"))
        return None

    # Allow parsing NaN/Infinity tokens so we can report the exact (file, row, column) for each non-finite value.
    try:
        raw = json.loads(text)
    except ValueError as exc:
        _add_error(errors, TableError(label, spec.name, 0, "", "invalid_source", f"Invalid JSON: {exc}"))
        return None

    if isinstance(raw, dict) and isinstance(raw.get("rows"), list):
        items = raw["rows"]
    elif isinstance(raw, list):
        items = raw
    else:
        _add_error(
            errors,
            TableError(
                label,
                spec.name,
                0,
                "",
                "invalid_source",
                "JSON table must be an array of row objects or {'rows': [...]}",
            ),
        )
        return None

    schema_names = {c.name for c in spec.columns}
    rows: list[tuple[int, dict[str, Any]]] = []
    for row_num, item in enumerate(items, start=1):
        if len(rows) >= MAX_ROWS:
            _add_error(
                errors, TableError(label, spec.name, row_num, "", "limit_exceeded", f"Row count exceeds {MAX_ROWS}")
            )
            return None
        if not isinstance(item, dict):
            _add_error(errors, TableError(label, spec.name, row_num, "", "wrong_type", "Row must be a JSON object"))
            continue
        for key in item:
            if key not in schema_names:
                _add_error(
                    errors,
                    TableError(
                        label,
                        spec.name,
                        row_num,
                        str(key),
                        "unknown_column",
                        f"Column {key!r} is not declared in schema",
                    ),
                )
        rows.append((row_num, item))
    return rows


def _parse_cell(
    spec: TableSpec,
    col: ColumnSpec,
    target_key_type: str,
    raw_val: Any,
    present: bool,
    row_num: int,
    errors: list[TableError],
) -> tuple[bool, Any]:
    """Validates and converts one cell value. Returns ``(ok, typed_value)``."""
    label = spec.source_label
    is_csv = spec.fmt == "csv"
    is_empty = (not present) or (raw_val is None) or (is_csv and raw_val == "" and col.col_type != "string")

    if is_empty:
        if col.has_default and col.default is not None:
            raw_val = col.default
            is_csv = False
        elif not col.required:
            if col.col_type == "int":
                return True, 0
            if col.col_type == "float":
                return True, 0.0
            if col.col_type == "bool":
                return True, False
            if col.col_type == "string":
                return True, ""
            if col.col_type == "enum":
                return True, -1
            return True, None  # optional ref -> unresolved None -> -1
        else:
            _add_error(
                errors,
                TableError(
                    label, spec.name, row_num, col.name, "missing_value", f"Missing required value for {col.name!r}"
                ),
            )
            return False, None

    if col.col_type == "int":
        return _parse_int(label, spec.name, col, raw_val, is_csv, row_num, errors)
    if col.col_type == "float":
        return _parse_float(label, spec.name, col, raw_val, is_csv, row_num, errors)
    if col.col_type == "bool":
        return _parse_bool(label, spec.name, col, raw_val, is_csv, row_num, errors)
    if col.col_type == "string":
        return _parse_string(label, spec.name, col, raw_val, row_num, col.name == spec.key, errors)
    if col.col_type == "enum":
        return _parse_enum(label, spec.name, col, raw_val, row_num, errors)
    # ref: parse according to the target table's key type (resolved in pass 2)
    if target_key_type == "int":
        return _parse_int(label, spec.name, col, raw_val, is_csv, row_num, errors, check_bounds=False)
    if not isinstance(raw_val, str):
        _add_error(
            errors,
            TableError(
                label,
                spec.name,
                row_num,
                col.name,
                "wrong_type",
                f"Expected string key for ref {col.name!r}, got {type(raw_val).__name__}",
            ),
        )
        return False, None
    if raw_val == "":
        if not col.required:
            return True, None
        _add_error(
            errors,
            TableError(
                label, spec.name, row_num, col.name, "missing_value", f"Missing required ref value for {col.name!r}"
            ),
        )
        return False, None
    if not _is_valid_utf8_str(raw_val):
        _add_error(
            errors,
            TableError(label, spec.name, row_num, col.name, "invalid_utf8", f"Invalid UTF-8 in ref {col.name!r}"),
        )
        return False, None
    return True, raw_val


def _parse_int(
    label: str,
    table_name: str,
    col: ColumnSpec,
    raw_val: Any,
    is_csv: bool,
    row_num: int,
    errors: list[TableError],
    *,
    check_bounds: bool = True,
) -> tuple[bool, int]:
    val: int
    if is_csv:
        text = str(raw_val).strip()
        try:
            val = int(text, 10)
        except ValueError:
            _add_error(
                errors, TableError(label, table_name, row_num, col.name, "wrong_type", f"Expected int, got {raw_val!r}")
            )
            return False, 0
    else:
        if isinstance(raw_val, bool) or not isinstance(raw_val, int):
            _add_error(
                errors, TableError(label, table_name, row_num, col.name, "wrong_type", f"Expected int, got {raw_val!r}")
            )
            return False, 0
        val = raw_val

    if val < INT64_MIN or val > INT64_MAX:
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "out_of_range", f"Integer {val} exceeds 64-bit signed range"
            ),
        )
        return False, 0
    if check_bounds:
        if col.min_value is not None and val < col.min_value:
            _add_error(
                errors,
                TableError(
                    label,
                    table_name,
                    row_num,
                    col.name,
                    "out_of_range",
                    f"Value {val} is below minimum {col.min_value}",
                ),
            )
            return False, 0
        if col.max_value is not None and val > col.max_value:
            _add_error(
                errors,
                TableError(
                    label,
                    table_name,
                    row_num,
                    col.name,
                    "out_of_range",
                    f"Value {val} is above maximum {col.max_value}",
                ),
            )
            return False, 0
    return True, val


def _parse_float(
    label: str, table_name: str, col: ColumnSpec, raw_val: Any, is_csv: bool, row_num: int, errors: list[TableError]
) -> tuple[bool, float]:
    val: float
    if is_csv:
        text = str(raw_val).strip()
        try:
            val = float(text)
        except ValueError:
            _add_error(
                errors,
                TableError(label, table_name, row_num, col.name, "wrong_type", f"Expected float, got {raw_val!r}"),
            )
            return False, 0.0
    else:
        if isinstance(raw_val, bool) or not isinstance(raw_val, (int, float)):
            _add_error(
                errors,
                TableError(label, table_name, row_num, col.name, "wrong_type", f"Expected float, got {raw_val!r}"),
            )
            return False, 0.0
        try:
            val = float(raw_val)
        except OverflowError:
            _add_error(
                errors,
                TableError(
                    label, table_name, row_num, col.name, "non_finite", f"Float overflow for {raw_val!r} is not allowed"
                ),
            )
            return False, 0.0

    if not math.isfinite(val):
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "non_finite", f"Non-finite float {raw_val!r} is not allowed"
            ),
        )
        return False, 0.0
    if val == 0.0:
        val = 0.0  # canonicalize -0.0 -> 0.0 for deterministic bytes
    if col.min_value is not None and val < float(col.min_value):
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "out_of_range", f"Value {val} is below minimum {col.min_value}"
            ),
        )
        return False, 0.0
    if col.max_value is not None and val > float(col.max_value):
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "out_of_range", f"Value {val} is above maximum {col.max_value}"
            ),
        )
        return False, 0.0
    return True, val


def _parse_bool(
    label: str, table_name: str, col: ColumnSpec, raw_val: Any, is_csv: bool, row_num: int, errors: list[TableError]
) -> tuple[bool, bool]:
    if is_csv:
        low = str(raw_val).strip().lower()
        if low in _CSV_TRUE:
            return True, True
        if low in _CSV_FALSE:
            return True, False
        _add_error(
            errors,
            TableError(
                label,
                table_name,
                row_num,
                col.name,
                "wrong_type",
                f"Expected bool (true/false/1/0/yes/no), got {raw_val!r}",
            ),
        )
        return False, False
    if not isinstance(raw_val, bool):
        _add_error(
            errors, TableError(label, table_name, row_num, col.name, "wrong_type", f"Expected bool, got {raw_val!r}")
        )
        return False, False
    return True, raw_val


def _parse_string(
    label: str,
    table_name: str,
    col: ColumnSpec,
    raw_val: Any,
    row_num: int,
    is_key: bool,
    errors: list[TableError],
) -> tuple[bool, str]:
    if not isinstance(raw_val, str):
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "wrong_type", f"Expected string, got {type(raw_val).__name__}"
            ),
        )
        return False, ""
    if not _is_valid_utf8_str(raw_val):
        _add_error(
            errors,
            TableError(label, table_name, row_num, col.name, "invalid_utf8", "String contains invalid UTF-8 surrogate"),
        )
        return False, ""
    if is_key and (raw_val == "" or "\x00" in raw_val):
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "empty_key", "Key string must be non-empty and contain no NUL"
            ),
        )
        return False, ""
    # Godot decodes a packed string with get_string_from_utf8(). It stops at NUL and
    # consumes an initial BOM. Reject lossy cells before writing values or hashing keys.
    if "\x00" in raw_val or raw_val.startswith("\ufeff"):
        _add_error(
            errors,
            TableError(
                label, table_name, row_num, col.name, "lossy_string", "String contains NUL or starts with U+FEFF"
            ),
        )
        return False, ""
    if col.min_length is not None and len(raw_val) < col.min_length:
        _add_error(
            errors,
            TableError(
                label,
                table_name,
                row_num,
                col.name,
                "out_of_range",
                f"String length {len(raw_val)} is below min_length {col.min_length}",
            ),
        )
        return False, ""
    if col.max_length is not None and len(raw_val) > col.max_length:
        _add_error(
            errors,
            TableError(
                label,
                table_name,
                row_num,
                col.name,
                "out_of_range",
                f"String length {len(raw_val)} exceeds max_length {col.max_length}",
            ),
        )
        return False, ""
    return True, raw_val


def _parse_enum(
    label: str, table_name: str, col: ColumnSpec, raw_val: Any, row_num: int, errors: list[TableError]
) -> tuple[bool, int]:
    if not isinstance(raw_val, str):
        _add_error(
            errors,
            TableError(
                label,
                table_name,
                row_num,
                col.name,
                "wrong_type",
                f"Expected enum string, got {type(raw_val).__name__}",
            ),
        )
        return False, -1
    try:
        return True, col.values.index(raw_val)
    except ValueError:
        _add_error(
            errors,
            TableError(
                label,
                table_name,
                row_num,
                col.name,
                "invalid_enum",
                f"Value {raw_val!r} is not one of {list(col.values)}",
            ),
        )
        return False, -1


def _validate_all(
    specs: list[TableSpec],
) -> tuple[list[ParsedTable], list[TableError]]:
    errors: list[TableError] = []
    spec_map = {s.name: s for s in specs}
    parsed: list[ParsedTable] = []

    # Pass 1: parse each table's rows, types, ranges, enums, and unique keys.
    for spec in specs:
        raw_rows = _load_raw_rows(spec, errors)
        if raw_rows is None:
            parsed.append(ParsedTable(spec, 0, {c.name: [] for c in spec.columns}, {}, []))
            continue

        col_data: dict[str, list[Any]] = {c.name: [] for c in spec.columns}
        key_to_row: dict[Any, int] = {}
        key_first_line: dict[Any, int] = {}
        row_numbers: list[int] = []

        for row_num, row_dict in raw_rows:
            row_vals: dict[str, Any] = {}
            key_ok = True
            for col in spec.columns:
                target_type = spec_map[col.target].key_column.col_type if col.col_type == "ref" else ""
                present = col.name in row_dict
                ok, val = _parse_cell(spec, col, target_type, row_dict.get(col.name), present, row_num, errors)
                row_vals[col.name] = None if (not ok and col.col_type == "ref") else val
                if col.name == spec.key and not ok:
                    key_ok = False
            row_idx = len(row_numbers)
            if key_ok:
                k = row_vals[spec.key]
                if k in key_to_row:
                    _add_error(
                        errors,
                        TableError(
                            spec.source_label,
                            spec.name,
                            row_num,
                            spec.key,
                            "duplicate_key",
                            f"Duplicate key {k!r} (first seen at row {key_first_line[k]})",
                        ),
                    )
                else:
                    key_to_row[k] = row_idx
                    key_first_line[k] = row_num
            for col in spec.columns:
                col_data[col.name].append(row_vals[col.name])
            row_numbers.append(row_num)

        parsed.append(ParsedTable(spec, len(row_numbers), col_data, key_to_row, row_numbers))

    # Pass 2: resolve all cross-table and self-table foreign-key links.
    parsed_map = {t.spec.name: t for t in parsed}
    for table in parsed:
        for col in table.spec.columns:
            if col.col_type != "ref":
                continue
            target_table = parsed_map[col.target]
            resolved: list[int] = []
            raw_refs = table.columns[col.name]
            for idx, ref_key in enumerate(raw_refs):
                if ref_key is None:
                    resolved.append(-1)
                    continue
                target_row = target_table.key_to_row.get(ref_key)
                if target_row is None:
                    _add_error(
                        errors,
                        TableError(
                            table.spec.source_label,
                            table.spec.name,
                            table.row_numbers[idx],
                            col.name,
                            "missing_ref",
                            f"Reference {ref_key!r} does not exist in table {col.target!r}",
                        ),
                    )
                    resolved.append(-1)
                else:
                    resolved.append(target_row)
            table.columns[col.name] = resolved

    errors.sort(key=lambda e: (e.table, e.row, e.column, e.code))
    return parsed, errors


def _pack_binary(tables: list[ParsedTable]) -> bytes:
    """Packs validated tables into the deterministic ``ATAB`` v1 binary format."""
    schema_tables: list[dict[str, Any]] = []
    table_blobs: list[bytes] = []

    for table in tables:
        spec = table.spec
        n = table.row_count
        key_type = spec.key_column.col_type
        key_vals = table.columns[spec.key]

        buf = bytearray()
        if key_type == "int":
            index_kind = "int_sorted"
            hash_cap = 0
            key_delimited = False
            pairs = sorted((int(k), idx) for idx, k in enumerate(key_vals))
            if pairs:
                buf += struct.pack(f"<{n}q", *(p[0] for p in pairs))
                buf += struct.pack(f"<{n}i", *(p[1] for p in pairs))
        else:
            index_kind = "str_hash"
            key_delimited = not any(KEY_DELIM in str(k) for k in key_vals)
            if n == 0:
                hash_cap = 0
            else:
                hash_cap = _next_pow2(n * 2)
                mask = hash_cap - 1
                hash_rows = [-1] * hash_cap
                hash_vals = [0] * hash_cap
                for row_idx, k_str in enumerate(key_vals):
                    h = godot_string_hash31(str(k_str))
                    slot = h & mask
                    while hash_rows[slot] != -1:
                        slot = (slot + 1) & mask
                    hash_rows[slot] = row_idx
                    hash_vals[slot] = h
                buf += struct.pack(f"<{hash_cap}i", *hash_rows)
                buf += struct.pack(f"<{hash_cap}i", *hash_vals)

        for col_idx, col in enumerate(spec.columns):
            vals = table.columns[col.name]
            if col.col_type == "int":
                if n > 0:
                    buf += struct.pack(f"<{n}q", *vals)
            elif col.col_type == "float":
                if n > 0:
                    buf += struct.pack(f"<{n}d", *vals)
            elif col.col_type == "bool":
                if n > 0:
                    buf += bytes(1 if v else 0 for v in vals)
            elif col.col_type in ("enum", "ref"):
                if n > 0:
                    buf += struct.pack(f"<{n}i", *vals)
            elif col.col_type == "string":
                if col_idx == spec.key_index and key_delimited:
                    blob = KEY_DELIM.join(vals).encode("utf-8") if n > 0 else b""
                    if len(blob) > MAX_BLOB_BYTES:
                        raise AaaError(
                            "limit_exceeded", f"Table {spec.name!r} key blob exceeds {MAX_BLOB_BYTES} bytes."
                        )
                    buf += struct.pack("<I", len(blob))
                    buf += blob
                else:
                    parts = [str(v).encode("utf-8") for v in vals]
                    offsets = [0] * (n + 1)
                    pos = 0
                    for i, part in enumerate(parts):
                        pos += len(part)
                        offsets[i + 1] = pos
                    blob = b"".join(parts)
                    if len(blob) > MAX_BLOB_BYTES:
                        raise AaaError(
                            "limit_exceeded",
                            f"Table {spec.name!r} column {col.name!r} blob exceeds {MAX_BLOB_BYTES} bytes.",
                        )
                    buf += struct.pack("<I", len(blob))
                    buf += struct.pack(f"<{n + 1}i", *offsets)
                    buf += blob

        schema_tables.append(
            {
                "name": spec.name,
                "key": spec.key,
                "key_index": spec.key_index,
                "row_count": n,
                "index_kind": index_kind,
                "hash_capacity": hash_cap,
                "key_delimited": key_delimited,
                "columns": [c.to_binary_dict() for c in spec.columns],
            }
        )
        table_blobs.append(bytes(buf))

    schema_bytes = json.dumps({"tables": schema_tables}, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(schema_bytes) > MAX_SCHEMA_BYTES:
        raise AaaError("limit_exceeded", f"Pack schema exceeds {MAX_SCHEMA_BYTES} bytes.")
    body = bytearray(PREAMBLE_STRUCT.pack(MAGIC, VERSION, 0, len(tables), len(schema_bytes), 0))
    body += schema_bytes
    for blob in table_blobs:
        body += blob
    if len(body) + SHA256_SIZE > MAX_PACK_BYTES:
        raise AaaError("limit_exceeded", f"Pack exceeds {MAX_PACK_BYTES} bytes.")
    digest = hashlib.sha256(body).digest()
    body += digest
    return bytes(body)


def check_tables(manifest_path: Path, readable: Callable[[Path], Path] | None = None) -> dict[str, Any]:
    """Validates every table in ``manifest_path`` without writing any output."""
    t0 = time.perf_counter()
    specs = _parse_manifest(manifest_path, readable=readable)
    parsed, errors = _validate_all(specs)
    elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 2)
    return {
        "ok": len(errors) == 0,
        "manifest": str(manifest_path),
        "tables": [{"name": t.spec.name, "source": t.spec.source_label, "rows": t.row_count} for t in parsed],
        "total_rows": sum(t.row_count for t in parsed),
        "error_count": len(errors),
        "errors_truncated": len(errors) >= MAX_ERRORS,
        "errors": [e.to_dict() for e in errors],
        "check_ms": elapsed_ms,
    }


def build_tables(manifest_path: Path, out_path: Path, readable: Callable[[Path], Path] | None = None) -> dict[str, Any]:
    """Validates every table in ``manifest_path`` and writes one compact ``.aaatab`` binary atomically."""
    t0 = time.perf_counter()
    specs = _parse_manifest(manifest_path, readable=readable)
    destination = out_path.resolve()
    if destination == manifest_path.resolve() or any(destination == spec.source.resolve() for spec in specs):
        raise AaaError("bad_path", "The table output cannot replace the manifest or an input file.")
    parsed, errors = _validate_all(specs)
    if errors:
        return {
            "ok": False,
            "manifest": str(manifest_path),
            "out": str(out_path),
            "tables": [{"name": t.spec.name, "source": t.spec.source_label, "rows": t.row_count} for t in parsed],
            "total_rows": sum(t.row_count for t in parsed),
            "error_count": len(errors),
            "errors_truncated": len(errors) >= MAX_ERRORS,
            "errors": [e.to_dict() for e in errors],
        }

    payload = _pack_binary(parsed)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(dir=out_path.parent, suffix=".tmp", delete=False) as staging:
            tmp_path = Path(staging.name)
            staging.write(payload)
        tmp_path.replace(out_path)
    except BaseException:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)
        raise
    content_sha256 = payload[-SHA256_SIZE:].hex()
    file_sha256 = hashlib.sha256(payload).hexdigest()
    elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 2)
    return {
        "ok": True,
        "manifest": str(manifest_path),
        "out": str(out_path),
        "bytes": len(payload),
        "sha256": content_sha256,
        "file_sha256": file_sha256,
        "tables": [{"name": t.spec.name, "source": t.spec.source_label, "rows": t.row_count} for t in parsed],
        "total_rows": sum(t.row_count for t in parsed),
        "error_count": 0,
        "errors": [],
        "build_ms": elapsed_ms,
    }


def read_pack(path: Path) -> LoadedPack:
    """Reads and verifies an ``ATAB`` v1 binary file back into Python (for inspection and tests)."""
    raw = path.read_bytes()
    if len(raw) < PREAMBLE_SIZE + SHA256_SIZE:
        raise AaaError("bad_table_binary", f"{path}: file too short ({len(raw)} bytes).")
    body = raw[:-SHA256_SIZE]
    trailer = raw[-SHA256_SIZE:]
    if hashlib.sha256(body).digest() != trailer:
        raise AaaError("bad_table_binary", f"{path}: SHA-256 checksum mismatch.")
    magic, version, flags, table_count, schema_len, reserved = PREAMBLE_STRUCT.unpack_from(body, 0)
    if magic != MAGIC:
        raise AaaError("bad_table_binary", f"{path}: bad magic {magic!r}.")
    if version != VERSION or flags != 0 or reserved != 0:
        raise AaaError("bad_table_binary", f"{path}: unsupported header (v{version}, flags {flags}).")
    pos = PREAMBLE_SIZE
    if pos + schema_len > len(body):
        raise AaaError("bad_table_binary", f"{path}: truncated schema.")
    schema = json.loads(body[pos : pos + schema_len].decode("utf-8"), parse_constant=_reject_json_constant)
    pos += schema_len
    if len(schema["tables"]) != table_count:
        raise AaaError("bad_table_binary", f"{path}: table_count mismatch.")

    loaded: dict[str, LoadedTable] = {}
    order: list[str] = []
    for tmeta in schema["tables"]:
        n = int(tmeta["row_count"])
        index_kind = str(tmeta["index_kind"])
        hash_cap = int(tmeta["hash_capacity"])
        key_delimited = bool(tmeta["key_delimited"])
        if index_kind == "int_sorted":
            pos += n * 8 + n * 4
        elif index_kind == "str_hash":
            pos += hash_cap * 8
        else:
            raise AaaError("bad_table_binary", f"{path}: unknown index_kind {index_kind!r}.")

        data: dict[str, list[Any]] = {}
        for col_idx, col in enumerate(tmeta["columns"]):
            ctype = col["type"]
            cname = col["name"]
            if ctype == "int":
                vals: list[Any] = list(struct.unpack_from(f"<{n}q", body, pos)) if n else []
                pos += n * 8
            elif ctype == "float":
                vals = list(struct.unpack_from(f"<{n}d", body, pos)) if n else []
                pos += n * 8
            elif ctype == "bool":
                vals = [b != 0 for b in body[pos : pos + n]]
                pos += n
            elif ctype in ("enum", "ref"):
                vals = list(struct.unpack_from(f"<{n}i", body, pos)) if n else []
                pos += n * 4
            elif ctype == "string":
                (blob_len,) = struct.unpack_from("<I", body, pos)
                pos += 4
                if col_idx == int(tmeta["key_index"]) and key_delimited:
                    blob = body[pos : pos + blob_len]
                    pos += blob_len
                    vals = blob.decode("utf-8").split(KEY_DELIM) if n > 0 else []
                else:
                    offsets = struct.unpack_from(f"<{n + 1}i", body, pos)
                    pos += (n + 1) * 4
                    blob = body[pos : pos + blob_len]
                    pos += blob_len
                    vals = [blob[offsets[i] : offsets[i + 1]].decode("utf-8") for i in range(n)]
            else:
                raise AaaError("bad_table_binary", f"{path}: unknown column type {ctype!r}.")
            data[cname] = vals

        tname = str(tmeta["name"])
        order.append(tname)
        loaded[tname] = LoadedTable(
            name=tname,
            key=str(tmeta["key"]),
            key_index=int(tmeta["key_index"]),
            row_count=n,
            columns=tuple(tmeta["columns"]),
            data=data,
            index_kind=index_kind,
            hash_capacity=hash_cap,
            key_delimited=key_delimited,
        )

    if pos != len(body):
        raise AaaError("bad_table_binary", f"{path}: {len(body) - pos} trailing bytes.")
    return LoadedPack(version=version, sha256=trailer.hex(), tables=loaded, order=tuple(order))
