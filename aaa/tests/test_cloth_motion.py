"""Cloth that moves: the net that sew.py makes, and AaaClothMotion."""

from __future__ import annotations

import dataclasses
import json
import shutil
import struct
import sys
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

pytest.importorskip("scipy")
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "blender" / "character"))
import net
import sew

MARK = "BUILD CLOTH MOTION "
ROUND, WIDE, LOW, HIGH = 0.12, 0.15, 0.5, 1.1  # a post, and a skirt around it that is held at its top


def tube(radius: np.ndarray, high: np.ndarray, around: int) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    angle = np.arange(around) * 2.0 * np.pi / around
    ring = np.stack([np.sin(angle), np.zeros(around), np.cos(angle)], 1)
    points = ring[None] * radius[:, None, None] + np.array([0.0, 1.0, 0.0]) * high[:, None, None]
    a = np.arange(around * (len(high) - 1)).reshape(-1, around)
    b = np.roll(a, -1, axis=1)
    faces = np.concatenate([np.stack([a, a + around, b], -1), np.stack([b, a + around, b + around], -1)])
    return points.reshape(-1, 3), np.tile(ring, (len(high), 1)), faces.reshape(-1, 3)


def skirt() -> tuple[np.ndarray, np.ndarray, np.ndarray, net.Net, tuple[np.ndarray, np.ndarray, np.ndarray]]:
    high = np.linspace(LOW, HIGH, 61)
    close = np.clip((HIGH - high) / 0.05, 0.0, 1.0)
    spots, normals, faces = tube(ROUND + 0.004 + (WIDE - ROUND - 0.004) * close, high, 90)
    normals[high.repeat(90) > HIGH - 0.02] = [0.0, 1.0, 0.0]  # its top lies on something, as a shirt on shoulders
    post = tube(np.full(41, ROUND), np.linspace(LOW - 0.2, HIGH + 0.05, 41), 48)
    ring = np.arange(90)
    rim = np.concatenate([np.stack([x + ring, x + (ring + 1) % 90], 1) for x in (0, len(spots) - 90)])
    place = np.arange(len(spots))
    made = net.make(spots, normals, faces, rim, np.zeros((len(spots), 2)), post[:2], place, HIGH - 0.02)
    return spots, normals, faces, made, post


def test_a_net_is_even_and_holds_at_the_top() -> None:
    spots, _, _, made, _ = skirt()
    at = spots[made.vertex]
    apart = np.linalg.norm(at[made.beside[:, : net.ACROSS]] - at[:, None], axis=2)
    apart = apart[apart > 0.0]
    assert apart.min() > 0.9 * net.SPACING * 0.9 and np.percentile(apart, 99) < 2.5 * net.SPACING
    own = np.arange(len(at))[:, None]
    assert ((made.beside[:, : net.ACROSS] != own).sum(1) >= 3).all(), "no point hangs by a thread or two"
    assert (made.loose[at[:, 1] > HIGH - 0.02] == 0.0).all()
    assert made.loose[at[:, 1] < LOW + 0.05].min() == pytest.approx(net.SWINGS)
    assert (made.touches == net.TRUNK).all()


def test_every_vertex_goes_with_points_near_it() -> None:
    spots, _, _, made, _ = skirt()
    which, share = made.shares.astype(int), made.shares % 1.0
    assert (share.max(1) > 0.2).all()
    away = np.linalg.norm(spots[made.vertex][which] - spots[:, None], axis=2)
    assert away[share > 1e-3].max() < net.REACH


def test_the_file_says_it_all_and_the_same_each_time(tmp_path: Path) -> None:
    for name in ("a.net", "b.net"):
        net.write(tmp_path / name, skirt()[3])
    data = (tmp_path / "a.net").read_bytes()
    assert data == (tmp_path / "b.net").read_bytes()
    assert data[:4] == b"ACN2"
    points, vertices = struct.unpack_from("<II", data, 4)
    made = skirt()[3]
    assert (points, vertices) == (len(made.vertex), len(made.shares))
    assert len(data) == 12 + points * (16 + 4 * net.BESIDE) + vertices * 4 * net.GOES


def test_what_a_swinging_hem_bares_is_not_hidden() -> None:
    spots, normals, faces, made, post = skirt()
    place = np.arange(len(spots))
    garment = sew.Garment(spots, normals, np.zeros((len(spots), 2)), faces, place, len(faces))
    under = SimpleNamespace(points=post[0])
    hidden = sew.covered(garment, under, made, chest=LOW - 1.0)  # type: ignore[arg-type]
    high = post[0][:, 1]
    assert hidden[(high > LOW + net.SWINGS + 0.03) & (high < HIGH - 0.06)].all()
    assert not hidden[high < LOW + net.SWINGS].any()
    still = dataclasses.replace(made, loose=np.zeros_like(made.loose))
    hidden = sew.covered(garment, under, still, chest=LOW - 1.0)  # type: ignore[arg-type]
    assert hidden[(high > LOW + 0.05) & (high < HIGH - 0.06)].all()
    hidden = sew.covered(garment, under, still, chest=LOW + 0.1)  # type: ignore[arg-type]
    assert not hidden[high < LOW + sew.RIDES - 0.01].any(), "a hem that hardly swings still rides up with a leg"


def slit_skirt(knows: bool) -> tuple[np.ndarray, np.ndarray, np.ndarray, net.Net]:
    """The skirt open in front from its hem to near its top, hanging. ``knows``: which side lies over the other."""
    spots, normals, faces, _, post = skirt()
    opens = np.flatnonzero(spots[::90, 1] < HIGH - 0.15) * 90
    other = np.arange(len(spots))
    other[opens] = len(spots) + np.arange(len(opens))
    left = faces % 90 == 89
    faces = np.where((left.any(1))[:, None], other[faces], faces)
    spots, normals = np.concatenate([spots, spots[opens]]), np.concatenate([normals, normals[opens]])
    both = [(opens, other[opens])] if knows else []
    place, free = np.arange(len(spots)), np.ones(len(spots))
    made = net.make(
        spots, normals, faces, sew.rim(faces), np.zeros((len(spots), 2)), post[:2], place, HIGH - 0.02, None, both, free
    )
    return spots, normals, faces, made


def test_the_sides_of_a_slit_know_which_lies_over_the_other() -> None:
    spots, _, _, made = slit_skirt(True)
    at, side = spots[made.vertex], made.touches - net.TRUNK
    assert set(side) == {0, net.SLIT + net.OVER, net.SLIT + net.UNDER}
    assert (at[side == net.SLIT + net.OVER, 0] > -1e-6).all() and (at[side == net.SLIT + net.UNDER, 0] < 1e-6).all()
    assert np.abs(at[side > 0, 0]).max() < net.LAPS + 0.001
    assert made.loose.max() == pytest.approx(net.SWINGS + net.PUSHED)
    assert (slit_skirt(False)[3].touches == net.TRUNK).all()


def test_what_hangs_from_the_hips_does_not_go_with_the_legs() -> None:
    names = ["Hips", "LeftUpperLeg", "RightUpperLeg", "Spine"]
    weights = np.array([[0.2, 0.5, 0.3, 0.0], [0.0, 0.0, 0.0, 1.0]])
    shapes = {name: (np.ones((2, 3)), np.ones((2, 3))) for name in ("left_thigh", "weight")}
    half = weights.copy()
    assert sew.hang(half, dict(shapes), names, 0.5) == pytest.approx([0.4, 0.0])
    assert half == pytest.approx(np.array([[0.6, 0.25, 0.15, 0.0], [0.0, 0.0, 0.0, 1.0]]))
    assert sew.hang(weights, shapes, names, 1.0) == pytest.approx([0.8, 0.0])
    assert weights == pytest.approx(np.array([[1.0, 0.0, 0.0, 0.0], [0.0, 0.0, 0.0, 1.0]]))
    assert shapes["left_thigh"][0][:, 0] == pytest.approx([0.2, 1.0]) and (shapes["weight"][0] == 1.0).all()


@pytest.mark.godot
@pytest.mark.render
def test_the_sides_of_a_slit_do_not_go_through_each_other(settings: Settings, tmp_path: Path) -> None:
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="cloth"\n')
    post = skirt()[4]
    for name, knows in (("knows", True), ("not", False)):
        spots, normals, faces, made = slit_skirt(knows)
        net.write(project / f"{name}.net", made)
    under = list(range(len(skirt()[0]), len(spots)))
    over = [90 * i for i in range(len(under))]  # as slit_skirt splits its first column
    meshes = {
        name: {"points": x.ravel().tolist(), "normals": n.ravel().tolist(), "triangles": f.ravel().tolist()}
        for name, (x, n, f) in {"skirt": (spots, normals, faces), "post": post}.items()
    }
    meshes["post"]["wide"] = 0.035
    (project / "skirt.json").write_text(json.dumps({"round": ROUND, "over": over, "under": under, **meshes}))
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    given = ["res://skirt.json", "res://knows.net", "res://not.net"]
    lines = here.build("res://addons/aaa_character/cloth_motion_check.gd", given, rendered=True)["lines"]
    knows, without = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))["crossed"]
    assert without > 10.0, "shaken, the lower side comes through the upper one"
    assert knows < 4.0, "unless they know which of them lies over the other"


@pytest.mark.godot
@pytest.mark.render
def test_a_skirt_stays_outside_of_two_legs_that_stride(settings: Settings, tmp_path: Path) -> None:
    round_, apart = 0.06, 0.07
    high = np.linspace(LOW, HIGH, 61)
    spots, normals, faces = tube(WIDE + 0.2 * (HIGH - high), high, 90)
    normals[high.repeat(90) > HIGH - 0.02] = [0.0, 1.0, 0.0]
    leg = tube(np.full(41, round_), np.linspace(LOW - 0.3, HIGH, 41), 32)
    points = np.concatenate([leg[0] + [side, 0.0, 0.0] for side in (apart, -apart)])
    both = (points, np.tile(leg[1], (2, 1)), np.concatenate([leg[2], leg[2] + len(leg[0])]))
    place, free = np.arange(len(spots)), np.ones(len(spots))
    made = net.make(
        spots, normals, faces, sew.rim(faces), np.zeros((len(spots), 2)), both[:2], place, HIGH - 0.02, None, [], free
    )
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="cloth"\n')
    meshes: dict[str, dict[str, object]] = {
        name: {"points": x.ravel().tolist(), "normals": n.ravel().tolist(), "triangles": f.ravel().tolist()}
        for name, (x, n, f) in {"skirt": (spots, normals, faces), "post": both}.items()
    }
    meshes["post"]["wide"] = 0.0
    meshes["post"]["legs"] = [["LeftUpperLeg", apart, HIGH], ["RightUpperLeg", -apart, HIGH]]
    meshes["post"]["bones"] = np.repeat([1, 2], len(leg[0])).tolist()
    (project / "legs.json").write_text(json.dumps({"round": round_, **meshes}))
    net.write(project / "legs.net", made)
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    given = ["res://legs.json", "res://legs.net"]
    lines = here.build("res://addons/aaa_character/cloth_motion_check.gd", given, rendered=True)["lines"]
    report = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))
    print(report)
    assert report["swing"] > 50.0
    assert report["between"] < 1.0, "a leg does not come through between two threads"
    assert report["leap"] < 100.0, "skin it has slid past does not throw it"
    assert report["stretch"] < 1.0, "no thread stays behind on the other side of a leg"


@pytest.mark.godot
@pytest.mark.render
def test_a_skirt_swings_and_keeps_off_what_is_under_it(settings: Settings, tmp_path: Path) -> None:
    spots, normals, faces, made, post = skirt()
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="cloth"\n')
    meshes = {
        name: {"points": x.ravel().tolist(), "normals": n.ravel().tolist(), "triangles": f.ravel().tolist()}
        for name, (x, n, f) in {"skirt": (spots, normals, faces), "post": post}.items()
    }
    meshes["post"]["wide"] = 0.035
    (project / "skirt.json").write_text(json.dumps({"round": ROUND, **meshes}))
    net.write(project / "skirt.net", made)
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    given = ["res://skirt.json", "res://skirt.net"]
    lines = here.build("res://addons/aaa_character/cloth_motion_check.gd", given, rendered=True)["lines"]
    report = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))
    assert report["rest"] < 1.0, "cloth that hangs still is as it was sewn"
    assert report["swing"] > 30.0 and report["stretch"] < 0.22, "it swings and hardly stretches"
    assert report["touched"] > 10 and report["inside"] < 1.0, "it lies against the post, not in it"
    assert report["stops"] < 2.0, "it comes to rest"
    assert report["same"], "the same movement moves it the same way"
    beside = report["beside"]
    assert beside["still"] and beside["same"], "no frame waits until it is known what it lies on, and that is the same"
    assert beside["first"] < 0.2 and beside["last"] == 1.0, "it goes over into motion bit by bit"
    assert report["wind"] > 15.0
    assert report["narrowest"] > 1000.0 * (ROUND + 0.035) - 1.0, "a joint's shape pushes it out, under clothes too"
    assert report["narrowest_other"] == pytest.approx(report["narrowest"], abs=1.0), "a shape is known by its name"
    assert report["finest"] == [True, False], "it goes over the finest meshes, once, and gives them back"
    assert report["ball_before"] > 5.0 and report["ball"] < 0.5, "a hand pushes the cloth out of its way"
    assert report["ball_inside"] < 1.0 and report["ball_gone"] < 2.0, "not into the body, and it comes back"
    assert report["parts"] == [2, 4, 2, 4, 1, 1, 1], "fingers belong to the arm, not to what a shirt lies on"
    assert abs(report["aside"] - 50.0) < 0.1, "it goes by the bones as they are drawn, after the modifiers"
    assert report["jump"] < 5.0, "somebody put elsewhere does not drag it across the world"
    whole, trimmed, again, back = report["under"]
    assert 0.4 < trimmed / whole < 0.6 and again == trimmed and back == whole, "a suit is drawn only where it shows"
    assert report["on"] and not report["far"] and report["back"] and not report["gone"]
