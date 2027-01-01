"""Cloth over raised thighs: what is held stays, legs push cloth out of the way, and shapes mix as in the engine."""

import sys
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

pytest.importorskip("scipy")
sys.path.insert(0, str(Path(__file__).parents[1] / "blender" / "character"))
import build_body
import drape
import pierced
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


def test_past_the_end_of_a_sleeve_that_is_worn_there_is_no_inside() -> None:
    """A wide sleeve over a thin arm: cloth may pass its end, whatever the slant of the normals there says."""
    around, rows = 64, 25
    turn = np.arange(around) * 2.0 * np.pi / around
    high = np.linspace(-0.06, 0.06, rows)
    ways = np.stack([np.cos(turn), 0.0 * turn, np.sin(turn)], 1)
    points = (0.05 * ways[None] + high[:, None, None] * np.array([0.0, 1.0, 0.0])).reshape(-1, 3)
    slant = np.where(np.abs(high) > 0.055, np.sign(high), 0.0)[:, None, None] * np.array([0.0, -1.0, 0.0])
    normals = (ways[None] + slant).reshape(-1, 3)
    normals /= np.linalg.norm(normals, axis=1, keepdims=True)
    ends = np.zeros_like(points)
    ends[:around, 1], ends[-around:, 1] = -1.0, 1.0
    arm = drape.Solid(points * [0.4, 2.0, 0.4], np.tile(ways, (rows, 1)))
    past, beside = np.array([[0.05, 0.075, 0.0]]), np.array([[0.045, 0.0, 0.0]])
    assert arm.over(points, normals).distance(past)[0] < 0.0, "without the ends it is taken for inside"
    worn = arm.over(points, normals, ends=ends)
    assert worn.distance(past)[0] > 0.0
    assert worn.distance(beside)[0] < 0.0, "within the sleeve nothing changes"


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


def test_cloth_stays_outside_what_a_raised_arm_draws_out() -> None:
    flat, triangles = _sheet(41, 0.01)
    still = np.zeros((len(flat), 3))
    wall = np.column_stack([flat[:, 0] - 0.1, flat[:, 1] + 1.0, np.zeros(len(flat))])  # faces forwards
    joint = np.array([0.1, 1.2, 0.0])
    names = ["Chest", "LeftUpperArm", "RightUpperArm"]
    arm = np.ones(len(flat))  # it turns as one
    weights = np.stack([1.0 - arm, arm, 0.0 * arm], 1)
    rests = np.tile(np.eye(4), (3, 1, 1))
    rests[1, :3, 3], rests[2, :3, 3] = joint, joint * [-1.0, 1.0, 1.0]
    out = still + np.exp(-(((wall - joint) / 0.03) ** 2).sum(1))[:, None] * [0.0, 0.0, 0.01]
    under = sew.Body(wall, triangles, weights, names, rests, {"left_arm_up": (out, still)}, {}, len(flat))
    cloth = sew.Garment(
        wall + np.array([0.0, 0.0, 0.004]), still, flat, triangles, np.arange(len(flat)), len(triangles)
    )
    shapes = {"left_arm_up": (0.3 * out, still)}
    sew.over_raised(cloth, weights, shapes, under, under)
    lies = cloth.points + shapes["left_arm_up"][0] - wall - out  # both turn with the arm alike
    assert lies[:, 2].min() > 0.5 * sew.OVER, "it came 3 mm through"
    far = np.linalg.norm(wall - joint, axis=1) > 0.12
    assert np.abs(shapes["left_arm_up"][0][far]).max() < 1e-4, "and is left alone elsewhere"
    plain = np.array([0.0, 0.0, 1.0])
    true = build_body.normals(cloth.points + shapes["left_arm_up"][0], triangles)
    to, wide = sew.PITS["arm_up"]
    pit = np.linalg.norm(wall - joint - to, axis=1) < wide - 0.05
    assert np.abs(plain + shapes["left_arm_up"][1] - true)[pit].max() < 0.01, "lit as it lies"


def _tube(radius: float) -> tuple[np.ndarray, np.ndarray]:
    round_, high = np.meshgrid(np.linspace(0.0, 2.0 * np.pi, 48, endpoint=False), np.linspace(0.8, 1.4, 61))
    out = np.stack([np.sin(round_), np.zeros_like(high), np.cos(round_)], -1).reshape(-1, 3)
    tube = radius * out + np.array([0.0, 1.0, 0.0]) * high.reshape(-1, 1)
    at = np.arange(60 * 48).reshape(60, 48)
    beside = np.roll(at, -1, 1)
    faces = np.concatenate(
        [np.stack(x, -1).reshape(-1, 3) for x in ((at, beside, at + 48), (beside, beside + 48, at + 48))]
    )
    return tube, faces


def test_what_a_hem_bares_when_it_rides_up_is_not_hidden() -> None:
    tube, faces = _tube(0.15)
    out = (tube - [0.0, 1.0, 0.0] * tube) / 0.15
    cloth = sew.Garment(tube, out, tube[:, :2], faces, np.arange(len(tube)), len(faces))
    held = np.zeros((len(tube), 2))
    held[:, 0] = 1.0
    skin = SimpleNamespace(points=tube - 0.01 * out, weights=held, names=["Chest", "LeftUpperArm"])
    height = skin.points[:, 1]
    hidden = sew.covered(cloth, held, skin, chest=1.2)  # type: ignore[arg-type]
    assert not hidden[height < 0.8 + sew.RIDES - 0.01].any(), "a step lifts the hem"
    assert not hidden[height > 1.4 - sew.EDGE + 0.01].any()
    assert hidden[(height > 0.8 + sew.RIDES + 0.01) & (height < 1.4 - sew.EDGE - 0.01)].all()
    # The same as a sleeve: one looks further into that, at the arm, but not at what is worn under it.
    sleeve = held[:, ::-1]
    arm = SimpleNamespace(points=skin.points, weights=sleeve, names=skin.names)
    for gapes in (sew.UNDER, sew.GAPES):
        hidden = sew.covered(cloth, sleeve, arm, chest=0.0, gapes=gapes)  # type: ignore[arg-type]
        end = np.minimum(height - 0.8, 1.4 - height)
        assert not hidden[end < gapes - 0.01].any() and hidden[end > gapes + 0.01].all()


def test_nothing_shows_in_the_fold_of_an_armpit() -> None:
    """Cloth sinks a little into what is under it there, and the end of a short sleeve is near."""
    side = np.linspace(-0.1, 0.1, 41)
    a, b = (x.ravel() for x in np.meshgrid(side, side))
    row = np.arange(len(side) - 1)
    first = (row[:, None] * len(side) + row).ravel()
    faces = np.concatenate([np.stack([first, first + 1, first + 42], 1), np.stack([first, first + 42, first + 41], 1)])
    spots = np.stack([a, b + 1.3, np.zeros_like(a)], 1)
    out = np.tile([0.0, 0.0, 1.0], (len(a), 1))
    cloth = sew.Garment(spots, out, spots[:, :2], faces, np.arange(len(a)), len(faces))
    sleeve = (a > 0.05).astype(float)  # its end is at 0.1
    held = np.stack([1.0 - sleeve, sleeve], 1)
    sunk = 0.004 * np.exp(-(((a - 0.03) / 0.02) ** 2) - (b / 0.02) ** 2)
    under = spots + np.stack([0 * a, 0 * a, 2 * sunk - 0.002], 1)  # comes through the cloth in the middle
    limb = (a > 0.075).astype(float)
    skin = SimpleNamespace(points=under, weights=np.stack([1.0 - limb, limb], 1), names=["Chest", "LeftUpperArm"])
    hidden = sew.covered(cloth, held, skin, chest=1.0, gapes=sew.EDGE)  # type: ignore[arg-type]
    inside = np.abs(b) < 0.06
    assert hidden[inside & (a > -0.06) & (limb < 0.5)].all(), "the side of the chest, up to the sleeve"
    assert not hidden[limb > 0.5].any(), "the arm shows in the end of the sleeve"


def test_what_is_deep_in_an_armpit_is_covered() -> None:
    """The nearest cloth there is a fold of the sleeve with its back to the chest, not the cloth over the chest."""
    shirt, faces = _tube(0.15)
    fold, _ = _tube(0.095)
    points = np.concatenate([shirt, fold])
    out = points * [1.0, 0.0, 1.0]
    out /= np.linalg.norm(out, axis=1)[:, None]
    triangles = np.concatenate([faces, faces + len(shirt)])
    cloth = sew.Garment(points, out, points[:, :2], triangles, np.arange(len(points)), len(triangles))
    held = np.repeat([[1.0, 0.0], [0.0, 1.0]], len(shirt), axis=0)
    skin, _ = _tube(0.12)
    chest = SimpleNamespace(points=skin, weights=held[: len(skin)], names=["Chest", "LeftUpperArm"])
    hidden = sew.covered(cloth, held, chest, chest=0.0)  # type: ignore[arg-type]
    assert hidden[(skin[:, 1] > 0.9) & (skin[:, 1] < 1.3)].all()
    outside = SimpleNamespace(points=_tube(0.18)[0], weights=chest.weights, names=chest.names)
    assert not sew.covered(cloth, held, outside, chest=0.0).any(), "what is over it is not"  # type: ignore[arg-type]


def test_a_sleeve_lies_evenly_over_a_shoulder_when_the_arm_hangs() -> None:
    import bending
    from scipy.spatial.transform import Rotation

    side = np.linspace(-0.08, 0.08, 33)
    a, b = (x.ravel() for x in np.meshgrid(side, side))
    row = np.arange(len(side) - 1)
    first = (row[:, None] * len(side) + row).ravel()
    faces = np.concatenate(
        [np.stack([first, first + 1, first + 34], 1), np.stack([first, first + 34, first + 33], 1)]
    )  # facing the wearer's left once the arm hangs
    angle = next(one.angle for one in bending.BENDS if one.name == "arm_down")
    turn = Rotation.from_rotvec([0.0, 0.0, np.radians(angle)])
    centre = np.array([0.17, 1.45, 0.0])
    flat = np.stack([np.full(len(a), 0.05), a, b], 1)  # beside the joint, with the arm down
    folds = 0.003 * np.sin(a / 0.012 * np.pi)

    def built(points: np.ndarray) -> np.ndarray:
        return turn.inv().apply(points) + centre

    if np.cross(*(flat[faces[0, 1:]] - flat[faces[0, 0]]))[0] < 0.0:
        faces = faces[:, ::-1]
    share, still = np.ones((len(a), 1)), np.zeros_like(flat)
    rest = np.eye(4)[None].copy()
    rest[0, :3, 3] = centre
    skin = sew.Body(built(flat), faces, share, ["LeftUpperArm"], rest, {"left_arm_down": (still, still)}, {}, len(flat))
    cloth = built(flat + np.stack([0.006 + folds, 0 * a, 0 * a], 1))
    shapes = {"left_arm_down": (still.copy(), still.copy())}
    sew.eased(sew.Garment(cloth, still, flat[:, 1:], faces, np.arange(len(a)), len(faces)), share, shapes, skin)
    hung = turn.apply(cloth + shapes["left_arm_down"][0] - centre)[:, 0] - 0.05
    inner = np.hypot(a, b) < 0.05
    assert np.ptp(hung[inner]) < 0.3 * np.ptp(folds[inner]), "the folds are gone"
    assert hung[inner].mean() == pytest.approx(0.006, abs=0.001), "and the cloth is as far from the skin"


@pytest.mark.parametrize(
    ("aside", "broad"),
    [(0.0, 0.14), (-0.02, 0.14), (-0.03, 0.25)],
    ids=["arm in the middle", "arm through the sleeve", "arm in the chest"],
)
def test_a_sleeve_and_the_side_of_the_chest_press_each_other_flat(aside: float, broad: float) -> None:
    import bending
    from scipy.spatial.transform import Rotation

    angle = next(one.angle for one in bending.BENDS if one.name == "arm_down")
    down = Rotation.from_rotvec([0.0, 0.0, np.radians(angle)])
    centre = np.array([0.17, 1.45, 0.0])

    def tube(radius: float, top: float, low: float) -> tuple[np.ndarray, np.ndarray]:
        """Around an upright line, facing out."""
        around, rows = 32, 24
        turn, level = np.meshgrid(np.arange(around) * 2 * np.pi / around, np.linspace(top, low, rows))
        points = np.stack([radius * np.sin(turn), level, radius * np.cos(turn)], 2).reshape(-1, 3)
        row, column = (x.ravel() for x in np.mgrid[: rows - 1, :around])
        a, b = row * around + column, row * around + (column + 1) % around
        return points, np.concatenate([np.stack([a, a + around, b], 1), np.stack([b, a + around, b + around], 1)])

    chest, chest_faces = tube(broad, 1.42, 1.15)
    sleeve, sleeve_faces = tube(0.055, -0.03, -0.2)  # from the joint, with the arm down: 2.5 cm into the chest
    arm, arm_faces = tube(0.04, -0.03, -0.25)
    arm += [aside, 0.0, 0.0]  # 2 cm to the side is 5 mm through the sleeve
    spots = np.concatenate([chest, down.inv().apply(sleeve) + centre])
    faces = np.concatenate([chest_faces, sleeve_faces + len(chest)])
    if np.sum(np.cross(*(spots[faces[0, 1:]] - spots[faces[0, 0]])) * spots[faces[0, 0]] * [1, 0, 1]) < 0.0:
        faces, arm_faces = faces[:, ::-1], arm_faces[:, ::-1]
    of_arm = np.arange(len(spots)) >= len(chest)
    weights = np.stack([~of_arm, of_arm, 0 * of_arm], 1).astype(float)
    rest = np.stack([np.eye(4)] * 3)
    rest[1, :3, 3], rest[2, :3, 3] = centre, centre + down.inv().apply([0.0, -0.28, 0.0])
    still = np.zeros_like(arm)
    skin = sew.Body(
        down.inv().apply(arm) + centre, arm_faces, np.tile([0.0, 1.0, 0.0], (len(arm), 1)),
        ["Chest", "LeftUpperArm", "LeftLowerArm"],
        rest, {"left_arm_down": (still, still)}, {}, len(arm),
    )  # fmt: skip
    none = np.zeros_like(spots)
    shapes = {"left_arm_down": (none, none), "left_arm_up": (none, none)}
    garment = sew.Garment(spots, none, spots[:, :2], faces, np.arange(len(spots)), len(faces))

    def deep(swing: float, off: float, there: float) -> float:
        """With the arm so many degrees off the chest, where so much of the shape for a hanging arm is shown."""
        turn = Rotation.from_rotvec([np.radians(-swing), 0.0, 0.0])
        turn = turn * Rotation.from_rotvec([0.0, 0.0, np.radians(angle + off)])
        cloth = garment.points + there * shapes["left_arm_down"][0]
        cloth = np.where(of_arm[:, None], turn.apply(cloth - centre) + centre, cloth)
        return float(sew._depth(cloth[of_arm], cloth, faces[~of_arm[faces].any(1)])[0].max())

    ways = [(swing, off, there) for swing in (-20.0, 0.0, 25.0) for off, there in ((0.0, 1.0), (10.0, 0.4))]
    before = [deep(*way) for way in ways]
    garment = sew.parted(garment, weights, shapes, skin, skin)
    after = [deep(*way) for way in ways]
    assert max(before) > 0.015
    if broad < 0.15:  # else the arm itself is in the chest, and no sleeve fits between them
        assert max(after) < 0.003, (before, after)
    for there in (0.0, 0.5, 1.0):
        cloth = (garment.points + there * shapes["left_arm_down"][0])[of_arm]
        through = sew._depth(cloth, skin.points, arm_faces)[0].max()
        assert through < 0.001, f"the arm comes {1000 * through:.1f} mm through the sleeve"
    assert np.allclose(garment.points + shapes["left_arm_up"][0], spots), "a raised arm leaves the cloth as it was"
    if broad > 0.15:
        return
    moved = garment.points + shapes["left_arm_down"][0] - spots
    assert np.abs(moved[spots[:, 0] < -0.05]).max() < 1e-6, "the other side stays as it is"
    edges = np.concatenate([chest_faces[:, [0, 1]], chest_faces[:, [1, 2]]])
    bent = np.linalg.norm(moved[edges[:, 0]] - moved[edges[:, 1]], axis=1)
    assert (bent / np.linalg.norm(chest[edges[:, 0]] - chest[edges[:, 1]], axis=1)).max() < 1.0, "one even dent"


def test_cloth_past_the_edge_of_a_surface_is_not_in_it() -> None:
    """Behind where a surface would go on, were it longer, is beside it: pushed away from there, a sleeve that was fine
    on one side of an average body was driven 16 mm into the chest."""
    flat, faces = _sheet(11, 0.01)
    sheet = np.column_stack([flat, np.zeros(len(flat))])
    way = np.cross(*(sheet[faces[0, 1:]] - sheet[faces[0, 0]]))
    back = -np.sign(way[2])
    middle = flat.mean(0)
    points = np.array(
        [[*middle, back * 0.005], [*middle, back * 0.02], [flat[:, 0].max() + 0.02, middle[1], back * 0.01]]
    )
    deep = sew._depth(points, sheet, faces)[0]
    assert deep[:2] == pytest.approx([0.005, 0.02], abs=1e-6), "behind it, however deep"
    assert deep[2] == 0.0, "2 cm past its edge"


def test_an_arm_hangs_as_far_off_as_the_chest_is_wide() -> None:
    """What is pressed flat is what the engine lets touch: a broad chest holds the arm further out."""
    import bending
    from scipy.spatial.transform import Rotation

    angle = next(one.angle for one in bending.BENDS if one.name == "arm_down")
    centre, turned = np.array([0.17, 1.45, 0.0]), Rotation.from_rotvec([0.0, 0.0, np.radians(-angle)])
    faces = []
    for row in range(23):
        for a in range(32):
            one, two = row * 32 + a, row * 32 + (a + 1) % 32
            faces += [[one, two, one + 32], [two, two + 32, one + 32]]
    turn, level = np.meshgrid(np.arange(32) * np.pi / 16.0, np.linspace(0.0, 1.0, 24))
    ways = np.stack([np.cos(turn), level, np.sin(turn)], 2).reshape(-1, 3)
    for wide, least, most in ((0.11, 0.0, 0.0), (0.16, 1.0, 12.0), (0.22, 12.0, 30.0)):
        chest = ways * [wide, 0.5, wide] + [0.0, 1.0, 0.0]
        arm = turned.apply(ways * [0.04, 0.3, 0.04] - [0.0, 0.32, 0.0]) + centre
        points, of_arm = np.concatenate([chest, arm]), np.repeat([0.0, 1.0], len(ways))
        rest = np.stack([np.eye(4)] * 3)
        rest[1, :3, 3], rest[2, :3, 3] = centre, centre + turned.apply([0.0, -0.28, 0.0])
        out = np.array(faces)[:, ::-1]  # as seen from outside
        body = sew.Body(
            points, np.concatenate([out, out + len(ways)]), np.stack([1.0 - of_arm, of_arm, 0.0 * of_arm], 1),
            ["Chest", "LeftUpperArm", "LeftLowerArm"], rest, {"left_arm_down": (0.0 * points, 0.0 * points)}, {}, 0,
        )  # fmt: skip
        assert least <= sew.hangs(body, "Left") <= most, wide


def test_a_seam_that_zigzags_is_straightened_and_its_ends_stay() -> None:
    import bending

    flat, faces = _sheet(21, 0.01)
    spots = np.column_stack([flat, np.zeros(len(flat))])
    seam = np.flatnonzero(np.abs(flat[:, 0] - 0.1) < 1e-6)
    # Two pieces that meet in a line: its points are there twice.
    place = np.concatenate([np.arange(len(flat)), seam])
    garment = sew.Garment(spots[place], 0.0 * spots[place], flat[place], faces, place, len(faces))
    seams = sew.along_seams(garment, faces)
    assert sorted(seams[:, 0]) == sorted(seam[1:-1]), "without its two ends"
    bent = spots.copy()
    bent[seam[1:-1], 0] += 0.003 * (-1.0) ** np.arange(len(seam) - 2)
    links = bending.links(spots, faces)
    out = bent + sew.straightened(bent, seams, links)
    assert np.abs(out[seam, 0] - 0.1).max() < 0.0005, "3 mm to each side before"
    assert np.allclose(out[seam[[0, -1]]], spots[seam[[0, -1]]])
    assert np.abs(out - spots).max() < 0.001, "what lies beside it only follows a little"


@pytest.mark.parametrize("side", [1.0, -1.0])
def test_an_arm_to_the_front_points_ahead(side: float) -> None:
    """What the engine shows for an arm that reaches forwards has to be made for one that does."""
    import bending
    from scipy.spatial.transform import Rotation

    bend = next(one for one in bending.BENDS if one.name == "arm_front")
    turn = Rotation.from_rotvec(np.radians(bend.angle) * np.array(bend.axis) * [1.0, side, side])
    built = np.array([side * np.cos(np.radians(47.0)), -np.sin(np.radians(47.0)), 0.0])
    assert turn.apply(built) @ [0.0, 0.0, 1.0] > np.cos(np.radians(5.0))


def test_cloth_that_is_pushed_both_ways_does_not_crumple() -> None:
    import bending

    flat, faces = _sheet(21, 0.01)
    spots = np.column_stack([flat, np.zeros(len(flat))])
    near = np.linalg.norm(flat - 0.1, axis=1) < 0.03
    moves = np.zeros_like(spots)
    moves[near, 2] = np.random.default_rng(0).choice([-0.015, 0.015], near.sum())
    out = sew.calmed(moves, spots, faces, bending.links(spots, faces))

    def longest(by: np.ndarray) -> float:
        a, b = (spots + by)[faces[:, 0]], (spots + by)[faces[:, 1]]
        return float(
            (np.linalg.norm(a - b, axis=1) / np.linalg.norm(spots[faces[:, 0]] - spots[faces[:, 1]], axis=1)).max()
        )

    assert longest(moves) > 2.5 and longest(out) < 1.0 + sew.STRAIN + 0.01
    gentle = 0.004 * np.exp(-(((flat - 0.1) / 0.03) ** 2).sum(1))[:, None] * np.array([0.0, 0.0, 1.0])
    assert np.array_equal(sew.calmed(gentle, spots, faces, bending.links(spots, faces)), gentle), "a soft dent stays"


def test_an_arm_goes_with_the_shoulder_that_it_hangs_on() -> None:
    from scipy.spatial.transform import Rotation

    names = ["UpperChest", "LeftShoulder", "LeftUpperArm", "LeftHand", "RightHand"]
    points = np.array([[0.5, 1.4, 0.0], [0.5, 1.4, 0.0], [0.5, 1.4, 0.0], [0.5, 1.4, 0.0]])
    rests, none = np.tile(np.eye(4), (5, 1, 1)), np.zeros((0, 3))
    rests[1, :3, 3], rests[2, :3, 3] = [0.0, 1.4, 0.0], [0.2, 1.4, 0.0]
    body = sew.Body(none, none, none, names, rests, {}, {}, 0)
    weights = np.eye(5)[[3, 1, 4, 0]]
    weights[3] = [0.5, 0.0, 0.5, 0.0, 0.0]
    lifts = Rotation.from_rotvec([0.0, 0.0, 90.0], degrees=True)
    turns = {"LeftShoulder": lifts, "LeftUpperArm": Rotation.identity()}
    at, mixed = sew._posed(points, weights, body, turns)
    assert at[0] == pytest.approx([0.3, 1.6, 0.0]), "the joint went up with the collarbone, the arm kept its way"
    assert at[1] == pytest.approx([0.0, 1.9, 0.0])
    assert at[2] == pytest.approx(points[2]), "the other side stays"
    assert at[3] == pytest.approx([0.4, 1.5, 0.0]), "half of both"
    assert mixed[1] == pytest.approx(lifts.as_matrix())


def _around(radius: np.ndarray, high: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """A tube along y with that radius at each angle, and its triangles, facing out."""
    count, rows = len(radius), len(high)
    turn = np.arange(count) * 2.0 * np.pi / count
    ring = np.stack([radius * np.sin(turn), 0.0 * turn, radius * np.cos(turn)], 1)
    points = (ring[None] + high[:, None, None] * np.array([0.0, 1.0, 0.0])).reshape(-1, 3)
    row, column = (x.ravel() for x in np.mgrid[: rows - 1, :count])
    a, b = row * count + column, row * count + (column + 1) % count
    return points, np.concatenate([np.stack([a, b, a + count], 1), np.stack([b, b + count, a + count], 1)])


def test_a_collar_stays_off_a_neck_that_bends_back_over_it() -> None:
    from scipy.spatial.transform import Rotation

    neck, neck_faces = _around(np.full(48, 0.05), np.linspace(1.42, 1.62, 41))
    collar, faces = _around(np.full(48, 0.053), np.linspace(1.45, 1.53, 17))
    names = ["UpperChest", "Neck", "LeftShoulder", "LeftUpperArm", "RightShoulder", "RightUpperArm"]
    still, none = np.zeros_like(neck), np.zeros_like(collar)
    rests = np.tile(np.eye(4), (6, 1, 1))
    rests[:, :3, 3] = [[0, 1.3, 0], [0, 1.46, 0], [0.02, 1.4, 0], [0.2, 1.4, 0], [-0.02, 1.4, 0], [-0.2, 1.4, 0]]
    held = np.clip((neck[:, 1] - 1.45) / 0.03, 0.0, 1.0)
    weights = np.stack([1.0 - held, held, *(0.0 * held,) * 4], 1)
    shapes = {f"{side}_{name}": (still, still) for side in ("left", "right") for name in (*sew.LIFTED, "arm_down")}
    body = sew.Body(neck, neck_faces, weights, names, rests, shapes, {}, len(neck))
    own = {name: (none, none) for name in shapes}
    share = np.eye(6)[np.zeros(len(collar), int)]  # it goes with the chest alone
    lit, own_place = build_body.normals(collar, faces), np.arange(len(collar))
    garment = sew.Garment(collar, lit, collar[:, :2], faces, own_place, len(faces))

    def nearest(moves: np.ndarray, bow: tuple[float, float, float]) -> float:
        under = sew._posed(neck, weights, body, {"Neck": Rotation.from_rotvec(bow, degrees=True)})[0]
        out = np.where(pierced.winding(garment.points + moves, under, neck_faces) > 0.5, -1.0, 1.0)
        return float((out * pierced.distance(garment.points + moves, under, neck_faces)).min())

    bow = sew.LIFTED["arm_up"][2]
    assert nearest(none, bow) < -0.002, "else this shows nothing"
    garment = sew.off_neck(garment, share, own, body)
    assert np.abs(garment.points - collar).max() < 1e-3, "at rest it was far enough"
    assert nearest(own["left_arm_up"][0] + own["right_arm_up"][0], bow) > 0.5 * sew.OFF_NECK


def test_a_sharp_fold_in_the_end_of_a_sleeve_opens() -> None:
    turn = np.arange(72) * 5.0
    slack = np.where((turn > 90.0) & (turn < 150.0), 0.075, 0.046)  # 3 cm within 5 degrees
    sleeve, faces = _around(slack, np.linspace(-0.25, -0.02, 24))
    arm, arm_faces = _around(np.full(72, 0.04), np.linspace(-0.4, 0.0, 41))
    at = np.array([0.2, 1.4, 0.0])
    names = ["UpperChest", "LeftUpperArm", "LeftLowerArm", "RightUpperArm", "RightLowerArm"]
    rests = np.tile(np.eye(4), (5, 1, 1))
    rests[1, :3, 3], rests[2, :3, 3], rests[3, :3, 3], rests[4, :3, 3] = at, at - [0, 0.28, 0], -at, -at - [0, 0.28, 0]
    body = sew.Body(arm + at, arm_faces, np.eye(5)[np.ones(len(arm), int)], names, rests, {}, {}, len(arm))
    lit, own_place = build_body.normals(sleeve, faces), np.arange(len(sleeve))
    garment = sew.Garment(sleeve + at, lit, sleeve[:, :2], faces, own_place, len(faces))
    done = sew.rounded(garment, body).points - at
    far = np.hypot(done[:, 0], done[:, 2]).reshape(24, 72)
    steps = np.abs(np.diff(far, axis=1, append=far[:, :1])).max(1)
    assert steps[0] < 0.008 and steps[-1] < 0.008, steps
    assert far.min() > 0.04 + sew.HEM[0], "off the arm"
    assert done[12 * 72 : 13 * 72] == pytest.approx(sleeve[12 * 72 : 13 * 72]), "between its ends it stays"
