"""Lightmap baking through the editor (addons/aaa_bake), on a tiny project of the test's own.

The race this guards against (seen on an RTX 3080, 2026-12-20): textures new to a project are imported as plain 2D
textures; opening a scene that uses them in 3D makes the editor reimport them with 3D settings. A bake that ended
while those reimports ran could not import its own lightmap ("reimport_files() recursively"), printed BAKE OK, and
the game went on loading the old lightmap. A tiny scene bakes in seconds, so it lands inside the reimports. The
race only shows when an older lightmap was already imported (a fresh clone has the committed one), so the test
bakes once, makes the textures new again, moves the sun, and bakes again.

It only catches the race where the bake is fast (a GPU: the old plugin failed it 3 of 3 on an RTX 3080). On
llvmpipe the bake outlasts the reimports, so it passes either way there; it still checks the bake end to end.
"""

from __future__ import annotations

import configparser
import dataclasses
import hashlib
import shutil
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.godot import Godot, engine_errors

ADDON = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_bake"
TEXTURES = 30  # enough reimport work (2048 px each, mipmaps and VRAM compression) to outlast a tiny bake

PROJECT = """config_version=5

[application]
config/name="bake race"

[editor_plugins]
enabled=PackedStringArray("res://addons/aaa_bake/plugin.cfg")

[rendering]
lightmapping/bake_quality/low_quality_ray_count=4
"""


def _scene(sun_tilt: float = 0.5, count: int = TEXTURES) -> str:
    """Boxes, each with its own textured material, a sun (tilted by ``sun_tilt``), and a LightmapGI: all baked."""
    textures = "".join(
        f'[ext_resource type="Texture2D" path="res://textures/t{i}.png" id="{i + 1}"]\n' for i in range(count)
    )
    materials = "".join(
        f'[sub_resource type="StandardMaterial3D" id="m{i}"]\nalbedo_texture = ExtResource("{i + 1}")\n\n'
        f'[sub_resource type="BoxMesh" id="b{i}"]\nmaterial = SubResource("m{i}")\nadd_uv2 = true\n\n'
        for i in range(count)
    )
    boxes = "".join(
        f'[node name="Box{i}" type="MeshInstance3D" parent="."]\n'
        f"transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, {i * 1.5 - 4}, 0.5, 0)\n"
        f'mesh = SubResource("b{i}")\n\n'
        for i in range(count)
    )
    return (
        f"[gd_scene load_steps={2 * count + 1} format=3]\n\n{textures}\n{materials}"
        '[node name="Level" type="Node3D"]\n\n'
        '[node name="Sun" type="DirectionalLight3D" parent="."]\n'
        f"transform = Transform3D(1, 0, 0, 0, {sun_tilt}, {(1 - sun_tilt**2) ** 0.5:.4f}, 0, "
        f"{-((1 - sun_tilt**2) ** 0.5):.4f}, {sun_tilt}, 0, 4, 0)\nlight_bake_mode = 2\n\n"
        f"{boxes}"
        '[node name="LightmapGI" type="LightmapGI" parent="."]\nquality = 0\nbounces = 1\n'
    )


def _project(root: Path, count: int = TEXTURES) -> Path:
    project = root / "bake_race"
    shutil.copytree(ADDON, project / "addons" / "aaa_bake")
    (project / "project.godot").write_text(PROJECT, encoding="utf-8")
    (project / "textures").mkdir()
    noise = np.random.default_rng(3)
    for i in range(count):  # new to the project, so the first import is 2D and opening the scene reimports
        pixels = noise.integers(0, 255, (2048, 2048, 3), dtype=np.uint8)
        Image.fromarray(pixels).save(project / "textures" / f"t{i}.png")
    (project / "level.tscn").write_text(_scene(count=count), encoding="utf-8")
    return project


def _make_textures_new(project: Path) -> None:
    """Forget the textures' imports, so the next import is 2D again and opening the scene reimports them."""
    for record in (project / "textures").glob("*.import"):
        record.unlink()
    for cached in (project / ".godot" / "imported").glob("t*.png-*"):
        cached.unlink()


def _imported_source_md5(project: Path, path: str) -> str:
    """The md5 of the file the editor last imported for res://<path>: what the game will load."""
    resource = f"res://{path}"
    record = project / ".godot" / "imported" / f"{Path(path).name}-{hashlib.md5(resource.encode()).hexdigest()}.md5"
    parser = configparser.ConfigParser()
    parser.read_string("[record]\n" + record.read_text(encoding="utf-8"))
    return parser["record"]["source_md5"].strip('"')


@pytest.mark.godot
@pytest.mark.render
def test_a_bake_during_the_editors_reimports_still_imports_its_lightmap(settings: Settings, tmp_path: Path) -> None:
    project = _project(tmp_path)
    godot = Godot(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    godot.import_assets()
    assert godot.bake("res://level.tscn", quality="low")["ok"]  # the older lightmap, imported
    first = {path.name: hashlib.md5(path.read_bytes()).hexdigest() for path in project.glob("level*.exr")}
    _make_textures_new(project)
    (project / "level.tscn").write_text(_scene(sun_tilt=0.8), encoding="utf-8")  # so the new lightmap differs
    godot.import_assets()
    report = godot.bake("res://level.tscn", quality="low")
    lightmaps = sorted(project.glob("level*.exr"))
    assert report["ok"] and lightmaps, report
    for lightmap in lightmaps:
        on_disk = hashlib.md5(lightmap.read_bytes()).hexdigest()
        assert first.get(lightmap.name) != on_disk, (
            "the second bake must change the lightmap, or the check proves nothing"
        )
        assert _imported_source_md5(project, lightmap.name) == on_disk, f"{lightmap.name}: the game loads an old copy"


RESAVE = """extends SceneTree
func _initialize() -> void:
	quit(ResourceSaver.save(load("res://level.tscn"), "res://level.scn"))
"""
DEPENDENCIES = """extends SceneTree
func _initialize() -> void:
	print("BUILD DEPENDENCIES ", JSON.stringify(ResourceLoader.get_dependencies(OS.get_cmdline_user_args()[0])))
	quit()
"""


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("suffix", ["tscn", "scn"])
def test_a_bake_saves_its_own_scene_when_the_editor_reopens_another(
    settings: Settings, tmp_path: Path, suffix: str
) -> None:
    """The editor reopens the scenes of its last session (.godot/editor/editor_layout.cfg) and the last current one
    becomes current again, after the bake's scene opened. Saving "the current scene" then saved that one: on the
    pool, `aaa bake` of pool_clay.tscn rewrote pool.tscn and left pool_clay.tscn pointing at the real lightmap."""
    project = _project(tmp_path, count=2)
    (project / "other.tscn").write_text(_scene(count=2), encoding="utf-8")
    godot = Godot(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    godot.import_assets()
    if suffix == "scn":  # a binary scene: the saved file has no text to search
        (project / "resave.gd").write_text(RESAVE, encoding="utf-8")
        godot.run_script("res://resave.gd")
        (project / "level.tscn").unlink()
    layout = project / ".godot" / "editor" / "editor_layout.cfg"
    layout.parent.mkdir(parents=True, exist_ok=True)
    layout.write_text(
        '[EditorNode]\n\nopen_scenes=PackedStringArray("res://other.tscn")\ncurrent_scene="res://other.tscn"\n\n'
        '[EditorWindow]\n\nscreen=0\nmode="maximized"\n',
        encoding="utf-8",
    )
    before = layout.read_bytes()
    other = (project / "other.tscn").read_bytes()
    assert godot.bake(f"res://level.{suffix}", quality="low")["ok"]
    # The bake's editor (windowed and hidden with AAA_OFFSCREEN=1) must not leave the next editor windowed.
    assert layout.read_bytes() == before, "the bake changed the editor layout"
    (project / "dependencies.gd").write_text(DEPENDENCIES, encoding="utf-8")  # reads .tscn and binary .scn alike
    lines = godot.run_script("res://dependencies.gd", [f"res://level.{suffix}"])["lines"]
    printed = next(line for line in lines if line.startswith("BUILD DEPENDENCIES "))
    assert "res://level.lmbake" in printed, f"bake not saved: {printed}"
    assert (project / "other.tscn").read_bytes() == other, "the bake saved another scene"


def _room(name: str, lamp: str) -> str:
    """A box and a lamp of its own colour under a parent, with a LightmapGI that bakes just that parent."""
    return (
        f'[node name="{name}" type="Node3D" parent="."]\n\n'
        f'[node name="Box" type="MeshInstance3D" parent="{name}"]\nmesh = SubResource("b")\n\n'
        f'[node name="Lamp" type="OmniLight3D" parent="{name}"]\n'
        f"transform = Transform3D(1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 2, 0)\nlight_color = {lamp}\nlight_bake_mode = 1\n\n"
        f'[node name="LightmapGI" type="LightmapGI" parent="{name}"]\nquality = 0\nbounces = 1\n\n'
    )


@pytest.mark.godot
@pytest.mark.render
def test_every_lightmap_of_a_scene_is_baked_to_its_own_file(settings: Settings, tmp_path: Path) -> None:
    """Only the first LightmapGI used to be baked, and the bake said OK."""
    project = _project(tmp_path, count=0)
    box = '[sub_resource type="BoxMesh" id="b"]\nadd_uv2 = true\n\n'
    root = '[node name="Level" type="Node3D"]\n\n'
    red, blue = "Color(1, 0, 0, 1)", "Color(0, 0, 1, 1)"
    (project / "annex.tscn").write_text(f"[gd_scene format=3]\n\n{box}{root}{_room('Shed', red)}", encoding="utf-8")
    instanced = '[ext_resource type="PackedScene" path="res://annex.tscn" id="1"]\n\n'
    (project / "level.tscn").write_text(
        f"[gd_scene format=3]\n\n{instanced}{box}{root}{_room('East', red)}{_room('West', blue)}"
        '[node name="Annex" parent="." instance=ExtResource("1")]\n',
        encoding="utf-8",
    )
    godot = Godot(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    godot.import_assets()
    report = godot.bake("res://level.tscn", quality="low")
    baked = sorted(path.name for path in project.glob("*.lmbake"))
    assert baked == ["level.east_lightmapgi.lmbake", "level.west_lightmapgi.lmbake"], report
    assert any(line.startswith("BAKE WARNING Annex/Shed/LightmapGI") for line in report["lines"]), report
    saved = (project / "level.tscn").read_text(encoding="utf-8")
    assert all(f"res://{name}" in saved for name in baked), saved
    east, west = ({p.name for p in project.glob(f"level.{side}*.exr")} for side in ("east", "west"))
    assert east and west
    assert engine_errors(Path(report["log"]).read_text(encoding="utf-8")) == []
