"""Asset audit tests: each fault seeded once is found once, clean project gives none, computed paths are unsure,
10,000-file cold/warm speed limits hold, and the repository's pool yields a real savings report."""

from __future__ import annotations

import json
import math
import struct
import time
from pathlib import Path
from typing import Any

import pytest
from mcp import Client
from PIL import Image

from aaa_platform import cli, mcp_server
from aaa_platform.audit import AssetAuditor
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform


def _make_png(path: Path, size: tuple[int, int] = (64, 64), color: tuple[int, int, int] = (120, 80, 40)) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    Image.new("RGB", size, color).save(path)


def _make_tex_import(
    path: Path,
    res_source: str,
    *,
    compress_mode: int = 2,
    mipmaps: bool = True,
    size_limit: int = 0,
    uid: str = "",
) -> None:
    uid_line = f'uid="{uid}"\n' if uid else ""
    path.with_name(path.name + ".import").write_text(
        f'[remap]\n\nimporter="texture"\ntype="CompressedTexture2D"\n{uid_line}\n'
        f'[deps]\n\nsource_file="{res_source}"\n\n'
        f"[params]\n\ncompress/mode={compress_mode}\nmipmaps/generate={'true' if mipmaps else 'false'}\n"
        f"process/size_limit={size_limit}\n",
        encoding="utf-8",
    )


def _make_glb(path: Path, *, num_materials: int = 1, node_names: list[str] | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    names = node_names or ["Body"]
    doc = {
        "asset": {"version": "2.0"},
        "materials": [{"name": f"mat_{i}"} for i in range(num_materials)],
        "meshes": [
            {
                "name": names[0],
                "primitives": [{"attributes": {}, "material": i} for i in range(num_materials)],
            }
        ],
        "nodes": [{"name": name, "mesh": 0} for name in names],
    }
    raw = json.dumps(doc, separators=(",", ":")).encode("utf-8")
    raw += b" " * (-len(raw) % 4)
    header = struct.pack("<4sII", b"glTF", 2, 12 + 8 + len(raw))
    chunk = struct.pack("<II", len(raw), 0x4E4F534A) + raw
    path.write_bytes(header + chunk)


def _make_mesh_import(
    path: Path,
    res_source: str,
    *,
    importer: str = "scene",
    generate_lods: bool = True,
    subresources: str = "{}",
) -> None:
    key = "meshes/generate_lods" if importer == "scene" else "generate_lods"
    path.with_name(path.name + ".import").write_text(
        f'[remap]\n\nimporter="{importer}"\ntype="PackedScene"\n\n'
        f'[deps]\n\nsource_file="{res_source}"\n\n'
        f"[params]\n\n{key}={'true' if generate_lods else 'false'}\n_subresources={subresources}\n",
        encoding="utf-8",
    )


def _clean_project(root: Path) -> Path:
    """Builds a minimal clean Godot project with zero audit findings."""
    project = root / "clean_game"
    project.mkdir(parents=True)
    (project / "project.godot").write_text(
        'config_version=5\n\n[application]\n\nrun/main_scene="res://main.tscn"\n\n'
        "[display]\n\nwindow/size/viewport_width=1280\nwindow/size/viewport_height=720\n",
        encoding="utf-8",
    )
    _make_png(project / "textures" / "wall.png", (64, 64), (100, 110, 120))
    _make_tex_import(project / "textures" / "wall.png", "res://textures/wall.png", uid="uid://wall001")
    _make_glb(project / "models" / "crate.glb", num_materials=2)
    _make_mesh_import(project / "models" / "crate.glb", "res://models/crate.glb")
    (project / "scripts").mkdir(parents=True)
    (project / "scripts" / "mover.gd").write_text(
        "extends Node3D\n\nvar speed := 1.0\n\nfunc _process(delta: float) -> void:\n\tposition.x += speed * delta\n",
        encoding="utf-8",
    )
    (project / "main.tscn").write_text(
        "[gd_scene format=3]\n\n"
        '[ext_resource type="Script" path="res://scripts/mover.gd" id="1"]\n'
        '[ext_resource type="PackedScene" path="res://models/crate.glb" id="2"]\n'
        '[ext_resource type="Texture2D" path="res://textures/wall.png" id="3"]\n\n'
        '[sub_resource type="QuadMesh" id="QuadMesh_1"]\n'
        "size = Vector2(2, 2)\n\n"
        '[sub_resource type="StandardMaterial3D" id="Mat_1"]\n'
        'albedo_texture = ExtResource("3")\n\n'
        '[node name="Root" type="Node3D"]\n'
        'script = ExtResource("1")\n\n'
        '[node name="Crate" parent="." instance=ExtResource("2")]\n\n'
        '[node name="Wall" type="MeshInstance3D" parent="."]\n'
        'mesh = SubResource("QuadMesh_1")\n'
        'material_override = SubResource("Mat_1")\n',
        encoding="utf-8",
    )
    return project


def _audit(project: Path, tmp_path: Path, **kwargs: Any) -> dict[str, Any]:
    settings = Settings(
        root=project.parent, project=project, artifacts=tmp_path / "artifacts", godot=None, blender=None, display="xvfb"
    )
    return AssetAuditor(settings).audit(**kwargs)


# --- Clean project and each fault seeded once --------------------------------------------------------------


def test_clean_project_gives_no_findings(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    result = _audit(project, tmp_path)
    assert result["ok"] is True
    assert result["findings"] == []
    assert result["unsure"] == []
    assert result["disk_savings_bytes"] == 0
    assert result["vram_savings_bytes"] == 0
    assert result["total_savings_bytes"] == 0
    assert result["unsure_bytes"] == 0


def test_unused_asset_seeded_once_is_found_once(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    spare = project / "textures" / "spare.png"
    _make_png(spare, (64, 64), (10, 200, 30))
    _make_tex_import(spare, "res://textures/spare.png")
    expected_disk = spare.stat().st_size
    expected_vram = (64 * 64 * 1) * 4 // 3  # VRAM compressed + mipmaps

    result = _audit(project, tmp_path)
    assert len(result["findings"]) == 1
    f = result["findings"][0]
    assert f["kind"] == "unused"
    assert f["path"] == "res://textures/spare.png"
    assert f["size_bytes"] == expected_disk
    assert f["savings_bytes"] == expected_disk
    assert f["vram_savings_bytes"] == expected_vram
    assert "Delete" in f["fix"]
    assert result["disk_savings_bytes"] == expected_disk


def test_duplicate_file_seeded_once_is_found_once(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    wall = project / "textures" / "wall.png"
    copy = project / "textures" / "wall_copy.png"
    copy.write_bytes(wall.read_bytes())
    _make_tex_import(copy, "res://textures/wall_copy.png")
    # Reference the copy too so it is used (only duplicate fires, not unused).
    main = project / "main.tscn"
    main.write_text(
        main.read_text(encoding="utf-8")
        + '\n[ext_resource type="Texture2D" path="res://textures/wall_copy.png" id="99"]\n',
        encoding="utf-8",
    )

    result = _audit(project, tmp_path)
    assert len(result["findings"]) == 1
    f = result["findings"][0]
    assert f["kind"] == "duplicate"
    assert f["path"] == "res://textures/wall_copy.png"
    assert f["size_bytes"] == wall.stat().st_size
    assert f["savings_bytes"] == wall.stat().st_size
    assert "res://textures/wall.png" in f["fix"]
    assert result["disk_savings_bytes"] == wall.stat().st_size


def test_duplicate_lfs_pointers_match_by_oid_and_use_real_size(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    oid = "a" * 64
    pointer = f"version https://git-lfs.github.com/spec/v1\noid sha256:{oid}\nsize 5000000\n"
    a = project / "audio" / "a.wav"
    b = project / "audio" / "b.wav"
    a.parent.mkdir(parents=True)
    a.write_text(pointer, encoding="utf-8")
    b.write_text(pointer, encoding="utf-8")
    (project / "scripts" / "mover.gd").write_text(
        'extends Node3D\nconst A := "res://audio/a.wav"\nconst B := "res://audio/b.wav"\n',
        encoding="utf-8",
    )
    result = _audit(project, tmp_path)
    dups = [f for f in result["findings"] if f["kind"] == "duplicate"]
    assert len(dups) == 1
    assert dups[0]["path"] == "res://audio/b.wav"
    assert dups[0]["size_bytes"] == 5_000_000
    assert dups[0]["savings_bytes"] == 5_000_000


def test_oversized_texture_ui_decal_size_limit_and_global_budget(tmp_path: Path) -> None:
    # 1. UI TextureRect: 1024x1024 shown on a 32x32 icon (2x HiDPI -> 64x64 target).
    project = _clean_project(tmp_path)
    icon = project / "textures" / "icon.png"
    _make_png(icon, (1024, 1024), (20, 40, 200))
    _make_tex_import(icon, "res://textures/icon.png")
    (project / "hud.tscn").write_text(
        "[gd_scene format=3]\n\n"
        '[ext_resource type="Texture2D" path="res://textures/icon.png" id="1"]\n\n'
        '[node name="HUD" type="Control"]\n\n'
        '[node name="Icon" type="TextureRect" parent="."]\n'
        "offset_left = 10.0\noffset_top = 10.0\noffset_right = 42.0\noffset_bottom = 42.0\n"
        'texture = ExtResource("1")\n',
        encoding="utf-8",
    )
    res = _audit(project, tmp_path)
    assert len(res["findings"]) == 1
    f = res["findings"][0]
    assert f["kind"] == "oversized_texture"
    assert f["path"] == "res://textures/icon.png"
    assert "64x64" in f["fix"]
    assert f["vram_savings_bytes"] > 0

    # If the same texture is ALSO used on a large unconstrained surface (script), it is NOT flagged as UI-oversized.
    (project / "scripts" / "bg.gd").write_text(
        'extends Node\nconst FULL := "res://textures/icon.png"\n', encoding="utf-8"
    )
    res_unbounded = _audit(project, tmp_path)
    assert [x for x in res_unbounded["findings"] if x["kind"] == "oversized_texture"] == []

    # 2. Small 3D Decal: 1024x1024 on a 0.1m x 0.1m decal (at 2048 px/m -> ~205 px -> target 256x256).
    p2 = _clean_project(tmp_path / "decal_case")
    sticker = p2 / "textures" / "sticker.png"
    _make_png(sticker, (1024, 1024), (200, 100, 20))
    _make_tex_import(sticker, "res://textures/sticker.png")
    (p2 / "decal.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Texture2D" path="res://textures/sticker.png" id="1"]\n\n'
        '[node name="S" type="Decal"]\nsize = Vector3(0.1, 0.2, 0.1)\ntexture_albedo = ExtResource("1")\n',
        encoding="utf-8",
    )
    res2 = _audit(p2, tmp_path / "decal_case")
    assert [(x["kind"], x["path"]) for x in res2["findings"]] == [("oversized_texture", "res://textures/sticker.png")]

    # 3. Source larger than import process/size_limit.
    p3 = _clean_project(tmp_path / "limit_case")
    _make_tex_import(p3 / "textures" / "wall.png", "res://textures/wall.png", size_limit=32)
    res3 = _audit(p3, tmp_path / "limit_case")
    assert [(x["kind"], x["path"]) for x in res3["findings"]] == [("oversized_texture", "res://textures/wall.png")]
    assert "process/size_limit=32" in res3["findings"][0]["detail"]

    # 4. Texture exceeding max_texture budget.
    p4 = _clean_project(tmp_path / "max_case")
    huge = p4 / "textures" / "wall.png"
    _make_png(huge, (512, 512), (40, 50, 60))
    _make_tex_import(huge, "res://textures/wall.png")
    res4 = _audit(p4, tmp_path / "max_case", max_texture=256)
    assert [(x["kind"], x["path"]) for x in res4["findings"]] == [("oversized_texture", "res://textures/wall.png")]

    # 5. Scaled-down Sprite2D: 1024x1024 at scale (0.05, 0.05) shows at most ~102 px (2x HiDPI).
    p5 = _clean_project(tmp_path / "sprite_case")
    badge = p5 / "textures" / "badge.png"
    _make_png(badge, (1024, 1024), (10, 200, 150))
    _make_tex_import(badge, "res://textures/badge.png")
    (p5 / "ui.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Texture2D" path="res://textures/badge.png" id="1"]\n\n'
        '[node name="B" type="Sprite2D"]\nscale = Vector2(0.05, 0.05)\ntexture = ExtResource("1")\n',
        encoding="utf-8",
    )
    res5 = _audit(p5, tmp_path / "sprite_case")
    assert [(x["kind"], x["path"]) for x in res5["findings"]] == [("oversized_texture", "res://textures/badge.png")]


def test_missing_mipmaps_and_uncompressed_texture_seeded_once(tmp_path: Path) -> None:
    # Missing mipmaps only.
    p1 = _clean_project(tmp_path / "nomip")
    _make_tex_import(p1 / "textures" / "wall.png", "res://textures/wall.png", compress_mode=2, mipmaps=False)
    r1 = _audit(p1, tmp_path / "nomip")
    assert [(f["kind"], f["path"]) for f in r1["findings"]] == [("missing_mipmaps", "res://textures/wall.png")]
    assert "mipmaps/generate=true" in r1["findings"][0]["fix"]

    # Missing VRAM compression only (hand-computed VRAM saving for 64x64 with mipmaps: (4 - 1) * 4096 * 4 // 3 = 16384).
    p2 = _clean_project(tmp_path / "raw")
    _make_tex_import(p2 / "textures" / "wall.png", "res://textures/wall.png", compress_mode=0, mipmaps=True)
    r2 = _audit(p2, tmp_path / "raw")
    assert [(f["kind"], f["path"]) for f in r2["findings"]] == [("uncompressed_texture", "res://textures/wall.png")]
    expected_vram_saving = (64 * 64 * 4 * 4 // 3) - (64 * 64 * 1 * 4 // 3)
    assert r2["findings"][0]["vram_savings_bytes"] == expected_vram_saving
    assert r2["vram_savings_bytes"] == expected_vram_saving
    assert "compress/mode=2" in r2["findings"][0]["fix"]

    # Tiny 8x8 constant lookup texture is NOT flagged for mipmaps/compression.
    p3 = _clean_project(tmp_path / "tiny")
    _make_png(p3 / "textures" / "wall.png", (8, 8), (128, 128, 255))
    _make_tex_import(p3 / "textures" / "wall.png", "res://textures/wall.png", compress_mode=0, mipmaps=False)
    assert _audit(p3, tmp_path / "tiny")["findings"] == []


def test_mesh_without_lod_seeded_once_is_found_once(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    _make_mesh_import(project / "models" / "crate.glb", "res://models/crate.glb", generate_lods=False)
    result = _audit(project, tmp_path)
    assert len(result["findings"]) == 1
    f = result["findings"][0]
    assert f["kind"] == "no_lods"
    assert f["path"] == "res://models/crate.glb"
    assert f["size_bytes"] == (project / "models" / "crate.glb").stat().st_size
    assert "meshes/generate_lods=true" in f["fix"]

    # A .glb bringing its own _mid and _far meshes is NOT reported.
    _make_glb(project / "models" / "crate.glb", num_materials=1, node_names=["rock", "rock_mid", "rock_far"])
    assert _audit(project, tmp_path)["findings"] == []


def test_too_many_materials_seeded_once_is_found_once(tmp_path: Path) -> None:
    # 1. .glb with 9 materials (over default budget 8).
    p1 = _clean_project(tmp_path / "glb_mats")
    _make_glb(p1 / "models" / "crate.glb", num_materials=9)
    r1 = _audit(p1, tmp_path / "glb_mats")
    assert len(r1["findings"]) == 1
    f = r1["findings"][0]
    assert f["kind"] == "too_many_materials"
    assert f["path"] == "res://models/crate.glb"
    assert "9 materials" in f["detail"]
    assert "at most 8 materials" in f["fix"]

    # 2. .obj with 9 unique usemtl directives.
    p2 = _clean_project(tmp_path / "obj_mats")
    obj = p2 / "models" / "prop.obj"
    obj.write_text("\n".join(f"usemtl m{i}" for i in range(9)) + "\nv 0 0 0\n", encoding="utf-8")
    _make_mesh_import(obj, "res://models/prop.obj", importer="wavefront_obj", generate_lods=True)
    (p2 / "scripts" / "mover.gd").write_text('extends Node3D\nconst P := "res://models/prop.obj"\n', encoding="utf-8")
    r2 = _audit(p2, tmp_path / "obj_mats")
    assert [(x["kind"], x["path"]) for x in r2["findings"]] == [("too_many_materials", "res://models/prop.obj")]

    # 3. Scene node with 9 surface_material_override slots.
    p3 = _clean_project(tmp_path / "tscn_mats")
    overrides = "\n".join(f'surface_material_override/{i} = SubResource("Mat_1")' for i in range(9))
    (p3 / "main.tscn").write_text(
        (p3 / "main.tscn").read_text(encoding="utf-8") + f"\n{overrides}\n",
        encoding="utf-8",
    )
    r3 = _audit(p3, tmp_path / "tscn_mats")
    assert [(x["kind"], x["path"]) for x in r3["findings"]] == [("too_many_materials", "res://main.tscn")]


def test_empty_process_seeded_once_is_found_once(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    idle = project / "scripts" / "idle.gd"
    idle.write_text(
        "extends Node\n\n"
        "# func _process(_delta: float) -> void:\n# \tpass\n\n"
        'const DOC := """\nfunc _process(_delta):\n\tpass\n"""\n\n'
        "func _process(_delta: float) -> void:\n\t# nothing here\n\tpass\n",
        encoding="utf-8",
    )
    result = _audit(project, tmp_path)
    assert len(result["findings"]) == 1
    f = result["findings"][0]
    assert f["kind"] == "empty_process"
    assert f["path"] == "res://scripts/idle.gd"
    assert f["size_bytes"] == idle.stat().st_size
    assert "_process (line 11)" in f["detail"]
    assert "Delete the empty _process" in f["fix"]

    # Also catches _physics_process with bare return, single-line `: pass`, multiline signature, inner class and C#.
    idle.write_text(
        "extends Node\n\n"
        "func _physics_process(\n\t_delta: float,\n) -> void:\n\treturn\n\n"
        "class Inner:\n\textends Node\n\tfunc _process(_d: float) -> void: pass\n",
        encoding="utf-8",
    )
    (project / "scripts" / "IdleCs.cs").write_text(
        "using Godot;\npublic partial class IdleCs : Node {\n"
        "    public override void _Process(double delta) {\n        /* empty */\n    }\n}\n",
        encoding="utf-8",
    )
    r2 = _audit(project, tmp_path)
    procs = [(x["path"], x["detail"]) for x in r2["findings"] if x["kind"] == "empty_process"]
    assert len(procs) == 3, procs


# --- Computed paths: always unsure, never unused -----------------------------------------------------------


@pytest.mark.parametrize(
    ("filename", "script_body"),
    [
        ("loader.gd", 'extends Node\nfunc f(id: String) -> Resource:\n\treturn load("res://cards/card_%s.png" % id)\n'),
        (
            "loader.gd",
            'extends Node\nfunc f(id: String) -> Resource:\n\treturn load("res://cards/card_" + id + ".png")\n',
        ),
        (
            "loader.gd",
            "extends Node\nfunc f(id: String) -> Resource:\n"
            '\treturn load("res://cards/card_{id}.png".format({"id": id}))\n',
        ),
        (
            "loader.gd",
            'extends Node\nconst DIR := "res://cards"\n'
            "func f(n: String) -> Resource:\n\treturn load(DIR.path_join(n))\n",
        ),
        (
            "loader.gd",
            'extends Node\nconst PREFIX := "res://cards/card_"\n'
            'func f(n: String) -> Resource:\n\treturn load(PREFIX + n + ".png")\n',
        ),
        ("loader.gd", 'extends Node\nfunc f() -> void:\n\tvar d := DirAccess.open("res://cards")\n\tprint(d)\n'),
        (
            "Loader.cs",
            "using Godot;\npublic class Loader {\n"
            '  public object F(string id) => GD.Load($"res://cards/card_{id}.png");\n}\n',
        ),
    ],
    ids=["percent", "concat", "format", "path_join_const", "const_concat", "dir_access", "csharp_interp"],
)
def test_computed_path_asset_is_unsure_never_unused(tmp_path: Path, filename: str, script_body: str) -> None:
    project = _clean_project(tmp_path)
    card = project / "cards" / "card_07.png"
    _make_png(card, (64, 64), (180, 90, 60))
    _make_tex_import(card, "res://cards/card_07.png")
    (project / "scripts" / filename).write_text(script_body, encoding="utf-8")

    result = _audit(project, tmp_path)
    assert [f for f in result["findings"] if f["kind"] == "unused"] == []
    assert len(result["unsure"]) == 1
    u = result["unsure"][0]
    assert u["kind"] == "unsure"
    assert u["severity"] == "info"
    assert u["path"] == "res://cards/card_07.png"
    assert u["size_bytes"] == card.stat().st_size
    assert u["savings_bytes"] == 0
    assert result["disk_savings_bytes"] == 0
    assert result["unsure_bytes"] == card.stat().st_size


# --- Edge cases, cache invalidation, isolation, CLI and MCP ------------------------------------------------


def test_edge_cases_empty_project_corrupt_files_and_bad_args(tmp_path: Path) -> None:
    empty = tmp_path / "empty"
    empty.mkdir()
    (empty / "project.godot").write_text("config_version=5\n", encoding="utf-8")
    # 0-byte files and corrupt binary files must never crash and 0-byte files are not flagged as duplicates.
    (empty / "zero_a.txt").write_bytes(b"")
    (empty / "zero_b.txt").write_bytes(b"")
    (empty / "bad.png").write_bytes(b"not a png at all")
    (empty / "bad.glb").write_bytes(b"glTF\x02\x00\x00\x00broken")
    (empty / "weird.tscn").write_text(
        '[gd_scene format=3]\n[node name="W" type="TextureRect"]\noffset_right = nan\noffset_bottom = inf\n',
        encoding="utf-8",
    )
    (empty / "ref.gd").write_text('extends Node\nconst X := ["res://bad.png", "res://bad.glb"]\n', encoding="utf-8")

    result = _audit(empty, tmp_path)
    assert result["findings"] == []

    # Invalid arguments raise AaaError cleanly.
    settings = Settings(
        root=tmp_path, project=empty, artifacts=tmp_path / "art", godot=None, blender=None, display="xvfb"
    )
    auditor = AssetAuditor(settings)
    for bad_kwargs in (
        {"max_texture": 0},
        {"max_materials": 0},
        {"max_texels_per_meter": 0.0},
        {"max_texels_per_meter": math.nan},
        {"max_texels_per_meter": math.inf},
        {"under": ["/etc"]},
        {"under": ["res://../.."]},
        {"under": ["res://does_not_exist"]},
    ):
        with pytest.raises(AaaError):
            auditor.audit(**bad_kwargs)


def test_cache_invalidation_and_corrupt_cache_recovery(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    spare = project / "textures" / "spare.png"
    _make_png(spare, (64, 64), (77, 88, 99))
    _make_tex_import(spare, "res://textures/spare.png")
    cache_file = tmp_path / "audit_cache.json"

    r1 = _audit(project, tmp_path, cache_path=cache_file)
    assert r1["scanned"]["cache_used"] is False
    assert [f["path"] for f in r1["findings"]] == ["res://textures/spare.png"]

    # Warm run uses cache for every file.
    r2 = _audit(project, tmp_path, cache_path=cache_file)
    assert r2["scanned"]["cache_used"] is True
    assert r2["scanned"]["cache_hits"] == r2["scanned"]["files"]
    assert [f["path"] for f in r2["findings"]] == ["res://textures/spare.png"]

    # Adding a reference in an existing script invalidates that file and clears the unused finding.
    mover = project / "scripts" / "mover.gd"
    mover.write_text(
        mover.read_text(encoding="utf-8") + '\nconst USED := "res://textures/spare.png"\n',
        encoding="utf-8",
    )
    r3 = _audit(project, tmp_path, cache_path=cache_file)
    assert r3["findings"] == []

    # Corrupt cache is recovered without error.
    cache_file.write_text("{corrupt json", encoding="utf-8")
    r4 = _audit(project, tmp_path, cache_path=cache_file)
    assert r4["findings"] == []
    assert r4["scanned"]["cache_used"] is False


def test_subfolder_scoping_keeps_project_wide_references(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    # Narrowing to res://textures still sees main.tscn referencing res://textures/wall.png.
    r = _audit(project, tmp_path, under=["res://textures"])
    assert r["findings"] == []


def test_cli_and_mcp_audit(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]) -> None:
    project = _clean_project(tmp_path)
    spare = project / "textures" / "spare.png"
    _make_png(spare, (64, 64), (9, 8, 7))
    _make_tex_import(spare, "res://textures/spare.png")
    monkeypatch.setenv("AAA_PROJECT", str(project))

    assert cli.main(["audit"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["counts"] == {"unused": 1}
    assert cli.main(["audit", "--strict"]) == 1
    capsys.readouterr()


@pytest.mark.anyio
async def test_mcp_audit_assets_tool(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    project = _clean_project(tmp_path)
    monkeypatch.setenv("AAA_PROJECT", str(project))
    async with Client(mcp_server.server) as client:
        res = await client.call_tool("audit_assets", {})
    assert not res.is_error
    data = json.loads(res.content[0].text)
    assert data["ok"] is True
    assert data["findings"] == []


# --- 10,000-file performance budget (20 s cold, 3 s cached; 2x margin for slow CI machines) ----------------


def test_ten_thousand_files_cold_and_cached_limits(tmp_path: Path) -> None:
    project = tmp_path / "scale_game"
    project.mkdir()
    (project / "project.godot").write_text("config_version=5\n", encoding="utf-8")

    # Build 10,000 realistic files across 20 folders: 2,500 PNGs + 2,500 .imports + 2,500 .gd scripts + 2,499 .tscn.
    # Reuse one tiny valid PNG header with unique trailing bytes so each file is fast to create and unique.
    base_png = tmp_path / "_template.png"
    _make_png(base_png, (64, 64), (50, 100, 150))
    png_bytes = base_png.read_bytes()

    file_count = 1  # project.godot
    for folder_i in range(20):
        sub = project / f"zone_{folder_i:02d}"
        sub.mkdir()
        for item_i in range(125):
            stem = f"asset_{folder_i:02d}_{item_i:03d}"
            png_path = sub / f"{stem}.png"
            # Unique trailing comment bytes give distinct sizes/hashes without encoding 2,500 images via Pillow.
            png_path.write_bytes(png_bytes + f"{folder_i}:{item_i}".encode("ascii"))
            (sub / f"{stem}.png.import").write_text(
                f'[remap]\nimporter="texture"\n[deps]\nsource_file="res://zone_{folder_i:02d}/{stem}.png"\n'
                "[params]\ncompress/mode=2\nmipmaps/generate=true\n",
                encoding="utf-8",
            )
            (sub / f"{stem}.gd").write_text(
                f'extends Node\nconst TEX := "res://zone_{folder_i:02d}/{stem}.png"\nfunc _ready() -> void:\n\tpass\n',
                encoding="utf-8",
            )
            file_count += 3
            if file_count < 10_000:
                (sub / f"{stem}.tscn").write_text(
                    "[gd_scene format=3]\n"
                    f'[ext_resource type="Script" path="res://zone_{folder_i:02d}/{stem}.gd" id="1"]\n'
                    '[node name="N" type="Node"]\nscript = ExtResource("1")\n',
                    encoding="utf-8",
                )
                file_count += 1
    assert file_count == 10_000

    cache_file = tmp_path / "scale_cache.json"
    t0 = time.perf_counter()
    cold = _audit(project, tmp_path, cache_path=cache_file)
    cold_s = time.perf_counter() - t0

    t1 = time.perf_counter()
    warm = _audit(project, tmp_path, cache_path=cache_file)
    warm_s = time.perf_counter() - t1

    print(
        f"\nAUDIT 10K BENCHMARK: files={cold['scanned']['files']} "
        f"cold={cold_s:.3f}s (cpu={cold['cpu_ms']:.1f}ms) "
        f"warm={warm_s:.3f}s (cpu={warm['cpu_ms']:.1f}ms, hits={warm['scanned']['cache_hits']}) "
        f"mem={warm['memory_bytes'] / (1024 * 1024):.1f}MB"
    )

    assert cold["scanned"]["files"] == 10_000
    assert cold["findings"] == []
    assert warm["findings"] == []
    assert warm["scanned"]["cache_used"] is True
    assert warm["scanned"]["cache_hits"] == 10_000
    # Target: 20 s cold, 3 s warm (test allows 2x for slow machines per shared rules).
    assert cold_s < 40.0, f"cold 10k audit took {cold_s:.2f}s (limit 20s, test cap 40s)"
    assert warm_s < 6.0, f"warm 10k audit took {warm_s:.2f}s (limit 3s, test cap 6s)"


# --- Proof: repository pool report -------------------------------------------------------------------------


def test_repository_pool_audit_report(settings: Settings) -> None:
    platform = Platform(settings)
    full = platform.audit()
    full_cached = platform.audit()
    pool_only = platform.audit(under=["res://slices/pool"])

    assert full["findings"] == full_cached["findings"], "audit must be deterministic across cold and cached runs"
    assert full["unsure"] == full_cached["unsure"]
    assert full["disk_savings_bytes"] == full_cached["disk_savings_bytes"]
    assert full["vram_savings_bytes"] == full_cached["vram_savings_bytes"]
    assert full_cached["scanned"]["cache_used"] is True
    assert full["total_savings_bytes"] > 0

    print("\n=== POOL REPOSITORY AUDIT PROOF ===")
    print(
        json.dumps(
            {
                "whole_project": {
                    "scanned": full["scanned"],
                    "counts": full["counts"],
                    "disk_savings_bytes": full["disk_savings_bytes"],
                    "vram_savings_bytes": full["vram_savings_bytes"],
                    "total_savings_bytes": full["total_savings_bytes"],
                    "unsure_bytes": full["unsure_bytes"],
                    "elapsed_ms_cold": full["elapsed_ms"],
                    "elapsed_ms_warm": full_cached["elapsed_ms"],
                    "cpu_ms_cold": full["cpu_ms"],
                    "memory_bytes": full["memory_bytes"],
                    "top_findings": full["findings"][:15],
                    "unsure_sample": full["unsure"][:10],
                },
                "slices_pool_only": {
                    "counts": pool_only["counts"],
                    "disk_savings_bytes": pool_only["disk_savings_bytes"],
                    "vram_savings_bytes": pool_only["vram_savings_bytes"],
                    "total_savings_bytes": pool_only["total_savings_bytes"],
                    "findings": pool_only["findings"],
                    "unsure": pool_only["unsure"],
                },
            },
            indent=2,
        )
    )
