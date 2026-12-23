"""Memory, load-time and frame-time budgets (T13): per-scene *.budget.toml gates, Theil-Sen soak leak detection,
noise-aware run diffs, CLI/playtest integration, efficiency bounds, and the in-game memory inspector."""

from __future__ import annotations

import json
import math
import time
import tomllib
import tracemalloc
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform import budgets, cli, process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.reference import tagged
from aaa_platform.service import Platform

MIB = 1024 * 1024


def _sample_perf(
    *,
    scene: str = "res://slices/pool/pool.tscn",
    gpu: str = "NVIDIA GeForce RTX 3080",
    quality: str = "high",
    video_mb: float = 1200.0,
    texture_mb: float = 600.0,
    buffer_mb: float = 200.0,
    rt_mb: float | None = 400.0,
    ram_mb: float = 512.0,
    load_ms: float = 1400.0,
    frame_samples: list[float] | None = None,
    frame_p50: float = 10.0,
    frame_p95: float = 12.0,
    frame_p99: float = 13.5,
    frame_max: float = 16.0,
    draw_calls: int = 800,
    primitives: int = 900_000,
    objects: int = 1200,
    nodes: int = 1500,
    orphan_nodes: int = 0,
    resources: int = 420,
    holders: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    memory: dict[str, Any] = {
        "static_bytes": int(ram_mb * MIB),
        "static_peak_bytes": int((ram_mb + 32.0) * MIB),
        "video_bytes": int(video_mb * MIB),
        "texture_bytes": int(texture_mb * MIB),
        "buffer_bytes": int(buffer_mb * MIB),
    }
    if rt_mb is not None:
        memory["render_target_bytes"] = int(rt_mb * MIB)
    if holders is not None:
        memory["holders"] = {"largest": holders}
    if frame_samples is not None:
        arr = np.asarray(frame_samples, dtype=np.float64)
        frame_stats = {
            "mean": float(np.mean(arr)),
            "median": float(np.median(arr)),
            "p95": float(np.percentile(arr, 95)),
            "p99": float(np.percentile(arr, 99)),
            "max": float(np.max(arr)),
            "min": float(np.min(arr)),
        }
    else:
        frame_stats = {
            "mean": frame_p50,
            "median": frame_p50,
            "p95": frame_p95,
            "p99": frame_p99,
            "max": frame_max,
            "min": frame_p50 * 0.9,
        }
    perf: dict[str, Any] = {
        "frames": len(frame_samples) if frame_samples is not None else 120,
        "load_ms": load_ms,
        "frame_ms": frame_stats,
        "render_cpu_ms": {"median": 4.0},
        "render_gpu_ms": {"median": 8.0},
        "memory": memory,
        "scene": {
            "draw_calls": draw_calls,
            "primitives": primitives,
            "objects": objects,
            "nodes": nodes,
            "orphan_nodes": orphan_nodes,
            "resources": resources,
        },
    }
    if frame_samples is not None:
        perf["samples"] = {"frame_ms": frame_samples}
    return {
        "run": {
            "run_id": "test-run",
            "scene": scene,
            "quality": quality,
            "load_ms": load_ms,
            "hardware": {"gpu": gpu},
        },
        "perf": perf,
    }


# --- 1. Budget check & init (hand-computed) ------------------------------------------------------------------------


def test_budget_check_hand_computed_pass_fail_table_and_holders(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    budget_file = tmp_path / "pool.budget.toml"
    budget_file.write_text(
        """
schema = 1
scene = "res://slices/pool/pool.tscn"

[tiers.rtx_3080]
match = ["RTX 3080"]

[tiers.rtx_3080.high]
vram_mb = 1500.0
vram_textures_mb = 500.0
vram_buffers_mb = 250.0
vram_render_targets_mb = 450.0
ram_mb = 500.0
load_ms = 2000.0
frame_p50_ms = 12.0
frame_p95_ms = 15.0
frame_p99_ms = 16.0
frame_worst_ms = 20.0
draw_calls = 1000
primitives = 1000000
objects = 1500
nodes = 2000
orphan_nodes = 0
""",
        encoding="utf-8",
    )
    holders = [
        {"kind": "texture", "path": "res://tex/small.png", "bytes": 4 * MIB},
        {"kind": "texture", "path": "res://tex/huge.png", "bytes": 64 * MIB, "detail": "4096x4096"},
        {"kind": "mesh", "path": "res://mesh/statue.glb", "bytes": 32 * MIB},
        {"kind": "audio", "path": "res://audio/music.wav", "bytes": 24 * MIB},
        {"kind": "texture", "path": "res://tex/lightmap.exr", "bytes": 48 * MIB},
        {"kind": "mesh", "path": "res://mesh/floor.glb", "bytes": 16 * MIB},
    ]

    # Passing report with explicit render_target_bytes (400 MB <= 450 MB).
    ok_perf = tmp_path / "perf_ok.json"
    ok_perf.write_text(
        json.dumps(
            _sample_perf(
                video_mb=1050.0,
                texture_mb=450.0,
                buffer_mb=200.0,
                rt_mb=400.0,
                ram_mb=480.0,
                holders=holders,
            )
        ),
        encoding="utf-8",
    )
    assert cli.main(["budget", "check", str(ok_perf), "--budget", str(budget_file)]) == 0
    ok_out = json.loads(capsys.readouterr().out)
    assert ok_out["passed"] is True
    assert ok_out["tier"] == "rtx_3080" and ok_out["preset"] == "high"
    rt_row = next(r for r in ok_out["checks"] if r["metric"] == "vram_render_targets_mb")
    assert rt_row["actual"] == pytest.approx(400.0, abs=1e-3)

    # Omitting render_target_bytes must NOT fabricate video - texture - buffer (that residual is VMA overhead).
    no_rt = budgets.check_budget(_sample_perf(rt_mb=None), budget_file)
    assert no_rt["passed"] is False
    assert any(v["metric"] == "vram_render_targets_mb" and v["status"] == "missing" for v in no_rt["violations"])
    # Top 5 holders sorted descending by size; smallest 4 MB dropped.
    assert [h["path"] for h in ok_out["largest_holders"]] == [
        "res://tex/huge.png",
        "res://tex/lightmap.exr",
        "res://mesh/statue.glb",
        "res://audio/music.wav",
        "res://mesh/floor.glb",
    ]

    # Failing report: texture_mb=600 (over 500 by +100 = +20%), ram_mb=550 (over 500 by +50 = +10%), orphan_nodes=3.
    bad_perf = tmp_path / "perf_bad.json"
    bad_perf.write_text(
        json.dumps(_sample_perf(texture_mb=600.0, ram_mb=550.0, orphan_nodes=3, holders=holders)),
        encoding="utf-8",
    )
    assert cli.main(["budget", "check", str(bad_perf), "--budget", str(budget_file)]) == 1
    bad_out = json.loads(capsys.readouterr().out)
    assert bad_out["passed"] is False
    by_key = {v["metric"]: v for v in bad_out["violations"]}
    assert set(by_key) == {"vram_textures_mb", "ram_mb", "orphan_nodes"}
    assert by_key["vram_textures_mb"]["over"] == pytest.approx(100.0, abs=1e-3)
    assert by_key["vram_textures_mb"]["over_pct"] == pytest.approx(20.0, abs=1e-2)
    assert by_key["ram_mb"]["over"] == pytest.approx(50.0, abs=1e-3)
    assert by_key["ram_mb"]["over_pct"] == pytest.approx(10.0, abs=1e-2)
    assert by_key["orphan_nodes"]["over"] == 3
    assert "VRAM textures" in bad_out["table"] and "OVER" in bad_out["table"]
    assert "res://tex/huge.png" in bad_out["table"]

    # --table prints the readable table directly and preserves exit code 1.
    assert cli.main(["budget", "check", str(bad_perf), "--budget", str(budget_file), "--table"]) == 1
    table_stdout = capsys.readouterr().out
    assert "Budget check [rtx_3080.high]" in table_stdout
    assert "res://tex/huge.png" in table_stdout


def test_budget_check_rejects_unknown_metric_and_missing_values(tmp_path: Path) -> None:
    bad_toml = tmp_path / "typo.budget.toml"
    bad_toml.write_text("[tiers.default.high]\nvram_typo_mb = 100.0\n", encoding="utf-8")
    perf_file = tmp_path / "perf.json"
    perf_file.write_text(json.dumps(_sample_perf()), encoding="utf-8")
    assert cli.main(["budget", "check", str(perf_file), "--budget", str(bad_toml)]) == 2

    # Missing budgeted metric must fail, never silently pass.
    strict_toml = tmp_path / "strict.budget.toml"
    strict_toml.write_text("[tiers.default.high]\norphan_nodes = 0\n", encoding="utf-8")
    stripped = _sample_perf()
    del stripped["perf"]["scene"]["orphan_nodes"]
    result = budgets.check_budget(stripped, strict_toml, tier="default", preset="high")
    assert result["passed"] is False
    assert result["violations"][0]["status"] == "missing"


def test_budget_init_applies_margin_and_merges_tiers(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    perf_hi = tmp_path / "hi.json"
    perf_hi.write_text(
        json.dumps(_sample_perf(gpu="RTX 3080", quality="high", ram_mb=500.0, draw_calls=801, orphan_nodes=0)),
        encoding="utf-8",
    )
    perf_lo = tmp_path / "lo.json"
    perf_lo.write_text(
        json.dumps(_sample_perf(gpu="Steam Deck", quality="low", ram_mb=300.0, draw_calls=400, orphan_nodes=0)),
        encoding="utf-8",
    )
    out = tmp_path / "pool.budget.toml"

    assert cli.main(["budget", "init", str(perf_hi), "--out", str(out), "--margin", "15"]) == 0
    _ = capsys.readouterr()
    assert cli.main(["budget", "init", str(perf_lo), "--out", str(out), "--margin", "20"]) == 0
    _ = capsys.readouterr()

    parsed = tomllib.loads(out.read_text(encoding="utf-8"))
    # Hand-computed: 500 * 1.15 = 575.0; ceil(801 * 1.15) = ceil(921.15) = 922; orphan_nodes stays 0.
    assert parsed["tiers"]["rtx_3080"]["high"]["ram_mb"] == pytest.approx(575.0)
    assert parsed["tiers"]["rtx_3080"]["high"]["draw_calls"] == 922
    assert parsed["tiers"]["rtx_3080"]["high"]["orphan_nodes"] == 0
    # Second tier merged without erasing the first.
    assert parsed["tiers"]["steam_deck"]["low"]["ram_mb"] == pytest.approx(360.0)
    assert parsed["tiers"]["steam_deck"]["low"]["draw_calls"] == 480
    # Checking the originating runs against the initialized budget passes.
    assert cli.main(["budget", "check", str(perf_hi), "--budget", str(out)]) == 0
    assert cli.main(["budget", "check", str(perf_lo), "--budget", str(out)]) == 0


def test_budget_init_escapes_control_chars_and_preserves_quoted_keys(tmp_path: Path) -> None:
    out = tmp_path / "quoted.budget.toml"
    out.write_text(
        'schema = 1\n\n[tiers."RTX 3080 (Lab)"."ultra.1"]\nram_mb = 2048.0\n',
        encoding="utf-8",
    )
    perf = _sample_perf(scene="res://slices/a\tb/pool.tscn", gpu="Vendor\nGPU\t3080", quality="high")
    budgets.init_budget(perf, out, margin_pct=10.0)
    parsed = tomllib.loads(out.read_text(encoding="utf-8"))
    assert parsed["tiers"]["RTX 3080 (Lab)"]["ultra.1"]["ram_mb"] == pytest.approx(2048.0)
    assert parsed["scene"] == "res://slices/a\tb/pool.tscn"
    assert parsed["tiers"]["vendor_gpu_3080"]["match"] == ["Vendor\nGPU\t3080"]


def test_soak_handles_unsorted_timestamps_and_rejects_nan_or_malformed_inputs() -> None:
    # Unsorted timestamps for an exact 1.0 %/h leak over 1 hour must report positive duration_hours == 1.0 and fail.
    t_sorted = np.array([0.0, 900.0, 1800.0, 2700.0, 3600.0])
    y_sorted = 100.0 * (1.0 + 0.01 * t_sorted / 3600.0)
    order = [3, 0, 4, 1, 2]
    res = budgets.analyze_soak(
        {"soak": {"t_s": t_sorted[order].tolist(), "ram_bytes": y_sorted[order].tolist()}},
        warmup_fraction=0.0,
    )
    assert res["duration_hours"] == pytest.approx(1.0, abs=1e-4)
    assert res["passed"] is False and res["leaks"] == ["ram"]
    assert res["metrics"]["ram"]["growth_pct_per_hour"] == pytest.approx(1.0, abs=1e-4)

    # NaN, non-numeric entries and ragged world-stream frames must raise AaaError("bad_soak"), never silently pass.
    for bad in (
        {"soak": {"t_s": [0, 10, 20, 30], "ram_bytes": [100.0, float("nan"), 102.0, 103.0]}},
        {"soak": {"t_s": [0, 10, 20, 30], "ram_bytes": [100.0, None, 102.0, 103.0]}},
        {"soak": {"t_s": [0, 10, "x", 30], "ram_bytes": [100.0, 101.0, 102.0, 103.0]}},
        {"columns": ["t", "memory_mb"], "frames": [[0.0, 100.0], [10.0]]},
    ):
        with pytest.raises(AaaError) as exc:
            budgets.analyze_soak(bad, warmup_fraction=0.0)
        assert exc.value.code == "bad_soak"

    # Non-finite samples in diff_runs must raise AaaError("bad_perf").
    bad_diff = _sample_perf()
    bad_diff["perf"]["samples"] = {"frame_ms": [10.0, float("nan"), 10.0, 10.0]}
    with pytest.raises(AaaError) as diff_exc:
        budgets.diff_runs(bad_diff, _sample_perf())
    assert diff_exc.value.code == "bad_perf"


# --- 2. Soak leak detection: Theil-Sen + Sen CI (hand-computed) ----------------------------------------------------


def test_theil_sen_exact_hand_computed_slope_outlier_resistance_and_sen_ci() -> None:
    # 5 points over 1 hour: exact 1.0 MB/h = 1.0 %/h leak, even with a huge 5x spike at the midpoint.
    t_h = np.array([0.0, 0.25, 0.50, 0.75, 1.0])
    y_clean = np.array([100.0, 100.25, 100.50, 100.75, 101.0])
    slope, lo, hi, base = budgets.theil_sen_slope(t_h, y_clean, confidence=0.95)
    assert (slope, lo, hi, base) == pytest.approx((1.0, 1.0, 1.0, 100.0), abs=1e-12)

    # Spike 500.0 at t=0.5: 6 of 10 pairwise slopes are 1.0, 2 are negative, 2 are +800/+1599 -> exact median is 1.0!
    y_spike = np.array([100.0, 100.25, 500.0, 100.75, 101.0])
    slope_s, _, _, base_s = budgets.theil_sen_slope(t_h, y_spike, confidence=0.95)
    assert slope_s == pytest.approx(1.0, abs=1e-12)
    assert base_s == pytest.approx(100.0, abs=1e-12)

    # Hand-computed Sen (1968) CI indices for n=10 strictly increasing x (N=45 pairs, 95% CI):
    # Var(S) = 10*9*25 / 18 = 125.0; C_alpha = 1.95996398454 * sqrt(125) = 21.91306;
    # lo_idx = floor((45 - 21.91306)/2) = 11; hi_idx = ceil((45 + 21.91306)/2) - 1 = 33.
    x10 = np.arange(10, dtype=np.float64) * 0.1
    y10 = np.array([100.0, 100.4, 99.8, 101.1, 100.9, 102.0, 101.5, 102.8, 103.1, 103.5])
    pair_slopes = sorted((y10[j] - y10[i]) / (x10[j] - x10[i]) for i in range(10) for j in range(i + 1, 10))
    slope10, lo10, hi10, _ = budgets.theil_sen_slope(x10, y10, confidence=0.95)
    assert slope10 == pytest.approx(pair_slopes[22], abs=1e-12)
    assert lo10 == pytest.approx(pair_slopes[11], abs=1e-12)
    assert hi10 == pytest.approx(pair_slopes[33], abs=1e-12)


def test_soak_passes_noise_and_gc_sawtooth_and_catches_1pct_per_hour_leak(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    # 121 samples over 1 hour (exact 30 s step: 0, 30, ..., 600, ..., 3600).
    t_s = np.arange(121, dtype=np.float64) * 30.0
    # Warmup ramp during first 400 s that flattens out: must NOT cause a false positive after warmup_seconds=600.
    warmup_ramp = np.minimum(t_s / 400.0, 1.0) * 50.0 * MIB

    # A) Pure noise + periodic GC sawtooth (+/- 2% sawtooth + 0.5% Gaussian = ~5% peak-to-peak swings,
    # 5x larger than the 1%/h leak bar): must PASS across all 25 seeds with zero false positives.
    false_positives = 0
    for seed in range(25):
        rng = np.random.default_rng(seed)
        sawtooth = (((np.arange(t_s.size) + seed) % 10) / 10.0 - 0.45) * 0.02 * (500.0 * MIB)
        ram = 500.0 * MIB + warmup_ramp + sawtooth + rng.normal(0.0, 0.005 * 500.0 * MIB, t_s.size)
        vram = 1000.0 * MIB + rng.normal(0.0, 0.005 * 1000.0 * MIB, t_s.size)
        nodes = 1500.0 + rng.integers(-8, 9, t_s.size)
        resources = 400.0 + rng.integers(-3, 4, t_s.size)
        res = budgets.analyze_soak(
            {
                "soak": {
                    "t_s": t_s.tolist(),
                    "ram_bytes": ram.tolist(),
                    "vram_bytes": vram.tolist(),
                    "nodes": nodes.tolist(),
                    "resources": resources.tolist(),
                }
            },
            warmup_seconds=600.0,
        )
        if not res["passed"]:
            false_positives += 1
    assert false_positives == 0, f"noise triggered {false_positives}/25 false leak failures"

    # Huge endpoint noise where naive (end - start) / start > +5% would false-fail, while Theil-Sen CI spans 0.
    rng_big = np.random.default_rng(123)
    noisy_flat = 500.0 * MIB + rng_big.normal(0.0, 0.03 * 500.0 * MIB, t_s.size)
    noisy_flat[20] = 475.0 * MIB  # -5% dip right at post-warmup start
    noisy_flat[-1] = 525.0 * MIB  # +5% spike right at end (+10.5% endpoint jump!)
    big_noise_res = budgets.analyze_soak(
        {"soak": {"t_s": t_s.tolist(), "ram_bytes": noisy_flat.tolist()}},
        warmup_seconds=600.0,
    )
    assert big_noise_res["passed"] is True
    assert big_noise_res["metrics"]["ram"]["ci_low_pct_per_hour"] <= 0.0

    # B) Real 1.0 %/hour RAM leak on top of +/- 0.15% noise: must FAIL with 'ram' leaked, others clean.
    rng = np.random.default_rng(42)
    base_ram = 550.0 * MIB  # post-warmup baseline
    hours_post = np.maximum(0.0, t_s - 600.0) / 3600.0
    leaking_ram = (
        base_ram
        + warmup_ramp
        - 50.0 * MIB
        + base_ram * 0.01 * hours_post
        + rng.normal(0.0, 0.0015 * base_ram, t_s.size)
    )
    soak_file = tmp_path / "soak_leak.json"
    soak_file.write_text(
        json.dumps(
            {
                "perf": {
                    "soak": {
                        "t_s": t_s.tolist(),
                        "ram_bytes": leaking_ram.tolist(),
                        "vram_bytes": (1000.0 * MIB + rng.normal(0.0, 2.0 * MIB, t_s.size)).tolist(),
                        "nodes": (1500.0 + rng.integers(-4, 5, t_s.size)).tolist(),
                        "resources": (400.0 + rng.integers(-2, 3, t_s.size)).tolist(),
                    }
                }
            }
        ),
        encoding="utf-8",
    )
    assert cli.main(["budget", "soak", str(soak_file), "--warmup-seconds", "600"]) == 1
    out = json.loads(capsys.readouterr().out)
    assert out["passed"] is False
    assert out["leaks"] == ["ram"]
    assert 0.9 <= out["metrics"]["ram"]["growth_pct_per_hour"] <= 1.2
    assert out["metrics"]["ram"]["ci_low_pct_per_hour"] > 0.0

    # Exact 1.0 %/hour leak (zero noise) also fails at the default 1.0 %/h limit.
    exact_1pct = budgets.analyze_soak(
        {"soak": {"t_s": t_s.tolist(), "ram_bytes": (base_ram * (1.0 + 0.01 * hours_post)).tolist()}},
        warmup_seconds=600.0,
    )
    assert exact_1pct["passed"] is False and exact_1pct["leaks"] == ["ram"]
    assert exact_1pct["metrics"]["ram"]["growth_pct_per_hour"] == pytest.approx(1.0, abs=1e-4)

    # C) Benign 0.25 %/hour drift well under 1 %/h limit: must PASS as drift.
    benign_ram = base_ram + base_ram * 0.0025 * hours_post + rng.normal(0.0, 0.0005 * base_ram, t_s.size)
    benign = budgets.analyze_soak(
        {"soak": {"t_s": t_s.tolist(), "ram_bytes": benign_ram.tolist()}},
        warmup_seconds=600.0,
    )
    assert benign["passed"] is True
    assert benign["metrics"]["ram"]["status"] == "drift"
    assert benign["metrics"]["ram"]["growth_pct_per_hour"] < 1.0


# --- 3. Noise-aware diff (hand-computed) ---------------------------------------------------------------------------


def test_budget_diff_separates_real_growth_from_run_noise(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    # Construct two 100-frame runs with exact known MAD: alternating -0.5, +0.5 around median -> MAD = 0.5 ms,
    # robust scale = 1.4826 * 0.5 = 0.7413 ms (IQR = 1.0 / 1.34898 = 0.7413 ms),
    # SE_p50 = 1.253314 * sqrt(2 * 0.7413^2 / 100) = 0.13139 ms, 95% band = 1.95996 * 0.13139 = 0.2575 ms.
    offsets = np.array([-0.5, 0.5] * 50)
    run_a = _sample_perf(
        frame_samples=(10.0 + offsets).tolist(),
        draw_calls=500,
        video_mb=1000.0,
        holders=[{"kind": "texture", "path": "res://tex/wall.png", "bytes": 8 * MIB}],
    )
    # Run B: frame_p50 shifts by +0.15 ms (< 0.2575 ms -> NOISE!), draw_calls +40 (GREW!), vram -100 MB (SHRANK!).
    run_b = _sample_perf(
        frame_samples=(10.15 + offsets).tolist(),
        draw_calls=540,
        video_mb=900.0,
        holders=[
            {"kind": "texture", "path": "res://tex/wall.png", "bytes": 16 * MIB},
            {"kind": "mesh", "path": "res://mesh/new_prop.glb", "bytes": 12 * MIB},
        ],
    )
    file_a, file_b = tmp_path / "a.json", tmp_path / "b.json"
    file_a.write_text(json.dumps(run_a), encoding="utf-8")
    file_b.write_text(json.dumps(run_b), encoding="utf-8")

    # Default diff exits 0; --fail-on-growth exits 1 because draw_calls grew.
    assert cli.main(["budget", "diff", str(file_a), str(file_b)]) == 0
    out = json.loads(capsys.readouterr().out)
    by_metric = {row["metric"]: row for row in out["changes"]}
    assert by_metric["frame_p50_ms"]["noise"] == pytest.approx(0.258, abs=0.005)
    assert by_metric["frame_p50_ms"]["direction"] == "noise"
    assert by_metric["draw_calls"]["direction"] == "grew"
    assert by_metric["vram_mb"]["direction"] == "shrank"
    assert [h["path"] for h in out["holders_grew"]] == ["res://mesh/new_prop.glb", "res://tex/wall.png"]

    assert cli.main(["budget", "diff", str(file_a), str(file_b), "--fail-on-growth"]) == 1
    _ = capsys.readouterr()

    # Large +1.0 ms frame shift (> 0.2575 ms noise band) MUST be classified as grew.
    run_c = _sample_perf(frame_samples=(11.0 + offsets).tolist(), draw_calls=500, video_mb=1000.0)
    diff_c = budgets.diff_runs(run_a, run_c, fail_on_growth=True)
    assert diff_c["passed"] is False
    assert any(row["metric"] == "frame_p50_ms" for row in diff_c["grew"])


# --- 4. Playtest --perf --budget integration -----------------------------------------------------------------------


def test_playtest_budget_integration_without_godot(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    # --budget without --perf fails immediately before starting Godot.
    assert cli.main(["playtest", "--no-shots", "--budget"]) == 2
    err = json.loads(capsys.readouterr().out)
    assert err["error"]["code"] == "bad_request"

    # Fake a playtest run writing perf.json into tmp_path/fake_run and verify pass + fail gates.
    run_dir = tmp_path / "fake_run"
    run_dir.mkdir()
    budget_file = tmp_path / "scene.budget.toml"
    budget_file.write_text("[tiers.rtx_3080.medium]\nram_mb = 500.0\ndraw_calls = 900\n", encoding="utf-8")

    def fake_playtest(ram_mb: float) -> Any:
        def _run(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            perf = _sample_perf(quality="medium", ram_mb=ram_mb, draw_calls=800)
            (run_dir / "perf.json").write_text(json.dumps(perf), encoding="utf-8")
            return {"status": "pass", "run": perf["run"], "steps": [], "artifacts": str(run_dir)}

        return _run

    platform = Platform()
    monkeypatch.setattr(platform.godot, "playtest", fake_playtest(480.0))
    ok = platform.playtest(shots=False, route=None, perf_seconds=2.0, quality="medium", budget=str(budget_file))
    assert ok["status"] == "pass" and ok["budget"]["passed"] is True

    monkeypatch.setattr(platform.godot, "playtest", fake_playtest(620.0))
    bad = platform.playtest(shots=False, route=None, perf_seconds=2.0, quality="medium", budget=str(budget_file))
    assert bad["status"] == "fail" and bad["budget"]["passed"] is False
    assert bad["budget"]["violations"][0]["metric"] == "ram_mb"


# --- 5. Efficiency test: CPU time and memory on realistic 1-hour soak & 3600-frame runs ----------------------------


def test_budget_tools_efficiency_on_realistic_load(tmp_path: Path) -> None:
    # Realistic 1-hour soak at 1 Hz (3,600 samples x 4 metrics) + 3,600 frame-time samples.
    rng = np.random.default_rng(7)
    t_s = np.arange(3600, dtype=np.float64)
    soak_data = {
        "soak": {
            "t_s": t_s.tolist(),
            "ram_bytes": (512.0 * MIB * (1.0 + 0.015 * t_s / 3600.0) + rng.normal(0.0, 0.5 * MIB, 3600)).tolist(),
            "vram_bytes": (1024.0 * MIB + rng.normal(0.0, 1.0 * MIB, 3600)).tolist(),
            "nodes": (2000.0 + rng.integers(-5, 6, 3600)).tolist(),
            "resources": (600.0 + rng.integers(-2, 3, 3600)).tolist(),
        }
    }
    perf_a = _sample_perf(frame_samples=(12.0 + rng.normal(0.0, 0.4, 3600)).tolist())
    perf_b = _sample_perf(frame_samples=(12.6 + rng.normal(0.0, 0.4, 3600)).tolist())
    budget_file = tmp_path / "bench.budget.toml"
    budgets.init_budget(perf_a, budget_file, margin_pct=10.0)

    tracemalloc.start()
    t0 = time.perf_counter()
    soak_res = budgets.analyze_soak(soak_data)
    soak_ms = (time.perf_counter() - t0) * 1000.0
    _, soak_peak_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()

    tracemalloc.start()
    t1 = time.perf_counter()
    check_res = budgets.check_budget(perf_a, budget_file)
    diff_res = budgets.diff_runs(perf_a, perf_b)
    gate_ms = (time.perf_counter() - t1) * 1000.0
    _, gate_peak_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()

    assert soak_res["passed"] is False and soak_res["leaks"] == ["ram"]
    assert check_res["passed"] is True
    assert any(r["metric"] == "frame_p50_ms" for r in diff_res["grew"])
    # Stated Python budgets: soak (3600x4) < 500 ms and < 32 MB peak; check+diff (3600 frames) < 100 ms and < 16 MB.
    assert soak_ms < 500.0 and soak_peak_bytes < 32 * MIB
    assert gate_ms < 100.0 and gate_peak_bytes < 16 * MIB
    print(
        f"EFFICIENCY python soak(3600x4)={soak_ms:.2f} ms peak={soak_peak_bytes / MIB:.2f} MB; "
        f"check+diff(3600 frames)={gate_ms:.2f} ms peak={gate_peak_bytes / MIB:.2f} MB"
    )


# --- 6. Godot headless tests (run by lead via NEEDS GODOT) ---------------------------------------------------------


@pytest.mark.godot
def test_memory_inspector_exact_sizes_and_efficiency_in_godot(settings: Settings) -> None:
    probe = Path(__file__).parent / "gdscripts" / "memory_inspector_check.gd"
    game = str(settings.require_project())
    run = process.run(
        [str(settings.require_godot()), "--headless", "--path", game, "--script", str(probe)], timeout=120
    )
    lines = run.lines_with("MEMORY_CHECK ")
    assert lines, run.output[-2000:]
    data = tagged(lines, "MEMORY_CHECK")

    exact = data["exact"]
    # Exact hand-computed texture bytes:
    # 512*512*4 = 1048576 (mat + Sprite3D => 2), 128*128*16 = 262144 (1), 256*256*2 = 131072 (1),
    # 64*64*4 = 16384 for internal child AND untyped GDScript var (1 each).
    assert [(t["path"], t["bytes"], t["users"]) for t in exact["textures"]] == [
        ("res://synthetic/big_albedo.png", 512 * 512 * 4, 2),
        ("res://synthetic/hdr_mask.exr", 128 * 128 * 16, 1),
        ("res://synthetic/rg_detail.png", 256 * 256 * 2, 1),
        ("res://synthetic/internal_child.png", 64 * 64 * 4, 1),
        ("res://synthetic/untyped_var.png", 64 * 64 * 4, 1),
    ]
    # Exact Godot 4 GPU mesh bytes (RenderingServer.mesh_surface_make_offsets_from_format):
    # uncompressed with normal+uv (Godot adds tangent): 12 + 4 + 4 + 8 = 28 B/v;
    # compressed (ARRAY_FLAG_COMPRESS_ATTRIBUTES): 8 + 4 + 0 + 4 = 16 B/v;
    # PointMesh (1 vertex, no index array): 12 B.
    assert [(m["path"], m["bytes"], m["users"]) for m in exact["meshes"]] == [
        ("res://synthetic/big_mesh.res", 4000 * 28 + 6000 * 2, 25),
        ("res://synthetic/comp_mesh.res", 1000 * 16 + 1500 * 2, 1),
        ("res://synthetic/small_mesh.res", 100 * 28 + 150 * 2, 1),
        ("res://synthetic/point.res", 12, 1),
    ]
    assert [(a["path"], a["bytes"]) for a in exact["audio"]] == [
        ("res://synthetic/ambience.wav", 200000),
        ("res://synthetic/click.wav", 16000),
    ]
    # SubViewport (512x256, 3D, MSAA 4x, 1024^2 16-bit shadow atlas):
    # color (8 B/px) + depth (4*4 B/px) + MSAA color (8*4 B/px) + shadow atlas (1024^2*2) = 9,437,184 B.
    expected_rt = 512 * 256 * (8 + 16 + 32) + 1024 * 1024 * 2
    assert exact["totals"]["render_target_bytes"] == expected_rt
    assert exact["largest"][0]["path"] == "res://synthetic/big_albedo.png"

    bench = data["bench"]
    assert bench["perf_has_buffer_bytes"] and bench["perf_has_render_target_bytes"]
    assert bench["perf_has_allocator_overhead_bytes"]
    assert bench["perf_has_orphan_nodes"] and bench["perf_has_resources"]
    assert bench["perf_has_holders"] and bench["perf_has_soak"]
    assert bench["soak_sample_count"] >= 600, "soak sampling must actually execute during the 600-frame benchmark"
    # Stated Godot budgets: on-demand inspect of 500 nodes < 50 ms, zero retained memory (< 64 KB allocator jitter),
    # PerfRecorder.sample() < 0.2 ms/frame and < 256 KB over 600 frames.
    assert bench["inspect_median_ms"] < 50.0
    assert abs(bench["inspect_retained_bytes"]) < 64 * 1024
    assert bench["sample_ms_per_frame"] < 0.2
    assert bench["sample_mem_delta_bytes"] < 256 * 1024
    print(
        f"EFFICIENCY godot inspect(500 nodes)={bench['inspect_median_ms']:.3f} ms "
        f"retained={bench['inspect_retained_bytes']} B; "
        f"PerfRecorder.sample={bench['sample_ms_per_frame']:.4f} ms/frame "
        f"soak_samples={bench['soak_sample_count']} "
        f"delta_600f={bench['sample_mem_delta_bytes'] / 1024.0:.1f} KB"
    )


@pytest.mark.godot
def test_playtest_perf_and_budget_roundtrip_headless(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.playtest(
        shots=False, route=None, perf_seconds=1.5, headless=True, scene="res://slices/pool/pool.tscn"
    )
    assert first["status"] == "pass"
    perf_path = Path(first["artifacts"]) / "perf.json"
    assert perf_path.is_file()
    perf_data = budgets.load_json_file(perf_path)
    assert "buffer_bytes" in perf_data["perf"]["memory"]
    assert "render_target_bytes" in perf_data["perf"]["memory"]
    assert "allocator_overhead_bytes" in perf_data["perf"]["memory"]
    assert "orphan_nodes" in perf_data["perf"]["scene"]
    assert "holders" in perf_data["perf"]["memory"]
    assert len(perf_data["perf"]["soak"]["t_s"]) >= 2

    # Standard 10% margin budget passes against the run that created it.
    strict_budget = tmp_path / "pool_10pct.budget.toml"
    init_strict = platform.budget_init(str(perf_path), out=str(strict_budget), margin_pct=10.0)
    assert init_strict["ok"] is True and strict_budget.is_file()
    assert platform.budget_check(str(perf_path), str(strict_budget))["passed"] is True

    # Generous margin for a second live headless run (absorbs cloud CPU frame-max jitter): gated playtest must PASS.
    budget_file = tmp_path / "pool.budget.toml"
    init_res = platform.budget_init(str(perf_path), out=str(budget_file), margin_pct=500.0)
    assert init_res["ok"] is True and budget_file.is_file()

    gated = platform.playtest(
        shots=False,
        route=None,
        perf_seconds=1.0,
        headless=True,
        scene="res://slices/pool/pool.tscn",
        budget=str(budget_file),
    )
    assert gated["status"] == "pass"
    assert gated["budget"]["passed"] is True
    assert gated["budget"]["budget_file"] == str(budget_file)
    assert math.isfinite(gated["budget"]["checks"][0]["actual"])

    # Tight budget (impossible 0.001 MB RAM): the gated playtest must FAIL on ram_mb.
    tight_budget = tmp_path / "tight.budget.toml"
    tight_budget.write_text("[tiers.default.medium]\nram_mb = 0.001\n", encoding="utf-8")
    gated_fail = platform.playtest(
        shots=False,
        route=None,
        perf_seconds=0.5,
        headless=True,
        scene="res://slices/pool/pool.tscn",
        budget=str(tight_budget),
        budget_tier="default",
    )
    assert gated_fail["status"] == "fail"
    assert gated_fail["budget"]["passed"] is False
    assert [v["metric"] for v in gated_fail["budget"]["violations"]] == ["ram_mb"]
