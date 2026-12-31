"""AaaDepthOfField against the truth (P5, `aaa dof`): the measuring on pictures drawn here, then the effect in Godot
next to the mean of many sharp pictures from points all over the lens."""

from __future__ import annotations

import math
from pathlib import Path

import numpy as np
import pytest

from aaa_platform import depth_of_field
from aaa_platform.compare import FloatImage
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

FINE = 8  # sub-pixels a side when drawing a disc


def _disc_picture(radius: float, light: float, background: float = 0.02) -> FloatImage:
    """An even disc in the middle of an 80 x 80 frame holding ``light`` in all."""
    side = (np.arange(80 * FINE) + 0.5) / FINE - 40.5
    cover = (np.hypot(*np.meshgrid(side, side)) < radius).astype(float)
    cover = cover.reshape(80, FINE, 80, FINE).mean(axis=(1, 3))
    return np.repeat((background + cover * light / (math.pi * radius**2))[..., None], 3, axis=2)


def test_the_formula_is_a_thin_lens() -> None:
    # 50 mm f/2 focused at 2 m, a point at 4 m, by the lens equation: images at 51.2821 and 50.6329 mm, so the cone
    # from the 25 mm aperture is 25 * 0.6492 / 50.6329 = 0.3205 mm wide on the sensor.
    assert depth_of_field.circle_of_confusion(4.0, 2.0, 50.0, 2.0, 24.0, 24.0) == pytest.approx(0.3205, abs=1e-4)
    assert depth_of_field.circle_of_confusion(2.0, 2.0, 50.0, 2.0, 24.0, 1080.0) == 0.0


def test_disc_reads_diameter_and_light() -> None:
    found = depth_of_field.disc(_disc_picture(12.0, 500.0), 40, 40, 30)
    assert found["diameter"] == pytest.approx(24.0, abs=0.5)
    assert found["light"] == pytest.approx(500.0, rel=0.01)
    assert found["unevenness"] < 0.01


def test_halo_reads_a_glow_and_a_leak() -> None:
    truth = np.full((20, 100, 3), 2.0)
    truth[:, 40:60] = 0.1
    glow, leak = truth.copy(), truth.copy()
    glow[:, 62] = 2.5
    leak[:, 36] = 1.0
    rows = slice(0, 20)
    assert depth_of_field.halo(truth, truth, 40, 60, rows) == {"mean": 0.0, "bright": 0.0, "dark": 0.0}
    # The two sides are averaged together only over rows: one bad column shows at full strength.
    assert depth_of_field.halo(glow, truth, 40, 60, rows)["bright"] == pytest.approx(0.25)
    assert depth_of_field.halo(leak, truth, 40, 60, rows)["dark"] == pytest.approx(0.5)


def test_the_truth_is_the_mean_of_the_poses(tmp_path: Path) -> None:
    frames = np.zeros((2, 3, 5, 3), np.float16)
    frames[1] = 8.0  # brighter than white is kept
    (tmp_path / "truth.rgbh").write_bytes(frames.tobytes())
    truth = depth_of_field.mean_of_poses(tmp_path / "truth.rgbh", (5, 3), 2)
    assert truth.shape == (3, 5, 3) and np.all(truth == 4.0)


@pytest.mark.parametrize("bad", [{"cases": ["sky"]}, {"modes": ["off", "off"]}, {"f_stop": 0.0}, {"points": 4}])
def test_bad_requests_are_refused(settings: Settings, bad: dict[str, object]) -> None:
    with pytest.raises(AaaError) as error:
        Platform(settings).dof(**bad)  # type: ignore[arg-type]
    assert error.value.code == "bad_request"


@pytest.mark.godot
@pytest.mark.render
def test_depth_of_field_is_a_lens(settings: Settings, tmp_path: Path) -> None:
    result = Platform(settings).dof(points=128, out=str(tmp_path / "dof"))
    cases, extras = result["cases"], result["extras"]

    # Off by either switch: not one bit changes.
    assert extras["f_stop_0"] == 0.0 and extras["strength_0"] == 0.0

    # The blur of every lamp, in front of the focus and behind it, is the size the thin lens gives.
    for ours, truth in zip(cases["lamps"]["modes"]["off"]["ours"]["discs"], cases["lamps"]["truth_discs"], strict=True):
        assert ours["formula"] == pytest.approx(
            depth_of_field.circle_of_confusion(ours["distance"], 2.0, 85.0, 1.4, 24.0, 360.0), abs=0.02
        )
        # A lamp 4 pixels wide and a blur at half resolution: up to 2.1 pixels wider for small discs.
        assert abs(ours["diameter"] - ours["formula"]) <= (1.3 if ours["formula"] > 20 else 2.1), ours
        assert abs(truth["diameter"] - truth["formula"]) <= 1.0, truth
        # The lamp's light is all there, spread over the disc (without MSAA it is drawn 11 % too big).
        assert 0.9 <= ours["light"] / truth["light"] <= 1.15, (ours, truth)
        if ours["distance"] < 2.0:  # a lamp far smaller than its blur: no bright core where the lamp itself was drawn
            assert ours["unevenness"] <= 0.18, ours
    # Under MSAA the lamp's rim is mixed with the wall behind it.
    for ours in cases["lamps"]["modes"]["msaa"]["ours"]["discs"]:
        assert abs(ours["diameter"] - ours["formula"]) <= 2.1, ours

    for mode, numbers in cases["bar"]["modes"].items():
        ours, stock = numbers["ours"], numbers["stock"]
        # Beside a dark bar in focus the bright, blurred wall is even: no halo, no dark leak.
        assert max(ours["halo"]["bright"], ours["halo"]["dark"]) <= 0.03, (mode, ours)
        assert stock["halo"]["dark"] >= 0.15, "the leak this guards against is there in Godot's own"
        if mode != "taa":  # its history differs a little between two runs
            assert ours["focus_max_change"] == 0.0, "what is in focus is not touched"
        assert ours["focus_sharpness"] >= 0.97, (mode, ours)

    # Closer to the truth than no blur, by far, and than Godot's own in every case.
    for case, limit in {"ramp": 0.13, "bar": 0.08, "near": 0.12, "ground": 0.16}.items():
        for mode, numbers in cases[case]["modes"].items():
            error = {kind: numbers[kind]["error"] for kind in depth_of_field.KINDS}
            assert error["ours"]["linear"] < error["stock"]["linear"], (case, mode, error)
            assert error["ours"]["flip"] < error["stock"]["flip"], (case, mode, error)
            if mode != "taa":
                assert error["ours"]["linear"] <= limit * error["sharp"]["linear"], (case, mode, error)

    # Autofocus finds the card in the middle, holds it against a slow pull, and jumps on a cut.
    assert extras["autofocus"] <= 0.001
    assert extras["autofocus_held"] <= 0.01 < 0.5 < extras["wall_from_manual"]
    assert extras["autofocus_cut"] <= 0.001

    # Five blades: as much light over as big an area, but wider than its round equal. Cat's eyes: the corner lamps
    # are narrow, those nearer the centre less so. The clamp takes a tenth of the lamps' light and no less.
    plain = cases["lamps"]["modes"]["off"]["ours"]["discs"]
    biggest = len(plain) - 1
    assert extras["blades"][biggest]["diameter"] == pytest.approx(plain[biggest]["diameter"], abs=1.0)
    assert extras["blades"][biggest]["light"] == pytest.approx(plain[biggest]["light"], rel=0.02)
    assert extras["blades"][biggest]["height"] > plain[biggest]["height"]
    assert extras["cat_eye"][biggest]["width"] <= 0.75 * plain[biggest]["width"]
    assert extras["cat_eye"][biggest]["light"] == pytest.approx(plain[biggest]["light"], rel=0.02)
    assert extras["clamped"][biggest]["light"] == pytest.approx(0.1 * plain[biggest]["light"], rel=0.05)
