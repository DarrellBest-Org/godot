"""AaaMotionBlur against the truth (P6, `aaa motion-blur`): the analysis on pictures drawn here, then the effect in
Godot next to the mean of many poses over the open shutter."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest

from aaa_platform import motion_blur
from aaa_platform.compare import FloatImage
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

HEIGHT, WIDTH = 60, 200
RECT = (80.0, 10.0, 120.0, 50.0)


def _box(left: float, right: float) -> FloatImage:
    """A bright box over a dark background, in linear light, with its sides anywhere between pixels."""
    columns = np.arange(WIDTH)
    cover = np.clip(np.minimum(right, columns + 1) - np.maximum(left, columns), 0.0, 1.0)
    picture = np.full((HEIGHT, WIDTH, 3), 0.05)
    picture[10:50] += 0.75 * cover[None, :, None]
    return picture


def _exposed(travel: float) -> FloatImage:
    """The box's true exposure while it moves ``travel`` pixels, centred on RECT."""
    shifts = ((np.arange(64) + 0.5) / 64 - 0.5) * travel
    frames = [_box(RECT[0] + s, RECT[2] + s) for s in shifts]
    return motion_blur.to_display(np.mean(frames, axis=0))


BACKGROUND = motion_blur.to_display(np.full((HEIGHT, WIDTH, 3), 0.05))


def test_the_truth_is_averaged_in_linear_light(tmp_path: Path) -> None:
    frames = np.zeros((2, 4, 6, 3), np.uint8)
    frames[1] = 255
    path = tmp_path / "truth.rgb"
    path.write_bytes(frames.tobytes())
    truth = motion_blur.exposure(path, (6, 4), 2)
    assert truth.shape == (4, 6, 3)
    # Half black, half white is linear 0.5, sRGB 0.735; averaging the display values would give 0.5.
    assert np.allclose(truth, 0.7354, atol=1e-3)


def test_linear_and_display_undo_each_other() -> None:
    values = np.linspace(0.0, 1.0, 50)
    assert np.allclose(motion_blur.to_display(motion_blur.to_linear(values)), values, atol=1e-6)


def test_ghost_is_zero_for_the_truth_itself() -> None:
    truth = _exposed(16)
    ghost = motion_blur.edge_ghost(truth, truth, BACKGROUND, RECT, 32)
    assert ghost == {"median_px": 0.0, "p95_px": 0.0, "p05_px": 0.0}


def test_ghost_counts_a_smear_too_long_or_too_short() -> None:
    truth = _exposed(16)
    longer = motion_blur.edge_ghost(_exposed(32), truth, BACKGROUND, RECT, 32)
    sharp = motion_blur.edge_ghost(_exposed(0), truth, BACKGROUND, RECT, 32)
    # The smear's end is where an eighth of the exposure (0.1 of 0.75) is left: 0.367 of the travel from the edge.
    assert longer["median_px"] == pytest.approx(0.367 * 16, abs=1.0)
    assert sharp["median_px"] == pytest.approx(-0.367 * 16, abs=1.0)


def test_ghost_sees_a_detached_copy_and_a_few_bad_rows() -> None:
    truth = _exposed(16)
    ghosted = truth.copy()
    ghosted[10:50, 60:62] = 0.8  # a clean gap, then a copy 10 px past the smear
    assert motion_blur.edge_ghost(ghosted, truth, BACKGROUND, RECT, 32)["p95_px"] >= 10
    few = truth.copy()
    few[20:26, 60:62] = 0.8  # 6 of the 32 rows on one side: the median misses them, the 95th percentile does not
    ghost = motion_blur.edge_ghost(few, truth, BACKGROUND, RECT, 32)
    assert ghost["median_px"] == 0 and ghost["p95_px"] >= 10


def test_errors_are_zero_for_the_truth_and_larger_for_a_sharp_frame() -> None:
    truth = _exposed(16)
    assert motion_blur.errors(truth, truth) == {"linear": 0.0, "flip": 0.0}
    near, far = motion_blur.errors(_exposed(12), truth), motion_blur.errors(_exposed(0), truth)
    assert 0 < near["linear"] < far["linear"] and 0 < near["flip"] < far["flip"]


def test_max_change_reads_only_inside_the_rectangle() -> None:
    truth = _exposed(0)
    touched = truth.copy()
    touched[30, 79] += 10 / 255
    assert motion_blur.max_change(touched, truth) == 10
    assert motion_blur.max_change(touched, truth, RECT) == 0


def test_motion_blur_refuses_bad_requests(settings: Settings) -> None:
    for kwargs in (
        {"cases": ["spin"]},
        {"modes": ["dlss"]},
        {"modes": ["taa", "taa"]},
        {"speed": 0.0},
        {"speed": float("nan")},
        {"shutter": 361.0},
        {"samples": 0},
    ):
        with pytest.raises(AaaError):
            Platform(settings).motion_blur(**kwargs)  # type: ignore[arg-type]


def test_halo_sees_an_objects_colour_leaking_into_the_background() -> None:
    truth = _exposed(0)
    leaking = truth.copy()
    leaking[10:50, 72:80] = 0.8
    assert motion_blur.halo(truth, truth, RECT) == {"left": 0.0, "right": 0.0}
    found = motion_blur.halo(leaking, truth, RECT)
    assert found["left"] > 0.1 and found["right"] == 0.0


@pytest.mark.godot
@pytest.mark.render
def test_the_blur_matches_the_true_exposure(settings: Settings, tmp_path: Path) -> None:
    report = Platform(settings).motion_blur(out=str(tmp_path / "blur"))["cases"]  # every case and mode
    print("MOTIONBLUR", json.dumps(report))
    for case in ("still", "cut", "camera_off", "object_off"):
        for mode, run in report[case]["modes"].items():
            assert run["max_change"] == 0, (case, mode, "nothing that may blur moved: the frame stands")
    for case in ("object", "cross", "pan", "foreground"):
        for mode, run in report[case]["modes"].items():
            # Measured 0.06 to 0.11 with no history and 0.17 to 0.36 with TAA or FSR 2, whose own softening of the
            # frame is about as large as what is left (llvmpipe, 2026-12-22).
            limit = 0.15 if mode in ("off", "msaa") else 0.45
            assert run["error_ratio"]["linear"] < limit, (case, mode, "the blur brings the frame close to the truth")
            assert run["error_ratio"]["flip"] < (0.25 if mode in ("off", "msaa") else 0.75), (case, mode)
    for case in ("object", "cross"):
        for mode, run in report[case]["modes"].items():
            # P6's criterion: no edge ghosting past 2 px. The anti-aliasing's own trail is not the blur's to answer for.
            own = max(0.0, run["ghost_without"]["median_px"])
            assert abs(run["ghost"]["median_px"]) <= 2.0 + own, (case, mode, run["ghost"])
    for mode in ("off", "msaa"):  # no history, so the plate in front of the panning camera cannot change at all
        assert report["foreground"]["modes"][mode]["plate_max_change"] <= 1, mode


@pytest.mark.godot
@pytest.mark.render
def test_a_closed_shutter_changes_nothing(settings: Settings, tmp_path: Path) -> None:
    run = Platform(settings).motion_blur(["object", "pan"], ["off", "taa"], shutter=0.0, out=str(tmp_path / "shut"))
    for case in run["cases"].values():
        for numbers in case["modes"].values():
            assert numbers["error"] == numbers["error_without"]
