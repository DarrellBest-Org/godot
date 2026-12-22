"""Platform.seam_test against a stub run: which poses it asks for and how it judges the frame pairs."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

DOOR = {
    "name": "door",
    "node": "/root/Hall/door",
    "position": [1.0, 1.6, 0.0],
    "rotation_degrees": [0.0, -90.0, 0.0],
    "direction": [1, 0, 0],
}


class StubRun:
    """Answers seams and capture_at; a frame taken past x = 1 shows a lamp that popped on, if ``pops``."""

    def __init__(self, folder: Path, pops: bool) -> None:
        self.folder, self.pops = folder, pops
        self.seams: list[dict[str, Any]] = [DOOR]
        self.poses: list[tuple[list[float], list[float]]] = []

    def request(self, run_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        if payload["op"] == "seams":
            return {"seams": self.seams}
        at, angles = payload["position"], payload["rotation_degrees"]
        self.poses.append((at, angles))
        rng = np.random.default_rng(3)
        frame = (rng.random((90, 160, 3)) * 120).astype(np.uint8)
        if self.pops and at[0] > 1.0:
            frame[20:70, 40:120] = 255
        path = self.folder / payload["path"]
        path.parent.mkdir(parents=True, exist_ok=True)
        Image.fromarray(frame).save(path)
        return {"path": str(path)}


def _platform(settings: Settings, tmp_path: Path, pops: bool) -> tuple[Platform, StubRun]:
    platform = Platform(settings)
    stub = StubRun(tmp_path, pops)
    platform.runs = stub  # type: ignore[assignment]
    return platform, stub


def test_a_clean_threshold_passes_both_ways(settings: Settings, tmp_path: Path) -> None:
    platform, stub = _platform(settings, tmp_path, pops=False)
    report = platform.seam_test("run")
    assert report["status"] == "pass"
    assert [c["direction"] for c in report["crossings"]] == ["forward", "backward"]
    (before, forward), (after, _), (back_start, backward), _ = stub.poses
    assert before[0] == pytest.approx(1 - 1e-5) and after[0] == pytest.approx(1 + 1e-5)
    assert back_start == after and backward == [0.0, 90.0, 0.0] and forward == [0.0, -90.0, 0.0]


def test_a_lamp_that_pops_at_the_threshold_fails_with_its_frames(settings: Settings, tmp_path: Path) -> None:
    platform, _ = _platform(settings, tmp_path, pops=True)
    report = platform.seam_test("run", "door")
    assert report["status"] == "fail"
    assert all(not c["passed"] for c in report["crossings"])
    assert all(Path(c["side_by_side"]).is_file() and Path(c["heatmap"]).is_file() for c in report["crossings"])


def test_seams_that_share_a_name_keep_their_own_frames(settings: Settings, tmp_path: Path) -> None:
    platform, stub = _platform(settings, tmp_path, pops=False)
    stub.seams = [DOOR, {**DOOR, "node": "/root/Annex/door"}, {**DOOR, "name": "Door", "node": "/root/Shed/Door"}]
    crossings = platform.seam_test("run")["crossings"]
    frames = [frame.lower() for crossing in crossings for frame in crossing["frames"]]
    assert len(set(frames)) == len(frames) == 12
    assert [c["node"] for c in crossings[::2]] == ["/root/Hall/door", "/root/Annex/door", "/root/Shed/Door"]


def test_an_unknown_seam_or_epsilon_is_refused(settings: Settings, tmp_path: Path) -> None:
    platform, _ = _platform(settings, tmp_path, pops=False)
    for kwargs, code in (({"seam": "nope"}, "no_seam"), ({"epsilon": 0.5}, "bad_epsilon")):
        with pytest.raises(AaaError) as error:
            platform.seam_test("run", **kwargs)
        assert error.value.code == code
