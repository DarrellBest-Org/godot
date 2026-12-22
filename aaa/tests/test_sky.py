"""The physical sky (R9, R8): `addons/aaa_sky` against measured skies and against the spectral model it is fitted to."""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform import sky_spectral
from aaa_platform.config import Settings
from aaa_platform.service import Platform

ADDON = Path(__file__).parents[1] / "game" / "addons" / "aaa_sky"
PHOTOS = json.loads((Path(__file__).parent / "data" / "sky_photos.json").read_text())["skies"]
LUMINANCE = np.array([0.2126, 0.7152, 0.0722])


@pytest.mark.parametrize("name", PHOTOS)
def test_the_air_model_matches_a_measured_sky(name: str) -> None:
    """25 directions of a measured (HDR) clear sky, at the photo's own sun height. The photo's exposure and the day's
    haze are unknown, so each sky gets one scale and the best of eight visibilities; the shape is what is tested."""
    samples = np.array(PHOTOS[name]["samples"])
    photo = samples[:, 2:] @ LUMINANCE
    errors = []
    for visibility in (15.0, 20, 25, 32, 40, 60, 90, 150):
        air = sky_spectral.Atmosphere(sky_spectral.Air(visibility_km=visibility))
        light = air.radiance(samples[:, 0], samples[:, 1], PHOTOS[name]["sun_elevation"], steps=32)
        model = sky_spectral.spectrum_to_srgb(light) @ LUMINANCE
        stops = np.log2(photo / model)
        errors.append(float(np.abs(stops - np.median(stops)).mean()))
    # Measured: 0.10 to 0.23 stops. R9 asks for 1.
    assert min(errors) < 0.3, errors


def test_the_shaders_matrix_is_the_fitted_one() -> None:
    source = (ADDON / "sky_air.gd").read_text()
    rows = re.search(r"const MATRIX.*?= \[(.*?)\n\]", source, re.S)
    assert rows is not None
    found = np.array([[float(v) for v in row.split(",")] for row in re.findall(r"Vector4\((.*?)\)", rows.group(1))])
    np.testing.assert_allclose(found, sky_spectral.fit_matrix().T, atol=2e-6)


def test_shaders_change_with_what_they_include() -> None:
    """Godot imports a .glsl again only when that file changes, never for its includes: a project that updates would
    keep the old shader. So each include carries its file's hash in a comment above it."""
    shaders = ADDON / "shaders"
    for shader in sorted(shaders.glob("*.glsl")):
        source = shader.read_text(encoding="utf-8")
        for name in re.findall(r'^#include "(\S+)"', source, re.MULTILINE):
            stamp = (
                f"// {name} {hashlib.sha256((shaders / name).read_text(encoding='utf-8').encode()).hexdigest()[:12]}"
            )
            assert f'{stamp}\n#include "{name}"' in source, f"{shader.name}: write '{stamp}' above its include"


def _shots(settings: Settings, folder: Path, shots: list[dict[str, Any]]) -> dict[str, Any]:
    spec = folder / "spec.json"
    spec.write_text(json.dumps({"shots": shots}))
    lines = Platform(settings).build("res://addons/aaa_sky/sky_check.gd", [str(spec), str(folder)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD SKY ")).removeprefix("BUILD SKY "))
    shots_report: dict[str, Any] = report["shots"]
    return shots_report


def _frame(folder: Path, shot: dict[str, Any]) -> np.ndarray:
    width, height = shot["size"]
    return np.fromfile(folder / f"{shot['name']}.f32", np.float32).reshape(height, width, 3)


def _directions(shot: dict[str, Any]) -> np.ndarray:
    """World direction of every pixel (north -Z, east +X)."""
    width, height = shot["size"]
    x, y = np.meshgrid((np.arange(width) + 0.5) / width * 2 - 1, 1 - (np.arange(height) + 0.5) / height * 2)
    up, turn = np.radians(shot["look"])
    ahead = np.array([np.cos(up) * np.sin(turn), np.sin(up), -np.cos(up) * np.cos(turn)])
    right = np.cross(ahead, [0.0, 1.0, 0.0])
    right /= np.linalg.norm(right)
    above = np.cross(right, ahead)
    tangent = np.tan(np.radians(shot["fov"] / 2))
    rays = ahead + (x * tangent * width / height)[..., None] * right + (y * tangent)[..., None] * above
    return np.asarray(rays / np.linalg.norm(rays, axis=-1, keepdims=True))


def _white(kelvin: float) -> np.ndarray:
    x = 0.244063 + 99.11 / kelvin + 2.9678e6 / kelvin**2 - 4.6070e9 / kelvin**3
    y = -3 * x * x + 2.87 * x - 0.275
    return np.asarray(sky_spectral._XYZ_TO_SRGB @ np.array([x / y, 1.0, (1 - x - y) / y]))


@pytest.mark.godot
@pytest.mark.render
def test_the_rendered_sky_and_sun_match_the_spectral_model(settings: Settings, tmp_path: Path) -> None:
    clear = {"cloud_cover": 0.0, "cirrus": 0.0}
    shots = [
        {"name": f"sun{sun}", "size": [160, 160], "fov": 90, "look": [35, 240], "hdr": True,
         "set": {**clear, "sun_elevation": sun, "sun_bearing": 200.0, "visibility_km": visibility}}
        for sun, visibility in ((60, 60.0), (20, 25.0), (6, 25.0), (40, 10.0))
    ]  # fmt: skip
    report = _shots(settings, tmp_path, shots)
    for shot in shots:
        name, sun = shot["name"], shot["set"]["sun_elevation"]
        rays, frame = _directions(shot)[::8, ::8].reshape(-1, 3), _frame(tmp_path, shot)[::8, ::8].reshape(-1, 3)
        toward = np.array(report[name]["direction"])
        far = np.degrees(np.arccos(np.clip(rays @ toward, -1, 1))) > 1.0  # off the disc
        rays, frame = rays[far & (rays[:, 1] > 0.02)], frame[far & (rays[:, 1] > 0.02)]
        azimuth = np.degrees(np.arctan2(rays[:, 0], -rays[:, 2])) - 200.0
        air = sky_spectral.Atmosphere(sky_spectral.Air(visibility_km=shot["set"]["visibility_km"]))
        light = air.radiance(np.degrees(np.arcsin(rays[:, 1])), azimuth, sun, height=0.007)
        # The night's floor is the only thing the model does not have.
        model = sky_spectral.spectrum_to_srgb(light) * np.pi / _white(5500.0)
        stops = np.log2(frame @ LUMINANCE / (model @ LUMINANCE))
        assert np.abs(stops).max() < 0.1, (name, np.abs(stops).max())
        ground = sky_spectral.spectrum_to_srgb(air.sunlight(sun, 0.007)) / _white(5500.0)
        np.testing.assert_allclose(report[name]["sun"], ground, atol=0.01, err_msg=name)


@pytest.mark.godot
@pytest.mark.render
def test_cloud_cover_hides_that_share_of_the_sky_and_shades_the_sun(settings: Settings, tmp_path: Path) -> None:
    small = {"cirrus": 0.0, "cloud_resolution": 1024, "cloud_steps": 32, "shadow_side_km": 50.0, "sun_elevation": 89.0}
    covers = (0.2, 0.5, 0.8, 1.0)
    report = _shots(settings, tmp_path, [
        {"name": f"cover{cover}", "size": [32, 32], "fov": 60, "look": [40, 20], "set": {**small, "cloud_cover": cover}}
        for cover in covers
    ])  # fmt: skip
    for cover in covers:
        assert 1.0 - report[f"cover{cover}"]["open"] == pytest.approx(cover, abs=0.04)
    # Overcast: next to nothing of the direct sun is left.
    assert report["cover1.0"]["shade"] < 0.12
    # The fork's engine casts the clouds' shadows; any other dims the light itself.
    assert report["cover1.0"]["casts"] or report["cover1.0"]["light"] < 0.12


@pytest.mark.godot
@pytest.mark.render
def test_drifting_clouds_end_up_where_a_fresh_drawing_puts_them(settings: Settings, tmp_path: Path) -> None:
    common = {"size": [320, 180], "fov": 60, "look": [40, 20], "hdr": True,
              "set": {"cirrus": 0.0, "cloud_cover": 0.4, "cloud_resolution": 1024, "wind": [20.0, 0.0]}}  # fmt: skip
    shots = [
        {**common, "name": "start"},
        {**common, "name": "drifted", "run": 130},  # past two domes and into the fade to the next
        {**common, "name": "redrawn", "run": 130, "redraw": True},
    ]
    _shots(settings, tmp_path, shots)
    start, drifted, redrawn = (_frame(tmp_path, shot) @ LUMINANCE for shot in shots)
    moved = np.abs(start - redrawn).mean()
    assert np.abs(drifted - redrawn).mean() < 0.4 * moved


@pytest.mark.godot
@pytest.mark.render
def test_clouds_shade_the_ground_they_stand_before(settings: Settings, tmp_path: Path) -> None:
    """The plain from above, under two suns and from sea level and 900 m: it must be lit where the sky says that the
    sun gets through, and dark where it does not. Needs the fork's engine."""
    size, fov, height = 128, 110.0, 800.0
    pixels = np.arange(4, size, 8)
    metres = ((pixels + 0.5) / size * 2 - 1) * np.tan(np.radians(fov / 2)) * height
    places = [[float(x), float(z)] for z in metres for x in metres]
    shot: dict[str, Any] = {"size": [size, size], "fov": fov, "look": [-90, 0], "eye": height, "ground": True}
    shot |= {"hdr": True, "places": places}
    sky = {"cloud_cover": 0.45, "cirrus": 0.0, "visibility_km": 150.0}
    shots = [
        shot | {"name": "high", "set": sky | {"sun_elevation": 50, "cloud_offset_km": [2.1, 3.0]}},
        shot | {"name": "low", "set": sky | {"sun_elevation": 28, "sun_bearing": 60, "origin_height_m": 900}},
    ]
    report = _shots(settings, tmp_path, shots)
    if not report["high"]["casts"]:
        pytest.skip("this engine has no DirectionalLight3D.projector_area")
    for shot in shots:
        share = np.array(report[shot["name"]]["places"])
        ground = (_frame(tmp_path, shot) @ LUMINANCE)[np.ix_(pixels, pixels)].ravel()
        lit, dark = share > 0.9, share < 0.1
        assert min(lit.sum(), dark.sum()) >= 12, (shot["name"], lit.sum(), dark.sum())
        # Hills and posts stand on a little of the plain, so a few places may differ.
        between = np.sqrt(np.median(ground[lit]) * np.median(ground[dark]))
        assert np.median(ground[lit]) > 2 * np.median(ground[dark])
        assert (ground[lit] > between).mean() > 0.95 and (ground[dark] < between).mean() > 0.95, shot["name"]


@pytest.mark.godot
@pytest.mark.render
def test_far_hills_fade_into_the_sky_behind_them(settings: Settings, tmp_path: Path) -> None:
    def shot(name: str, km: float, ground: bool, haze: bool = True) -> dict[str, Any]:
        clear = {"cloud_cover": 0.0, "cirrus": 0.0, "sun_elevation": 35.0, "visibility_km": km, "haze_enabled": haze}
        return {"name": name, "size": [320, 180], "fov": 20, "look": [2, 20], "hdr": True, "ground": ground,
                "set": clear}  # fmt: skip

    visibilities = (200.0, 20.0, 1.5)
    shots = [shot("bare", 20.0, True, haze=False)]
    for km in visibilities:
        shots += [shot(f"land{km}", km, True), shot(f"sky{km}", km, False)]
    _shots(settings, tmp_path, shots)
    frames = {s["name"]: _frame(tmp_path, s) @ LUMINANCE for s in shots}
    # Hills: above the horizon, and not sky when nothing hides them. They stand 0.6 to 31 km away.
    hills = (_directions(shots[0])[..., 1] > 0.004) & (np.abs(frames["bare"] / frames["sky20.0"] - 1) > 0.02)
    assert hills.mean() > 0.05
    contrast = [float(np.median(np.abs(frames[f"land{km}"] / frames[f"sky{km}"] - 1)[hills])) for km in visibilities]
    bare = float(np.median(np.abs(frames["bare"] / frames["sky20.0"] - 1)[hills]))
    assert contrast[0] > contrast[1] > contrast[2], (bare, contrast)
    assert bare > contrast[1]
    # Koschmieder: 0.21 of the contrast is left at 0.6 km, where the nearest hills stand, and none farther off.
    assert contrast[2] < 0.4 * contrast[0], (bare, contrast)


@pytest.mark.godot
@pytest.mark.render
def test_the_clock_puts_the_sun_where_it_stands(settings: Settings, tmp_path: Path) -> None:
    """Los Angeles at the June solstice: solar noon comes 53 min after the zone's (the place is 13.25 degrees west of
    the summer clock's meridian) plus 1.8 min for the equation of time, at 90 - 34.05 + 23.44 degrees, due south."""
    clock = {"sun_from": 1, "year": 2026, "month": 6, "day": 21, "cloud_cover": 0.0, "cirrus": 0.0}
    noon = 12.0 + (53.0 + 1.8) / 60.0
    report = _shots(settings, tmp_path, [
        {"name": str(offset), "size": [16, 16], "fov": 60, "look": [40, 20], "set": {**clock, "hour": noon + offset}}
        for offset in (-6.0, 0.0, 6.0)
    ])  # fmt: skip
    x, y, z = report["0.0"]["direction"]
    assert np.degrees(np.arcsin(y)) == pytest.approx(79.39, abs=0.03)
    assert z > 0 and abs(np.degrees(np.arctan2(x, z))) < 0.6
    morning, evening = report["-6.0"]["direction"], report["6.0"]["direction"]
    assert morning[0] > 0.8 and evening[0] < -0.8  # east, then west
    # Six hours either side of noon: sin(elevation) = sin(latitude) sin(declination).
    expected = np.degrees(np.arcsin(np.sin(np.radians(34.05)) * np.sin(np.radians(23.44))))
    assert np.degrees(np.arcsin(morning[1])) == pytest.approx(expected, abs=0.05)
