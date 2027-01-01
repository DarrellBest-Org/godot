"""build_body.py and AaaBody: whole bodies from measurements."""

from __future__ import annotations

import dataclasses
import functools
import json
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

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
def man(body: Path) -> Path:
    """One of 1.80 m and 80 kg. After `body`, which skips where MakeHuman's files are missing."""
    out = body.parent / "man"
    command = [sys.executable, str(CHARACTER / "build_body.py"), str(out), "--sex", "male", "--size", "512"]
    subprocess.run([*command, "--measure", "stature=1.80", "weight=80"], check=True, capture_output=True, timeout=600)
    return out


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


def test_its_skin_goes_on_unchanged_to_where_a_head_goes_on(tools: None) -> None:
    import body_skin

    rng = np.random.default_rng(1)
    height, angle = rng.uniform(-6.0, 6.0, 20000), rng.uniform(-np.pi, np.pi, 20000)
    spotted = rng.normal(-1.0, 0.2, (20000, 3))
    skin = body_skin.Skin(spotted.copy(), *(rng.uniform(0.2, 0.9, 20000) for _ in range(4)))
    colour = body_skin.at_ring(skin, height, np.full(20000, 6.0), angle, 0.6)
    assert np.array_equal(skin.colour[height < 0.5], spotted[height < 0.5]), "a plain band would show as a line"
    top = height > body_skin.CARRIED
    assert np.allclose(np.exp(skin.colour[top]), colour(angle[top]), atol=1e-3), "the plain head is one colour"
    assert np.allclose(skin.rough[top], 0.6) and np.allclose(skin.oil[top], 0.0)


def test_a_head_can_carry_its_skin_on(body: Path, tools: None) -> None:
    """What neck.json says is enough to paint the skin at the ring as the body has it there."""
    import body_skin

    said = json.loads((body / "neck.json").read_text(encoding="utf-8"))
    ring = np.array(said["ring"])
    skin = body_skin.carried_on(said["paint"], ring)
    mean = np.array(said["colours"])
    assert np.abs(skin.colour - np.log(mean)).mean() < 0.15, "the same skin"
    assert skin.colour[:, 1].std() > 0.02, "with its mottling, not one plain colour"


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


# Muscle, weight and height of a usual and a strong, heavy, tall body, and then the ends of all three together: from
# 1.22 m and 18 kg to 2.45 m and 251 kg, far past the people of the survey.
USUAL = ([0.4, 0.4, 0.5], [0.8, 0.5, 0.7])
ENDS = tuple([float(x) for x in f"{i:03b}"] for i in range(8))


@functools.cache
def _built(sex: str) -> tuple[Any, list[np.ndarray]]:
    """What builds bodies of a sex, and the usual ones and the ends."""
    import build_body

    maker = build_body.Maker(sex)
    return maker, [maker.body(np.concatenate([one, np.zeros(len(build_body.PAIRS))])) for one in (*USUAL, *ENDS)]


def _shoulders(maker: Any, points: np.ndarray) -> list[float]:
    """How much higher each shoulder is than people as tall have it."""
    import anatomy

    points = points - [0.0, points[maker.skin, 1].min(), 0.0]
    near = points[maker.skin]
    usual = maker.survey.given(stature=float(near[:, 1].max()))
    out = []
    for way in (1.0, -1.0):
        at = np.abs(near[:, 0] - way * 0.5 * usual["shoulder_breadth"]) < 0.012
        out.append(near[at, 1].max() + anatomy.ROOF - anatomy.RAISED - usual["shoulder_height"])
    return out


def _hands(maker: Any, points: np.ndarray) -> list[tuple[float, float, float]]:
    """How much more than usual each hand measures across and around, and its wrist around."""
    import anatomy

    found = maker.tape(points, maker.survey)
    usual = maker.survey.given(**{name: found[name] for name in ("stature", "weight", "hand")})
    joints, out = dict(zip(maker.rig.names, maker.rig.heads @ points, strict=True)), []

    def around(share: np.ndarray, at: np.ndarray, along: np.ndarray, across: np.ndarray) -> tuple[float, float]:
        across = across - along * (across @ along) / (along @ along)
        frame = np.stack([along, across, np.cross(along, across)])
        frame /= np.linalg.norm(frame, axis=1)[:, None]
        corners = maker.triangles[(share[maker.triangles] > 0.5).all(1)]
        return anatomy._girth(points, corners[:, [0, 1, 1, 2, 2, 0]].reshape(-1, 2), at, frame)

    for (fore, hand, thumb), side in zip(maker.hands, ("Left", "Right"), strict=True):
        wrist = joints[side + "Hand"]
        knuckles = [joints[side + name + "Proximal"] for name in ("Index", "Middle", "Ring", "Little")]
        along, across = np.mean(knuckles, axis=0) - wrist, knuckles[0] - knuckles[3]
        breadth, girth = around(hand - thumb, wrist + 0.97 * along, along, across)
        arm = wrist - joints[side + "LowerArm"]
        ring = around(fore + hand, wrist - 0.01 * arm / np.linalg.norm(arm), arm, across)[1]
        out.append((breadth - usual["hand_breadth"], girth - usual["hand_girth"], ring - usual["wrist"]))
    return out


@pytest.mark.parametrize("sex", ["female", "male"])
def test_shoulders_are_as_high_as_in_people(tools: None, sex: str) -> None:
    maker, bodies = _built(sex)
    for i, (build, points) in enumerate(zip((*USUAL, *ENDS), bodies, strict=True)):
        most = 0.012 if i < len(USUAL) else 0.014
        assert _shoulders(maker, points) == pytest.approx([0.0, 0.0], abs=most), f"{sex} {build}"


@pytest.mark.parametrize("sex", ["female", "male"])
def test_hands_and_wrists_are_as_wide_as_in_people(tools: None, sex: str) -> None:
    import build_body

    maker, bodies = _built(sex)
    cases = dict(zip(map(str, (*USUAL, *ENDS)), bodies, strict=True))
    for name, size in (("small hands", -1.0), ("large hands", 1.0)):
        own = np.zeros(len(build_body.PAIRS))
        own[list(build_body.PAIRS).index("hands")] = size
        cases[name] = maker.body(np.concatenate([[0.5, 0.5, 0.5], own]))
    for name, points in cases.items():
        for breadth, girth, wrist in _hands(maker, points):
            assert abs(breadth) < 0.001 and abs(girth) < 0.008 and abs(wrist) < 0.001, f"{sex} {name}"


def test_a_limb_without_a_cross_section_is_refused(tools: None) -> None:
    import anatomy

    frame, sides = np.eye(3), np.array([[0, 1], [2, 3], [4, 5]])
    ring = np.array([[0.0, 0.0], [0.02, 0.0], [0.0, 0.03]])
    around = np.stack([np.tile([-0.01, 0.01], 3), *np.repeat(ring, 2, axis=0).T], 1)
    breadth, girth = anatomy._girth(around, sides, np.zeros(3), frame)
    assert breadth == pytest.approx(0.02) and girth == pytest.approx(0.05 + np.hypot(0.02, 0.03))
    for name, points in {"beside it": around + np.array([1.0, 0.0, 0.0]), "a line": around * [1.0, 1.0, 0.0]}.items():
        with pytest.raises(ValueError, match="no cross-section"):
            anatomy._girth(points, sides, np.zeros(3), frame)
            pytest.fail(name)
    away = np.array([[0.5, 1.4, 0.0], [0.6, 1.4, 0.0], [0.5, 1.5, 0.0]])
    joints = np.array([0.02, 1.4, 0.0]), np.array([0.15, 1.4, 0.0])
    with pytest.raises(ValueError, match="no skin"):
        anatomy.lowered(away, np.array([[0, 1, 2]]), np.ones(3), np.zeros(3), joints, 1.4, 0.2)


def test_a_raised_arm_leaves_no_hole_beside_the_neck(body: Path, tools: None) -> None:
    import sew
    from scipy.spatial.transform import Rotation

    one = sew.read(body, "body")
    centre = one.joint("LeftUpperArm")
    arm = [i for i, name in enumerate(one.names) if name.startswith("Left") and sew._of_arm(name)]
    share = one.weights[:, arm].sum(1)[:, None]
    points = one.points + one.shapes["left_arm_up"][0]
    turned = Rotation.from_rotvec([0.0, 0.0, np.pi / 2.0]).apply(points - centre) + centre

    def top(skin: np.ndarray) -> np.ndarray:
        off = skin - centre
        here = (np.abs(off[:, 2]) < 0.08) & (one.points[:, 1] > centre[1] - 0.2)
        return np.array([off[here & (np.abs(off[:, 0] - x) < 0.008), 1].max() for x in (-0.06, -0.04, -0.02, 0.0)])

    sinks = top(one.points) - top(points + share * (turned - points))
    assert sinks.max() < 0.012, "the top of the shoulder goes with the collarbone, not with the arm 3 to 5 cm down"


@pytest.mark.parametrize("part", ["body", "suit"])
def test_every_level_raises_its_arms_as_the_full_one(body: Path, tools: None, part: str) -> None:
    import bending
    import sew
    from scipy.spatial import cKDTree
    from scipy.spatial.transform import Rotation

    def raised(file: str, bend: bending.Bend) -> tuple[np.ndarray, np.ndarray]:
        one = sew.read(body, file)
        centre = one.joint("LeftUpperArm")
        arm = [i for i, name in enumerate(one.names) if name.startswith("Left") and sew._of_arm(name)]
        share = one.weights[:, arm].sum(1)[:, None]
        points = one.points + one.shapes[f"left_{bend.name}"][0]
        turned = Rotation.from_rotvec(np.radians(bend.angle) * np.array(bend.axis)).apply(points - centre) + centre
        near = np.linalg.norm(one.points - centre, axis=1) < 0.25
        return (points + share * (turned - points)), near

    files = [level["file"] for level in json.loads((body / "body.json").read_text())["levels"][part]]
    for bend in (one for one in bending.BENDS if one.name in ("arm_level", "arm_up", "arm_front", "arm_down")):
        full = cKDTree(raised(part, bend)[0])
        for file, most in zip(files, (0.004, 0.004, 0.006, 0.012), strict=True):
            points, near = raised(file, bend)
            assert near.sum() > 20
            assert full.query(points[near])[0].max() < most, f"{file} {bend.name}"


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
    points, same, moved, fewer, old, bare = report["necks"]
    assert points == 128 and same == "", "a head built for this neck"
    assert "3.0 mm" in moved and "127 points and this one 128" in fewer, (
        "one for another neck is noticed, whatever differs"
    )
    assert "does not say" in old and "no neck.json" in bare, "and what is not known is not taken for a fit"
    if report["joints"]:  # an engine with PoseDriver3D
        assert report["joints"]["drivers"] == 12 and report["joints"]["poses"] == 36
        assert report["joints"]["meshes"] == 2, "the suit bends with the skin"
        assert report["joints"]["least"] > 0.99 and report["joints"]["left"] < 0.01
    moved = report["collarbones"]
    for side in ("Left", "Right"):
        up, back = zip(*(moved[f"side {angle} {side}"][:2] for angle in (60, 90, 120, 150)), strict=True)
        out, high = zip(*(moved[f"side {angle} {side}"][3:5] for angle in (60, 90, 120, 150)), strict=True)
        assert min(out) > 0.0 and out[3] > 0.015, "the joint goes outwards, not in to the neck"
        assert list(high) == sorted(high) and 0.03 < high[3] < 0.07, "and up"
        assert list(up) == sorted(up) and up[3] == pytest.approx(10, abs=1), "about 10 degrees over the whole way"
        assert 5 < up[2] < 9 and 13 < back[2] < 21, "people: 6 up and 16 back at 120, over three directions of the arm"
        assert back[1] - moved[f"front 90 {side}"][1] == pytest.approx(15, abs=2), "less far for an arm to the front"
        assert moved[f"little 120 {side}"][0] == pytest.approx(up[2] - 2.9, abs=0.3), "only what the animation leaves"
        assert moved[f"own 120 {side}"][0] == 0.0, "nothing on top of an animation that lifts them enough itself"
        assert moved[f"own 120 {side}"][1] == pytest.approx(back[2], abs=1)
        assert moved[f"side 10 {side}"][0] == pytest.approx(-2.3, abs=0.3), "hanging arms let the shoulders down"
    assert max(one[2] for one in moved.values()) < 0.1, "the arms point where the pose points them"
    straight = report["upper_back"]
    assert straight["none"][0] == 0.0 and straight["one"][0] == pytest.approx(5.5, abs=0.3)
    assert straight["both"][0] == pytest.approx(11, abs=0.3), "people: 11 to 13 degrees with both arms up"
    assert straight["both"][3] > 0.015, "and the chest goes up with it"
    assert straight["own"][0] == pytest.approx(0.0, abs=0.1), "nothing on top of an animation that does it"
    assert max(max(one[1:3]) for one in straight.values()) < 0.1, "head and arms point where they did"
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
    assert found["chain"] < 0.4 * found["chain_off"], "also after all that a body does with a pose"
    fade = found["fade"]
    assert fade["near"] == pytest.approx(fade["back"], abs=0.01) and fade["near"] > 2 and fade["levels"] > 1
    assert fade["far"] < 0.01 and fade["step"] < 1, "it goes evenly as somebody walks away, and comes back"


@pytest.mark.godot
@pytest.mark.parametrize("sex", ["female", "male"])
def test_a_swing_depends_on_the_pose_alone(
    sex: str, request: pytest.FixtureRequest, settings: Settings, tmp_path: Path
) -> None:
    """In every frame and after anything that came before, it is what a slow search of everything finds. Also for the
    heaviest, lightest, tallest and shortest that the sliders make."""
    one: Path = request.getfixturevalue("body" if sex == "female" else "man")
    here = _project(settings, tmp_path, one)
    lines = here.build("res://addons/aaa_character/solid_body_check.gd", [str(one)])["lines"]
    beside = next(line for line in lines if line.startswith("BUILD BESIDE "))
    report = json.loads(beside[len("BUILD BESIDE ") :])
    tie = report["equal_depth"]
    assert tie["moving"], "fixture exercises a positive correction"
    assert tie["winners"] == [0] * 32 + [1] * 16, "equal positive depths use canonical sample order"
    assert tie["worst"] < 1e-6, "correction is independent of both cached indices"
    alone = report["alone"]
    print("ALONE", sex, alone)
    assert set(alone) == {"contact", "trunk", "along", "jumps", "levels", "fades", "shapes"}
    for what, found in alone.items():
        assert found["moved"] > 10 and found["touches"] > 5, f"{what}: or there would be nothing to get wrong"
        assert found["mm"] < 0.01, f"{what}: a hand is not where its pose puts it"
    assert alone["trunk"]["places"] > 10, "the arm touches elsewhere, and another bone, without having moved itself"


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
def test_pelvis_and_forearms_move_as_their_plain_versions(body: Path, settings: Settings, tmp_path: Path) -> None:
    here = _project(settings, tmp_path, body)
    for script in ("pelvis_reference.gd", "forearms_reference.gd", "helpers_same.gd"):
        shutil.copy2(Path(__file__).parent / "gdscripts" / script, tmp_path / "project" / script)
    lines = here.build("res://helpers_same.gd", [str(body)])["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD HELPERS "))[len("BUILD HELPERS ") :])
    kinds = ("small", "large", "sliders", "new rests")
    assert set(report) == {f"{helper} {kind}" for helper in ("pelvis", "forearms") for kind in kinds}
    for kind, found in report.items():
        assert found["poses"] == 300 and found["changed"] > 200, f"{kind}: or there would be nothing to get wrong"
        assert found["off"] < 0.001 and found["mm"] < 0.001, (kind, found)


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
