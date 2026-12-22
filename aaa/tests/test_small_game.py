"""The add-ons in a game of a few lines: harness verdicts on scenes the reference project does not have, what the editor
saves, and what is let go of with a level or an effect."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from aaa_platform import process
from aaa_platform.config import Settings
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


def _game(folder: Path, monkeypatch: pytest.MonkeyPatch, scene: str, addons: list[str], autoload: str = "") -> Platform:
    folder.mkdir()
    for addon in addons:
        shutil.copytree(ADDONS / addon, folder / "addons" / addon)
    (folder / "project.godot").write_text(PROJECT.format(autoload=autoload, plugins=""))
    (folder / "main.tscn").write_text(scene)
    (folder / "player.gd").write_text(PLAYER)
    monkeypatch.setenv("AAA_PROJECT", str(folder))
    return Platform(Settings.load())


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
