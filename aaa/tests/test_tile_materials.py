"""The tile materials and their shader agree (read as text, no Godot): a parameter the shader does not declare is
dropped by Godot without a word, and a texture missing from the manifest breaks a fresh clone."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest

GAME = Path(__file__).resolve().parents[1] / "game"
SHADER = GAME / "materials" / "shaders" / "surface_tile.gdshader"
MATERIALS = ["tile_floor", "tile_pool", "tile_wall"]


def uniforms() -> set[str]:
    source = SHADER.read_text(encoding="utf-8")
    for include in ("wear", "tile_surface"):
        source += (GAME / f"addons/aaa_render/shaders/{include}.gdshaderinc").read_text(encoding="utf-8")
    return set(re.findall(r"^uniform \w+ (\w+)", source, re.MULTILINE))


@pytest.mark.parametrize("name", MATERIALS)
def test_every_material_parameter_is_a_uniform_set_once(name: str) -> None:
    text = (GAME / "materials" / f"{name}.tres").read_text(encoding="utf-8")
    parameters = re.findall(r"^shader_parameter/(\w+) = ", text, re.MULTILINE)
    assert parameters
    assert set(parameters) <= uniforms()
    assert len(parameters) == len(set(parameters))


@pytest.mark.parametrize("name", MATERIALS)
def test_every_scan_is_in_the_asset_manifest(name: str) -> None:
    text = (GAME / "materials" / f"{name}.tres").read_text(encoding="utf-8")
    declared = {
        entry["id"] for entry in json.loads((GAME / "aaa_assets.json").read_text(encoding="utf-8"))["polyhaven"]
    }
    scans = set(re.findall(r'path="res://assets/polyhaven/([^/]+)/', text))
    assert scans
    assert scans <= declared


def test_the_shader_keeps_scene_numbers_out() -> None:
    """Heights belong to the scene's materials: the include's default must switch the waterline off."""
    source = (GAME / "addons/aaa_render/shaders/tile_surface.gdshaderinc").read_text(encoding="utf-8")
    match = re.search(r"^uniform float waterline = (-?[\d.]+);", source, re.MULTILINE)
    assert match and float(match.group(1)) <= -100.0
