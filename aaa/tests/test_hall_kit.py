"""The hall kits (blender/hall_*_kit.py): repeatable exports, budgets, and the pool's hall scene using them."""

from __future__ import annotations

import filecmp
import json
import re
import struct
from pathlib import Path

import pytest

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "game" / "kit" / "hall"
MATERIALS = ROOT / "game" / "materials"
KITS = {"hall_shell_kit.py": 12, "hall_gallery_kit.py": 9, "hall_props_kit.py": 18}


def _gltf(path: Path) -> dict:
    data = path.read_bytes()
    length = struct.unpack_from("<I", data, 12)[0]
    return json.loads(data[20 : 20 + length])


@pytest.mark.blender
@pytest.mark.parametrize("script", KITS)
def test_a_hall_kit_exports_the_committed_pieces_byte_for_byte(settings: Settings, tmp_path: Path, script: str) -> None:
    files = Platform(settings).export_kit(str(ROOT / "blender" / script), str(tmp_path / "a"), seed=7)["files"]
    assert len(files) == KITS[script]
    _, mismatch, errors = filecmp.cmpfiles(tmp_path / "a", KIT, files, shallow=False)
    assert mismatch == [] and errors == []


def test_every_piece_has_materials_and_stays_in_budget() -> None:
    pieces = sorted(KIT.glob("*.glb"))
    assert len(pieces) == sum(KITS.values())
    for piece in pieces:
        gltf = _gltf(piece)
        for material in gltf["materials"]:
            assert (MATERIALS / f"{material['name']}.tres").is_file(), f"{piece.name}: no {material['name']}.tres"
        visual = [n["mesh"] for n in gltf["nodes"] if "mesh" in n and "colonly" not in n["name"]]
        faces = sum(
            gltf["accessors"][p["indices"]]["count"] // 3 for mesh in visual for p in gltf["meshes"][mesh]["primitives"]
        )
        assert 0 < faces <= 14_500, f"{piece.name}: {faces} triangles"


def test_the_pool_uses_the_hall_scene_and_the_scene_uses_the_kit() -> None:
    pool = (ROOT / "game" / "slices" / "pool" / "pool.tscn").read_text()
    assert "res://slices/pool/pool_hall.tscn" in pool
    hall = (ROOT / "game" / "slices" / "pool" / "pool_hall.tscn").read_text()
    used = set(re.findall(r'path="res://kit/hall/(\w+)\.glb"', hall))
    assert {"hall_window_a", "hall_clerestory_a", "hall_gallery_4_a", "hall_column_a", "hall_roof_arch"} <= used


@pytest.mark.godot
def test_carved_and_metal_detail_stays_out_of_the_light_bake(settings: Settings) -> None:
    Platform(settings).godot.ensure_imported()
    probe = Path(__file__).parent / "gdscripts" / "baked_triangles.gd"
    command = [str(settings.require_godot()), "--headless", "--path", str(settings.project), "--script", str(probe)]
    run = process.run([*command, "--", "res://kit/hall/hall_window_a.glb"], timeout=120)
    lines = run.lines_with("SPLIT ")
    assert lines, run.output[-2000:]
    split = json.loads(lines[0].partition("SPLIT ")[2])
    assert set(split["dynamic"]["materials"]) == {"hall_stone", "hall_iron"}
    assert "hall_plaster" in split["static"]["materials"] and split["disabled"]["materials"] == ["glass"]
    assert split["static"]["triangles"] < split["dynamic"]["triangles"]
