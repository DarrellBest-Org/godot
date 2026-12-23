"""60 Hz 3D physics benchmark (G13, addons/aaa_harness/physics_bench.gd, `aaa physics-bench`)."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from mcp import Client

from aaa_platform import cli, mcp_server, physics_bench
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]


def _fake_row(
    scene: str,
    count: int,
    median_ms: float,
    *,
    active_bodies: int | None = None,
    ray_hits: int = 1200,
) -> dict[str, Any]:
    want = physics_bench.expected_bodies(scene, count)
    active = want if active_bodies is None else active_bodies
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
        "engine_active_objects": active if scene != "characters" else 0,
        "joints": count * physics_bench.RAGDOLL_JOINTS if scene == "ragdolls" else 0,
        "rays_per_step": count if scene == "ray_casts" else 0,
        "ray_hits_per_step": ray_hits if scene == "ray_casts" else 0,
        "setup_ms": 42.5,
        "step_ms": {
            "mean": median_ms,
            "median": median_ms,
            "p95": round(median_ms * 1.2, 3),
            "p99": round(median_ms * 1.3, 3),
            "min": round(median_ms * 0.85, 3),
            "max": round(median_ms * 1.4, 3),
        },
        "probe_ms": {
            "mean": median_ms,
            "median": median_ms,
            "p95": median_ms,
            "p99": median_ms,
            "min": median_ms,
            "max": median_ms,
        },
        "cpu_ms": median_ms,
        "memory_bytes": 16 * 1024 * 1024,
        "steps_measured": 60,
        "setup_digest": "deadbeef",
    }


def _fake_raw(results: list[dict[str, Any]]) -> dict[str, Any]:
    return {
        "engine": "4.7.2.stable.mono",
        "physics_engine": "Jolt Physics",
        "physics_hz": 60,
        "processor": "Test CPU 16-Core",
        "thread_count": 16,
        "worker_threads": 32,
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


def test_summarise_reports_pass_fail_and_count_defects_honestly() -> None:
    passing_raw = _fake_raw(
        [
            _fake_row("falling_boxes", 5000, 3.25),
            _fake_row("stacked_wall", 500, 1.10),
            _fake_row("ragdolls", 50, 1.85),
            _fake_row("characters", 200, 0.90),
            _fake_row("ray_casts", 2000, 0.45),
        ]
    )
    ok_rep = physics_bench.summarise(passing_raw)
    assert ok_rep["passed"] is True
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

    # Wrong active body count (e.g. sleeping bodies): must fail even if fast!
    sleeping_rep = physics_bench.summarise(_fake_raw([_fake_row("falling_boxes", 5000, 1.2, active_bodies=4800)]))
    assert sleeping_rep["passed"] is False
    assert sleeping_rep["results"][0]["count_ok"] is False
    assert "FAIL (count)" in sleeping_rep["table"]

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
    assert data["engine"] and data["processor"] and data["thread_count"] >= 1
    assert data["orphans_after"] == 0
    assert data["results"][0]["active_bodies"] == 100
    assert data["results"][0]["engine_active_objects"] == 100


@pytest.mark.godot
def test_all_five_scenes_active_counts_metadata_and_determinism(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    # Run all 5 scenes with explicit counts so every scene's active count, metadata, cost and teardown are verified.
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
        assert rep["ok"] and rep["passed"], (scene, rep)
        assert rep["engine"] and rep["physics_engine"] and rep["physics_hz"] == 60
        assert rep["processor"] and rep["thread_count"] >= 1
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
            assert row["engine_active_objects"] == want, (scene, row)
        if scene == "ragdolls":
            assert row["joints"] == count * physics_bench.RAGDOLL_JOINTS
        if scene == "characters":
            assert row["characters_on_floor"] > 0
        if scene == "ray_casts":
            assert row["rays_per_step"] == count and row["ray_hits_per_step"] > 0

    # Cost budget test (2x single 2020 desktop core headroom so a slow test machine does not flake).
    assert rows["falling_boxes"]["step_ms"]["median"] < 8.0
    assert rows["falling_boxes"]["memory_bytes"] < 128 * 1024 * 1024

    # Determinism: same seed produces identical setup digest and ray hit count; different seed changes digest.
    same = platform.physics_bench(
        scenes=["falling_boxes", "ray_casts"],
        counts=[100],
        seed=99,
        warmup_steps=5,
        steps=15,
        out=str(tmp_path / "det_a"),
    )
    again = platform.physics_bench(
        scenes=["falling_boxes", "ray_casts"],
        counts=[100],
        seed=99,
        warmup_steps=5,
        steps=15,
        out=str(tmp_path / "det_b"),
    )
    other = platform.physics_bench(
        scenes=["falling_boxes", "ray_casts"],
        counts=[100],
        seed=100,
        warmup_steps=5,
        steps=15,
        out=str(tmp_path / "det_c"),
    )
    assert same["results"][0]["setup_digest"] == again["results"][0]["setup_digest"]
    assert same["results"][0]["setup_digest"] != other["results"][0]["setup_digest"]
    assert same["results"][1]["setup_digest"] == again["results"][1]["setup_digest"]
    assert same["results"][1]["ray_hits_per_step"] == again["results"][1]["ray_hits_per_step"]


@pytest.mark.godot
def test_seeded_extra_load_shows_as_slower(settings: Settings, tmp_path: Path) -> None:
    """A seeded extra load (25x more boxes, 20x more rays) must measure as slower."""
    platform = Platform(settings)
    boxes = platform.physics_bench(
        scenes=["falling_boxes"],
        counts=[100, 2500],
        seed=7,
        warmup_steps=10,
        steps=40,
        out=str(tmp_path / "boxes_load"),
    )
    light_b, heavy_b = boxes["results"]
    assert light_b["active_bodies"] == 100 and heavy_b["active_bodies"] == 2500
    assert heavy_b["step_ms"]["median"] > light_b["step_ms"]["median"], (light_b["step_ms"], heavy_b["step_ms"])

    rays = platform.physics_bench(
        scenes=["ray_casts"],
        counts=[200, 4000],
        seed=7,
        warmup_steps=5,
        steps=40,
        out=str(tmp_path / "rays_load"),
    )
    light_r, heavy_r = rays["results"]
    assert light_r["rays_per_step"] == 200 and heavy_r["rays_per_step"] == 4000
    assert heavy_r["step_ms"]["median"] > light_r["step_ms"]["median"], (light_r["step_ms"], heavy_r["step_ms"])


@pytest.mark.godot
def test_5000_active_bodies_and_headline_counts(settings: Settings, tmp_path: Path) -> None:
    """Runs the headline 5,000-body scene, 50 ragdolls and 200 characters; verifies exact active counts and honest
    limit_check reporting against the 4 ms / 60 Hz bar."""
    report = Platform(settings).physics_bench(
        scenes=["falling_boxes", "stacked_wall", "ragdolls", "characters", "ray_casts"],
        seed=42,
        warmup_steps=15,
        steps=45,
        limit_ms=4.0,
        out=str(tmp_path / "headline"),
    )
    by_scene = {row["scene"]: row for row in report["results"]}
    assert by_scene["falling_boxes"]["active_bodies"] == 5000
    assert by_scene["falling_boxes"]["engine_active_objects"] == 5000
    assert by_scene["stacked_wall"]["active_bodies"] == 500
    assert by_scene["ragdolls"]["active_bodies"] == 500
    assert by_scene["ragdolls"]["joints"] == 450
    assert by_scene["characters"]["active_bodies"] == 200
    assert by_scene["ray_casts"]["rays_per_step"] == 2000 and by_scene["ray_casts"]["ray_hits_per_step"] > 0

    lc = report["limit_check"]
    assert lc["measured"] is True
    assert lc["target_bodies"] == 5000 and lc["active_bodies"] == 5000 and lc["hz"] == 60
    assert lc["measured_ms"] == by_scene["falling_boxes"]["step_ms"]["median"]
    assert lc["passed"] is (lc["measured_ms"] <= 4.0)
    assert report["orphans_after"] == 0
    print("\n" + report["table"])


@pytest.mark.godot
@pytest.mark.render
def test_debug_view_recording_produces_sheet_and_clip(settings: Settings, tmp_path: Path) -> None:
    report = Platform(settings).physics_bench(
        scenes=["falling_boxes"],
        counts=[200],
        seed=42,
        warmup_steps=5,
        steps=20,
        record_fps=15,
        out=str(tmp_path / "clip"),
    )
    rec = report["recording"]
    assert rec["frames"] >= 5
    assert rec["sheet"] is not None and Path(rec["sheet"]).is_file()
    if rec["clip"] is not None:
        assert Path(rec["clip"]).stat().st_size > 1000
