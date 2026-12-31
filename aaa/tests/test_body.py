"""build_body.py and AaaBody: whole bodies from measurements."""

from __future__ import annotations

import dataclasses
import json
import shutil
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest
from scipy import ndimage
from scipy.spatial import cKDTree

from aaa_platform.config import Settings
from aaa_platform.service import Platform

CHARACTER = Path(__file__).resolve().parents[1] / "blender" / "character"
MARK = "BUILD BODY "
SKIN = ("body_albedo.jpg", "body_normal.png", "body_surface.jpg", "pore_normal.png")


@pytest.fixture
def tools(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.syspath_prepend(str(CHARACTER))


@pytest.fixture(scope="module")
def body(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """A woman of 1.70 m and 62 kg, built twice."""
    out = tmp_path_factory.mktemp("bodies")
    command = [sys.executable, str(CHARACTER / "build_body.py")]
    options = ["--sex", "female", "--measure", "stature=1.70", "weight=62", "--size", "1024"]
    runs = [
        subprocess.Popen(
            [*command, str(out / name), *options], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        for name in ("woman", "again")
    ]
    errors = [run.communicate(timeout=600)[1] for run in runs]
    if any("urllib.error" in error for error in errors):
        pytest.skip("MakeHuman's files are not here and cannot be fetched")
    assert not any(run.returncode for run in runs), errors
    return out / "woman"


def test_the_survey_knows_what_goes_together(tools: None) -> None:
    import tape

    women = tape.Survey.load("female")
    usual, heavy = women.given(stature=1.63), women.given(stature=1.63, weight=95.0)
    assert usual["stature"] == pytest.approx(1.63) and 55.0 < usual["weight"] < 80.0
    assert heavy["waist"] > usual["waist"] + 0.1, "heavier people have wider waists"
    assert abs(heavy["crotch_height"] - usual["crotch_height"]) < 0.02, "and hardly other legs"
    assert women.left("waist", "stature", "weight") < 0.6 * women.deviation("waist")
    assert women.percentile("stature", women.given()["stature"]) == pytest.approx(50.0)


def test_a_cut_leaves_no_gap_and_no_overlap(tools: None) -> None:
    import build_body

    points = np.array([[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]])
    triangles = np.array([[0, 1, 2], [0, 2, 3]])
    (cut,), below, above = build_body.cut([points], triangles, points[:, 1] + 0.3 * points[:, 0] - 0.55)

    def area(part: np.ndarray) -> float:
        a, b, c = (cut[part[:, i]] for i in range(3))
        cross = (b - a)[:, 0] * (c - a)[:, 1] - (b - a)[:, 1] * (c - a)[:, 0]
        assert (cross > 0.0).all(), "all keep facing the same way"
        return float(cross.sum() / 2.0)

    assert area(below) == pytest.approx(0.4) and area(above) == pytest.approx(0.6)
    assert len(cut) == 7, "both sides share the three points on the line"


def test_a_built_body_measures_what_was_asked(body: Path, tools: None) -> None:
    import tape

    info = json.loads((body / "body.json").read_text())
    usual = tape.Survey.load("female").given(stature=1.70, weight=62.0)
    assert info["measured"]["stature"] == pytest.approx(1.70, abs=0.003)
    assert info["measured"]["weight"] == pytest.approx(62.0, abs=1.0)
    for name in ("chest", "waist", "hips", "thigh", "neck", "crotch_height", "span", "hand", "foot"):
        assert info["measured"][name] == pytest.approx(usual[name], abs=0.012), name
    lighter = [f"body_{i}.glb" for i in (1, 2, 3, 4)] + ["suit_3.glb", "suit_4.glb"]
    for name in (*SKIN, "body.glb", "suit.glb", *lighter, "body.json", "neck.json"):
        assert (body / name).read_bytes() == (body.parent / "again" / name).read_bytes(), "same inputs, same files"


def test_a_thinner_mesh_keeps_what_its_points_have(tools: None) -> None:
    import thinner

    # A strip of cloth with a seam of its map along x = 0.5, of two parts that meet at y = 0.5. It folds at x = 0.25.
    n = 41
    across, along = (axis.ravel() for axis in np.meshgrid(np.linspace(0, 1, n), np.linspace(0, 1, n)))
    flat = np.column_stack([across, along, np.zeros(n * n)])
    bent = flat.copy()
    over = across < 0.25
    bent[over, 0], bent[over, 2] = 0.25, 0.25 - across[over]
    here = np.arange(n * n).reshape(n, n)
    a, b, c, d = here[:-1, :-1].ravel(), here[:-1, 1:].ravel(), here[1:, 1:].ravel(), here[1:, :-1].ravel()
    faces = np.concatenate([np.column_stack([a, b, c]), np.column_stack([a, c, d])])
    middle = flat[faces].mean(1)
    twin = np.full(n * n, -1)
    on_seam = np.flatnonzero(across == 0.5)
    twin[on_seam] = n * n + np.arange(len(on_seam))
    triangles = np.where((middle[:, 0] > 0.5)[:, None] & (twin[faces] >= 0), twin[faces], faces)
    place = np.concatenate([np.arange(n * n), on_seam])
    part = (middle[:, 1] > 0.5).astype(int)
    facing = np.tile([0.0, 0.0, 1.0], (n * n, 1))

    def run(poses: list[np.ndarray]) -> tuple[np.ndarray, np.ndarray]:
        thin = thinner.Thinner(triangles, place, np.stack(poses), facing, part)
        return thin.to([200, 100]), thin.part

    less, parts = run([flat, bent])
    assert np.array_equal(less, run([flat, bent])[0]), "same input, same result"
    assert (parts == 0).sum() <= 200 and (parts == 1).sum() <= 100 and len(less) > 200
    corners = flat[place[less]]
    area = np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])[:, 2] / 2
    assert (area > 0).all() and area.sum() == pytest.approx(1.0), "no gap, no fold, and the outline stays"
    left = less[corners.mean(1)[:, 0] < 0.5]
    assert not np.isin(left, np.arange(n * n, len(place))).any(), "each side of the seam keeps its own vertices"
    ring = np.flatnonzero(along == 0.5)
    assert np.isin(ring, place[less]).all(), "where two parts meet, all points stay"
    spots = bent[(across < 0.5) & (along < 0.5)]
    folded = thinner.off(spots, place[less], bent).max()
    assert folded < 0.005, "it still folds where it folds"
    unaware = run([flat])[0]
    assert thinner.off(spots, place[unaware], bent).max() > 3 * folded, "which it would not know from one pose"


def test_it_has_lighter_versions(body: Path) -> None:
    levels = json.loads((body / "body.json").read_text())["levels"]
    for level, (skin, head) in zip(
        levels["body"], ((50000, 20000), (25000, 10000), (11000, 4500), (3500, 1500)), strict=True
    ):
        assert skin - 20 < level["triangles"][0] <= skin and head - 20 < level["triangles"][1] <= head
    for level, most in zip(levels["body"], (0.0008, 0.002, 0.004, 0.011), strict=True):
        assert 0.0 < level["off"] < most, "metres from the full one, bent joints and other sizes included"
    counts = [level["vertices"] for level in levels["body"]]
    assert counts == sorted(counts, reverse=True) and counts[0] < 40000
    assert [level["file"] for level in levels["suit"]] == ["suit", "suit", "suit_3", "suit_4"]


def test_nothing_solid_is_in_the_air_before_a_raised_thigh(body: Path, tools: None) -> None:
    import build_body
    import sew
    from scipy.spatial import cKDTree

    suit = sew.read(body, "suit")
    joint, turn = suit.joint("LeftUpperLeg"), 100.0
    moves = sew.mixed_shapes({name: shape[0] for name, shape in suit.shapes.items()}, turn)
    skin = sew.leaned(suit.points + moves, sew.thighs(suit.weights, suit.names), joint, turn)
    normals = build_body.normals(skin, suit.triangles)
    sides = zip(joint + np.array([-0.02, -0.03, 0.0]), joint + np.array([0.12, 0.2, 0.3]), strict=True)
    air = np.stack(np.meshgrid(*[np.arange(*side, 0.006) for side in sides]), -1).reshape(-1, 3)
    far, near = cKDTree(skin).query(air, k=8)
    before = ((air[:, None] - skin[near]) * normals[near]).sum(2).min(1) > 0.01
    air = air[before & (far[:, 0] > 0.015) & (far[:, 0] < 0.045)]
    assert len(air) > 1000
    assert (sew.raised(suit, turn).distance(air) > 0.0).all(), "cloth would catch on it"


def test_bones_show_through_the_skin(body: Path, tools: None) -> None:
    import anatomy
    import build_body

    maker = build_body.Maker("female")
    plain = maker.body(np.array([0.5, 0.5, 0.5] + [0.0] * len(build_body.PAIRS)))
    joints = dict(zip(maker.rig.names, maker.rig.heads @ plain, strict=True))
    faired = anatomy.fair(plain, maker.links, joints)
    assert np.array_equal(maker.rig.heads @ faired, maker.rig.heads @ plain), "smoother knees move no joint"

    def raised(fat: float, muscle: float = 0.5) -> np.ndarray:
        out, facing, relief = maker.smooth(plain, fat, muscle)
        return relief(out[maker.skin], facing[maker.skin])

    points, usual = maker.smooth(plain, 0.0, 0.5)[0][maker.skin], raised(0.0)
    for side in ("Left", "Right"):
        near = np.linalg.norm(points - joints[f"{side}LowerLeg"], axis=1) < 0.10
        assert 0.003 < usual[near].max() < 0.009, "a kneecap of some millimetres"
        assert usual[near].min() < -0.0005, "with hollows beside it"
    assert np.abs(usual).max() < 0.015
    assert np.abs(raised(2.0)).mean() < np.abs(usual).mean() < np.abs(raised(-1.0)).mean(), "less under more fat"
    worn = maker.whole(plain, 0.0, 0.5)
    sizes = maker.measure(worn)
    worn[maker.cloth] += 0.01
    assert maker.measure(worn) == sizes, "a tape goes round the skin, not the clothes"
    assert np.abs(raised(0.0, 1.0)).mean() > np.abs(usual).mean(), "and more on the strong"


def test_its_normal_map_goes_with_its_tangents(body: Path, tools: None) -> None:
    import body_maps
    from PIL import Image

    points = np.array([[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [1.0, 1.0, 0.0], [0.0, 1.0, 0.0]])
    facing, uvs = np.tile([0.0, 0.0, 1.0], (4, 1)), np.array([[0.0, 1.0], [1.0, 1.0], [1.0, 0.0], [0.0, 0.0]])
    triangles = np.array([[0, 1, 2], [0, 2, 3]])
    for way, u in ((1.0, uvs), (-1.0, uvs * [-1.0, 1.0] + [1.0, 0.0])):  # as it is, and mirrored
        tangent = body_maps.tangents(points, facing, u, triangles)
        assert np.allclose(tangent, [way, 0.0, 0.0, way])

        at = body_maps.Texels(
            {"position": points, "normal": facing, "drawn": facing, "tangent": tangent}, u, triangles, 32
        )
        found = body_maps.forms(at, 0.5 * at["position"][:, 0])[8:24, 8:24]
        steep = np.array([-0.5 * way, 0.0, 1.0]) / np.sqrt(1.25)
        assert np.abs(found / 127.5 - 1.0 - steep).max() < 0.02, "leans away from where it rises"

    drawn = np.asarray(Image.open(body / "body_normal.png")).astype(float) / 127.5 - 1.0
    assert drawn[..., 2].mean() > 0.97 and np.abs(drawn[..., :2].mean((0, 1))).max() < 0.02, "small forms only"
    assert np.percentile(drawn[..., 2], 1) < 0.99, "but forms"


def test_its_skin_is_painted_by_place(tools: None) -> None:
    import body_skin
    import build_body
    import make_human
    import person

    maker, base = build_body.Maker("female"), make_human.base()
    vertices = maker.body(np.array([0.5, 0.5, 0.5] + [0.0] * len(build_body.PAIRS)))
    joints = dict(zip(maker.rig.names, maker.rig.heads @ vertices, strict=True))
    for side in ("Left", "Right"):
        for i, finger in enumerate(body_skin.FINGERS, 1):
            joints[f"{side}{finger}Tip"] = vertices[base.group(f"joint-{side[0].lower()}-finger-{i}-4")].mean(0)
            joints[f"{side}Toe{i}"] = vertices[base.group(f"joint-{side[0].lower()}-toe-{i}-2")].mean(0)
    points, facing = 100.0 * vertices[maker.skin], build_body.normals(vertices, maker.triangles)[maker.skin]
    none = np.zeros(len(points), np.float32)

    def painted(melanin: float) -> body_skin.Skin:
        return body_skin.Painter(joints, person.Person(melanin=melanin), True, 0.5)(points, facing, none, none)

    light, dark = painted(0.1), painted(0.9)
    parts = np.array(maker.rig.names)[maker.rig.weights[maker.skin].argmax(1)]
    foot, thigh = np.isin(parts, ("LeftFoot", "RightFoot")), np.isin(parts, ("LeftUpperLeg", "RightUpperLeg"))
    sole, instep = foot & (facing[:, 1] < -0.9), foot & (facing[:, 1] > 0.7)
    assert dark.colour[thigh].mean() < light.colour[thigh].mean() - 1.0
    assert dark.colour[sole].mean() > dark.colour[instep].mean() + 0.5, "soles are pale on dark skin too"

    def red(skin: body_skin.Skin, where: np.ndarray) -> float:
        return float((skin.colour[where, 0] - skin.colour[where, 1]).mean())

    assert red(light, sole) > red(light, thigh) + 0.05, "and redder than a thigh"
    assert light.cavity[np.isin(parts, ("LeftHand", "RightHand"))].min() < 0.7 < light.cavity[thigh].min(), "folds"

    nails = make_human.nails(2048) > 0.5
    assert 0.0002 < nails.mean() < 0.003 and ndimage.label(nails)[1] == 20
    tile = body_skin.tile(3).astype(float)
    inside, over = np.abs(np.diff(tile, axis=0)).mean(), np.abs(tile[0] - tile[-1]).mean()
    assert over < 1.3 * inside and tile[..., :2].std() > 5.0, "pores that repeat without a seam"


def test_its_skin_is_plain_where_a_head_goes_on(tools: None) -> None:
    import body_skin

    rng = np.random.default_rng(1)
    height, angle = rng.uniform(-6.0, 1.0, 20000), rng.uniform(-np.pi, np.pi, 20000)
    aside = np.where(np.arange(20000) % 4 == 0, 15.0, 6.0)  # some of it on the shoulders
    spotted = rng.normal(-1.0, 0.2, (20000, 3))
    skin = body_skin.Skin(spotted.copy(), *(rng.uniform(0.2, 0.9, 20000) for _ in range(4)))
    colour = body_skin.at_ring(skin, height, aside, angle, 0.6)
    top = height > -0.05
    assert np.allclose(np.exp(skin.colour[top & (aside < 9.0)]), colour(angle[top & (aside < 9.0)]), atol=1e-3)
    assert np.allclose(skin.rough[height > 0.0], 0.6) and np.allclose(skin.oil[height > 0.0], 0.0)
    away = (height < -3.0) | (aside > 12.0) & (height < 0.0)
    assert np.array_equal(skin.colour[away], spotted[away]), "and stays as it was farther down"


def test_a_forearms_skin_is_shared_out_over_its_twist_bones(tools: None) -> None:
    import make_human

    names = ["LeftUpperArm", "RightUpperArm"]
    for side in ("Left", "Right"):
        names += [side + "LowerArm", *(f"{side}LowerArmTwist{i}" for i in range(1, 4)), side + "Hand"]
    joint = {"LeftLowerArm": [0.3, 0, 0], "LeftHand": [0.6, 0, 0], "RightLowerArm": [-0.3, 0, 0]}
    joint = {name: np.array(at, float) for name, at in (joint | {"RightHand": [-0.6, 0, 0]}).items()}
    points = np.stack([np.linspace(0.2, 0.65, 40), np.zeros(40), np.zeros(40)], 1)
    weights = np.zeros((40, len(names)))
    weights[:, names.index("LeftLowerArm")], weights[:, names.index("LeftUpperArm")] = 0.7, 0.3
    out = make_human.twisting(names, weights, points, joint)
    assert np.allclose(out.sum(1), 1.0) and np.allclose(out[:, names.index("LeftUpperArm")], 0.3)
    turn = sum(out[:, names.index(f"LeftLowerArmTwist{i}")] * i / 3 for i in range(1, 4)) / 0.7
    assert (np.diff(turn) >= -1e-9).all(), "more towards the hand"
    assert np.allclose(turn[points[:, 0] < 0.32], 0.0) and np.allclose(turn[points[:, 0] > 0.6], 1.0)


def test_a_tube_is_as_wide_as_the_skin_and_grows_with_it(tools: None, monkeypatch: pytest.MonkeyPatch) -> None:
    import solids

    monkeypatch.setattr(solids, "TUBES", {"Spine": ("Chest", False)})
    names, rests = ["Spine", "Chest"], np.tile(np.eye(4), (2, 1, 1))
    rests[1, 1, 3] = 0.3
    angle, height = (x.ravel() for x in np.meshgrid(np.arange(96) * np.pi / 48, np.linspace(-0.1, 0.4, 101)))
    points = np.stack([0.15 * np.sin(angle), height, 0.10 * np.cos(angle)], 1)  # wider than deep, Z to the front
    weights = np.tile([1.0, 0.0], (len(points), 1))
    wider = (points * [0.2, 0.0, 0.2], np.zeros((2, 3)))
    longer = (points * [0.0, 0.1, 0.0], np.array([[0.0, 0.0, 0.0], [0.0, 0.03, 0.0]]))
    coat = {"coat": (points * [1.2, 1.0, 1.2], weights)}
    knees = {"Spine": {90: points * [1.1, 1.0, 1.1], 140: points * [1.2, 1.0, 1.2]}}
    shapes = {"wider": wider, "longer": longer}
    tube = solids.tubes(points, weights, rests, names, shapes, coat, knees)["Spine"]
    far = np.array(tube["far"])
    assert (tube["low"], tube["high"]) == (0.0, 0.3)
    assert np.allclose(far[:, 0], 0.10, atol=0.002) and np.allclose(far[:, solids.AROUND // 4], 0.15, atol=0.002)
    assert np.allclose(np.array(tube["shapes"]["wider"]["far"]), 0.2 * far, atol=0.002)
    assert tube["shapes"]["longer"]["longer"] == pytest.approx(0.03)
    assert np.allclose(np.array(tube["worn"]["coat"]), 0.2 * far, atol=0.004), "clothes stand out"
    half = solids.ALONG // 2
    assert [degrees for degrees, _ in tube["bent"]] == [90, 140]
    for (_, table), more in zip(tube["bent"], (0.1, 0.2), strict=True):
        bent = np.array(table)
        assert np.allclose(bent[half:], more * far[half:], atol=0.004) and not bent[:half].any(), "and a bent knee does"


def test_the_outside_of_a_hip_runs_on_into_the_thigh(tools: None) -> None:
    import anatomy

    # Seen from the front: 16 cm to a side at the waist, 13 at the hip and 21 at the middle of the thigh.
    high, way = np.linspace(0.45, 1.25, 81), np.arange(32) * 2.0 * np.pi / 32
    wide = np.interp(high, [0.5, 0.72, 0.95, 1.1], [0.17, 0.21, 0.13, 0.16])
    points = np.array([[w * np.cos(a), h, 0.1 * np.sin(a)] for h, w in zip(high, wide, strict=True) for a in way])
    ring = np.arange(80)[:, None] * 32 + np.arange(32)
    after = np.arange(80)[:, None] * 32 + (np.arange(32) + 1) % 32
    faces = np.concatenate(
        [np.stack(f, -1).reshape(-1, 3) for f in ((ring, after, ring + 32), (after, after + 32, ring + 32))]
    )
    hip, knee = np.array([0.10, 0.95, 0.0]), np.array([0.15, 0.5, 0.0])
    moves = anatomy.flanked(points, faces, np.ones(len(points)), hip, knee)
    left, right = moves[::32, 0], moves[16::32, 0]
    assert np.allclose(left, -right), "both sides alike"
    assert 0.02 < left[np.abs(high - 0.95) < 0.006].min() < 0.05, "the hip fills out, and keeps a shallow dip"
    assert not moves[:, 1:].any() and np.abs(left[(high < 0.65) | (high > 1.15)]).max() < 0.002, "the rest stays"
    assert not moves[8::32].any(), "nor does the middle move"
    arms = anatomy.flanked(points, faces, np.where(points[:, 0] > 0.0, 1.0, 0.0), hip, knee)
    assert not arms[points[:, 0] < 0.0].any(), "what belongs to an arm stays"


def test_a_thigh_is_straight_in_front_and_full_behind(tools: None) -> None:
    import anatomy

    # A tube along y with the swelling in front, as MakeHuman has it.
    high, way = np.linspace(-0.05, 0.5, 56), np.arange(32) * 2.0 * np.pi / 32
    swell = 0.03 * np.sin(np.pi * np.clip(high / 0.42, 0.0, 1.0)) ** 2
    points = np.array(
        [
            [0.07 * np.cos(a), h, 0.07 * np.sin(a) + s * max(np.sin(a), 0.0)]
            for h, s in zip(high, swell, strict=True)
            for a in way
        ]
    )
    ring = np.arange(55)[:, None] * 32 + np.arange(32)
    after = np.arange(55)[:, None] * 32 + (np.arange(32) + 1) % 32
    faces = np.concatenate(
        [np.stack(f, -1).reshape(-1, 3) for f in ((ring, after, ring + 32), (after, after + 32, ring + 32))]
    )
    hip, knee = np.array([0.0, 0.45, 0.0]), np.zeros(3)
    moves = anatomy.laid(points, faces, np.ones(len(points)), hip, knee, 0.5)
    front, back = ((points + moves)[k::32, 2] for k in (8, 24))
    inner = (high > 0.09) & (high < 0.38)
    assert (points[8::32, 2] - 0.07)[inner].max() > 0.025
    assert np.abs(front - 0.07)[inner].max() < 0.013, "nearly straight"
    assert 0.004 < (-0.07 - back)[inner].max() < 0.014, "the back fills out"
    assert not moves[:, :2].any() and not moves[(points[:, 1] < 0.0) | (points[:, 1] > 0.45)].any(), "knee and hip stay"
    strong = anatomy.laid(points, faces, np.ones(len(points)), hip, knee, 1.0)
    assert (points + strong)[8::32, 2][inner].max() > front[inner].max() + 0.004, "a strong thigh bows further"


def test_balls_fill_a_hand_to_the_fingertip(tools: None) -> None:
    import solids

    names, rests = ["LeftHand", "LeftIndexDistal", "RightHand"], np.tile(np.eye(4), (3, 1, 1))
    rests[1, 1, 3] = 0.1
    grid = np.stack(np.meshgrid(*[np.linspace(-1.0, 1.0, 9)] * 3), -1).reshape(-1, 3)
    palm, finger = grid * [0.04, 0.05, 0.012] + [0.0, 0.05, 0.0], grid * [0.007, 0.012, 0.007] + [0.0, 0.112, 0.0]
    weights = np.repeat(np.eye(3)[:2], len(grid), 0)
    balls = solids.hand(np.concatenate([palm, finger]), weights, rests, names, "Left")
    assert [ball[0] for ball in balls] == ["LeftHand"] * 4 + ["LeftIndexDistal"]
    assert all(ball[4] == pytest.approx(0.012, abs=0.002) for ball in balls[:4]), "as thick as the palm"
    assert balls[4][2] + balls[4][4] == pytest.approx(0.024, abs=0.001), "the finger's end"
    assert solids.hand(palm, weights[: len(palm)], rests, names, "Right") == []


def test_its_neck_ends_where_a_head_begins(body: Path) -> None:
    neck = json.loads((body / "neck.json").read_text())
    ring, facing, up = (np.array(neck[name]) for name in ("ring", "normals", "neck_up"))
    assert np.abs((ring - ring.mean(0)) @ up).max() < 1e-5, "in one plane"
    length = np.linalg.norm(np.roll(ring, -1, 0) - ring, axis=1).sum()
    assert 0.28 < length < 0.40, "as long as a neck is round"
    assert (((ring - ring.mean(0)) * facing).sum(1) > 0.0).all(), "facing outwards"


def test_it_tells_a_head_where_its_shoulders_are(body: Path) -> None:
    neck = json.loads((body / "neck.json").read_text())
    ring = np.array(neck["ring"]).mean(0)
    axes = np.array([neck["head"][name] for name in ("right", "up", "front")])
    points = (np.array(neck["shoulders"]["points"]) - ring) @ axes.T
    normals = np.array(neck["shoulders"]["normals"]) @ axes.T
    assert np.linalg.norm(normals, axis=1) == pytest.approx(np.ones(len(normals)), abs=0.01)
    assert points[:, 1].min() < -0.35 and points[:, 1].max() < 0.05, "from the neck to the chest"
    gaps = cKDTree(points).query(points, k=2)[0][:, 1]
    assert gaps.max() < 0.02, "no holes: over 2 cm a shoulder curves by a millimetre"
    top = np.abs(points[:, 0]) < 0.12
    top &= points[:, 1] > -0.09
    assert (normals[top, 1] > 0.0).mean() > 0.8, "facing up, for hair to lie on"
    outer = np.abs(points[:, 0]) > 0.21
    assert points[outer, 1].max() < -0.05, "the arms hang"


@pytest.mark.godot
@pytest.mark.render
def test_a_built_body_works_in_godot(body: Path, settings: Settings, tmp_path: Path) -> None:
    # From its folder, and from a project that imported it: as it was built, and with Godot's own import settings.
    project = tmp_path / "project"
    addon = settings.root / "game" / "addons" / "aaa_character"
    shutil.copytree(addon, project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="bodies"\n')
    shutil.copytree(body, project / "people" / "built")
    shutil.copytree(body, project / "people" / "plain", ignore=shutil.ignore_patterns("*.import"))
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    script = "res://addons/aaa_character/body_check.gd"
    people = [str(body), "res://people/built", "res://people/plain"]
    lines = here.build(script, [str(tmp_path), *people, "--only=*_front.png"], rendered=True)["lines"]
    report, *imported = (json.loads(line[len(MARK) :]) for line in lines if line.startswith(MARK))

    assert report["hidden"][0] > 5000 and len(imported) == 2
    for other in imported:
        assert other["dressed"] and other["ring"][1] > 0.999
        assert other["hidden"][0] == pytest.approx(report["hidden"][0], rel=0.01), "the same skin is hidden"
        assert other["hidden"][1:] == pytest.approx(report["hidden"][1:], abs=0.003), "in the same place"
    assert report["dressed"] and set(report["bones"]["lacks"]) == {"LeftEye", "RightEye", "Jaw"}
    assert report["ring"][0] > 20 and report["ring"][1] > 0.999, "a turned head opens no slit"
    assert report["collar"] < 0.03, "no scrap of the suit is left on the neck"
    if report["joints"]:  # an engine with PoseDriver3D
        assert report["joints"]["drivers"] == 12 and report["joints"]["poses"] == 36
        assert report["joints"]["meshes"] == 2, "the suit bends with the skin"
        assert report["joints"]["least"] > 0.99 and report["joints"]["left"] < 0.01
    moved = report["collarbones"]
    for side in ("Left", "Right"):
        up, back = zip(*(moved[f"side {angle} {side}"][:2] for angle in (60, 90, 120, 150)), strict=True)
        assert list(up) == sorted(up) and up[3] == pytest.approx(10, abs=1), "about 10 degrees over the whole way"
        assert 5 < up[2] < 9 and 13 < back[2] < 21, "people: 6 up and 16 back at 120, over three directions of the arm"
        assert back[1] - moved[f"front 90 {side}"][1] == pytest.approx(15, abs=2), "less far for an arm to the front"
        assert moved[f"little 120 {side}"][0] == pytest.approx(up[2] - 2.9, abs=0.3), "only what the animation leaves"
        assert moved[f"own 120 {side}"][0] == 0.0, "nothing on top of an animation that lifts them enough itself"
        assert moved[f"own 120 {side}"][1] == pytest.approx(back[2], abs=1)
    assert max(off for _, _, off in moved.values()) < 0.1, "the arms point where the pose points them"
    rolls = report["pelvis"]
    assert rolls["stand 0"][0] == rolls["behind -20"][0] == 0.0, "only a raised thigh takes the pelvis along"
    assert rolls["one 40"][0] == pytest.approx(7.2, abs=0.5) and rolls["one 80"][0] == pytest.approx(14.4, abs=0.5), (
        "18%"
    )
    assert rolls["both 90"][0] == pytest.approx(16.2, abs=0.5)
    assert rolls["own 80"][0] == 0.0, "nothing on top of an animation that rolls it enough itself"
    assert max(off for _, off, _ in rolls.values()) < 0.1, "chest and thighs keep the direction of the pose"
    assert max(moved for _, _, moved in rolls.values()) < 0.002, "and the legs their place"
    for side, (along, above, palm) in report["fist"].items():
        assert 0.2 < along < 0.8, f"{side}: the thumb lies between the knuckles of the middle finger"
        assert 0.012 < above < 0.022, "on the finger, not in it"
        assert 0.015 < palm < 0.035, "and the fingertip on the palm"
    reach = report["reach"]
    for side in ("Left", "Right"):
        assert reach[f"leg_front {side}"] == pytest.approx(90, abs=0.2) and reach[f"arm_up {side}"] == pytest.approx(
            130, abs=0.2
        )
        for pose, low, most in (
            ("leg_too_far_front", 120, 140),
            ("leg_back", 30, 44),
            ("leg_out", 44, 56),
            ("leg_in", 36, 48),
            ("leg_turned", 48, 56),
            ("arm_behind", 50, 70),
            ("arm_turned", 100, 116),
            ("arm_turned_out", 84, 96),
            ("toes_up", 68, 78),
            ("toes_down", 40, 46),
        ):
            assert low < reach[f"{pose} {side}"] < most, pose
    assert reach["trunk_little"] == pytest.approx(60, abs=0.2), "what people do stays"
    for pose, most in {"front": 85, "back": 35, "side": 40, "turned": 50}.items():
        assert 0.9 * most < reach[f"trunk_{pose}"] < most + 0.1, "the bones of the back share one limit"
    for pose, most in {"front": 75, "back": 80, "side": 60, "turned": 88}.items():
        assert 0.9 * most < reach[f"neck_{pose}"] < most + 0.1
    limits = report["limits"]
    for side in ("Left", "Right"):
        for joint, angle in (
            ("Hand", 45),
            ("LowerArm", 80),
            ("LowerLeg", 130),
            ("Foot", 45),
            ("Foot", -40),
            ("MiddleProximal", 50),
        ):
            assert limits[f"{joint} {angle} {side}"] == pytest.approx(abs(angle), abs=0.2), "what people do stays"
        assert 60 < limits[f"Hand 90 {side}"] < 72 and 60 < limits[f"Hand -100 {side}"] < 69
        assert limits[f"LowerArm 170 {side}"] < 135, "counted from a straight arm, which it is not built with"
        assert 140 < limits[f"LowerLeg 175 {side}"] < 160 and limits[f"LowerLeg -30 {side}"] < 13, "no knee bends back"
        assert 50 < limits[f"Foot 90 {side}"] < 60.1
        for joint, most in (("Proximal", 90), ("Intermediate", 100), ("Distal", 70)):
            pushed_to = 100 if joint == "Distal" else 120
            assert most - 30 < limits[f"Middle{joint} {pushed_to} {side}"] < most, "from straight, and built curled"
    for bone, found in report["forearms"].items():
        assert found["turns"] == pytest.approx([0.0, 80 / 3, 160 / 3, 80.0, 80.0], abs=3.0), f"{bone}: shared out"
        assert found["off"] < 0.1 and found["beside"] < 1e-4, "the hand stays where the pose has it"
    pushed = report["pushed"]
    assert pushed["clear"] == [0.0, 0.0, 0.0], "an arm that touches nothing stays"
    for name in ("belly", "heavy belly", "thigh"):
        assert pushed[name][0] > 0.04 and pushed[name][1] < 0.005, f"{name}: the arm comes out"
    assert pushed["heavy belly"][0] > pushed["belly"][0] + 0.01, "the outline grows with the body"
    assert report["cut"] < 0.02, "arms do not swing out when an animation starts"
    led = report["led"]  # a thigh rises through a hand
    assert led["with"][0] < 0.003, "the hand slides over the leg"
    assert led["with"][1] < 0.1 and led["with"][1] < 0.6 * led["without"][1], "and nothing throws it"
    assert report["apart"] > 0.0, "the shorts' legs do not cut through each other"
    assert max(report["level"]) < 0.5, "Godot's humanoid pose holds the arms level and the legs upright"
    for name, (height, low) in report["sizes"].items():
        assert abs(low) < 1e-3, f"{name}: it stands on the ground"
        if not name.startswith(("height", "legs")):
            assert height == pytest.approx(1.70, abs=0.02), name
    assert report["sizes"]["height +1"][0] > 1.72 and report["sizes"]["height -1"][0] < 1.54


def _project(settings: Settings, tmp_path: Path, body: Path) -> Platform:
    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="bodies"\n')
    shutil.copytree(body, project / "people" / "built")
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    return here


@pytest.mark.godot
def test_clothes_put_on_and_off_many_times_leave_nothing_behind(body: Path, settings: Settings, tmp_path: Path) -> None:
    """From files each time a part is worn it has new meshes: what is cut out of them must go with them."""
    dressed = tmp_path / "dressed"
    shutil.copytree(body, dressed)
    shutil.copy(dressed / "suit.glb", dressed / "shirt.glb")  # a second part, which hides some of the first
    about = json.loads((dressed / "body.json").read_text())
    about["covered"]["shirt"] = []
    about["covered_parts"] = {"shirt": {"suit": list(range(0, 4000))}}
    (dressed / "body.json").write_text(json.dumps(about))
    here = _project(settings, tmp_path, dressed)
    script = "res://addons/aaa_character/wear_check.gd"
    for folder in (str(dressed), "res://people/built"):  # from its folder, and imported
        lines = here.build(script, [folder, "suit", "shirt", "20"])["lines"]
        report = json.loads(next(line[len("BUILD WEAR ") :] for line in lines if line.startswith("BUILD WEAR ")))
        files = {level["file"] for level in about["levels"]["suit"]}  # two levels can share one
        assert report["cut"] == len(files) > 1, "the suit is cut out once for each of its meshes"
        assert report["same"], "a level that comes back is not cut out again"
        assert report["over_only"] == 0 and report["known"] == [0] * 20
        late = report["objects"][4:]
        assert max(late) - min(late) <= 2, "nothing is left behind"
        assert max(report["memory"][-5:]) < 1.01 * max(report["memory"][4:9]), "and memory stays as it is"


@pytest.mark.godot
@pytest.mark.render
def test_a_body_far_away_is_lighter(body: Path, settings: Settings, tmp_path: Path) -> None:
    here = _project(settings, tmp_path, body)
    script = "res://addons/aaa_character/body_levels_check.gd"
    lines = here.build(script, ["-", str(body), "res://people/built"], rendered=True)["lines"]
    reports = [json.loads(line[len("BUILD LEVELS ") :]) for line in lines if line.startswith("BUILD LEVELS ")]
    about = json.loads((body / "body.json").read_text())["levels"]
    assert len(reports) == 2
    for report in reports:  # from its folder, and imported
        assert report["full"] == 0
        for number, level in enumerate(report["levels"]):
            assert level["level"] == number + 1
            assert level["weight"] == level["suit_weight"] == pytest.approx(0.6), "it keeps its shape, and so its suit"
            assert level["joints"] == (number < 3), "nobody sees the joints of somebody that far away"
            assert level["helpers"] == (number < 3 or report["engine"]), "but an arm in a leg"
            assert level["every"] == (2 if number > 1 and not report["engine"] else 1)
            if report["engine"]:
                assert level["deep"] < 3, "millimetres that an arm is in the body, however far away"
            assert level["vertices"] <= about["body"][number]["vertices"], "what the suit covers is left out"
            assert level["suit"] <= about["suit"][number]["vertices"]
        built, now = report["left_out"]["built"], report["left_out"]["now"]
        assert set(now) - set(built) == {"right_knee_45"}, "it was there, and only it was taken from the lightest suit"
        assert not [shape for shape in built if "knee" in shape], "so all other shapes of the knees are compared"
        assert report["kept"] == [], "what a game set and what a pose bends stays at every level, out and back"
        assert report["finest"] == [], "hair is laid on the finest body, and the one that is shown stays as it was"
        *under, off = report["under"]
        assert under == under[::-1] and 0.2 < min(under) <= max(under) < 0.8, "a suit under a shirt stays hidden there"
        assert off == 1.0, "and shows again without it"
        for part, arms in report["walk"].items() if report["engine"] else []:
            assert {3, 4} <= set(arms["levels"]) or part.startswith("cuts"), f"{part} has to cross the last change"
            assert 4 in arms["levels"] and arms["deep"] < 3 and arms["pixels"] < 1, f"an arm in the body: {part} {arms}"
        assert report["bare"]["triangles"] == sum(about["body"][report["bare"]["level"] - 1]["triangles"])
        out = [report["at"][key] for key in ("0.4", "1.0", "2.0", "4.0", "8.0", "16.0", "32.0")]
        assert out == sorted(out) and out[0] == 1 and out[-1] == 4
        assert report["at"]["back 1.0"] == out[1] and report["steady"] and report["awake"]


@pytest.mark.godot
def test_the_engine_holds_arms_as_the_script_does(body: Path, settings: Settings, tmp_path: Path) -> None:
    here = _project(settings, tmp_path, body)
    lines = here.build("res://addons/aaa_character/solid_body_check.gd", [str(body)])["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD SOLID "))[len("BUILD SOLID ") :])
    if not report["engine"]:
        pytest.skip("this engine has no LimbCollisionSolver3D, so the script does the work")
    for every in ("every_1", "every_2"):  # millimetres
        assert report[every]["pose_deep"] > 50, "or the arms would not touch anything"
        assert report[every]["asked"] < 0.1, "both tell how deep the pose of now is, not that of the last frame"
        assert report[every]["after_settle"] < 0.01, "a pose that has nothing to do with the last one is left alone"
        assert report[every]["most"] < 0.5 and report[every]["mean"] < 0.01
        assert report[every]["engine_deep"] == pytest.approx(report[every]["script_deep"], abs=0.1)
    assert report["every_1"]["engine_deep"] < 3


@pytest.mark.godot
def test_a_hanging_upper_arm_stays_beside_the_chest(body: Path, settings: Settings, tmp_path: Path) -> None:
    here = _project(settings, tmp_path, body)
    lines = here.build("res://addons/aaa_character/solid_body_check.gd", [str(body)])["lines"]
    found = json.loads(next(line for line in lines if line.startswith("BUILD BESIDE "))[len("BUILD BESIDE ") :])
    print("BESIDE", found)
    assert found["pose_deep"] > 5, "or the arms would not be in the chest to begin with"
    assert found["deep"] < 0.4 * found["pose_deep"]
    assert 2 < found["swing"] < found["sleeve"] < 10.4, "still an arm that hangs, a little farther out in a sleeve"
    assert found["step"] < 1, "and it moves evenly"
    assert found["free"] < 0.01, "arms that touch nothing are left alone"
    assert found["off"] < 0.01, "and so are those of somebody far away"


@pytest.mark.godot
def test_joints_far_from_their_limits_are_skipped_and_no_others(body: Path, settings: Settings, tmp_path: Path) -> None:
    here = _project(settings, tmp_path, body)
    for script in ("joint_limits_reference.gd", "joint_limits_same.gd"):
        shutil.copy2(Path(__file__).parent / "gdscripts" / script, tmp_path / "project" / script)
    lines = here.build("res://joint_limits_same.gd", [str(body)])["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD LIMITS "))[len("BUILD LIMITS ") :])
    assert sum(found["poses"] for kind, found in report.items() if kind.startswith("random")) == 1600
    for kind, found in report.items():
        # Degrees. Nearly all agree within 0.0002, but Godot's rotation from one direction to another is none at all
        # below 0.041, and an arm just past its limit falls on either side of that by rounding.
        assert found["off"] < 0.05, (kind, found)
        assert found["held"] > 100 or kind == "random_10", f"{kind}: hardly any joint reached a limit"


@pytest.mark.godot
@pytest.mark.render
def test_a_crowd_of_bodies_is_measured(body: Path, settings: Settings, tmp_path: Path) -> None:
    here = Platform(dataclasses.replace(settings, artifacts=tmp_path, read_paths=(*settings.read_paths, body)))
    report = here.body_bench([str(body)], [3], 0.1, (640, 360))
    crowds = {crowd["way"]: crowd for crowd in report["crowds"]}
    assert set(crowds) == {"full", "finest", "levels", "levels, all helpers"}
    assert crowds["full"]["vertices"] > crowds["finest"]["vertices"] > 2 * crowds["levels"]["vertices"] > 0
    assert min(crowds["full"]["triangles"], crowds["finest"]["triangles"]) > crowds["levels"]["triangles"] > 0
    assert all(
        crowd["frame_ms"] > 0 and crowd["frame_ms_no_helpers"] > 0 and crowd["gpu_ms"] > 0 and crowd["people"] == 3
        for crowd in crowds.values()
    )
    assert [(jump["from"], jump["to"]) for jump in report["jumps"]] == [(1, 2), (2, 3), (3, 4)]
    away = [jump["metres"] for jump in report["jumps"]]
    assert away == sorted(away)
    assert report["worst_switch_drop"] < 0.02, "G1's budget for POP, over the part of the picture that a person fills"


@pytest.mark.godot
@pytest.mark.render
def test_hair_lies_the_same_on_a_body_that_changes_its_level(
    tools: None, settings: Settings, body: Path, tmp_path: Path
) -> None:
    import groom
    import guides

    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="hair"\n')
    shutil.copytree(body, project / "woman")
    round_it = np.random.default_rng(3).uniform(-2.2, 2.2, 3000)  # from ear to ear, down past the shoulders
    way = np.column_stack([np.sin(round_it), np.zeros(3000), -np.cos(round_it)])
    points = (way * 10.0 + [0.0, 6.0, 0.0])[:, None] + np.linspace(0.0, 1.0, 16)[None, :, None] * (
        way[:, None] * 5.0 + [0.0, -34.0, 0.0]
    )
    groom.write(project / "long.hair", groom.Strands(points, way, np.full((3000, 3), 0.1)), np.zeros(3000, int))
    guides.make(project / "long.hair")
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    lines = here.build(
        "res://addons/aaa_character/hair_levels_check.gd", ["res://woman", "res://long.hair"], rendered=True
    )["lines"]
    mark = "BUILD HAIR LEVELS "
    report = json.loads(next(line[len(mark) :] for line in lines if line.startswith(mark)))
    for way_of_it, found in report.items():
        assert len(found["levels"]) > 1, f"{way_of_it}: it changed its level"
        assert found["touched"] > 1000, "it lies on the shoulders"
        assert found["apart"] < 0.01, f"{way_of_it}: the level that is shown makes no difference to the hair"
        assert found["bones"] < 0.1, "it goes by the bones as they are drawn, not as the animation had them"
        assert max(found["deep"]) < 7.0, f"{way_of_it}: it stays out of the skin"  # one frame of 960 has more than 4


@pytest.mark.godot
@pytest.mark.render
def test_clothes_lie_the_same_on_a_body_that_changes_its_level(
    tools: None, settings: Settings, body: Path, tmp_path: Path
) -> None:
    import sew

    project = tmp_path / "project"
    shutil.copytree(settings.root / "game" / "addons" / "aaa_character", project / "addons" / "aaa_character")
    (project / "project.godot").write_text('config_version=5\n\n[application]\n\nconfig/name="cloth"\n')
    shutil.copytree(body, project / "woman")
    sew.make(project / "woman", "t_shirt", "t_shirt", spacing=0.02, over=["suit"])
    here = Platform(dataclasses.replace(settings, project=project, artifacts=tmp_path / "artifacts"))
    here.import_assets()
    lines = here.build("res://addons/aaa_character/cloth_levels_check.gd", ["res://woman", "t_shirt"], rendered=True)[
        "lines"
    ]
    mark = "BUILD CLOTH LEVELS "
    report = json.loads(next(line[len(mark) :] for line in lines if line.startswith(mark)))
    for way, found in report.items():
        assert len(found["levels"]) > 1, f"{way}: it changed its level"
        assert found["touched"] > 1000 and found["bones"] < 0.1
        assert found["apart"] < 0.01, f"{way}: the level that is shown makes no difference to the cloth"
        assert max(found["deep"]) < 10.0, f"{way}: it stays out of the body"
        assert found["hand_in_body"] < 3.0, f"{way}: and hands do"
