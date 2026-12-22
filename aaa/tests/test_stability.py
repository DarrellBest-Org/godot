"""aaa stability (Platform.stability): TSTAB and POP from consecutive frames. The maths against synthetic frames
from a fake `frames` op (a still picture, a slow pan, a pan with a seeded pop), then the real op on the pool."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform


def _texture(width: int = 200, height: int = 120) -> np.ndarray:
    """A wide textured strip to pan across: gradients plus seeded blocks."""
    rng = np.random.default_rng(5)
    y, x = np.mgrid[0:height, 0 : width * 2]
    image = np.stack([x / (width * 2), y / height, 0.5 + 0.5 * np.sin(x / 6.0) * np.cos(y / 8.0)], axis=2)
    for _ in range(40):
        x0, y0 = rng.integers(0, width * 2 - 20), rng.integers(0, height - 20)
        image[y0 : y0 + 16, x0 : x0 + 16] = rng.random(3)
    return (np.clip(image, 0, 1) * 255).astype(np.uint8)


def _fake_frames(
    platform: Platform, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, pan: int, pop_at: int | None
) -> None:
    """Answers the `frames` op with pictures panned `pan` px a frame; at frame `pop_at` a bright block appears."""
    strip = _texture()

    def request(run_id: str, payload: dict[str, Any], timeout: float | None = None) -> dict[str, Any]:
        assert payload["op"] == "frames"
        folder = tmp_path / payload["path"]
        folder.mkdir(parents=True, exist_ok=True)
        paths = []
        for i in range(int(payload["count"])):
            frame = strip[:, i * pan : i * pan + 200].copy()
            if pop_at is not None and i >= pop_at:
                frame[30:90, 60:140] = 255  # an object that pops in and stays
            path = folder / f"frame_{i:04d}.png"
            Image.fromarray(frame).save(path)
            paths.append(str(path))
        return {"frames": paths}

    monkeypatch.setattr(platform.runs, "request", request)


def test_a_still_picture_is_fully_stable(settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    platform = Platform(settings)
    _fake_frames(platform, tmp_path, monkeypatch, pan=0, pop_at=None)
    report = platform.stability("run", "view_a", frames=8)
    assert report["tstab"] == 1.0 and report["pop"] == 0.0
    assert len(report["pair_ssim"]) == 7 and Path(report["folder"], "stability.json").is_file()


def test_a_pop_on_a_slow_pan_is_found_and_named(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    platform = Platform(settings)
    _fake_frames(platform, tmp_path, monkeypatch, pan=1, pop_at=None)
    smooth = platform.stability("run", "view_a", frames=12, dolly=0.05)
    _fake_frames(platform, tmp_path, monkeypatch, pan=1, pop_at=6)
    popped = platform.stability("run", "view_b", frames=12, dolly=0.05)
    print(
        "smooth pan:",
        smooth["tstab"],
        smooth["pop"],
        "| seeded pop:",
        popped["tstab"],
        popped["pop"],
        popped["worst_pair"],
    )
    # Every pair of a smooth pan changes a little and alike: no pop (the 0.02 budget in G1, G2, R4, R9, R18).
    assert smooth["pop"] < 0.02
    # The object that appears between frames 5 and 6 is the worst pair, far past the budget.
    assert popped["worst_pair"] == [5, 6] and popped["pop"] > 0.1
    assert popped["tstab"] < smooth["tstab"]
    assert Path(popped["worst_side_by_side"]).is_file()


def test_a_flicker_every_other_frame_shows_in_the_low_percentile(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Every frame alternates: all pairs are bad alike, so the median falls with them and POP stays near 0; the
    # 5th percentile pair and TSTAB show it.
    platform = Platform(settings)
    strip = _texture()

    def request(run_id: str, payload: dict[str, Any], timeout: float | None = None) -> dict[str, Any]:
        folder = tmp_path / payload["path"]
        folder.mkdir(parents=True, exist_ok=True)
        paths = []
        for i in range(int(payload["count"])):
            frame = strip[:, :200].copy()
            if i % 2:
                frame[30:90, 60:140] = 255
            path = folder / f"frame_{i:04d}.png"
            Image.fromarray(frame).save(path)
            paths.append(str(path))
        return {"frames": paths}

    monkeypatch.setattr(platform.runs, "request", request)
    report = platform.stability("run", "view_a", frames=10)
    print("flicker:", report["tstab"], report["pop"], report["pair_ssim_p05"])
    assert report["pop"] < 0.02 and report["pair_ssim_p05"] < 0.9 and report["tstab"] < 0.9


def test_ghost_is_what_the_last_moving_frame_lags_behind_the_settled_one(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # On a dolly the op also saves the last pose after it settled. A last frame smeared along the motion (history
    # that has not caught up) scores a GHOST well above a last frame equal to the settled one.
    platform = Platform(settings)
    sharp = _texture()[:, :200]
    smeared = np.mean([np.roll(sharp, shift, axis=1) for shift in range(0, 12, 2)], axis=0).astype(np.uint8)

    def fake(last: np.ndarray) -> dict[str, Any]:
        def request(run_id: str, payload: dict[str, Any], timeout: float | None = None) -> dict[str, Any]:
            assert payload["settle"] > 0  # a dolly asks for the settled frame
            folder = tmp_path / payload["path"]
            folder.mkdir(parents=True, exist_ok=True)
            paths = []
            for i in range(int(payload["count"])):
                path = folder / f"frame_{i:04d}.png"
                Image.fromarray(last if i == int(payload["count"]) - 1 else sharp).save(path)
                paths.append(str(path))
            Image.fromarray(sharp).save(folder / "settled.png")
            Image.fromarray(sharp).save(folder / "settled_next.png")
            return {"frames": paths, "settled": [str(folder / "settled.png"), str(folder / "settled_next.png")]}

        monkeypatch.setattr(platform.runs, "request", request)
        return platform.stability("run", "view", frames=6, dolly=0.01)

    clean, lagging = fake(sharp)["ghost"], fake(smeared)["ghost"]
    print("GHOST clean", clean, "smeared", lagging)
    assert clean == pytest.approx(0.0, abs=1e-6) and lagging > 0.15


def test_bad_arguments_are_refused(settings: Settings) -> None:
    platform = Platform(settings)
    with pytest.raises(AaaError) as error:
        platform.stability("run", frames=2)
    assert error.value.code == "bad_frames"
    with pytest.raises(AaaError) as error:
        platform.stability("run", dolly=2.0)
    assert error.value.code == "bad_dolly"
    for region in ((0.0, 0.5, 1.0), (0.0, 0.5, 1.0, 0.5), (0.0, 0.0, 1.0, 1.1)):
        with pytest.raises(AaaError) as error:
            platform.stability("run", region=region)
        assert error.value.code == "bad_region"


def test_a_region_is_measured_on_its_own(settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # The block that pops in at frame 4 covers rows 30-90 of 120: the band above it stays still.
    platform = Platform(settings)
    _fake_frames(platform, tmp_path, monkeypatch, pan=0, pop_at=4)
    above = platform.stability("run", "view_a", frames=8, region=(0.0, 0.0, 1.0, 0.2))
    across = platform.stability("run", "view_a", frames=8, region=(0.3, 0.25, 0.7, 0.75))
    assert above["region"]["tstab"] == 1.0 and above["region"]["mean_change"] == 0.0 and above["tstab"] < 1.0
    assert across["region"]["tstab"] < across["tstab"] and across["region"]["mean_change"] > across["mean_change"] > 0.0
    assert platform.stability("run", "view_a", frames=8)["region"] is None


@pytest.mark.godot
@pytest.mark.render
def test_the_pool_view_measured_still_and_on_a_dolly(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(640, 360))["run_id"]
    try:
        before = platform.runs.request(run_id, {"op": "capture", "view": "view_5_reflections", "path": "before.png"})
        still = platform.stability(run_id, "view_5_reflections", frames=20)
        dolly = platform.stability(run_id, "view_5_reflections", frames=20, dolly=0.02)
        after = platform.runs.request(run_id, {"op": "capture", "view": "view_5_reflections", "path": "after.png"})
    finally:
        platform.runs.stop(run_id)
    print(
        "pool view 5 still: TSTAB",
        still["tstab"],
        "POP",
        still["pop"],
        "| dolly 2 cm/frame: TSTAB",
        dolly["tstab"],
        "POP",
        dolly["pop"],
    )
    print(
        "GHOST on the dolly", dolly["ghost"], "floor", dolly["ghost_floor"], "mean abs", dolly["ghost_mean_abs_error"]
    )
    assert len(still["pair_ssim"]) == 19 and len(dolly["pair_ssim"]) == 19
    # GHOST only on a dolly: the still run has nothing to lag behind.
    assert (
        still["ghost"] is None
        and dolly["ghost_floor"] <= dolly["ghost"] < 0.02
        and Path(dolly["ghost_side_by_side"]).is_file()
    )
    # Grain and TAA keep a still frame from being identical, but it is close; a dolly changes more.
    assert 0.8 < still["tstab"] < 1.0 and dolly["tstab"] < still["tstab"]
    # The dolly puts the view back where it was.
    assert after["camera"]["position"] == pytest.approx(before["camera"]["position"], abs=1e-4)
