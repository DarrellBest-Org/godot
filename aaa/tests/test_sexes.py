"""Women's and men's faces: as far apart as in the survey, whatever face the seed draws."""

from __future__ import annotations

import sys
from itertools import chain
from pathlib import Path

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import ict_face  # noqa: E402
import sexes  # noqa: E402

MEASURED = np.array([man - woman for *_, woman, man in sexes.MEASURES.values()])


@pytest.fixture(scope="module")
def kit() -> tuple[np.ndarray, np.ndarray]:
    """A stand-in for the face kit, which tests do not download: random points and random moves of them."""
    used = sorted(
        {v for a, b, *_ in sexes.MEASURES.values() for v in (a, b)}
        | {v for a, b, *_ in sexes.LOOKS.values() for v in chain(a, b)}
    )
    rng = np.random.default_rng(1)
    average, moves = np.zeros((max(used) + 1, 3)), np.zeros((100, max(used) + 1, 3))
    average[used] = rng.uniform(-30.0, 30.0, (len(used), 3))  # far apart, so that no distance bends
    moves[:, used] = rng.normal(0.0, 0.2, (100, len(used), 3))
    return average, moves


def _mean(kit: tuple[np.ndarray, np.ndarray], sex: str) -> np.ndarray:
    return ict_face.mix(*kit, 0, 0.0, sex)


def test_the_average_woman_and_man_differ_as_measured(kit: tuple[np.ndarray, np.ndarray]) -> None:
    apart = sexes._sizes(_mean(kit, "male")) - sexes._sizes(_mean(kit, "female"))
    assert np.abs(apart - MEASURED).max() < 0.5, "mm"


def test_men_have_the_heavier_brow_and_chin_women_the_higher_eyebrow_and_wider_eye(
    kit: tuple[np.ndarray, np.ndarray],
) -> None:
    apart = sexes._looks(_mean(kit, "male")) - sexes._looks(_mean(kit, "female"))
    assert np.array_equal(np.sign(apart), np.sign([more for *_, more in sexes.LOOKS.values()]))


def test_chance_does_not_undo_the_sex_of_a_face(kit: tuple[np.ndarray, np.ndarray]) -> None:
    towards, telling = sexes.ways(*kit)
    along = towards / np.linalg.norm(towards)
    drawn = np.random.default_rng(2).normal(size=(300, 100)) * 0.8
    women, men = (
        np.array([sexes.settle(w, towards, telling, sex) @ along for w in drawn]) for sex in ("female", "male")
    )
    assert women.max() < men.min()
    assert 0.0 < np.std(women) < np.std(drawn @ along), "still not all alike"


def test_a_seed_keeps_the_rest_of_its_face(kit: tuple[np.ndarray, np.ndarray]) -> None:
    towards, telling = sexes.ways(*kit)
    drawn = np.random.default_rng(3).normal(size=100)
    rest = np.eye(100) - telling @ telling.T
    for sex in ("female", "male"):
        assert np.allclose(rest @ sexes.settle(drawn, towards, telling, sex), rest @ drawn)


def test_without_a_sex_the_face_is_the_plain_draw(kit: tuple[np.ndarray, np.ndarray]) -> None:
    weights = np.random.default_rng(7).normal(size=100) * 0.8
    assert np.allclose(ict_face.mix(*kit, 7, 0.8), kit[0] + np.tensordot(weights, kit[1], 1))
