"""Worn tile: the generated set (tilewear.py) and the shader that lays it (tile_surface.gdshaderinc), the latter
measured on tile_check.gd's frames: a 6 m wall with green glaze and red mortar, so colour says what is missing."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import tilewear
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

SHADER = Path(__file__).resolve().parents[1] / "game/addons/aaa_render/shaders/tile_surface.gdshaderinc"


@pytest.fixture(scope="module")
def layers() -> tuple[np.ndarray, np.ndarray]:
    return tilewear.tiles(3, 64)


def _state(layers: np.ndarray, name: str) -> np.ndarray:
    start = 0
    for state, count in tilewear.STATES.items():
        if state == name:
            return layers[start : start + count]
        start += count
    raise KeyError(name)


def test_the_shader_and_the_generator_agree_on_the_layers() -> None:
    source = SHADER.read_text(encoding="utf-8")
    assert tilewear.layer_ranges(source) == tilewear.STATES
    assert f"TILE_BED_DEPTH = {tilewear.BED_DEPTH_M}" in source
    assert f"TILE_SLOPE_RANGE = {tilewear.SLOPE_RANGE}" in source


def test_states_run_from_sound_to_gone(layers: tuple[np.ndarray, np.ndarray]) -> None:
    shape, look = layers
    glaze = {name: float(_state(shape, name)[..., 3].mean() / 255.0) for name in tilewear.STATES}
    ceramic = {name: float(_state(look, name)[..., 2].mean() / 255.0) for name in tilewear.STATES}
    assert glaze["sound"] > 0.98
    assert 0.75 < glaze["chipped"] < glaze["sound"]
    assert min(ceramic["sound"], ceramic["chipped"], ceramic["cracked"]) == 1.0
    assert 0.3 < ceramic["broken"] < 0.85
    assert glaze["bed"] == ceramic["bed"] == 0.0
    # Every broken tile keeps a piece and has lost one, and a cracked one shows its crack.
    for broken in _state(look, "broken")[..., 2]:
        assert 0.05 < broken.mean() / 255.0 < 0.98
    for cracked in _state(look, "cracked")[..., 0]:
        assert cracked.max() > 120
    # The bed lies below every face.
    assert _state(shape, "bed")[..., 2].max() < _state(shape, "sound")[..., 2].min()


def test_the_slopes_are_the_heights_gradient(layers: tuple[np.ndarray, np.ndarray]) -> None:
    """A wrong sign would light every chip from the wrong side."""
    chipped = _state(layers[0], "chipped").astype(np.float64)
    slope = (chipped[..., 0] / 255.0 * 2.0 - 1.0) * tilewear.SLOPE_RANGE
    height = chipped[..., 2] / 255.0 * tilewear.BED_DEPTH_M
    gradient = np.gradient(height, tilewear.TILE_M / 64, axis=2)
    assert np.corrcoef(slope[:, 2:-2, 2:-2].ravel(), gradient[:, 2:-2, 2:-2].ravel())[0, 1] > 0.9


def test_the_grime_map_repeats_and_covers_what_it_is_asked_to() -> None:
    grime = tilewear.grime(5, 256).astype(np.float64) / 255.0
    for channel in (0, 1, 3):  # equalized: keeping the values above 1 - a covers a
        for amount in (0.1, 0.4, 0.8):
            assert abs(float((grime[..., channel] > 1.0 - amount).mean()) - amount) < 0.01
    for channel in range(4):  # the wrap is no rougher than any other row or column
        field = grime[..., channel]
        for axis in (0, 1):
            steps = np.abs(np.diff(field, axis=axis)).mean(axis=1 - axis)
            seam = np.abs(np.take(field, 0, axis) - np.take(field, -1, axis)).mean()
            assert seam <= steps.max() * 1.25 + 0.01, (channel, axis)


def test_the_same_seed_writes_the_same_files(settings: Settings, tmp_path: Path) -> None:
    results = [Platform(settings).tile_wear(str(tmp_path / name), 9, 64, 256) for name in ("a", "b")]
    other = Platform(settings).tile_wear(str(tmp_path / "c"), 10, 64, 256)
    for kind in ("shape", "look", "grime"):
        first, second = (Path(result[kind]).read_bytes() for result in results)
        assert first == second
        assert first != Path(other[kind]).read_bytes()
    assert Image.open(results[0]["shape"]).size == (tilewear.COLUMNS * 64, tilewear.LAYERS // tilewear.COLUMNS * 64)
    importer = Path(results[0]["shape"] + ".import").read_text(encoding="utf-8")
    assert "slices/horizontal=8" in importer and "slices/vertical=8" in importer


def test_bad_sizes_are_refused(settings: Settings, tmp_path: Path) -> None:
    with pytest.raises(AaaError):
        Platform(settings).tile_wear(str(tmp_path / "x"), 0, 100)
    with pytest.raises(AaaError):
        Platform(settings).tile_wear(str(tmp_path / "x"), 0, 64, 300)


@pytest.mark.godot
@pytest.mark.render
def test_tiles_go_missing_where_the_water_runs(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_render/tile_check.gd", [str(tmp_path)], rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD TILE "))[len("BUILD TILE ") :])
    frames = {
        Path(name).stem: np.asarray(Image.open(tmp_path / name).convert("RGB"), np.float64) for name in report["files"]
    }

    def missing(frame: np.ndarray) -> float:
        return float((frame[..., 0] > frame[..., 1]).mean())

    share = {name: missing(frames[name]) for name in ("whole", "some", "much")}
    halves = [missing(half) for half in np.split(frames["wet"], 2, axis=1)]
    dry_halves = [missing(half) for half in np.split(frames["some"], 2, axis=1)]
    light = {
        name: [float(half[..., 1].mean()) for half in np.split(frames[name], 2, axis=1)] for name in ("dirty", "dusty")
    }
    print(json.dumps({"missing": share, "wet": halves, "dry": dry_halves, "light": light}))
    assert share["whole"] < 0.01  # sound tiles only: a few nicked corners
    assert 0.02 < share["some"] < 0.35
    assert share["much"] > share["some"] * 1.5
    # Run-off on the left half: more tiles gone there than without it, the dry right half unchanged.
    assert halves[0] > dry_halves[0] * 1.3
    # Bilinear reads of the two-voxel volume bleed over the middle: judge the outer half of the dry side.
    outer = slice(tile_check_size() * 3 // 4, None)
    assert missing(frames["wet"][:, outer]) == pytest.approx(missing(frames["some"][:, outer]), abs=0.03)
    assert light["dirty"][0] < light["dusty"][0] * 0.9  # streaks and film darken the wet half


def tile_check_size() -> int:
    return 512
