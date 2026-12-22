"""Rain and lightning that follow the sky's weather (R18): `AaaRain` and `AaaLightning` in `addons/aaa_sky`."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

LUMINANCE = np.array([0.2126, 0.7152, 0.0722])
STORM = 7
DAY = {"weather": STORM, "set": {"sun_elevation": 35}, "hdr": True, "steps": 4}
# The roof (x 5 to 11, 3 m up) from the side, 14 m away, with all before and behind it cut off.
SIDE = {**DAY, "size": [640, 320], "fov": 30, "eye": [8, 1.6, 14], "look": [0, 0], "clip": [11.3, 16.7]}
# One thin sheet of rain, 3 m away.
SHEET = {**DAY, "size": [640, 320], "fov": 40, "eye": [-3, 2, -3], "look": [0, 0], "clip": [2.9, 3.1]}
WALLS = {**DAY, "size": [640, 360], "fov": 30, "eye": [0, 1.7, 0], "look": [16, 0]}
SMALL = {**DAY, "size": [64, 32], "fov": 30, "eye": [0, 1.7, 0], "look": [0, 0], "minutes": 60}


def _shots(settings: Settings, folder: Path, shots: list[dict[str, Any]]) -> dict[str, Any]:
    spec = folder / "spec.json"
    spec.write_text(json.dumps({"shots": shots}))
    lines = Platform(settings).build("res://addons/aaa_sky/rain_check.gd", [str(spec), str(folder)], rendered=True)[
        "lines"
    ]
    report: dict[str, Any] = json.loads(
        next(line for line in lines if line.startswith("BUILD RAIN ")).removeprefix("BUILD RAIN ")
    )
    return report


def _grey(folder: Path, name: str, shot: dict[str, Any]) -> np.ndarray:
    width, height = shot["size"]
    return np.asarray(np.fromfile(folder / f"{name}.f32", np.float32).reshape(height, width, 3) @ LUMINANCE)


@pytest.mark.godot
@pytest.mark.render
def test_rain_falls_beside_a_roof_and_not_under_it(settings: Settings, tmp_path: Path) -> None:
    calm = {**SIDE, "name": "calm", "pictures": 4, "rain": {"wind_at_ground": 0.0, "strength": 4.0}}
    windy = {**SIDE, "name": "windy", "pictures": 4, "rain": {"wind_at_ground": 0.35, "strength": 4.0}}
    still = {**SIDE, "name": "still", "still": True}
    none = {**SIDE, "name": "none", "rain": {"sky": None}}
    report = _shots(settings, tmp_path, [calm, windy, still, none])
    dry = _grey(tmp_path, "still", still)
    per_metre = 160 / np.tan(np.radians(15)) / 14

    def wet(name: str, west: float, east: float, low: float = 1.3, high: float = 2.0) -> float:
        """The share of the picture with rain in it, between these metres."""
        rows = slice(int(160 - (high - 1.6) * per_metre), int(160 - (low - 1.6) * per_metre))
        columns = slice(int(320 + (west - 8) * per_metre), int(320 + (east - 8) * per_metre))
        rain = sum(np.abs(_grey(tmp_path, f"{name}_{i}", SIDE) - dry)[rows, columns] for i in range(4))
        return float(np.mean(rain > 1e-3 * dry.max()))

    assert wet("calm", 6, 10, 3.6, 4.5) > 0.05  # measured 0.13, above the roof
    assert wet("calm", 5.5, 10.5) == 0.0
    # The storm blows from the west, and in from there as far as its slant takes it, but no farther (0.13, 0.02).
    assert wet("windy", 5.1, 6.1) > 0.06
    assert wet("windy", 7.5, 10.5) < 0.05
    # No rain, no cost: the picture and its draw calls are those of a scene without any.
    assert report["none"]["draws"] == report["still"]["draws"]
    np.testing.assert_array_equal(_grey(tmp_path, "none", none), dry)


@pytest.mark.godot
@pytest.mark.render
def test_rain_hangs_in_the_world_and_shows_before_what_is_dark(settings: Settings, tmp_path: Path) -> None:
    slide = {**SHEET, "name": "slide", "pictures": 2, "slide": [0.1, 0, 0], "rain": {"strength": 4.0}}
    slide_still = {**SHEET, "name": "slide_still", "still": True}
    wall = {**WALLS, "name": "wall", "rain": {"wind_at_ground": 0.0}}
    wall_still = {**WALLS, "name": "wall_still", "still": True}
    _shots(settings, tmp_path, [slide, slide_still, wall, wall_still])
    # The camera goes 10 cm to the right while time stands still: the sheet of rain goes left by the pixels that is.
    empty = _grey(tmp_path, "slide_still", SHEET)
    first, second = (np.abs(_grey(tmp_path, f"slide_{i}", SHEET) - empty) for i in range(2))
    product = np.conj(np.fft.fft2(first)) * np.fft.fft2(second)
    peak = np.unravel_index(np.argmax(np.fft.ifft2(product / (np.abs(product) + 1e-12)).real), first.shape)
    moved = (int(peak[1]) + 320) % 640 - 320
    assert abs(moved + 0.1 / 3 * 160 / np.tan(np.radians(20))) < 1.5  # 14.7 pixels
    # How much the rain changes the black wall, the white one and the sky, against each one's own brightness.
    rain, bare = _grey(tmp_path, "wall", WALLS), _grey(tmp_path, "wall_still", WALLS)
    seen = {}
    for name, place in {
        "black": np.s_[100:300, 150:310],
        "white": np.s_[100:300, 330:490],
        "sky": np.s_[0:40, :],
    }.items():
        seen[name] = float(np.sqrt(np.mean((rain - bare)[place] ** 2)) / bare[place].mean())
    # Measured: 0.49, 0.005 and 0.002.
    assert seen["black"] > 0.2
    assert max(seen["white"], seen["sky"]) < 0.03, seen


@pytest.mark.godot
@pytest.mark.render
def test_lightning_keeps_its_rate_and_its_limit(settings: Settings, tmp_path: Path) -> None:
    shots = [
        {**SMALL, "name": "full"},
        {**SMALL, "name": "again"},
        {**SMALL, "name": "soft",
         "lightning": {"flash_limit": 1, "follow_weather": False, "flashes_a_minute": 30.0}},
        {**SMALL, "name": "none", "lightning": {"flash_limit": 2}},
    ]  # fmt: skip
    report = _shots(settings, tmp_path, shots)
    flashes = report["full"]["struck"]
    assert flashes == report["again"]["struck"]
    # A storm has 4 a minute, chance and the pause after each aside (measured 222 in an hour, 59 with a bolt).
    assert 190 < len(flashes) < 290
    assert 0.15 < np.mean([flash["bolt"] for flash in flashes]) < 0.45
    for flash in flashes:
        assert 900 < flash["distance"] < 9500
        assert flash["delay"] == pytest.approx(flash["distance"] / 343.0)
    assert report["full"]["most_in_a_second"] >= 2
    # WCAG 2.3.1 allows three flashes in a second.
    assert report["soft"]["most_in_a_second"] <= 1
    assert report["none"]["most_in_a_second"] == 0
    assert len(report["none"]["struck"]) > 100


@pytest.mark.godot
@pytest.mark.render
def test_splashes_stay_put_when_a_gust_turns_the_rain(settings: Settings, tmp_path: Path) -> None:
    """The map of the roofs turns with the rain's slant, here in picture 12. For a frame all splashes once stood in
    wrong places."""
    gust = {**DAY, "name": "gust", "size": [320, 180], "fov": 65, "eye": [0, 1.7, 2], "look": [-15, 60], "steps": 120,
            "pictures": 24}  # fmt: skip
    _shots(settings, tmp_path, [gust])
    pictures = np.array([_grey(tmp_path, f"gust_{i}", gust)[90:] for i in range(24)])
    changes = np.abs(np.diff(pictures, axis=0)).mean(axis=(1, 2))
    assert np.median(changes) > 0.0
    assert changes.max() < 1.25 * np.median(changes), changes / np.median(changes)
