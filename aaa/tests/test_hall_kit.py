"""The hall kits (blender/hall_*_kit.py): repeatable exports, budgets, and the pool's hall scene using them."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

from aaa_platform import process
from aaa_platform.config import Settings
from aaa_platform.service import Platform
from glb_compare import Glb, glb_differences

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "game" / "kit" / "hall"
MATERIALS = ROOT / "game" / "materials"
KITS = {"hall_shell_kit.py": 12, "hall_gallery_kit.py": 9, "hall_props_kit.py": 18}


@pytest.mark.blender
@pytest.mark.parametrize("script", KITS)
def test_a_hall_kit_exports_the_committed_pieces(settings: Settings, tmp_path: Path, script: str) -> None:
    platform = Platform(settings)
    files = platform.export_kit(str(ROOT / "blender" / script), str(tmp_path / "a"), seed=7)["files"]
    assert len(files) == KITS[script]
    changed = {name: glb_differences(KIT / name, tmp_path / "a" / name) for name in files}
    changed = {name: lines[:5] for name, lines in changed.items() if lines}
    assert changed == {}, f"exported by {platform.blender.version()}; the pieces are made with 5.2 (docs/SETUP.md)"


def test_every_piece_has_materials_and_stays_in_budget() -> None:
    pieces = sorted(KIT.glob("*.glb"))
    assert len(pieces) == sum(KITS.values())
    for piece in pieces:
        gltf = Glb(piece).json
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


def _split(settings: Settings, piece: str) -> dict:
    Platform(settings).godot.ensure_imported()
    probe = Path(__file__).parent / "gdscripts" / "baked_triangles.gd"
    command = [str(settings.require_godot()), "--headless", "--path", str(settings.project), "--script", str(probe)]
    run = process.run([*command, "--", f"res://kit/hall/{piece}.glb"], timeout=120)
    lines = run.lines_with("SPLIT ")
    assert lines, run.output[-2000:]
    return json.loads(lines[0].partition("SPLIT ")[2])


@pytest.mark.godot
def test_carved_and_metal_detail_stays_out_of_the_light_bake(settings: Settings) -> None:
    split = _split(settings, "hall_window_a")
    assert set(split["dynamic"]["materials"]) == {"hall_stone", "hall_iron"}
    assert "hall_plaster" in split["static"]["materials"] and split["disabled"]["materials"] == ["glass"]
    assert split["static"]["triangles"] < split["dynamic"]["triangles"]


@pytest.mark.godot
def test_the_edges_between_roof_boards_are_marked_as_cracks(settings: Settings) -> None:
    boards = _split(settings, "hall_vault_4_a")["static"]
    assert boards["materials"] == ["hall_boards"]
    assert 200 < boards["in_cracks"] < boards["triangles"] / 2  # the edges, not the faces you see


@pytest.mark.godot
@pytest.mark.parametrize("piece", ["hall_vault_4_b", "hall_dive_tower", "hall_springboard"])
def test_the_black_of_a_crack_never_runs_into_an_open_face(settings: Settings, piece: str) -> None:
    assert [part["part_marked"] for part in _split(settings, piece).values()] == [0, 0, 0]


@pytest.mark.godot
@pytest.mark.parametrize("piece", ["hall_doorway_4", "hall_clock", "hall_double_door"])
def test_a_piece_without_boards_has_no_marks(settings: Settings, piece: str) -> None:
    assert [part["in_cracks"] for part in _split(settings, piece).values()] == [0, 0, 0]
