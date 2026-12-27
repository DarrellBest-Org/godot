"""Automated exploratory QA bot (T12: addons/aaa_harness/explorer.gd, `aaa explore`, explore.py)."""

from __future__ import annotations

import json
import re
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from PIL import Image

from aaa_platform import cli, explore
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import request_timeout
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
SPOT_RE = re.compile(r"^-?\d+\.\d+,-?\d+\.\d+,-?\d+\.\d+,-?\d+\.\d+(?:,-?\d+\.\d+)?$")


def _sample_explore_data(*, with_faults: bool = True) -> dict[str, Any]:
    """Synthetic explore.json payload with independently computable coordinates."""
    faults: list[dict[str, Any]] = []
    if with_faults:
        faults = [
            {
                "id": "fault_001",
                "kind": "fall_out_of_world",
                "spot": "-9.000,0.100,-9.000,90.00,0.00",
                "position": [-9.0, 0.1, -9.0],
                "fault_position": [-9.0, 0.0, -9.0],
                "time_s": 12.4,
                "detail": "fell 6.5 m below safe floor",
                "reproduce": "aaa playtest --scene res://test.tscn --spot=-9.000,0.100,-9.000,90.00,0.00",
            },
            {
                "id": "fault_002",
                "kind": "hole",
                "spot": "-4.700,0.000,-6.000,90.00,0.00",
                "position": [-4.7, 0.0, -6.0],
                "fault_position": [-6.0, 0.0, -6.0],
                "time_s": 25.1,
                "detail": "sunken floor pit 2.60 m deep",
                "reproduce": "aaa playtest --scene res://test.tscn --spot=-4.700,0.000,-6.000,90.00,0.00",
            },
            {
                "id": "fault_003",
                "kind": "stuck",
                "spot": "10.500,-1.250,-6.000,0.00,0.00",
                "position": [10.5, -1.25, -6.0],
                "fault_position": [10.5, -1.25, -6.0],
                "time_s": 41.8,
                "detail": "trapped within 0.42 m after 3.3 s of movement and jump inputs",
                "reproduce": "aaa playtest --scene res://test.tscn --spot=10.500,-1.250,-6.000,0.00,0.00",
            },
            {
                "id": "fault_004",
                "kind": "error",
                "spot": "6.000,0.000,10.500,180.00,0.00",
                "position": [6.0, 0.0, 10.5],
                "fault_position": [6.0, 0.0, 10.5],
                "time_s": 58.2,
                "detail": "seeded trigger error E4",
                "reproduce": "aaa playtest --scene res://test.tscn --spot=6.000,0.000,10.500,180.00,0.00",
            },
        ]
    return {
        "ok": not faults,
        "stop_reason": "explored",
        "seed": 42,
        "game_seconds": 64.5,
        "max_seconds": 600.0,
        "ticks": 3870,
        "fault_count": len(faults),
        "faults_by_kind": {
            "fall_out_of_world": int(with_faults),
            "hole": int(with_faults),
            "stuck": int(with_faults),
            "error": int(with_faults),
        },
        "faults": faults,
        "coverage": {
            "origin": [0.0, 0.0],
            "cell_size": 1.5,
            "bounds": [-8, 8, -8, 8],
            "visited_count": 3,
            "hazard_count": 1 if with_faults else 0,
            "covered_area_m2": 6.75,
            "visited_cells": [[0, 0], [1, 0], [2, 0]],
            "hazard_cells": [[-6, -6]] if with_faults else [],
            "trail": [[0.0, 0.0], [1.5, 0.0], [3.0, 0.0]],
        },
        "cpu_ms": 0.12,
        "cpu_ms_stats": {"mean": 0.06, "median": 0.05, "p95": 0.12, "max": 0.28, "ticks": 3870},
        "memory_bytes": 460_000,
    }


# --- unit tests (no Godot) ------------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("kwargs", "code"),
    [
        ({"minutes": 0.0}, "bad_request"),
        ({"minutes": -1.0}, "bad_request"),
        ({"minutes": float("nan")}, "bad_request"),
        ({"minutes": 500.0}, "bad_request"),
        ({"minutes": 1.0, "cell_size": 0.1}, "bad_request"),
        ({"minutes": 1.0, "cell_size": 20.0}, "bad_request"),
        ({"minutes": 1.0, "fall_depth": 0.2}, "bad_request"),
        ({"scene": "res://../outside.tscn", "minutes": 1.0}, "bad_path"),
        ({"scene": "/etc/passwd", "minutes": 1.0}, "bad_path"),
    ],
)
def test_bad_explore_args_are_refused_before_godot_starts(
    settings: Settings, kwargs: dict[str, Any], code: str
) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).explore(**kwargs)
    assert refused.value.code == code


def test_coverage_map_renders_visited_cells_hazards_and_all_four_fault_kinds(tmp_path: Path) -> None:
    data = _sample_explore_data(with_faults=True)
    out = explore.render_coverage_map(data, tmp_path / "coverage_map.png", title="Test Map")
    assert out.is_file()

    cov = data["coverage"]
    layout = explore.map_layout(cov)
    with Image.open(out) as opened:
        img = opened.convert("RGB")
    assert img.size == (layout["width"], layout["height"])

    # Independently check cell (2, 0) (not covered by spawn diamond or trail endpoint offset): interior visited colour.
    px_per_cell = int(layout["px_per_cell"])
    vx = int(layout["origin_x"]) + (2 - int(layout["min_cx"])) * px_per_cell + 3
    vy = int(layout["origin_y"]) + (0 - int(layout["min_cz"])) * px_per_cell + 3
    assert img.getpixel((vx, vy)) == explore.VISITED_COLOR

    # Independently check hazard cell (-6, -6) top-left interior (outside the fault marker pin at the centre).
    hx = int(layout["origin_x"]) + (-6 - int(layout["min_cx"])) * px_per_cell + 2
    hy = int(layout["origin_y"]) + (-6 - int(layout["min_cz"])) * px_per_cell + 2
    assert img.getpixel((hx, hy)) == explore.HAZARD_COLOR

    # Independently compute pixel coordinates of every fault marker and check its exact RGB colour.
    for fault in data["faults"]:
        fx, fy = explore.world_to_pixel(fault["fault_position"][0], fault["fault_position"][2], (0.0, 0.0), 1.5, layout)
        assert img.getpixel((fx, fy)) == explore.FAULT_COLORS[fault["kind"]], fault["kind"]
        assert SPOT_RE.match(fault["spot"]), fault["spot"]


def test_cli_explore_parser_and_exit_codes(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], tmp_path: Path
) -> None:
    parsed = cli.build_parser().parse_args(
        [
            "explore",
            "res://slices/pool/pool.tscn",
            "--minutes",
            "5",
            "--seed",
            "7",
            "--headless",
            "--stop-when-explored",
        ]
    )
    assert (parsed.command, parsed.scene, parsed.minutes, parsed.seed) == (
        "explore",
        "res://slices/pool/pool.tscn",
        5.0,
        7,
    )
    assert parsed.headless is True and parsed.stop_when_explored is True

    for with_faults, expected_exit, expected_status in ((False, 0, "pass"), (True, 1, "fail")):
        run_dir = tmp_path / f"run_{expected_status}"
        run_dir.mkdir()
        payload = json.dumps(_sample_explore_data(with_faults=with_faults))
        (run_dir / "explore.json").write_text(payload, encoding="utf-8")

        def fake_explore(
            _self: Any,
            *,
            _status: str = expected_status,
            _dir: Path = run_dir,
            **_kw: Any,
        ) -> dict[str, Any]:
            return {
                "status": _status,
                "artifacts": str(_dir),
                "run": {"scene": "res://slices/pool/pool.tscn"},
            }

        monkeypatch.setattr("aaa_platform.godot.Godot.explore", fake_explore)
        code = cli.main(["explore", "res://slices/pool/pool.tscn", "--minutes", "2", "--headless"])
        body = json.loads(capsys.readouterr().out)
        assert code == expected_exit
        assert body["status"] == expected_status
        assert Path(body["coverage_map"]).is_file()
        assert body["fault_count"] == (4 if with_faults else 0)
        assert body["cpu_ms"] <= explore.BOT_CPU_LIMIT_MS


def test_degenerate_coverage_and_explore_request_timeout(tmp_path: Path) -> None:
    empty_report = {"coverage": {"cell_size": 0.0}, "faults": [], "game_seconds": 0.0, "cpu_ms": 0.0}
    out = explore.render_coverage_map(empty_report, tmp_path / "empty_map.png")
    assert out.is_file() and out.stat().st_size > 100
    assert request_timeout({"op": "explore", "minutes": float("nan")}) >= 300.0
    assert request_timeout({"op": "explore", "minutes": 10.0}) >= 1800.0


# --- Godot headless integration check -------------------------------------------------------------------------------


def test_an_interrupted_exploration_cannot_pass_with_no_faults(tmp_path: Path) -> None:
    report = explore.summarize(
        {"status": "pass"},
        {"ok": False, "stop_reason": "player_freed", "faults": []},
        scene=None,
        minutes=1.0,
        coverage_map=tmp_path / "coverage.png",
        explore_json=tmp_path / "explore.json",
    )
    assert report["status"] == "fail" and report["stop_reason"] == "player_freed"


def _run_explorer_check(settings: Settings, work_dir: Path) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_harness/explorer_check.gd", [str(work_dir)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD EXPLORER "))
    return dict(json.loads(line[len("BUILD EXPLORER ") :]))


@pytest.mark.godot
def test_explorer_20_seeded_faults_clean_repro_determinism_and_budget(tmp_path: Path) -> None:
    work_dir = tmp_path / "aaa_explorer"
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    report = _run_explorer_check(settings, work_dir)

    # 1. Free when unused: no per-frame processing and no grid allocation before begin().
    idle = report["idle"]
    assert idle["is_processing"] is False and idle["is_physics_processing"] is False
    assert idle["memory_bytes"] < 65_536, idle

    # 2. 20 seeded faults: >= 90% (>= 18 of 20) found within 10 minutes (600 s) of game time, 0 spurious reports.
    seeded = report["seeded"]
    assert seeded["seeded_total"] == 20
    assert seeded["matched_count"] >= 18, (
        f"only {seeded['matched_count']}/20 found; missed={seeded['missed_ids']} "
        f"stop={seeded['stop_reason']} game_s={seeded['game_seconds']} "
        f"visited={seeded['visited_count']} unmatched={seeded['unmatched_reports']} "
        f"by_kind={seeded['faults_by_kind']}"
    )
    assert seeded["unmatched_reports"] == 0, seeded
    assert seeded["game_seconds"] <= 600.0, seeded
    by_kind = seeded["faults_by_kind"]
    for kind in explore.FAULT_KINDS:
        assert by_kind.get(kind, 0) >= 4, (kind, by_kind)

    # 3. Every reported --spot reproduces its fault.
    repro = report["reproduction"]
    assert repro["total"] == seeded["reported_count"] and repro["total"] >= 18
    assert repro["reproduced"] == repro["total"], f"unreproduced spots: {repro['failed']}"

    # 4. Clean copy of the exact same level: 0 false reports while covering the whole level.
    clean = report["clean"]
    assert clean["ok"] is True and clean["fault_count"] == 0 and clean["faults"] == [], clean
    assert clean["visited_count"] >= 200, clean

    # 5. Determinism: same seed produces identical faults and visited coverage.
    det = report["determinism"]
    assert det["faults_match"] is True and det["visited_match"] is True, det

    # 6. Efficiency budgets: <= 1.0 ms/frame (2x the 0.5 ms 2020 desktop core limit), < 4 MB, 0 orphans.
    assert report["cpu_ms"] <= 2.0 * explore.BOT_CPU_LIMIT_MS, report["seeded"]["cpu_ms_stats"]
    assert report["memory_bytes"] < 4 * 1024 * 1024, report["memory_bytes"]
    assert report["orphans"] == 0, report["orphans"]

    # 7. Targeted regression checks for game-agnostic input, ramps/elevation, deep pits, error overflow,
    #    freed player, exhausted frontier patrol, and void corner grazing.
    reg = report["regressions"]
    assert reg["os_engine_errors"] == 0, reg
    assert reg["missing_actions"]["os_errors_during"] == 0 and reg["missing_actions"]["fault_count"] == 0, reg
    assert reg["missing_actions"]["visited_count"] >= 4, reg
    assert reg["ramp_elevation"]["stop_reason"] == "explored", reg["ramp_elevation"]
    assert reg["ramp_elevation"]["upper_visited"] >= 4 and reg["ramp_elevation"]["upper_hole_found"] is True, reg
    assert reg["ramp_elevation"]["false_faults"] == 0, reg["ramp_elevation"]
    assert reg["deep_pit_landing"]["hole_found"] is True, reg["deep_pit_landing"]
    assert reg["error_overflow"]["fault_count"] == 1, reg["error_overflow"]
    assert reg["error_overflow"]["stale_seen"] is False and reg["error_overflow"]["overflow_seen"] is True, reg
    assert reg["player_freed"]["emitted"] is True and reg["player_freed"]["reason"] == "player_freed", reg
    assert reg["player_freed"]["ok"] is False and "player" in reg["player_freed"]["detail"], reg
    assert reg["exhausted_patrol"]["stop_reason"] == "time_limit", reg["exhausted_patrol"]
    assert reg["exhausted_patrol"]["cpu_ms"] <= 2.0 * explore.BOT_CPU_LIMIT_MS, reg["exhausted_patrol"]
    assert reg["exhausted_patrol"]["isolated_cpu_ms"] <= 2.0 * explore.BOT_CPU_LIMIT_MS, reg["exhausted_patrol"]
    assert reg["corner_graze"]["false_hole_reported"] is False, reg["corner_graze"]
    oog = reg["out_of_grid"]
    assert oog["os_errors_during"] == 0 and oog["row_wrap_blocked"] is True, oog
    assert oog["left_area"] >= 4 and oog["neg_x"] > 0 and oog["pos_x"] > 0 and oog["neg_z"] > 0 and oog["pos_z"] > 0, (
        oog
    )
    pt = reg["pit_turnaround"]
    assert pt["pit_found"] is True and pt["far_error_found"] is True and pt["hazard_count"] == 1, pt
    assert pt["stop_reason"] == "explored", pt

    # 8. Proof: coverage map PNG written by Godot and annotated PNG rendered by Python both exist with marked faults.
    assert seeded["coverage_map_saved"] is True and Path(seeded["coverage_map_path"]).is_file()
    explore_data = json.loads(Path(seeded["explore_json_path"]).read_text(encoding="utf-8"))
    for fault in explore_data["faults"]:
        assert SPOT_RE.match(fault["spot"]), fault
    annotated = explore.render_coverage_map(explore_data, work_dir / "coverage_map.png", title="20-fault check")
    assert annotated.is_file() and annotated.stat().st_size > 1000
    print(
        f"explorer 20-fault: found={seeded['matched_count']}/20 clean_false={clean['fault_count']} "
        f"repro={repro['reproduced']}/{repro['total']} game_s={seeded['game_seconds']:.1f} "
        f"cpu_p95={report['cpu_ms']:.3f}ms mem={report['memory_bytes'] / 1048576.0:.2f}MB"
    )
