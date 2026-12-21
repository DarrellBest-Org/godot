"""Asset validation finds what is broken or over budget, on the reference project and on a broken one."""

from __future__ import annotations

from pathlib import Path

import pytest
from PIL import Image

from aaa_platform import cli
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

GOOD_SCENE = '[gd_scene format=3]\n\n[node name="Root" type="Node3D"]\n'
BROKEN_SCENE = """[gd_scene format=3]

[ext_resource type="Texture2D" path="res://textures/gone.png" id="1"]

[node name="Root" type="Sprite3D"]
texture = ExtResource("1")
"""
VRAM_IMPORT = """[remap]

importer="texture"
type="CompressedTexture2D"

[params]

compress/mode=2
"""

TRIANGLE_OBJ = "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"
NO_LODS_IMPORT = """[remap]

importer="wavefront_obj"
type="Mesh"

[params]

generate_lods=false
"""
ONE_MESH_WITHOUT_LODS_IMPORT = """[remap]

importer="scene"
type="PackedScene"

[params]

meshes/generate_lods=true
_subresources={
"meshes": {
"Trunk": {
"generate/lods": 0
},
"Leaves": {
"generate/lods": 2
}
}
}
"""


def _broken_project(root: Path) -> Path:
    project = root / "broken_game"
    (project / "textures").mkdir(parents=True)
    (project / "ignored").mkdir()
    (project / "project.godot").write_text(
        'config_version=5\n\n[application]\n\nconfig/name="broken"\n', encoding="utf-8"
    )
    (project / "good.tscn").write_text(GOOD_SCENE, encoding="utf-8")
    (project / "broken.tscn").write_text(BROKEN_SCENE, encoding="utf-8")
    (project / "typo.gd").write_text(
        "extends Node\n\nfunc _ready() -> void\n\tpass\n", encoding="utf-8"
    )  # missing colon
    Image.new("RGB", (4100, 8)).save(project / "textures" / "huge.png")
    Image.new("RGB", (6, 6)).save(project / "textures" / "odd.png")
    (project / "textures" / "odd.png.import").write_text(VRAM_IMPORT, encoding="utf-8")
    (project / "textures" / "deleted.png.import").write_text(VRAM_IMPORT, encoding="utf-8")
    # Meshes imported without LODs: an OBJ as a mesh with LODs off, and one as a scene with one mesh's LODs off.
    (project / "models").mkdir()
    for name, settings in (("flat.obj", NO_LODS_IMPORT), ("tree.obj", ONE_MESH_WITHOUT_LODS_IMPORT)):
        (project / "models" / name).write_text(TRIANGLE_OBJ, encoding="utf-8")
        (project / "models" / f"{name}.import").write_text(settings, encoding="utf-8")
    # Assets a script or a data file names by path or uid are in use; one nothing names is not.
    (project / "models" / "tree.obj.import").write_text(
        ONE_MESH_WITHOUT_LODS_IMPORT.replace("[params]", 'uid="uid://tree123"\n\n[params]'), encoding="utf-8"
    )
    (project / "loader.gd").write_text(
        'extends Node\n\nconst PATHS := ["res://textures/odd.png", "res://models/flat.obj"]\n', encoding="utf-8"
    )
    (project / "levels.json").write_text('{"tree": "uid://tree123"}', encoding="utf-8")
    Image.new("RGB", (8, 8)).save(project / "textures" / "spare.png")
    (project / "textures" / "spare.png.import").write_text(VRAM_IMPORT, encoding="utf-8")
    # Folders Godot ignores are not validated either.
    (project / "ignored" / ".gdignore").write_text("", encoding="utf-8")
    (project / "ignored" / "broken.tscn").write_text(BROKEN_SCENE, encoding="utf-8")
    return project


@pytest.mark.godot
def test_the_reference_project_validates_clean(settings: Settings) -> None:
    result = Platform(settings).validate()
    assert result["ok"], result["issues"]
    # Only unused-asset warnings: pool kit pieces the pool does not place, Poly Haven maps fetched but not wired
    # (concrete_wall_003's arm and normal), and the jacaranda source the impostor baker reads outside Godot.
    assert {issue["kind"] for issue in result["issues"]} <= {"unused"}, result["issues"]
    unused = {issue["path"] for issue in result["issues"]}
    assert "res://slices/pool/pool.exr" not in unused, "the lightmap is used by the binary .lmbake"
    assert "res://kit/pool/pool_column_tall.glb" not in unused, "used by pool.tscn"
    assert "res://assets/polyhaven/concrete_wall_003/concrete_wall_003_diff_2k.jpg" not in unused, "materials use it"
    assert result["scanned"]["loaded_by_godot"] > 20, "scenes, resources and scripts are all loaded"


@pytest.mark.godot
def test_a_broken_project_reports_each_problem_once(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AAA_PROJECT", str(_broken_project(tmp_path)))
    result = Platform(Settings.load()).validate()
    found = {(issue["kind"], issue["path"]) for issue in result["issues"]}
    assert found == {
        ("missing_dependency", "res://broken.tscn"),
        ("load_failed", "res://typo.gd"),
        ("texture_too_large", "res://textures/huge.png"),
        ("texture_not_block_aligned", "res://textures/odd.png"),
        ("stale_import", "res://textures/deleted.png.import"),
        ("no_lods", "res://models/flat.obj"),
        ("no_lods", "res://models/tree.obj"),
        ("unused", "res://textures/spare.png"),
    }
    lods = {issue["path"]: issue["detail"] for issue in result["issues"] if issue["kind"] == "no_lods"}
    assert "Leaves" in lods["res://models/tree.obj"] and "Trunk" not in lods["res://models/tree.obj"], lods
    assert "generate_lods=false" in lods["res://models/flat.obj"], lods
    assert not result["ok"] and result["errors"] == 3 and result["warnings"] == 5
    assert [issue["severity"] for issue in result["issues"]][:3] == ["error"] * 3, "errors come first"

    narrowed = Platform(Settings.load()).validate(under=["res://textures"], max_texture=8192)
    assert {issue["kind"] for issue in narrowed["issues"]} == {"texture_not_block_aligned", "stale_import", "unused"}
    # Narrowed to the models, the script and the data file outside that folder still count as uses.
    assert Platform(Settings.load()).validate(under=["res://models"])["warnings"] == 2, "the two no_lods only"

    assert cli.main(["validate"]) == 1, "errors fail the command"
    assert cli.main(["validate", "res://textures", "--max-texture", "8192"]) == 0, "warnings alone pass"


def test_a_switched_off_import_warns_even_when_one_mesh_is_enabled(tmp_path: Path) -> None:
    # Godot fills a mesh's missing settings with defaults, so a mesh the file never lists follows the switch.
    from aaa_platform.validate import AssetValidator

    settings = tmp_path / "plant.glb.import"
    settings.write_text(
        '[remap]\n\nimporter="scene"\n\n[params]\n\nmeshes/generate_lods=false\n_subresources={\n"meshes": {\n'
        '"Stem": {\n"generate/lods": 1\n},\n"Petal": {\n"generate/shadow_meshes": 0\n}\n}\n}\n',
        encoding="utf-8",
    )
    issues = AssetValidator._lod_issues(settings, "res://plant.glb")
    assert [issue.kind for issue in issues] == ["no_lods"], issues
    assert "meshes/generate_lods=false" in issues[0].detail and "Stem" in issues[0].detail, issues


def test_validation_refuses_paths_outside_the_project(settings: Settings) -> None:
    platform = Platform(settings)
    for bad in (["/etc"], ["res://../.."], ["res://no_such_folder"]):
        with pytest.raises(AaaError):
            platform.validate(under=bad)
    with pytest.raises(AaaError):
        platform.validate(max_texture=0)
