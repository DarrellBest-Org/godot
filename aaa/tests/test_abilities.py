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
        # Track active `for` loop variables by indentation depth to catch shadowed inner `for` vars.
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

    # Verify every signal `.emit(...)` matches its declared arity.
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

    # Independent analytical computation for order-independence test on base speed = 10.0:
    # ADD: 3.1 - 1.7 + 0.3 = 1.7 -> base + add = 11.7
    # PERCENT_ADD: 0.25 - 0.10 = 0.15 -> factor 1.15
    # MULTIPLY: 1.2 * 0.75 * 1.1 = 0.99
    # Result = 11.7 * 1.15 * 0.99 = 13.32045
    expected_normal = (10.0 + sum(sorted([3.1, -1.7, 0.3]))) * (1.0 + sum(sorted([0.25, -0.10]))) * (0.75 * 1.1 * 1.2)
    ord_rep = abilities_report["order_independence"]
    assert ord_rep["all_normal_exact"] is True
    assert ord_rep["normal_value"] == pytest.approx(expected_normal, abs=1e-12)
    # Highest (priority, value) override among (1, 99.0), (5, 33.0), (5, 47.5) is 47.5.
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
    # base 10 + 2*2 (caster_a) + 1*2 (caster_b) = 16
    assert src["speed_with_both"] == 16.0
    after_exp = src["after_single_exp"]
    assert after_exp["stacks_a"] == 1 and after_exp["stacks_b"] == 0
    assert after_exp["rem_a"] == pytest.approx(2.0, abs=1e-6)
    assert after_exp["speed"] == 12.0

    tgt = st["by_target_extend_reject"]
    assert tgt["same_handle"] is True
    assert tgt["rem_extended"] == pytest.approx(5.0, abs=1e-6)
    assert tgt["speed_2_stacks"] == pytest.approx(10.0 * 0.8 * 0.8, abs=1e-12)
    assert tgt["overflow_handle"] == 0
    assert tgt["rem_after_reject"] == pytest.approx(5.0, abs=1e-6)

    nr = st["never_refresh_clear_all"]
    assert nr["stacks"] == 2 and nr["remaining"] == pytest.approx(2.5, abs=1e-6)
    assert nr["active_after_exp"] == 0

    ab = abilities_report["abilities"]
    assert ab["blocked_stun_code"] == "blocked_by_tag"
    assert ab["act_beam_ok"] is True
    assert ab["blocked_move_code"] == "blocked_by_active_ability"
    assert ab["has_cd_tag"] is True
    assert ab["on_cd_code"] == "on_cooldown"
    assert ab["act_int_ok"] is True
    assert ab["beam_active_after_cancel"] is False
    assert ab["dash_after_cancel_ok"] is True
    assert ab["no_mana_code"] == "insufficient_cost"
    assert ab["cd_after"] == 0.0 and ab["cd_tag_after"] is False
    assert ab["final_hp"] == 80.0 and ab["final_mana"] == 5.0


@pytest.mark.godot
def test_clocks_freed_owner_lifecycle_reentrancy_invalid_and_debug(abilities_report: dict[str, Any]) -> None:
    # 30 fps vs 144 fps parity:
    # poison: 3.0s, period 0.5s -> 6 ticks of -4.0 = -24.0
    # regen:  2.0s, period 0.25s -> 8 ticks of +1.5 = +12.0 (clamped at max_health=100 while HP is full!)
    # Trace exact clamping (max_health = 100.0):
    # t=0.25 regen(+1.5 -> 100), t=0.50 poison(-4 -> 96) + regen(+1.5 -> 97.5),
    # t=0.75 regen(+1.5 -> 99.0), t=1.00 poison(-4 -> 95.0) + regen(+1.5 -> 96.5),
    # t=1.25 regen(+1.5 -> 98.0), t=1.50 poison(-4 -> 94.0) + regen(+1.5 -> 95.5),
    # t=1.75 regen(+1.5 -> 97.0), t=2.00 poison(-4 -> 93.0) + regen(+1.5 -> 94.5),
    # t=2.50 poison(-4 -> 90.5), t=3.00 poison(-4 -> 86.5).
    c30, c144 = abilities_report["clocks"]["fps_30"], abilities_report["clocks"]["fps_144"]
    for c in (c30, c144):
        assert c["poison_ticks"] == 6 and c["regen_ticks"] == 8
        assert c["health"] == pytest.approx(86.5, abs=1e-9)
        assert c["speed"] == 10.0 and c["active_effects"] == 0 and c["processing"] is False
    assert c30["health"] == c144["health"]

    fr = abilities_report["freed_owner"]
    assert fr["source_null_after_free"] is True
    assert fr["victim_hp"] == 80.0 and fr["victim_active"] == 0
    assert fr["freed_target_code"] == "invalid_target" and fr["mana_untouched"] is True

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
    assert reent["ticks"] == 1 and reent["followup_applied"] is True and reent["removed_seen"] == 1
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
    assert dbg["freed_snapshot_ok"] is True


@pytest.mark.godot
def test_coop_save_load_replay_and_1000_owner_budget(abilities_report: dict[str, Any]) -> None:
    coop = abilities_report["coop_save_replay"]
    assert coop["save_load_exact"] is True
    assert coop["replay_ok"] is True and coop["replay_exact"] is True
    # Hand-computed co-op timeline at t = 2.5s:
    # hero mana: 100 - 15 (rally) - 20 (fireball @ 0.0) - 20 (fireball @ 1.5) = 45.0
    # hero speed: 10.0 * (1 + 0.25) = 12.5
    # boss health: 100 - 6 (tick @ 1.0, 1 stack) - 12 (tick @ 2.0, 2 stacks) = 82.0
    # boss armor: 25 - 2 * 5 = 15.0
    assert coop["hero_mana"] == 45.0 and coop["hero_speed"] == 12.5
    assert coop["boss_health"] == 82.0 and coop["boss_armor"] == 15.0
    assert coop["boss_tags"] == ["burning"]
    assert len(coop["event_list"]) == 3
    assert [ev["kind"] for ev in coop["event_list"]] == ["activate_ability", "activate_ability", "activate_ability"]

    perf = abilities_report["perf"]
    assert perf["owners"] == 1000 and perf["effects_per_owner"] == 5 and perf["active_after_bench"] == 5
    # owners[0] runs 180 frames (3.0 s) of -1.0 health every 0.5 s -> 6 ticks -> 94.0 health.
    assert perf["health_after_bench"] == pytest.approx(94.0, abs=1e-9)
    assert perf["cpu_ms"] <= PERF_LIMIT_MS, f"mean tick {perf['cpu_ms']:.3f} ms > {PERF_LIMIT_MS} ms"
    assert perf["cpu_ms_max"] <= PERF_LIMIT_MS * 2.0, f"worst tick {perf['cpu_ms_max']:.3f} ms over budget"
    assert perf["steady_mem_delta_bytes"] <= 1024, (
        f"per-frame allocation detected: {perf['steady_mem_delta_bytes']} B over 60 frames"
    )
    print(
        f"1,000 owners x 5 effects: mean={perf['cpu_ms']:.3f} ms, p95={perf['cpu_ms_p95']:.3f} ms, "
        f"max={perf['cpu_ms_max']:.3f} ms, mem={perf['memory_bytes'] / (1024 * 1024):.2f} MB"
    )
