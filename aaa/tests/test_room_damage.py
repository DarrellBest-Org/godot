"""The room damage functions (room_damage.gdshaderinc and what includes it), measured on room_damage_check.gd's
frames: a 3.6 x 2.4 m wall where red is coverage, green the depth over 120 mm and blue the ambient occlusion."""

from __future__ import annotations

import json
import re
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import tilewear
from aaa_platform.config import Settings
from aaa_platform.service import Platform

SHADERS = Path(__file__).resolve().parents[1] / "game/addons/aaa_render/shaders"
BOARD_MM = 12.7
CAVITY_MM = 89.0


def test_the_functions_bring_no_uniforms_and_can_be_included_twice() -> None:
    """They go into other shaders, which own their parameters and may include them through more than one file."""
    for name in ("room_damage", "broken_drywall", "worn_tile", "torn_floor", "wall_marks"):
        source = (SHADERS / f"{name}.gdshaderinc").read_text(encoding="utf-8")
        assert not re.search(r"^\s*uniform", source, re.MULTILINE)
        assert source.startswith("#ifndef AAA_")


def test_the_tile_function_knows_the_layers_the_generator_writes() -> None:
    source = (SHADERS / "worn_tile.gdshaderinc").read_text(encoding="utf-8")
    layers = {name.lower(): int(count) for name, count in re.findall(r"const int WORN_(\w+) = (\d+);", source)}
    assert layers == tilewear.STATES
    assert float(re.findall(r"WORN_BED_DEPTH = ([\d.]+)", source)[0]) == tilewear.BED_DEPTH_M
    assert float(re.findall(r"WORN_FACE = ([\d.]+)", source)[0]) == tilewear.FACE
    assert float(re.findall(r"WORN_SLOPE_RANGE = ([\d.]+)", source)[0]) == tilewear.SLOPE_RANGE


@pytest.fixture(scope="module")
def frames(tmp_path_factory: pytest.TempPathFactory) -> dict[str, np.ndarray]:
    out = tmp_path_factory.mktemp("room")
    lines = Platform(Settings.load()).build("res://addons/aaa_render/room_damage_check.gd", [str(out)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD ROOM "))[len("BUILD ROOM ") :])
    data = [name for name in report["files"] if name.startswith("data_")]
    return {Path(name).stem: _linear(np.asarray(Image.open(out / name).convert("RGB"), np.float64)) for name in data}


def _linear(image: np.ndarray) -> np.ndarray:
    v = image / 255.0
    return np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)


def _depth_mm(frame: np.ndarray) -> np.ndarray:
    return frame[..., 1] * 120.0


@pytest.mark.godot
@pytest.mark.render
def test_wear_opens_the_wall(frames: dict[str, np.ndarray]) -> None:
    covered = {name: float(frame[..., 0].mean()) for name, frame in frames.items()}
    assert covered["data_sound"] == 0.0
    assert 0.0 < covered["data_worn"] < covered["data_broken"] < 0.6


@pytest.mark.godot
@pytest.mark.render
def test_studs_and_the_far_board_lie_at_their_depths(frames: dict[str, np.ndarray]) -> None:
    depth = _depth_mm(frames["data_broken"])
    stud = np.abs(depth - BOARD_MM) < 1.0
    back = np.abs(depth - BOARD_MM - CAVITY_MM) < 1.5
    # Straight on there is nothing in between but the torn face.
    assert (stud | back | (depth < 2.0)).mean() > 0.995
    assert 0.03 < stud.sum() / back.sum() < 0.5
    # Studs are upright, on one 406 mm spacing: the columns that hold them repeat with it.
    pixel_mm = 2400.0 / depth.shape[0]
    columns = np.flatnonzero(stud.sum(axis=0) > 8) * pixel_mm
    phase = np.exp(2j * np.pi * columns / 406.0)
    assert abs(phase.mean()) > 0.9


@pytest.mark.godot
@pytest.mark.render
def test_a_hole_is_dark_at_its_rim_and_shows_its_side_when_seen_aslant(frames: dict[str, np.ndarray]) -> None:
    straight, leaning = (_depth_mm(frames[name]) for name in ("data_broken", "data_leaning"))
    back = straight > 95.0
    shade = frames["data_broken"][..., 2][back]
    assert shade.min() < 0.12 < 0.4 < shade.max()
    # At 45 degrees the eye meets the cut side of the board and the sides of the studs: depths in between.
    between = (leaning > 15.0) & (leaning < 95.0)
    assert between.sum() > 0.1 * back.sum()
    # The hole itself does not move: what lies at the wall's face stays where it is.
    assert np.abs(frames["data_broken"][..., 0] - frames["data_leaning"][..., 0]).max() < 0.02


@pytest.mark.godot
@pytest.mark.render
def test_laths_hang_across_the_hole(frames: dict[str, np.ndarray]) -> None:
    depth = _depth_mm(frames["data_lath"])
    lath = np.abs(depth - 19.0) < 1.0
    behind = depth > 24.0
    assert lath.sum() > 0.3 * behind.sum() > 0
    # They run along the wall: neighbours sideways agree far more often than neighbours up and down.
    inside = lath | behind
    sideways = (lath[:, 1:] != lath[:, :-1])[inside[:, 1:] & inside[:, :-1]].mean()
    upwards = (lath[1:] != lath[:-1])[inside[1:] & inside[:-1]].mean()
    assert upwards > 3.0 * sideways


@pytest.mark.godot
@pytest.mark.render
def test_tiles_fall_as_the_wear_grows(frames: dict[str, np.ndarray]) -> None:
    names = ("data_tile_sound", "data_tile_worn", "data_tile_broken")
    for name in names:
        assert frames[name][..., 0].min() > 0.99  # it covers the whole wall
        assert _depth_mm(frames[name]).max() < 10.5
    sound, worn, broken = (float((_depth_mm(frames[name]) > 4.0).mean()) for name in names)
    assert sound < 0.001
    assert 0.002 < worn < 0.12 < broken < 0.5


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize(("name", "thick_mm"), [("data_vinyl", 3.0), ("data_carpet", 10.0)])
def test_a_torn_sheet_bares_the_boards_and_shades_what_it_folds_over(
    frames: dict[str, np.ndarray], name: str, thick_mm: float
) -> None:
    assert frames["data_floor_sound"][..., 0].max() == 0.0
    cover = frames[name][..., 0] > 0.99
    depth = _depth_mm(frames[name])
    boards = cover & (depth > 0.4 * thick_mm)
    folded = cover & (depth < 0.1)  # it lies above the floor, which this frame shows as 0
    assert 0.02 < boards.mean() < 0.5
    assert 0.01 < folded.mean() < 0.5
    assert depth[cover].max() < thick_mm + 9.0  # the gaps between boards
    # The caller's floor stays its own but for the shadow and curl beside a tear.
    outside = frames[name][..., 0] == 0.0
    shadow = frames[name][..., 2][outside]
    assert shadow.min() < 0.6
    assert (shadow > 0.98).mean() > 0.7


@pytest.mark.godot
@pytest.mark.render
def test_cracks_stay_thin_and_damp_follows_the_run_off(frames: dict[str, np.ndarray]) -> None:
    none, some, more, run = (frames[f"data_marks_{name}"] for name in ("none", "some", "more", "run"))
    assert none.max() == 0.0
    for channel in (0, 1):
        assert 0.0 < some[..., channel].mean() < more[..., channel].mean()
    assert more[..., 0].mean() < 0.05
    left, right = np.s_[:, : some.shape[1] // 2 - 2], np.s_[:, some.shape[1] // 2 + 2 :]
    assert run[left][..., 1].mean() > 1.5 * some[left][..., 1].mean()
    assert np.abs(run[right] - some[right]).max() < 0.01
    # A dried stain keeps its line at the edge, not across its middle.
    rim = some[..., 2] > 0.3
    assert 0.0 < rim.mean() < 0.12
