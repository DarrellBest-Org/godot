"""AaaSky's planets, lunar eclipses, twinkling and a city on one side."""

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform import process
from aaa_platform.config import Settings
from test_sky import ADDON, CLEAR, LUMINANCE, NEW_MOON, _apart, _frame, _shots, _toward

DATA = Path(__file__).parent / "data"
PLANETS = ("mercury", "venus", "mars", "jupiter", "saturn")
# Days since noon on 1 January 2000 at midnight before, then the hours UTC at which the Earth's full shadow touches the
# moon, covers it, lets go of it and has left it, from PyEphem's sun and moon and a shadow 1.01 times the Earth's.
ECLIPSES = {
    "2025-03-14": (9203.5, 5.167, 6.442, 7.525, 8.800),
    "2025-09-07": (9380.5, 16.458, 17.517, 18.883, 19.942),
    "2026-03-03": (9557.5, 9.842, 11.075, 12.050, 13.292),
    "2028-12-31": (10591.5, 15.133, 16.275, 17.467, 18.608),
    "2029-06-26": (10768.5, 1.542, 2.525, 4.225, 5.200),
}


def _night(settings: Settings, folder: Path, asked: dict[str, Any]) -> dict[str, Any]:
    spec = folder / "ask.json"
    spec.write_text(json.dumps({"planets": [], "shadows": [], **asked}))
    probe = Path(__file__).parent / "gdscripts" / "night_clock.gd"
    game = str(settings.require_project())
    run = process.run(
        [str(settings.require_godot()), "--headless", "--path", game, "--script", str(probe), "--", str(spec)],
        timeout=120,
    )
    lines = run.lines_with("NIGHT ")
    assert lines, run.output[-2000:]
    found: dict[str, Any] = json.loads(lines[0].split("NIGHT ", 1)[1])
    return found


def test_the_sky_shader_never_reads_the_clock() -> None:
    """TIME in a sky shader makes Godot draw its reflection map again every frame: stars get the time from a texel."""
    code = re.sub(r"//.*", "", (ADDON / "shaders" / "sky.gdshader").read_text(encoding="utf-8"))
    assert re.search(r"\bTIME\b", code) is None


def test_the_moons_light_and_its_disc_share_one_shadow() -> None:
    clock = (ADDON / "night_clock.gd").read_text(encoding="utf-8")
    shader = (ADDON / "shaders" / "sky.gdshader").read_text(encoding="utf-8")
    for name in ("LIGHT", "FALL"):
        here = re.search(rf"const SHADOW_{name} := Vector4\((.*?)\)", clock)
        there = re.search(rf"const vec4 {name} = vec4\((.*?)\)", shader)
        assert here is not None and there is not None and here.group(1) == there.group(1)


@pytest.mark.godot
def test_planets_stand_and_shine_as_they_do(settings: Settings, tmp_path: Path) -> None:
    rows = np.array(json.loads((DATA / "planets.json").read_text())["rows"])
    found = _night(settings, tmp_path, {"planets": rows[:, :3].tolist()})["planets"]
    for i, name in enumerate(PLANETS):
        elevation, bearing, magnitude, from_sun = rows[:, 3 + i * 4 : 7 + i * 4].T
        ours = np.array([row[name] for row in found])
        apart = [_apart(o[:3], _toward(e, b)) for o, e, b in zip(ours, elevation, bearing, strict=True)]
        assert max(apart) < 0.1, name
        off = np.abs(ours[:, 3] - magnitude)[from_sun > 15]  # nearer the sun nobody sees them
        # PyEphem's crescents of Mercury and Venus are up to 0.6 fainter than Mallama and Hilton's, which we follow.
        assert np.median(off) < 0.2 and off.max() < (0.7 if i < 2 else 0.2), name


@pytest.mark.godot
def test_lunar_eclipses_come_when_they_come(settings: Settings, tmp_path: Path) -> None:
    minutes = np.arange(1440)
    asked = [day + minute / 1440 for day, *_ in ECLIPSES.values() for minute in minutes]
    table = np.array(_night(settings, tmp_path, {"shadows": asked})["shadows"]).reshape(len(ECLIPSES), 1440, 7)
    for (date, (_, *contacts)), day in zip(ECLIPSES.items(), table, strict=True):
        away, umbra = day[:, 0], day[:, 1]
        partial, total = minutes[away < umbra + 1] / 60, minutes[away < umbra - 1] / 60
        ours = (partial[0], total[0], total[-1], partial[-1])
        assert np.abs(np.array(ours) - contacts).max() * 60 < 6, date
        darkest = day[away.argmin(), 3:]
        assert darkest[1] < 3e-4 and darkest[3] > 2 * darkest[1] > 3 * darkest[0], "dim and copper"


@pytest.mark.godot
@pytest.mark.render
def test_an_eclipsed_moon_is_copper_and_gives_no_light(settings: Settings, tmp_path: Path) -> None:
    place = {"year": 2025, "month": 3, "day": 14, "utc_offset": 0, "latitude": 34.05, "longitude": -118.25}
    hours = {"before": 3.5, "total": 6.98}
    shots = [
        {"name": name, "size": [96, 96], "fov": 1.0, "look": [1, 0], "hdr": True,
         "set": {**CLEAR, **place, "hour": hour}}
        for name, hour in hours.items()
    ]  # fmt: skip
    where = _shots(settings, tmp_path, shots)
    for shot in shots:
        x, y, z = where[shot["name"]]["moon"]
        shot["look"] = [float(np.degrees(np.arcsin(y))), float(np.degrees(np.arctan2(x, -z)) % 360)]
    report = _shots(settings, tmp_path, shots)
    full, dark = (np.median(_frame(tmp_path, shot)[36:60, 36:60].reshape(-1, 3), 0) for shot in shots)
    assert full[0] / full[2] < 2.2 and dark[0] > 3 * dark[1] > 3 * dark[2]
    assert report["total"]["eclipsed"] > 0.999 and report["before"]["eclipsed"] == 0
    light = [report[name]["moonlight"] / report[name]["brighter"] for name in hours]
    assert light[1] < light[0] * 1e-3


@pytest.mark.godot
@pytest.mark.render
def test_stars_twinkle_more_near_the_horizon(settings: Settings, tmp_path: Path) -> None:
    stars = {"vega": (82.96, 314.39), "antares": (19.47, 215.91)}  # PyEphem 4
    shots = [
        {"name": f"{star}{i}", "size": [32, 32], "fov": 2, "look": look, "hdr": True, "frames": 2,
         "set": {**CLEAR, **NEW_MOON, "light_pollution": 1.0}, **({"twinkle": 0.083} if i else {})}
        for star, look in stars.items() for i in range(25)
    ]  # fmt: skip
    _shots(settings, tmp_path, shots)
    spread = {}
    for star in stars:
        frames = [_frame(tmp_path, shot) @ LUMINANCE for shot in shots if shot["name"].startswith(star)]
        light = np.array([(frame - np.median(frame))[8:24, 8:24].sum() for frame in frames])
        assert light[1:].mean() == pytest.approx(light[0], rel=0.15), "no light is won or lost"
        spread[star] = float((light[1:] / light[0]).std())
    assert 0.04 < spread["vega"] < 0.16 and spread["antares"] > spread["vega"] * 1.5, spread


@pytest.mark.godot
@pytest.mark.render
def test_a_city_glows_on_its_own_side(settings: Settings, tmp_path: Path) -> None:
    common = {"size": [32, 32], "fov": 10, "hdr": True}
    base = {
        **CLEAR,
        **NEW_MOON,
        "visibility_km": 30.0,
        "star_strength": 0.0,
        "city_bearing": 90.0,
        "light_pollution": 7.0,
    }
    looks = {"up": [89.5, 0], "toward": [10, 90], "away": [10, 270]}
    shots = [
        {**common, "name": f"{look}{share}", "look": looks[look], "set": {**base, "city_share": share}}
        for share in (0.0, 1.0) for look in looks
    ]  # fmt: skip
    _shots(settings, tmp_path, shots)
    light = {shot["name"]: float(np.median(_frame(tmp_path, shot) @ LUMINANCE)) for shot in shots}
    assert light["up1.0"] == pytest.approx(light["up0.0"], rel=0.05)  # still Bortle's scale
    assert light["toward0.0"] == pytest.approx(light["away0.0"], rel=0.02)
    assert light["toward1.0"] > 2.5 * light["away1.0"]
