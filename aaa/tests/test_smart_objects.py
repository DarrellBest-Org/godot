"""Smart objects (G15): addons/aaa_ai/smart_object.gd and smart_object_index.gd."""

from __future__ import annotations

import json
import os
import re
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_ai"
PROJECT_GODOT = ROOT / "game" / "project.godot"

# Cost limits: 200 queries over 5,000 objects in 1 ms on one 2020 desktop core (test allows 2x).
QUERY_200_LIMIT_MS = 1.0
QUERY_200_TEST_ALLOWANCE_MS = QUERY_200_LIMIT_MS * 2.0
INDEX_5000_MEMORY_LIMIT_BYTES = 4 * 1024 * 1024  # 4 MiB ceiling for indexing 5,000 objects


def _run_smart_object_check(
    settings: Settings, args: list[str] | None = None, *, rendered: bool = False
) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_ai/smart_object_check.gd", args, rendered=rendered)["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    marker = "BUILD SMARTOBJECTS_DEBUG " if rendered else "BUILD SMARTOBJECTS "
    line = next(entry for entry in lines if entry.startswith(marker))
    return dict(json.loads(line[len(marker) :]))


def test_smart_object_addon_is_idle_free_and_game_agnostic() -> None:
    """Static contract check (no Godot needed): files exist, no autoload, no _process on idle nodes, game-agnostic."""
    expected_files = ("smart_object.gd", "smart_object_index.gd", "smart_object_check.gd")
    for name in expected_files:
        assert (ADDON_DIR / name).is_file(), name

    project_text = PROJECT_GODOT.read_text(encoding="utf-8")
    assert "aaa_ai" not in project_text, "smart objects must not register an autoload or project entry"

    for name in ("smart_object.gd", "smart_object_index.gd"):
        src = (ADDON_DIR / name).read_text(encoding="utf-8")
        assert re.search(r"^\s*func\s+_(?:physics_)?process\s*\(", src, re.MULTILINE) is None, (
            f"{name} must not define _process or _physics_process"
        )
        for res_path in re.findall(r"res://[^\s\"']+", src):
            assert res_path.startswith("res://addons/aaa_ai/"), (name, res_path)

    commands_doc = (ROOT / "docs" / "COMMANDS.md").read_text(encoding="utf-8")
    assert "addons/aaa_ai" in commands_doc and "AaaSmartObjectIndex" in commands_doc


def _extract_gd_function(src: str, func_name: str) -> str:
    m = re.search(rf"^func\s+{re.escape(func_name)}\b", src, re.MULTILINE)
    assert m is not None, func_name
    rest = src[m.start() :]
    nxt = re.search(r"^(?:static\s+)?func\s+", rest[1:], re.MULTILINE)
    return rest if nxt is None else rest[: nxt.start() + 1]


def test_gdscript_indentation_and_hot_path_allocations() -> None:
    """Static GDScript audit (no Godot needed): catches missing block indentation and hot-path allocations."""
    block_opener = re.compile(r"^\t*(?:if|elif|else|for|while|match|func|static\s+func|class|set|get)\b.*:\s*$")
    for name in ("smart_object.gd", "smart_object_index.gd", "smart_object_check.gd"):
        lines = (ADDON_DIR / name).read_text(encoding="utf-8").splitlines()
        for idx_line, raw in enumerate(lines):
            code = raw.split("#", 1)[0].rstrip()
            if not block_opener.match(code):
                continue
            indent = len(raw) - len(raw.lstrip("\t"))
            for nxt_line in range(idx_line + 1, len(lines)):
                nxt_code = lines[nxt_line].split("#", 1)[0].strip()
                if not nxt_code:
                    continue
                nxt_indent = len(lines[nxt_line]) - len(lines[nxt_line].lstrip("\t"))
                assert nxt_indent > indent, (
                    f"{name}:{nxt_line + 1}: expected indented block after '{code.strip()}' at line {idx_line + 1}"
                )
                break

    idx_src = (ADDON_DIR / "smart_object_index.gd").read_text(encoding="utf-8")
    for fn_name in ("query_into", "query_nearest"):
        body = _extract_gd_function(idx_src, fn_name)
        assert "PackedStringArray()" not in body and "[]" not in body, (fn_name, body)

    core_body = _extract_gd_function(idx_src, "_query_core")
    hot_path = core_body.split("if _stale_count == 0:", 1)[0]
    for forbidden in ("PackedStringArray()", "PackedInt32Array()", "PackedFloat64Array()", "= []"):
        assert forbidden not in hot_path, (forbidden, hot_path)


@pytest.fixture(scope="module")
def smart_object_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_smart_objects")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return _run_smart_object_check(settings)


@pytest.mark.godot
def test_slots_tags_poses_and_zero_idle_cost(smart_object_report: dict[str, Any]) -> None:
    sp = smart_object_report["slots_and_poses"]
    assert not sp["idle_processing"]
    assert not sp["idle_notify_before"]
    assert sp["notify_while_registered"]
    assert not sp["notify_after_unreg"]
    assert sp["idempotent_same"]
    assert sp["pose_err_m"] < 1e-4 and sp["enter_err_m"] < 1e-4 and sp["exit_err_m"] < 1e-4 and sp["fwd_err"] < 1e-4
    assert sp["sit_count"] == 2 and sp["rest_count"] == 1 and sp["rest_handle_matches"] and sp["unknown_count"] == 0
    assert sp["claimed_ok"] and sp["disabled_reason"] == ["disabled"]
    assert sp["disabled_state"] == 3 and sp["after_disable_count"] == 1 and not sp["claim_while_disabled"]
    assert sp["reenabled_state"] == 0 and not sp["stale_handle_valid"]


@pytest.mark.godot
def test_two_agents_never_hold_one_slot(smart_object_report: dict[str, Any]) -> None:
    ex = smart_object_report["exclusivity"]
    assert ex["a_claim"] and not ex["b_claim_while_claimed"] and not ex["a_double_claim"]
    assert not ex["b_use_refused"] and not ex["b_release_refused"] and ex["owner_still_a"]
    assert ex["a_use"] and not ex["b_claim_while_used"] and not ex["b_release_while_used"] and ex["state_used"]
    assert ex["a_release"] and ex["b_claim_after_release"] and ex["owner_now_b"]
    assert ex["stress_double_holds"] == 0


@pytest.mark.godot
def test_freed_agent_and_claim_timeouts_release_slots(smart_object_report: dict[str, Any]) -> None:
    fa = smart_object_report["freed_agent"]
    assert fa["c1"] and fa["found_while_held"] == 0 and fa["found_after_free_ok"] and fa["reclaimed_1"]
    assert fa["c2"] and fa["pruned_used"] == 1 and fa["state_after_used_free"] == 0
    assert fa["c3"] and fa["state_after_ref_drop"] == 0 and fa["reclaimed_3"]
    assert fa["freed_reason_count"] == 3

    to = smart_object_report["timeout"]
    assert to["exp_before"] == 0 and to["state_at_4_5"] == 1 and to["b_blocked_at_4_5"]
    assert to["exp_after"] == 1 and to["state_at_5_1"] == 0 and to["b_claimed_after"]
    assert to["renewed"] and to["still_held_after_renew"] and to["expired_after_renew"]
    assert to["used_survives_100s"] and to["use_timeout_expired"]
    assert to["timeout_reason_count"] == 3


@pytest.mark.godot
def test_deterministic_query_order_and_moving_objects(smart_object_report: dict[str, Any]) -> None:
    det = smart_object_report["determinism"]
    expected_ties = ["Tie_0", "Tie_1", "Tie_2", "Tie_3"]
    assert det["tie_order_run1"] == expected_ties and det["tie_order_run2"] == expected_ties
    assert det["cross_run_mismatches"] == 0 and det["brute_mismatches"] == 0

    mv = smart_object_report["moving_objects"]
    assert mv["found_at_start"] and mv["old_empty_move1"] and mv["new_found_move1"]
    assert mv["mid_empty_move2"] and mv["new_found_move2"]
    assert mv["veh_old_empty"] and mv["veh_new_found"] and mv["veh_pose_err_m"] < 1e-4
    assert mv["gp_old_empty"] and mv["gp_new_found"]
    assert mv["veh_exit_old_empty"] and mv["veh_exit_local_found"]
    assert mv["place_old_empty"] and mv["place_new_found"]
    assert mv["loose_old_empty"] and mv["loose_new_found"]
    assert not mv["after_obj_free_valid"] and mv["after_obj_free_hits"] == 0 and mv["active_after_obj_free"] == 0


@pytest.mark.godot
def test_reentrant_slot_released_listeners(smart_object_report: dict[str, Any]) -> None:
    ownership = smart_object_report["ownership"]
    assert set(ownership) == {"retired", "isolated", "unique", "stayed", "kept", "agents", "frozen"}
    assert all(ownership.values()), ownership
    reent = smart_object_report["reentrancy"]
    assert reent["query_reent_ok"]
    assert reent["unreg_reent_ok"]
    assert reent["prune_reent_ok"]
    assert reent["rel_all_reent_ok"]
    assert reent["stale_unreg_ok"]
    assert reent["predelete_detached"]
    assert reent["rereg_after_drop"]


@pytest.mark.godot
def test_large_nonfinite_queries_and_cell_size_rehash(smart_object_report: dict[str, Any]) -> None:
    eq = smart_object_report["edge_queries"]
    assert not eq["nan_claim"] and not eq["inf_claim"]
    assert eq["nonfinite_all_empty"]
    assert eq["huge_radius_matches"] and eq["huge_radius_ms"] < 5.0
    assert eq["rehash_mismatches"] == 0


@pytest.mark.godot
def test_5000_objects_200_queries_cost_limit_and_debug_mesh(smart_object_report: dict[str, Any]) -> None:
    sc = smart_object_report["scale_5000"]
    assert sc["objects"] == 5000 and sc["queries"] == 200
    assert sc["brute_mismatches"] == 0
    assert sc["total_hits"] > 0 and sc["into_hits"] == sc["total_hits"] and sc["near_hits"] > 0
    for metric in ("cpu_ms", "cpu_into_ms", "cpu_nearest_ms"):
        passes = sc["passes_ms"][metric]
        assert len(passes) == 5 and all(ms >= 0 for ms in passes)
        assert sc[metric] == pytest.approx(min(passes), abs=0.0005)
        print(f"{metric} passes (ms): {passes}")
    assert smart_object_report["cpu_ms"] <= QUERY_200_TEST_ALLOWANCE_MS, sc
    assert smart_object_report["cpu_into_ms"] <= QUERY_200_TEST_ALLOWANCE_MS, sc
    assert smart_object_report["cpu_nearest_ms"] <= QUERY_200_TEST_ALLOWANCE_MS, sc
    assert smart_object_report["memory_bytes"] < INDEX_5000_MEMORY_LIMIT_BYTES, sc
    assert sc["node_index_memory_bytes"] < INDEX_5000_MEMORY_LIMIT_BYTES and sc["node_count_ok"], sc
    assert sc["alloc_nearest_bytes"] == 0 and sc["alloc_into_bytes"] <= 1024, sc
    print(
        f"smart_objects 5,000 objs / 200 queries: query={sc['cpu_ms']:.3f} ms, "
        f"query_into={sc['cpu_into_ms']:.3f} ms, query_nearest={sc['cpu_nearest_ms']:.3f} ms, "
        f"load={sc['load_ms']:.2f} ms, places_mem={sc['memory_bytes'] / (1024 * 1024):.2f} MiB, "
        f"node_idx_mem={sc['node_index_memory_bytes'] / (1024 * 1024):.2f} MiB"
    )

    dbg = smart_object_report["debug_view"]
    assert dbg["has_free"] and dbg["has_claimed"] and dbg["has_used"] and dbg["has_disabled"], dbg
    assert dbg["has_enter"] and dbg["has_exit"] and dbg["used_gone_after_release"], dbg
    assert dbg["updated_counts"]["free"] == 2 and dbg["updated_counts"]["claimed"] == 1
    assert dbg["updated_counts"]["used"] == 0 and dbg["updated_counts"]["disabled"] == 1
    assert dbg["updated_counts"]["triangles"] > 0


@pytest.mark.godot
@pytest.mark.render
def test_smart_objects_debug_view_picture(settings: Settings, tmp_path: Path) -> None:
    keep = os.environ.get("AAA_KEEP_PICTURES", "").strip()
    out_dir = Path(keep) if keep else tmp_path
    out_dir.mkdir(parents=True, exist_ok=True)
    report = _run_smart_object_check(settings, ["debug", str(out_dir)], rendered=True)
    counts = report["counts"]
    assert counts["free"] == 4 and counts["claimed"] == 4 and counts["used"] == 4 and counts["triangles"] > 0

    img_path = Path(report["image"])
    assert img_path.is_file(), img_path
    img = Image.open(img_path).convert("RGB")
    assert img.size == (1280, 720), img.size
    arr = np.asarray(img, dtype=np.float32) / 255.0
    r, g, b = arr[:, :, 0], arr[:, :, 1], arr[:, :, 2]

    # Verify distinct green (free), amber (claimed) and red (used) slot markers appear visibly in the frame.
    green_px = int(((g > 0.55) & (r < 0.35) & (b < 0.45)).sum())
    amber_px = int(((r > 0.70) & (g > 0.45) & (b < 0.30)).sum())
    red_px = int(((r > 0.65) & (g < 0.35) & (b < 0.35)).sum())
    assert green_px >= 400 and amber_px >= 400 and red_px >= 400, (green_px, amber_px, red_px)
