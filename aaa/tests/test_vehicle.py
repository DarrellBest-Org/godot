"""Raycast 4-wheel vehicles (G13, addons/aaa_vehicle/: vehicle.gd, vehicle_setup.gd, vehicle_check.gd)."""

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
ADDON_DIR = ROOT / "game" / "addons" / "aaa_vehicle"
AIR_DENSITY = 1.225

# Default AaaVehicleSetup physical parameters (independently verified against vehicle_setup.gd defaults).
DEFAULT_PARAMS: dict[str, Any] = {
    "mass_kg": 1500.0,
    "wheelbase_m": 2.70,
    "track_width_m": 1.56,
    "center_of_mass_height_m": 0.45,
    "wheel_radius_m": 0.34,
    "max_steer_deg": 32.0,
    "tyre_peak_mu": 1.05,
    "tyre_long_b": 12.0,
    "tyre_long_c": 1.65,
    "tyre_long_e": 0.0,
    "engine_peak_torque_nm": 340.0,
    "idle_rpm": 900.0,
    "peak_torque_rpm": 4200.0,
    "redline_rpm": 6800.0,
    "shift_up_rpm": 6400.0,
    "shift_time_s": 0.18,
    "gear_ratios": (3.45, 2.05, 1.42, 1.05, 0.84, 0.69),
    "final_drive": 3.70,
    "drivetrain_efficiency": 0.90,
    "drive_bias": 0.50,
    "max_brake_force_n": 22000.0,
    "brake_bias": 0.65,
    "drag_coefficient": 0.30,
    "frontal_area_m2": 2.20,
    "rolling_resistance": 0.015,
}


def _ref_pacejka(x: float, b: float, c: float, e: float) -> float:
    bx = b * x
    return math.sin(c * math.atan(bx - e * (bx - math.atan(bx))))


def _ref_turning_circle_m(wheelbase_m: float, max_steer_deg: float) -> float:
    r_rear = wheelbase_m / math.tan(math.radians(max_steer_deg))
    return 2.0 * math.hypot(r_rear, wheelbase_m * 0.5)


def _ref_braking_distance_m(from_kmh: float, p: dict[str, Any], gravity: float = 9.8) -> float:
    v0 = from_kmh / 3.6
    m, wheelbase, h = p["mass_kg"], p["wheelbase_m"], p["center_of_mass_height_m"]
    mu, crr = p["tyre_peak_mu"], p["rolling_resistance"]
    max_bf, bias = p["max_brake_force_n"], p["brake_bias"]
    k_aero = 0.5 * AIR_DENSITY * p["drag_coefficient"] * p["frontal_area_m2"] / m
    a_b = mu * gravity
    for _ in range(8):
        transfer = m * a_b * h / wheelbase
        n_front = max(0.0, 0.5 * m * gravity + transfer)
        n_rear = max(0.0, 0.5 * m * gravity - transfer)
        a_b = (min(max_bf * bias, mu * n_front) + min(max_bf * (1.0 - bias), mu * n_rear)) / m + crr * gravity
    return math.log(1.0 + (k_aero / a_b) * v0 * v0) / (2.0 * k_aero)


def _ref_engine_torque(rpm: float, p: dict[str, Any]) -> float:
    peak, idle, pk_rpm, red = p["engine_peak_torque_nm"], p["idle_rpm"], p["peak_torque_rpm"], p["redline_rpm"]
    if rpm <= idle:
        return peak * 0.72
    if rpm <= pk_rpm:
        u = (rpm - idle) / (pk_rpm - idle)
        return peak * (0.72 + 0.28 * (2.0 * u - u * u))
    if rpm <= red:
        u = (rpm - pk_rpm) / (red - pk_rpm)
        return peak * (1.0 - 0.20 * u * u)
    over = min(1.0, max(0.0, (rpm - red) / 250.0))
    return peak * 0.80 * (1.0 - over)


def _ref_zero_to_100_s(p: dict[str, Any], gravity: float = 9.8) -> float:
    m, wheelbase, h, r = p["mass_kg"], p["wheelbase_m"], p["center_of_mass_height_m"], p["wheel_radius_m"]
    mu, fd, eff, bias = p["tyre_peak_mu"], p["final_drive"], p["drivetrain_efficiency"], p["drive_bias"]
    gears = p["gear_ratios"]
    aero_c = 0.5 * AIR_DENSITY * p["drag_coefficient"] * p["frontal_area_m2"]
    target_v = 100.0 / 3.6
    dt = 1.0 / 240.0
    v = t = shift_rem = prev_a = 0.0
    gear = 0
    for _ in range(14400):
        ratio = gears[gear]
        rpm = min(p["redline_rpm"] + 250.0, max(p["idle_rpm"], (v / r) * ratio * fd * (60.0 / math.tau)))
        if shift_rem <= 0.0 and gear + 1 < len(gears) and rpm >= p["shift_up_rpm"]:
            gear += 1
            shift_rem = p["shift_time_s"]
        if shift_rem > 0.0:
            shift_rem = max(0.0, shift_rem - dt)
            f_drive = 0.0
        else:
            f_tot = _ref_engine_torque(rpm, p) * ratio * fd * eff / r
            transfer = m * prev_a * h / wheelbase
            n_f = max(0.0, 0.5 * m * gravity - transfer)
            n_r = max(0.0, 0.5 * m * gravity + transfer)
            f_drive = min(f_tot * (1.0 - bias), mu * n_f) + min(f_tot * bias, mu * n_r)
        a = (f_drive - p["rolling_resistance"] * m * gravity - aero_c * v * v) / m
        prev_a = max(0.0, a)
        v_next = v + a * dt
        if v_next >= target_v:
            return t + ((target_v - v) / max(v_next - v, 1e-9)) * dt
        v = max(0.0, v_next)
        t += dt
    raise AssertionError("reference vehicle did not reach 100 km/h")


# --- Pure-Python analytical and static checks (no Godot) ------------------------------------------------------------


def test_independent_physics_figures_and_pacejka_properties() -> None:
    # Turning circle from pure Ackermann geometry.
    circle_m = _ref_turning_circle_m(DEFAULT_PARAMS["wheelbase_m"], DEFAULT_PARAMS["max_steer_deg"])
    assert 8.5 < circle_m < 9.5

    # Braking distance from 100 km/h with quadratic aero drag is shorter than drag-free v^2 / (2*a).
    brake_m = _ref_braking_distance_m(100.0, DEFAULT_PARAMS)
    v0 = 100.0 / 3.6
    no_aero_m = (v0 * v0) / (2.0 * (DEFAULT_PARAMS["tyre_peak_mu"] + DEFAULT_PARAMS["rolling_resistance"]) * 9.8)
    assert 33.0 < brake_m < no_aero_m < 40.0

    # 0-100 km/h ODE integration produces realistic sports-sedan timing (~5.2 s).
    zero_100_s = _ref_zero_to_100_s(DEFAULT_PARAMS)
    assert 4.5 < zero_100_s < 6.5

    # Static stability factor (SSF = track / 2h) comfortably exceeds peak tyre grip so flat turns slide before tipping.
    ssf = DEFAULT_PARAMS["track_width_m"] / (2.0 * DEFAULT_PARAMS["center_of_mass_height_m"])
    assert ssf > DEFAULT_PARAMS["tyre_peak_mu"] * 1.5

    # Pacejka curve: odd symmetry, reaches peak 1.0 near 11.7% slip, drops when locked at slip = 1.0.
    b, c, e = DEFAULT_PARAMS["tyre_long_b"], DEFAULT_PARAMS["tyre_long_c"], DEFAULT_PARAMS["tyre_long_e"]
    assert _ref_pacejka(0.0, b, c, e) == 0.0
    assert _ref_pacejka(-0.1, b, c, e) == pytest.approx(-_ref_pacejka(0.1, b, c, e), abs=1e-12)
    peak_x = math.tan((math.pi * 0.5) / c) / b
    assert 0.08 < peak_x < 0.15
    assert _ref_pacejka(peak_x, b, c, e) == pytest.approx(1.0, abs=1e-9)
    assert 0.4 < _ref_pacejka(1.0, b, c, e) < 0.7


def test_gdscript_static_hygiene_and_defaults() -> None:
    setup_src = (ADDON_DIR / "vehicle_setup.gd").read_text(encoding="utf-8")
    vehicle_src = (ADDON_DIR / "vehicle.gd").read_text(encoding="utf-8")
    check_src = (ADDON_DIR / "vehicle_check.gd").read_text(encoding="utf-8")

    # Every file uses tabs for indentation (no leading spaces) and stays on Godot 4.7 APIs.
    for name, src in (("vehicle_setup.gd", setup_src), ("vehicle.gd", vehicle_src), ("vehicle_check.gd", check_src)):
        for lineno, line in enumerate(src.splitlines(), 1):
            assert not line.startswith(" "), f"{name}:{lineno} uses leading spaces instead of tabs"
        assert "hypot(" not in src, f"{name} calls non-existent GDScript hypot()"
        assert "intersect_ray_into(" not in src, f"{name} uses post-4.7 intersect_ray_into()"

    # Zero-cost idle contract & allocation-free rays: no _physics_process, no intersect_ray Dict allocs, no autoload.
    assert "func _physics_process(" not in vehicle_src
    assert "intersect_ray(" not in vehicle_src
    assert "force_raycast_update(" in vehicle_src
    assert "set_process(false)" in vehicle_src
    assert "set_physics_process(false)" in vehicle_src
    proj_cfg = (ROOT / "game" / "project.godot").read_text(encoding="utf-8")
    assert "aaa_vehicle" not in proj_cfg

    # Exported float defaults in vehicle_setup.gd match DEFAULT_PARAMS used by the independent Python model.
    for key, expected in DEFAULT_PARAMS.items():
        if isinstance(expected, float):
            m = re.search(rf"var\s+{re.escape(key)}\s*:\s*float\s*=\s*([0-9.]+)", setup_src)
            assert m is not None, f"missing default for {key}"
            assert float(m.group(1)) == pytest.approx(expected, rel=1e-9), key


# --- Headless Godot Jolt simulation tests ---------------------------------------------------------------------------


@pytest.fixture(scope="module")
def vehicle_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_vehicle")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_vehicle/vehicle_check.gd")["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD VEHICLE "))
    return dict(json.loads(line[len("BUILD VEHICLE ") :]))


@pytest.mark.godot
def test_slope_no_creep_and_unbraked_rolls(vehicle_report: dict[str, Any]) -> None:
    slope = vehicle_report["slope_10deg"]
    assert slope["awake_steps"] >= 300, "slope hold must be proven while actively simulating (awake)"
    assert slope["max_drift_m"] < 0.02, f"vehicle crept on 10-degree slope: {slope}"
    assert slope["end_drift_m"] < 0.02, slope
    assert slope["unbraked_roll_m"] > 3.0, f"unbraked control failed to roll on 10-degree slope: {slope}"


@pytest.mark.godot
def test_accel_braking_and_turning_circle_within_5_percent(vehicle_report: dict[str, Any]) -> None:
    g = float(vehicle_report["gravity_mps2"])
    figs = vehicle_report["setup_figures"]
    ref_0_100 = _ref_zero_to_100_s(DEFAULT_PARAMS, g)
    ref_brake_100 = _ref_braking_distance_m(100.0, DEFAULT_PARAMS, g)
    ref_circle = _ref_turning_circle_m(DEFAULT_PARAMS["wheelbase_m"], DEFAULT_PARAMS["max_steer_deg"])

    # Setup's own analytical figures agree with independent Python physics within 1%.
    assert figs["zero_to_100_s"] == pytest.approx(ref_0_100, rel=0.01)
    assert figs["braking_100_0_m"] == pytest.approx(ref_brake_100, rel=0.01)
    assert figs["turning_circle_m"] == pytest.approx(ref_circle, rel=0.01)

    # 0 to 100 km/h within 5% of setup's figure and independent reference.
    ab = vehicle_report["accel_brake"]
    assert ab["zero_to_100_s"] > 0.0 and ab["top_gear"] >= 2
    assert ab["zero_to_100_s"] == pytest.approx(ab["predicted_zero_to_100_s"], rel=0.05), ab
    assert ab["zero_to_100_s"] == pytest.approx(ref_0_100, rel=0.05), ab

    # 100 to 0 km/h braking distance within 5% of setup's figure and independent reference.
    assert ab["brake_start_speed_kmh"] >= 100.0 and not ab["brake_reversed"]
    ref_brake_start = _ref_braking_distance_m(ab["brake_start_speed_kmh"], DEFAULT_PARAMS, g)
    assert ab["braking_distance_m"] == pytest.approx(ab["predicted_braking_from_start_m"], rel=0.05), ab
    assert ab["braking_distance_m"] == pytest.approx(ref_brake_start, rel=0.05), ab
    assert ab["braking_distance_m"] == pytest.approx(ref_brake_100, rel=0.05), ab
    assert len(ab["samples"]) >= 10 and ab["samples"][-1]["speed_kmh"] > 80.0

    # Turning circle within 5% of setup's figure and independent Ackermann reference.
    tc = vehicle_report["turning_circle"]
    assert tc["completed"] and tc["sample_count"] >= 30 and tc["yaw_sweep_deg"] >= 340.0, tc
    assert tc["diameter_m"] == pytest.approx(tc["predicted_diameter_m"], rel=0.05), tc
    assert tc["diameter_m"] == pytest.approx(ref_circle, rel=0.05), tc


@pytest.mark.godot
def test_flat_turn_does_not_flip(vehicle_report: dict[str, Any]) -> None:
    ft = vehicle_report["flat_turn"]
    assert ft["finite"] and not ft["flipped"], ft
    assert ft["min_up_y"] > 0.85 and ft["max_roll_deg"] < 25.0, ft
    assert ft["left_turn_outward_roll_deg"] > 0.3, f"expected outward roll on left turn: {ft}"
    assert ft["max_lat_g"] >= 0.70, f"turn was not hard enough to test rollover resistance: {ft}"
    assert ft["unloaded_stale_count"] == 0, f"unloaded wheels kept stale forces/slip: {ft}"


@pytest.mark.godot
def test_parked_vehicle_sleeps_zero_cost_and_wakes(vehicle_report: dict[str, Any]) -> None:
    sw = vehicle_report["sleep_wake"]
    assert sw["slept"] and 0.0 < sw["time_to_sleep_s"] < 2.5, sw
    assert sw["asleep_steps_in_60_ticks"] == 0, f"sleeping vehicle still stepped: {sw}"
    assert sw["debug_idle_while_asleep"], "debug_draw stayed active while asleep"
    assert sw["woke_on_throttle"] and sw["moved_after_wake_m"] > 1.0, sw
    assert sw["sleep_events"][:2] == [True, False], sw


@pytest.mark.godot
def test_two_instances_lifecycle_nan_determinism_and_clocks(vehicle_report: dict[str, Any]) -> None:
    two = vehicle_report["two_instances"]
    assert two["a_moved_m"] > 10.0 and two["a_turned_left"] and two["a_yaw_deg"] > 25.0 and two["a_dx_m"] < -1.0, two
    assert two["b_moved_m"] < 0.05 and two["b_sleeping"], two

    edge = vehicle_report["edge_cases"]
    assert edge["reentered_finite"] and edge["reentered_moved_from_new_spot_m"] > 1.0, edge
    assert edge["reentered_stayed_near_new_lane"] and edge["bad_setup_finite"], edge
    assert edge["bad_controls_sanitized"] and 1 <= edge["bad_gears_count"] <= 16 and edge["bad_moved_m"] > 1.0, edge
    assert edge["reenter_signal_events"] == [True, False] and edge["reenter_awake"] and edge["reenter_moved_m"] > 2.0, (
        edge
    )
    assert edge["brake_throttle_max_speed_mps"] < 0.05 and edge["brake_throttle_moved_m"] < 0.05, edge
    assert edge["handbrake_sampled"] and edge["handbrake_rear_max_long_n"] <= 0.0, edge
    assert edge["low_c_slip_ok"] and 0.05 < edge["low_c_max_abs_slip"] <= 2.0, edge
    assert edge["roll0_turned"] and edge["roll0_max_abs_deg"] < 0.5 and edge["roll0_min_deg"] > -0.25, edge

    det = vehicle_report["determinism"]
    assert det["pos_diff_m"] < 1e-4 and det["speed_diff_mps"] < 1e-4 and det["rpm_diff"] < 1e-2, det
    assert det["gear_match"] and det["comp_diff_m"] < 1e-4, det

    clocks = vehicle_report["clocks"]
    hz30, hz144 = clocks["hz_30"], clocks["hz_144"]
    for label, c in (("30 Hz", hz30), ("144 Hz", hz144)):
        assert c["finite"] and c["up_y"] > 0.9 and c["max_roll_deg"] < 15.0 and c["speed_mps"] > 5.0, (label, c)
    assert hz30["speed_mps"] == pytest.approx(hz144["speed_mps"], rel=0.10), clocks


@pytest.mark.godot
def test_performance_budget_and_memory(vehicle_report: dict[str, Any]) -> None:
    perf = vehicle_report["perf"]
    # Budget: 0.05 ms/step driving (test allows 2x = 0.10 ms), 0 asleep, 40 driving in 2.0 ms (2x = 4.0 ms).
    assert perf["single_median_ms"] <= 0.10, perf
    assert perf["asleep"] and perf["asleep_steps"] == 0 and perf["asleep_cpu_ms"] == 0.0, perf
    assert perf["batch40_active_steps"] == 40 * 120, perf
    assert perf["batch40_median_ms"] <= 4.0, perf
    assert perf["batch40_per_vehicle_median_ms"] <= 0.10, perf
    assert vehicle_report["memory_bytes"] < 16 * 1024 * 1024, vehicle_report["memory_bytes"]
    assert perf["batch40_drive_memory_delta_bytes"] <= 64 * 1024, perf
    assert vehicle_report["orphans_delta"] == 0, vehicle_report["orphans_delta"]
