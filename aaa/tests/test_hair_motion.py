"""Hair that moves: which hairs lead (guides.py), and how they swing in Godot (hair_motion.gd)."""

from __future__ import annotations

import dataclasses
import json
import shutil
import struct
import sys
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import groom  # noqa: E402
import guides  # noqa: E402

from test_hair import _grow, _no_lashes  # noqa: E402, F401

MARK = "BUILD HAIR MOTION "


def _pick(style: str) -> tuple[groom.Strands, guides.Guides]:
    hair = _grow(hair_style=style)["scalp"]
    if hair.follows is not None:
        return hair, guides.along_plaits(hair)
    return hair, guides.pick(hair.points * 0.01, hair.normals, tied=hair.tie)


def test_every_strand_has_guides_beside_it() -> None:
    hair, made = _pick("long")
    assert made.points.shape == (guides.GUIDES, guides.POINTS, 3)
    which, share = made.shares.astype(int), made.shares % 1.0
    assert which.max() < guides.GUIDES and np.allclose(share.sum(1), 1.0, atol=0.01)
    strands = guides._even(hair.points * 0.01, guides.POINTS)
    off = np.linalg.norm(strands - made.points[which[:, 0]], axis=2).mean(1)
    assert np.percentile(off, 90) < 0.02, "the lock that it goes with runs along it"
    assert (made.runs == 0.5).all(), "all the way along"


def test_hair_is_held_where_it_lies_on_the_head() -> None:
    _, loose = _pick("long")
    assert (loose.held[:, 0] == 1.0).all() and loose.held[:, -1].mean() < 0.3
    assert (np.diff(loose.held, axis=1) <= 1e-9).all(), "once it is free it stays free"
    _, tail = _pick("high_tail")
    tied = _grow(hair_style="high_tail")["scalp"].tie
    assert tied is not None
    band = tied[0] * 0.01
    found = guides._tie(tail.points)
    assert found is not None and np.linalg.norm(found[0] - band) < 0.06, (
        "a tail is found without being told, if less exactly"
    )
    long = np.linalg.norm(np.diff(tail.points, axis=1), axis=2).sum(1)
    through = np.linalg.norm(tail.points - band, axis=2).argmin(1)
    for guide in np.flatnonzero(long > 0.8 * long.max()):
        assert tail.held[guide, : through[guide]].min() > 0.9, "smooth on the head up to the band"
        assert tail.held[guide, -1] == 0.0, "and free behind it"


@pytest.mark.parametrize("style", ["bun", "top_knot"])
def test_hair_up_to_a_bun_and_the_bun_stay_put(style: str) -> None:
    hair, made = _pick(style)
    assert hair.tie is not None and hair.tie[1] > 0.0
    long = np.linalg.norm(np.diff(made.points, axis=1), axis=2).sum(1)
    assert made.held[long > guides.LIES + guides.FREE].min() == 1.0


@pytest.mark.parametrize("style", ["box_braids", "cornrows"])
def test_a_plait_goes_by_its_own_line(style: str) -> None:
    hair, made = _pick(style)
    assert hair.follows is not None
    plaited = hair.follows[:, 0] >= 0.0
    line, begin = made.shares[plaited, 0].astype(int), np.floor(made.runs[plaited]) / 1000.0
    at = np.clip(begin * (guides.POINTS - 1), 0, guides.POINTS - 1.001)
    low, part = at.astype(int), (at % 1.0)[:, None]
    middle = made.points[line, low] * (1.0 - part) + made.points[line, low + 1] * part
    pieces = np.linalg.norm(np.diff(hair.points[plaited], axis=1), axis=2).sum(1) < 8.0
    late = pieces & (begin > 0.3)  # the others are drawn in from the scalp about it
    off = np.linalg.norm(hair.points[plaited][:, 0] * 0.01 - middle, axis=1)[late]
    assert np.percentile(off, 95) < 0.012, "each piece starts in the plait it goes with"
    if style == "cornrows":
        assert made.held[:, : guides.POINTS // 2].min() == 1.0, "rows stay on the scalp"


def test_the_file_says_it_all_and_the_same_each_time(tmp_path: Path) -> None:
    hair, made = _pick("bob")
    for name in ("a.guides", "b.guides"):
        guides.write(tmp_path / name, _pick("bob")[1])
    data = (tmp_path / "a.guides").read_bytes()
    assert data == (tmp_path / "b.guides").read_bytes()
    assert data[:4] == b"AHG1"
    count, points, strands = struct.unpack_from("<III", data, 4)
    assert (count, points, strands) == (*made.held.shape, len(hair.points))
    assert len(data) == 16 + count * points * 16 + strands * 16


def _curtain(settings: Settings, tmp_path: Path) -> Platform:
    """A project with 2000 hairs that hang from a rod, and their guides."""
    rng = np.random.default_rng(1)
    root = np.column_stack([rng.uniform(-5.0, 5.0, 2000), np.zeros(2000), rng.uniform(-0.8, 0.8, 2000)])
    points = root[:, None] + np.linspace(0.0, 1.0, 12)[None, :, None] * np.array([0.0, -25.0, 0.0])
    normals = np.tile([0.0, 1.0, 0.0], (2000, 1))
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="hair"\n')
    groom.write(project / "scalp.hair", groom.Strands(points, normals, np.full((2000, 3), 0.1)), np.zeros(2000, int))
    guides.make(project / "scalp.hair")
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    return here


@pytest.mark.godot
@pytest.mark.render
def test_hair_swings_and_keeps_out_of_what_is_under_it(settings: Settings, tmp_path: Path) -> None:
    here = _curtain(settings, tmp_path)
    lines = here.build("res://addons/aaa_character/hair_motion_check.gd", ["res://scalp.hair"], rendered=True)["lines"]
    report = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))
    assert report["rest"] < 0.5, "hair that hangs as it was combed stays as it was combed"
    assert report["swing"] > 30.0 and report["stretch"] < 0.1, "it swings and does not stretch"
    assert report["touched"] > 100 and report["inside"] < 2.0, "it lies against the ball, not in it"
    assert report["stops"] < 2.0, "it comes to rest"
    assert report["finest"] == [True, False], "it goes over the finest meshes, once, and gives them back"
    assert report["same"], "the same movement moves it the same way"
    assert report["wind"] > 20.0
    assert report["drawn"] < 0.1, "strands are drawn where their guides are, whatever the size of the head"
    assert report["jump"] < 5.0, "somebody put elsewhere does not drag it across the world"
    assert report["near"] == [True, 1.0] and report["half"][0] and 0.1 < report["half"][1] < 0.9
    assert report["shaped"] < 1.0, "a body slider moves what it lies on, also where clothes hide a part of the skin"
    assert max(report["led"]) < 10.0, "a strand goes with the guides beside it, however many strands are built"
    beside = report["beside"]
    assert beside["still"] and beside["same"], "no frame waits until it is known what it lies on, and that is the same"
    assert beside["first"] < 0.2 and beside["last"] == 1.0, "it goes over into motion bit by bit"
    assert report["far"] == [False] and report["back"] == [True] and report["gone"] == [False]


@pytest.mark.godot
def test_without_a_graphics_device_it_hangs_as_combed(settings: Settings, tmp_path: Path) -> None:
    here = _curtain(settings, tmp_path)
    lines = here.build("res://addons/aaa_character/hair_motion_check.gd", ["res://scalp.hair"])["lines"]
    report = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))
    assert report == {"device": False, "drawn": True, "guided": False}
    assert not [line for line in lines if "ERROR" in line]
