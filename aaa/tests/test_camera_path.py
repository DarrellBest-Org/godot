"""Camera paths (addons/aaa_cinematics/camera_path.gd): the pool's fly-through, played by `playtest --camera-path`."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


def _played(report: dict) -> dict:
    return json.loads((Path(report["artifacts"]) / "camera_path.json").read_text(encoding="utf-8"))


@pytest.mark.godot
def test_the_fly_through_is_smooth_hits_every_key_and_stays_clear_of_walls(settings: Settings) -> None:
    report = Platform(settings).playtest(shots=False, route=None, headless=True, camera_path="flythrough")
    assert report["status"] == "pass", report["steps"]
    path = _played(report)
    times = np.array([frame["time"] for frame in path["frames"]])
    positions = np.array([frame["position"] for frame in path["frames"]])
    forwards = np.array([frame["forward"] for frame in path["frames"]])
    assert len(path["keys"]) == 6 and not path["blocked"]
    assert times[0] == 0 and np.allclose(positions[0], path["keys"][0]["position"], atol=1e-5)
    assert np.allclose(positions[-1], path["keys"][-1]["position"], atol=1e-5)
    assert times[-1] == pytest.approx(path["seconds"]) and path["seconds"] == pytest.approx(
        path["length_m"] / path["speed"] + path["ease_seconds"], rel=1e-6
    )
    steps = np.linalg.norm(np.diff(positions, axis=0), axis=1)
    key_times = [key["time"] for key in path["keys"]]
    assert key_times[0] == 0 and key_times[-1] == pytest.approx(path["seconds"]) and key_times == sorted(key_times)
    for key in path["keys"]:  # at its time the camera is at the key, looking where the key looks
        assert np.allclose(key["pose_position"], key["position"], atol=1e-4), key["name"]
        assert np.allclose(key["pose_forward"], key["forward"], atol=1e-4), key["name"]
    # Constant speed while cruising; heading and view turn a little each frame, never jump.
    gaps = np.diff(times)
    speeds = steps / np.where(gaps > 0, gaps, np.nan)
    cruise = (times[1:] > path["ease_seconds"] + 0.1) & (times[1:] < path["seconds"] - path["ease_seconds"] - 0.1)
    cruise &= gaps > 0.005  # a near-zero frame time makes the ratio noise
    assert np.nanmin(speeds[cruise]) > 0.98 * path["speed"] and np.nanmax(speeds[cruise]) < 1.02 * path["speed"]
    turn = np.degrees(np.arccos(np.clip((forwards[1:] * forwards[:-1]).sum(axis=1), -1, 1)))
    assert (turn / np.maximum(gaps, 1e-3))[gaps > 0.005].max() < 90, "no view turns faster than 90 degrees a second"


@pytest.mark.godot
def test_a_path_through_a_wall_fails(settings: Settings) -> None:
    # The doorway key moved 3 m north, off the door: the curve from the corridor now cuts the corridor wall.
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="flythrough",
        overrides=["--aaa-set=Views/flythrough/k2_doorway:position=[-11.4, 1.7, -4.0]"],
    )
    step = next(step for step in report["steps"] if step["step"] == "camera_path")
    assert report["status"] == "fail" and not step["ok"] and step["blocked_frames"] > 0
    # It enters the corridor's north wall on the way to the moved key (k1 to k2 takes about 2 s), not elsewhere.
    assert step["first_blocked"]["collider"] == "/root/Pool/Corridor/wall_solid_2x4_007/pool_wall_solid_2x4_col0"
    assert 0.5 < step["first_blocked"]["time"] < 2.5, step


@pytest.mark.godot
def test_an_unknown_camera_path_fails(settings: Settings) -> None:
    report = Platform(settings).playtest(shots=False, route=None, headless=True, camera_path="nope")
    step = next(step for step in report["steps"] if step["step"] == "camera_path")
    assert report["status"] == "fail" and "no camera path nope" in step["reason"]


@pytest.mark.godot
@pytest.mark.render
def test_the_fly_through_records_a_clip_of_its_length(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False, route=None, camera_path="flythrough", record_fps=30, resolution=(640, 360)
    )
    assert report["status"] == "pass", report["steps"]
    path = _played(report)
    gaps = np.diff([frame["time"] for frame in path["frames"]])
    assert np.allclose(gaps[:-1], 1 / 30, atol=1e-6) and 0 < gaps[-1] <= 1 / 30  # the last frame ends the path
    assert report["recording"]["frames"] >= round(path["seconds"] * 30)


@pytest.mark.godot
def test_a_path_that_cannot_play_fails_with_its_reason(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="flythrough",
        overrides=["--aaa-set=Views/flythrough:speed=0"],
    )
    step = next(step for step in report["steps"] if step["step"] == "camera_path")
    assert report["status"] == "fail" and "speed must be above 0" in step["reason"]
