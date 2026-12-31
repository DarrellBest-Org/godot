"""Cloth over raised thighs: what is held stays, legs push cloth out of the way, and shapes mix as in the engine."""

import sys
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

pytest.importorskip("scipy")
sys.path.insert(0, str(Path(__file__).parents[1] / "blender" / "character"))
import drape
import sew


def _ball(radius: float, count: int = 4000) -> tuple[np.ndarray, np.ndarray]:
    i = np.arange(count) + 0.5
    high, turn = 1.0 - 2.0 * i / count, np.pi * (1.0 + 5.0**0.5) * i
    flat = np.sqrt(1.0 - high**2)
    way = np.stack([flat * np.cos(turn), high, flat * np.sin(turn)], 1)
    return radius * way, way


def _sheet(side: int, step: float) -> tuple[np.ndarray, np.ndarray]:
    x, y = np.meshgrid(np.arange(side) * step, np.arange(side) * step)
    at = np.arange(side * side).reshape(side, side)
    a, b, c, d = at[:-1, :-1].ravel(), at[:-1, 1:].ravel(), at[1:, 1:].ravel(), at[1:, :-1].ravel()
    return np.stack([x.ravel(), y.ravel()], 1), np.concatenate([np.stack([a, b, c], 1), np.stack([a, c, d], 1)])


def test_held_cloth_stays_and_the_rest_leaves_the_body() -> None:
    flat, triangles = _sheet(15, 0.015)
    solid = drape.Solid(*_ball(0.08))
    middle = 0.5 * flat.max()
    start = np.stack([flat[:, 0] - middle, np.full(len(flat), 0.07), flat[:, 1] - middle], 1)
    held = flat[:, 0] == 0.0
    out = drape.hang(
        flat,
        triangles,
        np.empty((0, 2), int),
        np.arange(len(flat)),
        start,
        solid,
        drape.Fabric(),
        closing=0.0,
        resting=0.1,
        held=held,
    )
    assert out[held] == pytest.approx(start[held], abs=1e-9)
    assert np.linalg.norm(start[~held], axis=1).min() < 0.075
    assert np.linalg.norm(out[~held], axis=1).min() > 0.079


def test_the_open_end_of_a_part_has_no_inside() -> None:
    points, normals = _ball(0.08)
    low = points[:, 1] < 0.02
    cut = points[low, 1] > 0.005
    beyond = np.array([[0.06, 0.045, 0.0]])  # above the end, inside the ball that is no longer there
    assert drape.Solid(points[low], normals[low], within=points, cut=cut).distance(beyond)[0] > 0.0
    assert drape.Solid(points[low], normals[low], within=points, cut=cut).distance(np.array([[0.0, -0.07, 0.0]]))[0] < 0


def test_shapes_mix_between_the_poses_that_are_stored() -> None:
    one = np.ones((2, 3))
    moves = {"left_hip_half": one, "right_hip_half": one, "left_hip_front": 3.0 * one, "right_hip_front": 3.0 * one}
    half, front = sew.LAP["hip_half"], sew.LAP["hip_front"]
    for turn, expected in ((0.0, 0.0), (0.5 * half, 1.0), (half, 2.0), (0.5 * (half + front), 4.0), (front, 6.0)):
        assert sew.mixed_shapes(moves, turn) == pytest.approx(expected * one)


def test_a_slider_moves_cloth_out_as_far_as_what_is_under_it() -> None:
    flat, triangles = _sheet(15, 0.01)
    still = np.zeros((len(flat), 3))
    ground = np.column_stack([flat[:, 0], np.zeros(len(flat)), flat[:, 1]])
    up = triangles[:, ::-1]
    grows = still + np.array([0.0, 0.02, 0.0])
    under = sew.Body(ground, up, still, [], still, {"weight_up": (grows, still)}, {}, len(flat))
    cloth = sew.Garment(ground + np.array([0.0, 0.005, 0.0]), still, flat, up, np.arange(len(flat)), len(up))
    shapes = {"weight_up": (0.5 * grows, still), "left_hip_half": (still, still)}
    sew.clear(cloth, shapes, under)
    assert shapes["weight_up"][0][:, 1] == pytest.approx(0.02, abs=5e-4)
    assert (shapes["left_hip_half"][0] == 0.0).all()


def test_what_a_hem_bares_when_it_rides_up_is_not_hidden() -> None:
    round_, high = np.meshgrid(np.linspace(0.0, 2.0 * np.pi, 48, endpoint=False), np.linspace(0.8, 1.4, 61))
    out = np.stack([np.sin(round_), np.zeros_like(high), np.cos(round_)], -1).reshape(-1, 3)
    tube = 0.15 * out + np.array([0.0, 1.0, 0.0]) * high.reshape(-1, 1)
    at = np.arange(60 * 48).reshape(60, 48)
    beside = np.roll(at, -1, 1)
    faces = np.concatenate(
        [np.stack(x, -1).reshape(-1, 3) for x in ((at, beside, at + 48), (beside, beside + 48, at + 48))]
    )
    cloth = sew.Garment(tube, out, tube[:, :2], faces, np.arange(len(tube)), len(faces))
    skin = SimpleNamespace(points=tube - 0.01 * out)
    height = skin.points[:, 1]
    still = SimpleNamespace(vertex=np.arange(len(tube)), loose=np.zeros(len(tube)))
    hidden = sew.covered(cloth, skin, still, chest=1.2)  # type: ignore[arg-type]
    assert not hidden[height < 0.8 + sew.RIDES - 0.01].any(), "a step lifts the hem"
    assert not hidden[height > 1.4 - sew.EDGE + 0.01].any()
    assert hidden[(height > 0.8 + sew.RIDES + 0.01) & (height < 1.4 - sew.EDGE - 0.01)].all()
