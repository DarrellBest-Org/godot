"""Gameplay cameras add-on (addons/aaa_camera/: brain, follow/orbit rigs, wall avoidance, shake)."""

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
ADDON_DIR = ROOT / "game" / "addons" / "aaa_camera"
EXPECTED_SCRIPTS = (
    "camera_brain.gd",
    "follow_rig.gd",
    "orbit_rig.gd",
    "wall_avoid.gd",
    "shake.gd",
    "camera_check.gd",
)


def _run_camera_check(settings: Settings, tmp_path: Path) -> dict[str, Any]:
    scoped = replace(settings, root=ROOT, project=ROOT / "game", artifacts=tmp_path / "artifacts")
    lines = Platform(scoped).build("res://addons/aaa_camera/camera_check.gd")["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    line = next(entry for entry in lines if entry.startswith("BUILD CAMERA "))
    return dict(json.loads(line[len("BUILD CAMERA ") :]))


def test_addon_files_gdscript_hygiene_and_reference_math() -> None:
    """Verifies add-on file layout, GDScript hygiene (tabs, no autoloads, no game coupling) and independent math."""
    for name in EXPECTED_SCRIPTS:
        path = ADDON_DIR / name
        assert path.is_file(), f"missing {path}"
        text = path.read_text(encoding="utf-8")
        assert "\r\n" not in text, f"CRLF in {name}"
        for lineno, line in enumerate(text.splitlines(), start=1):
            assert not re.match(r"^ +[^\s#]", line), f"space indentation in {name}:{lineno}"
        lowered = text.lower()
        assert "city of no angels" not in lowered and "cona" not in lowered, f"game coupling in {name}"
        assert "todo" not in lowered and "stub" not in lowered, f"placeholder in {name}"

    # Independent verification of exact piecewise-linear critically damped spring: 30 fps vs 144 fps on v = 5 m/s.
    def sim_spring(fps: int, omega: float = 12.0, vel: float = 5.0, seconds: float = 2.0) -> float:
        dt = 1.0 / fps
        p, v = 0.0, 0.0
        prev_x = 0.0
        for step_idx in range(1, round(fps * seconds) + 1):
            curr_x = vel * step_idx * dt
            xv = (curr_x - prev_x) / dt
            lag = 2.0 * xv / omega
            y0 = p - (prev_x - lag)
            y0_dot = v - xv
            b = y0_dot + omega * y0
            e = math.exp(-omega * dt)
            p = (curr_x - lag) + (y0 + b * dt) * e
            v = xv + (y0_dot - omega * b * dt) * e
            prev_x = curr_x
        return p

    p30 = sim_spring(30)
    p144 = sim_spring(144)
    # Analytical steady-state value at t = 2 s: x(2) - 2*v/omega = 10 - 10/12.
    analytic = 10.0 - (2.0 * 5.0 / 12.0)
    assert abs(p30 - p144) * 100.0 < 1e-4, (p30, p144)
    assert abs(p30 - analytic) < 1e-4, (p30, analytic)

    # Independent verification of quintic smootherstep C1/C2 boundary derivatives: s(0)=0, s(1)=1, s'(0)=s'(1)=0.
    def smootherstep(u: float) -> float:
        return u * u * u * (u * (u * 6.0 - 15.0) + 10.0)

    eps = 1e-5
    assert smootherstep(0.0) == 0.0 and smootherstep(1.0) == 1.0
    assert abs((smootherstep(eps) - smootherstep(0.0)) / eps) < 1e-8
    assert abs((smootherstep(1.0) - smootherstep(1.0 - eps)) / eps) < 1e-8


@pytest.fixture(scope="module")
def camera_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_camera")
    return _run_camera_check(Settings.load(), work_dir)


@pytest.mark.godot
def test_never_inside_wall_across_1000_seeded_corridors(camera_report: dict[str, Any]) -> None:
    c = camera_report["corridors"]
    assert c["corridors"] == 1000 and c["steps"] == 18000, c
    assert c["inside_wall_count"] == 0, c
    assert c["near_clip_count"] == 0, c
    assert c["non_finite_count"] == 0, c
    assert c["max_shape_casts_per_frame"] <= 1, c
    assert c["min_clearance_m"] >= 0.15, c
    # Confirm wall avoidance actually engaged and that disabling it causes real wall penetrations.
    assert c["pulled_in_count"] > 1000, c
    assert c["control_without_avoid_inside_wall"] > 50, c
    # Near-wall overlap case: pivot 0.10 m (< probe_radius 0.22 m) from a multi-shape StaticBody3D corridor wall.
    assert c["near_wall_steps"] == 30 and c["near_wall_inside_count"] == 0 and c["near_wall_max_casts"] <= 1, c


@pytest.mark.godot
def test_blends_have_no_jump_in_position_or_speed(camera_report: dict[str, Any]) -> None:
    b = camera_report["blends"]
    # Quintic smootherstep has zero first and second derivatives at endpoints, so start/end velocity deltas are tiny.
    assert b["clean_start_dv_mps"] < 0.5, b
    assert b["clean_end_dv_mps"] < 0.5, b
    assert b["clean_start_ang_dv_dps"] < 15.0, b
    assert b["clean_end_ang_dv_dps"] < 15.0, b
    assert b["clean_max_step_m"] < 0.35, b
    assert b["clean_max_dv_mps"] < 2.0, b
    # Mid-blend interruption coasts smoothly from current linear and angular velocity with no discontinuity.
    assert b["interrupt_dv_mps"] < 1.2, b
    assert b["interrupt_ang_dv_dps"] < 45.0, b
    assert b["interrupt_max_dv_mps"] < 3.5, b
    assert b["ended_on_c"] is True and b["final_fov_c"] == pytest.approx(75.0, abs=0.05), b
    # Open-space 0-second cut (2 m -> 5 m) with wall_avoid_enabled=true must not be damped.
    assert b["cut_dist_err_m"] < 0.001, b
    # Reactivating after an idle/empty period must not inject stale pre-stop velocity.
    assert b["reactivate_first_speed_mps"] < 0.5, b


@pytest.mark.godot
def test_30_and_144_fps_agree_within_1_cm(camera_report: dict[str, Any]) -> None:
    cl = camera_report["clocks"]
    assert cl["checkpoints"] == 24, cl
    assert cl["max_pos_diff_cm"] < 1.0, cl
    assert cl["max_angle_diff_deg"] < 0.5, cl
    assert cl["wall_recovery_max_diff_cm"] < 0.1, cl


@pytest.mark.godot
def test_freed_target_and_rig_hand_over_cleanly(camera_report: dict[str, Any]) -> None:
    h = camera_report["handover"]
    assert h["started_on_a"] is True and h["switched_to_b"] is True, h
    assert h["first_step_after_free_m"] < 0.25, h
    assert h["settled_on_b_mm"] < 1.0, h
    assert h["switched_to_c"] is True and h["prev_null_after_rig_free"] is True, h
    assert h["empty_after_last_free"] is True and h["casts_when_empty"] == 0, h
    assert h["mid_blend_free_step_m"] < 0.25, h
    assert h["event_count"] >= 3, h


@pytest.mark.godot
def test_shake_determinism_falloff_and_zero_scale(camera_report: dict[str, Any]) -> None:
    s = camera_report["shake"]
    assert s["det_match"] is True and s["diff_seed"] is True and s["nonzero_at_one"] is True, s
    assert s["zero_immediate"] is True and s["zero_after_step"] is True, s
    assert s["falloff_half"] == pytest.approx(0.25, abs=1e-4), s
    assert s["falloff_out"] == pytest.approx(0.25, abs=1e-4), s
    assert s["brain_zero_pos_diff"] == 0.0 and s["brain_zero_rot_diff"] == 0.0, s


@pytest.mark.godot
def test_robustness_idle_nan_pause_reenter_reentrancy_and_multi_instance(camera_report: dict[str, Any]) -> None:
    r = camera_report["robustness"]
    for key in (
        "default_physics_mode",
        "idle_no_proc",
        "idle_no_debug",
        "nan_ctor_radius_ok",
        "nan_safe",
        "pause_safe",
        "clean_after_exit",
        "works_after_reenter",
        "debug_created",
        "debug_torn_down",
        "reentrant_ok",
        "custom_rig_ok",
        "auto_activated",
        "auto_unreg_cleared",
        "auto_last_free_ok",
        "two_instances_ok",
    ):
        assert r[key] is True, (key, r)


@pytest.mark.godot
def test_cpu_memory_and_single_shape_cast_budget(camera_report: dict[str, Any]) -> None:
    p = camera_report["perf"]
    assert p["frames"] == 2000 and p["max_casts_per_frame"] == 1 and p["total_casts"] == 2000, p
    # Stated limit is 0.05 ms/frame on a 2020 desktop core; test allows 2x (0.10 ms) for slower CI machines.
    assert camera_report["cpu_ms"] <= 0.10, p
    assert p["steady_memory_delta_bytes"] <= 4096, p
    assert camera_report["memory_bytes"] < 2 * 1024 * 1024, p
    print(
        f"aaa_camera (2000 frames, active follow + Jolt wall_avoid + shake): "
        f"median={p['cpu_ms']:.4f} ms mean={p['cpu_ms_mean']:.4f} ms p95={p['cpu_ms_p95']:.4f} ms, "
        f"instance={p['memory_bytes'] / 1024.0:.1f} KiB, steady_delta={p['steady_memory_delta_bytes']} B, "
        f"casts/frame={p['max_casts_per_frame']}"
    )
