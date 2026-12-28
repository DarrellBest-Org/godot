"""Feature G15 (step 1): perception add-on (`aaa/game/addons/aaa_perception/`) verified against hand-worked numbers."""

from __future__ import annotations

import json
import math
import shutil
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
GAME = ROOT / "game"


@pytest.fixture(scope="module")
def perception_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    """Runs `perception_check.gd` inside a standalone temporary Godot project holding only `aaa_perception` and its
    example scene, proving game-agnosticism and avoiding unrelated project assets."""
    work = tmp_path_factory.mktemp("aaa_perception")
    proj = work / "project"
    proj.mkdir()
    (proj / "project.godot").write_text(
        'config_version=5\n\n[application]\nconfig/name="PerceptionCheck"\n\n'
        '[physics]\n3d/physics_engine="Jolt Physics"\n',
        encoding="utf-8",
    )
    shutil.copytree(GAME / "addons" / "aaa_perception", proj / "addons" / "aaa_perception")
    shutil.copytree(GAME / "examples" / "perception", proj / "examples" / "perception")
    settings = replace(Settings.load(), root=ROOT, project=proj, artifacts=work / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_perception/perception_check.gd")["lines"]
    joined = "\n".join(lines)
    assert "null instance" not in joined.lower(), joined
    assert "SCRIPT ERROR" not in joined, joined
    marker = "BUILD PERCEPTION "
    return dict(json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :]))


def test_perception_addon_is_game_agnostic_and_debug_off_by_default() -> None:
    """Fast static contract checks that run without Godot."""
    addon_dir = GAME / "addons" / "aaa_perception"
    example_dir = GAME / "examples" / "perception"
    files = sorted([*addon_dir.glob("*.gd"), *example_dir.glob("*.gd"), *example_dir.glob("*.tscn")])
    assert {p.name for p in addon_dir.glob("*.gd")} >= {
        "perception_stimulus.gd",
        "perception_target.gd",
        "perceiver.gd",
        "perception_manager.gd",
        "perception_debug.gd",
        "perception_check.gd",
    }
    assert (example_dir / "perception_example.tscn").is_file()
    for path in files:
        text = path.read_text(encoding="utf-8")
        assert "res://slices/" not in text, path
    perceiver_src = (addon_dir / "perceiver.gd").read_text(encoding="utf-8")
    assert "@export var debug_draw := false" in perceiver_src


@pytest.mark.godot
def test_cone_edges_near_radius_distances_and_illumination(perception_report: dict[str, Any]) -> None:
    dt, base, r_max, periph = 0.025, 0.5, 20.0, 0.25

    def hand_time(dist: float, angle_deg: float, vis: float = 1.0, lit: float = 1.0, near: bool = False) -> float:
        dist_f = 1.0 - dist / r_max
        ang_f = 1.0 if near else 1.0 + (periph - 1.0) * (angle_deg / 45.0)
        return base / (vis * dist_f * ang_f * lit)

    cones = perception_report["cone_edges"]
    assert cones["inside_44"]["noticed"] is True
    assert cones["inside_44"]["time"] == pytest.approx(hand_time(10.0, 44.0), abs=dt + 1e-4)
    assert cones["outside_46"]["noticed"] is False and cones["outside_46"]["max_rays"] == 0
    assert cones["beyond_range"]["noticed"] is False and cones["beyond_range"]["max_rays"] == 0
    assert cones["near_behind_2m"]["noticed"] is True
    assert cones["near_behind_2m"]["time"] == pytest.approx(hand_time(2.0, 180.0, near=True), abs=dt + 1e-4)
    assert cones["outside_behind_3m"]["noticed"] is False and cones["outside_behind_3m"]["max_rays"] == 0

    dl = perception_report["distances_and_light"]
    for key, dist, lit in (("d4", 4.0, 1.0), ("d10", 10.0, 1.0), ("d15", 15.0, 1.0), ("d10_dark_025", 10.0, 0.25)):
        assert dl[key]["noticed"] is True, key
        assert dl[key]["time"] == pytest.approx(hand_time(dist, 0.0, lit=lit), abs=dt + 1e-4), key
    assert dl["d10_pitch_0"]["noticed"] is False and dl["d10_pitch_0"]["awareness"] == 0.0


@pytest.mark.godot
def test_partial_cover_behind_pillar(perception_report: dict[str, Any]) -> None:
    dt = 0.025
    cover = perception_report["pillar_cover"]
    # 5 horizontal points at z = -10, pillar at z = -5: 0.6 m wide blocks 3 middle points (2/5 visible).
    t_open = 0.5 / (1.0 - 10.0 / 20.0)
    t_partial = 0.5 / ((2.0 / 5.0) * (1.0 - 10.0 / 20.0))
    assert cover["open"]["noticed"] is True and cover["open"]["time"] == pytest.approx(t_open, abs=dt + 1e-4)
    assert cover["partial_06m"]["noticed"] is True
    assert cover["partial_06m"]["time"] == pytest.approx(t_partial, abs=dt + 1e-4)
    assert cover["blocked_12m"]["noticed"] is False and cover["blocked_12m"]["awareness"] == 0.0


@pytest.mark.godot
def test_hearing_round_corner_nav_path_vs_straight_wall(perception_report: dict[str, Any]) -> None:
    h = perception_report["hearing"]
    d_straight = 4.0
    # Shortest path around wall tip corners (-0.5, 0, 4.5) and (0.5, 0, 4.5) from (-2, 0, 0) to (2, 0, 0).
    d_nav = 1.0 + 2.0 * math.hypot(1.5, 4.5)
    db_1wall = 70.0 - 20.0 * math.log10(d_straight) - 18.0
    db_2walls = 70.0 - 20.0 * math.log10(d_straight) - 36.0
    db_nav = 70.0 - 20.0 * math.log10(d_nav)

    assert h["straight_1wall_70db"]["heard"] is True
    assert h["straight_1wall_70db"]["events"][0]["db"] == pytest.approx(db_1wall, abs=0.05)
    assert h["straight_1wall_70db"]["events"][0]["tag"] == "step"

    assert h["straight_2walls_70db"]["heard"] is True
    assert h["straight_2walls_70db"]["events"][0]["db"] == pytest.approx(db_2walls, abs=0.05)
    assert h["straight_2walls_65db"]["heard"] is False  # 65 - 12.04 - 36 = 16.96 < 20 dB

    assert h["nav_corner_70db"]["heard"] is True and h["nav_corner_70db"]["nav_pts"] >= 2
    assert h["nav_corner_70db"]["events"][0]["db"] == pytest.approx(db_nav, abs=0.05)
    assert h["nav_corner_70db"]["events"][0]["db"] > h["straight_1wall_70db"]["events"][0]["db"] + 9.0

    # At 46 dB: heard around the corner (25.59 dB >= 20), blocked straight through the wall (15.96 dB < 20).
    assert h["nav_corner_46db"]["heard"] is True
    assert h["nav_corner_46db"]["events"][0]["db"] == pytest.approx(46.0 - 20.0 * math.log10(d_nav), abs=0.05)
    assert h["straight_1wall_46db"]["heard"] is False

    # Long 101 m nav detour vs 2 m straight through 1 wall at 55 dB: straight-through-wall (30.98 dB) must win.
    db_short_wall = 55.0 - 20.0 * math.log10(2.0) - 18.0
    assert h["long_nav_detour_55db"]["heard"] is True and h["long_nav_detour_55db"]["nav_pts"] >= 2
    assert h["long_nav_detour_55db"]["events"][0]["db"] == pytest.approx(db_short_wall, abs=0.05)

    # Unsynchronized (iteration 0) navigation map must fall back to straight-line hearing and report it.
    unready = h["unready_nav_70db"]
    assert unready["heard"] is True and unready["nav_iter"] == 0 and unready["nav_fallbacks"] == 1
    assert unready["events"][0]["db"] == pytest.approx(db_1wall, abs=0.05)


@pytest.mark.godot
def test_memory_fading_budget_100_determinism_debug_and_example(perception_report: dict[str, Any]) -> None:
    mem = perception_report["memory_fade"]
    assert mem["noticed"] == 1 and len(mem["lost"]) == 1
    assert mem["lost"][0]["pos"] == pytest.approx([0.0, 1.0, -10.0], abs=1e-4)
    assert mem["seen_cert"] == pytest.approx(1.0, abs=1e-4)
    for sec, expected in ((1, 0.75), (2, 0.50), (3, 0.25), (4, 0.0)):
        row = mem["fade"][f"after_{sec}s"]
        assert row["certainty"] == pytest.approx(expected, abs=1e-3), (sec, row)
        assert row["has_memory"] is (sec < 4)
        if sec < 4:
            assert row["last_time"] == pytest.approx(mem["seen_time"], abs=1e-4)

    b = perception_report["budget_100"]
    assert b["perceivers"] == 100 and b["targets"] == 2 and b["budget"] == 50
    assert b["min_rays"] == 50 and b["max_rays"] == 50 and b["peak_rays"] == 50
    # 100 perceivers x 2 targets x 5 rays / 50 budget = 20-frame sweep -> oldest look is 19 frames old.
    assert b["late_frames"] == 19 and b["oldest_age_s"] == pytest.approx(19.0 / 60.0, abs=1e-4)
    assert b["obj_delta"] == 0, "steady-state perception step must allocate zero Objects per frame"
    assert b["both_noticed_by_p0"] is True and b["cpu_ms_mean"] < 2.0, b
    print(
        f"100 perceivers x 2 targets (budget 50 rays/frame): mean={b['cpu_ms_mean']:.3f} ms "
        f"p95={b['cpu_ms_p95']:.3f} ms max={b['cpu_ms_max']:.3f} ms obj_delta={b['obj_delta']}"
    )

    run_a, run_b = perception_report["determinism"]
    assert len(run_a) >= 4 and run_a == run_b, "identical runs must emit the exact same event sequence"

    dbg = perception_report["debug_and_example"]
    assert dbg["default_off"] is True and dbg["children_off"] == 0
    assert dbg["children_on"] == 1 and dbg["mesh_surfaces"] >= 1 and "UNAWARE" in dbg["label_text"]
    assert dbg["children_after_off"] == 0
    ex = dbg["example"]
    assert ex["has_two_perceivers"] and ex["has_pillar"] and ex["corr_debug_on"]
    assert ex["lit_corridor"] == pytest.approx(1.0) and ex["lit_dark_corner"] == pytest.approx(0.2)
    assert len(ex["corner_guard_heard"]) == 1 and ex["corner_guard_heard"][0]["tag"] == "step"
    assert ex["corner_guard_remembers"] is True and ex["nav_fallbacks"] == 0


@pytest.mark.godot
def test_edge_case_regressions(perception_report: dict[str, Any]) -> None:
    reg = perception_report["regressions"]

    # 1. Freed noise source mid-delivery delivers cleanly with source=null and clears pooled slot.
    fs = reg["freed_source"]
    assert fs["heard"] == [["P0", "bang", True], ["P1", "bang", False], ["P2", "bang", False]], fs
    assert fs["slot_cleared"] is True

    # 2. Unregistering before _sight_cursor does not skip next perceiver; re-entrant callbacks do not crash.
    cr = reg["cursor_and_reentrancy"]
    assert cr["p1_aw"] > 0.0 and cr["p2_aw"] == 0.0, cr
    assert cr["fired"] == ["heard", "noticed", "lost"] and cr["all_freed"] is True, cr

    # 3. Re-enabling a disabled perceiver after 10 s does not spike look_dt; lower-clock manager still decays memory.
    rr = reg["reenable_and_rebase"]
    assert rr["aw_after_1"] == pytest.approx(0.05, abs=1e-3) and rr["noticed_after_1"] is False
    assert rr["age_after_1"] == pytest.approx(0.0, abs=1e-4)
    assert rr["rebased_cert_2s"] == pytest.approx(0.50, abs=1e-3)

    # 4. Ray exhaustion mid-hearing never undercounts walls; mid-sight never drops targets or emits false `lost`.
    be = reg["budget_exhaustion"]
    assert be["p1_heard_through_2walls"] is False and be["hear_peak_rays"] <= 4
    assert be["all_3_noticed"] is True and be["false_lost"] == 0 and be["sight_peak_rays"] <= 10


@pytest.mark.godot
def test_partial_sight_and_callbacks(perception_report: dict[str, Any]) -> None:
    fair = perception_report["fairness"]
    assert fair["seen"] and fair["peak"] == 1 and fair["age"] == 1
    assert fair["hits"] == [1, 1] and fair["ticks"] == 5
    assert fair["progress"] and fair["mixed_peak"] <= 6
