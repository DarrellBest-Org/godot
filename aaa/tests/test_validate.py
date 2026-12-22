"""Asset validation finds what is broken or over budget, on the reference project and on a broken one."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest
from PIL import Image

from aaa_platform import cli
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform
from aaa_platform.validate import AssetValidator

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
    # One material range: the lamp cable's flat albedo 0.05 (sRGB), darker than charcoal.
    ranges = [issue for issue in result["issues"] if issue["kind"] == "material_range"]
    assert [issue["path"] for issue in ranges] == ["res://slices/pool/pool.tscn"], ranges
    # Its sub-resource id is random: rebuilding the scene changes it.
    assert re.match(r"StandardMaterial3D_\w+: albedo luminance 0\.0039 ", ranges[0]["detail"]), ranges
    assert " | " not in ranges[0]["detail"], "one material, one problem"
    # Only unused-asset warnings, pinned: pool kit pieces the pool does not place, Poly Haven maps fetched but not
    # wired (concrete_wall_003's arm and normal), and the jacaranda source the impostor baker reads outside Godot.
    # The lightmap pool.exr is not here: only the binary .lmbake uses it, through Godot's dependency list.
    assert {issue["kind"] for issue in result["issues"]} <= {"unused", "material_range"}, result["issues"]
    unused = {issue["path"] for issue in result["issues"] if issue["kind"] == "unused"}
    kit = "res://kit/pool/pool_"
    tree = "res://assets/polyhaven/jacaranda_tree/"
    maps = [
        f"{tree}textures/jacaranda_tree_{part}_{kind}_1k.jpg"
        for part in ("branches", "leaves", "trunk")
        for kind in ("arm", "diff", "nor_gl")
        if (part, kind) != ("branches", "diff")  # the vines' bark
    ]
    # The ground cover draws these plants' meshes with its own shader, which has no arm map.
    plants = ("dandelion_01", "grass_bermuda_01", "moss_01", "nettle_plant", "weed_plant_02")
    maps += [f"res://assets/polyhaven/{plant}/textures/{plant}_arm_1k.jpg" for plant in plants]
    assert unused == {
        *(
            f"{kit}{piece}.glb"
            for piece in (
                # what the civic hall kit (hall_*) replaced, still a kit for a plainer building
                "arch_bay_a",
                "arch_bay_b",
                "arch_bay_c",
                "beam_12",
                "ceiling_2x2_broken",
                "column",
                "column_tall",
                "gable",
                "glass_pane_broken_a",
                "glass_pane_broken_b",
                "glass_pane_whole",
                "truss",
                "vault_4_a",
                "vault_4_b",
                "wall_door_2x4",
                "wall_upper_2x3",
                "wall_upper_window_2x3",
                "wall_window_2x4",
            )
        ),
        "res://assets/polyhaven/concrete_wall_003/concrete_wall_003_arm_2k.jpg",
        "res://assets/polyhaven/concrete_wall_003/concrete_wall_003_nor_gl_2k.jpg",
        f"{tree}jacaranda_tree_1k.gltf",
        *(f"res://decals/{name}.png" for name in ("enamel_orm", "poster_no_diving", "poster_rules")),
        *(f"res://kit/hall/hall_drain_grate_2{kind}.glb" for kind in ("", "_open")),
        *maps,
    }, sorted(unused)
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


@pytest.mark.parametrize(
    ("names", "kinds"),
    [
        (["chip", "chip_mid", "chip_far", "slab", "slab_mid", "slab_far"], []),
        (["chip", "chip_mid", "chip_far", "slab", "slab_mid"], ["no_lods"]),
        (["chip"], ["no_lods"]),
        (None, ["no_lods"]),
    ],
    ids=["all versions", "one missing", "none", "an LFS pointer"],
)
def test_a_model_that_brings_its_own_levels_is_not_reported(
    tmp_path: Path, names: list[str] | None, kinds: list[str]
) -> None:
    from aaa_platform.validate import AssetValidator

    model = tmp_path / "pieces.glb"
    if names is None:
        model.write_text("version https://git-lfs.github.com/spec/v1\noid sha256:0\nsize 1\n", encoding="utf-8")
    else:
        text = json.dumps({"nodes": [{"name": name, "mesh": i} for i, name in enumerate(names)] + [{"name": "root"}]})
        sizes = [2, 20 + len(text), len(text)]
        model.write_bytes(b"glTF" + b"".join(size.to_bytes(4, "little") for size in sizes) + b"JSON" + text.encode())
    settings = tmp_path / "pieces.glb.import"
    settings.write_text('[remap]\n\nimporter="scene"\n\n[params]\n\nmeshes/generate_lods=false\n', encoding="utf-8")
    assert [issue.kind for issue in AssetValidator._lod_issues(settings, "res://pieces.glb")] == kinds


def test_a_texture_over_pillows_pixel_limit_is_reported_not_a_crash(tmp_path: Path) -> None:
    path = tmp_path / "atlas.png"
    Image.new("1", (16384, 16384)).save(path)
    limit = Image.MAX_IMAGE_PIXELS
    issues = AssetValidator._texture_issues(path, "res://atlas.png", 4096)
    assert [(issue.kind, issue.detail) for issue in issues] == [
        ("texture_too_large", "16384x16384 is over the 4096 px budget")
    ]
    assert AssetValidator._texture_issues(path, "res://atlas.png", 16384) == []
    assert limit == Image.MAX_IMAGE_PIXELS, "other readers keep the limit"


def test_validation_refuses_paths_outside_the_project(settings: Settings) -> None:
    platform = Platform(settings)
    for bad in (["/etc"], ["res://../.."], ["res://no_such_folder"]):
        with pytest.raises(AaaError):
            platform.validate(under=bad)
    with pytest.raises(AaaError):
        platform.validate(max_texture=0)


def test_materials_outside_real_surface_ranges_warn_and_real_ones_do_not(tmp_path: Path) -> None:
    from aaa_platform.validate import AssetValidator

    scene = tmp_path / "shelf.tscn"
    scene.write_text(
        """[gd_scene format=3]

[ext_resource type="Texture2D" path="res://wood.png" id="1"]

[sub_resource type="StandardMaterial3D" id="hot"]
albedo_color = Color(2, 1.5, 1, 1)

[sub_resource type="StandardMaterial3D" id="bulb"]
shading_mode = 0
albedo_color = Color(4, 3.2, 2.2, 1)

[sub_resource type="StandardMaterial3D" id="half_metal"]
albedo_color = Color(0.5, 0.5, 0.5, 1)
metallic = 0.5

[sub_resource type="ORMMaterial3D" id="orm_dark_metal"]
albedo_color = Color(0.05, 0.05, 0.05, 1)

[sub_resource type="ORMMaterial3D" id="orm_hot"]
albedo_color = Color(1e+20, 1, 1)

[sub_resource type="StandardMaterial3D" id="smoked_glass"]
transparency = 1
albedo_color = Color(0.05, 0.05, 0.05, 0.4)

[sub_resource type="StandardMaterial3D" id="screen"]
albedo_color = Color(0, 0, 0, 1)
emission_enabled = true

[sub_resource type="StandardMaterial3D" id="detailed"]
albedo_color = Color(0.05, 0.05, 0.05, 1)
detail_enabled = true

[sub_resource type="StandardMaterial3D" id="painted_mix"]
albedo_color = Color(0.5, 0.5, 0.5, 1)
metallic = 0.5
metallic_texture = ExtResource("1")

[sub_resource type="StandardMaterial3D" id="soot"]
albedo_color = Color(0.05, 0.05, 0.05, 1)

[sub_resource type="StandardMaterial3D" id="dark_wood"]
albedo_color = Color(0.05, 0.05, 0.05, 1)
albedo_texture = ExtResource("1")

[sub_resource type="StandardMaterial3D" id="black_metal"]
albedo_color = Color(0.2, 0.2, 0.2, 1)
metallic = 1.0

[sub_resource type="StandardMaterial3D" id="steel"]
albedo_color = Color(0.77, 0.78, 0.78, 1)
metallic = 1.0

[sub_resource type="StandardMaterial3D" id="plain"]

[sub_resource type="StandardMaterial3D" id="concrete"]
resource_name = "concrete"
albedo_color = Color(0.55, 0.55, 0.53, 1)
roughness = 0.9

[node name="Shelf" type="Node3D"]
""",
        encoding="utf-8",
    )
    issues = AssetValidator._material_issues(scene, "res://shelf.tscn")
    assert [issue.kind for issue in issues] == ["material_range"], issues
    named = {part.split(":")[0] for part in issues[0].detail.split(" | ")}
    assert named == {"hot", "half_metal", "orm_hot", "soot", "black_metal", "plain"}, issues[0].detail
    assert "orm_hot: albedo_color above 1 (1e+20)" in issues[0].detail, "a +exponent float still parses"

    resource = tmp_path / "chalk.tres"
    resource.write_text(
        '[gd_resource type="StandardMaterial3D" format=3]\n\n[resource]\nresource_name = "chalk"\n'
        "albedo_color = Color(1, 1, 1, 1)\n",
        encoding="utf-8",
    )
    issues = AssetValidator._material_issues(resource, "res://chalk.tres")
    assert len(issues) == 1 and issues[0].detail.startswith("chalk: albedo luminance 1.000"), issues


def test_unused_assets_are_matched_by_exact_path_or_uid(tmp_path: Path) -> None:
    # No engine: Godot's dependency list is empty here, so only names in files count.
    from aaa_platform.validate import AssetValidator

    project = tmp_path / "game"
    project.mkdir()
    for name, uid in (("a.png", "uid://tree12"), ("b.png", "uid://bark"), ("c.png", ""), ("d.png", ""), ("e.csv", "")):
        (project / name).write_bytes(b"x")
        importer = "csv_translation" if name.endswith(".csv") else "texture"
        (project / f"{name}.import").write_text(
            f'[remap]\n\nimporter="{importer}"\n'
            + (f'uid="{uid}"\n' if uid else "")
            + f'\n[deps]\n\nsource_file="res://{name}"\n',
            encoding="utf-8",
        )
    (project / "old.txt").write_text("res://a.png.bak uid://tree123", encoding="utf-8")  # near misses only
    (project / "Main.cs").write_text('GD.Load("res://c.png"); // uid://bark', encoding="utf-8")
    files = list(project.iterdir())
    issues = AssetValidator._unused_issues(project, files, used={"res://d.png"})
    assert {issue.path for issue in issues} == {"res://a.png"}, issues


def test_has_lods_reads_the_switch_the_default_and_per_mesh_overrides() -> None:
    from aaa_platform.validate import AssetValidator

    scene = '[remap]\n\nimporter="scene"\n'
    assert AssetValidator.has_lods(scene)  # no switch: Godot's default is on
    assert AssetValidator.has_lods(scene + "meshes/generate_lods=true\n")
    assert not AssetValidator.has_lods(scene + "meshes/generate_lods=false\n")
    assert AssetValidator.has_lods(
        scene + 'meshes/generate_lods=false\n_subresources={"meshes": {"Body": {"generate/lods": 1}}}\n'
    )
    assert AssetValidator.has_lods('importer="wavefront_obj"\ngenerate_lods=true\n')
    assert not AssetValidator.has_lods('importer="texture"\n')


def test_a_folder_set_on_a_node_uses_the_files_in_it(tmp_path: Path) -> None:
    from aaa_platform.validate import AssetValidator

    for name in ("people/ada/skin.png", "people/ada/old/skin.png", "people/bo/skin.png"):
        source = tmp_path / name
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_bytes(b"x")
        source.with_name("skin.png.import").write_text('[remap]\n\nimporter="texture"\n', encoding="utf-8")
    scene = '[node name="Ada" type="Node3D"]\nfolder = "res://people/ada"\nnote = "res://people/nobody"\n'
    (tmp_path / "town.tscn").write_text(scene, encoding="utf-8")
    files = [path for path in tmp_path.rglob("*") if path.is_file()]
    issues = AssetValidator._unused_issues(tmp_path, files, used=set())
    assert {issue.path for issue in issues} == {"res://people/ada/old/skin.png", "res://people/bo/skin.png"}
