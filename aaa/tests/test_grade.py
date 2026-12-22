"""AaaGrade (addons/aaa_render/grade.gd): each control measured on grade_check.gd's charts, in stops of linear light."""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

LUMA = np.array([0.2126, 0.7152, 0.0722])
GREY = 0.18


_rendered: dict[str, np.ndarray] = {}


@pytest.fixture
def frames(settings: Settings, tmp_path: Path) -> dict[str, np.ndarray]:
    """Every chart, as scene light (rows, columns, RGB). Drawn once: the tests only read them."""
    if not _rendered:
        lines = Platform(settings).build("res://addons/aaa_render/grade_check.gd", [str(tmp_path)], rendered=True)[
            "lines"
        ]
        found = next(line for line in lines if line.startswith("BUILD GRADE "))
        report = json.loads(found.removeprefix("BUILD GRADE "))
        size = report["size"]
        for name in report["files"]:
            light = np.fromfile(tmp_path / name, np.float32).reshape(size, size, 3).astype(np.float64)
            _rendered[Path(name).stem] = light / report["exposure"]
    return _rendered


def _steps(frame: np.ndarray) -> np.ndarray:
    """The five columns' colours (dark to bright), read from their middles."""
    width = frame.shape[1] / 5
    return np.array(
        [frame[100:156, int((i + 0.3) * width) : int((i + 0.7) * width)].mean(axis=(0, 1)) for i in range(5)]
    )


def _stops(colour: np.ndarray) -> np.ndarray:
    return np.log2(colour @ LUMA / GREY)


def _columns(frame: np.ndarray) -> np.ndarray:
    """Mean brightness of each column in stops: the checker averages out over whole periods."""
    return _stops(frame).mean(axis=0)


@pytest.mark.godot
@pytest.mark.render
def test_at_rest_the_frame_is_untouched(frames: dict[str, np.ndarray]) -> None:
    assert np.array_equal(frames["steps_rest"], frames["steps_off"])
    assert np.allclose(_stops(_steps(frames["steps_off"])), [-5.0, -2.5, 0.0, 2.0, 4.0], atol=0.02), "the chart itself"


@pytest.mark.godot
@pytest.mark.render
def test_shadows_and_highlights_are_graded_apart(frames: dict[str, np.ndarray]) -> None:
    off = _steps(frames["steps_off"])
    shadows = _steps(frames["steps_shadows"])
    assert np.allclose(shadows[2:], off[2:], rtol=0.01), "middle grey and up are left alone"
    assert _stops(shadows[0]) == pytest.approx(-4.5, abs=0.12), "the tint moves hue, the stops move brightness"
    assert shadows[0, 2] > 1.5 * shadows[0, 0], "the shadows lean blue"

    highlights = _steps(frames["steps_highlights"])
    assert np.allclose(highlights[:3], off[:3], rtol=0.01), "middle grey and down are left alone"
    assert _stops(highlights[4]) == pytest.approx(3.5, abs=0.12)
    assert highlights[4, 0] > 1.5 * highlights[4, 2], "the highlights lean orange"


@pytest.mark.godot
@pytest.mark.render
def test_contrast_turns_about_middle_grey(frames: dict[str, np.ndarray]) -> None:
    assert np.allclose(_stops(_steps(frames["steps_contrast"])), [-6.0, -3.0, 0.0, 2.4, 4.8], atol=0.03)


@pytest.mark.godot
@pytest.mark.render
def test_white_balance_and_saturation(frames: dict[str, np.ndarray]) -> None:
    warm = _steps(frames["steps_warm"])[2]
    assert warm[0] > 1.1 * warm[1] > 1.2 * warm[2], warm
    assert _stops(warm) == pytest.approx(0.0, abs=0.15), "brightness stays"
    magenta = _steps(frames["steps_magenta"])[2]
    assert magenta[1] < 0.95 * min(magenta[0], magenta[2]), magenta
    grey = _steps(frames["steps_grey"])
    assert np.allclose(grey, grey.mean(axis=1, keepdims=True), rtol=0.01), "saturation 0 takes all colour out"


@pytest.mark.godot
@pytest.mark.render
def test_local_exposure_moves_regions_without_halos(frames: dict[str, np.ndarray]) -> None:
    off = _columns(frames["edge_off"])
    held = _columns(frames["edge_highlights"])
    dark, bright = slice(0, 128), slice(128, 256)
    # The bright half comes half way to middle grey, and every column does, the one beside the edge included: a plain
    # blur leaves a halo there. The dark half stays.
    assert np.allclose(held[bright], off[bright] - 2.0, atol=0.12), (held[bright].min(), held[bright].max())
    assert np.allclose(held[dark], off[dark], atol=0.02)
    lifted = _columns(frames["edge_shadows"])
    assert np.allclose(lifted[dark], off[dark] + 2.0, atol=0.12), (lifted[dark].min(), lifted[dark].max())
    assert np.allclose(lifted[bright], off[bright], atol=0.02)

    # The checker inside each half keeps its contrast, and local_detail scales it.
    def checker(name: str) -> float:
        return float(_stops(frames[name])[:, 160:224].std())

    assert checker("edge_highlights") == pytest.approx(checker("edge_off"), rel=0.1)
    assert checker("edge_detail") == pytest.approx(1.5 * checker("edge_off"), rel=0.1)

    # The default share of plain blur lets some falloff in (0.57 of a stop beside a jump of 8, measured 2026-12-22).
    spread = float(np.ptp(_columns(frames["edge_falloff"])[bright]))
    print(json.dumps({"held": [held[bright].min(), held[bright].max()], "falloff_spread": spread}))
    assert 0.1 < spread < 0.7


@pytest.mark.godot
@pytest.mark.render
def test_bad_pixels_do_not_spread(frames: dict[str, np.ndarray]) -> None:
    bad, clean = frames["bad_highlights"], frames["edge_highlights"]
    assert np.isfinite(bad).all()
    away = np.ones(bad.shape[:2], bool)
    away[40:44, 40:44] = away[40:44, 200:204] = False
    assert np.abs(_stops(bad[away]) - _stops(clean[away])).max() < 0.1
