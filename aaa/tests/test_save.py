"""Save and world state framework (addons/aaa_save/: save_file.gd, save_migrations.gd, world_state.gd)."""

from __future__ import annotations

import hashlib
import json
import random
import struct
import zlib
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
MAGIC = b"AAAS"
CODEC_DEFLATE = 1
TAG_FLOAT, TAG_STRING, TAG_ARRAY, TAG_PACKED_BYTE = 3, 4, 24, 25


def _run_save_check(settings: Settings, work_dir: Path, mode: str) -> dict[str, Any]:
    # Forward slashes, as Godot names a loaded scene: the allow list compares the names.
    lines = Platform(settings).build("res://addons/aaa_save/save_check.gd", [work_dir.as_posix(), mode])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD SAVE "))
    return dict(json.loads(line[len("BUILD SAVE ") :]))


def _pack_valid_container(
    sections: list[tuple[str, bytes]],
    *,
    raw_len_override: int | None = None,
    comp_len_override: int | None = None,
) -> bytes:
    """Builds a checksummed AAAS container in Python (zlib codec) to test Godot against crafted untrusted input."""
    gv = b"1.0.0"
    hdr = b'{"label":"attack","play_time":0.0,"thumbnail_size":[0,0],"time":1700000000}'
    prefix = (
        MAGIC
        + struct.pack("<IH", 1, len(gv))
        + gv
        + struct.pack("<I", len(hdr))
        + hdr
        + struct.pack("<I", len(sections))
    )
    out = bytearray(prefix + hashlib.sha256(prefix).digest())
    for name, raw in sections:
        nb = name.encode("utf-8")
        comp = zlib.compress(raw) if raw else b""
        raw_len = len(raw) if raw_len_override is None else raw_len_override
        comp_len = len(comp) if comp_len_override is None else comp_len_override
        meta = struct.pack("<H", len(nb)) + nb + struct.pack("<III", CODEC_DEFLATE, raw_len, comp_len)
        out += meta + hashlib.sha256(meta + comp).digest() + comp
    return bytes(out)


def _prepare_fuzz_files(work_dir: Path, source_path: Path) -> None:
    """Writes 200 cut positions, 200 seeded byte flips (each with .bak.1) and 2 GiB declared-length attack files."""
    fuzz_dir = work_dir / "fuzz"
    fuzz_dir.mkdir(parents=True, exist_ok=True)
    raw = source_path.read_bytes()
    assert len(raw) >= 250

    cuts = sorted({round(i * (len(raw) - 1) / 199) for i in range(200)})
    while len(cuts) < 200:
        cuts.append(next(p for p in range(len(raw)) if p not in cuts))
    truncations: list[str] = []
    for idx, pos in enumerate(cuts[:200]):
        p = fuzz_dir / f"trunc_{idx:03d}.aaasave"
        p.write_bytes(raw[:pos])
        (fuzz_dir / f"trunc_{idx:03d}.aaasave.bak.1").write_bytes(raw)
        truncations.append(str(p))

    rng = random.Random(2026)
    flips: list[str] = []
    for idx, pos in enumerate(rng.sample(range(len(raw)), 200)):
        mut = bytearray(raw)
        mut[pos] ^= rng.randint(1, 255)
        p = fuzz_dir / f"flip_{idx:03d}.aaasave"
        p.write_bytes(bytes(mut))
        (fuzz_dir / f"flip_{idx:03d}.aaasave.bak.1").write_bytes(raw)
        flips.append(str(p))

    attacks_raw = {
        "huge_header_len": MAGIC + struct.pack("<IHI", 1, 0, 0x7FFFFFFF) + b"\x00" * 64,
        "huge_section_count": MAGIC
        + struct.pack("<IHI", 1, 0, 2)
        + b"{}"
        + struct.pack("<I", 0x7FFFFFFF)
        + b"\x00" * 32,
        "huge_raw_len": _pack_valid_container([("s", b"\x00")], raw_len_override=0x7FFFFFFF),
        "huge_comp_len": _pack_valid_container([("s", b"\x00")], comp_len_override=0x7FFFFFFF),
        "huge_inner_array": _pack_valid_container([("s", struct.pack("<BI", TAG_ARRAY, 0x7FFFFFFF))]),
        "huge_inner_bytes": _pack_valid_container([("s", struct.pack("<BI", TAG_PACKED_BYTE, 0x7FFFFFFF))]),
        "huge_inner_string": _pack_valid_container([("s", struct.pack("<BI", TAG_STRING, 0x7FFFFFFF))]),
        "inner_nan": _pack_valid_container([("s", struct.pack("<Bd", TAG_FLOAT, float("nan")))]),
        "inner_bad_tag": _pack_valid_container([("s", bytes([0xFE]))]),
        "inner_deep_nest": _pack_valid_container([("s", struct.pack("<BI", TAG_ARRAY, 1) * 80 + b"\x00")]),
        "trailing_garbage": raw + b"JUNK",
    }
    attacks: dict[str, str] = {}
    for name, data in attacks_raw.items():
        p = fuzz_dir / f"atk_{name}.aaasave"
        p.write_bytes(data)
        attacks[name] = str(p)
    (fuzz_dir / "manifest.json").write_text(
        json.dumps({"truncations": truncations, "flips": flips, "attacks": attacks}), encoding="utf-8"
    )


@pytest.fixture(scope="module")
def save_reports(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any], dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_save")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    main_report = _run_save_check(settings, work_dir, "main")
    _prepare_fuzz_files(work_dir, work_dir / "variants.aaasave")
    fuzz_report = _run_save_check(settings, work_dir, "fuzz")
    return work_dir, main_report, fuzz_report


@pytest.mark.godot
def test_plain_variant_round_trip_header_layout_and_refusals(
    save_reports: tuple[Path, dict[str, Any], dict[str, Any]],
) -> None:
    work_dir, main, _ = save_reports
    v = main["variants"]
    assert v["saved_ok"] and v["loaded_ok"] and v["header_ok"] and v["mismatches"] == []
    assert v["variant_count"] >= 40 and v["int_max_exact"] and v["int_min_exact"] and v["int_53_plus_1_exact"]
    assert v["unicode_exact"] and v["game_version"] == "2.4.1" and v["format_version"] == 1 and v["section_count"] == 2
    assert v["header"] == {
        "label": "All Types — 日本語",
        "play_time": 421.5,
        "thumbnail_size": [320, 180],
        "time": 1734864000,
    }
    for name, res in v["refused"].items():
        assert not res["ok"] and res["code"] == "encode_error", (name, res)

    # Independently parse the on-disk container and verify header + per-section SHA-256 checksums in Python.
    raw = (work_dir / "variants.aaasave").read_bytes()
    assert raw[:4] == MAGIC
    fmt_ver, gv_len = struct.unpack_from("<IH", raw, 4)
    pos = 10 + gv_len
    gv = raw[10:pos].decode("utf-8")
    (hdr_len,) = struct.unpack_from("<I", raw, pos)
    pos += 4
    hdr_json = json.loads(raw[pos : pos + hdr_len].decode("utf-8"))
    pos += hdr_len
    (sec_count,) = struct.unpack_from("<I", raw, pos)
    pos += 4
    assert (fmt_ver, gv, sec_count, hdr_json) == (1, "2.4.1", 2, v["header"])
    assert raw[pos : pos + 32] == hashlib.sha256(raw[:pos]).digest()
    pos += 32
    names: list[str] = []
    for _ in range(sec_count):
        start = pos
        (nl,) = struct.unpack_from("<H", raw, pos)
        pos += 2
        names.append(raw[pos : pos + nl].decode("utf-8"))
        pos += nl
        _codec, _raw_len, comp_len = struct.unpack_from("<III", raw, pos)
        pos += 12
        meta, sha = raw[start:pos], raw[pos : pos + 32]
        pos += 32
        comp = raw[pos : pos + comp_len]
        pos += comp_len
        assert sha == hashlib.sha256(meta + comp).digest()
    assert names == ["all", "empty"] and pos == len(raw)


@pytest.mark.godot
def test_determinism_cloud_hooks_backups_and_interrupted_writes(
    save_reports: tuple[Path, dict[str, Any], dict[str, Any]],
) -> None:
    work_dir, main, _ = save_reports
    det = main["determinism"]
    bytes_a, bytes_b = (work_dir / "det_a.aaasave").read_bytes(), (work_dir / "det_b.aaasave").read_bytes()
    assert det["ok"] and det["sha_a"] == det["sha_b"] == hashlib.sha256(bytes_a).hexdigest() and bytes_a == bytes_b

    cloud, cloud_path = main["cloud"], work_dir / "cloud.aaasave"
    expected_sha = hashlib.sha256(cloud_path.read_bytes()).hexdigest()
    assert cloud["file_sha256"] == expected_sha and [e["ev"] for e in cloud["events"]] == ["upload", "pull", "loaded"]
    assert cloud["events"][0]["sha256"] == expected_sha and cloud["events"][0]["size"] == cloud_path.stat().st_size
    assert cloud["events"][2]["sha256"] == expected_sha and not cloud["events"][2]["used_backup"]

    b = main["backups"]
    assert b["after_tmp_ok"] and b["after_tmp_gen"] == 4 and not b["after_tmp_used_backup"] and not b["bak3_exists"]
    assert b["header_readable_despite_body_damage"]
    assert b["strict_fail_code"] == "section_checksum_mismatch" and b["strict_fail_section"] == "inventory"
    assert b["rec_bak1_ok"] and b["rec_bak1_used"] and b["rec_bak1_index"] == 1 and b["rec_bak1_gen"] == 3
    assert b["rec_bak1_primary_section"] == "inventory"
    assert b["rec_bak2_ok"] and b["rec_bak2_index"] == 2 and b["rec_bak2_gen"] == 2 and b["rec_bak2_failed_count"] == 1
    assert not b["all_bad_ok"] and b["all_bad_failed_count"] == 2


@pytest.mark.godot
def test_truncations_byte_flips_and_declared_huge_lengths(
    save_reports: tuple[Path, dict[str, Any], dict[str, Any]],
) -> None:
    _, _, fuzz = save_reports
    assert (fuzz["trunc_total"], fuzz["trunc_refused"], fuzz["trunc_restored"]) == (200, 200, 200)
    assert (fuzz["flip_total"], fuzz["flip_refused"], fuzz["flip_restored"]) == (200, 200, 200)
    expected = {
        "huge_header_len": "limit_exceeded",
        "huge_section_count": "limit_exceeded",
        "huge_raw_len": "limit_exceeded",
        "huge_comp_len": "limit_exceeded",
        "huge_inner_array": "limit_exceeded",
        "huge_inner_bytes": "limit_exceeded",
        "huge_inner_string": "limit_exceeded",
        "inner_nan": "nan_float",
        "inner_bad_tag": "unknown_tag",
        "inner_deep_nest": "limit_exceeded",
        "trailing_garbage": "trailing_data",
    }
    for name, code in expected.items():
        got = fuzz["attacks"][name]
        assert not got["ok"] and got["code"] == code, (name, got)
    assert fuzz["peak_delta_bytes"] < 16 * 1024 * 1024, fuzz["peak_delta_bytes"]


@pytest.mark.godot
def test_migrations_v1_through_v4_and_world_state_with_5000_nodes(
    save_reports: tuple[Path, dict[str, Any], dict[str, Any]],
) -> None:
    work_dir, main, _ = save_reports
    m = main["migrations"]
    for ver, steps in (("1", [1, 2, 3]), ("2", [2, 3]), ("3", [3]), ("4", [])):
        got = m["versions"][ver]
        assert got["ok"] and got["steps_run"] == steps and got["health"] == 75 and got["max_health"] == 100
        assert got["stamina"] == 100.0 and got["pos"] == [2.0, 3.0, -4.0]
        assert got["items"] == ["key", "lamp"] and got["coins"] == 120 and got["door_open"]
    assert m["rewrite_ok"]
    assert (
        not m["missing"]["ok"]
        and m["missing"]["code"] == "missing_step"
        and m["missing"]["from"] == 2
        and m["missing"]["unchanged"]
    )
    assert (
        not m["newer"]["ok"]
        and m["newer"]["code"] == "newer_version"
        and m["newer"]["file_ver"] == 5
        and m["newer"]["unchanged"]
    )
    assert (
        not m["failing"]["ok"]
        and m["failing"]["code"] == "step_failed"
        and m["failing"]["from"] == 2
        and m["failing"]["unchanged"]
    )

    w = main["world"]
    assert w["diff_ok"] and w["applied_ok"] and w["restored_matches_original"] and w["resaved_sha_matches"]
    assert set(w["changed_keys"]) == {"a_1", "a_4", "unknown_shrine"} and w["removed"] == ["a_2", "unknown_barrel"]
    assert (
        set(w["spawned_keys"]) == {"spawn_1", "spawn_2"} and w["only_one_field_in_a1_patch"] and w["unset_in_a4_patch"]
    )
    assert w["unknown_ids_reported"] == ["unknown_barrel", "unknown_shrine"]
    assert w["unknown_shrine_preserved"] and w["unknown_barrel_preserved"]
    assert (work_dir / "world.aaasave").read_bytes() == (work_dir / "world_resaved.aaasave").read_bytes()
    assert (
        w["disallowed_scene_code"] == "disallowed_scene"
        and w["bad_parent_code"] == "invalid_parent"
        and w["untouched_after_refusal"]
    )

    s = main["scale_5000"]
    assert s["save_ok"] and s["load_ok"] and s["apply_ok"] and s["matched"] == s["count"] == 5000
    print(f"5,000 nodes: save={s['save_ms']:.2f} ms, load={s['load_ms']:.2f} ms, size={s['bytes']} B")


@pytest.mark.godot
def test_world_state_removed_subtrees_atomic_refusals_conflicts_and_duplicate_names(
    save_reports: tuple[Path, dict[str, Any], dict[str, Any]],
) -> None:
    _, main, _ = save_reports
    edge = main["world_edge_cases"]

    # Defect 1: removing a saved parent whose children/grandchildren are also saved (and changed entries under a
    # removed parent) works cleanly both outside and inside the SceneTree.
    for mode in ("out_tree", "in_tree"):
        d1 = edge["removed_subtree"][mode]
        assert d1["rm_ok"] and d1["rm_matches"] and d1["rm_unknown"] == [], (mode, d1)
        assert d1["rm_list"] == ["child_item", "grandchild_item", "parent_box"], (mode, d1)
        assert d1["chg_under_removed_ok"], (mode, d1)

    # Defects 2 & 3: invalid parents, non-PackedScene/method-less scenes, parent cycles, ID conflicts, and ambiguous
    # path-only sibling names are all refused BEFORE mutating the scene tree (snapshots before/after match).
    expected_codes = {
        "missing_parent": "missing_parent",
        "removed_parent": "missing_parent",
        "not_packed_scene": "invalid_scene",
        "missing_methods": "invalid_scene",
        "parent_cycle": "invalid_parent",
        "spawn_exists_in_scene": "spawn_id_conflict",
        "spawn_and_changed": "spawn_id_conflict",
        "spawn_and_removed": "spawn_id_conflict",
        "path_name_clash": "name_clash",
    }
    for name, code in expected_codes.items():
        got = edge["atomic_refusals"][name]
        assert not got["ok"] and got["code"] == code and got["untouched"], (name, got)

    # Defect 4: two saved crates with the same name under one parent, each holding a spawned child, round-trip cleanly
    # because spawned children follow their parent spawn's ID even when Godot renames the sibling crate.
    dup = edge["duplicate_names"]
    assert dup["applied_ok"] and dup["restored_matches"], dup
    assert dup["inner_1_parent_id"] == dup["restored_inner_1_parent"] == "crate_1"
    assert dup["inner_2_parent_id"] == dup["restored_inner_2_parent"] == "crate_2"
