"""Asset audit tests: each fault seeded once is found once, clean project gives none, computed paths are unsure,
10,000-file cold/warm speed limits hold, and the repository's pool yields a real savings report."""

from __future__ import annotations

import json
import math
import struct
import threading
import time
import zlib
from pathlib import Path
from typing import Any

import pytest
from mcp import Client
from PIL import Image

from aaa_platform import audit as audit_mod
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


@pytest.mark.parametrize(
    ("source", "line"),
    [
        ("project.godot", 'config/icon="res://art/my icon.png"'),
        ("main.tscn", 'texture_path = "res://art/my icon.png"'),
        ("paths.cfg", "icon='res://art/my icon.png'"),
    ],
)
def test_quoted_paths_with_spaces_stay_in_use(tmp_path: Path, source: str, line: str) -> None:
    project = _clean_project(tmp_path)
    icon = project / "art" / "my icon.png"
    _make_png(icon)
    _make_tex_import(icon, "res://art/my icon.png")
    with (project / source).open("a", encoding="utf-8") as stream:
        stream.write(f"\n{line}\n")
    result = _audit(project, tmp_path)
    assert not [f for f in result["findings"] if f["kind"] == "unused" and f["path"] == "res://art/my icon.png"]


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


def test_lfs_pointer_requires_exact_version_line(tmp_path: Path) -> None:
    pointer = tmp_path / "unsupported.wav"
    pointer.write_bytes(b"version https://git-lfs.github.com/spec/v10\noid sha256:" + b"a" * 64 + b"\nsize 5000000\n")
    size = pointer.stat().st_size
    assert audit_mod._scan_lfs(pointer, size) == (size, None)


def test_duplicate_lfs_pointers_match_by_oid_and_use_real_size(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    oid = "a" * 64
    pointer = f"version https://git-lfs.github.com/spec/v1\noid sha256:{oid}\nsize 5000000\n"
    a = project / "audio" / "a.wav"
    b = project / "audio" / "b.wav"
    a.parent.mkdir(parents=True)
    a.write_bytes(pointer.encode("ascii"))
    b.write_bytes(pointer.replace("\n", "\r\n").encode("ascii"))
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
    # 1a. UI TextureRect with default expand_mode=0 (EXPAND_KEEP_SIZE) is NOT bounded by offsets.
    project = _clean_project(tmp_path)
    icon = project / "textures" / "icon.png"
    _make_png(icon, (1024, 1024), (20, 40, 200))
    _make_tex_import(icon, "res://textures/icon.png")
    hud = project / "hud.tscn"
    hud.write_text(
        "[gd_scene format=3]\n\n"
        '[ext_resource type="Texture2D" path="res://textures/icon.png" id="1"]\n\n'
        '[node name="HUD" type="Control"]\n\n'
        '[node name="Icon" type="TextureRect" parent="."]\n'
        "offset_left = 10.0\noffset_top = 10.0\noffset_right = 42.0\noffset_bottom = 42.0\n"
        'texture = ExtResource("1")\n',
        encoding="utf-8",
    )
    assert _audit(project, tmp_path)["findings"] == []

    # 1b. UI TextureRect with expand_mode=1 (EXPAND_IGNORE_SIZE) IS bounded (32x32 * 2x HiDPI -> 64x64).
    hud.write_text(hud.read_text(encoding="utf-8") + "expand_mode = 1\n", encoding="utf-8")
    res = _audit(project, tmp_path)
    assert len(res["findings"]) == 1
    f = res["findings"][0]
    assert f["kind"] == "oversized_texture"
    assert f["path"] == "res://textures/icon.png"
    assert "64x64" in f["fix"]
    assert f["vram_savings_bytes"] > 0

    # 1c. Anchored inset TextureRect: anchor 0..1 with offset_left=590, offset_right=-590 -> 100px wide on 1280px.
    hud.write_text(
        "[gd_scene format=3]\n\n"
        '[ext_resource type="Texture2D" path="res://textures/icon.png" id="1"]\n\n'
        '[node name="HUD" type="Control"]\n\n'
        '[node name="Icon" type="TextureRect" parent="."]\n'
        "anchor_left = 0.0\nanchor_right = 1.0\nanchor_top = 0.0\nanchor_bottom = 0.0\n"
        "offset_left = 590.0\noffset_right = -590.0\noffset_top = 0.0\noffset_bottom = 100.0\n"
        "expand_mode = 1\n"
        'texture = ExtResource("1")\n',
        encoding="utf-8",
    )
    res_inset = _audit(project, tmp_path)
    assert [(x["kind"], x["path"]) for x in res_inset["findings"]] == [("oversized_texture", "res://textures/icon.png")]

    # 1d. TextureButton: default ignore_texture_size=false is unbounded; ignore_texture_size=true is bounded.
    hud.write_text(
        "[gd_scene format=3]\n\n"
        '[ext_resource type="Texture2D" path="res://textures/icon.png" id="1"]\n\n'
        '[node name="Btn" type="TextureButton"]\n'
        "offset_right = 32.0\noffset_bottom = 32.0\n"
        'texture_normal = ExtResource("1")\n',
        encoding="utf-8",
    )
    assert _audit(project, tmp_path)["findings"] == []
    hud.write_text(hud.read_text(encoding="utf-8") + "ignore_texture_size = true\n", encoding="utf-8")
    assert [(x["kind"], x["path"]) for x in _audit(project, tmp_path)["findings"]] == [
        ("oversized_texture", "res://textures/icon.png")
    ]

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

    # 2b. Small Decal under a 10x-scaled parent Node3D -> effective 1.0m -> NOT oversized.
    (p2 / "decal.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Texture2D" path="res://textures/sticker.png" id="1"]\n\n'
        '[node name="Root" type="Node3D"]\ntransform = Transform3D(10, 0, 0, 0, 10, 0, 0, 0, 10, 0, 0, 0)\n\n'
        '[node name="S" type="Decal" parent="."]\nsize = Vector3(0.1, 0.2, 0.1)\ntexture_albedo = ExtResource("1")\n',
        encoding="utf-8",
    )
    assert _audit(p2, tmp_path / "decal_case")["findings"] == []

    # 3a. Source larger than import process/size_limit: fix asks to downscale on disk (no contradictory size_limit tip).
    p3 = _clean_project(tmp_path / "limit_case")
    _make_tex_import(p3 / "textures" / "wall.png", "res://textures/wall.png", size_limit=32)
    res3 = _audit(p3, tmp_path / "limit_case")
    assert [(x["kind"], x["path"]) for x in res3["findings"]] == [("oversized_texture", "res://textures/wall.png")]
    assert "process/size_limit=32" in res3["findings"][0]["detail"]
    assert res3["findings"][0]["vram_savings_bytes"] == 0
    assert "on disk" in res3["findings"][0]["fix"]
    assert "setting process/size_limit" not in res3["findings"][0]["fix"]

    # 3b. Source 1024x1024 with process/size_limit=512 under max_texture=256: STILL catches GPU overrun 512->256.
    p3b = _clean_project(tmp_path / "limit_gpu_over")
    _make_png(p3b / "textures" / "wall.png", (1024, 1024), (60, 70, 80))
    _make_tex_import(p3b / "textures" / "wall.png", "res://textures/wall.png", size_limit=512)
    res3b = _audit(p3b, tmp_path / "limit_gpu_over", max_texture=256)
    assert len(res3b["findings"]) == 1
    assert res3b["findings"][0]["vram_savings_bytes"] > 0
    assert "512x512 exceeds max_texture" in res3b["findings"][0]["detail"]

    # 4. Texture exceeding max_texture budget.
    p4 = _clean_project(tmp_path / "max_case")
    huge = p4 / "textures" / "wall.png"
    _make_png(huge, (512, 512), (40, 50, 60))
    _make_tex_import(huge, "res://textures/wall.png")
    res4 = _audit(p4, tmp_path / "max_case", max_texture=256)
    assert [(x["kind"], x["path"]) for x in res4["findings"]] == [("oversized_texture", "res://textures/wall.png")]

    # 5a. Scaled-down Sprite2D: 1024x1024 at scale (0.05, 0.05) shows at most ~102 px (2x HiDPI).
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

    # 5b. Sprite2D with region_enabled=true drawing a 64x64 tile at scale 0.5 from a 1024x1024 atlas is NOT oversized.
    (p5 / "ui.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Texture2D" path="res://textures/badge.png" id="1"]\n\n'
        '[node name="Atlas" type="Sprite2D"]\nscale = Vector2(0.5, 0.5)\nregion_enabled = true\n'
        'region_rect = Rect2(0, 0, 64, 64)\ntexture = ExtResource("1")\n',
        encoding="utf-8",
    )
    assert _audit(p5, tmp_path / "sprite_case")["findings"] == []

    # 6. Non-square banner texture (4096x64) shown at 128x64: height equals target, width is 32x oversized -> caught.
    p6 = _clean_project(tmp_path / "banner_case")
    banner = p6 / "textures" / "banner.png"
    _make_png(banner, (4096, 64), (80, 90, 100))
    _make_tex_import(banner, "res://textures/banner.png")
    (p6 / "banner.tscn").write_text(
        '[gd_scene format=3]\n\n[ext_resource type="Texture2D" path="res://textures/banner.png" id="1"]\n\n'
        '[node name="Banner" type="TextureRect"]\nexpand_mode = 1\noffset_right = 64.0\noffset_bottom = 32.0\n'
        'texture = ExtResource("1")\n',
        encoding="utf-8",
    )
    assert [(x["kind"], x["path"]) for x in _audit(p6, tmp_path / "banner_case")["findings"]] == [
        ("oversized_texture", "res://textures/banner.png")
    ]

    # 7. Primitive MeshInstance3D bounds, Sprite3D bounds, and shared SubResource material on MultiMeshInstance3D.
    p7 = _clean_project(tmp_path / "mesh3d_case")
    tiny_tex = p7 / "textures" / "cube.png"
    _make_png(tiny_tex, (1024, 1024), (110, 120, 130))
    _make_tex_import(tiny_tex, "res://textures/cube.png")
    sp_tex = p7 / "textures" / "sp3d.png"
    _make_png(sp_tex, (1024, 1024), (140, 150, 160))
    _make_tex_import(sp_tex, "res://textures/sp3d.png")
    scene7 = p7 / "props.tscn"
    scene7.write_text(
        "[gd_scene format=3]\n\n"
        '[ext_resource type="Texture2D" path="res://textures/cube.png" id="1"]\n'
        '[ext_resource type="Texture2D" path="res://textures/sp3d.png" id="2"]\n\n'
        '[sub_resource type="BoxMesh" id="Box_1"]\nsize = Vector3(0.1, 0.1, 0.1)\n\n'
        '[sub_resource type="StandardMaterial3D" id="Mat_1"]\nalbedo_texture = ExtResource("1")\n\n'
        '[node name="Root" type="Node3D"]\n\n'
        '[node name="SmallCube" type="MeshInstance3D" parent="."]\n'
        'mesh = SubResource("Box_1")\nmaterial_override = SubResource("Mat_1")\n\n'
        '[node name="TinySprite" type="Sprite3D" parent="."]\n'
        'pixel_size = 0.0001\ntexture = ExtResource("2")\n',
        encoding="utf-8",
    )
    assert sorted((x["kind"], x["path"]) for x in _audit(p7, tmp_path / "mesh3d_case")["findings"]) == [
        ("oversized_texture", "res://textures/cube.png"),
        ("oversized_texture", "res://textures/sp3d.png"),
    ]
    # Sharing Mat_1 on a MultiMeshInstance3D marks cube.png unbounded (no longer flagged).
    scene7.write_text(
        scene7.read_text(encoding="utf-8")
        + '\n[node name="Crowd" type="MultiMeshInstance3D" parent="."]\nmaterial_override = SubResource("Mat_1")\n',
        encoding="utf-8",
    )
    assert [(x["kind"], x["path"]) for x in _audit(p7, tmp_path / "mesh3d_case")["findings"]] == [
        ("oversized_texture", "res://textures/sp3d.png")
    ]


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

    # Omitted mipmaps/generate line defaults to mipmaps enabled (4/3 factor included in VRAM savings).
    p4 = _clean_project(tmp_path / "omit_mip")
    (p4 / "textures" / "wall.png.import").write_text(
        '[remap]\nimporter="texture"\n[deps]\nsource_file="res://textures/wall.png"\n[params]\ncompress/mode=0\n',
        encoding="utf-8",
    )
    r4 = _audit(p4, tmp_path / "omit_mip")
    assert r4["findings"][0]["vram_savings_bytes"] == expected_vram_saving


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

    # 4. Standalone ArrayMesh .tres resource with 9 surfaces.
    p4 = _clean_project(tmp_path / "array_mesh_tres")
    surfaces = ", ".join('{"primitive": 3}' for _ in range(9))
    (p4 / "models" / "multi.tres").write_text(
        f'[gd_resource type="ArrayMesh" format=3]\n\n[resource]\n_surfaces = [{surfaces}]\n',
        encoding="utf-8",
    )
    r4 = _audit(p4, tmp_path / "array_mesh_tres")
    assert [(x["kind"], x["path"]) for x in r4["findings"]] == [("too_many_materials", "res://models/multi.tres")]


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

    # Single-line non-empty _process/_physics_process with function calls must NEVER be flagged.
    idle.write_text(
        "extends Node\n\n"
        "func step(_d: float) -> void:\n\tpass\n\n"
        "func _process(delta: float) -> void: step(delta)\n"
        "func _physics_process(_d): move_and_slide()\n",
        encoding="utf-8",
    )
    (project / "scripts" / "IdleCs.cs").unlink()
    assert _audit(project, tmp_path)["findings"] == []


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
        ("loader.gd", "extends Node\nfunc f() -> void:\n\tvar d := DirAccess.open('res://cards')\n\tprint(d)\n"),
        ("loader.gd", "extends Node\nfunc f(n: String) -> Resource:\n\treturn load('res://cards'.path_join(n))\n"),
        (
            "loader.gd",
            'extends Node\n@export_dir var dir := "res://cards"\n'
            "func f(n: String) -> Resource:\n\treturn load(dir.path_join(n))\n",
        ),
        (
            "loader.gd",
            'extends Node\nstatic var prefix := "res://cards/card_"\n'
            'func f(n: String) -> Resource:\n\treturn load(prefix + n + ".png")\n',
        ),
        (
            "loader.gd",
            'extends Node\nfunc f(s: String) -> Resource:\n\tif s.contains(\'"""\'):\n\t\tpass\n'
            '\tvar p := "res://cards/" + s; print("v1.0")\n\treturn load(p)\n',
        ),
        (
            "Loader.cs",
            "using Godot;\npublic class Loader {\n"
            '  public object F(string id) => GD.Load($"res://cards/card_{id}.png");\n}\n',
        ),
    ],
    ids=[
        "percent",
        "concat",
        "format",
        "path_join_const",
        "const_concat",
        "dir_access",
        "dir_access_single_quote",
        "path_join_single_quote",
        "export_dir",
        "static_var_concat",
        "triple_quote_and_semicolon_dot",
        "csharp_interp",
    ],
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


# --- Review regressions: Windows fallback, concurrency, ReDoS, RSCC, EXR, glTF URIs, deduplication ---------


def test_windows_memory_fallback_and_concurrent_cache_safety(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(audit_mod, "_resource_mod", None)
    assert audit_mod._current_memory_bytes() >= 0

    project = _clean_project(tmp_path)
    cache_file = tmp_path / "shared_cache.json"
    errors: list[Exception] = []

    def worker() -> None:
        try:
            for _ in range(5):
                r = _audit(project, tmp_path, cache_path=cache_file)
                assert r["findings"] == []
        except Exception as exc:  # pragma: no cover
            errors.append(exc)

    threads = [threading.Thread(target=worker) for _ in range(4)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert errors == []
    # _scan_import on a deleted/missing file returns {} instead of raising OSError.
    assert audit_mod._scan_import(tmp_path / "vanished.import", "res://vanished.import") == {}


def test_escaped_bindings_redos_protection_and_malformed_gltf(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)
    # 1. C# verbatim string containing \1 must not raise re.error during binding expansion.
    (project / "scripts" / "Paths.cs").write_text(
        'using Godot;\npublic class Paths {\n  const string P = @"res://a\\1";\n'
        "  public string F(string x) => P + x;\n}\n",
        encoding="utf-8",
    )
    # 2. Pathological multi-placeholder templates must not cause exponential ReDoS backtracking.
    (project / "scripts" / "many.gd").write_text(
        'extends Node\nconst A := "res://a/%s%s%s%s%s%s%s%s%s%s.png"\n'
        'const B := "res://a/%s_%s_%s_%s_%s_%s_%s_%s.png"\n',
        encoding="utf-8",
    )
    long_asset = project / "a" / ("x" * 100 + ".bin")
    long_asset.parent.mkdir(parents=True)
    long_asset.write_bytes(b"1234")
    (long_asset.with_name(long_asset.name + ".import")).write_text('[remap]\nimporter="bin"\n', encoding="utf-8")

    # 3. Malformed .gltf with non-list meshes/images/materials/nodes must not crash with TypeError.
    bad_gltf = project / "models" / "malformed.gltf"
    bad_gltf.write_text('{"meshes": 1, "images": 1, "materials": 1, "nodes": 1}', encoding="utf-8")
    (project / "scripts" / "mover.gd").write_text(
        (project / "scripts" / "mover.gd").read_text(encoding="utf-8") + '\nconst M := "res://models/malformed.gltf"\n',
        encoding="utf-8",
    )

    t0 = time.perf_counter()
    res = _audit(project, tmp_path)
    assert time.perf_counter() - t0 < 2.0
    assert any(f["path"].endswith(".bin") and f["kind"] == "unused" for f in res["findings"])


def test_exr_header_lmbake_gltf_uris_rscc_and_savings_dedup(tmp_path: Path) -> None:
    project = _clean_project(tmp_path)

    # 1. OpenEXR header (512x256) with compress/mode=3 -> exact HDR VRAM savings ((8 - 1) * 512 * 256).
    exr = project / "slices" / "light.exr"
    exr.parent.mkdir(parents=True)
    exr_hdr = (
        b"\x76\x2f\x31\x01"
        + struct.pack("<I", 2)
        + b"dataWindow\x00box2i\x00"
        + struct.pack("<Iiiii", 16, 0, 0, 511, 255)
        + b"\x00"
    )
    exr.write_bytes(exr_hdr)
    _make_tex_import(exr, "res://slices/light.exr", compress_mode=3, mipmaps=False)
    # Used via sibling .lmbake referenced from main.tscn!
    lmbake = project / "slices" / "light.lmbake"
    lmbake.write_bytes(b"RSRCdummy")
    (project / "main.tscn").write_text(
        (project / "main.tscn").read_text(encoding="utf-8")
        + '\n[ext_resource type="LightmapGIData" path="res://slices/light.lmbake" id="50"]\n',
        encoding="utf-8",
    )

    # 2. Used .gltf with percent-encoded URI and relative `..` URI -> both external textures marked used.
    tex_space = project / "models" / "textures" / "wood diff.png"
    _make_png(tex_space, (64, 64), (90, 60, 30))
    _make_tex_import(tex_space, "res://models/textures/wood diff.png")
    tex_parent = project / "textures" / "bark.png"
    _make_png(tex_parent, (64, 64), (70, 50, 30))
    _make_tex_import(tex_parent, "res://textures/bark.png")
    gltf = project / "models" / "tree.gltf"
    gltf.write_text(
        json.dumps({"images": [{"uri": "textures/wood%20diff.png"}, {"uri": "../textures/bark.png"}]}),
        encoding="utf-8",
    )
    _make_mesh_import(gltf, "res://models/tree.gltf")

    # 3. Compressed Godot RSCC binary resource (MODE_DEFLATE=1) referencing a texture -> texture is marked used.
    rscc_tex = project / "textures" / "from_rscc.png"
    _make_png(rscc_tex, (64, 64), (30, 120, 210))
    _make_tex_import(rscc_tex, "res://textures/from_rscc.png")
    payload = b"RSRC\x00\x00\x00\x00res://textures/from_rscc.png\x00"
    comp = zlib.compress(payload)
    rscc = project / "data.res"
    rscc.write_bytes(b"RSCC" + struct.pack("<IIII", 1, 4096, len(payload), len(comp)) + comp)

    (project / "scripts" / "mover.gd").write_text(
        (project / "scripts" / "mover.gd").read_text(encoding="utf-8")
        + '\nconst G := "res://models/tree.gltf"\nconst R := "res://data.res"\n',
        encoding="utf-8",
    )

    # 4. Multi-finding per-path savings deduplication: one unused + uncompressed texture is NOT double-counted.
    bad = project / "textures" / "both.png"
    _make_png(bad, (64, 64), (1, 2, 3))
    _make_tex_import(bad, "res://textures/both.png", compress_mode=0, mipmaps=False)

    res = _audit(project, tmp_path)
    by_path_kind = {(f["path"], f["kind"]): f for f in res["findings"]}
    # light.exr is used via light.lmbake, so NOT unused; flagged only for uncompressed_texture with HDR VRAM savings.
    assert ("res://slices/light.exr", "unused") not in by_path_kind
    assert by_path_kind[("res://slices/light.exr", "uncompressed_texture")]["vram_savings_bytes"] == 7 * 512 * 256
    # glTF external textures and RSCC-referenced texture are all used.
    for used_p in ("res://models/textures/wood diff.png", "res://textures/bark.png", "res://textures/from_rscc.png"):
        assert (used_p, "unused") not in by_path_kind
    # Multi-finding dedup on both.png: unused VRAM (4*64*64=16384) vs uncompressed VRAM (3*64*64=12288) -> max=16384.
    assert ("res://textures/both.png", "unused") in by_path_kind
    assert ("res://textures/both.png", "uncompressed_texture") in by_path_kind
    assert res["vram_savings_bytes"] == 7 * 512 * 256 + 4 * 64 * 64


# --- 10,000-file performance budget (20 s cold, 3 s cached; 2x margin for slow CI machines) ----------------


def test_ten_thousand_files_cold_and_cached_limits(tmp_path: Path) -> None:
    project = tmp_path / "scale_game"
    project.mkdir()
    (project / "project.godot").write_text("config_version=5\n", encoding="utf-8")

    # Build 10,000 realistic files across 20 folders exercising PNGs, .imports, .gd (including dynamic patterns),
    # .glb models, .tscn scenes with subresources/decals, and unreferenced assets (for _match_dynamic at scale).
    base_png = tmp_path / "_template.png"
    _make_png(base_png, (64, 64), (50, 100, 150))
    png_bytes = base_png.read_bytes()
    base_glb = tmp_path / "_template.glb"
    _make_glb(base_glb, num_materials=2)
    glb_bytes = base_glb.read_bytes()

    file_count = 1  # project.godot
    for folder_i in range(20):
        sub = project / f"zone_{folder_i:02d}"
        sub.mkdir()
        for item_i in range(125):
            stem = f"asset_{folder_i:02d}_{item_i:03d}"
            if item_i < 10:
                glb_path = sub / f"{stem}.glb"
                glb_path.write_bytes(glb_bytes)
                _make_mesh_import(glb_path, f"res://zone_{folder_i:02d}/{stem}.glb")
                (sub / f"{stem}.gd").write_text(
                    f'extends Node\nconst M := "res://zone_{folder_i:02d}/{stem}.glb"\n'
                    f'func dyn(k: String) -> Resource:\n\treturn load("res://zone_{folder_i:02d}/dyn_%s.png" % k)\n',
                    encoding="utf-8",
                )
                file_count += 3
            else:
                png_path = sub / f"{stem}.png"
                png_path.write_bytes(png_bytes + f"{folder_i}:{item_i}".encode("ascii"))
                (sub / f"{stem}.png.import").write_text(
                    f'[remap]\nimporter="texture"\n[deps]\nsource_file="res://zone_{folder_i:02d}/{stem}.png"\n'
                    "[params]\ncompress/mode=2\nmipmaps/generate=true\n",
                    encoding="utf-8",
                )
                # Leave 200 assets unreferenced to exercise _match_dynamic against all 200 dynamic patterns.
                ref_line = "" if item_i >= 115 else f'const TEX := "res://zone_{folder_i:02d}/{stem}.png"\n'
                (sub / f"{stem}.gd").write_text(
                    f"extends Node\n{ref_line}func _ready() -> void:\n\tpass\n",
                    encoding="utf-8",
                )
                file_count += 3
            if file_count < 10_000:
                (sub / f"{stem}.tscn").write_text(
                    "[gd_scene format=3]\n"
                    f'[ext_resource type="Script" path="res://zone_{folder_i:02d}/{stem}.gd" id="1"]\n'
                    '[sub_resource type="QuadMesh" id="Q1"]\nsize = Vector2(2, 2)\n'
                    '[node name="N" type="Node3D"]\nscript = ExtResource("1")\n',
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
    assert cold["counts"]["unused"] == 200
    assert cold["findings"] == warm["findings"]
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

    assert full["ok"] is True
    assert full["findings"] == full_cached["findings"], "audit must be deterministic across cold and cached runs"
    assert full["unsure"] == full_cached["unsure"]
    assert full["disk_savings_bytes"] == full_cached["disk_savings_bytes"] >= 0
    assert full["vram_savings_bytes"] == full_cached["vram_savings_bytes"] >= 0
    assert full_cached["scanned"]["cache_used"] is True

    # Scoped pool audit must match the exact slices/pool subset of the full project audit.
    assert all(f["path"].startswith("res://slices/pool/") for f in pool_only["findings"])
    assert all(u["path"].startswith("res://slices/pool/") for u in pool_only["unsure"])
    full_pool_findings = [f for f in full["findings"] if f["path"].startswith("res://slices/pool/")]
    assert pool_only["findings"] == full_pool_findings
    assert pool_only["total_savings_bytes"] <= full["total_savings_bytes"]

    # Real ZSTD-compressed RSCC pool resource decompresses cleanly and yields its embedded res:// refs.
    vines_res = settings.project / "slices" / "pool" / "pool_vines.res"
    if vines_res.is_file() and audit_mod._load_zstd() is not None:
        raw = audit_mod._decompress_rscc(vines_res, 65536)
        assert raw is not None and b"res://addons/aaa_foliage/" in raw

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
