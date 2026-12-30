"""Joints that bend: with its shape, skin that the engine moves must keep the thickness of the limb."""

from __future__ import annotations

import sys
from dataclasses import replace
from pathlib import Path

import numpy as np
import pytest
from scipy.spatial.transform import Rotation

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "blender" / "character"))

import bending

ELBOW = {bend.name: bend for bend in bending.BENDS if bend.name.startswith("elbow")}

RADIUS, LONG = 0.05, 0.6
NAMES, PARENTS = ["Root", *(s + b for s in ("Left", "Right") for b in ("Arm", "LowerArm"))], [-1, 0, 1, 0, 3]


def _tube(side: float) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """A closed limb across x, its joint in the middle, and how much of the turn the bones give each vertex."""
    rows, round_ = 61, 32
    x = np.linspace(-LONG / 2, LONG / 2, rows)
    angle = np.arange(round_) * 2.0 * np.pi / round_
    points = np.array([[a, RADIUS * np.cos(t), RADIUS * np.sin(t)] for a in x for t in angle])
    points = np.concatenate([points, [[x[0], 0, 0], [x[-1], 0, 0]]]) * [side, 1.0, 1.0]
    faces = []
    for i in range(rows - 1):
        for k in range(round_):
            a, b = i * round_ + k, i * round_ + (k + 1) % round_
            faces += [[a, b, a + round_], [b, b + round_, a + round_]]
    end = (rows - 1) * round_
    for k in range(round_):
        faces += [[len(points) - 2, (k + 1) % round_, k], [len(points) - 1, end + k, end + (k + 1) % round_]]
    share = np.clip(0.5 + side * points[:, 0] / 0.08, 0.0, 1.0)
    return points, np.array(faces)[:, :: 1 if side > 0 else -1], share


def _volume(points: np.ndarray, faces: np.ndarray) -> float:
    a, b, c = points[faces].transpose(1, 0, 2)
    return abs(float(np.einsum("ij,ij->", a, np.cross(b, c)))) / 6.0


@pytest.fixture
def arms(monkeypatch: pytest.MonkeyPatch) -> dict:
    """Both arms, 0.6 m apart, and the shapes of an elbow at 90 degrees."""
    monkeypatch.setattr(bending, "BENDS", [ELBOW["elbow_90"]])
    points, faces, weights, rests = [], [], [], np.tile(np.eye(4), (5, 1, 1))
    for i, side in enumerate((1.0, -1.0)):
        p, f, share = _tube(side)
        faces.append(f + sum(map(len, points)))
        points.append(p + np.array([side * 0.6, 0.0, 0.0]))
        held = np.zeros((len(p), 5))
        held[:, 1 + 2 * i], held[:, 2 + 2 * i] = 1.0 - share, share
        weights.append(held)
        for bone in (1 + 2 * i, 2 + 2 * i):  # Y along the bone
            rests[bone][:3, :3] = Rotation.from_euler("z", -90.0 * side, degrees=True).as_matrix()
            rests[bone][:3, 3] = [side * 0.6, 0.0, 0.0]
    all_points, all_faces, held = (np.concatenate(x) for x in (points, faces, weights))
    made = bending.shapes(all_points, all_faces, held, rests, (NAMES, PARENTS), np.zeros(len(all_points)))
    return {"points": all_points, "faces": all_faces, "shapes": made, "rests": rests, "one": len(points[0])}


def _posed(arms: dict, name: str, corrected: bool) -> np.ndarray:
    shape = arms["shapes"][name]
    centre = arms["rests"][NAMES.index(shape.bone)][:3, 3]
    return shape.posed(arms["points"] + corrected * shape.moves, shape.share, centre)


def test_a_bent_limb_keeps_more_of_its_thickness(arms: dict) -> None:
    one, faces = arms["one"], arms["faces"]
    faces = faces[(faces < one).all(1)]
    whole = _volume(arms["points"][:one], faces)
    without, with_shape = (abs(_volume(_posed(arms, "left_elbow_90", c)[:one], faces) - whole) for c in (False, True))
    assert with_shape < 0.6 * without


def test_the_outside_of_a_bent_elbow_comes_forward(arms: dict) -> None:
    out = np.array([1.0, 0.0, -1.0]) / np.sqrt(2.0)  # the arm lies along x and bends to the front
    reach = [((_posed(arms, "left_elbow_90", c)[: arms["one"]] - [0.6, 0.0, 0.0]) @ out) for c in (False, True)]
    near = np.abs(arms["points"][: arms["one"], 0] - 0.6) < 0.02
    assert reach[1][near].max() > reach[0][near].max() + 0.05 * RADIUS


def test_left_and_right_are_mirror_images(arms: dict) -> None:
    one, mirror = arms["one"], np.array([-1.0, 1.0, 1.0])
    left, right = arms["shapes"]["left_elbow_90"].moves[:one], arms["shapes"]["right_elbow_90"].moves[one:]
    assert np.allclose(left, right * mirror, atol=1e-9) and np.abs(left).max() > 0.001


def test_a_shape_moves_only_its_joint(arms: dict) -> None:
    moves, far = arms["shapes"]["left_elbow_90"].moves, np.abs(arms["points"][:, 0] - 0.6) > 0.2
    assert not moves[far].any()


@pytest.mark.parametrize("angle", [10.0, 30.0, 45.0, 90.0, 140.0])
def test_the_front_of_a_knee_leaves_the_rest_of_the_leg_alone(angle: float) -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = replace(next(bend for bend in bending.BENDS if bend.name == "knee_90"), angle=angle)
    at = bending.joint(knee, points, share, rest, bending.links(points, faces))
    arc = bending.arc(points, at, at.even)
    assert np.linalg.norm(bending.front(arc, at, knee) - arc, axis=1)[np.abs(points[:, 0]) > 0.16].max() < 1e-4


def test_calf_and_thigh_meet_where_skinning_puts_them() -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = next(bend for bend in bending.BENDS if bend.name == "knee_90")
    knee = replace(knee, draws=0.0)  # what the muscles do has a test of its own
    near = bending.links(points, faces)
    at = bending.joint(knee, points, share, rest, near)
    behind = points @ Rotation.from_rotvec(-0.5 * at.turn).apply(bending._directions(at)[1]) < -0.021
    off = np.linalg.norm(bending.bent(knee, at, points, near) - bending.straight(points, at), axis=1)
    assert behind.sum() > 100 and off[behind].max() < 1e-9
    assert off.max() > 0.002, "the front still changes"


def test_a_closed_knee_presses_calf_and_thigh_flat() -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = next(bend for bend in bending.BENDS if bend.name == "knee_140")
    near = bending.links(points, faces)
    at = bending.joint(knee, points, share, rest, near)
    _, out, across = bending._directions(at)
    past = []
    for posed in (bending.straight(points, at), bending.bent(knee, at, points, near)):
        behind = (posed @ out < -0.03) & (np.linalg.norm(posed, axis=1) < 0.2)
        past.append(-(np.where(at.even < 0.5, 1.0, -1.0) * (posed @ across))[behind].min())
    assert past[0] > 0.02, "skinning lets one bulge into the other"
    assert past[1] < 0.3 * past[0]


@pytest.mark.parametrize("name", ["knee_45", "knee_65"])
def test_the_hollow_behind_a_half_bent_knee_becomes_a_corner(name: str) -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = next(bend for bend in bending.BENDS if bend.name == name)
    knee = replace(knee, draws=0.0)  # what the muscles do has a test of its own
    near = bending.links(points, faces)
    at = bending.joint(knee, points, share, rest, near)
    _, out, _ = bending._directions(at)
    front = Rotation.from_rotvec(-0.5 * at.turn).apply(out)
    behind = np.clip(-(points @ front) / RADIUS, 0.0, 1.0)
    points += (0.015 * np.exp(-((points[:, 0] / 0.025) ** 2)) * behind)[:, None] * front  # the hollow of the knee
    at = bending.joint(knee, points, share, rest, near)
    axis, out, across = bending._directions(at)

    def hollow(posed: np.ndarray) -> float:
        """How far the skin behind the knee lies inside the lines of thigh and calf."""
        off = posed - at.centre
        up, deep = off @ across, -(off @ out)
        line = (np.abs(off @ axis) < 0.004) & (behind > 0.9)
        far = [line & (side * up > 0.05) & (side * up < 0.1) for side in (1.0, -1.0)]
        goal = np.max([np.polyval(np.polyfit(up[part], deep[part], 1), up) for part in far], axis=0)
        return float((goal - deep)[line & (np.abs(up) < 0.03)].max())

    before = hollow(bending.straight(points, at))
    assert before > 0.015
    assert hollow(bending.bent(knee, at, points, near)) < 0.4 * before


@pytest.mark.parametrize("name", ["arm_level", "arm_up", "hip_side"])
def test_the_armpit_is_stretched_and_does_not_bulge(name: str) -> None:
    points, faces, share = _tube(1.0)
    turned = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()  # down the limb, along x
    rest = np.eye(4)
    rest[:3, :3] = turned
    bend = next(bend for bend in bending.BENDS if bend.name == name)
    near = bending.links(points, faces)
    at = bending.joint(bend, points, share, rest, near)
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(bending._directions(at)[1])
    under, over = points @ ahead > 0.9 * RADIUS, points @ ahead < -0.5 * RADIUS
    posed, plain = bending.bent(bend, at, points, near), bending.straight(points, at)
    assert under.sum() > 20 and np.linalg.norm(posed - plain, axis=1)[under].max() < 0.001
    assert np.linalg.norm(posed - plain, axis=1)[over].max() > 0.003, "the other side keeps its thickness"


def test_a_string_pulled_over_a_curve_has_no_dents() -> None:
    x = np.linspace(-1.0, 1.0, 41)
    y = 1.0 - x**2 - 0.3 * np.exp(-((x / 0.2) ** 2))
    taut = bending._taut(x, y)
    assert (taut >= y - 1e-12).all() and np.diff(taut, 2).max() < 1e-9
    assert np.allclose(taut[[0, -1]], y[[0, -1]]) and np.allclose(bending._taut(x, 1.0 - x**2), 1.0 - x**2)


def test_a_shin_runs_straight_to_the_corner_of_a_closed_knee() -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = next(bend for bend in bending.BENDS if bend.name == "knee_140")
    near = bending.links(points, faces)
    at = bending.joint(knee, points, share, rest, near)
    _, out, _ = bending._directions(at)
    front = Rotation.from_rotvec(-0.5 * at.turn).apply(out)  # of the straight leg, where a kneecap stands out
    points += (0.02 * np.exp(-((points[:, 0] / 0.05) ** 2)) * np.clip(points @ front / RADIUS, 0.0, 1.0))[
        :, None
    ] * front
    at = bending.joint(knee, points, share, rest, near)
    ahead = Rotation.from_rotvec(at.turn).apply(front)  # the same direction on the shin of the bent leg
    over = [
        (p @ ahead).max() - RADIUS for p in (bending.arc(points, at, at.even), bending.bent(knee, at, points, near))
    ]
    assert over[0] > 0.015, "round a hinge the kneecap swings out past the shin"
    assert over[1] < 0.004


def test_the_crease_keeps_the_lighting_of_skinning(arms: dict) -> None:
    shape, one = arms["shapes"]["left_elbow_90"], arms["one"]
    points = arms["points"][:one] - [0.6, 0.0, 0.0]
    inside, outside = points[:, 2] > 0.03, (points[:, 2] < -0.045) & (np.abs(points[:, 0]) < 0.02)
    assert shape.soft[:one][inside].min() == 1.0 and shape.soft[:one][outside].max() < 0.7
    rng = np.random.default_rng(1)
    plain, wanted = (v / np.linalg.norm(v, axis=1, keepdims=True) for v in rng.normal(size=(2, len(shape.share), 3)))
    turned = shape.turned_normals(plain, wanted, shape.share)[:one]
    assert not turned[inside].any() and np.abs(turned[outside]).max() > 0.1


def test_a_bent_knee_has_a_flat_front_and_not_a_ball() -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = next(bend for bend in bending.BENDS if bend.name == "knee_90")
    near = bending.links(points, faces)
    at = bending.joint(knee, points, share, rest, near)
    axis, out, across = bending._directions(at)
    middle = np.abs(points @ axis) < 0.3 * RADIUS

    def ratio(posed: np.ndarray) -> float:
        """How far out the middle of the front lies, against its upper corner: 1 for a ball."""
        angle, far = np.arctan2(posed @ across, posed @ out), np.hypot(posed @ across, posed @ out)
        corner = np.abs(np.degrees(angle) - 30.0) < 8.0  # the lower one runs into the shin
        return float(far[middle & (np.abs(np.degrees(angle)) < 8.0)].mean() / far[middle & corner].mean())

    assert ratio(bending.arc(points, at, at.even)) == pytest.approx(1.0, abs=0.02)
    assert ratio(bending.bent(knee, at, points, near)) < 0.95


@pytest.mark.parametrize("name", ["wrist_45", "wrist_70", "wrist_90"])
def test_a_folded_wrist_has_corners_and_does_not_swell(name: str) -> None:
    points, faces, share = _tube(1.0)
    points *= [1.0, 0.5, 0.5]  # 5 cm thick
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    wrist = next(bend for bend in bending.BENDS if bend.name == name)
    near = bending.links(points, faces)
    at = bending.joint(wrist, points, share, rest, near)
    back = Rotation.from_rotvec(-0.5 * at.turn).apply(bending._directions(at)[1])
    outside = np.clip(points @ back / 0.025, 0.0, 1.0)
    points -= (0.005 * bending._step(-0.015, 0.015, points[:, 0]) * outside)[:, None] * back  # the step to the hand
    round_ = replace(wrist, tight=1.0, face=0.0, level=False, crease=False)
    line, middle = np.linalg.norm(at.turn), outside > 0.99
    swells, flat = [], []
    for bend in (round_, wrist):
        now = bending.joint(bend, points, share, rest, near)
        posed = bending.bent(bend, now, points, near)
        swells.append(float((posed @ back)[middle & (posed[:, 0] < 0.0)].max()) - 0.025)
        _, out, across = bending._directions(now)
        angle, far = np.arctan2(posed @ across, posed @ out), np.hypot(posed @ across, posed @ out)
        order = np.argsort(angle[middle])
        far = np.interp([0.0, 0.5 * line], angle[middle][order], far[middle][order])
        flat.append(far[0] / far[1])
    assert swells[0] > 0.0004 and swells[1] < 0.5 * swells[0], "the forearm does not lift with the hand"
    if name != "wrist_45":  # so little bent, an arc is nearly as flat
        assert flat[1] < flat[0] - 0.02, "flat between two corners, not a ball"


def _folded_hand(name: str) -> dict:
    """A flat wrist whose hand has a thick heel to the palm's side, folded, as skinning and as the bend leave it."""
    points, faces, share = _tube(1.0)
    points *= [1.0, 0.6, 0.6]
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    wrist = next(bend for bend in bending.BENDS if bend.name == name)
    near = bending.links(points, faces)
    at = bending.joint(wrist, points, share, rest, near)
    palm = -Rotation.from_rotvec(-0.5 * at.turn).apply(bending._directions(at)[1])
    inside = np.clip(points @ palm / 0.03, 0.0, 1.0)
    points += (0.022 * inside * np.exp(-(((points[:, 0] - 0.04) / 0.018) ** 2)))[:, None] * palm
    at = bending.joint(wrist, points, share, rest, near)
    axis = at.turn / np.linalg.norm(at.turn)
    line = np.flatnonzero((inside > 0.99) & (np.abs(points @ axis) < 0.004) & (np.abs(points[:, 0]) < 0.08))
    return {
        "line": line[np.argsort(points[line, 0])],
        "points": points,
        "palm": palm,
        "at": at,
        "bend": wrist,
        "near": near,
    }


@pytest.mark.parametrize("name", ["wrist_45", "wrist_70", "wrist_90"])
def test_the_palm_of_a_folded_hand_stays_clear_of_the_forearm(name: str) -> None:
    hand = _folded_hand(name)
    points, line, at, palm = (hand[key] for key in ("points", "line", "at", "palm"))

    def room(posed: np.ndarray) -> float:
        """The least gap between the forearm and the heel of the hand, metres, a little way out from the crease."""
        arm, heel = posed[line[points[line, 0] < 0.0]], posed[line[np.abs(points[line, 0] - 0.035) < 0.01]]
        along = np.argsort(arm[:, 0])
        return float(np.min(heel @ palm - np.interp(heel[:, 0], arm[along, 0], (arm @ palm)[along])))

    assert room(bending.bent(hand["bend"], at, points, hand["near"])) > 0.01
    if name == "wrist_90":
        assert room(bending.bent(replace(hand["bend"], heel=0.0), at, points, hand["near"])) < 0.006


def test_folding_a_hand_leaves_the_rest_of_the_body_alone() -> None:
    hand = _folded_hand("wrist_90")
    at, far = hand["at"], np.random.default_rng(0).uniform(-1.0, 1.0, (4000, 3))
    far = far[np.linalg.norm(far, axis=1) > 0.13]
    points = np.vstack([hand["points"], far])
    share = np.r_[at.share, np.zeros(len(far))]
    still = replace(at, share=share, even=np.r_[at.even, np.zeros(len(far))])
    np.testing.assert_allclose(bending.folded(points, still, hand["bend"].heel)[-len(far) :], far, atol=1e-9)


def _raised_thigh() -> tuple:
    points, faces, _ = _tube(1.0)
    points *= [1.0, 1.6, 1.6]
    # Some of the pull of a hip reaches far down the thigh, as in a real body's weights.
    share = np.clip(0.5 + points[:, 0] / 0.5, 0.0, 1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    hip = replace(bending.BENDS[0], bone="UpperLeg", axis=(0, 1, 0), angle=-80.0, hinge=False, **bending.HIP)
    hip = replace(hip, face=0.0, crease=False, reach=0.0)
    return points, share, rest, hip, bending.links(points, faces)


def test_the_back_of_a_raised_thigh_does_not_hang() -> None:
    points, share, rest, hip, near = _raised_thigh()
    at = bending.joint(hip, points, share, rest, near)
    back = Rotation.from_rotvec(-0.5 * at.turn).apply(bending._directions(at)[1])
    low = (points @ back > 0.07) & (points[:, 0] > 0.2) & (points[:, 0] < 0.28)

    def hangs(bend: bending.Bend) -> float:
        thigh = Rotation.from_rotvec(-at.turn).apply(bending.bent(bend, at, points, near))
        return float((thigh @ back - points @ back)[low].max())

    assert hangs(hip) < 0.6 * hangs(replace(hip, settles=0.0))


def test_a_raised_leg_draws_the_fold_under_the_buttock_smooth() -> None:
    points, share, rest, hip, near = _raised_thigh()
    back = Rotation.from_rotvec(-0.5 * bending.joint(hip, points, share, rest, near).turn).apply(
        bending._directions(bending.joint(hip, points, share, rest, near))[1]
    )
    behind = points @ back > 0.06
    fold = 0.012 * np.exp(-(((points[:, 0] - 0.12) / 0.025) ** 2)) * behind
    points = points - fold[:, None] * back
    at = bending.joint(hip, points, share, rest, near)

    def depth(skin: np.ndarray) -> float:
        high = Rotation.from_rotvec(-at.turn).apply(skin) @ back
        row = behind & (np.abs(points @ np.cross(back, [1.0, 0.0, 0.0])) < 0.01)
        near_it, at_it = (row & (np.abs(points[:, 0] - x) < 0.012) for x in (0.2, 0.12))
        return float(high[near_it].mean() - high[at_it].mean())

    assert depth(bending.straight(points, at)) > 0.008
    assert depth(bending.bent(hip, at, points, near)) < 0.003


def test_a_bent_knee_flattens_the_front_of_the_thigh_and_keeps_its_girth() -> None:
    points, faces, share = _tube(1.0)
    points *= [1.0, 1.4, 1.4]
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    knee = next(bend for bend in bending.BENDS if bend.name == "knee_90")
    near = bending.links(points, faces)
    at = bending.joint(knee, points, share, rest, near)
    ahead = Rotation.from_rotvec(-0.5 * at.turn).apply(bending._directions(at)[1])
    # A muscle that stands out at the front, half way up.
    belly = 0.012 * np.exp(-(((points[:, 0] + 0.18) / 0.05) ** 2)) * np.clip(points @ ahead / 0.07, 0.0, 1.0)
    points = points + belly[:, None] * ahead
    out = bending.drawn(points, points, at, knee)
    ring = np.abs(points[:, 0] + 0.18) < 0.015
    front, back = (ring & (side * (points @ ahead) > 0.06) for side in (1.0, -1.0))
    moved = (out - points) @ ahead
    assert moved[front].mean() < -0.003, "the front is pulled flat"
    assert -0.004 < moved[back].mean() < -0.0005, "the back grows thicker, by less"
    far = [np.linalg.norm(skin[ring][:, 1:], axis=1).mean() for skin in (points, out)]
    assert abs(far[1] / far[0] - 1.0) < 0.03


def test_the_back_of_a_folded_wrist_has_no_single_corner() -> None:
    points, faces, share = _tube(1.0)
    wrist = next(bend for bend in bending.BENDS if bend.name == "wrist_70")
    rest = np.eye(4)
    rest[:3, :3] = np.array([[0.0, 1.0, 0.0], [-1.0, 0.0, 0.0], [0.0, 0.0, 1.0]])  # the bone points along the limb
    at = bending.joint(wrist, points, share, rest, bending.links(points, faces))
    _, out, across = bending._directions(at)
    arc = bending.arc(points, at, at.share)
    flat = bending.two_rows(arc, at, 0.02)
    top = np.argmax(arc @ out)
    assert 0.001 < (arc - flat)[top] @ out < 0.012, "the corner is taken off"
    assert np.allclose((flat - arc) @ across, 0.0) and (((arc - flat) @ out) > -1e-12).all(), "and nothing added"
    assert not (flat - arc)[(arc @ out) < 0.0].any(), "the palm stays"


def test_flesh_is_pressed_no_deeper_than_it_gives() -> None:
    points, faces, share = _tube(1.0)
    rest = np.eye(4)
    rest[:3, :3] = Rotation.from_euler("z", -90.0, degrees=True).as_matrix()
    bend = replace(ELBOW["elbow_140"], wide=1.0, reach=14.0, gives=0.8)
    at = bending.joint(bend, points, share, rest, bending.links(points, faces))
    arc = bending.arc(points, at, at.even)
    pressed = np.linalg.norm(bending.meet(arc, at, bend) - arc, axis=1)
    assert 0.002 < pressed.max() < 0.008 + 1e-9


def test_normals_come_out_of_skinning_as_they_should_be(arms: dict) -> None:
    shape = replace(arms["shapes"]["left_elbow_90"], soft=np.zeros(len(arms["points"])))
    rng = np.random.default_rng(1)
    plain, wanted = (v / np.linalg.norm(v, axis=1, keepdims=True) for v in rng.normal(size=(2, len(shape.share), 3)))
    at_rest = plain + shape.turned_normals(plain, wanted, shape.share)
    out = at_rest + shape.share[:, None] * (Rotation.from_rotvec(shape.turn).apply(at_rest) - at_rest)
    out /= np.linalg.norm(out, axis=1, keepdims=True)
    assert (out * wanted).sum(1).min() > 0.9999
