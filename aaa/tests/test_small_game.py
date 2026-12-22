"""The add-ons in a game of a few lines: harness verdicts on scenes the reference project does not have, what the editor
saves, and what is let go of with a level or an effect."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.reference import tagged
from aaa_platform.service import Platform

SCRIPTS = Path(__file__).parent / "gdscripts"
ADDONS = Path(__file__).resolve().parents[1] / "game" / "addons"
PROJECT = """config_version=5
[application]
config/name="small"
run/main_scene="res://main.tscn"
[autoload]
{autoload}
[editor_plugins]
enabled=PackedStringArray({plugins})
[rendering]
renderer/rendering_method="forward_plus"
"""
PLAYER = """extends Node3D
func look(_yaw: float, _pitch: float) -> void: pass
func place(at: Vector3, _yaw: float) -> void: global_position = at
"""
ROOMS = """[gd_scene format=3]
[ext_resource type="Script" path="res://player.gd" id="1"]
[node name="Main" type="Node3D"]
[node name="Player" type="Node3D" parent="." groups=["aaa_player"]]
script = ExtResource("1")
[node name="walk" type="Node3D" parent="." groups=["aaa_route"]]
[node name="door" type="Node3D" parent="walk"]
metadata/aaa_action = &"opne"
[node name="Hall" type="Node3D" parent="."]
[node name="overview" type="Camera3D" parent="Hall" groups=["aaa_view"]]
[node name="Cellar" type="Node3D" parent="."]
[node name="overview" type="Camera3D" parent="Cellar" groups=["aaa_view"]]
"""
SKY = """[gd_scene format=3]
[ext_resource type="Script" path="res://addons/aaa_sky/sky.gd" id="1"]
[sub_resource type="Environment" id="1"]
[node name="Main" type="Node3D"]
[node name="World" type="WorldEnvironment" parent="."]
environment = SubResource("1")
[node name="Sky" type="Node" parent="." node_paths=PackedStringArray("world")]
script = ExtResource("1")
world = NodePath("../World")
cloud_cover = 0.0
cirrus = 0.0
cloud_resolution = 1024
"""
SAVER = """@tool
extends EditorPlugin
func _enter_tree() -> void:
	_run.call_deferred()
func _frames(count: int) -> void:
	for i in count:
		await get_tree().process_frame
func _run() -> void:
	await _frames(5)
	while EditorInterface.get_resource_filesystem().is_scanning():
		await _frames(1)
	for i in 2:
		EditorInterface.open_scene_from_path("res://main.tscn")
		await _frames(8)
		EditorInterface.save_scene()
		await _frames(3)
		var world := EditorInterface.get_edited_scene_root().get_node("World") as WorldEnvironment
		print("SAVED haze=%d sky=%s" % [world.compositor.compositor_effects.size(), world.environment.sky != null])
		EditorInterface.close_scene()
		await _frames(3)
	get_tree().quit()
"""


def _game(folder: Path, monkeypatch: pytest.MonkeyPatch, scene: str, addons: list[str], autoload: str = "") -> Platform:
    folder.mkdir()
    for addon in addons:
        shutil.copytree(ADDONS / addon, folder / "addons" / addon)
    (folder / "project.godot").write_text(PROJECT.format(autoload=autoload, plugins=""))
    (folder / "main.tscn").write_text(scene)
    (folder / "player.gd").write_text(PLAYER)
    monkeypatch.setenv("AAA_PROJECT", str(folder))
    return Platform(Settings.load())


@pytest.fixture
def rooms(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Platform:
    return _game(
        tmp_path / "rooms",
        monkeypatch,
        ROOMS,
        ["aaa_harness", "aaa_core", "aaa_render"],
        autoload='Harness="*res://addons/aaa_harness/harness.gd"',
    )


@pytest.mark.godot
@pytest.mark.render
def test_two_views_of_one_name_do_not_pass_as_two_pictures(rooms: Platform) -> None:
    """Both were drawn from the last camera of that name into one file, and the step said OK for 2 views."""
    report = rooms.godot.playtest(route=None, resolution=(320, 180))
    step = next(step for step in report["steps"] if step["step"] == "shots")
    assert report["status"] == "fail" and not step["ok"], step
    assert step["reason"] == "2 views are named overview"


@pytest.mark.godot
def test_a_route_that_presses_an_action_the_game_lacks_fails(rooms: Platform) -> None:
    report = rooms.godot.playtest(shots=False, route="", headless=True)
    step = next(step for step in report["steps"] if step["step"] == "route")
    assert report["status"] == "fail" and not step["ok"], step
    assert step["reason"] == "checkpoint door: no input action 'opne'"


@pytest.mark.godot
def test_a_report_that_cannot_be_named_is_answered(rooms: Platform) -> None:
    """The reply could not be built, so none was sent and the client waited out its timeout."""
    run_id = rooms.runs.start(headless=True)["run_id"]
    try:
        with pytest.raises(AaaError) as error:
            rooms.runs.request(run_id, {"op": "report", "name": ".."}, timeout=20)
        assert error.value.code == "bad_name", error.value
    finally:
        rooms.runs.stop(run_id)


@pytest.mark.godot
@pytest.mark.render
def test_saving_a_scene_in_the_editor_leaves_the_sky_nodes_haze_out(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Each save stored the haze AaaSky had made, and each opening made one more."""
    game = tmp_path / "sky"
    platform = _game(game, monkeypatch, SKY, ["aaa_sky"])
    platform.godot.import_assets()
    # Turned on after the import, which runs plugins too.
    saver = game / "addons" / "saver"
    saver.mkdir()
    (saver / "plugin.gd").write_text(SAVER)
    (saver / "plugin.cfg").write_text(
        '[plugin]\nname="saver"\ndescription=""\nauthor=""\nversion="1"\nscript="plugin.gd"\n'
    )
    (game / "project.godot").write_text(PROJECT.format(autoload="", plugins='"res://addons/saver/plugin.cfg"'))
    settings = platform.settings
    command = [*process.display_prefix(settings.display, (640, 360)), str(settings.require_godot()), "--editor"]
    run = process.run([*command, "--path", str(game), "--audio-driver", "Dummy"], timeout=300)
    # Still there for whoever goes on editing, and still one at the second opening.
    assert run.lines_with("SAVED ") == ["SAVED haze=1 sky=true"] * 2, run.output[-2000:]
    assert "sky_haze.gd" not in (game / "main.tscn").read_text()


@pytest.mark.godot
@pytest.mark.render
def test_effects_free_their_gpu_objects_with_a_separate_render_thread(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """AaaSunShafts freed its shaders on the main thread, which Godot refuses there: each effect dropped leaked them."""
    platform = _game(tmp_path / "effects", monkeypatch, ROOMS, ["aaa_render", "aaa_character"])
    platform.godot.import_assets()
    settings = platform.settings
    command = [*process.display_prefix(settings.display, (320, 180)), str(settings.require_godot()), "--path"]
    command += [str(tmp_path / "effects"), "--resolution", "320x180", "--audio-driver", "Dummy"]
    command += ["--render-thread", "separate", "--script", str(SCRIPTS / "effect_lifetime.gd")]
    run = process.run(command, timeout=300)
    assert tagged(run.lines_with("EFFECT_LIFETIME "), "EFFECT_LIFETIME") == {"effects": 6}
    leaks = [line for line in run.output.splitlines() if "free_rid" in line or "RID allocations" in line]
    assert not leaks, leaks[:6]


@pytest.mark.godot
def test_a_quality_preset_does_not_keep_the_environment_alive(rooms: Platform) -> None:
    rooms.godot.import_assets()
    settings = rooms.settings
    command = [str(settings.require_godot()), "--headless", "--path", str(settings.require_project()), "--script"]
    run = process.run([*command, str(SCRIPTS / "quality_release.gd")], timeout=120)
    result = tagged(run.lines_with("QUALITY_RELEASE "), "QUALITY_RELEASE")
    assert result == {"off": True, "restored": True, "held": False}, run.output[-2000:]
