"""Hair that moves: which hairs lead (guides.py), and how they swing in Godot (hair_motion.gd)."""

from __future__ import annotations

import dataclasses
import hashlib
import json
import shutil
import struct
import sys
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import groom  # noqa: E402
import guides  # noqa: E402
import hairdo  # noqa: E402
import outside  # noqa: E402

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


def _ball(radius: float, across: int = 40) -> outside.Skin:
    round_, up = np.meshgrid(np.linspace(0.0, 2.0 * np.pi, across + 1), np.linspace(0.0, np.pi, across // 2 + 1))
    places = radius * np.stack([np.sin(up) * np.sin(round_), np.cos(up), np.sin(up) * np.cos(round_)], 2).reshape(-1, 3)
    at = np.arange(across // 2)[:, None] * (across + 1) + np.arange(across)
    a, b, c, d = (at + k for k in (0, across + 1, across + 2, 1))
    faces = np.concatenate([np.stack(t, 2).reshape(-1, 3) for t in ((a, b, c), (a, c, d))])
    return outside.Skin(places, faces)


def test_in_and_out_of_the_skin_are_told_apart_in_a_fold() -> None:
    # A thin blade that stands on a floor, as an ear on a head: near its edge the closest corners face every way.
    corners = np.array([[x, y, z] for x in (-0.001, 0.001) for y in (0.0, 0.03) for z in (0.0, 0.03)])
    sides = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
    blade = outside.Skin(corners, np.array([t for a, b, c, d in sides for t in ([a, b, c], [a, c, d])]))
    points = np.random.default_rng(1).uniform([-0.004, -0.004, -0.004], [0.004, 0.034, 0.034], (4000, 3))
    off = blade.above(points)[0]
    low, high = corners.min(0), corners.max(0)
    within = ((points > low) & (points < high)).all(1)
    assert within.sum() > 300 and np.array_equal(off < 0.0, within)
    assert np.allclose(off[~within], np.linalg.norm(points - np.clip(points, low, high), axis=1)[~within])
    lines = np.stack([np.linspace([-0.02, 0.0, z], [0.02, 0.02, z], 12) for z in (0.01, 0.0135, 0.02)])
    lines[:, 6] = [0.0005, 0.011, 0.012]
    out = outside.bring(lines, blade, 0.0003)
    assert (blade.above(lines.reshape(-1, 3))[0] < 0.0).any() and (blade.above(out.reshape(-1, 3))[0] > 0.0).all()
    assert np.linalg.norm(out - lines, axis=2).max() < 0.002 and np.array_equal(out[:, 0], lines[:, 0])


def test_a_guide_gets_out_from_between_the_folds_of_an_ear() -> None:
    # Two plates that touch crosswise: the shortest way out of one leads into the other, and back.
    def plate(low: list[float], high: list[float]) -> tuple[np.ndarray, np.ndarray]:
        corners = np.array([[x, y, z] for x in (low[0], high[0]) for y in (low[1], high[1]) for z in (low[2], high[2])])
        sides = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
        return corners, np.array([t for a, b, c, d in sides for t in ([a, b, c], [a, c, d])])

    (a, one), (b, other) = plate([-0.002, 0, 0], [0.0, 0.03, 0.03]), plate([0.0001, 0, 0], [0.002, 0.03, 0.03])
    folds = outside.Skin(np.concatenate([a, b]), np.concatenate([one, other + len(a)]))
    line = np.array([[[-0.02, 0.015, 0.015], [-0.00005, 0.015, 0.015], [0.02, 0.015, 0.015]]])
    out = outside.bring(line, folds, 0.0003)
    assert folds.above(line[0])[0][1] < 0.0 and (folds.above(out[0])[0] >= 0.0003 - 1e-9).all()
    assert np.linalg.norm(out - line, axis=2).max() < 0.005


def test_the_way_out_of_an_ear_is_free() -> None:
    def plate(low: float, high: float) -> tuple[np.ndarray, np.ndarray]:
        corners = np.array([[x, y, z] for x in (low, high) for y in (-0.03, 0.03) for z in (-0.03, 0.03)])
        sides = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
        return corners, np.array([t for a, b, c, d in sides for t in ([a, b, c], [a, c, d])])

    (a, one), (b, other) = plate(0.0, 0.08), plate(0.084, 0.086)  # a head, and over its side the fold of an ear
    ear = outside.Skin(np.concatenate([a, b]), np.concatenate([one, other + len(a)]))
    points = np.array([[0.081, 0.0, 0.0], [0.0875, 0.0, 0.0], [0.11, 0.0, 0.0]])
    out = outside.open_up(points, ear, 0.0003)
    assert 0.086 < out[0, 0] < 0.0875, "from under the fold to just over it"
    assert np.array_equal(out[1:], points[1:]), "what has a free way stays"


def test_guides_go_round_the_head_as_the_hair_does() -> None:
    ball = _ball(0.1)
    turn = np.linspace(0.1, 3.0, 16)
    sides = np.concatenate([np.full(60, 1.0), np.full(60, -1.0)]) * np.random.default_rng(1).uniform(0.9, 1.1, 120)
    lines = 0.104 * np.stack(
        [np.sin(turn) * np.sin(sides[:, None]), np.tile(np.cos(turn), (120, 1)), np.sin(turn) * np.cos(sides[:, None])],
        2,
    )
    normals = lines[:, 0] / np.linalg.norm(lines[:, 0], axis=1, keepdims=True)
    through, round_ = (guides.pick(lines, normals, count=1, skin=skin).points for skin in (None, ball))
    assert ball.above(through.reshape(-1, 3))[0].min() < -0.01, "the middle of a lock that parts goes through"
    assert ball.above(round_.reshape(-1, 3))[0].min() > 0.0


def test_no_hair_goes_through_the_head_between_two_of_its_points() -> None:
    rng = np.random.default_rng(1)
    way = rng.normal(size=(20000, 3))
    way /= np.linalg.norm(way, axis=1, keepdims=True)
    across = np.array([[0.0, 10.5, 0.0], [10.5, 1.0, 0.0], [-10.5, -1.0, 0.0]])
    near = np.array([[0.0, 10.5, 0.0], [0.5, 10.5, 0.0], [1.0, 10.5, 0.0]])
    assert hairdo.outside(np.stack([across, near]), hairdo.Surface(10.0 * way, way)).tolist() == [False, True]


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
    (tmp_path / "bob.hair").write_bytes(b"its strands")
    for name in ("a.guides", "b.guides"):
        guides.write(tmp_path / name, _pick("bob")[1], tmp_path / "bob.hair")
    data = (tmp_path / "a.guides").read_bytes()
    assert data == (tmp_path / "b.guides").read_bytes()
    assert data[:4] == b"AHG2" and data[16:32] == hashlib.md5(b"its strands").digest()
    count, points, strands = struct.unpack_from("<III", data, 4)
    assert (count, points, strands) == (*made.held.shape, len(hair.points))
    assert len(data) == 32 + count * points * 16 + strands * 16


def _hanging(path: Path, count: int, points: int = 12) -> None:
    rng = np.random.default_rng(1)
    root = np.column_stack([rng.uniform(-5.0, 5.0, count), np.zeros(count), rng.uniform(-0.8, 0.8, count)])
    lines = root[:, None] + np.linspace(0.0, 1.0, points)[None, :, None] * np.array([0.0, -25.0, 0.0])
    normals = np.tile([0.0, 1.0, 0.0], (count, 1))
    groom.write(path, groom.Strands(lines, normals, np.full((count, 3), 0.1)), np.zeros(count, int))


def _curtain(settings: Settings, tmp_path: Path) -> Platform:
    """A project with 2000 hairs that hang from a rod, and their guides."""
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="hair"\n')
    _hanging(project / "scalp.hair", 2000)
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
    without, there = report["strands_in"]
    assert without > 20 and there == 0, "nor do the hairs between the guides"
    without, there = report["drawn_in"]
    assert without > 20 and there == 0, "nor are they seen in it, as the shader draws them"
    deep, touched = report["corner"]
    assert touched > 1000 and deep < 0.5, "in a corner it stays off both sides, not only off the closest"
    deep, seen = report["turned_neck"]
    assert seen > 5 and deep < 0.1, "a neck that turns into where it was combed moves it out of the way"
    assert report["stops"] < 2.0, "it comes to rest"
    assert report["finest"] == [True, False], "it goes over the finest meshes, once, and gives them back"
    assert report["same"], "the same movement moves it the same way"
    assert report["wind"] > 20.0
    assert report["drawn"] < 0.1, "strands are drawn where their guides are, whatever the size of the head"
    assert report["jump"] < 5.0, "somebody put elsewhere does not drag it across the world"
    assert report["near"] == [True, 1.0] and report["half"][0] and 0.1 < report["half"][1] < 0.9
    often, second, third = report["seldom"]
    assert often == 30 and 14 <= second <= 16 and 9 <= third <= 11, "farther away it moves less often"
    assert report["time_budget"][0] == pytest.approx([0.0, 0.056], abs=1e-6)
    assert report["time_budget"][1] == pytest.approx([0.0, 0.0, 0.072], abs=1e-6)
    assert report["time_budget"][2] == pytest.approx([0.0, 0.066], abs=1e-6), "individual long-frame cap still applies"
    levels = report["levels"]
    assert len(levels) >= 4 and levels[-1][1] < 0.35, "a head far away has fewer strands"
    assert all(missed == 0 for _, _, missed in levels), "no strand goes that is still seen"
    assert {(coarse, sharp) for coarse, sharp, *_ in report["edge"]} == {(1.0, 1.0), (4.0, 1.0), (1.0, 1.5)}
    shares = [share for _, share, _ in levels]
    whole_strands = 0
    for *_, drawn, differs, pixels in report["edge"]:
        assert pixels > 20 and drawn < 0.9, "or there would be nothing to miss"
        if (
            min(abs(drawn - share) for share in shares) < 1e-3
        ):  # only strands are left out, and no points of those that stay
            whole_strands += 1
            assert differs < 1e-4, "nor at the edge of a wide view, where a thing is farther away than it is deep"
        assert differs < 0.06
    assert whole_strands >= 6
    assert report["shaped"] < 1.0, "a body slider moves what it lies on, also where clothes hide a part of the skin"
    assert max(report["led"]) < 10.0, "a strand goes with the guides beside it, however many strands are built"
    beside = report["beside"]
    assert beside["still"] and beside["same"], "no frame waits until it is known what it lies on, and that is the same"
    assert beside["first"] < 0.2 and beside["last"] == 1.0, "it goes over into motion bit by bit"
    assert report["far"] == [False] and report["back"] == [True] and report["gone"] == [False]


@pytest.mark.parametrize("count", [1, 2, 4, 7, 8, 60])
def test_a_few_strands_have_guides_too(count: int, tmp_path: Path) -> None:
    _hanging(tmp_path / "few.hair", count)
    made = guides.make(tmp_path / "few.hair")
    assert 1 <= len(made.points) <= count and np.isfinite(made.points).all() and np.isfinite(made.held).all()
    which, share = np.floor(made.shares), made.shares % 1.0
    assert which.min() >= 0 and which.max() < len(made.points) and np.allclose(share.sum(1), 1.0, atol=0.01)


def test_no_strand_has_no_guides() -> None:
    with pytest.raises(ValueError, match="without a strand"):
        guides.pick(np.zeros((0, 12, 3)), np.zeros((0, 3)))


@pytest.mark.godot
@pytest.mark.render
def test_other_hair_goes_by_its_own_guides(settings: Settings, tmp_path: Path) -> None:
    here = _curtain(settings, tmp_path)
    project = tmp_path / "project"
    _hanging(project / "more.hair", 6000, 10)
    assert len(guides.make(project / "more.hair").points) == guides.GUIDES
    _hanging(project / "still.hair", 1200, 8)
    _hanging(project / "wrong.hair", 1000)
    shutil.copy2(project / "scalp.guides", project / "wrong.guides")
    _hanging(project / "scalp.hair", 100)
    count = len(guides.make(project / "scalp.hair").points)
    given = [f"res://{name}.hair" for name in ("scalp", "more", "still", "wrong")]
    with pytest.raises(AaaError) as refused:  # it says so, and goes on
        here.build("res://addons/aaa_character/hair_motion_check.gd", given, rendered=True)
    error = refused.value.to_dict()["error"]
    assert len(error["errors"]) == 1 and "belongs to another groom" in error["errors"][0]
    lines = Path(error["log"]).read_text(errors="replace").splitlines()
    report = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))
    few, many = [count, 25, 0, True], [guides.GUIDES, 1500, 0, True]
    still, wrong = [0, 300, 0, False], [0, 250, 0, False]
    all_ = [[count, 100, 0, True], [guides.GUIDES, 6000, 0, True]]
    assert report["steps"] == [few, all_[0], few, many, still, few, wrong, many, all_[1]]
    print(report)
    assert report["seen"] > 0.01 and max(report["looks"]) < 0.02 * report["seen"], "as if it had always been that hair"
    assert report["fast"] == many and report["ending"] == 0


@pytest.mark.godot
@pytest.mark.render
def test_hair_is_made_beside_the_game_and_bad_guides_leave_it_still(settings: Settings, tmp_path: Path) -> None:
    here = _curtain(settings, tmp_path)
    project = tmp_path / "project"
    _hanging(project / "more.hair", 6000, 10)
    guides.make(project / "more.hair")
    _hanging(project / "third.hair", 900, 16)
    guides.make(project / "third.hair")
    good = (project / "scalp.guides").read_bytes()
    count, points, strands = struct.unpack_from("<III", good, 4)
    begin = 32 + count * points * 16

    def damage(name: str, at: int, number: float) -> None:
        shutil.copy2(project / "scalp.hair", project / f"{name}.hair")
        data = bytearray(good)
        struct.pack_into("<f", data, at, number)
        (project / f"{name}.guides").write_bytes(data)

    damage("nan_place", 32 + 16 * 40 + 4, float("nan"))
    damage("far_place", 32 + 16 * 40, float("inf"))
    damage("held", 32 + 16 * 40 + 12, 1.5)
    damage("nan_share", begin + 16 * 700, float("nan"))
    damage("no_such_guide", begin + 16 * (strands - 1) + 4, count + 0.4)
    damage("below_none", begin + 16 * 700 + 8, -1.0)
    damage("no_share", begin + 16 * 700, 3.0)
    damage("no_stretch", begin + 16 * 700 + 12, 5000.0)
    # In order in itself and named after the right groom, but for another number of strands than that has.
    for name, claimed in (("for_none", 0), ("for_one", 1), ("for_more", strands + 1)):
        shutil.copy2(project / "scalp.hair", project / f"{name}.hair")
        rows = (good[begin:] + good[-16:])[: 16 * claimed]
        (project / f"{name}.guides").write_bytes(good[:12] + struct.pack("<I", claimed) + good[16:begin] + rows)
    _hanging(project / "other.hair", 2000)  # as many strands, but not the same
    data = bytearray((project / "other.hair").read_bytes())
    data[36 + 8 * 2000 + 6 * 500] ^= 64  # one coordinate of one hair
    (project / "other.hair").write_bytes(data)
    (project / "other.guides").write_bytes(good)
    shutil.copy2(project / "scalp.hair", project / "old.hair")
    (project / "old.guides").write_bytes(b"AHG1" + good[4:16] + good[32:])
    shutil.copy2(project / "scalp.hair", project / "short.hair")
    (project / "short.guides").write_bytes(good[:-16])
    numbers = ["nan_place", "far_place", "held", "nan_share", "no_such_guide", "below_none", "no_share", "no_stretch"]
    numbers += ["for_none", "for_one", "for_more"]
    bad = [*numbers, "other", "old", "short"]
    given = [f"res://{name}.hair" for name in ("scalp", "more", "third", *bad)]
    with pytest.raises(AaaError) as refused:  # it says so, and goes on
        here.build("res://addons/aaa_character/hair_beside_check.gd", given, rendered=True)
    error = refused.value.to_dict()["error"]
    said = error["errors"]
    assert len(said) == len(bad), said
    assert all("is damaged" in line for line in [*said[: len(numbers)], said[-1]])
    assert "belongs to another groom" in said[-3] and "holds no guides that this can read" in said[-2]
    lines = Path(error["log"]).read_text(errors="replace").splitlines()
    mark = "BUILD HAIR BESIDE "
    report = json.loads(next(line[len(mark) :] for line in lines if line.startswith(mark)))
    print(report)
    for name, found in zip(bad, report["bad"], strict=True):
        assert found == {"strands": 500, "moves": False, "held": False, "same": True, "seen": True}, name
    changed = report["changed"]
    assert changed["waits_first"] and changed["came"] > 0, "nothing waits for it"
    assert changed["stays"] and changed["moved_until_then"], "what was there moves on until the new hair is there"
    assert changed["changed"] > 0 and changed["came_again"] >= 0
    assert changed["same"] and changed["shared"], "it is the same hair, and one mesh for all who have it"
    redressed = report["redressed"]
    assert redressed["moves"] and redressed["else"] > 1.0
    assert 0.0 < redressed["then"] < 1.5 * redressed["else"], "other clothes do not make hair that swings start anew"
    often = report["often"]
    assert often["bare"] == 0 and often["ends_right"] >= 0 and often["drawn"], "what was asked for last is there"
    seen, took = zip(*often["shares"], strict=True)
    assert seen[0] == seen[4] == 1.0 and seen[1] == seen[3] == 0.0 and 0.1 < seen[2] < 0.9, "near, too far, half way"
    assert min(took) >= 0, "from each it moves as much as it should, in the middle of the changes"
    assert often["counted"], "the harness waits for what is still being made"
    assert often["going_when_freed"] > 0, "nobody waits for a thread, also when it goes away"
    assert often["most"] < 90 and 0 <= often["gone_after"] < 600 and often["left"] == 0


@pytest.mark.godot
def test_without_a_graphics_device_it_hangs_as_combed(settings: Settings, tmp_path: Path) -> None:
    here = _curtain(settings, tmp_path)
    lines = here.build("res://addons/aaa_character/hair_motion_check.gd", ["res://scalp.hair"])["lines"]
    report = json.loads(next(line[len(MARK) :] for line in lines if line.startswith(MARK)))
    assert report == {"device": False, "drawn": True, "guided": False}
    assert not [line for line in lines if "ERROR" in line]


@pytest.mark.godot
def test_ears_and_nose_do_not_stick_out_over_the_points_for_them(settings: Settings, tmp_path: Path) -> None:
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="stands"\n')
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    head = settings.root / "game" / "slices" / "portrait" / "head" / "head.glb"
    lines = here.build("res://addons/aaa_character/hair_stands_check.gd", [str(head)])["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD HAIR STANDS "))[18:])
    assert report["points"] > 800 and 0.0 < report["most"] < 6.0 and report["over"] == 0, report
