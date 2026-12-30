"""Abilities, attributes and effects framework (G29, addons/aaa_abilities/)."""

from __future__ import annotations

import json
import re
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_abilities"
EXPECTED_SCRIPTS = (
    "attribute_set.gd",
    "effect.gd",
    "ability.gd",
    "ability_owner.gd",
    "debug_panel.gd",
    "abilities_check.gd",
)

# 1.0 ms target for 1,000 owners x 5 effects on a 2020 desktop core; tests allow 2x for slow runners.
PERF_TARGET_MS = 1.0
PERF_LIMIT_MS = PERF_TARGET_MS * 2.0


def _run_abilities_check(settings: Settings) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_abilities/abilities_check.gd")["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    marker = "BUILD ABILITIES "
    line = next(entry for entry in lines if entry.startswith(marker))
    return dict(json.loads(line[len(marker) :]))


def test_addon_gdscript_static_integrity_and_no_autoload() -> None:
    """Checks GDScript style, preload paths, signal arities, tabs, no shadowed loops, and no autoload."""
    for name in EXPECTED_SCRIPTS:
        assert (ADDON_DIR / name).is_file(), f"missing {name}"

    project_godot = (ROOT / "game" / "project.godot").read_text(encoding="utf-8")
    assert "aaa_abilities" not in project_godot, "addons/aaa_abilities must not register an autoload"

    signal_arities: dict[str, int] = {}
    preload_re = re.compile(r'preload\("res://([^"]+)"\)')
    sig_re = re.compile(r"^signal\s+(\w+)\(([^)]*)\)")
    emit_re = re.compile(r"\b(\w+)\.emit\(([^)]*)\)")
    for_re = re.compile(r"^(\t+)for\s+(\w+)(?::\s*\w+)?\s+in\b")
    typed_assign_re = re.compile(
        r"\.(granted_tags|required_tags|blocked_tags|cancel_effects_with_tags|"
        r"ability_tags|activation_required_tags|activation_blocked_tags|"
        r"cancel_abilities_with_tags|block_abilities_with_tags)\s*=\s*\["
    )
    forbidden = ("city-of-no-angels", "city_of_no_angels", "cona")

    all_sources: dict[str, str] = {}
    for name in EXPECTED_SCRIPTS:
        text = (ADDON_DIR / name).read_text(encoding="utf-8")
        all_sources[name] = text
        lower = text.lower()
        for word in forbidden:
            assert word not in lower, f"forbidden game reference '{word}' in {name}"

        lines = text.splitlines()
        loop_stack: list[tuple[int, str]] = []
        for lineno, line in enumerate(lines, start=1):
            assert not line.startswith(" "), f"{name}:{lineno} uses spaces instead of tabs"
            assert not typed_assign_re.search(line), f"{name}:{lineno} assigns untyped Array literal to typed Array"
            for match in preload_re.finditer(line):
                target = ROOT / "game" / match.group(1)
                assert target.is_file(), f"{name}:{lineno} broken preload res://{match.group(1)}"
            sig_m = sig_re.match(line)
            if sig_m:
                params = [p.strip() for p in sig_m.group(2).split(",") if p.strip()]
                signal_arities[sig_m.group(1)] = len(params)
            stripped = line.lstrip("\t")
            if stripped and not stripped.startswith("#"):
                indent = len(line) - len(stripped)
                while loop_stack and loop_stack[-1][0] >= indent:
                    loop_stack.pop()
                for_m = for_re.match(line)
                if for_m:
                    var_name = for_m.group(2)
                    outer_vars = {v for _, v in loop_stack}
                    assert var_name not in outer_vars, f"{name}:{lineno} shadows outer loop var '{var_name}'"
                    loop_stack.append((len(for_m.group(1)), var_name))

    for name, text in all_sources.items():
        for lineno, line in enumerate(text.splitlines(), start=1):
            for em in emit_re.finditer(line):
                sig_name = em.group(1)
                if sig_name in signal_arities:
                    args_str = em.group(2).strip()
                    arg_count = 0 if not args_str else args_str.count(",") + 1
                    assert arg_count == signal_arities[sig_name], (
                        f"{name}:{lineno} {sig_name}.emit has {arg_count} args, expected {signal_arities[sig_name]}"
                    )


@pytest.fixture(scope="module")
def abilities_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_abilities")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return _run_abilities_check(settings)


@pytest.mark.godot
def test_1000_effects_reversibility_and_order_independence(abilities_report: dict[str, Any]) -> None:
    rev = abilities_report["thousand_effects"]
    assert rev["applied"] == 1000 and rev["peak_active"] == 1000
    assert rev["peak_speed"] != rev["start"]["speed"], "modifiers must measurably change attributes before removal"
    assert rev["exact_match"] is True
    assert (
        rev["after"]
        == rev["start"]
        == {
            "max_health": 100.0,
            "health": 100.0,
            "mana": 100.0,
            "speed": 10.0,
            "armor": 25.0,
        }
    )
    assert rev["mods_left"] == 0 and rev["tags_left"] == 0 and rev["effects_left"] == 0
    assert rev["processing_after"] is False

    # Independent analytical computation on base speed = 10.0:
    # (10 + (3.1 - 1.7 + 0.3)) * (1 + (0.25 - 0.10)) * (1.2 * 0.75 * 1.1) = 13.32045
    expected_normal = (10.0 + sum(sorted([3.1, -1.7, 0.3]))) * (1.0 + sum(sorted([0.25, -0.10]))) * (0.75 * 1.1 * 1.2)
    ord_rep = abilities_report["order_independence"]
    assert ord_rep["all_normal_exact"] is True
    assert ord_rep["normal_value"] == pytest.approx(expected_normal, abs=1e-12)
    assert ord_rep["all_override_exact"] is True
    assert ord_rep["override_value"] == 47.5


@pytest.mark.godot
def test_stacking_rules_and_abilities_cost_cooldown_tags(abilities_report: dict[str, Any]) -> None:
    st = abilities_report["stacking"]
    assert st["none"]["distinct_handles"] is True
    assert st["none"]["active"] == 2 and st["none"]["armor"] == 35.0

    src = st["by_source"]
    assert src["same_handle"] is True and src["distinct_sources"] is True
    assert src["stacks_a"] == 2 and src["stacks_b"] == 1
    assert src["rem_after_refresh"] == pytest.approx(2.0, abs=1e-6)
    assert src["speed_with_both"] == 16.0
    after_exp = src["after_single_exp"]
    assert after_exp["stacks_a"] == 1 and after_exp["stacks_b"] == 0
    assert after_exp["rem_a"] == pytest.approx(2.0, abs=1e-6)
    assert after_exp["speed"] == 12.0

    tgt = st["by_target_extend_reject"]
    assert tgt["same_handle"] is True and tgt["shield_canceled_on_apply"] is True
    assert tgt["rem_extended"] == pytest.approx(5.0, abs=1e-6)
    assert tgt["speed_2_stacks"] == pytest.approx(10.0 * 0.8 * 0.8, abs=1e-12)
    assert tgt["overflow_handle"] == 0 and tgt["shield_kept_on_reject"] is True
    assert tgt["rem_after_reject"] == pytest.approx(5.0, abs=1e-6)

    nr = st["never_refresh_clear_all"]
    assert nr["stacks"] == 2 and nr["remaining"] == pytest.approx(2.5, abs=1e-6)
    assert nr["active_after_exp"] == 0

    gates = st["gates_and_on_apply"]
    assert gates["blocked_missing_req"] is True and gates["blocked_by_immune"] is True
    assert gates["applied_ok"] is True and gates["hp_on_apply"] == 97.0

    ab = abilities_report["abilities"]
    assert ab["dup_cost_code"] == "insufficient_cost"
    assert ab["missing_req_code"] == "missing_required_tags"
    assert ab["blocked_stun_code"] == "blocked_by_tag"
    assert ab["act_beam_ok"] is True
    assert ab["blocked_move_code"] == "blocked_by_active_ability"
    assert ab["has_cd_tag"] is True
    assert ab["on_cd_code"] == "on_cooldown"
    assert ab["act_int_ok"] is True
    assert ab["beam_active_after_cancel"] is False
    assert ab["dash_after_cancel_ok"] is True
    assert ab["buffed_free_cast_code"] == "insufficient_cost"
    assert ab["cd_after"] == 0.0 and ab["cd_tag_after"] is False
    assert ab["natural_end_ok"] is True and ab["revoked_ok"] is True
    assert ab["final_hp"] == 80.0 and ab["final_mana"] == 20.0


@pytest.mark.godot
def test_clocks_freed_owner_lifecycle_reentrancy_invalid_and_debug(abilities_report: dict[str, Any]) -> None:
    clocks = abilities_report["clocks"]
    # 30, 60 and 144 fps over 3.0s: hand-computed final health = 86.5.
    c30, c144 = clocks["fps_30"], clocks["fps_144"]
    for c in (c30, clocks["fps_60"], c144):
        assert c["poison_ticks"] == 6 and c["regen_ticks"] == 8
        assert c["health"] == pytest.approx(86.5, abs=1e-9)
        assert c["speed"] == 10.0 and c["active_effects"] == 0 and c["processing"] is False
    assert c30["health"] == c144["health"]

    # Chronological parity: single 1.0s jump vs 60x (1/60s) must both yield 96.5.
    assert clocks["jump_1s"]["health"] == pytest.approx(96.5, abs=1e-9)
    assert clocks["fps_60_1s"]["health"] == pytest.approx(96.5, abs=1e-9)
    assert clocks["jump_1s"]["health"] == clocks["fps_60_1s"]["health"]

    # REMOVE_SINGLE + periodic across 2.0s jump: 4 ticks (-10, -10, -5, -5) -> health = 70.0.
    rs = clocks["remove_single_periodic"]
    assert rs["ticks"] == 4 and rs["health"] == pytest.approx(70.0, abs=1e-9) and rs["active"] == 0

    fr = abilities_report["freed_owner"]
    assert fr["source_null_after_free"] is True and fr["freed_source_handle"] == 0
    assert fr["victim_hp"] == 80.0 and fr["victim_active"] == 0
    assert fr["freed_target_code"] == "invalid_target"
    assert fr["mana_untouched"] is True and fr["caster2_active"] == 0

    life = abilities_report["lifecycle"]
    assert life["proc_in_tree"] is True and life["o2_idle"] is True
    assert life["proc_out_tree"] is False and life["proc_reentered"] is True
    assert life["speed_preserved"] is True and life["paused_frozen"] is True
    assert life["resumed_after_unpause"] is True
    assert life["after_clear"] == {
        "o1_active": 0,
        "o1_speed": 10.0,
        "o1_processing": False,
        "o2_armor": 40.0,
        "h1_valid": True,
    }

    reent = abilities_report["reentrancy"]
    assert reent["ticks"] == 1 and reent["removed_seen"] == 1
    assert reent["tick_sim_time"] == pytest.approx(0.5, abs=1e-9)
    assert reent["followup_remaining"] == pytest.approx(1.0, abs=1e-9)
    assert reent["health"] == 95.0 and reent["armor"] == 35.0 and reent["active_effects"] == 1

    inv = abilities_report["invalid_inputs"]
    assert all(inv.values()), inv

    dbg = abilities_report["idle_and_debug"]
    assert dbg["panel_idle_unbound"] is True and dbg["owner_idle_init"] is True
    assert dbg["panel_idle_bound"] is True
    assert dbg["owner_idle_infinite"] is True and dbg["panel_idle_infinite"] is True
    assert dbg["owner_active_timed"] is True and dbg["panel_active_timed"] is True
    assert dbg["panel_idle_hidden"] is True
    assert dbg["owner_idle_after_exp"] is True and dbg["panel_idle_after_exp"] is True
    assert "dbg_hero" in dbg["snapshot"] and "aura_armor" in dbg["snapshot"] and "sprint" in dbg["snapshot"]
    assert dbg["shared_events_shown"] is True and dbg["recent_tail_ok"] is True
    assert dbg["freed_snapshot_ok"] is True


@pytest.mark.godot
def test_coop_save_load_replay_and_1000_owner_budget(abilities_report: dict[str, Any]) -> None:
    coop = abilities_report["coop_save_replay"]
    assert coop["save_load_exact"] is True and coop["chain_ok"] is True
    assert coop["replay_ok"] is True and coop["replay_exact"] is True
    assert coop["extra_replay_ok"] is True
    assert coop["hero_mana"] == 45.0 and coop["hero_health"] == 140.0 and coop["hero_speed"] == 12.5
    assert coop["boss_health"] == 82.0 and coop["boss_armor"] == 15.0
    assert coop["boss_tags"] == ["burning"]
    assert [ev["kind"] for ev in coop["event_list"]] == [
        "activate_ability",
        "activate_ability",
        "activate_ability",
        "add_tag",
        "apply_effect",
        "set_base",
        "cancel_abilities_by_tags",
        "activate_ability",
    ]

    assert set(coop["rates"]) == {"30", "60", "144"}
    for result in coop["rates"].values():
        assert result["save_load_exact"] and result["replay_exact"] and result["replay_ok"]
        for key in ("hero_mana", "hero_health", "hero_speed", "boss_health", "boss_armor", "boss_tags"):
            assert result[key] == coop[key]
        assert [e["kind"] for e in result["event_list"]] == [e["kind"] for e in coop["event_list"]]

    perf = abilities_report["perf"]
    assert perf["owners"] == 1000 and perf["effects_per_owner"] == 5 and perf["active_after_bench"] == 4
    # owners[0]: 190 frames (3.167s) of -1.0 health every 0.5s -> 6 ticks -> base = 94.0; +10 ADD -> 104 clamped to 100.
    assert perf["health_base_after_bench"] == pytest.approx(94.0, abs=1e-9)
    assert perf["health_cur_after_bench"] == pytest.approx(100.0, abs=1e-9)
    assert perf["max_wakes_any_frame"] <= 35, f"unbalanced wake burst: {perf['max_wakes_any_frame']} owners on one tick"
    diag = (
        f"mean={perf['cpu_ms']:.3f} p50={perf['cpu_ms_p50']:.3f} p95={perf['cpu_ms_p95']:.3f} "
        f"p99={perf['cpu_ms_p99']:.3f} max={perf['cpu_ms_max']:.3f}ms "
        f"(max_frame={perf['max_frame_idx']} wakes={perf['max_frame_wakes']} top5={perf['top5_ms']})"
    )
    assert perf["cpu_ms"] <= PERF_LIMIT_MS, f"mean tick over budget: {diag}"
    assert perf["cpu_ms_p95"] <= PERF_LIMIT_MS, f"p95 tick over budget: {diag}"
    # Use p99 (2nd worst of 120 ticks) rather than single-sample wall-clock max so one OS scheduler
    # preemption on a shared runner does not mask real code regressions (still catches any >=2-tick spike).
    assert perf["cpu_ms_p99"] <= PERF_LIMIT_MS * 2.0, f"p99 tick over budget: {diag}"
    assert perf["steady_mem_delta_bytes"] <= 1024, (
        f"static memory grew by {perf['steady_mem_delta_bytes']} B over 60 frames"
    )
    print(f"1,000 owners x 5 effects: {diag}, mem={perf['memory_bytes'] / (1024 * 1024):.2f} MB")


@pytest.mark.godot
def test_cancellation_restore_replay_and_long_steps(abilities_report: dict[str, Any]) -> None:
    edges = abilities_report["edges"]
    assert edges["after_clear"] == 10.0 and edges["no_boost"] and edges["tags_ok"]
    assert edges["loaded"] and edges["capped"] == 50.0
    assert edges["recovered"] == edges["expected"] == 100.0
    assert edges["cycle_rejected"] and edges["cutoff_ok"]
    assert edges["ticks"] == 1100 and edges["finished"]
    assert edges["deferred"] and edges["caught_up"]
    assert edges["exact"] and edges["drained"] and edges["idle"], edges
