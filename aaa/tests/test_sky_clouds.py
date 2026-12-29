"""Altocumulus, storm towers and rain shafts (R9): the cloud types beside `aaa_sky`'s cumulus and cirrus."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from scipy import ndimage
from tests.test_sky import ADDON, LUMINANCE, WEATHERS, _frame, _shots

from aaa_platform.config import Settings

SMALL = {"cloud_resolution": 1024, "cloud_steps": 48, "sun_elevation": 45.0, "sun_bearing": 190.0}


def _spread(frame: np.ndarray, rows: int) -> float:
    """How uneven the sky's top `rows` are, in stops, without details finer than about 2 degrees."""
    light = frame[:rows] @ LUMINANCE
    side = max(frame.shape[1] // 32, 1)
    height, width = (n // side * side for n in light.shape)
    blocks = light[:height, :width].reshape(height // side, side, width // side, side).mean(axis=(1, 3))
    return float(np.log2(blocks).std())


def test_every_weather_property_has_a_span() -> None:
    source = (ADDON / "weather.gd").read_text(encoding="utf-8")
    listed = re.search(r"const PROPERTIES.*?= \[(.*?)\]", source, re.S)
    spans = re.search(r"const SPANS.*?= \{(.*?)\n\}", source, re.S)
    assert listed is not None and spans is not None
    properties = set(re.findall(r'&"(\w+)"', listed.group(1)))
    # Without one, a change of only that property would count as already there and never ease.
    assert properties - set(re.findall(r'&"(\w+)"', spans.group(1))) == {"visibility_km", "wind"}
    assert properties == set(re.findall(r"^@export.* var (\w+)", source, re.M))


def test_the_parameter_block_is_as_long_as_the_shaders_say() -> None:
    block = re.search(r"uniform Params \{(.*?)\n\}", (ADDON / "shaders/air.glslinc").read_text(encoding="utf-8"), re.S)
    size = re.search(r"PARAM_VECTORS := (\d+)", (ADDON / "sky_tables.gd").read_text(encoding="utf-8"))
    assert block is not None and size is not None
    assert len(re.findall(r"^\s*vec4 ", block.group(1), re.M)) == int(size.group(1))


@pytest.mark.godot
@pytest.mark.render
def test_altocumulus_covers_more_of_the_sky_and_the_sun(settings: Settings, tmp_path: Path) -> None:
    amounts = (0.0, 0.25, 0.5, 0.75, 1.0)
    base = {**SMALL, "cloud_cover": 0.0, "cirrus": 0.0, "shadow_side_km": 50.0}
    shots: list[dict[str, Any]] = [
        {"name": f"ac{a}", "size": [160, 90], "fov": 75, "look": [40, 80], "hdr": True,
         "set": {**base, "altocumulus": a}}
        for a in amounts
    ]  # fmt: skip
    report = _shots(settings, tmp_path, shots)
    open_share = [report[f"ac{a}"]["open"] for a in amounts[1:]]  # without any cloud no shadow map is drawn
    assert open_share == sorted(open_share, reverse=True), open_share
    assert open_share[0] > 0.8 and open_share[-1] < 0.1, open_share
    frames = [_frame(tmp_path, shot) for shot in shots]
    # Cloudlets are white on blue: the sky gets less blue as they fill it.
    blue = [float(np.median(f[..., 2]) / np.median(f[..., 1])) for f in frames]
    assert blue[0] > 1.4 > 1.2 > blue[-1], blue


@pytest.mark.godot
@pytest.mark.render
def test_the_moon_shines_through_altocumulus(settings: Settings, tmp_path: Path) -> None:
    night = {**SMALL, "sun_elevation": -30.0, "moon_from": 1, "moon_elevation": 40.0, "moon_bearing": 190.0,
             "light_pollution": 1.0, "cloud_cover": 0.0, "cirrus": 0.0}  # fmt: skip
    look = {"size": [96, 54], "fov": 40, "hdr": True}
    _shots(settings, tmp_path, shots := [
        {**look, "name": "toward", "look": [40, 190], "set": {**night, "altocumulus": 0.9}},
        {**look, "name": "away", "look": [40, 10], "set": {**night, "altocumulus": 0.9}},
        {**look, "name": "bare", "look": [40, 10], "set": night},
    ])  # fmt: skip
    toward, away, bare = (float(np.median(_frame(tmp_path, shot) @ LUMINANCE)) for shot in shots)
    assert toward > 2.0 * away, (toward, away)
    assert away > 1.5 * bare, (away, bare)


@pytest.mark.godot
@pytest.mark.render
def test_a_storm_is_as_uneven_as_a_photo_of_one(settings: Settings, tmp_path: Path) -> None:
    """Three views of Poly Haven's quarry_cloudy, its sun 61 degrees up: 0.5 to 0.8 stops."""
    shots = [
        {"name": f"{name}{bearing}", "size": [160, 90], "fov": 75, "look": [18, bearing], "hdr": True,
         "weather": WEATHERS.index(name), "set": {**SMALL, "sun_elevation": 61.0}}
        for name in ("storm", "overcast") for bearing in (250, 130, 10)
    ]  # fmt: skip
    _shots(settings, tmp_path, shots)
    spreads = [_spread(_frame(tmp_path, shot), 50) for shot in shots]
    assert 0.5 < np.mean(spreads[:3]) < 0.8, spreads
    # The photo's 0.64 is 1.3 times this overcast's.
    assert np.mean(spreads[:3]) > 1.25 * np.mean(spreads[3:]), spreads


@pytest.mark.godot
@pytest.mark.render
def test_rain_hangs_under_the_clouds_only(settings: Settings, tmp_path: Path) -> None:
    storm = {**SMALL, "cloud_cover": 0.8, "cloud_base_km": 1.4, "cloud_thickness_km": 5.0, "storminess": 1.0}
    shots = [
        {"name": f"{name}{rain}", "size": [160, 90], "fov": fov, "look": look, "hdr": True,
         "set": {**storm, "rain": rain}}
        for name, look, fov in (("low", [6, 200], 12), ("up", [80, 200], 20)) for rain in (0.0, 1.0)
    ]  # fmt: skip
    _shots(settings, tmp_path, shots)
    dry, wet, up_dry, up_wet = (_frame(tmp_path, shot) @ LUMINANCE for shot in shots)
    np.testing.assert_allclose(up_wet, up_dry, rtol=0.02)
    # Behind the shafts bright gaps go grey.
    hidden = np.abs(wet / dry - 1.0) > 0.05
    assert hidden.mean() > 0.25, hidden.mean()
    assert wet[hidden].mean() < 0.9 * dry[hidden].mean(), (wet[hidden].mean(), dry[hidden].mean())


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize(("cover", "resolution", "steps"), [(0.35, 1024, 48), (0.15, 2048, 224)])
def test_fair_weather_has_big_clouds_and_small_ones(
    settings: Settings, tmp_path: Path, cover: float, resolution: int, steps: int
) -> None:
    offsets = ([0, 0], [40, 90], [-70, 25])
    shots: list[dict[str, Any]] = [
        {"name": f"sizes{i}", "size": [256, 256], "fov": 110, "look": [89.9, 0], "hdr": True,
         "set": {**SMALL, "cloud_cover": cover, "cirrus": 0.0, "cloud_offset_km": offset,
                 "cloud_resolution": resolution, "cloud_steps": steps}}
        for i, offset in enumerate(offsets)
    ]  # fmt: skip
    _shots(settings, tmp_path, shots)
    areas = []
    for shot in shots:
        frame = _frame(tmp_path, shot)
        labels, _ = ndimage.label(frame[..., 0] > 0.6 * frame[..., 2])
        areas += [int(n) for n in np.bincount(labels.ravel())[1:] if n >= 40]
    small = sum(n < 1500 for n in areas)
    big = sum(n > 4000 for n in areas)
    assert big >= (2 if cover == 0.35 else 1) and small >= 3 * big, sorted(areas)


@pytest.mark.godot
@pytest.mark.render
def test_cloud_noise_repeats_without_a_seam(settings: Settings, tmp_path: Path) -> None:
    """The step across a wrap should resemble an ordinary step, even for non-power-of-two periods."""
    shot = {"name": "noise", "size": [32, 32], "fov": 60, "look": [40, 20], "noise": True, "set": SMALL}
    _shots(settings, tmp_path, [shot])
    billows = np.fromfile(tmp_path / "noise0.rgba16f", np.float16).reshape(128, 128, 128, 4)
    detail = np.fromfile(tmp_path / "noise1.rgba16f", np.float16).reshape(64, 64, 64, 4)
    weather = np.fromfile(tmp_path / "noise2.rgba16f", np.float16).reshape(2, 512, 512, 4)
    channels = [v[..., i] for v in (billows, detail) for i in range(2)]
    channels += [layer[..., i] for layer in weather for i in range(4)]
    for channel in channels:
        values = channel.astype(np.float32)
        for axis in range(values.ndim):
            lines = np.moveaxis(values, axis, 0)
            seam = np.abs(lines[0] - lines[-1]).mean()
            ordinary = np.abs(np.diff(lines, axis=0)).mean()
            assert 0.0 < seam < 2.0 * ordinary, (channel.shape, axis, seam, ordinary)
