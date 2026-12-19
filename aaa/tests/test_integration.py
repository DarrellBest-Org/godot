"""End-to-end checks against the real tools. Each is marked with what it needs and skipped without it."""

from __future__ import annotations

import filecmp
from pathlib import Path

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.blender
def test_kit_export_is_byte_identical_for_a_seed(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    first = platform.export_kit(str(ROOT / "blender/pool_kit.py"), str(tmp_path / "a"), seed=7)
    second = platform.export_kit(str(ROOT / "blender/pool_kit.py"), str(tmp_path / "b"), seed=7)
    assert len(first["files"]) == 26 and first["files"] == second["files"]
    _, mismatch, errors = filecmp.cmpfiles(tmp_path / "a", tmp_path / "b", first["files"], shallow=False)
    assert mismatch == [] and errors == []


@pytest.mark.blender
def test_a_failing_blender_script_is_reported(settings: Settings, tmp_path: Path) -> None:
    script = tmp_path / "broken.py"
    script.write_text("raise RuntimeError('broken on purpose')\n")
    with pytest.raises(AaaError) as error:
        Platform(settings).blender_script(str(script))
    assert error.value.code == "blender_script_failed"


@pytest.mark.godot
def test_scene_tool_reads_and_refuses_a_bad_batch(settings: Settings) -> None:
    platform = Platform(settings)
    tree = platform.edit_scene("res://slices/pool/pool.tscn", [{"op": "tree", "depth": 1}], save=False)
    names = {child["name"] for child in tree["results"][0]["tree"]["children"]}
    assert {"Lighting", "LightmapGI", "Player", "Views", "walkthrough"} <= names
    with pytest.raises(AaaError) as error:
        platform.edit_scene(
            "res://slices/pool/pool.tscn",
            [
                {"op": "set", "node": "Player", "property": "walk_speed", "value": 3.0},
                {"op": "delete_node", "node": "Nope"},
            ],
            save=True,
        )
    assert error.value.details.get("op_index") == 1


@pytest.mark.godot
def test_headless_playtest_walks_the_route_and_blocks_shots(settings: Settings) -> None:
    report = Platform(settings).playtest(shots=True, route="", smoke_seconds=2, headless=True)
    steps = {step["step"]: step for step in report["steps"]}
    assert steps["route"]["ok"], steps["route"].get("reason")
    assert steps["smoke"]["ok"]
    assert steps["shots"]["status"] == "blocked"  # headless can never pass a visual step
    assert report["status"] == "fail"


@pytest.mark.godot
@pytest.mark.render
def test_live_run_captures_and_moves(settings: Settings) -> None:
    platform = Platform(settings)
    started = platform.runs.start(resolution=(640, 360))
    run_id = started["run_id"]
    try:
        views = platform.runs.request(run_id, {"op": "views"})["views"]
        assert len(views) == 6
        shot = platform.runs.request(run_id, {"op": "capture", "view": views[0], "path": "live/v.png"})
        assert Path(shot["path"]).is_file() and shot["width"] == 640
        state = platform.runs.request(run_id, {"op": "place", "position": [0.0, 0.1, -4.5], "yaw_degrees": 90})
        assert abs(state["player"]["position"][0]) < 0.2
        with pytest.raises(AaaError) as error:
            platform.runs.request(run_id, {"op": "input", "action": "no_such_action"})
        assert error.value.code == "unknown_action"
    finally:
        stopped = platform.runs.stop(run_id)
    assert stopped["processes_left"] is False
