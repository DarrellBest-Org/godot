"""The haze of `addons/aaa_sky`: shafts of light under broken clouds, transparent surfaces, and a day without a jump."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform, pair_pop
from test_sky import LUMINANCE, _directions, _frame, _shots

CLOUDS = {"cloud_resolution": 1024, "cloud_steps": 48, "cirrus": 0.0, "sun_bearing": 200.0}
BROKEN = {**CLOUDS, "cloud_cover": 0.5, "cloud_offset_km": [5, 3], "sun_elevation": 20.0, "haze_height_km": 1.5}


def join_shots() -> list[dict[str, Any]]:
    common = {"size": [320, 180], "fov": 30, "look": [4, 200], "hdr": True, "eye": 30}
    return [
        {**common, "name": f"{kind}{cover}", "ground": kind == "land",
         "set": {**BROKEN, "visibility_km": 5.0, "cloud_cover": cover}}
        for cover in (0.0, 0.5) for kind in ("land", "sky")
    ]  # fmt: skip


def turn_shots() -> list[dict[str, Any]]:
    common = {"size": [320, 180], "fov": 65, "hdr": True, "eye": 30, "set": {**BROKEN, "visibility_km": 20.0}}
    return [{**common, "name": f"turn{i}", "look": [18, 200 + 0.7 * i]} for i in range(4)]


def pane_shots() -> list[dict[str, Any]]:
    clear = {**CLOUDS, "cloud_cover": 0.0, "sun_elevation": 35.0, "visibility_km": 20.0}
    common = {"size": [320, 180], "fov": 40, "look": [3, 150], "hdr": True, "ground": True, "eye": 60, "frames": 5,
              "set": clear}  # fmt: skip
    panes = {"solid": [3000, 1.0, False], "own": [3000, 0.5, True], "behind": [3000, 0.5, False]}
    return [{**common, "name": "none"}, *({**common, "name": name, "pane": pane} for name, pane in panes.items())]


def join_gap(folder: Path) -> dict[float, float]:
    """How far, in stops, hills 6 km away and more (all haze at 5 km of visibility) are from the sky behind them."""
    shots = join_shots()
    gaps = {}
    for cover in (0.0, 0.5):
        land, sky = (_frame(folder, s) @ LUMINANCE for s in shots if s["name"] in (f"land{cover}", f"sky{cover}"))
        up = np.degrees(np.arcsin(_directions(shots[0])[..., 1]))
        differs = np.abs(np.log2(land / sky))
        gaps[cover] = float(np.median(differs[(up > 2.0) & (up < 3.0)]))
    return gaps


def turn_change(folder: Path) -> float:
    """How much, in stops, the same directions of the open sky change when the camera turns: the 99th percentile."""
    from scipy.ndimage import map_coordinates

    shots = turn_shots()
    first = _frame(folder, shots[0]) @ LUMINANCE
    rays = _directions(shots[0])
    height, width = first.shape
    worst = 0.0
    for shot in shots[1:]:
        turned = _directions(shot)
        middle = turned[height // 2 - 1 : height // 2 + 1, width // 2 - 1 : width // 2 + 1].mean(axis=(0, 1))
        middle /= np.linalg.norm(middle)
        right = np.cross(middle, [0.0, 1.0, 0.0])
        right /= np.linalg.norm(right)
        below = np.cross(middle, right)
        scale = height / 2 / np.tan(np.radians(shot["fov"] / 2))
        depth = rays @ middle
        x = rays @ right / depth * scale + width / 2 - 0.5
        y = rays @ below / depth * scale + height / 2 - 0.5
        other = map_coordinates(_frame(folder, shot) @ LUMINANCE, [y, x], order=1, mode="nearest")
        inside = (x > 1) & (x < width - 2) & (y > 1) & (y < height - 2) & (rays[..., 1] > 0.05)
        # Edges of clouds move by parts of a pixel; the haze is smooth, so only smooth places count.
        rough = np.hypot(*np.gradient(np.log2(first))) > 0.03
        worst = max(worst, float(np.percentile(np.abs(np.log2(other / first))[inside & ~rough], 99)))
    return worst


def pane_gap(folder: Path) -> dict[str, float]:
    """How far, in stops, half a pane over the view is from half of a solid pane and half of the view without one."""
    frames = {s["name"]: _frame(folder, s)[:95, 10:140] @ LUMINANCE for s in pane_shots()}
    wanted = 0.5 * (frames["none"] + frames["solid"])
    return {name: float(np.abs(np.log2(frames[name] / wanted)).mean()) for name in ("own", "behind")}


@pytest.mark.godot
@pytest.mark.render
def test_shafts_go_on_from_the_hills_into_the_sky(settings: Settings, tmp_path: Path) -> None:
    _shots(settings, tmp_path, join_shots())
    gaps = join_gap(tmp_path)
    assert gaps[0.5] < gaps[0.0] + 0.05, gaps


@pytest.mark.godot
@pytest.mark.render
def test_shafts_stand_still_when_the_camera_turns(settings: Settings, tmp_path: Path) -> None:
    shots = turn_shots()
    _shots(settings, tmp_path, shots)
    assert _frame(tmp_path, shots[0]).min() > 0.0, "below the horizon the shadows once took more than there was"
    assert turn_change(tmp_path) < 0.06


def ray_shots() -> list[dict[str, Any]]:
    """Small clouds before a sun 5 degrees up, with and without contrast between light and shade in the air."""
    clouds = {
        **CLOUDS,
        "cloud_base_km": 2.8,
        "cloud_thickness_km": 0.5,
        "cloud_size_km": 1.0,
        "cloud_detail_km": 0.4,
        "weather_size_km": 9.0,
        "cloud_cover": 0.18,
        "cloud_offset_km": [3, 6],
        "sun_elevation": 5.0,
        "visibility_km": 30.0,
        "haze_height_km": 2.2,
    }
    return [
        {
            "name": f"rays{strength}",
            "size": [480, 270],
            "fov": 50,
            "look": [14, 200],
            "hdr": True,
            "eye": 30,
            "set": {**clouds, "shaft_strength": strength},
        }
        for strength in (0.0, 2.0)
    ]


def ray_profile(folder: Path) -> np.ndarray:
    """Stops that the shafts add to the sky in each direction round the sun, half a degree apart, 10 to 20 degrees
    from it: a ray is brighter over that whole length."""
    without, rays = ray_shots()
    stops = np.log2(_frame(folder, rays) @ LUMINANCE) - np.log2(_frame(folder, without) @ LUMINANCE)
    pixel = np.tan(np.radians(25.0)) / 135.0
    turn, away = np.meshgrid(
        np.radians(np.arange(-70.0, 70.0, 0.5)), np.tan(np.radians(np.arange(10.0, 20.0, 0.25))) / pixel
    )
    sun = 135.0 + np.tan(np.radians(9.0)) / pixel
    rows, columns = (sun - away * np.cos(turn)).astype(int), (240.0 + away * np.sin(turn)).astype(int)
    seen = (rows >= 0) & (columns >= 0) & (columns < 480)
    ring = np.where(seen, stops[np.clip(rows, 0, 269), np.clip(columns, 0, 479)], np.nan)
    profile: np.ndarray = np.nanmedian(ring, axis=0)
    return profile


@pytest.mark.godot
@pytest.mark.render
def test_small_clouds_before_a_low_sun_spread_a_fan_of_rays(settings: Settings, tmp_path: Path) -> None:
    _shots(settings, tmp_path, ray_shots())
    for shot in ray_shots():
        assert _frame(tmp_path, shot).min() > 0.0, "the shade once took all red light off clouds near the sun"
    profile = ray_profile(tmp_path)
    rays = int(
        ((profile[1:-1] > profile[:-2]) & (profile[1:-1] >= profile[2:]) & (profile[1:-1] > profile.mean())).sum()
    )
    assert profile.max() - profile.min() > 0.2, profile
    assert rays >= 5, profile


@pytest.mark.godot
@pytest.mark.render
def test_a_transparent_material_can_take_its_own_haze(settings: Settings, tmp_path: Path) -> None:
    _shots(settings, tmp_path, pane_shots())
    gap = pane_gap(tmp_path)
    assert gap["own"] < 0.01 < gap["behind"], gap


@pytest.mark.godot
@pytest.mark.render
def test_a_day_passes_without_a_jump(settings: Settings, tmp_path: Path) -> None:
    report = Platform(settings).sky_day(frames=40, out=str(tmp_path / "day"))
    names = [burst["name"] for burst in report["bursts"]]
    assert names == ["sun_takes_over", "sunrise", "moonset", "noon", "sunset", "moon_takes_over"]
    assert report["pop"] < 0.02


def test_pair_pop_names_the_worst_pair() -> None:
    found = pair_pop([0.99, 0.99, 0.9, 0.99])
    assert found["pop"] == pytest.approx(0.09) and found["worst_pair"] == [2, 3]


@pytest.mark.parametrize("flash", [None, 5])
def test_a_flash_in_the_day_is_found(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, flash: int | None
) -> None:
    platform = Platform(settings)

    def film(script: str, args: list[str], **_: Any) -> dict[str, Any]:
        shot = json.loads(Path(args[0]).read_text())["shots"][0]
        rng = np.random.default_rng(1)
        picture = rng.integers(20, 90, (45, 80, 3))
        paths = []
        for i in range(shot["film"]["pictures"]):
            brighter = 40 if flash is not None and i >= flash else 0
            path = Path(args[1]) / f"day_sunset_{i:04d}.png"
            Image.fromarray((picture + brighter).astype(np.uint8)).save(path)
            paths.append(str(path))
        bursts = [{"name": "sunset", "hour": 18.0, "pictures": paths}]
        return {"lines": ["BUILD SKY " + json.dumps({"shots": {"day": {"bursts": bursts}}})]}

    monkeypatch.setattr(platform.godot, "run_script", film)
    report = platform.sky_day(frames=10, out=str(tmp_path / "day"))
    if flash is None:
        assert report["pop"] == 0.0 and report["step"] == 0.0
    else:
        assert report["bursts"][0]["worst_pair"] == [4, 5] and report["pop"] > 0.02 and report["step"] > 5.0


@pytest.mark.parametrize("wrong", [{"date": "today"}, {"frames": 2}, {"day_seconds": 0.0}])
def test_a_day_refuses_nonsense(settings: Settings, wrong: dict[str, Any]) -> None:
    with pytest.raises(AaaError):
        Platform(settings).sky_day(**wrong)
