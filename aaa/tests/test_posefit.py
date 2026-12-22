"""Camera pose search: recovering a known view from a rough guess, on a synthetic renderer and the real game."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import posefit
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

TRUE = {"position": [0.0, 1.6, 0.0], "rotation_degrees": [-3.0, 20.0, 0.0], "fov": 60.0}
_NOISE = np.random.default_rng(7).random((90, 160))
# Blobs and bars a few pixels to a few tens of pixels across: a panorama with structure at several scales.
_LOW_PASS = np.hypot(*np.meshgrid(np.fft.fftfreq(160), np.fft.fftfreq(90))) < 0.06
WORLD = np.real(np.fft.ifft2(np.fft.fft2(_NOISE) * _LOW_PASS)) > 0.5


def _synthetic(tmp_path: Path) -> posefit.Capture:
    """A toy camera over a fixed panorama: yaw pans, pitch tilts, fov zooms (no position effect)."""

    def capture(camera: dict[str, Any], name: str) -> Path:
        pitch, yaw, _ = camera["rotation_degrees"]
        zoom = 60.0 / camera["fov"]
        rows, cols = np.mgrid[0:120, 0:200]
        u = ((cols - 100) / zoom + yaw * 4 + 80).astype(int) % 160
        v = np.clip(((rows - 60) / zoom - pitch * 4 + 45).astype(int), 0, 89)
        image = np.where(WORLD[v, u], 255, 30).astype(np.uint8)
        path = tmp_path / f"{name}.png"
        Image.fromarray(image).convert("RGB").save(path)
        return path

    return capture


def test_the_search_recovers_a_view_from_a_rough_guess(tmp_path: Path) -> None:
    capture = _synthetic(tmp_path)
    reference = capture(TRUE, "reference")
    start = {"position": [0.0, 1.6, 0.0], "rotation_degrees": [2.0, 31.0, 0.0], "fov": 68.0}
    report = posefit.fit(reference, start, capture, tmp_path / "fit", budget=80, move_position=False)
    pitch, yaw, _ = report["camera"]["rotation_degrees"]
    assert abs(yaw - 20.0) <= 1.0 and abs(pitch + 3.0) <= 1.0 and abs(report["camera"]["fov"] - 60.0) <= 2.0
    assert report["score"] > 0.9 > report["start_score"]
    assert report["renders"] <= 80 and Path(report["side_by_side"]).is_file()
    assert report["camera"]["position"] == [0.0, 1.6, 0.0], "move_position False keeps the spot"


def test_the_budget_caps_the_renders(tmp_path: Path) -> None:
    capture = _synthetic(tmp_path)
    reference = capture(TRUE, "reference")
    report = posefit.fit(reference, TRUE | {"fov": 90.0}, capture, tmp_path / "fit", budget=5)
    assert report["renders"] == 5 and report["budget_spent"] is True


@pytest.mark.parametrize(
    ("camera", "budget", "code"),
    [({"position": [0, 0], "rotation_degrees": [0, 0, 0]}, 10, "bad_camera"), (TRUE, 1, "bad_budget")],
)
def test_bad_input_is_refused(tmp_path: Path, camera: dict[str, Any], budget: int, code: str) -> None:
    reference = _synthetic(tmp_path)(TRUE, "reference")
    with pytest.raises(AaaError) as error:
        posefit.fit(reference, camera, _synthetic(tmp_path), tmp_path / "fit", budget=budget)
    assert error.value.code == code


def test_pitch_and_fov_stay_in_range() -> None:
    pose = posefit.Pose.from_camera({"position": [0, 0, 0], "rotation_degrees": [85, 175, 0], "fov": 118})
    assert pose.moved("pitch", 10).pitch == 89.0 and pose.moved("fov", 10).fov == 120.0
    assert pose.moved("yaw", 10).yaw == -175.0


@pytest.mark.godot
@pytest.mark.render
def test_the_search_finds_a_pool_view_again(settings: Settings) -> None:
    platform = Platform(settings)
    run_id = platform.runs.start(resolution=(320, 180))["run_id"]
    try:
        truth = {"position": [-2.0, 1.6, 3.0], "rotation_degrees": [-5.0, 30.0, 0.0], "fov": 70.0}
        reference = platform.runs.request(run_id, {"op": "capture_at", "path": "fit/reference.png", **truth})["path"]
        guess = {"position": [-2.0, 1.6, 3.0], "rotation_degrees": [0.0, 42.0, 0.0], "fov": 78.0}
        report = platform.fit_camera(run_id, reference, guess, budget=60, move_position=False)
    finally:
        platform.runs.stop(run_id)
    pitch, yaw, _ = report["camera"]["rotation_degrees"]
    assert abs(yaw - 30.0) <= 2.0 and abs(pitch + 5.0) <= 2.0 and abs(report["camera"]["fov"] - 70.0) <= 4.0
    assert report["score"] > report["start_score"]


@pytest.mark.parametrize("budget", [1, posefit.MAX_BUDGET + 1, 10**6])
def test_the_budget_is_bounded(tmp_path: Path, budget: int) -> None:
    capture = _synthetic(tmp_path)
    reference = capture(TRUE, "reference")
    with pytest.raises(AaaError) as error:
        posefit.fit(reference, TRUE, capture, tmp_path / "fit", budget=budget)
    assert error.value.code == "bad_budget"


class _Valley(posefit.Search):
    """A score with a sharp diagonal valley in yaw and field of view, as a real view has: a wider view is partly
    made up for by turning, so from the valley floor no single-parameter move helps, only both together."""

    def score(self, pose: posefit.Pose) -> float:
        key = pose.key()
        if key not in self._scores:
            self.renders += 1
            along = abs((pose.yaw - 30.0) - (pose.fov - 70.0))
            self._scores[key] = 1.0 - 10.0 * along - abs(pose.fov - 70.0) - abs(pose.pitch + 5.0)
        return self._scores[key]


def test_the_search_crosses_a_diagonal_valley(tmp_path: Path) -> None:
    search = _Valley(
        tmp_path / "unused.png", lambda camera, name: tmp_path, tmp_path, budget=200, parameters=("yaw", "pitch", "fov")
    )
    start = posefit.Pose.from_camera({"position": [0, 0, 0], "rotation_degrees": [-5.0, 38.0, 0.0], "fov": 78.0})
    best, _, _ = search.run(start)
    assert abs(best.yaw - 30.0) <= 1.0 and abs(best.fov - 70.0) <= 1.0 and abs(best.pitch + 5.0) <= 1.0


def test_a_second_photo_in_the_same_run_keeps_the_first_fit(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """run_fit_camera has no folder argument, so the second fit replaced the first one's renders and report."""
    platform = Platform(settings)
    drawn = tmp_path / "game.png"

    def capture(_run: str, _request: dict[str, Any]) -> dict[str, Any]:
        Image.new("RGB", (64, 36), "gray").save(drawn)
        return {"path": str(drawn)}

    monkeypatch.setattr(platform.runs, "request", capture)
    reports = []
    for name in ("hall", "door"):
        photo = tmp_path / f"{name}.png"
        Image.new("RGB", (64, 36), "white").save(photo)
        camera = {"position": [0, 0, 0], "rotation_degrees": [0, 0, 0]}
        reports.append(platform.fit_camera("live-1", str(photo), camera, budget=2))
    assert reports[0]["side_by_side"] != reports[1]["side_by_side"]
    assert reports[0]["render"] != reports[1]["render"] and Path(reports[0]["render"]).is_file()
