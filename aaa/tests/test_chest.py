"""The breast goes up with a raised arm, keeps its form, and the skin around it shares the stretch."""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

np = pytest.importorskip("numpy")
pytest.importorskip("scipy")
TOOLS = Path(__file__).parents[1] / "blender/character"
sys.path.insert(0, str(TOOLS))

import chest  # noqa: E402
from scipy.spatial.transform import Rotation  # noqa: E402

UP, LEVEL, FRONT = (np.radians(np.array(turn, float)) for turn in ((0, 0, 90), (0, 0, 45), (0, -90, 0)))


@pytest.fixture(scope="module")
def trunk() -> dict:
    """The left front of a chest: a plate with a round breast, 5 mm apart, that goes over into the arm at its edge."""
    x, y = np.meshgrid(np.arange(0.0, 0.2301, 0.005), np.arange(1.1, 1.4501, 0.005), indexing="ij")
    away = np.hypot(x - 0.1, y - 1.32) / 0.07
    z = 0.12 - 1.5 * x**2 + 0.045 * np.clip(1.0 - away**2, 0.0, None) ** 0.75
    points = np.stack([x, y, z], -1).reshape(-1, 3)
    at = np.arange(len(points)).reshape(x.shape)
    a, b, c, d = at[:-1, :-1].ravel(), at[1:, :-1].ravel(), at[1:, 1:].ravel(), at[:-1, 1:].ravel()
    faces = np.concatenate([np.stack([a, b, c], 1), np.stack([a, c, d], 1)])
    share = chest._step(0.16, 0.23, points[:, 0]) * chest._step(1.25, 1.35, points[:, 1])
    along = np.array([1.0, -1.0, 0.0]) / np.sqrt(2.0)
    girdle = chest.Girdle(
        1.0, np.array([0.02, 1.45, 0.02]), np.array([0.16, 1.43, 0.02]), along, np.zeros(len(points)), share
    )
    return {"points": points, "faces": faces, "girdle": girdle, "breast": away.ravel() < 0.7}


def _posed(trunk: dict, turn: np.ndarray) -> np.ndarray:
    points, girdle = trunk["points"], trunk["girdle"]
    turned = Rotation.from_rotvec(turn).apply(points - girdle.arm) + girdle.arm
    return points + girdle.arm_share[:, None] * (turned - points)


def _added(trunk: dict, turn: np.ndarray) -> np.ndarray:
    return chest.lifted(trunk["points"], trunk["faces"], _posed(trunk, turn), turn, trunk["girdle"])


def test_a_raised_arm_lifts_the_breast(trunk: dict) -> None:
    level, up = (_added(trunk, turn)[trunk["breast"], 1].mean() for turn in (LEVEL, UP))
    assert 0.005 < level < up
    assert 0.015 < up < 0.04


def test_the_breast_keeps_its_form(trunk: dict) -> None:
    before = trunk["points"][trunk["breast"]]
    now = before + _added(trunk, UP)[trunk["breast"]]
    before, now = before - before.mean(0), now - now.mean(0)
    turn, _ = Rotation.align_vectors(now, before)
    assert np.linalg.norm(now - turn.apply(before), axis=1).max() < 0.007


def test_a_slack_muscle_pulls_nothing(trunk: dict) -> None:
    girdle = trunk["girdle"]
    assert np.allclose(chest.drawn(FRONT, girdle, chest.tip(trunk["points"], girdle)), 0.0, atol=1e-3)


def test_the_breastbone_and_the_belly_stay(trunk: dict) -> None:
    points, added = trunk["points"], np.linalg.norm(_added(trunk, UP), axis=1)
    assert added[points[:, 0] < 0.005].max() < 1e-3
    assert added[points[:, 1] < 1.12].max() < 1e-3


def test_right_mirrors_left(trunk: dict) -> None:
    girdle, flip = trunk["girdle"], np.array([-1.0, 1.0, 1.0])
    other = chest.Girdle(
        -1.0, girdle.collar * flip, girdle.arm * flip, girdle.along * flip, girdle.collar_share, girdle.arm_share
    )
    right = chest.lifted(trunk["points"] * flip, trunk["faces"], _posed(trunk, UP) * flip, -UP, other)
    assert np.allclose(right * flip, _added(trunk, UP), atol=1e-6)


def test_the_collarbone_goes_as_in_the_engine() -> None:
    """The numbers are written twice: here and in `collarbones.gd`."""
    script = (TOOLS.parents[1] / "game/addons/aaa_character/collarbones.gd").read_text(encoding="utf-8")
    for line in (
        f"TOP := {chest.TOP}",
        f"var lift := {chest.LIFT}",
        f"var back := {chest.BACK}",
        f"side_and_front := {chest.ASIDE}",
    ):
        assert line in script
