"""Feature G19 (step 1): scalable replication (`addons/aaa_net/`).

Hand-derived quantisation bounds, priority scheduling math, static zero-cost-when-unused checks,
and the full headless Godot verification (`net_check.gd`) including 8 clients x 1,000 objects.
"""

from __future__ import annotations

import json
import math
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON = ROOT / "game" / "addons" / "aaa_net"
PROJECT = ROOT / "game" / "project.godot"


# --- Independent hand-math & static hygiene checks (no Godot required) ----------------------------------------------


def _bits_for_range(span: int) -> int:
    return 0 if span <= 0 else span.bit_length()


def test_hand_computed_quantisation_bits_and_error_bounds() -> None:
    """Derive exact wire bit counts and tight error bounds from first principles."""
    # World arena [-250, 250] x [-20, 80] x [-250, 250] m at 1 cm (0.01 m) grid step:
    # X span = 500 m -> 50,000 steps -> 2^15 = 32,768 < 50,001 <= 65,536 = 2^16 -> 16 bits.
    # Y span = 100 m -> 10,000 steps -> 2^13 = 8,192 < 10,001 <= 16,384 = 2^14 -> 14 bits.
    # Z span = 500 m -> 50,000 steps -> 16 bits. Total pos3 = 46 bits.
    step_m = 0.01
    bx = _bits_for_range(math.ceil(500.0 / step_m))
    by = _bits_for_range(math.ceil(100.0 / step_m))
    bz = _bits_for_range(math.ceil(500.0 / step_m))
    assert (bx, by, bz) == (16, 14, 16)
    assert bx + by + bz == 46
    assert step_m * 0.5 == pytest.approx(0.005)
    assert math.sqrt(3.0) * 0.5 * step_m == pytest.approx(0.008660254, rel=1e-6)

    # Smallest-three quaternion with 10-bit signed components in [-1/sqrt(2), +1/sqrt(2)]:
    # 2 bits (largest index) + 3 * 10 bits = 32 bits; worst-case angular error 2*sqrt(6)/(2^10 - 1) rad.
    comp_bits = 10
    assert 2 + 3 * comp_bits == 32
    max_angle_rad = 2.0 * math.sqrt(6.0) / ((1 << comp_bits) - 1)
    assert max_angle_rad == pytest.approx(0.0047888, rel=1e-4)
    assert math.degrees(max_angle_rad) == pytest.approx(0.27438, rel=1e-4)

    # Int ranges and bool:
    assert _bits_for_range(100 - 0) == 7  # health [0, 100]
    assert _bits_for_range(50 - (-10)) == 6  # [-10, 50]
    assert _bits_for_range(3 - 0) == 2  # [0, 3]
    assert _bits_for_range(1) == 1  # bool

    # Bandwidth budget check: 320 B/tick at 20 Hz = 51.2 kbit/s (< 64 kbit/s target),
    # fitting >= 24 full pos+rot moving-object updates (100 bits each) after the 13 B header.
    budget_bytes = 320
    tick_hz = 20.0
    cap_kbps = budget_bytes * 8 * tick_hz / 1000.0
    assert cap_kbps == pytest.approx(51.2)
    assert cap_kbps < 64.0
    payload_bits = (budget_bytes - 13) * 8
    update_bits = 2 + 16 + 4 + 46 + 32
    assert update_bits == 100
    assert payload_bits // update_bits == 24
    # 36-field schema (4 bits each): 104b hdr + 26b spawn hdr + 144b fields = 274 bits -> 35 B minimum.
    assert math.ceil((104 + 26 + 36 * 4) / 8) == 35

    # Reordering condition for uniform +/- jitter_ms at 20 Hz (tick_dt = 50 ms):
    # arrival intervals overlap iff 2 * jitter_ms > 50 ms; at jitter_ms = 35 ms, P(reorder) = 0.5*(20/70)^2.
    jitter_ms, tick_ms = 35.0, 50.0
    assert 2.0 * jitter_ms > tick_ms
    p_reorder = 0.5 * ((2.0 * jitter_ms - tick_ms) / (2.0 * jitter_ms)) ** 2
    assert p_reorder == pytest.approx(200.0 / 4900.0, rel=1e-6)


def _expected_priority_counts(ticks: int = 60) -> tuple[int, int, int]:
    """Exact priority-accumulator schedule for distances 0 m, 25 m, 175 m (weights 1.0, 0.5, 0.125)."""
    half_d = 25.0
    weights = [1.0 / (1.0 + d / half_d) for d in (0.0, 25.0, 175.0)]
    acc = [0.0, 0.0, 0.0]
    sent = [0, 0, 0]
    for _ in range(ticks):
        for i in range(3):
            acc[i] += weights[i]
        best = max(range(3), key=lambda i: (acc[i], -i))
        acc[best] = 0.0
        sent[best] += 1
    return (sent[0], sent[1], sent[2])


def test_hand_computed_priority_accumulator_prevents_starvation() -> None:
    """Exact binary weights 1.0, 0.5, 0.125 give an identical schedule in float32 and float64."""
    sent = _expected_priority_counts(60)
    assert sum(sent) == 60
    assert sent[0] > sent[1] > sent[2] >= 4
    # Near (~8/13), mid (~4/13), far (~1/13) — far comes rarely (~every 12-13 ticks) and never starves.
    assert sent == (37, 18, 5)


def test_addon_is_free_when_unused_and_game_agnostic() -> None:
    """Verify zero autoload, no per-frame polling hooks, no detached Packed casts, and no game-specific names."""
    assert "aaa_net" not in PROJECT.read_text(encoding="utf-8")
    runtime_files = [ADDON / "bit_stream.gd", ADDON / "net_sim.gd", ADDON / "replicator.gd"]
    for path in runtime_files:
        src = path.read_text(encoding="utf-8")
        assert "extends RefCounted" in src, path.name
        assert "func _process(" not in src and "func _physics_process(" not in src, path.name
        assert "as Packed" not in src, f"detached PackedArray cast in {path.name}"
        assert "city-of-no-angels" not in src.lower() and "cona" not in src.lower(), path.name


# --- Headless Godot integration & acceptance tests ------------------------------------------------------------------


@pytest.fixture(scope="module")
def net_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work = tmp_path_factory.mktemp("aaa_net")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_net/net_check.gd")["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    marker = "BUILD NET "
    line = next(entry for entry in lines if entry.startswith(marker))
    return dict(json.loads(line[len(marker) :]))


@pytest.mark.godot
def test_peak_is_worst_client_tick_not_average_or_history_window(net_report: dict[str, Any]) -> None:
    case = net_report["bandwidth_peak"]
    peak = case["expected_peak"]
    report = case["report"]
    assert peak > 0
    assert report["peak_client_kbps"] == pytest.approx(peak)
    assert report["per_client_peak_kbps"] == pytest.approx({"2": peak, "3": 0.0})
    assert report["peak_client_kbps"] > report["mean_kbps_per_client"]
    assert report["peak_client_kbps"] > report["peak_client_mean_kbps"]
    assert case["reset"]["peak_client_kbps"] == 0.0
    assert case["reset"]["per_client_peak_kbps"] == {"2": 0.0, "3": 0.0}


@pytest.mark.godot
def test_quantisation_bit_packing_and_priority_order(net_report: dict[str, Any]) -> None:
    q = net_report["quantisation"]
    assert q["bit_pack_ok"] is True and q["overflow_caught"] is True
    assert q["pos3_bits"] == [16, 14, 16] and q["pos3_total_bits"] == 46
    # Godot Vector3 stores IEEE-754 float32; at |x| <= 250 m, 1 ULP = 2^(floor(log2(250)) - 23) = 2^-16 m.
    f32_ulp_250m = math.ldexp(1.0, math.floor(math.log2(250.0)) - 23)
    assert q["pos3_max_axis_err_m"] <= 0.005 + f32_ulp_250m
    assert q["pos3_max_3d_err_m"] <= q["pos3_bound_m"] + math.sqrt(3.0) * f32_ulp_250m
    assert q["pos3_bound_m"] == pytest.approx(math.sqrt(3.0) * 0.5 * 0.01, rel=1e-6)
    assert q["quat_bits"] == 32 and q["double_cover_ok"] is True
    expected_quat_bound = 2.0 * math.sqrt(6.0) / 1023.0
    assert q["quat_bound_rad"] == pytest.approx(expected_quat_bound, rel=1e-6)
    assert q["quat_max_err_rad"] <= expected_quat_bound + 1e-5
    assert q["int_ok"] is True

    p = net_report["priority"]
    assert p["ticks"] == 60
    assert p["near"] + p["mid"] + p["far"] == 60
    assert (p["near"], p["mid"], p["far"]) == _expected_priority_counts(60), p


@pytest.mark.godot
def test_interpolation_jitter_lifecycle_protocol_edges_and_peer(net_report: dict[str, Any]) -> None:
    ji = net_report["jitter_interp"]
    assert ji["backwards_steps"] == 0, ji
    assert ji["max_interp_err_m"] < 0.025, ji
    assert ji["delay_high_ms"] > ji["delay_low_ms"] + 30.0, ji
    assert ji["delay_recovered_ms"] < ji["delay_high_ms"] - 20.0, ji

    lc = net_report["lifecycle"]
    assert lc["outside_absent"] and lc["entered_ok"] and lc["hysteresis_held"]
    assert lc["left_ok"] and lc["reentered_ok"]
    assert lc["callback_ok"] and lc["late_joined_all"] and lc["destroy_exact"]
    assert lc["sim_dropped"] > 0 and lc["sim_reordered"] > 0 and lc["sim_duplicated"] > 0, lc

    lr = net_report["leave_reenter_ack"]
    assert lr["present"] and lr["pos_ok"] and lr["hp_ok"], lr

    sw = net_report["seq_wrap_and_id"]
    assert sw["updated_after_wrap"] and sw["destroyed_after_wrap"], sw
    assert sw["tombstones_bounded"] and sw["live_intact"], sw

    mc = net_report["malformed_clamp"]
    assert mc["rejected_atomically"] and mc["accepted_valid"] and mc["pos_clamped"] and mc["hp_clamped"], mc

    sl = net_report["schema_limits"]
    assert sl["wide_field35_ok"] and sl["min_budget_bytes"] == 35, sl

    mp = net_report["multiplayer_peer"]
    assert mp["matched"] == mp["total"] == 20 and mp["mode_ok"], mp
    assert mp["rogue_ignored"] and mp["other_channel_preserved"] and mp["rebind_disconnected"], mp


@pytest.mark.godot
@pytest.mark.parametrize(
    ("mode", "expected"),
    [
        ("bad_empty", "field count 0 outside 1..56"),
        ("bad_fields", "field count 57 outside 1..56"),
        ("bad_oversized", "exceeding packet payload budget"),
    ],
)
def test_invalid_schemas_and_oversized_budget_are_refused(settings: Settings, mode: str, expected: str) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).build("res://addons/aaa_net/net_check.gd", [mode])
    assert expected in json.dumps(refused.value.to_dict()).lower()


@pytest.mark.godot
def test_scale_8_clients_1000_objects_bandwidth_convergence_and_cost(net_report: dict[str, Any]) -> None:
    sc = net_report["scale"]
    assert sc["clients"] == 8 and sc["objects"] == 1000 and sc["movers"] == 200
    assert sc["exact_auth"] == sc["total_pairs"] == 8000, sc
    assert sc["exact_interp"] == sc["total_pairs"] == 8000, sc
    assert sc["max_pos_err_m"] < 1e-4 and sc["max_rot_err_rad"] < 1e-3, sc
    assert sc["idle_total_bits"] == 0, "delta compression must send 0 bits once all 1,000 objects are clean"

    # Active-motion tracking accuracy during the 80 moving ticks (not only after static drain).
    am = sc["active_motion"]
    assert am["min_movers_updated"] == 200, am
    assert am["near_samples"] > 0 and am["far_samples"] > 0, am
    assert am["near_mean_err_m"] < 1.5, am
    assert am["near_mean_err_m"] < am["far_mean_err_m"], am

    sim = sc["sim"]
    assert sim["dropped"] > 0 and sim["duplicated"] > 0 and sim["reordered"] > 0, sim
    assert sim["client_duplicates_ignored"] > 0 and sim["malformed_packets"] == 0, sim

    bw = sc["bandwidth"]
    assert bw["mean_kbps_per_client"] < 64.0, bw["mean_kbps_per_client"]
    assert bw["peak_client_kbps"] <= 51.2 + 1e-6, bw["peak_client_kbps"]
    assert bw["peak_client_kbps"] == pytest.approx(max(bw["per_client_peak_kbps"].values()))
    assert bw["peak_client_mean_kbps"] == pytest.approx(max(bw["per_client_kbps"].values()))
    assert bw["mean_kbps_per_client"] > 20.0, "must actually be replicating active movers"

    # Exact bit-level bandwidth report accounting: every single wire bit accounted for.
    ov = bw["overhead_bits"]
    field_sum = sum(entry["bits"] for entry in bw["by_field"].values())
    type_sum = sum(entry["bits"] for entry in bw["by_type"].values())
    assert ov["packet_header"] + ov["entry_header"] + field_sum + ov["byte_padding"] == bw["total_bits"]
    assert ov["packet_header"] + type_sum + ov["byte_padding"] == bw["total_bits"]
    assert bw["by_type"]["mover"]["bits"] > bw["by_type"]["prop"]["bits"]
    assert bw["by_field"]["mover.pos"]["bits"] > bw["by_field"]["mover.rot"]["bits"] > 0
    assert len(bw["series"]["tick"]) == 120 and len(bw["series"]["total_kbps_per_client"]) == 120
    assert len(bw["series"]["by_type_kbps"]["mover"]) == 120

    # Efficiency budget: fast server ticks and bounded memory with no steady-state allocation growth.
    cpu = sc["server_tick_ms"]
    mem = sc["memory_mb"]
    assert cpu["mean"] < 15.0 and cpu["p95"] < 25.0, cpu
    assert mem["footprint"] < 16.0 and abs(mem["steady_delta"]) < 1.0, mem
    print(
        f"aaa_net 8c x 1000obj (200 moving, 10% loss, 100+/-35ms): "
        f"bw mean={bw['mean_kbps_per_client']:.2f} peak={bw['peak_client_kbps']:.2f} kbit/s/client | "
        f"live_err near={am['near_mean_err_m']:.3f}m far={am['far_mean_err_m']:.3f}m | "
        f"cpu mean={cpu['mean']:.2f} p95={cpu['p95']:.2f} max={cpu['max']:.2f} ms/tick | "
        f"mem footprint={mem['footprint']:.2f} MB steady_delta={mem['steady_delta']:.3f} MB"
    )
