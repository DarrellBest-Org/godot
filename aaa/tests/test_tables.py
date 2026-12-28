"""Game data tables (T17): schema checking, CSV/JSON compilation, ATAB binary format, CLI, and Godot live reload."""

from __future__ import annotations

import csv
import hashlib
import json
import struct
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import cli, tables
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_data"


def _write_manifest(folder: Path, table_defs: list[dict[str, Any]], name: str = "manifest.json") -> Path:
    path = folder / name
    path.write_text(json.dumps({"tables": table_defs}, indent=2), encoding="utf-8")
    return path


def _write_csv(path: Path, header: list[str], rows: list[list[str]], *, bom: bool = False) -> Path:
    encoding = "utf-8-sig" if bom else "utf-8"
    with path.open("w", encoding=encoding, newline="") as fh:
        writer = csv.writer(fh, quoting=csv.QUOTE_MINIMAL, lineterminator="\n")
        writer.writerow(header)
        writer.writerows(rows)
    return path


def _rehash_atab(body: bytes) -> bytes:
    """Recomputes the 32-byte SHA-256 trailer over ``body`` for crafted binary tests."""
    return body + hashlib.sha256(body).digest()


def _craft_col_patch_atab(valid_path: Path, table_name: str, col_type: str, struct_fmt: str, value: Any) -> bytes:
    """Patches row 0 of the first matching column in ``table_name`` and updates the 32-byte SHA-256 trailer."""
    raw = valid_path.read_bytes()
    body = bytearray(raw[: -tables.SHA256_SIZE])
    _magic, _ver, _flags, _tcount, schema_len, _res = tables.PREAMBLE_STRUCT.unpack_from(body, 0)
    pos = tables.PREAMBLE_SIZE
    schema = json.loads(body[pos : pos + schema_len].decode("utf-8"))
    pos += schema_len

    for tmeta in schema["tables"]:
        n = int(tmeta["row_count"])
        pos += n * 12 if tmeta["index_kind"] == "int_sorted" else int(tmeta["hash_capacity"]) * 8
        for col_idx, col in enumerate(tmeta["columns"]):
            ctype = col["type"]
            if tmeta["name"] == table_name and ctype == col_type and n > 0:
                struct.pack_into(struct_fmt, body, pos, value)
                return _rehash_atab(bytes(body))
            if ctype in ("int", "float"):
                pos += n * 8
            elif ctype == "bool":
                pos += n
            elif ctype in ("enum", "ref"):
                pos += n * 4
            elif ctype == "string":
                (blob_len,) = struct.unpack_from("<I", body, pos)
                pos += 4
                pos += (
                    blob_len
                    if (col_idx == int(tmeta["key_index"]) and bool(tmeta["key_delimited"]))
                    else (n + 1) * 4 + blob_len
                )
    raise AssertionError(f"No {col_type!r} column found in {table_name!r}")


# --- Pure Python tests --------------------------------------------------------------------------------------


def test_broken_tables_name_file_row_column_and_code(tmp_path: Path) -> None:
    """Wrong type, NaN/Inf, range, duplicate key, invalid enum, missing value, and missing ref are each named."""
    _write_csv(
        tmp_path / "factions.csv",
        ["id", "label"],
        [
            ["guild", "Guild"],
            ["guild", "Duplicate Guild"],  # row 3: duplicate_key
            ["", "Empty Key"],  # row 4: empty_key
        ],
    )
    _write_csv(
        tmp_path / "items.csv",
        ["id", "name", "damage", "weight", "active", "rarity", "faction"],
        [
            ["ok_sword", "Iron Sword", "40", "2.5", "true", "common", "guild"],
            ["bad_type", "Axe", "not_int", "1.0", "maybe", "common", "guild"],  # row 3: wrong_type (damage, active)
            ["bad_range", "Hammer", "999", "-0.5", "true", "common", "guild"],  # row 4: out_of_range (damage, weight)
            ["bad_nan", "Wand", "10", "NaN", "false", "rare", "guild"],  # row 5: non_finite (weight)
            ["bad_inf", "Staff", "10", "inf", "false", "rare", "guild"],  # row 6: non_finite (weight)
            ["bad_enum", "Dagger", "15", "0.5", "1", "mythic", "guild"],  # row 7: invalid_enum (rarity)
            ["bad_ref", "Bow", "20", "1.2", "0", "rare", "no_such_faction"],  # row 8: missing_ref (faction)
            [
                "bad_missing",
                "",
                "",
                "1.0",
                "yes",
                "common",
                "",
            ],  # row 9: out_of_range (name), missing_value (damage, faction)
            ["ok_sword", "Dup Sword", "10", "1.0", "no", "common", "guild"],  # row 10: duplicate_key (id)
        ],
    )
    (tmp_path / "json_bad.json").write_text(
        json.dumps(
            [
                {"id": 1, "score": True, "ratio": 1.0, "tag": "ok"},  # row 1: bool rejected for int
                {"id": 2, "score": 5, "ratio": float("nan"), "tag": 99},  # row 2: non_finite ratio, wrong_type tag
                {
                    "id": 1,
                    "score": -1,
                    "ratio": float("-inf"),
                    "tag": "ok",
                },  # row 3: duplicate_key, out_of_range, non_finite
            ],
            allow_nan=True,
        ),
        encoding="utf-8",
    )
    manifest = _write_manifest(
        tmp_path,
        [
            {
                "name": "factions",
                "source": "factions.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "label", "type": "string"}],
            },
            {
                "name": "items",
                "source": "items.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "name", "type": "string", "min_length": 1, "max_length": 40},
                    {"name": "damage", "type": "int", "min": 0, "max": 500},
                    {"name": "weight", "type": "float", "min": 0.0, "max": 100.0},
                    {"name": "active", "type": "bool"},
                    {"name": "rarity", "type": "enum", "values": ["common", "rare", "epic"]},
                    {"name": "faction", "type": "ref", "target": "factions", "required": True},
                ],
            },
            {
                "name": "json_bad",
                "source": "json_bad.json",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "int"},
                    {"name": "score", "type": "int", "min": 0},
                    {"name": "ratio", "type": "float", "min": 0.0, "max": 10.0},
                    {"name": "tag", "type": "string"},
                ],
            },
        ],
    )

    report = tables.check_tables(manifest)
    assert report["ok"] is False
    got = {(e["file"], e["row"], e["column"], e["code"]) for e in report["errors"]}
    expected = {
        ("factions.csv", 3, "id", "duplicate_key"),
        ("factions.csv", 4, "id", "empty_key"),
        ("items.csv", 3, "damage", "wrong_type"),
        ("items.csv", 3, "active", "wrong_type"),
        ("items.csv", 4, "damage", "out_of_range"),
        ("items.csv", 4, "weight", "out_of_range"),
        ("items.csv", 5, "weight", "non_finite"),
        ("items.csv", 6, "weight", "non_finite"),
        ("items.csv", 7, "rarity", "invalid_enum"),
        ("items.csv", 8, "faction", "missing_ref"),
        ("items.csv", 9, "name", "out_of_range"),
        ("items.csv", 9, "damage", "missing_value"),
        ("items.csv", 9, "faction", "missing_value"),
        ("items.csv", 10, "id", "duplicate_key"),
        ("json_bad.json", 1, "score", "wrong_type"),
        ("json_bad.json", 2, "ratio", "non_finite"),
        ("json_bad.json", 2, "tag", "wrong_type"),
        ("json_bad.json", 3, "id", "duplicate_key"),
        ("json_bad.json", 3, "score", "out_of_range"),
        ("json_bad.json", 3, "ratio", "non_finite"),
    }
    assert expected.issubset(got), f"missing={expected - got}, extra={got - expected}"


def test_empty_files_missing_and_unknown_columns_reported(tmp_path: Path) -> None:
    (tmp_path / "empty.csv").write_text("", encoding="utf-8")
    (tmp_path / "empty.json").write_text("   ", encoding="utf-8")
    _write_csv(tmp_path / "bad_cols.csv", ["id", "extra_col"], [["a", "1"]])
    manifest = _write_manifest(
        tmp_path,
        [
            {"name": "e_csv", "source": "empty.csv", "key": "id", "columns": [{"name": "id", "type": "string"}]},
            {"name": "e_json", "source": "empty.json", "key": "id", "columns": [{"name": "id", "type": "string"}]},
            {
                "name": "bad_cols",
                "source": "bad_cols.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "needed", "type": "int"}],
            },
        ],
    )
    report = tables.check_tables(manifest)
    assert report["ok"] is False
    got = {(e["file"], e["column"], e["code"]) for e in report["errors"]}
    assert ("empty.csv", "", "empty_file") in got
    assert ("empty.json", "", "empty_file") in got
    assert ("bad_cols.csv", "needed", "missing_column") in got
    assert ("bad_cols.csv", "extra_col", "unknown_column") in got


def test_spreadsheet_quoting_multilingual_roundtrip_and_raw_binary_layout(tmp_path: Path) -> None:
    """RFC 4180 quoting (incl. CRLF and Unicode line seps), UTF-8 BOM, multilingual text, refs, and raw ATAB."""
    quoted_desc = 'Line 1, with "quotes", commas,\r\nand  leading/trailing spaces  '
    i18n_name = "Café naïve — 日本語 — العربية — Ελληνικά — кириллица — 🗡️🏔️\u2028sep\x0cff"

    _write_csv(
        tmp_path / "factions.csv",
        ["id", "label", "hostile"],
        [
            ["guild", 'Merchants, "East" Wing', "false"],
            ["raiders", "Αλφα / Альфа / 盗賊", "true"],
        ],
        bom=True,
    )
    _write_csv(
        tmp_path / "items.csv",
        ["id", "name", "damage", "weight", "active", "rarity", "faction"],
        [
            ["quoted_item", quoted_desc, "120", "3.25", "true", "epic", "guild"],
            ["日本語_key", i18n_name, "0", "0.0", "false", "common", ""],
        ],
        bom=True,
    )
    (tmp_path / "levels.json").write_text(
        json.dumps(
            [
                {"id": 9007199254740993, "title": "Big64", "scale": 1.5},
                {"id": -42, "title": "SubZero", "scale": -0.25},
            ]
        ),
        encoding="utf-8",
    )
    _write_csv(tmp_path / "empty_tbl.csv", ["id", "val"], [])

    manifest = _write_manifest(
        tmp_path,
        [
            {
                "name": "factions",
                "source": "factions.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "label", "type": "string"},
                    {"name": "hostile", "type": "bool"},
                ],
            },
            {
                "name": "items",
                "source": "items.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "name", "type": "string"},
                    {"name": "damage", "type": "int", "min": 0, "max": 500},
                    {"name": "weight", "type": "float", "min": 0.0},
                    {"name": "active", "type": "bool"},
                    {"name": "rarity", "type": "enum", "values": ["common", "rare", "epic"]},
                    {"name": "faction", "type": "ref", "target": "factions", "required": False},
                ],
            },
            {
                "name": "levels",
                "source": "levels.json",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "int"},
                    {"name": "title", "type": "string"},
                    {"name": "scale", "type": "float"},
                ],
            },
            {
                "name": "empty_tbl",
                "source": "empty_tbl.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "val", "type": "int"}],
            },
        ],
    )

    out = tmp_path / "game.aaatab"
    built = tables.build_tables(manifest, out)
    assert built["ok"] is True and built["total_rows"] == 6 and built["bytes"] == out.stat().st_size

    # Independently parse preamble + trailer SHA-256 without calling read_pack().
    raw = out.read_bytes()
    assert raw[:4] == b"ATAB"
    magic, version, flags, table_count, schema_len, reserved = struct.unpack_from("<4sIIIII", raw, 0)
    assert (magic, version, flags, table_count, reserved) == (b"ATAB", 1, 0, 4, 0)
    assert raw[-32:] == hashlib.sha256(raw[:-32]).digest()
    schema_json = json.loads(raw[24 : 24 + schema_len].decode("utf-8"))
    assert [t["name"] for t in schema_json["tables"]] == ["empty_tbl", "factions", "items", "levels"]

    pack = tables.read_pack(out)
    assert built["sha256"] == pack.sha256 == raw[-32:].hex()
    assert built["file_sha256"] == hashlib.sha256(raw).hexdigest()
    assert pack.tables["items"].row(0) == {
        "id": "quoted_item",
        "name": quoted_desc,
        "damage": 120,
        "weight": 3.25,
        "active": True,
        "rarity": 2,
        "faction": 0,
    }
    assert pack.tables["items"].row(1)["id"] == "日本語_key"
    assert pack.tables["items"].row(1)["name"] == i18n_name
    assert pack.tables["items"].row(1)["faction"] == -1
    assert pack.tables["factions"].row(0)["label"] == 'Merchants, "East" Wing'
    assert pack.tables["levels"].row(0)["id"] == 9007199254740993
    assert pack.tables["levels"].row(1)["id"] == -42
    assert pack.tables["empty_tbl"].row_count == 0


def test_determinism_and_godot_djb2_hash_vectors(tmp_path: Path) -> None:
    """Same data with shuffled JSON keys produces byte-identical ATAB; DJB2 matches hand-computed vectors."""
    # Hand-computed DJB2 over UTF-32 codepoints, masked to 31 bits:
    # "" -> 5381; "A" -> 5381 * 33 + 65 = 177638; "日" (0x65E5=26085) -> 5381 * 33 + 26085 = 203658
    assert tables.godot_string_hash31("") == 5381
    assert tables.godot_string_hash31("A") == 5381 * 33 + 65
    assert tables.godot_string_hash31("日") == 5381 * 33 + 0x65E5
    assert 0 <= tables.godot_string_hash31("item_999999_日本語_🏔️") <= 0x7FFFFFFF

    (tmp_path / "a.json").write_text(json.dumps([{"id": "k1", "v": -0.0}, {"id": "k2", "v": 2.5}]), encoding="utf-8")
    (tmp_path / "b.json").write_text(json.dumps([{"v": 0.0, "id": "k1"}, {"v": 2.5, "id": "k2"}]), encoding="utf-8")
    cols = [{"name": "id", "type": "string"}, {"name": "v", "type": "float"}]
    m1 = _write_manifest(tmp_path, [{"name": "t", "source": "a.json", "key": "id", "columns": cols}], "m1.json")
    m2 = _write_manifest(tmp_path, [{"name": "t", "source": "b.json", "key": "id", "columns": cols}], "m2.json")
    out1, out2 = tmp_path / "o1.aaatab", tmp_path / "o2.aaatab"
    r1, r2 = tables.build_tables(m1, out1), tables.build_tables(m2, out2)
    assert r1["ok"] and r2["ok"] and r1["sha256"] == r2["sha256"] and out1.read_bytes() == out2.read_bytes()


@pytest.mark.parametrize("column", ["id", "label"])
@pytest.mark.parametrize("value", ["a\x00b", "\ufeffleading"])
def test_reject_strings_that_change_in_godot(tmp_path: Path, column: str, value: str) -> None:
    cols = [{"name": name, "type": "string"} for name in ("id", "label")]
    manifest = _write_manifest(tmp_path, [{"name": "items", "source": "items.json", "key": "id", "columns": cols}])
    row = {"id": "key", "label": "inside\ufeffallowed"}
    source = tmp_path / "items.json"
    source.write_text(json.dumps([row]), encoding="utf-8")
    out = tmp_path / "items.aaatab"
    assert tables.build_tables(manifest, out)["ok"]
    original = out.read_bytes()
    row[column] = value
    source.write_text(json.dumps([row]), encoding="utf-8")
    checked = tables.check_tables(manifest)
    assert not checked["ok"]
    assert [(e["column"], e["row"]) for e in checked["errors"]] == [(column, 1)]
    assert not tables.build_tables(manifest, out)["ok"]
    assert out.read_bytes() == original


def test_build_protects_inputs_and_rejects_unterminated_csv(tmp_path: Path) -> None:
    cols = [{"name": name, "type": "string"} for name in ("id", "name")]
    manifest = _write_manifest(tmp_path, [{"name": "items", "source": "items.csv", "key": "id", "columns": cols}])
    source = tmp_path / "items.csv"
    source.write_text('id,name\n1,"Alice\n2,Bob\n', encoding="utf-8")
    assert tables.check_tables(manifest)["errors"][0]["code"] == "invalid_source"
    _write_csv(source, ["id", "name"], [["1", "Alice"]])
    for protected in (source, manifest):
        before = protected.read_bytes()
        with pytest.raises(AaaError, match="input"):
            tables.build_tables(manifest, protected)
        assert protected.read_bytes() == before


def test_publish_preserves_siblings_and_cleans_up_on_error(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _write_csv(tmp_path / "items.csv", ["id"], [["sword"]])
    cols = [{"name": "id", "type": "string"}]
    manifest = _write_manifest(tmp_path, [{"name": "items", "source": "items.csv", "key": "id", "columns": cols}])
    out = tmp_path / "items.aaatab"
    sibling = tmp_path / "items.aaatab.tmp"
    sibling.write_bytes(b"another writer")
    assert tables.build_tables(manifest, out)["ok"]
    assert sibling.read_bytes() == b"another writer"
    original = out.read_bytes()
    before = set(tmp_path.iterdir())
    _write_csv(tmp_path / "items.csv", ["id"], [["shield"]])

    def refuse_replace(src: Path, dst: Path) -> None:
        assert src.parent == out.parent and src != sibling and dst == out
        assert src.read_bytes() != original
        raise PermissionError("destination locked")

    monkeypatch.setattr(Path, "replace", refuse_replace)
    with pytest.raises(PermissionError, match="destination locked"):
        tables.build_tables(manifest, out)
    assert out.read_bytes() == original
    assert sibling.read_bytes() == b"another writer"
    assert set(tmp_path.iterdir()) == before


def test_cli_data_check_and_build_and_scope(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    _write_csv(tmp_path / "items.csv", ["id", "damage"], [["sword", "50"]])
    manifest = _write_manifest(
        tmp_path,
        [
            {
                "name": "items",
                "source": "items.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "damage", "type": "int", "min": 0, "max": 100},
                ],
            }
        ],
    )
    out = tmp_path / "out.aaatab"

    assert cli.main(["data", "check", str(manifest)]) == 0
    checked = json.loads(capsys.readouterr().out)
    assert checked["ok"] is True and checked["total_rows"] == 1

    assert cli.main(["data", "build", str(manifest), "--out", str(out)]) == 0
    built = json.loads(capsys.readouterr().out)
    assert built["ok"] is True and out.is_file()
    good_bytes = out.read_bytes()

    # Corrupt the CSV: check and build must both exit 1, and build must NOT overwrite the previous good binary.
    _write_csv(tmp_path / "items.csv", ["id", "damage"], [["sword", "999"]])
    assert cli.main(["data", "check", str(manifest)]) == 1
    bad_chk = json.loads(capsys.readouterr().out)
    assert bad_chk["ok"] is False and bad_chk["errors"][0]["code"] == "out_of_range"
    assert cli.main(["data", "build", str(manifest), "--out", str(out)]) == 1
    capsys.readouterr()
    assert out.read_bytes() == good_bytes

    # Missing manifest -> usage error (exit 2).
    assert cli.main(["data", "check", str(tmp_path / "missing.json")]) == 2
    capsys.readouterr()

    # Path escape outside scope refused by Platform.
    with pytest.raises(AaaError) as err:
        Platform(Settings.load()).data_build(str(manifest), "res://../escape.aaatab")
    assert err.value.code == "bad_path"


def test_gdscript_indentation_and_static_hygiene() -> None:
    """Verifies tabs-only indentation, expected addon files, and matching writer/reader size caps."""
    expected_files = ("table_schema.gd", "table.gd", "aaa_data_check.gd")
    for fname in expected_files:
        path = ADDON_DIR / fname
        assert path.is_file(), f"missing {path}"
        for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            if line and line[0] == " ":
                raise AssertionError(f"{fname}:{lineno} starts with space instead of tab: {line!r}")
    schema_src = (ADDON_DIR / "table_schema.gd").read_text(encoding="utf-8")
    assert f"MAX_SCHEMA_BYTES := {tables.MAX_SCHEMA_BYTES}" in schema_src
    assert f"MAX_BLOB_BYTES := {tables.MAX_BLOB_BYTES}" in schema_src
    assert f"MAX_PACK_BYTES := {tables.MAX_PACK_BYTES}" in schema_src


def test_malformed_csv_json_and_manifest_never_crash(tmp_path: Path) -> None:
    """Oversized CSV cell, huge JSON int overflow, lone UTF-16 surrogates, NUL manifest source, null defaults."""
    # 1. CSV cell exceeding csv.field_size_limit() -> structured invalid_source TableError (no unhandled csv.Error).
    (tmp_path / "huge_cell.csv").write_text(f"id,val\na,{'x' * (csv.field_size_limit() + 16)}\n", encoding="utf-8")
    # 2. JSON integer >= 10^309 in float column -> structured non_finite TableError (no OverflowError).
    (tmp_path / "big_float.json").write_text(f'[{{"id": "k1", "f": {"9" * 400}}}]', encoding="utf-8")
    # 3. JSON lone UTF-16 surrogate -> structured invalid_utf8 TableError (no UnicodeEncodeError on build).
    (tmp_path / "surrogate.json").write_text('[{"id": "k1", "text": "\\uD800"}]', encoding="utf-8")
    m = _write_manifest(
        tmp_path,
        [
            {
                "name": "huge_cell",
                "source": "huge_cell.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "val", "type": "string"}],
            },
            {
                "name": "big_float",
                "source": "big_float.json",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "f", "type": "float"}],
            },
            {
                "name": "surrogate",
                "source": "surrogate.json",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "text", "type": "string"}],
            },
        ],
        "malformed.json",
    )
    chk = tables.check_tables(m)
    assert chk["ok"] is False
    got = {(e["file"], e["row"], e["column"], e["code"]) for e in chk["errors"]}
    assert ("huge_cell.csv", 0, "", "invalid_source") in got
    assert ("big_float.json", 1, "f", "non_finite") in got
    assert ("surrogate.json", 1, "text", "invalid_utf8") in got
    built = tables.build_tables(m, tmp_path / "should_not_exist.aaatab")
    assert built["ok"] is False and not (tmp_path / "should_not_exist.aaatab").exists()

    # 4. Manifest source with NUL byte -> AaaError("bad_manifest"), no ValueError.
    m_nul_src = _write_manifest(
        tmp_path,
        [{"name": "t", "source": "bad\x00.csv", "key": "id", "columns": [{"name": "id", "type": "string"}]}],
        "nul_src.json",
    )
    with pytest.raises(AaaError) as err:
        tables.check_tables(m_nul_src)
    assert err.value.code == "bad_manifest"

    # 5. Manifest min/max with 10^400 -> AaaError("bad_manifest"), no OverflowError.
    (tmp_path / "big_bound.json").write_text(
        f'{{"tables": [{{"name": "t", "source": "huge_cell.csv", "key": "id", '
        f'"columns": [{{"name": "id", "type": "string"}}, {{"name": "v", "type": "float", "max": {"9" * 400}}}]}}]}}',
        encoding="utf-8",
    )
    with pytest.raises(AaaError) as err:
        tables.check_tables(tmp_path / "big_bound.json")
    assert err.value.code == "bad_manifest"

    # 6. Required column with default: null -> AaaError("bad_manifest"); optional with default: null -> ok.
    m_req_null = _write_manifest(
        tmp_path,
        [
            {
                "name": "t",
                "source": "huge_cell.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "val", "type": "int", "required": True, "default": None},
                ],
            }
        ],
        "req_null.json",
    )
    with pytest.raises(AaaError) as err:
        tables.check_tables(m_req_null)
    assert err.value.code == "bad_manifest"


def test_defaults_json_rows_wrapper_int_refs_self_refs_and_csv_errors(tmp_path: Path) -> None:
    """Covers defaults, {'rows': [...]} JSON, int-keyed refs, self-refs, int64 overflow, 0x1F key, and CSV faults."""
    (tmp_path / "tiers.json").write_text(
        json.dumps({"rows": [{"id": 10, "name": "Bronze"}, {"id": 20, "name": "Silver"}]}), encoding="utf-8"
    )
    (tmp_path / "nodes.json").write_text(
        json.dumps(
            [
                {"id": "a\x1fb", "tier": 10, "parent": None},
                {"id": "child", "tier": 20, "parent": "a\x1fb", "bonus": 5},
            ]
        ),
        encoding="utf-8",
    )
    ok_manifest = _write_manifest(
        tmp_path,
        [
            {
                "name": "tiers",
                "source": "tiers.json",
                "key": "id",
                "columns": [{"name": "id", "type": "int"}, {"name": "name", "type": "string"}],
            },
            {
                "name": "nodes",
                "source": "nodes.json",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "tier", "type": "ref", "target": "tiers"},
                    {"name": "parent", "type": "ref", "target": "nodes", "required": False, "default": None},
                    {"name": "bonus", "type": "int", "required": False, "default": 42},
                    {"name": "opt_num", "type": "int", "required": False, "default": None},
                ],
            },
        ],
        "ok.json",
    )
    out = tmp_path / "ok.aaatab"
    built = tables.build_tables(ok_manifest, out)
    assert built["ok"] is True
    raw = out.read_bytes()
    pack = tables.read_pack(out)
    assert built["sha256"] == pack.sha256 == raw[-32:].hex()
    assert built["file_sha256"] == hashlib.sha256(raw).hexdigest()
    assert pack.tables["nodes"].key_delimited is False
    assert pack.tables["nodes"].row(0) == {"id": "a\x1fb", "tier": 0, "parent": -1, "bonus": 42, "opt_num": 0}
    assert pack.tables["nodes"].row(1) == {"id": "child", "tier": 1, "parent": 0, "bonus": 5, "opt_num": 0}

    # Broken int-ref (wrong_type must NOT trigger missing_ref), missing self-ref, int64 overflow, CSV faults.
    _write_csv(
        tmp_path / "bad_nodes.csv",
        ["id", "tier", "parent", "big"],
        [
            ["n1", "not_an_int", "no_such_node", str(1 << 63)],  # row 2
            ["n2", "999", "", "1"],  # row 3: missing_ref on int ref
        ],
    )
    (tmp_path / "dup_hdr.csv").write_text("id,id\na,b\n", encoding="utf-8")
    (tmp_path / "ragged.csv").write_text("id,val\na,1,extra\n", encoding="utf-8")
    bad_manifest = _write_manifest(
        tmp_path,
        [
            {
                "name": "tiers",
                "source": "tiers.json",
                "key": "id",
                "columns": [{"name": "id", "type": "int"}, {"name": "name", "type": "string"}],
            },
            {
                "name": "bad_nodes",
                "source": "bad_nodes.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "tier", "type": "ref", "target": "tiers"},
                    {"name": "parent", "type": "ref", "target": "bad_nodes", "required": False},
                    {"name": "big", "type": "int"},
                ],
            },
            {
                "name": "dup_hdr",
                "source": "dup_hdr.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}],
            },
            {
                "name": "ragged",
                "source": "ragged.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "val", "type": "int"}],
            },
        ],
        "bad.json",
    )
    chk = tables.check_tables(bad_manifest)
    assert chk["ok"] is False
    got = {(e["file"], e["row"], e["column"], e["code"]) for e in chk["errors"]}
    assert ("bad_nodes.csv", 2, "tier", "wrong_type") in got
    assert ("bad_nodes.csv", 2, "tier", "missing_ref") not in got
    assert ("bad_nodes.csv", 2, "parent", "missing_ref") in got
    assert ("bad_nodes.csv", 2, "big", "out_of_range") in got
    assert ("bad_nodes.csv", 3, "tier", "missing_ref") in got
    assert ("dup_hdr.csv", 1, "id", "duplicate_column") in got
    assert ("ragged.csv", 2, "", "column_count_mismatch") in got


def test_100k_build_and_godot_fixture_integrity_in_python(tmp_path: Path) -> None:
    """Verifies the 100,000-row packs and crafted corrupt reload fixtures end to end in Python."""
    meta = _prepare_godot_fixtures(tmp_path)
    assert meta["str_bytes"] < 8 * 1024 * 1024
    assert meta["int_bytes"] < 5 * 1024 * 1024

    p_str = tables.read_pack(tmp_path / "scale_str_100k.aaatab")
    assert p_str.tables["bench_str"].row_count == 100_000
    assert p_str.tables["bench_str"].row(54321) == {
        "id": "row_054321",
        "score": (54321 * 17 + 5) % 100000,
        "weight": (54321 % 1000) * 0.25,
        "enabled": True,
        "tier": 0,
    }
    p_int = tables.read_pack(tmp_path / "scale_int_100k.aaatab")
    assert p_int.tables["bench_int"].row_count == 100_000
    assert p_int.tables["bench_int"].row(12345)["id"] == 12345 * 10 + 7

    # Verify the crafted NaN, bad_enum, bad_ref, and same-size reload fixtures pass SHA-256 and carry expected patches.
    nan_raw = (tmp_path / "live_bad" / "nan_float.aaatab").read_bytes()
    assert nan_raw[-32:] == hashlib.sha256(nan_raw[:-32]).digest()
    nan_pack = tables.read_pack(tmp_path / "live_bad" / "nan_float.aaatab")
    import math

    assert math.isnan(nan_pack.tables["items"].row(0)["weight"])
    assert tables.read_pack(tmp_path / "live_bad" / "bad_enum.aaatab").tables["items"].row(0)["rarity"] == 99
    assert tables.read_pack(tmp_path / "live_bad" / "bad_ref.aaatab").tables["items"].row(0)["faction"] == 999
    live_v1_bytes = (tmp_path / "live.aaatab").read_bytes()
    live_same_bytes = (tmp_path / "live_same_size.aaatab").read_bytes()
    assert len(live_same_bytes) == len(live_v1_bytes) and live_same_bytes[-32:] != live_v1_bytes[-32:]


# --- Headless Godot tests -----------------------------------------------------------------------------------


def _prepare_godot_fixtures(work_dir: Path) -> dict[str, Any]:
    """Generates all .aaatab fixtures (roundtrip, live v1/v2, corrupt reloads, two-instance, 100k scale)."""
    src_dir = work_dir / "src"
    src_dir.mkdir(parents=True, exist_ok=True)

    # 1. Round-trip pack (CSV quoting incl. CRLF & Unicode sep, BOM, multilingual, int64 > 2^53, refs, empty, 0x1F key).
    quoted_desc = 'Line 1, with "quotes", commas,\r\nand  leading/trailing spaces  '
    i18n_name = "Café naïve — 日本語 — العربية — Ελληνικά — кириллица — 🗡️🏔️\u2028sep\x0cff"
    _write_csv(
        src_dir / "factions.csv",
        ["id", "label", "hostile"],
        [["guild", 'Merchants, "East" Wing', "false"], ["raiders", "Αλφα / Альфа / 盗賊", "true"]],
        bom=True,
    )
    _write_csv(
        src_dir / "items.csv",
        ["id", "name", "damage", "weight", "active", "rarity", "faction", "upgrade_to"],
        [
            ["quoted_item", quoted_desc, "120", "3.25", "true", "epic", "guild", "日本語_key"],
            ["日本語_key", i18n_name, "0", "0.0", "false", "common", "", ""],
        ],
        bom=True,
    )
    (src_dir / "levels.json").write_text(
        json.dumps([{"id": 9007199254740993, "title": "Big64"}, {"id": -42, "title": "SubZero"}]), encoding="utf-8"
    )
    _write_csv(src_dir / "empty_tbl.csv", ["id", "val"], [])
    (src_dir / "delim_keys.json").write_text(
        json.dumps([{"id": "left\x1fright", "label": "unit_sep_ok"}]), encoding="utf-8"
    )
    rt_manifest = _write_manifest(
        src_dir,
        [
            {
                "name": "factions",
                "source": "factions.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "label", "type": "string"},
                    {"name": "hostile", "type": "bool"},
                ],
            },
            {
                "name": "items",
                "source": "items.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "name", "type": "string"},
                    {"name": "damage", "type": "int"},
                    {"name": "weight", "type": "float"},
                    {"name": "active", "type": "bool"},
                    {"name": "rarity", "type": "enum", "values": ["common", "rare", "epic"]},
                    {"name": "faction", "type": "ref", "target": "factions", "required": False},
                    {"name": "upgrade_to", "type": "ref", "target": "items", "required": False},
                ],
            },
            {
                "name": "levels",
                "source": "levels.json",
                "key": "id",
                "columns": [{"name": "id", "type": "int"}, {"name": "title", "type": "string"}],
            },
            {
                "name": "empty_tbl",
                "source": "empty_tbl.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "val", "type": "int"}],
            },
            {
                "name": "delim_keys",
                "source": "delim_keys.json",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "label", "type": "string"}],
            },
        ],
        "rt.json",
    )
    rt_built = tables.build_tables(rt_manifest, work_dir / "roundtrip.aaatab")
    assert rt_built["ok"]

    # 2. Live reload v1, same-size v1b, v2, and crafted bad reloads.
    live_cols_f = [{"name": "id", "type": "string"}, {"name": "label", "type": "string"}]
    live_cols_i = [
        {"name": "id", "type": "string"},
        {"name": "damage", "type": "int"},
        {"name": "weight", "type": "float"},
        {"name": "rarity", "type": "enum", "values": ["common", "rare", "epic"]},
        {"name": "faction", "type": "ref", "target": "factions"},
    ]
    _write_csv(src_dir / "live_f_v1.csv", ["id", "label"], [["guild", "Guild v1"]])
    _write_csv(
        src_dir / "live_i_v1.csv",
        ["id", "damage", "weight", "rarity", "faction"],
        [["sword", "25", "1.5", "common", "guild"]],
    )
    m_v1 = _write_manifest(
        src_dir,
        [
            {"name": "factions", "source": "live_f_v1.csv", "key": "id", "columns": live_cols_f},
            {"name": "items", "source": "live_i_v1.csv", "key": "id", "columns": live_cols_i},
        ],
        "live_v1.json",
    )
    live_path = work_dir / "live.aaatab"
    assert tables.build_tables(m_v1, live_path)["ok"]

    # Same-size rebuild: only changes fixed-width int damage (25 -> 77), identical byte size to v1.
    _write_csv(
        src_dir / "live_i_same.csv",
        ["id", "damage", "weight", "rarity", "faction"],
        [["sword", "77", "1.5", "common", "guild"]],
    )
    m_same = _write_manifest(
        src_dir,
        [
            {"name": "factions", "source": "live_f_v1.csv", "key": "id", "columns": live_cols_f},
            {"name": "items", "source": "live_i_same.csv", "key": "id", "columns": live_cols_i},
        ],
        "live_same.json",
    )
    assert tables.build_tables(m_same, work_dir / "live_same_size.aaatab")["ok"]

    _write_csv(src_dir / "live_f_v2.csv", ["id", "label"], [["guild", "Guild v2"], ["order", "Order v2"]])
    _write_csv(
        src_dir / "live_i_v2.csv",
        ["id", "damage", "weight", "rarity", "faction"],
        [["sword", "90", "2.0", "rare", "guild"], ["axe", "140", "4.5", "epic", "order"]],
    )
    m_v2 = _write_manifest(
        src_dir,
        [
            {"name": "factions", "source": "live_f_v2.csv", "key": "id", "columns": live_cols_f},
            {"name": "items", "source": "live_i_v2.csv", "key": "id", "columns": live_cols_i},
        ],
        "live_v2.json",
    )
    assert tables.build_tables(m_v2, work_dir / "live_v2.aaatab")["ok"]

    # Bad reload variants.
    bad_dir = work_dir / "live_bad"
    bad_dir.mkdir(parents=True, exist_ok=True)
    v1_raw = live_path.read_bytes()
    (bad_dir / "empty.aaatab").write_bytes(b"")
    (bad_dir / "truncated_header.aaatab").write_bytes(v1_raw[:40])
    (bad_dir / "truncated_body.aaatab").write_bytes(_rehash_atab(v1_raw[:-40]))
    flipped = bytearray(v1_raw)
    flipped[30] ^= 0x55
    (bad_dir / "flipped.aaatab").write_bytes(bytes(flipped))
    (bad_dir / "bad_magic.aaatab").write_bytes(b"NOPE" + v1_raw[4:])
    bad_ver = bytearray(v1_raw[:-32])
    struct.pack_into("<I", bad_ver, 4, 99)
    (bad_dir / "bad_version.aaatab").write_bytes(_rehash_atab(bytes(bad_ver)))
    (bad_dir / "trailing.aaatab").write_bytes(_rehash_atab(v1_raw[:-32] + b"JUNK"))
    (bad_dir / "nan_float.aaatab").write_bytes(_craft_col_patch_atab(live_path, "items", "float", "<d", float("nan")))
    (bad_dir / "bad_enum.aaatab").write_bytes(_craft_col_patch_atab(live_path, "items", "enum", "<i", 99))
    (bad_dir / "bad_ref.aaatab").write_bytes(_craft_col_patch_atab(live_path, "items", "ref", "<i", 999))
    # A two-row integer index, integer column and two one-byte strings. Exercise malformed
    # indexes and interior offsets independently of the trailer and endpoint checks.
    _write_csv(src_dir / "index.csv", ["id", "name"], [["10", "A"], ["20", "B"]])
    index_cols = [{"name": "id", "type": "int"}, {"name": "name", "type": "string"}]
    index_manifest = _write_manifest(
        src_dir, [{"name": "items", "source": "index.csv", "key": "id", "columns": index_cols}], "index.json"
    )
    index_path = work_dir / "index.aaatab"
    assert tables.build_tables(index_manifest, index_path)["ok"]
    index_body = index_path.read_bytes()[: -tables.SHA256_SIZE]
    data = tables.PREAMBLE_SIZE + tables.PREAMBLE_STRUCT.unpack_from(index_body)[4]
    assert struct.unpack_from("<2q2i2qI3i", index_body, data) == (10, 20, 0, 1, 10, 20, 2, 0, 1, 2)
    for case, offset, fmt, values in (
        ("swapped_rows", 16, "<2i", (1, 0)),
        ("invalid_row", 16, "<i", (2,)),
        ("unsorted", 0, "<2q2i", (20, 10, 1, 0)),
        ("bad_offset", 48, "<i", (3,)),
    ):
        broken = bytearray(index_body)
        struct.pack_into(fmt, broken, data + offset, *values)
        (bad_dir / f"{case}.aaatab").write_bytes(_rehash_atab(bytes(broken)))
    m_missing_tbl = _write_manifest(
        src_dir,
        [{"name": "factions", "source": "live_f_v1.csv", "key": "id", "columns": live_cols_f}],
        "missing_tbl.json",
    )
    assert tables.build_tables(m_missing_tbl, bad_dir / "missing_table.aaatab")["ok"]

    # 3. Second independent pack for two-instances-at-once test.
    _write_csv(src_dir / "other_i.csv", ["id", "damage"], [["shield", "77"]])
    m_other = _write_manifest(
        src_dir,
        [
            {
                "name": "items",
                "source": "other_i.csv",
                "key": "id",
                "columns": [{"name": "id", "type": "string"}, {"name": "damage", "type": "int"}],
            }
        ],
        "other.json",
    )
    assert tables.build_tables(m_other, work_dir / "other.aaatab")["ok"]

    # 4. 100,000-row string-keyed and int-keyed benchmark packs.
    tiers = ("low", "mid", "high")
    n_rows = 100_000
    with (src_dir / "bench_str.csv").open("w", encoding="utf-8", newline="") as fh:
        w = csv.writer(fh, lineterminator="\n")
        w.writerow(["id", "score", "weight", "enabled", "tier"])
        for i in range(n_rows):
            w.writerow(
                [
                    f"row_{i:06d}",
                    str((i * 17 + 5) % 100000),
                    f"{(i % 1000) * 0.25:.2f}",
                    "1" if i % 3 == 0 else "0",
                    tiers[i % 3],
                ]
            )
    m_str = _write_manifest(
        src_dir,
        [
            {
                "name": "bench_str",
                "source": "bench_str.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "string"},
                    {"name": "score", "type": "int", "min": 0, "max": 100000},
                    {"name": "weight", "type": "float", "min": 0.0, "max": 1000.0},
                    {"name": "enabled", "type": "bool"},
                    {"name": "tier", "type": "enum", "values": ["low", "mid", "high"]},
                ],
            }
        ],
        "bench_str.json",
    )
    str_built = tables.build_tables(m_str, work_dir / "scale_str_100k.aaatab")
    assert str_built["ok"]

    with (src_dir / "bench_int.csv").open("w", encoding="utf-8", newline="") as fh:
        w = csv.writer(fh, lineterminator="\n")
        w.writerow(["id", "score", "weight", "enabled"])
        for i in range(n_rows):
            w.writerow(
                [str(i * 10 + 7), str((i * 17 + 5) % 100000), f"{(i % 1000) * 0.25:.2f}", "1" if i % 3 == 0 else "0"]
            )
    m_int = _write_manifest(
        src_dir,
        [
            {
                "name": "bench_int",
                "source": "bench_int.csv",
                "key": "id",
                "columns": [
                    {"name": "id", "type": "int"},
                    {"name": "score", "type": "int", "min": 0, "max": 100000},
                    {"name": "weight", "type": "float", "min": 0.0, "max": 1000.0},
                    {"name": "enabled", "type": "bool"},
                ],
            }
        ],
        "bench_int.json",
    )
    int_built = tables.build_tables(m_int, work_dir / "scale_int_100k.aaatab")
    assert int_built["ok"]

    return {
        "quoted_desc": quoted_desc,
        "i18n_name": i18n_name,
        "roundtrip_sha256": rt_built["sha256"],
        "str_bytes": str_built["bytes"],
        "int_bytes": int_built["bytes"],
    }


@pytest.fixture(scope="module")
def godot_data_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[dict[str, Any], dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_data")
    expected = _prepare_godot_fixtures(work_dir)
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_data/aaa_data_check.gd", [str(work_dir)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD DATA "))
    summary = dict(json.loads(line[len("BUILD DATA ") :]))
    assert summary["ok"] is True
    report = dict(json.loads((work_dir / str(summary["report"])).read_text(encoding="utf-8")))
    assert summary["load_ms"] == report["load_ms"] and summary["lookup_us"] == report["lookup_us"]
    assert summary["memory_bytes"] == report["memory_bytes"] and summary["cpu_ms"] == report["cpu_ms"]
    return expected, report


@pytest.mark.godot
def test_godot_roundtrip_quoting_languages_and_refs(godot_data_report: tuple[dict[str, Any], dict[str, Any]]) -> None:
    expected, report = godot_data_report
    rt = report["roundtrip"]
    assert rt["ok"] is True
    assert rt["sha256"] == expected["roundtrip_sha256"]
    assert rt["enum_isolated"] is True
    assert rt["same_sibling_handle"] is True
    assert rt["tables"] == ["delim_keys", "empty_tbl", "factions", "items", "levels"]
    assert rt["quoted_row"]["name"] == expected["quoted_desc"]
    assert rt["quoted_row"]["damage"] == 120 and rt["quoted_row"]["weight"] == 3.25
    assert rt["quoted_row"]["active"] is True and rt["quoted_row"]["rarity"] == "epic"
    assert rt["quoted_row"]["faction"] == "guild"
    assert rt["i18n_row"]["id"] == "日本語_key" and rt["i18n_row"]["name"] == expected["i18n_name"]
    assert rt["faction_ref"]["label"] == 'Merchants, "East" Wing' and rt["faction_ref"]["hostile"] is False
    assert rt["self_ref_id"] == "日本語_key"
    assert rt["empty_ref_is_empty"] is True
    assert rt["big_int_exact"] is True and rt["neg_int_exact"] is True
    assert rt["delim_key_roundtrip"] is True and rt["delim_flag_false"] is True
    assert rt["edge_ok"] is True and rt["summary_loaded"] is True


@pytest.mark.godot
def test_godot_live_reload_bad_reload_preservation_and_two_instances(
    godot_data_report: tuple[dict[str, Any], dict[str, Any]],
) -> None:
    _, report = godot_data_report
    rel = report["reload"]
    assert rel["ok"] is True and rel["unchanged_skipped"] is True

    expected_bad_codes = {
        "missing": "not_found",
        "empty": "truncated",
        "truncated_header": "truncated",
        "truncated_body": "truncated",
        "flipped": "checksum_mismatch",
        "bad_magic": "bad_magic",
        "bad_version": "unsupported_version",
        "trailing": "trailing_data",
        "nan_float": "non_finite",
        "bad_enum": "corrupt_column",
        "bad_ref": "corrupt_column",
        "swapped_rows": "corrupt_column",
        "invalid_row": "corrupt_column",
        "unsorted": "corrupt_column",
        "bad_offset": "corrupt_column",
        "missing_table": "missing_table",
    }
    for case_name, code in expected_bad_codes.items():
        got = rel["bad_results"][case_name]
        assert got["ok"] is False and got["code"] == code and got["preserved"] is True, (case_name, got)

    assert rel["same_size_matches_len"] is True and rel["same_size_reloaded"] is True and rel["same_size_damage"] == 77
    assert rel["v2_ok"] is True and rel["v2_generation"] == 3
    assert rel["v2_damage"] == 90 and rel["v2_new_item_damage"] == 140
    assert rel["v2_faction_label"] == "Guild v2" and rel["v2_ref_label"] == "Order v2"
    assert rel["items_gens"] == [2, 3] and rel["factions_gens"] == [2, 3]
    assert rel["reentrant_code"] == "reload_in_progress"
    assert rel["seen_damage_in_cb"] == 90 and rel["seen_faction_in_cb"] == "Guild v2"

    two = report["two_instances"]
    assert two["loaded_both"] is True and two["reload_t1_ok"] is True and two["rebind_ok"] is True
    assert two["t1_damage"] == 90 and two["t2_damage"] == 77
    assert two["t1_has_shield"] is False and two["t2_has_sword"] is False
    assert two["t1_gen"] == 2 and two["t2_gen"] == 1
    assert two["t1_events"] == 1 and two["t2_events"] == 0


@pytest.mark.godot
def test_godot_100k_load_lookup_and_zero_idle_cost(godot_data_report: tuple[dict[str, Any], dict[str, Any]]) -> None:
    _, report = godot_data_report
    s_str = report["scale_str"]
    s_int = report["scale_int"]
    idle = report["idle"]

    # Limits: 100,000 rows load in 100 ms (test allows 2x = 200 ms), lookup in 1 us (test allows 2x = 2 us).
    assert s_str["ok"] is True and s_str["rows"] == 100_000
    assert s_str["matched"] == s_str["probe_count"] == 10_000 and s_str["spot_ok"] is True
    assert s_str["load_median_ms"] <= 200.0, f"100k string-key load took {s_str['load_median_ms']} ms (limit 200 ms)"
    assert s_str["lookup_us"] <= 2.0, f"100k string-key lookup took {s_str['lookup_us']} us (limit 2.0 us)"

    assert s_int["ok"] is True and s_int["rows"] == 100_000
    assert s_int["matched"] == s_int["probe_count"] == 10_000 and s_int["missing_ok"] is True
    assert s_int["load_median_ms"] <= 200.0, f"100k int-key load took {s_int['load_median_ms']} ms (limit 200 ms)"
    assert s_int["lookup_us"] <= 2.0, f"100k int-key lookup took {s_int['lookup_us']} us (limit 2.0 us)"

    assert (
        idle["still_loaded"] is True
        and idle["is_refcounted"] is True
        and idle["added_nodes"] == 0
        and idle["added_process_connections"] == 0
        and idle["idle_cpu_ms"] <= 1.0
        and idle["idle_alloc_bytes"] <= 4096
    )
    print(
        f"100k str: load={s_str['load_ms']:.2f} ms (med {s_str['load_median_ms']:.2f}), "
        f"lookup={s_str['lookup_us']:.3f} us, mem={s_str['memory_bytes']} B | "
        f"100k int: load={s_int['load_ms']:.2f} ms, lookup={s_int['lookup_us']:.3f} us"
    )
