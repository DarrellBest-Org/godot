"""Heads that end on another body's neck: the join must meet the ring, keep the face, and carry the body's colour."""

from __future__ import annotations

import json
import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import ict_face  # noqa: E402
import neck  # noqa: E402

AROUND, STEPS = 48, 60
EYES = np.array([0.0, 3.5, 8.0])
JOIN = -14.0  # height of the ring in kit space
# The body's axes are not the head's: up is +X there, as in many head bones.
AXES = np.array([[0.0, 0.0, -1.0], [1.0, 0.0, 0.0], [0.0, -1.0, 0.0]])
EYES_THERE = np.array([0.09, -0.07, 0.002])


def _head() -> tuple[Any, np.ndarray]:
    """A tube of 5 cm around the axis from y -20 to 10 that widens to the shoulders, with a chin 10 cm out in front."""
    angle = np.linspace(-np.pi, np.pi, AROUND, endpoint=False)
    height = np.linspace(-20.0, 10.0, STEPS)
    a, y = np.meshgrid(angle, height)
    radius = 5.0 + np.clip(-14.0 - y, 0.0, None) + np.where((np.abs(a) < 0.8) & (y > -11.0), 5.0, 0.0)
    vertices = np.stack([radius * np.sin(a), y, radius * np.cos(a)], -1).reshape(-1, 3)
    at = np.arange(AROUND * STEPS).reshape(STEPS, AROUND)
    a0, a1 = at[:-1], np.roll(at, -1, 1)[:-1]
    b0, b1 = at[1:], np.roll(at, -1, 1)[1:]
    triangles = np.concatenate([np.stack([a0, a1, b1], -1), np.stack([a0, b1, b0], -1)]).reshape(-1, 3)
    return SimpleNamespace(vertices=vertices), triangles


def _there(points: np.ndarray, size: float) -> list[list[float]]:
    return ((points - EYES) * 0.01 * size @ AXES + EYES_THERE).tolist()


def _file(folder: Path, size: float = 1.0, **changes: Any) -> Path:
    angle = np.linspace(0.0, 2.0 * np.pi, 32, endpoint=False)
    wide, deep = 6.5, 5.8

    def ring(y: float, grow: float) -> np.ndarray:
        return np.stack([(wide + grow) * np.cos(angle), np.full(32, y), (deep + grow) * np.sin(angle)], -1)

    values = {
        "head": {
            "eyes": EYES_THERE.tolist(),
            "right": AXES[0].tolist(),
            "up": AXES[1].tolist(),
            "front": AXES[2].tolist(),
            "size": size,
        },
        "neck_up": AXES[1].tolist(),
        "ring": _there(ring(JOIN, 0.0), size),
        "below": _there(ring(JOIN - 1.0, 0.2), size),
        "colours": [[0.30, 0.15, 0.10]],
    }
    path = folder / "neck.json"
    path.write_text(json.dumps(values | changes), encoding="utf-8")
    return path


@pytest.fixture(autouse=True)
def _eyes(monkeypatch: pytest.MonkeyPatch) -> None:
    apart = np.array([3.0, 0.0, 0.0])
    pair = [(EYES + apart, 1.2), (EYES - apart, 1.2)]
    monkeypatch.setattr(ict_face, "eyeballs", lambda head: pair)


@pytest.mark.parametrize("size", [1.0, 0.93])
def test_the_neck_ends_on_the_ring(tmp_path: Path, size: float) -> None:
    head, triangles = _head()
    before = head.vertices.copy()
    file = _file(tmp_path, size)
    join = neck.Neck(file, head)
    join.fit(head, triangles)
    angle = np.linspace(-np.pi, np.pi, neck.TURNS, endpoint=False)
    outline = join._section(head.vertices, triangles, 0.0)
    ellipse = 1.0 / np.sqrt((np.sin(angle) / 6.5) ** 2 + (np.cos(angle) / 5.8) ** 2)
    assert np.abs(outline - ellipse).max() < 0.06  # cm
    # The mount takes the head's own points (metres) to the body's.
    ring = np.array(json.loads(file.read_text())["ring"])
    kit = np.stack([6.5 * np.cos(0.0), JOIN, 0.0]) * 0.01
    assert np.allclose(join.mount[:, :3] @ kit + join.mount[:, 3], ring[0], atol=1e-6)
    # The face stays as it was: everything high up, and the chin although it hangs over the ring.
    chin = (before[:, 1] > -11.0) & (np.hypot(before[:, 0], before[:, 2]) > 9.0) & (before[:, 2] > 0.0)
    far = before[:, 1] > JOIN + max(neck.REACH)
    assert chin.any() and far.any()
    assert np.abs(head.vertices[far] - before[far]).max() < 1e-9
    away = np.linalg.norm(head.vertices[chin] - before[chin], axis=1)
    assert away.max() < 1.0


def test_under_the_ring_it_hides_inside(tmp_path: Path) -> None:
    head, triangles = _head()
    join = neck.Neck(_file(tmp_path), head)
    join.fit(head, triangles)
    height, angle, radius = join.place(join.settle(head.vertices))
    under = (height < -neck.UNDER) & (height > -2.0)
    body = 1.0 / np.sqrt((np.sin(angle) / 6.5) ** 2 + (np.cos(angle) / 5.8) ** 2) - 0.2 * height
    assert under.any()
    assert (body[under] - radius[under]).min() > 0.1
    assert join.end() @ join.up == pytest.approx(join.middle @ join.up - neck.UNDER)


def test_it_stays_clear_of_a_collar(tmp_path: Path) -> None:
    head, triangles = _head()
    behind = [np.sin(a) < 0.3 for a in np.linspace(0.0, 2.0 * np.pi, 32, endpoint=False)]
    join = neck.Neck(_file(tmp_path, skin=[not bool(b) for b in behind]), head)
    join.fit(head, triangles)
    outline = join._section(head.vertices, triangles, 0.0)
    back, front = outline[0], outline[neck.TURNS // 2]
    assert back <= 5.8 - neck.GAP + 0.02
    assert front == pytest.approx(5.8, abs=0.06)


def test_the_light_does_not_show_the_edge(tmp_path: Path) -> None:
    head, triangles = _head()
    join = neck.Neck(_file(tmp_path), head)
    join.fit(head, triangles)
    at = join.middle + np.array([[0.0, 0.0, 5.8], [0.0, 4.0, 5.0]])
    own = np.array([[0.0, 0.6, 0.8], [0.0, 0.6, 0.8]])
    low, high = join.normals(at, own)
    assert low == pytest.approx(np.array([0.0, 0.196, 0.981]), abs=0.02)  # it narrows by 0.2 a centimetre
    assert high == pytest.approx(own[1])


def test_it_runs_into_the_bodys_colour(tmp_path: Path) -> None:
    head, _ = _head()
    join = neck.Neck(_file(tmp_path), head)
    angle = np.linspace(-np.pi, np.pi, 200)
    y = np.linspace(JOIN + 0.05, 9.0, 150)
    a, h = np.meshgrid(angle, y)
    position = np.stack([5.0 * np.sin(a), h, 5.0 * np.cos(a)], -1)
    albedo = np.full((*a.shape, 3), 150, np.uint8)
    albedo[:, :60] = 0  # nothing of the atlas here
    covered = np.ones(a.shape, bool)
    covered[:, :60] = False
    own = join.colour_at_ring([(albedo, position, covered)])
    out = (join.colour(albedo, position, own) / 255.0) ** 2.2
    assert out[0, 100] == pytest.approx([0.30, 0.15, 0.10], rel=0.03)
    was = (150 / 255.0) ** 2.2
    assert out[-1, 100] == pytest.approx(was * (np.array([0.30, 0.15, 0.10]) / was) ** neck.TONE, rel=0.03)


def test_it_runs_into_the_bodys_plain_skin(tmp_path: Path) -> None:
    head, triangles = _head()
    join = neck.Neck(_file(tmp_path), head)
    join.fit(head, triangles)
    position = np.array([[[0.0, JOIN + up, 5.8] for up in (0.0, 2.0, 8.0)]])
    surface, normal = np.full((1, 3, 3), 90, np.uint8), np.full((1, 3, 3), 90, np.uint8)
    matte, flat = join.sheen(surface, normal, position)
    assert matte[0, 0].tolist() == pytest.approx([255 * value for value in (neck.ROUGH, 0.0, 1.0)], abs=1)
    assert flat[0, 0].tolist() == pytest.approx([127.5, 127.5, 255], abs=1)
    shiny = neck.Neck(_file(tmp_path, roughness=0.5), head)
    shiny.fit(head, triangles)
    assert int(shiny.sheen(surface, normal, position)[0][0, 0, 0]) in (127, 128), "as the body says"
    assert 90 < matte[0, 1, 0] < matte[0, 0, 0], "bit by bit"
    detailed = neck.Neck(_file(tmp_path, detail=1.0), head)
    detailed.fit(head, triangles)
    near = detailed.sheen(surface, normal, position)[0]
    assert np.array_equal(near[0, 0], matte[0, 0]) and np.array_equal(near[0, 1], surface[0, 1]), "sooner on real skin"
    assert np.array_equal(matte[0, 2], surface[0, 2]) and np.array_equal(flat[0, 2], normal[0, 2]), "not the face"


def test_it_carries_the_bodys_own_skin_on(tmp_path: Path) -> None:
    """Either side of the ring has the same pattern, and no band without one lies between them."""
    joints = {
        f"{side}{name}": [x * (1 if side == "Left" else -1), y, 0.0]
        for side in ("Left", "Right")
        for name, x, y in (
            ("UpperArm", 0.17, 1.40),
            ("LowerArm", 0.40, 1.2),
            ("Hand", 0.6, 1.0),
            ("UpperLeg", 0.1, 0.9),
            ("LowerLeg", 0.1, 0.5),
            ("Foot", 0.1, 0.08),
            ("Toes", 0.1, 0.02),
            ("MiddleProximal", 0.66, 0.94),
            ("LittleProximal", 0.66, 0.92),
        )
    }
    joints["Neck"] = [0.0, 1.5, 0.0]
    who = {
        "seed": 3,
        "melanin": 0.2,
        "redness": 0.4,
        "freckles": 0.2,
        "oil": 0.5,
        "age": 30.0,
        "hair_colour": [0.1, 0.05, 0.03],
    }
    place = np.column_stack([100.0 * np.eye(3), [0.0, 150.0, 0.0]]).tolist()
    paint = {"who": who, "female": True, "lean": 0.5, "joints": joints, "place": place}
    head, triangles = _head()
    join = neck.Neck(_file(tmp_path, paint=paint), head)
    join.fit(head, triangles)
    a, h = np.meshgrid(np.linspace(-np.pi, np.pi, 300, endpoint=False), np.linspace(JOIN, JOIN + 6.0, 60))
    position = np.stack([6.5 * np.sin(a), h, 5.8 * np.cos(a)], -1)
    spots = np.random.default_rng(1).integers(140, 160, a.shape)  # the head's own pattern
    albedo = np.repeat(spots[..., None], 3, -1).astype(np.uint8)
    own = join.colour_at_ring([(albedo, position, np.ones(a.shape, bool))])
    out = join.colour(albedo, position, own).astype(float)
    there = 0.01 * position[0] @ join.mount[:, :3].T + join.mount[:, 3]
    body = neck.body_skin.carried_on(paint, there)
    assert np.abs(out[0] - 255.0 * np.exp(body.colour / 2.2)).max() < 1.0, "at the ring it is the body's"
    uneven = out[..., 1].std(1)
    assert uneven.min() > 0.5 * min(uneven[0], uneven[-1]), "and nowhere plain on the way to its own"
    surface, normal = join.sheen(np.full((*a.shape, 3), 90, np.uint8), np.full((*a.shape, 3), 90, np.uint8), position)
    assert np.abs(surface[0, :, 0] - 255.0 * body.rough).max() < 1.0 and (surface[-1] == 90).all()
    assert (normal == 90).all(), "its pores stay"


def test_it_shines_as_little_as_the_body(tmp_path: Path) -> None:
    head, _ = _head()
    points = np.array([[0.0, JOIN + up, 5.8] for up in (0.0, 2.0, 8.0)])
    join = neck.Neck(_file(tmp_path), head)
    assert not join.dull(points).any(), "a body that says nothing shines the same"
    dull = neck.Neck(_file(tmp_path, shine=0.6), head).dull(points)
    assert dull[0] == pytest.approx(0.4) and 0.0 < dull[1] < 0.4 and dull[2] == 0.0
    with pytest.raises(ValueError, match="shine"):
        neck.Neck(_file(tmp_path, shine=1.5), head)


def test_the_neck_bends_and_the_face_does_not(tmp_path: Path) -> None:
    head, _ = _head()
    join = neck.Neck(_file(tmp_path), head)
    points = np.array([[0.0, JOIN, 5.8], [0.0, JOIN + 3.0, 10.0], [0.0, JOIN + 2.0, -5.8], [0.0, 0.0, -5.8]])
    follows = join.follow(points)
    assert follows[0] == pytest.approx(1.0) and follows[1] < 0.05 and follows[3] == 0.0
    assert 0.2 < follows[2] < 0.95
    assert join.still(points)[[0, 3]] == pytest.approx([0.0, 1.0])
    assert join.keeps(points).tolist() == [False, True, True, True]


def test_bad_files_say_what_is_wrong(tmp_path: Path) -> None:
    head, triangles = _head()
    mirrored = {"eyes": [0, 0, 0], "right": [1, 0, 0], "up": [0, 1, 0], "front": [0, 0, -1]}
    with pytest.raises(ValueError, match="right-handed"):
        neck.Neck(_file(tmp_path, head=mirrored), head)
    with pytest.raises(ValueError, match="8 or more"):
        neck.Neck(_file(tmp_path, ring=[[0, 0, 0]] * 4), head)
    good = json.loads(_file(tmp_path).read_text())
    with pytest.raises(ValueError, match="below must lie under ring"):
        neck.Neck(_file(tmp_path, below=good["ring"]), head)
    broken = tmp_path / "broken.json"
    broken.write_text("{}", encoding="utf-8")
    with pytest.raises(ValueError, match="missing below, colours, head, neck_up, ring"):
        neck.Neck(broken, head)
    far = np.array([0.0, 0.0, 0.3])
    aside, below = ((np.array(good[name]) + far).tolist() for name in ("ring", "below"))
    with pytest.raises(ValueError, match="does not go around"):
        neck.Neck(_file(tmp_path, ring=aside, below=below), head).fit(head, triangles)


def test_shoulders_come_into_the_heads_own_space(tmp_path: Path) -> None:
    head, _ = _head()
    on = np.stack([np.linspace(-18.0, 18.0, 12), np.full(12, JOIN - 4.0), np.linspace(-2.0, 3.0, 12)], -1)
    file = {"points": _there(on, 0.93), "normals": [AXES[1].tolist()] * 12}
    points, normals = neck.Neck(_file(tmp_path, 0.93, shoulders=file), head).shoulders
    assert points == pytest.approx(on, abs=1e-6)
    assert normals == pytest.approx(np.tile([0.0, 1.0, 0.0], (12, 1)), abs=1e-6)
    assert neck.Neck(_file(tmp_path), head).shoulders is None
    with pytest.raises(ValueError, match="as many normals as points"):
        neck.Neck(_file(tmp_path, shoulders=file | {"normals": file["normals"][:9]}), head)
