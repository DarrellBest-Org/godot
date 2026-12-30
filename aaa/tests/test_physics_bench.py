"""60 Hz 3D physics benchmark (G13, addons/aaa_harness/physics_bench.gd, `aaa physics-bench`)."""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any

import pytest
from mcp import Client

from aaa_platform import cli, mcp_server, physics_bench
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
BENCH_SCRIPT = ROOT / "game" / "addons" / "aaa_harness" / "physics_bench.gd"


def _fake_row(
    scene: str,
    count: int,
    median_ms: float,
    *,
    active_bodies: int | None = None,
    moved_bodies: int | None = None,
    pillar_overlaps: int = 0,
    ray_hits: int = 1200,
) -> dict[str, Any]:
    want = physics_bench.expected_bodies(scene, count)
    active = want if active_bodies is None else active_bodies
    moved = active if moved_bodies is None else moved_bodies
    units = {
        "falling_boxes": "bodies",
        "stacked_wall": "bodies",
        "ragdolls": "ragdolls",
        "characters": "characters",
        "ray_casts": "rays",
    }
    return {
        "scene": scene,
        "count": count,
        "unit": units[scene],
        "requested_bodies": want,
        "active_bodies": active,
        "active_bodies_min": active,
        "moved_bodies": moved,
        "engine_active_objects": None,
        "collision_pairs_final": None,
        "islands_final": None,
        "joints": count * physics_bench.RAGDOLL_JOINTS if scene == "ragdolls" else 0,
        "rays_per_step": count if scene == "ray_casts" else 0,
        "ray_hits_per_step": ray_hits if scene == "ray_casts" else 0,
        "characters_pillar_overlaps": pillar_overlaps,
        "setup_ms": 42.5,
        "step_ms": {
            "mean": median_ms,
            "median": median_ms,
            "p95": round(median_ms * 1.2, 3),
            "p99": round(median_ms * 1.3, 3),
            "min": round(median_ms * 0.85, 3),
            "max": round(median_ms * 1.4, 3),
        },
        "cpu_ms": median_ms,
        "memory_bytes": 16 * 1024 * 1024,
        "steps_measured": 60,
        "setup_digest": "deadbeef",
        "final_digest": "cafebabe",
        "final_centroid": [0.0, 1.0, 0.0],
    }


def _fake_raw(results: list[dict[str, Any]], *, worker_threads: int = 32) -> dict[str, Any]:
    return {
        "engine": "4.7.2.stable.mono",
        "physics_engine": "Jolt Physics",
        "timing_mode": "per_step",
        "physics_hz": 60,
        "processor": "Test CPU 16-Core",
        "thread_count": 16,
        "worker_threads": worker_threads,
        "os": "Linux 6.8",
        "renderer": "headless",
        "seed": 42,
        "warmup_steps": 15,
        "steps": 60,
        "load_ms": 120.0,
        "memory_bytes": 64 * 1024 * 1024,
        "peak_memory_bytes": 96 * 1024 * 1024,
        "orphans_after": 0,
        "results": results,
    }


# --- pure-Python tests (no Godot) -----------------------------------------------------------------------------------


def test_physics_bench_is_not_an_autoload() -> None:
    """Zero cost when unused: physics_bench.gd must never be registered as an autoload in project.godot."""
    project_cfg = (ROOT / "game" / "project.godot").read_text(encoding="utf-8")
    assert "physics_bench.gd" not in project_cfg


def test_gdscript_guards_against_jolt_timing_and_pillar_regressions() -> None:
    """Regression checks for engine-verified faults: no stale 1 s TIME_PHYSICS_PROCESS monitor, Jolt-safe
    BODY_STATE_SLEEPING active counting, multi-step accounting, positive worker_threads fallback, and outward
    pillar clearance."""
    src = BENCH_SCRIPT.read_text(encoding="utf-8")
    code = "\n".join(line for line in src.splitlines() if not line.lstrip().startswith("#"))
    assert "TIME_PHYSICS_PROCESS" not in code
    assert "BODY_STATE_SLEEPING" in code
    assert "warmup_remaining - steps_ran" in code
    assert "if worker_threads <= 0:" in code
    assert "x = ppos.x - PILLAR_CLEARANCE if x <= ppos.x else ppos.x + PILLAR_CLEARANCE" in code
    assert "x += 1.6 if x <= ppos.x else -1.6" not in code
    # Verify the pillar clearance formula pushes spawns strictly outside the [ppos - 1.15, ppos + 1.15] zone.
    for px in (-16.0, -8.0, 0.0, 8.0, 16.0):
        for offset in (-1.2, -0.5, 0.0, 0.5, 1.2):
            x = px + offset
            pushed = px - 1.45 if x <= px else px + 1.45
            assert abs(pushed - px) > 0.8 + 0.35


@pytest.mark.parametrize(
    "config",
    [
        physics_bench.BenchConfig(scenes=()),
        physics_bench.BenchConfig(scenes=("not_a_scene",)),
        physics_bench.BenchConfig(counts=()),
        physics_bench.BenchConfig(counts=(0,)),
        physics_bench.BenchConfig(counts=(-5,)),
        physics_bench.BenchConfig(counts=(physics_bench.MAX_COUNT + 1,)),
        physics_bench.BenchConfig(warmup_steps=-1),
        physics_bench.BenchConfig(steps=4),
        physics_bench.BenchConfig(limit_ms=0.0),
        physics_bench.BenchConfig(limit_ms=float("nan")),
        physics_bench.BenchConfig(limit_bodies=0),
        physics_bench.BenchConfig(record_fps=0),
    ],
)
def test_bad_configs_are_refused_before_godot_starts(config: physics_bench.BenchConfig) -> None:
    with pytest.raises(AaaError) as refused:
        config.check()
    assert refused.value.code in ("bad_request", "bad_fps")


def test_default_runs_and_expected_body_counts(tmp_path: Path) -> None:
    cfg = physics_bench.BenchConfig()
    runs = cfg.runs()
    assert [(r["scene"], r["count"]) for r in runs] == [
        ("falling_boxes", 5000),
        ("stacked_wall", 500),
        ("ragdolls", 50),
        ("characters", 200),
        ("ray_casts", 2000),
    ]
    assert physics_bench.expected_bodies("falling_boxes", 5000) == 5000
    assert physics_bench.expected_bodies("stacked_wall", 500) == 500
    assert physics_bench.expected_bodies("ragdolls", 50) == 500
    assert physics_bench.expected_bodies("characters", 200) == 200
    assert physics_bench.expected_bodies("ray_casts", 2000) == 0

    sweep = physics_bench.BenchConfig(scenes=("falling_boxes",), counts=(500, 2000, 5000), seed=7)
    req = sweep.request(tmp_path / "raw.json")
    assert req["runs"] == [
        {"scene": "falling_boxes", "count": 500},
        {"scene": "falling_boxes", "count": 2000},
        {"scene": "falling_boxes", "count": 5000},
    ]
    assert req["seed"] == 7 and req["recording"] is False


def test_summarise_reports_pass_fail_worker_fallback_and_count_defects_honestly() -> None:
    passing_raw = _fake_raw(
        [
            _fake_row("falling_boxes", 5000, 3.25),
            _fake_row("stacked_wall", 500, 1.10),
            _fake_row("ragdolls", 50, 1.85),
            _fake_row("characters", 200, 0.90),
            _fake_row("ray_casts", 2000, 0.45),
        ],
        worker_threads=-1,
    )
    ok_rep = physics_bench.summarise(passing_raw)
    assert ok_rep["passed"] is True
    assert ok_rep["worker_threads"] == 16  # Godot default -1 normalized to thread_count
    assert ok_rep["results"][0]["engine_active_objects"] is None
    assert ok_rep["results"][0]["collision_pairs_final"] is None
    assert ok_rep["limit_check"] == {
        "measured": True,
        "scene": "falling_boxes",
        "target_bodies": 5000,
        "active_bodies": 5000,
        "limit_ms": 4.0,
        "hz": 60,
        "measured_ms": 3.25,
        "p95_ms": 3.9,
        "passed": True,
    }
    assert ok_rep["engine"] == "4.7.2.stable.mono"
    assert ok_rep["processor"] == "Test CPU 16-Core"
    assert ok_rep["thread_count"] == 16
    assert ok_rep["cpu_ms"] == 3.25
    md = physics_bench.summary_markdown(ok_rep)
    assert "| `falling_boxes` | 5,000 bodies | 5,000 | 3.250 |" in md
    assert "Test CPU 16-Core (16 threads" in md
    assert "**PASS**" in md

    # Over 4.0 ms limit: must honestly report FAIL (passed=False).
    slow_rep = physics_bench.summarise(_fake_raw([_fake_row("falling_boxes", 5000, 5.42)]))
    assert slow_rep["passed"] is False
    assert slow_rep["limit_check"]["passed"] is False
    assert slow_rep["limit_check"]["measured_ms"] == 5.42
    assert "**FAIL**" in physics_bench.summary_markdown(slow_rep)

    # Wrong active body count (e.g. sleeping bodies or stubbed 0): must fail even if fast!
    sleeping_rep = physics_bench.summarise(_fake_raw([_fake_row("falling_boxes", 5000, 1.2, active_bodies=4800)]))
    assert sleeping_rep["passed"] is False
    assert sleeping_rep["results"][0]["count_ok"] is False
    assert "FAIL (count)" in sleeping_rep["table"]

    # Frozen rigid bodies (moved_bodies == 0): must fail count_ok.
    frozen_rep = physics_bench.summarise(_fake_raw([_fake_row("falling_boxes", 5000, 0.5, moved_bodies=0)]))
    assert frozen_rep["passed"] is False and frozen_rep["results"][0]["count_ok"] is False

    # Character spawned inside a pillar: must fail count_ok.
    trapped_rep = physics_bench.summarise(_fake_raw([_fake_row("characters", 200, 0.5, pillar_overlaps=1)]))
    assert trapped_rep["passed"] is False and trapped_rep["results"][0]["count_ok"] is False

    # Zero ray hits: must fail count_ok.
    miss_rep = physics_bench.summarise(_fake_raw([_fake_row("ray_casts", 2000, 0.2, ray_hits=0)]))
    assert miss_rep["passed"] is False
    assert miss_rep["limit_check"]["measured"] is False
    assert miss_rep["results"][0]["count_ok"] is False


def test_cli_physics_bench_parses_flags_and_reflects_pass_or_fail(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    seen: list[dict[str, Any]] = []

    def fake_bench(self: Platform, **kwargs: Any) -> dict[str, Any]:
        seen.append(kwargs)
        return {"ok": True, "passed": kwargs["limit_ms"] >= 4.0, "cpu_ms": 3.5}

    monkeypatch.setattr(Platform, "physics_bench", fake_bench)
    rc_ok = cli.main(
        [
            "physics-bench",
            "--scene",
            "falling_boxes",
            "--count",
            "500",
            "--count",
            "5000",
            "--seed",
            "7",
            "--steps",
            "30",
            "--warmup-steps",
            "5",
            "--limit-ms",
            "4.0",
        ]
    )
    assert rc_ok == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["passed"] is True
    assert seen[-1]["scenes"] == ["falling_boxes"]
    assert seen[-1]["counts"] == [500, 5000]
    assert seen[-1]["seed"] == 7 and seen[-1]["steps"] == 30 and seen[-1]["warmup_steps"] == 5

    rc_fail = cli.main(["physics-bench", "--limit-ms", "2.0"])
    assert rc_fail == 1
    assert json.loads(capsys.readouterr().out)["passed"] is False


@pytest.mark.anyio
async def test_mcp_measure_physics_bench_refuses_bad_scene() -> None:
    async with Client(mcp_server.server) as client:
        result = await client.call_tool("measure_physics_bench", {"scenes": ["bogus_scene"]})
    assert result.is_error
    text = result.content[0].text
    assert json.loads(text[text.index("{") :])["error"]["code"] == "bad_request"


# --- Godot headless tests -------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_direct_headless_build_emits_build_physics_bench_line(settings: Settings, tmp_path: Path) -> None:
    """Matches the shared add-on check rule: headless script prints one `BUILD PHYSICS_BENCH {json}` line."""
    req = physics_bench.BenchConfig(
        scenes=("falling_boxes",), counts=(100,), seed=11, warmup_steps=5, steps=15
    ).request(tmp_path / "raw.json")
    req_path = tmp_path / "req.json"
    req_path.write_text(json.dumps(req), encoding="utf-8")
    lines = Platform(settings).build("res://addons/aaa_harness/physics_bench.gd", [str(req_path)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD PHYSICS_BENCH "))
    data = json.loads(line[len("BUILD PHYSICS_BENCH ") :])
    assert data["physics_hz"] == 60
    assert data["engine"] and data["processor"] and data["thread_count"] >= 1 and data["worker_threads"] >= 1
    assert data["orphans_after"] == 0
    row = data["results"][0]
    assert row["active_bodies"] == 100 and row["moved_bodies"] > 0
    assert row["final_digest"] != row["setup_digest"]
    if data["physics_engine"] == "Jolt Physics":
        assert row["collision_pairs_final"] is None and row["islands_final"] is None


@pytest.mark.godot
def test_all_five_scenes_active_counts_metadata_and_determinism(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    targets = [
        ("falling_boxes", 200),
        ("stacked_wall", 100),
        ("ragdolls", 10),
        ("characters", 40),
        ("ray_casts", 500),
    ]
    rows: dict[str, dict[str, Any]] = {}
    for scene, count in targets:
        rep = platform.physics_bench(
            scenes=[scene],
            counts=[count],
            seed=42,
            warmup_steps=10,
            steps=30,
            out=str(tmp_path / scene),
        )
        assert rep["ok"] and rep["counts_ok"] and rep["passed"] is None, (scene, rep)
        assert rep["engine"] and rep["physics_engine"] and rep["physics_hz"] == 60
        assert rep["processor"] and rep["thread_count"] >= 1 and rep["worker_threads"] >= 1
        assert rep["cpu_ms"] > 0.0 and rep["load_ms"] > 0.0 and rep["memory_bytes"] > 0
        assert rep["orphans_after"] == 0
        assert Path(rep["summary"]).is_file()
        assert (tmp_path / scene / "physics_bench.json").is_file()
        row = rep["results"][0]
        rows[scene] = row
        assert row["count_ok"] is True
        want = physics_bench.expected_bodies(scene, count)
        assert row["active_bodies"] == want, (scene, row)
        if scene in ("falling_boxes", "stacked_wall", "ragdolls"):
            assert row["moved_bodies"] > 0, (scene, row)
            assert row["final_digest"] != row["setup_digest"]
        if scene == "ragdolls":
            assert row["joints"] == count * physics_bench.RAGDOLL_JOINTS
        if scene == "characters":
            assert row["characters_on_floor"] > 0 and row["characters_pillar_overlaps"] == 0
        if scene == "ray_casts":
            assert row["rays_per_step"] == count and row["ray_hits_per_step"] > 0

    # Scaled cost sanity for 200 boxes (25x below the 5,000-body 4 ms bar; tight enough to catch regressions).
    assert rows["falling_boxes"]["step_ms"]["median"] < 2.0
    assert rows["falling_boxes"]["memory_bytes"] < 64 * 1024 * 1024

    # Determinism: same seed gives identical setup and post-simulation state; different seed changes both.
    same = platform.physics_bench(
        scenes=["falling_boxes", "characters", "ray_casts"],
        counts=[80],
        seed=99,
        warmup_steps=5,
        steps=20,
        out=str(tmp_path / "det_a"),
    )
    again = platform.physics_bench(
        scenes=["falling_boxes", "characters", "ray_casts"],
        counts=[80],
        seed=99,
        warmup_steps=5,
        steps=20,
        out=str(tmp_path / "det_b"),
    )
    other = platform.physics_bench(
        scenes=["falling_boxes", "characters", "ray_casts"],
        counts=[80],
        seed=100,
        warmup_steps=5,
        steps=20,
        out=str(tmp_path / "det_c"),
    )
    for idx in range(3):
        assert same["results"][idx]["setup_digest"] == again["results"][idx]["setup_digest"]
        assert same["results"][idx]["setup_digest"] != other["results"][idx]["setup_digest"]
    # Characters run sequentially against static pillars: post-simulation transforms are bit-exact deterministic.
    assert same["results"][1]["final_digest"] == again["results"][1]["final_digest"]
    assert same["results"][1]["final_digest"] != other["results"][1]["final_digest"]
    # Falling boxes post-simulation centroid must agree closely across fresh-process runs with the same seed.
    assert math.dist(same["results"][0]["final_centroid"], again["results"][0]["final_centroid"]) < 0.01
    assert same["results"][2]["ray_hits_per_step"] == again["results"][2]["ray_hits_per_step"]


@pytest.mark.godot
def test_seeded_extra_load_shows_as_slower(settings: Settings, tmp_path: Path) -> None:
    """Runs heavy load BEFORE light load in one Godot process so any stale 1-second monitor bleed would fail, and
    verifies 25x more boxes and 20x more rays measure strictly slower."""
    platform = Platform(settings)
    boxes = platform.physics_bench(
        scenes=["falling_boxes"],
        counts=[2500, 100],
        seed=7,
        warmup_steps=10,
        steps=45,
        out=str(tmp_path / "boxes_load"),
    )
    heavy_b, light_b = boxes["results"]
    assert heavy_b["active_bodies"] == 2500 and light_b["active_bodies"] == 100
    assert heavy_b["step_ms"]["median"] > light_b["step_ms"]["median"], (heavy_b["step_ms"], light_b["step_ms"])
    assert light_b["step_ms"]["median"] < heavy_b["step_ms"]["max"], "light run must not inherit heavy run's 1 s max"

    rays = platform.physics_bench(
        scenes=["ray_casts"],
        counts=[4000, 200],
        seed=7,
        warmup_steps=5,
        steps=45,
        out=str(tmp_path / "rays_load"),
    )
    heavy_r, light_r = rays["results"]
    assert heavy_r["rays_per_step"] == 4000 and light_r["rays_per_step"] == 200
    assert heavy_r["step_ms"]["median"] > light_r["step_ms"]["median"], (heavy_r["step_ms"], light_r["step_ms"])


@pytest.mark.godot
def test_5000_active_bodies_and_headline_counts(settings: Settings, tmp_path: Path) -> None:
    """Runs the headline 5,000-body scene, 50 ragdolls and 200 characters; verifies exact active counts, memory
    bounds and honest limit_check reporting against the 4 ms / 60 Hz bar."""
    report = Platform(settings).physics_bench(
        scenes=["falling_boxes", "stacked_wall", "ragdolls", "characters", "ray_casts"],
        seed=42,
        warmup_steps=15,
        steps=45,
        limit_ms=4.0,
        out=str(tmp_path / "headline"),
    )
    by_scene = {row["scene"]: row for row in report["results"]}
    assert by_scene["falling_boxes"]["active_bodies"] == 5000 and by_scene["falling_boxes"]["moved_bodies"] > 0
    assert by_scene["stacked_wall"]["active_bodies"] == 500 and by_scene["stacked_wall"]["moved_bodies"] > 0
    assert by_scene["ragdolls"]["active_bodies"] == 500 and by_scene["ragdolls"]["joints"] == 450
    assert by_scene["characters"]["active_bodies"] == 200 and by_scene["characters"]["characters_pillar_overlaps"] == 0
    assert by_scene["ray_casts"]["rays_per_step"] == 2000 and by_scene["ray_casts"]["ray_hits_per_step"] > 0

    lc = report["limit_check"]
    assert lc["measured"] is True
    assert lc["target_bodies"] == 5000 and lc["active_bodies"] == 5000 and lc["hz"] == 60
    assert lc["measured_ms"] == by_scene["falling_boxes"]["step_ms"]["median"]
    assert lc["passed"] is (lc["measured_ms"] <= lc["p95_ms"] <= 4.0)
    engine_gate = json.loads((tmp_path / "headline" / "raw.json").read_text(encoding="utf-8"))["limit_check"]
    assert engine_gate == lc
    assert by_scene["falling_boxes"]["memory_bytes"] < 256 * 1024 * 1024
    assert report["orphans_after"] == 0
    print("\n" + report["table"])


@pytest.mark.godot
@pytest.mark.render
def test_debug_view_recording_produces_sheet_and_clip(settings: Settings, tmp_path: Path) -> None:
    existing = tmp_path / "clip" / "frames"
    existing.mkdir(parents=True)
    (existing / "sentinel").write_text("keep")
    (existing / "frame00000000.png").write_bytes(b"previous clip")
    report = Platform(settings).physics_bench(
        scenes=["falling_boxes"],
        counts=[5000],
        seed=42,
        warmup_steps=4,
        steps=24,
        record_fps=15,
        out=str(tmp_path / "clip"),
    )
    assert report["results"][0]["steps_measured"] == 24
    assert report["timing_mode"] == "recording"
    assert report["counts_ok"] and report["passed"] is None
    assert report["results"][0]["within_limit"] is None
    assert report["limit_check"]["measured"] is False
    raw = json.loads((tmp_path / "clip" / "raw.json").read_text(encoding="utf-8"))
    assert raw["limit_check"] == report["limit_check"]
    assert (existing / "sentinel").read_text() == "keep"
    assert (existing / "frame00000000.png").read_bytes() == b"previous clip"
    rec = report["recording"]
    # At 15 fps (4 physics steps/frame), 4 warmup + 24 measured steps = ~7-12 rendered frames (not 4x inflated).
    assert 5 <= rec["frames"] <= 20, rec
    assert rec["sheet"] is not None and Path(rec["sheet"]).is_file()
    if rec["clip"] is not None:
        assert Path(rec["clip"]).stat().st_size > 1000


@pytest.mark.parametrize(
    ("median", "p95", "awake", "hz", "expected"),
    [
        (4.0, 4.0, 5000, 60, True),
        (4.0004, 4.0004, 5000, 60, False),
        (3.0, 4.0004, 5000, 60, False),
        (3.0, 3.8, 4999, 60, False),
        (3.0, 3.8, 5000, 30, False),
    ],
)
def test_gate_uses_unrounded_step_budget_and_full_load(
    median: float, p95: float, awake: int, hz: int, expected: bool
) -> None:
    row = _fake_row("falling_boxes", 5000, median)
    row["step_ms"]["p95"] = p95
    row["active_bodies_min"] = awake
    raw = _fake_raw([row])
    raw["physics_hz"] = hz
    result = physics_bench.summarise(raw)
    assert result["passed"] is expected
    assert result["limit_check"]["passed"] is expected
    assert result["limit_check"]["measured_ms"] == median
    assert result["limit_check"]["p95_ms"] == p95
    assert ("PASS" in result["table"]) is expected
    assert result["results"][0]["within_limit"] is (median <= 4 and p95 <= 4)


@pytest.mark.parametrize("missing", ["physics_hz", "active_bodies_min"])
def test_incomplete_data_cannot_certify_the_gate(missing: str) -> None:
    row = _fake_row("falling_boxes", 5000, 2.0)
    row["active_bodies_min"] = 5000
    raw = _fake_raw([row])
    del (raw if missing == "physics_hz" else row)[missing]
    result = physics_bench.summarise(raw)
    assert result["passed"] is False
    assert result["limit_check"]["passed"] is False


@pytest.mark.parametrize("recorded", [True, False])
def test_clip_or_small_workload_does_not_certify_a_physics_budget(recorded: bool) -> None:
    count = 5000 if recorded else 250
    row = _fake_row("falling_boxes", count, 2.0)
    row["active_bodies_min"] = count
    raw = _fake_raw([row])
    raw["timing_mode"] = "recording" if recorded else "per_step"
    result = physics_bench.summarise(raw)
    assert result["counts_ok"] is True
    assert result["passed"] is None
    assert result["limit_check"]["passed"] is None
    assert result["limit_check"]["measured"] is False
    assert "PASS" not in result["table"]
