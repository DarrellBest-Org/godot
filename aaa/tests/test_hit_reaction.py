"""Feature G10: physics-driven hit reactions and pose-matched ragdoll blend (addons/aaa_motion/)."""

from __future__ import annotations

import json
import math
import re
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
MOTION_DIR = ROOT / "game" / "addons" / "aaa_motion"
GDSCRIPT_FILES = (
    MOTION_DIR / "hit_reaction.gd",
    MOTION_DIR / "ragdoll_blend.gd",
    MOTION_DIR / "hit_check.gd",
)

# Stated budget: 0.05 ms per active hit character on a 2020 desktop core (test allows 2x for slow runners).
HIT_BUDGET_MS = 0.05
HIT_TEST_LIMIT_MS = HIT_BUDGET_MS * 2.0


def _analytic_damped_spring(x0: float, v0: float, omega_n: float, zeta: float, dt: float) -> tuple[float, float]:
    """Independent reference propagator for x'' + 2*zeta*omega_n*x' + omega_n^2*x = 0."""
    if abs(zeta - 1.0) < 1e-5:
        e = math.exp(-omega_n * dt)
        c = v0 + omega_n * x0
        return (x0 + c * dt) * e, (v0 - c * omega_n * dt) * e
    if zeta < 1.0:
        wd = omega_n * math.sqrt(1.0 - zeta * zeta)
        zw = zeta * omega_n
        e = math.exp(-zw * dt)
        cs, sn = math.cos(wd * dt), math.sin(wd * dt)
        b = (v0 + zw * x0) / wd
        x = (x0 * cs + b * sn) * e
        v = ((b * wd - x0 * zw) * cs - (x0 * wd + b * zw) * sn) * e
        return x, v
    al = omega_n * math.sqrt(zeta * zeta - 1.0)
    r1, r2 = -zeta * omega_n + al, -zeta * omega_n - al
    c1 = (v0 - r2 * x0) / (2.0 * al)
    c2 = x0 - c1
    e1, e2 = math.exp(r1 * dt), math.exp(r2 * dt)
    return c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2


def test_gdscript_hygiene_tabs_types_and_game_agnostic() -> None:
    """Static checks that run without Godot: tabs-only indent, no CONA strings, no autoload/idle _process."""
    forbidden = ("city-of-no-angels", "city_of_no_angels", "cona", "openai", "anthropic", "claude", "gemini")
    for path in GDSCRIPT_FILES:
        src = path.read_text(encoding="utf-8")
        lower = src.lower()
        for word in forbidden:
            assert word not in lower, f"forbidden token {word!r} found in {path.name}"
        for lineno, line in enumerate(src.splitlines(), start=1):
            assert not re.match(r"^ +", line), f"space indentation at {path.name}:{lineno}"
        # Neither runtime node should define _process or _physics_process (zero cost when idle).
        if path.name != "hit_check.gd":
            assert "func _process(" not in src, f"unexpected _process in {path.name}"
            assert "func _physics_process(" not in src, f"unexpected _physics_process in {path.name}"
            assert "active = false" in src, f"idle deactivation missing in {path.name}"
    # Verify AaaHitReaction's per-frame modification hot path allocates no Objects, Arrays or Dictionaries.
    hit_src = (MOTION_DIR / "hit_reaction.gd").read_text(encoding="utf-8")
    hot_block = hit_src.split("func _process_modification_with_delta(")[1].split("func _inject_bone_impulse(")[0]
    for alloc_tok in (".new()", ": Dictionary", ": Array", " = []", " = {}"):
        assert alloc_tok not in hot_block, f"unexpected allocation {alloc_tok!r} in hit_reaction hot path"


def test_independent_spring_semigroup_and_settling_math() -> None:
    """Verifies the analytical propagator's exact semigroup property (30 vs 144 fps) and < 1 mm settling at 0.5 s."""
    omega_n, v0, limb_m = 18.0, 8.0, 0.35
    for zeta in (0.5, 1.0, 1.4):
        x30, v30 = 0.0, v0
        for _ in range(15):  # 15 / 30 = 0.5 s
            x30, v30 = _analytic_damped_spring(x30, v30, omega_n, zeta, 1.0 / 30.0)
        x144, v144 = 0.0, v0
        for _ in range(72):  # 72 / 144 = 0.5 s
            x144, v144 = _analytic_damped_spring(x144, v144, omega_n, zeta, 1.0 / 144.0)
        x_direct, v_direct = _analytic_damped_spring(0.0, v0, omega_n, zeta, 0.5)
        assert abs(x30 - x144) < 1e-12 and abs(v30 - v144) < 1e-12
        assert abs(x30 - x_direct) < 1e-12 and abs(v30 - v_direct) < 1e-12
    # Critically damped default (omega_n = 18 rad/s) settles well under 1 mm by 0.5 s even without tail fade.
    x_end, _ = _analytic_damped_spring(0.0, v0, omega_n, 1.0, 0.5)
    assert abs(x_end) * limb_m * 1000.0 < 1.0


@pytest.fixture(scope="module")
def hit_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_motion")
    with pytest.MonkeyPatch.context() as mp:
        mp.setenv("AAA_ROOT", str(ROOT))
        mp.setenv("AAA_ARTIFACTS", str(work_dir / "artifacts"))
        mp.setenv("AAA_ALLOW_LFS_POINTERS", "1")
        for var in ("AAA_PROJECT", "AAA_ALLOW_PATHS", "AAA_WRITE_PATHS", "AAA_SCRIPT_DIRS", "AAA_ALLOW_ANY_SCRIPT"):
            mp.delenv(var, raising=False)
        settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
        result = Platform(settings).build("res://addons/aaa_motion/hit_check.gd")
    lines = result["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "ERROR:" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    marker = "BUILD HITREACTION "
    line = next(entry for entry in lines if entry.startswith(marker))
    return dict(json.loads(line[len(marker) :]))


@pytest.mark.godot
def test_hit_reaction_physics_superposition_limits_and_clocks(hit_report: dict[str, Any]) -> None:
    # 1. Analytical damped spring agreement (critically damped, underdamped, overdamped).
    an = hit_report["analytic_spring"]
    assert an["crit_angle_err_rad"] < 1e-4, an
    assert an["crit_tip_err_mm"] < 0.1, an
    assert an["under_angle_err_rad"] < 1e-4, an
    assert an["over_angle_err_rad"] < 1e-4, an

    # 2. Shoulder, leg and head hits move the body and return within 0.5 s and 1 mm.
    ret = hit_report["return_to_anim"]
    for part in ("shoulder", "leg", "head"):
        row = ret[part]
        assert row["applied_ok"] is True, (part, row)
        assert row["peak_deflection_mm"] > 15.0, (part, row)
        assert row["err_at_0_5s_mm"] < 1.0, (part, row)
        assert row["reacting_at_0_5s"] is False and row["active_at_0_5s"] is False, (part, row)
        assert row["applied_signals"] == 1 and row["finished_signals"] == 1, (part, row)

    # 3. Two hits add up linearly before clamping.
    two = hit_report["two_hits_add"]
    assert two["superposition_err_rad"] < 1e-3, two
    assert two["double_hit_ratio"] == pytest.approx(2.0, rel=0.01), two
    assert two["peak_combined_mm"] > max(two["peak_a_mm"], two["peak_b_mm"]), two

    # 4. Joints stay strictly inside swing and twist limits even under extreme impulses.
    lim = hit_report["joint_limits"]
    assert lim["max_swing_excess_rad"] <= 1e-3, lim
    assert lim["max_twist_excess_rad"] <= 1e-3, lim
    assert lim["peak_swing_ratio"] > 0.95 and lim["peak_twist_ratio"] > 0.95, lim

    # 5. 30 fps and 144 fps agree within 5 mm (in-limit, limit-clamped, and coarse mid-step overshoot).
    fps = hit_report["fps_30_vs_144"]
    assert fps["max_diff_unclamped_mm"] < 5.0, fps
    assert fps["max_diff_clamped_mm"] < 5.0, fps
    assert fps["midstep_overshoot_mm"] < 5.0, fps
    assert fps["midstep_overshoot_rad"] < 0.05, fps
    assert fps["midstep_ang30_1tick"] < 0.20 and abs(fps["midstep_ang30_1tick"] - fps["midstep_ang144_5ticks"]) < 0.05

    # 6. Overlapping hit on bone B during bone A's tail fade must not pop bone A outward.
    tail = hit_report["tail_fade_no_pop"]
    assert tail["raw_angle_before_rad"] > 0.15, tail
    assert tail["disp_after_mm"] <= tail["disp_before_mm"] + 1.0, tail
    assert tail["disp_at_0_5s_mm"] < 1.0 and tail["still_reacting_for_b"] is True, tail


@pytest.mark.godot
def test_ragdoll_fall_pose_match_and_handback_jump(hit_report: dict[str, Any]) -> None:
    rag = hit_report["ragdoll_blend"]
    for name in ("supine", "prone"):
        case = rag[name]
        assert case["started_ok"] is True and case["getup_ok"] is True, (name, case)
        assert case["settled_signals"] == 1, (name, case)
        assert case["hips_drop_m"] > 0.35 and case["hips_drift_m"] > 0.05, (name, case)
        assert case["facing_up"] is case["actual_facing_up"] is case["expect_supine"], (name, case)
        assert case["clip_matches_facing"] is True, (name, case)
        assert case["root_aligned_xz_err_m"] < 0.05, (name, case)
        assert case["frame0_jump_cm"] < 5.0, (name, case)
        assert case["max_blend_jump_cm"] < 5.0, (name, case)
        assert case["getup_started_signals"] == 1 and case["getup_finished_signals"] == 1, (name, case)
        assert case["final_state"] == 0 and case["final_active"] is False, (name, case)

    adv = hit_report["ragdoll_advanced"]
    for key in ("auto_get_up", "listener_get_up"):
        row = adv[key]
        assert row["settled"] == 1 and row["getup_started"] == 1 and row["getup_finished"] == 1, (key, row)
        assert row["max_jump_cm"] < 5.0 and row["finished_ok"] is True and row["anim_advanced"] is True, (key, row)

    reenter = adv["reenter"]
    assert reenter["preserved_vel"] is True and reenter["live_pose_kept"] is True, reenter
    assert reenter["in_blend_before"] is True and reenter["back_in_ragdoll"] is True, reenter
    assert reenter["reenter_jump_cm"] < 5.0, reenter

    scaled = adv["scaled_root"]
    assert scaled["scale_err"] < 1e-4 and scaled["frame0_jump_cm"] < 5.0, scaled

    cm = adv["clip_matching"]
    assert cm["hips_err_mm"] < 0.1 and cm["chest_err_mm"] < 0.1, cm
    assert cm["disabled_skipped"] is True and cm["empty_skipped"] is True, cm

    bb = adv["blend_bounds"]
    assert bb["still_blending_at_1_6s"] is True and bb["finished_by_1_9s"] is True, bb
    assert bb["max_jump_30fps_cm"] < 5.0 and bb["finished_30fps"] is True, bb


@pytest.mark.godot
def test_edge_cases_two_instances_determinism_and_budget(hit_report: dict[str, Any]) -> None:
    edges = hit_report["edge_cases"]
    for key, val in edges.items():
        assert val is True, f"edge case failed: {key}={val!r}"

    two_inst = hit_report["two_instances"]
    assert two_inst["max_diff_a_mm"] < 1e-3 and two_inst["max_diff_b_mm"] < 1e-3, two_inst

    det = hit_report["determinism"]
    assert det["max_diff_mm"] < 1e-4, det

    perf = hit_report["perf"]
    assert perf["idle_calls"] == 0, perf
    assert perf["idle_overhead_ms"] <= 0.02, perf
    assert perf["idle_mem_delta_bytes"] == 0, perf
    assert perf["active_mem_delta_bytes"] == 0, perf
    assert perf["active_objects_delta"] == 0, perf
    assert perf["cpu_ms"] <= HIT_TEST_LIMIT_MS, perf
    assert perf["ragdoll_blend_ms"] <= HIT_TEST_LIMIT_MS * 2.0, perf
    assert hit_report["orphans"] == 0, hit_report["orphans"]
    print(
        f"hit_reaction ({perf['active_bones']} active bones): "
        f"median={perf['cpu_ms']:.4f} ms p95={perf['p95_ms']:.4f} ms worst={perf['worst_ms']:.4f} ms "
        f"ragdoll_blend={perf['ragdoll_blend_ms']:.4f} ms idle_calls={perf['idle_calls']} "
        f"idle_overhead={perf['idle_overhead_ms']:.4f} ms setup_mem={perf['memory_bytes']} B"
    )
