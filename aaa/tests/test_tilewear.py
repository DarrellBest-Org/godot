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

RIGHTS = {"author": "Test Studio", "licence": "CC BY 4.0"}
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
    height = chipped[..., 2] / 255.0 / tilewear.FACE * tilewear.BED_DEPTH_M
    for channel, axis in ((0, 2), (1, 1)):
        stored = (chipped[..., channel] - 128.0) / 127.0
        slope = stored * np.abs(stored) * tilewear.SLOPE_RANGE
        gradient = np.gradient(height, tilewear.TILE_M / 64, axis=axis)
        assert np.corrcoef(slope[:, 2:-2, 2:-2].ravel(), gradient[:, 2:-2, 2:-2].ravel())[0, 1] > 0.9


def test_a_sound_glaze_keeps_its_warp(layers: tuple[np.ndarray, np.ndarray]) -> None:
    """Eight bits of plain slope held two values over a sound face: hard facets in every reflection."""
    face = _state(layers[0], "sound")[:, 8:-8, 8:-8]
    assert len(np.unique(face[..., 0])) > 10
    assert (face[..., 2] == 255).mean() < 0.01


def test_broken_tiles_lose_more_and_more(layers: tuple[np.ndarray, np.ndarray]) -> None:
    left = _state(layers[1], "broken")[..., 2].mean((1, 2))
    assert (np.diff(left) <= 0.0).all()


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
    results = [Platform(settings).tile_wear(str(tmp_path / name), 9, 64, 256, **RIGHTS) for name in ("a", "b")]
    other = Platform(settings).tile_wear(str(tmp_path / "c"), 10, 64, 256, **RIGHTS)
    for kind in ("shape", "look", "grime"):
        first, second = (Path(result[kind]).read_bytes() for result in results)
        assert first == second
        assert first != Path(other[kind]).read_bytes()
    assert Image.open(results[0]["shape"]).size == (tilewear.COLUMNS * 64, tilewear.LAYERS // tilewear.COLUMNS * 64)
    importer = Path(results[0]["shape"] + ".import").read_text(encoding="utf-8")
    assert "slices/horizontal=8" in importer and "slices/vertical=8" in importer


def test_bad_requests_are_refused(settings: Settings, tmp_path: Path) -> None:
    for prefix in ("res://", "res://.", str(settings.artifacts)):  # the files would land beside the allowed folder
        with pytest.raises(AaaError):
            Platform(settings).tile_wear(prefix, 0, 64, 256, **RIGHTS)
    with pytest.raises(AaaError):
        Platform(settings).tile_wear(str(tmp_path / "x"), -1, 64, 256, **RIGHTS)
    with pytest.raises(AaaError):
        Platform(settings).tile_wear(str(tmp_path / "x"), 0, 100, **RIGHTS)
    with pytest.raises(AaaError):
        Platform(settings).tile_wear(str(tmp_path / "x"), 0, 64, 300, **RIGHTS)


@pytest.fixture(scope="module")
def frames(tmp_path_factory: pytest.TempPathFactory) -> dict[str, np.ndarray]:
    out = tmp_path_factory.mktemp("tile_check")
    args = [str(out), "res://materials/tiles/worn"]
    lines = Platform(Settings.load()).build("res://addons/aaa_render/tile_check.gd", args, rendered=True)["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD TILE "))[len("BUILD TILE ") :])
    return {Path(name).stem: np.asarray(Image.open(out / name).convert("RGB"), np.float64) for name in report["files"]}


def _missing(frame: np.ndarray) -> float:
    return float((frame[..., 0] > frame[..., 1]).mean())


@pytest.mark.godot
@pytest.mark.render
def test_tiles_go_missing_where_the_water_runs(frames: dict[str, np.ndarray]) -> None:
    share = {name: _missing(frames[name]) for name in ("whole", "some", "much")}
    wet, dry = ([_missing(half) for half in np.split(frames[name], 2, axis=1)] for name in ("wet", "some"))
    print(json.dumps({"missing": share, "wet": wet, "dry": dry}))
    assert share["whole"] < 0.01  # sound tiles only: a few nicked corners
    assert 0.02 < share["some"] < 0.35
    assert share["much"] > share["some"] * 1.5
    # Run-off on the left half: more tiles gone there than without it, the dry right half unchanged.
    assert wet[0] > dry[0] * 1.3
    # Bilinear reads bleed half a voxel over the middle: judge the outer half of the dry side.
    outer = slice(frames["wet"].shape[1] * 3 // 4, None)
    assert _missing(frames["wet"][:, outer]) == pytest.approx(_missing(frames["some"][:, outer]), abs=0.005)


@pytest.mark.godot
@pytest.mark.render
def test_dirt_follows_the_water_and_grime_zero_is_clean(frames: dict[str, np.ndarray]) -> None:
    left = {name: float(np.split(frames[name], 2, axis=1)[0][..., 1].mean()) for name in ("dirty", "dusty", "film")}
    print(json.dumps({"green_left": left}))
    assert left["film"] < left["dusty"] * 0.95  # more film where water runs
    assert left["dirty"] < left["film"] * 0.95  # and streaks on top of it
    # With grime 0 nothing but the glaze's own tone varies: no pixel is darker than its darkest shade.
    assert np.percentile(frames["whole"][..., 1], 1) > 0.65 * np.median(frames["whole"][..., 1])


@pytest.mark.godot
@pytest.mark.render
def test_the_normal_leans_down_the_relief(frames: dict[str, np.ndarray]) -> None:
    """Through the shader: the layers are turned and mirrored per tile, and their slopes must turn with them."""

    def linear(frame: np.ndarray) -> np.ndarray:
        c = frame / 255.0
        return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)

    normal = linear(frames["normal"]) * 2.0 - 1.0
    relief = linear(frames["relief"])[..., 0] * 0.01
    down, right = np.gradient(relief, 0.6 / relief.shape[0])
    for lean, rise in ((-normal[..., 0], right), (-normal[..., 1], -down)):  # image rows run down, world Y up
        steep = np.abs(lean) > 0.15
        assert steep.sum() > 500
        agree = float((np.sign(lean[steep]) == np.sign(rise[steep])).mean())
        print(json.dumps({"agree": agree}))
        assert agree > 0.8


@pytest.mark.godot
@pytest.mark.render
def test_holes_have_depth_from_the_side(frames: dict[str, np.ndarray]) -> None:
    """Seen from the right the ground of a hole shifts, and the cut side of the tiles shows; whole faces do not move."""
    moved = np.abs(frames["leaning"] - frames["straight"]).max(axis=2) > 24
    low = frames["relief"][..., 0] < 240  # joints are 2 mm deep: about 230
    assert moved[low].mean() > 0.2
    assert moved[~low].mean() < 0.02
