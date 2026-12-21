"""Acceptance: the platform catches seeded defects and reports its own failures clearly.

Each defect is injected through a run override, so the project on disk is never changed: a material turned
magenta (visual), a work lamp that gives no light (gameplay), plus a missing scene, a broken launch, a
timeout and a game that vanished mid-session.
"""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

VIEW = "view_6_materials"
MAGENTA_TILES = "--aaa-set-shader=res://materials/tile_wall.tres:tile_color_a=Color(1, 0, 1, 1)"
DEAD_LAMP = "--aaa-set=Lighting/WorkLampWest:light_energy=0.0"


@pytest.mark.godot
@pytest.mark.render
def test_a_broken_material_fails_the_visual_check_and_is_located(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    baseline = platform.playtest(route=None, resolution=(640, 360))
    broken = platform.playtest(route=None, resolution=(640, 360), overrides=[MAGENTA_TILES])
    assert baseline["status"] == "pass" and broken["status"] == "pass"  # the run itself is healthy

    reference = Path(baseline["artifacts"]) / "shots" / f"{VIEW}.png"
    rerun = platform.playtest(route=None, resolution=(640, 360))
    same = platform.compare(
        str(reference), str(Path(rerun["artifacts"]) / "shots" / f"{VIEW}.png"), str(tmp_path / "same"), threshold=0.97
    )
    assert same["passed"], f"two clean runs differ: ssim {same['ssim']}"

    report = platform.compare(
        str(reference),
        str(Path(broken["artifacts"]) / "shots" / f"{VIEW}.png"),
        str(tmp_path / "broken"),
        threshold=0.97,
    )
    assert report["passed"] is False
    assert report["changed_fraction"] > 0.05
    assert Path(report["heatmap"]).is_file()


@pytest.mark.godot
def test_a_dead_lamp_fails_the_route_at_the_breaker(settings: Settings) -> None:
    report = Platform(settings).playtest(shots=False, route="", headless=True, overrides=[DEAD_LAMP])
    route = next(step for step in report["steps"] if step["step"] == "route")
    assert route["ok"] is False
    assert "c03_breaker" in route["reason"] and "lamps_lit is 1, expected 2" in route["reason"]
    assert report["status"] == "fail"


@pytest.mark.godot
def test_a_bad_override_is_a_failed_step_not_a_silent_pass(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        smoke_seconds=0.5,
        headless=True,
        overrides=["--aaa-set=Lighting/NoSuchLamp:light_energy=0.0"],
    )
    assert report["status"] == "fail"
    assert any(step["step"] == "override" and "no node" in step["reason"] for step in report["steps"])


@pytest.mark.godot
def test_a_missing_scene_is_reported_by_the_scene_tool(settings: Settings) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).edit_scene("res://slices/nope/nope.tscn", [{"op": "tree"}], save=False)
    assert error.value.code == "no_scene"


@pytest.mark.godot
def test_a_game_that_cannot_start_is_a_launch_failure(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    project = tmp_path / "project"
    project.mkdir()
    (project / "project.godot").write_text(
        'config_version=5\n[application]\nrun/main_scene="res://missing.tscn"\n', encoding="utf-8"
    )
    monkeypatch.setenv("AAA_PROJECT", str(project))
    with pytest.raises(AaaError) as error:
        Platform(Settings.load()).playtest(route=None, headless=True, timeout=120)
    assert error.value.code == "launch_failed"
    assert Path(error.value.details["log"]).is_file()


@pytest.mark.godot
def test_a_run_past_its_timeout_is_stopped(settings: Settings) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).godot.playtest(shots=False, route=None, smoke_seconds=120, headless=True, timeout=8)
    assert error.value.code == "timeout"


@pytest.mark.godot
def test_a_game_that_dies_mid_session_is_reported_as_disconnected(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(headless=True)["run_id"]
    try:
        platform.runs.runs[run_id].popen.kill()
        platform.runs.runs[run_id].popen.wait()
        with pytest.raises(AaaError) as error:
            platform.runs.request(run_id, {"op": "state"})
        assert error.value.code == "disconnected"
        assert error.value.details["alive"] is False
    finally:
        stopped = platform.runs.stop(run_id)
    assert stopped["processes_left"] is False


def test_the_acceptance_overrides_name_real_things() -> None:
    """Guards the defects themselves: if the scene or material is renamed, these tests must be updated."""
    root = Path(__file__).resolve().parents[1] / "game"
    assert "tile_color_a" in (root / "materials/tile_wall.tres").read_text(encoding="utf-8")
    scene = (root / "slices/pool/pool.tscn").read_text(encoding="utf-8")
    assert 'name="WorkLampWest"' in scene and json.dumps(VIEW)[1:-1] in scene
