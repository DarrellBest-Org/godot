"""Cloth inside a body is found however deep it is, however it lies and however coarse the triangles are."""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "blender" / "character"))

import pierced


def _tube(radius: float, high: float, closed: bool, around: int = 48, rows: int = 41) -> tuple[np.ndarray, np.ndarray]:
    """Around the Y axis, its triangles facing outwards."""
    a = np.arange(around) * 2.0 * np.pi / around
    ring = np.stack([radius * np.cos(a), np.zeros(around), radius * np.sin(a)], 1)
    points = [ring + np.array([0.0, y, 0.0]) for y in np.linspace(-high, high, rows)]
    at = np.arange(around * rows).reshape(rows, around)
    a0, a1, b0, b1 = at[:-1], np.roll(at, -1, 1)[:-1], at[1:], np.roll(at, -1, 1)[1:]
    faces = [np.stack([a0, b0, a1], -1).reshape(-1, 3), np.stack([a1, b0, b1], -1).reshape(-1, 3)]
    if closed:
        points.append(np.array([[0.0, -high, 0.0], [0.0, high, 0.0]]))
        end = around * rows
        faces.append(np.stack([np.full(around, end), at[0], np.roll(at[0], -1)], 1))
        faces.append(np.stack([np.full(around, end + 1), np.roll(at[-1], -1), at[-1]], 1))
    return np.concatenate(points), np.concatenate(faces)


BODY = _tube(0.05, 0.3, closed=True)
SLEEVE = _tube(0.06, 0.1, closed=False)


@pytest.mark.parametrize("turned", [False, True])
def test_depth_is_right_however_deep_and_oblique(turned: bool) -> None:
    body = BODY[0], BODY[1][:, ::-1] if turned else BODY[1]
    points, threads = SLEEVE
    beside = pierced.pierced(points, threads, *body)
    assert [beside[x] for x in ("inside", "deep", "unsure", "crossings", "itself")] == [0, 0.0, 0, 0, 0]
    thin = points * np.array([1.0 / 12.0, 1.0, 1.0 / 12.0])  # a sleeve of 5 mm in the middle of a limb of 50
    deep = pierced.pierced(thin, threads, *body)
    assert deep["inside"] == deep["points"] and deep["crossings"] == 0, "all of it, and nothing crosses anything"
    assert deep["deep"] == pytest.approx(45.0, abs=0.2)
    aside = pierced.pierced(points + np.array([0.03, 0.0, 0.0]), threads, *body)
    assert aside["deep"] == pytest.approx(20.0, abs=0.2) and aside["crossings"] > 50


def test_the_size_of_triangles_does_not_matter() -> None:
    """A flat hexagon, once of six triangles and once with a small ring in the middle: the point is 1 mm behind both."""
    a = np.arange(6) * np.pi / 3.0
    outer, inner = (np.stack([r * np.cos(a), r * np.sin(a), 0.0 * a], 1) for r in (0.2, 0.02))
    i, j = np.arange(6), (np.arange(6) + 1) % 6
    fan = np.stack([0 * i, 1 + i, 1 + j], 1)
    band = np.concatenate([np.stack([1 + i, 7 + i, 7 + j], 1), np.stack([1 + i, 7 + j, 1 + j], 1)])
    point = np.array([[0.003, 0.002, -0.001]])
    for points, faces in (
        (np.concatenate([[[0.0, 0.0, 0.0]], outer]), fan),
        (np.concatenate([[[0.0, 0.0, 0.0]], inner, outer]), np.concatenate([fan, band])),
    ):
        assert pierced.distance(point, points, faces) == pytest.approx(0.001, abs=1e-9)
        found = pierced.pierced(np.concatenate([point, point + 1.0, point + 2.0]), np.array([[0, 1, 2]]), points, faces)
        # A sheet has no inside: it says so, and how far, and not that all is well.
        assert found["inside"] == 0 and found["unsure"] == 1 and found["unsure_deep"] == pytest.approx(1.0, abs=1e-6)


def test_distance_and_winding_are_those_of_a_slow_search() -> None:
    points = np.random.default_rng(1).uniform(-0.1, 0.1, (400, 3))
    corners = BODY[0][BODY[1]]
    assert len(pierced.winding(points[:0], *BODY)) == 0
    slow = [pierced._to_triangles(np.broadcast_to(p, (len(corners), 3)), corners).min() for p in points]
    assert np.abs(pierced.distance(points, *BODY) - slow).max() < 1e-12
    assert np.abs(pierced.winding(points, *BODY) - pierced._angles(points, corners).sum(1)).max() < 0.02


def test_cloth_that_goes_through_itself_is_found() -> None:
    points, threads = SLEEVE
    folded = points.copy()
    folded[points[:, 0] > 0.03, 0] -= 0.1  # one side pushed out through the other
    found = pierced.pierced(folded, threads, BODY[0] + np.array([1.0, 0.0, 0.0]), BODY[1])
    assert found["itself"] > 100 and found["inside"] == found["crossings"] == 0
