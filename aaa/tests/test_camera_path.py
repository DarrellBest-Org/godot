"""Camera paths (addons/aaa_cinematics/camera_path.gd): the pool's fly-through, played by `playtest --camera-path`,
and sequences of them (camera_sequence.gd): the pool's trailer, with its cuts, zooms, focus pull, shot lengths,
holds and takes, and trailers:
clips cut to the path's own frames, with pre-roll frames at each cut."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli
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


@pytest.mark.godot
def test_the_trailer_cuts_between_its_shots_zooms_and_pulls_focus(settings: Settings) -> None:
    report = Platform(settings).playtest(shots=False, route=None, headless=True, camera_path="trailer")
    assert report["status"] == "pass", report["steps"]
    played = _played(report)
    assert [shot["path"] for shot in played["shots"]] == [
        "s1_push_in",
        "s2_focus_pull",
        "s3_rise",
        "s4_sunlight",
        "s5_shadows",
        "s6_pull_back",
    ]
    assert played["seconds"] == pytest.approx(30.0, abs=1e-4)  # the trailer is 30 s (G18's acceptance line)
    assert not played["blocked"] and played["seconds"] == pytest.approx(sum(s["seconds"] for s in played["shots"]))
    by_shot = {
        shot["path"]: [frame for frame in played["frames"] if frame["shot"] == shot["path"]] for shot in played["shots"]
    }
    assert [frame["shot"] for frame in played["frames"]] == [f["shot"] for frames in by_shot.values() for f in frames]
    for shot in played["shots"]:  # every shot runs from its first key to its last, on the sequence's clock
        frames = by_shot[shot["path"]]
        keys = [key for key in played["keys"] if key["shot"] == shot["path"]]
        assert frames[0]["time"] == pytest.approx(shot["start"]) and keys[0]["time"] == pytest.approx(shot["start"])
        assert frames[-1]["time"] == pytest.approx(shot["start"] + shot["seconds"])
        assert np.allclose(frames[0]["position"], keys[0]["position"], atol=1e-4)
        assert np.allclose(frames[-1]["position"], keys[-1]["position"], atol=1e-4)
        assert frames[0]["fov"] == pytest.approx(keys[0]["fov"]) and frames[-1]["fov"] == pytest.approx(keys[-1]["fov"])
    # The cuts: one frame is the last pose of a shot, the next the first pose of the following one, metres away.
    cut = np.subtract(by_shot["s2_focus_pull"][0]["position"], by_shot["s1_push_in"][-1]["position"])
    assert np.linalg.norm(cut) > 10
    # Zooms run one way, a little each frame: the push in widens 38 to 62 degrees, the rise tightens 68 to 48.
    push = np.array([frame["fov"] for frame in by_shot["s1_push_in"]])
    rise = np.array([frame["fov"] for frame in by_shot["s3_rise"]])
    assert push[0] == pytest.approx(38) and push[-1] == pytest.approx(62) and (np.diff(push) >= 0).all()
    assert rise[0] == pytest.approx(68) and rise[-1] == pytest.approx(48) and (np.diff(rise) <= 0).all()
    assert np.abs(np.diff(push)).max() < 1.0 and np.abs(np.diff(rise)).max() < 1.0
    # The focus pull: 1.3 m (the duck) out to 9 m, and the camera's depth of field keeps that distance sharp.
    pull = by_shot["s2_focus_pull"]
    focus = np.array([frame["focus"] for frame in pull])
    assert focus[0] == pytest.approx(1.3) and focus[-1] == pytest.approx(9.0) and (np.diff(focus) >= 0).all()
    assert all(frame["sharp"][0] < frame["focus"] < frame["sharp"][1] for frame in pull)
    assert pull[0]["sharp"] == pytest.approx([1.3 * 0.75, 1.3 * 1.25])
    assert all(frame["fov"] == pytest.approx(40) for frame in pull)
    # Shots without focus keys leave depth of field off.
    assert all(frame["sharp"] == [] and frame["focus"] == 0 for frame in by_shot["s1_push_in"] + by_shot["s3_rise"])
    # A shot's length in seconds: the push in is set to 5 s, so its 3 m cruise at 3 / (5 - 1 s of ramps) m/s.
    s1, s2, s3 = played["shots"][:3]
    assert s1["seconds"] == pytest.approx(5.0, abs=1e-6) and s1["speed"] == pytest.approx(0.75, rel=1e-6)
    # A hold: the camera stays on the duck for its first second, lens and all, then eases away from a standstill.
    start = np.array(next(key["position"] for key in played["keys"] if key["name"] == "a_duck"))
    moved = np.array([np.linalg.norm(np.subtract(frame["position"], start)) for frame in pull])
    since = np.array([frame["time"] - s2["start"] for frame in pull])
    assert [key["hold"] for key in played["keys"] if key["shot"] == "s2_focus_pull"] == [1.0, 0.0]
    assert (moved[since <= 1.0] < 1e-6).all() and since[since <= 1.0][-1] > 0.9 and (focus[since <= 1.0] == 1.3).all()
    # Its 5.15 s: the 1 s hold, then the move at very nearly the 0.25 m/s it was written with, ramps included.
    assert s2["seconds"] == pytest.approx(5.15, abs=1e-6) and s2["speed"] == pytest.approx(0.25, rel=0.01)
    assert s2["seconds"] == pytest.approx(1.0 + s2["length_m"] / s2["speed"] + 1.0)
    first_step = moved[since > 1.0][0]
    # Under a tenth of a cruise step (0 when the frame falls on the hold's end): no jump out of the hold.
    assert first_step < 0.1 * 0.25 * np.median(np.diff(since)) and moved[-1] > 0.5
    # Without a `take`, a shot plays itself; its other takes do not play.
    assert s3["take"] == "" and "s3_descend" not in {frame["shot"] for frame in played["frames"]}


@pytest.mark.godot
def test_a_key_with_a_bad_fov_fails_with_its_shot_and_key(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="trailer",
        overrides=["--aaa-set=Views/trailer/s3_rise/b_deck:metadata/fov=0"],
    )
    step = next(step for step in report["steps"] if step["step"] == "camera_path")
    assert report["status"] == "fail" and "shot s3_rise: key b_deck: fov must be 1 to 179" in step["reason"]


@pytest.mark.godot
def test_keys_without_a_value_hold_the_one_before_and_equal_keys_do_not_drift(settings: Settings) -> None:
    # The 6-key fly-through with fov on four keys only: k1 has none (starts at k2's), k3 has none (holds k2's),
    # k4 is far wider, so an unclamped cubic would dip under 50 between k2 and k3.
    keyed = {"k2_doorway": 50.0, "k4_over_basin": 90.0, "k5_shadows": 20.0, "k6_basin_backlit": 20.0}
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="flythrough",
        overrides=[f"--aaa-set=Views/flythrough/{key}:metadata/fov={fov}" for key, fov in keyed.items()],
    )
    assert report["status"] == "pass", report["steps"]
    played = _played(report)
    at = {key["name"]: key["time"] for key in played["keys"]}
    fov = np.array([frame["fov"] for frame in played["frames"]])
    times = np.array([frame["time"] for frame in played["frames"]])
    assert np.allclose(fov[times <= at["k3_sunlight"]], 50.0, atol=1e-4)  # start fill, then the hold: no drift
    rising = fov[(times >= at["k3_sunlight"]) & (times <= at["k4_over_basin"])]
    falling = fov[(times >= at["k4_over_basin"]) & (times <= at["k5_shadows"])]
    assert (np.diff(rising) >= 0).all() and rising[-1] == pytest.approx(90.0, abs=0.5)
    assert (np.diff(falling) <= 0).all() and falling.min() >= 20.0
    assert np.allclose(fov[times >= at["k5_shadows"]], 20.0, atol=1e-4)
    assert [key["fov"] for key in played["keys"]] == pytest.approx([50, 50, 50, 90, 20, 20])


@pytest.mark.godot
def test_a_hold_in_the_middle_of_a_path_stops_there_and_seconds_still_sets_the_length(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="flythrough",
        overrides=[
            "--aaa-set=Views/flythrough:seconds=30",
            "--aaa-set=Views/flythrough/k4_over_basin:metadata/hold=2.5",
            "--aaa-set=Views/flythrough/k6_basin_backlit:metadata/hold=1.0",  # a hold on the last key ends the path
        ],
    )
    assert report["status"] == "pass", report["steps"]
    played = _played(report)
    assert played["seconds"] == pytest.approx(30.0, abs=1e-4) and played["frames"][-1]["time"] == pytest.approx(
        30.0, abs=1e-4
    )
    key = next(key for key in played["keys"] if key["name"] == "k4_over_basin")
    times = np.array([frame["time"] for frame in played["frames"]])
    positions = np.array([frame["position"] for frame in played["frames"]])
    held = (times >= key["time"]) & (times <= key["time"] + 2.5)
    assert times[held][-1] - times[held][0] > 2.5 - 2 * np.diff(times).max()  # frames across the whole 2.5 s
    assert np.allclose(positions[held], key["position"], atol=1e-4) and np.allclose(
        key["pose_position"], key["position"], atol=1e-4
    )
    # It eases to the stop and away: the steps next to the hold are small, the cruise is at one speed on both sides.
    gaps = np.diff(times)
    timed = gaps > 0.005  # a near-zero frame time makes the ratio noise
    steps = np.linalg.norm(np.diff(positions, axis=0), axis=1) / np.where(timed, gaps, 1.0)
    cruise = played["speed"]
    before, after = np.flatnonzero(held)[0], np.flatnonzero(held)[-1]
    assert timed[before - 1] and timed[after] and steps[before - 1] < 0.1 * cruise and steps[after] < 0.1 * cruise
    assert steps[timed].max() == pytest.approx(cruise, rel=0.05)
    for window in (
        timed & (times[1:] < key["time"] - 1.0) & (times[1:] > 1.0),
        timed & (times[1:] > key["time"] + 3.5) & (times[1:] < 28.0),
    ):
        assert window.sum() > 30 and np.allclose(steps[window], cruise, rtol=0.05)
    # The hold on the last key: the camera is there for the final second.
    assert (times >= 29.0).sum() > 5 and np.allclose(
        positions[times >= 29.0], played["keys"][-1]["position"], atol=1e-4
    )
    # The path still ends on its last key, having passed every key at its place.
    assert np.allclose(positions[-1], played["keys"][-1]["position"], atol=1e-4)
    assert all(np.allclose(k["pose_position"], k["position"], atol=1e-3) for k in played["keys"])


@pytest.mark.godot
def test_a_take_plays_in_place_of_its_shot(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="trailer",
        overrides=["--aaa-set=Views/trailer/s3_rise:metadata/take=s3_descend"],
    )
    assert report["status"] == "pass", report["steps"]
    played = _played(report)
    assert [(shot["path"], shot["take"]) for shot in played["shots"][:3]] == [
        ("s1_push_in", ""),
        ("s2_focus_pull", ""),
        ("s3_rise", "s3_descend"),
    ]
    third = [frame for frame in played["frames"] if frame["shot"] == "s3_rise"]
    assert played["shots"][2]["seconds"] == pytest.approx(6.0, abs=1e-6) and not played["blocked"]
    assert np.allclose(third[0]["position"], [-2.0, 3.2, 0.0], atol=1e-4)  # the take's first key, not the rise's
    assert np.allclose(third[-1]["position"], [2.5, 1.0, -1.3], atol=1e-4)
    assert {key["name"] for key in played["keys"] if key["shot"] == "s3_rise"} == {"a_high", "b_low"}


@pytest.mark.godot
@pytest.mark.parametrize(
    ("override", "reason"),
    [
        ("Views/trailer/s3_rise:metadata/take=nope", "shot s3_rise: no take nope (its takes: s3_descend)"),
        ("Views/trailer/s3_descend:metadata/take_of=s9", "take s3_descend: there is no shot s9"),
        ("Views/trailer/s2_focus_pull:seconds=0.5", "shot s2_focus_pull: seconds (0.5) must be longer than the holds"),
        (
            "Views/trailer/s2_focus_pull/b_hall:metadata/hold=-1",
            "shot s2_focus_pull: key b_hall: hold must be 0 s or above",
        ),
        (
            "Views/trailer/s2_focus_pull/b_hall:metadata/hold=inf",
            "shot s2_focus_pull: key b_hall: hold must be 0 s or above",
        ),
        ("Views/trailer/s3_rise:metadata/take=2", "shot s3_rise: no take 2 (its takes: s3_descend)"),
        ("Views/trailer/s3_descend:metadata/take_of=../flythrough", "take s3_descend: there is no shot ../flythrough"),
        ("Views/trailer/s2_focus_pull:seconds=-1", "shot s2_focus_pull: seconds must be 0 (use speed) or above"),
        ("Views/trailer/s2_focus_pull:ease_seconds=-1", "shot s2_focus_pull: ease_seconds must be 0 or above"),
        ("Views/trailer/s5_shadows:shake=-1", "shot s5_shadows: shake must be 0 to 10 degrees"),
        ("Views/trailer/s5_shadows:shake=90", "shot s5_shadows: shake must be 0 to 10 degrees"),
        ("Views/trailer/s5_shadows:shake_speed=0", "shot s5_shadows: shake_speed must be above 0"),
    ],
)
def test_a_bad_take_or_timing_fails_with_its_reason(settings: Settings, override: str, reason: str) -> None:
    report = Platform(settings).playtest(
        shots=False, route=None, headless=True, camera_path="trailer", overrides=[f"--aaa-set={override}"]
    )
    step = next(step for step in report["steps"] if step["step"] == "camera_path")
    assert report["status"] == "fail" and reason in step["reason"], step["reason"]


@pytest.mark.godot
def test_a_handheld_shot_wanders_within_its_shake_and_the_same_way_every_run(settings: Settings) -> None:
    def play(*overrides: str) -> tuple[dict, np.ndarray, np.ndarray]:
        report = Platform(settings).playtest(
            shots=False,
            route=None,
            headless=True,
            camera_path="s5_shadows",
            overrides=[f"--aaa-set=Views/trailer/s5_shadows:{override}" for override in overrides],
        )
        assert report["status"] == "pass", report["steps"]
        played = _played(report)
        return (
            played,
            np.array([f["time"] for f in played["frames"]]),
            np.array([f["wander"] for f in played["frames"]]),
        )

    played, times, wander = play()
    frames = played["frames"]
    assert played["shots"][0]["shake"] == pytest.approx(0.4) and len(frames) > 100
    # Each frame says what the hand added (degrees of pitch, yaw, roll) and where the path alone aims.
    assert np.abs(wander[:, :2]).max() <= 0.4 + 1e-6 and np.abs(wander[:, 2]).max() <= 0.2 + 1e-6
    assert np.abs(wander[:, :2]).max() > 0.25 and np.abs(wander).mean() > 0.05  # it does wander
    # The camera really is turned by it: the angle between its aim and the path's is what pitch and yaw make.
    aim, path = np.array([f["forward"] for f in frames]), np.array([f["steady_forward"] for f in frames])
    # By the cross product: the arc cosine of two nearly equal single-precision aims is 0.02 degrees out near zero.
    off = np.degrees(np.arcsin(np.clip(np.linalg.norm(np.cross(aim, path), axis=1), 0.0, 1.0)))
    made = np.degrees(np.arccos(np.cos(np.radians(wander[:, 0])) * np.cos(np.radians(wander[:, 1]))))
    assert np.allclose(off, made, atol=0.02) and off.max() < 0.4 * np.sqrt(2) + 0.02
    # Smooth: each of pitch and yaw can turn at 0.4 x 2 pi x 0.5 x (0.65 + 0.35 x 2.3) = 1.83 degrees a second at most.
    gaps = np.diff(times)
    rate = np.abs(np.diff(wander, axis=0))[gaps > 0.002] / gaps[gaps > 0.002, None]
    assert rate.max() < 1.9, rate.max()
    # The same wander every run (frame times differ between runs: compared at this run's times), another with
    # another seed.
    _, again_times, again = play()
    _, other_times, other = play("shake_seed=7")
    for axis in range(3):
        assert np.allclose(np.interp(times, again_times, again[:, axis]), wander[:, axis], atol=0.02)
    assert np.abs(np.interp(times, other_times, other[:, 0]) - wander[:, 0]).max() > 0.2
    # Keys are reported where the path is, not where the hand put the camera.
    for key in played["keys"]:
        assert np.allclose(key["pose_forward"], key["forward"], atol=1e-3)


def _detail(image: Path, box: tuple[float, float, float, float]) -> float:
    """Mean absolute difference between neighbouring pixels in a box (shares of the frame): high when that part
    is in focus."""
    picture = Image.open(image).convert("L")
    width, height = picture.size
    corners = (int(box[0] * width), int(box[1] * height), int(box[2] * width), int(box[3] * height))
    grey = np.asarray(picture.crop(corners), dtype=np.float64)
    return float(np.abs(np.diff(grey, axis=0)).mean() + np.abs(np.diff(grey, axis=1)).mean())


def _early_pull_frame(settings: Settings, overrides: list[str]) -> Path:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="s2_focus_pull",  # a shot of a sequence is a path: it plays alone by name
        record_fps=30,
        resolution=(640, 360),
        keep_frames=True,
        overrides=overrides,
    )
    assert report["status"] == "pass", report["steps"]
    frames = sorted(Path(report["recording"]["frames_folder"]).glob("*.png"))
    # The path's fourth frame (each frame names its file by number): focus still 1.3 m.
    return frames[_played(report)["frames"][3]["drawn"]]


@pytest.mark.godot
@pytest.mark.render
def test_the_frame_after_a_cut_is_the_settled_picture(settings: Settings) -> None:
    # The trailer's second shot holds its first pose, here for 4 s, so that pose is drawn 120 times in a row: what
    # is left of the shot before it (exposure, fog and anti-aliasing history, a mirror one frame behind) shows as
    # a difference between the first of those frames and a late one.
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="trailer",
        record_fps=30,
        resolution=(640, 360),
        keep_frames=True,
        overrides=["--aaa-set=Views/trailer/s2_focus_pull/a_duck:metadata/hold=4.0"],
    )
    assert report["status"] == "pass", report["steps"]
    played = _played(report)
    frames = sorted(Path(report["recording"]["frames_folder"]).glob("*.png"))
    cut = next(frame["drawn"] for frame in played["frames"] if frame["shot"] == "s2_focus_pull")  # its file's number
    still = [frame for frame in played["frames"] if frame["shot"] == "s2_focus_pull"][:112]
    assert np.allclose([frame["position"] for frame in still], still[0]["position"], atol=1e-6)  # all one pose

    def grey(index: int) -> np.ndarray:
        return np.asarray(Image.open(frames[index]).convert("L"), dtype=np.float64)

    settled = grey(cut + 110)
    noise = float(np.abs(grey(cut + 100) - settled).mean())  # film grain and other per-frame change
    after_cut = {
        offset: round(float(np.abs(grey(cut + offset) - settled).mean()), 2)
        for offset in (0, 1, 2, 5, 10, 20, 30, 45, 60, 80)
    }
    assert float(np.abs(grey(cut - 1) - settled).mean()) > 20  # the frame before is the other shot: this is the cut
    assert noise < 1.0, noise
    if max(after_cut[0], after_cut[1], after_cut[2]) >= 3 * noise + 0.5:
        # An open defect, and the only thing let off here: every check above still fails the test. The numbers
        # (RTX 3080, 2026-12-22) are in docs/features/G18-cinematics.md. The first frame's error is in the water's
        # mirror image, the slow part is over the whole picture; the cut inside the hall (s2 to s3) is clean, and
        # it is not the mirror switching on. Delete this branch when cuts are clean.
        pytest.xfail(
            f"frames after the corridor-to-hall cut against the settled picture: {after_cut}, noise {noise:.2f}"
        )


@pytest.mark.godot
@pytest.mark.render
def test_the_focus_distance_decides_which_part_of_the_picture_is_sharp(settings: Settings) -> None:
    # The same frame twice: focused on the duck 1.3 m away as authored, and with that key's focus set to 9 m.
    on_duck = _early_pull_frame(settings, [])
    on_hall = _early_pull_frame(settings, ["--aaa-set=Views/trailer/s2_focus_pull/a_duck:metadata/focus=9.0"])
    duck, far_corner = (0.42, 0.3, 0.62, 0.62), (0.0, 0.0, 0.5, 0.25)  # the duck; the basin's far end and the hall
    # RTX 3080: the duck 5.24 against 1.88, the far corner 3.19 against 1.97.
    assert _detail(on_duck, duck) > 2 * _detail(on_hall, duck), (_detail(on_duck, duck), _detail(on_hall, duck))
    assert _detail(on_hall, far_corner) > 1.3 * _detail(on_duck, far_corner), (
        _detail(on_hall, far_corner),
        _detail(on_duck, far_corner),
    )


def _clip(clip: str) -> tuple[int, int, int]:
    """Width, height and frame count of a clip's video."""
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0", "-show_entries",
         "stream=nb_read_frames,width,height", "-of", "csv=p=0", clip],
        capture_output=True, text=True, check=True, encoding="utf-8",
    )  # fmt: skip
    width, height, frames = (int(value) for value in probe.stdout.strip().split(","))
    return width, height, frames


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.skipif(shutil.which("ffprobe") is None, reason="needs ffmpeg")
def test_a_trailer_clip_is_the_paths_own_frames_and_starts_each_shot_settled(settings: Settings) -> None:
    # The run of test_the_frame_after_a_cut_is_the_settled_picture, as a trailer: each shot's first pose is drawn
    # 90 frames before the shot starts, and the clip leaves those and the warm-up out.
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="trailer",
        camera_preroll=90,
        record_fps=30,
        resolution=(640, 360),
        keep_frames=True,
        overrides=["--aaa-set=Views/trailer/s2_focus_pull/a_duck:metadata/hold=4.0"],
    )
    assert report["status"] == "pass", report["steps"]
    played, recording = _played(report), report["recording"]
    drawn = [frame["drawn"] for frame in played["frames"]]
    # 30 s at 30 frames a second (the longer hold comes out of the shot's own 5.15 s), plus each shot's last frame
    # and the one a length that is not a whole number of frames rounds up to.
    assert played["preroll_frames"] == 90 and 900 <= len(drawn) <= 908
    # The pre-roll: 90 frames drawn before each of the 6 shots that are in no shot.
    gaps = np.diff(drawn)
    assert sorted(gaps[gaps != 1].tolist()) == [91] * 5 and recording["frames_recorded"] > drawn[-1]
    assert recording["frames_recorded"] - len(drawn) >= 6 * 90
    # The clip: the path's frames and nothing else, at the size asked for (Movie Maker's own size is the
    # project's 1280x720, whatever the run asks).
    assert recording["frames"] == len(drawn) and recording["size"] == [640, 360]
    assert _clip(recording["clip"]) == (640, 360, len(drawn))
    # The first frames after the corridor-to-hall cut are the settled picture (without pre-roll: 5 to 13 off).
    frames = sorted(Path(recording["frames_folder"]).glob("*.png"))
    cut = drawn[[frame["shot"] for frame in played["frames"]].index("s2_focus_pull")]

    def grey(index: int) -> np.ndarray:
        return np.asarray(Image.open(frames[index]).convert("L"), dtype=np.float64)

    settled = grey(cut + 110)
    noise = float(np.abs(grey(cut + 100) - settled).mean())
    after_cut = [float(np.abs(grey(cut + offset) - settled).mean()) for offset in range(3)]
    assert float(np.abs(grey(cut - 91) - settled).mean()) > 20  # before the pre-roll: the shot before
    assert noise < 1.0 and max(after_cut) < 3 * noise + 0.5, (after_cut, noise)


@pytest.mark.godot
@pytest.mark.render
def test_a_trailer_clip_starts_and_ends_on_the_paths_own_pictures_after_other_steps(settings: Settings) -> None:
    # The view shots run first, so the path takes over from a step that hands on after its frame was drawn; with
    # no pre-roll the clip's first frame must still be the path's first pose, and its last the path's last pose
    # (not the view shot before, nor the player's camera after).
    report = Platform(settings).playtest(
        shots=True,
        route=None,
        camera_path="s2_focus_pull",
        camera_preroll=0,
        record_fps=30,
        resolution=(640, 360),
        keep_frames=True,
    )
    assert report["status"] == "pass", report["steps"]
    drawn = [frame["drawn"] for frame in _played(report)["frames"]]
    files = sorted(Path(report["recording"]["frames_folder"]).glob("*.png"))
    assert report["recording"]["frames"] == len(drawn) and np.diff(drawn).tolist() == [1] * (len(drawn) - 1)

    def change(first: int, second: int) -> float:
        one, other = (np.asarray(Image.open(files[index]).convert("L"), dtype=np.float64) for index in (first, second))
        return float(np.abs(one - other).mean())

    # The shot holds its first pose for a second and eases to a stop at its end: neighbours inside it barely differ.
    assert change(drawn[0] - 1, drawn[0]) > 15 and change(drawn[0], drawn[1]) < 5, "the first frame is the path's"
    assert change(drawn[-2], drawn[-1]) < 5, "the last frame is the path's"
    assert Image.open(files[drawn[0]]).size == (640, 360)


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.skipif(
    os.environ.get("AAA_TRAILER_4K") != "1" or shutil.which("ffprobe") is None,
    reason="the 30 s 4K trailer writes about 1100 4K frames (an hour and 15 GB on an RTX 3080): set AAA_TRAILER_4K=1",
)
def test_the_30_second_trailer_renders_at_4k_from_the_cli(capsys: pytest.CaptureFixture[str]) -> None:
    # G18's acceptance line: a 30 s trailer renders at 4K from the CLI with exit code 0.
    code = cli.main(
        ["playtest", "--no-shots", "--camera-path", "trailer", "--camera-preroll", "30", "--record", "30",
         "--resolution", "3840x2160", "--timeout", "14400"]
    )  # fmt: skip
    report = json.loads(capsys.readouterr().out)
    assert code == 0 and report["status"] == "pass", report.get("steps")
    assert report["run"]["render_size"] == [3840, 2160]
    width, height, frames = _clip(report["recording"]["clip"])
    assert (width, height) == (3840, 2160) and 900 <= frames <= 908 and report["recording"]["frames"] == frames


def _off_degrees(aim: np.ndarray, wanted: np.ndarray) -> np.ndarray:
    """The angle between two sets of directions, by the cross product (exact near zero, see the handheld test)."""
    wanted = wanted / np.linalg.norm(wanted, axis=-1, keepdims=True)
    return np.degrees(np.arcsin(np.clip(np.linalg.norm(np.cross(aim, wanted), axis=-1), 0.0, 1.0)))


@pytest.mark.godot
def test_a_path_with_aim_at_keeps_a_moving_target_in_the_centre_with_a_level_horizon(settings: Settings) -> None:
    from aaa_platform import process

    probe = Path(__file__).parent / "gdscripts" / "camera_aim.gd"
    project = str(settings.require_project())
    run = process.run(
        [
            str(settings.require_godot()),
            "--headless",
            "--path",
            project,
            "--audio-driver",
            "Dummy",
            "--script",
            str(probe),
        ],
        timeout=300,
    )
    lines = run.lines_with("AIM ")
    assert lines, run.output[-2000:]
    found = json.loads(lines[-1].split("AIM ", 1)[1])
    rows = found["rows"]
    position, forward = np.array([r["position"] for r in rows]), np.array([r["forward"] for r in rows])
    right, target = np.array([r["right"] for r in rows]), np.array([r["target"] for r in rows])
    # The keys all face +X, away from the target; the camera aims at the target (0.5 m above its origin: the
    # offset) at every sample, while both move, and its horizon stays level.
    assert _off_degrees(forward, target + np.array([0, 0.5, 0]) - position).max() < 0.01
    assert (forward @ np.array([1.0, 0, 0])).max() < 0.5, "over 60 degrees from where the keys face, all the way"
    assert np.abs(right[:, 1]).max() < 1e-5, "no roll"
    assert np.ptp(target[:, 0]) > 1.9 and np.linalg.norm(position[-1] - position[0]) > 4  # both did move
    # Straight up: no level horizon exists there, the pose is still a real one (no NaN) and aims at the target.
    overhead = found["overhead"]
    assert np.isfinite(overhead["right"]).all() and np.allclose(overhead["forward"], [0, 1, 0], atol=1e-5)
    assert np.linalg.norm(overhead["right"]) == pytest.approx(1.0, abs=1e-5)
    nearly = found["nearly"]  # half a degree off vertical the horizon is level again: no jump in roll on the way up
    assert abs(nearly["right"][1]) < 1e-5 and nearly["forward"][1] == pytest.approx(np.cos(np.radians(0.5)), abs=1e-5)
    # `aim_frame`: the target sits at (0.3, 0.6) of the picture while it moves and the camera travels and zooms.
    framed = found["framed"]
    assert np.allclose([row["at"] for row in framed], [0.3, 0.6], atol=1e-3)
    assert not any(row["behind"] for row in framed) and max(abs(row["right_y"]) for row in framed) < 1e-5
    assert framed[0]["fov"] == pytest.approx(60) and framed[20]["fov"] == pytest.approx(25)
    assert np.isfinite(found["framed_overhead"]["forward"]).all() and found["framed_overhead"]["forward"][1] > 0.8
    assert min(row["up_y"] for row in [*framed, found["framed_overhead"], found["framed_high"]]) > -1e-5, (
        "not upside down"
    )
    assert found["framed_high"]["forward"][1] > 0.99
    assert "aim_frame" in found["problem_frame"] and "perspective" in found["problem_flat"]
    # Without a target the keys' headings are back; a target that is not there is a reason not to play.
    assert np.allclose(found["plain"]["forward"], [1, 0, 0], atol=1e-5)
    assert found["problem_with"] == "" and found["problem_none"] == ""
    assert "aim_at" in found["problem_missing"] and "nothing_here" in found["problem_missing"]
    assert "aim_at" in found["problem_own_key"] and "part of it" in found["problem_own_key"]


DUCK = "../../../Dressing/rubber_duck_toy_22"  # from a trailer shot (Views/trailer/NAME) to the duck on the basin floor


@pytest.mark.godot
def test_a_shot_aimed_at_the_duck_holds_it_in_the_centre_and_says_so_in_the_record(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="s3_rise",
        overrides=[
            f"--aaa-set=Views/trailer/s3_rise:aim_at={DUCK}",
            "--aaa-set=Views/trailer/s3_rise:aim_offset=[0,0.05,0]",
        ],
    )
    assert report["status"] == "pass", report["steps"]
    played = _played(report)
    frames = played["frames"]
    assert played["shots"][0]["aim_at"] == "/root/Pool/Dressing/rubber_duck_toy_22" and len(frames) > 100
    position, forward = np.array([f["position"] for f in frames]), np.array([f["forward"] for f in frames])
    aimed = np.array([f["aim_target"] for f in frames])
    assert np.allclose(aimed, [0.6, -1.75, -0.4], atol=1e-4), "the duck, 5 cm above its origin"
    assert _off_degrees(forward, aimed - position).max() < 0.01
    # The camera still rides the shot's own path: both keys at their places, only the heading is the target's.
    for key in played["keys"]:
        assert np.allclose(key["pose_position"], key["position"], atol=1e-3)
    assert (
        _off_degrees(
            np.array([k["pose_forward"] for k in played["keys"]]), np.array([k["forward"] for k in played["keys"]])
        ).max()
        > 5
    )
    # On the left third instead, through the harness: the point as that camera sees it, right of the forward direction.
    third = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="s3_rise",
        overrides=[
            f"--aaa-set=Views/trailer/s3_rise:aim_at={DUCK}",
            "--aaa-set=Views/trailer/s3_rise:aim_frame=[0.333,0.5]",
        ],
    )
    assert third["status"] == "pass", third["steps"]
    third_played = _played(third)
    assert third_played["shots"][0]["aim_frame"] == pytest.approx([0.333, 0.5], abs=1e-4)
    width, height = third["run"]["render_size"]
    for frame in third_played["frames"]:
        ahead = np.array(frame["forward"])
        right = np.cross(ahead, [0, 1, 0])
        right /= np.linalg.norm(right)
        towards = np.array(frame["aim_target"]) - frame["position"]
        half = np.tan(np.radians(frame["fov"] / 2)) * width / height
        assert (towards @ right) / (towards @ ahead) / half == pytest.approx(0.333 * 2 - 1, abs=2e-3)
    # A shot without a target says so too.
    plain = Platform(settings).playtest(shots=False, route=None, headless=True, camera_path="s3_rise")
    assert _played(plain)["shots"][0]["aim_at"] == "" and "aim_target" not in _played(plain)["frames"][0]


@pytest.mark.godot
def test_a_shot_aimed_at_nothing_fails_with_its_reason(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        headless=True,
        camera_path="s3_rise",
        overrides=["--aaa-set=Views/trailer/s3_rise:aim_at=../../../Dressing/no_such_duck"],
    )
    step = next(s for s in report["steps"] if s["step"] == "camera_path")
    assert report["status"] == "fail" and "aim_at" in step["reason"] and "no_such_duck" in step["reason"], step[
        "reason"
    ]


@pytest.mark.godot
@pytest.mark.render
def test_an_accumulated_clip_exposes_each_frame_over_its_open_samples(settings: Settings) -> None:
    """The fly-through squeezed into one second: 8 frames drawn per clip frame, the 4 inside a 180 degree shutter
    averaged in light, and the pool's own motion blur opened fully so those 4 meet without gaps."""
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="flythrough",
        overrides=["--aaa-set=Views/flythrough:seconds=1"],
        record_fps=15,
        camera_samples=8,
        resolution=(320, 180),
        keep_frames=True,
    )
    assert report["status"] == "pass", report["steps"]
    path, recorded = _played(report), report["recording"]
    assert np.allclose(np.diff([frame["time"] for frame in path["frames"]]), 1 / 120, atol=1e-6)
    assert path["full_shutters"] == 1
    assert (recorded["fps"], recorded["frames"], recorded["samples_open"]) == (15, 15, 4), recorded

    def light(file: Path) -> np.ndarray:
        with Image.open(file) as image:
            value = np.asarray(image.convert("RGB")) / 255.0
        return np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)

    drawn = [Path(recorded["samples_folder"]) / f"frame{frame['drawn']:08d}.png" for frame in path["frames"]]
    middle = 8  # of the clip: the camera at full speed
    samples = [light(file) for file in drawn[middle * 8 : middle * 8 + 4]]
    exposed = light(Path(recorded["frames_folder"]) / f"frame{middle:08d}.png")
    assert np.abs(exposed - np.mean(samples, axis=0)).max() < 0.005  # half an 8-bit step at the bright end
    assert np.abs(samples[0] - samples[3]).mean() > 0.01, "the camera moved while the shutter was open"


@pytest.mark.godot
@pytest.mark.render
def test_a_lens_keeps_what_is_in_focus_still_and_blurs_what_is_behind(settings: Settings) -> None:
    """The pool's focus pull stands on the duck, in focus at 1.3 m, for its first second. Seen from 16 points on an f/1
    lens the duck stays put and the wall metres behind it moves, so the mean of the 16 blurs the wall only."""
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="s2_focus_pull",
        overrides=["--aaa-set=Views/trailer/s2_focus_pull:seconds=2.2"],
        record_fps=5,
        camera_samples=16,
        camera_shutter=360.0,
        camera_fstop=1.0,
        resolution=(640, 360),
        keep_frames=True,
    )
    assert report["status"] == "pass", report["steps"]
    path, recorded = _played(report), report["recording"]
    assert recorded["f_stop"] == 1.0 and recorded["samples_open"] == 16
    third = path["frames"][32:48]  # the clip's third frame, inside the hold
    assert np.ptp([frame["position"] for frame in third], axis=0).max() == 0, "the record has the path's own pose"
    # A full-frame lens with a 40 degree view is 33 mm long: at f/1 its opening is 16.5 mm from the middle to the rim.
    points = np.array([frame["lens_point"] for frame in third])
    radius = 0.012 / np.tan(np.radians(20)) / 2
    assert 0.8 * radius < np.linalg.norm(points, axis=1).max() <= radius
    assert np.abs(points.mean(axis=0)).max() < 0.15 * radius, "spread evenly round the middle"

    def grey(file: Path) -> np.ndarray:
        with Image.open(file) as image:
            return np.asarray(image.convert("L"), dtype=np.float64)

    drawn = [grey(Path(recorded["samples_folder"]) / f"frame{frame['drawn']:08d}.png") for frame in third]

    def pixels_per_metre(part: tuple[slice, slice], reach: int) -> np.ndarray:
        """How far that part of the picture moves, right and down, per metre the lens point moves right and up."""
        still = drawn[0][part][reach:-reach, reach:-reach]
        moves = []
        for picture in drawn:
            seen = np.lib.stride_tricks.sliding_window_view(picture[part], still.shape)
            seen, wanted = seen - seen.mean(axis=(2, 3), keepdims=True), still - still.mean()
            match = (seen * wanted).sum(axis=(2, 3)) / np.sqrt((seen**2).sum(axis=(2, 3)) * (wanted**2).sum())
            down, right = np.unravel_index(match.argmax(), match.shape)
            moves.append((right - reach, down - reach))
        return np.array([np.polyfit(points[:, axis], np.array(moves)[:, axis], 1)[0] for axis in (0, 1)])

    # A thin lens focused at 1.3 m moves what is at distance d by 495 px * (1 / 1.3 - 1 / d) per metre: 0 in focus, -32
    # for the beak, some 10 cm nearer, and 216 to 280 for the wall at 3 to 5 m (up on the lens is up in the picture).
    beak = pixels_per_metre(np.s_[132:178, 298:352], 6)
    wall = pixels_per_metre(np.s_[2:150, 470:640], 9)
    print("LENS px per metre: beak", beak.round(1), "wall", wall.round(1))
    assert np.abs(beak).max() < 80
    assert 190 < wall[0] < 300 and 190 < -wall[1] < 300


@pytest.mark.godot
@pytest.mark.render
def test_a_lens_needs_a_shot_with_focus_keys(settings: Settings) -> None:
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="flythrough",
        record_fps=5,
        camera_samples=16,
        camera_fstop=2.8,
        resolution=(320, 180),
    )
    step = next(step for step in report["steps"] if step["step"] == "camera_path")
    assert report["status"] == "fail" and "focus" in step["reason"]


@pytest.mark.godot
@pytest.mark.render
def test_only_the_shots_with_focus_keys_go_through_the_lens_and_all_is_put_back(settings: Settings) -> None:
    """The trailer has one shot with `focus` keys. The others keep the motion blur of an accumulated run."""
    scene = (settings.project / "slices/pool/pool.tscn").read_text(encoding="utf-8")
    paths = re.findall(r'name="(s\d_\w+)" type="Node3D" parent="Views/trailer"', scene)
    report = Platform(settings).playtest(
        shots=False,
        route=None,
        camera_path="trailer",
        overrides=[f"--aaa-set=Views/trailer/{node}:seconds=2.2" for node in paths],
        record_fps=2,
        camera_samples=16,
        camera_fstop=2.8,
        resolution=(320, 180),
    )
    assert report["status"] == "pass", report["steps"]
    path = _played(report)
    by_lens = {frame["shot"]: "lens_point" in frame for frame in path["frames"]}
    assert len(by_lens) == 6 and [shot for shot, lens in by_lens.items() if lens] == ["s2_focus_pull"]
    for frame in path["frames"]:
        assert frame["shutter_angle"] == (0 if by_lens[frame["shot"]] else 360) and frame["sharp"] == []
    assert path["after"] == {"projection": 0, "shutters_restored": True, "taa_restored": True}
