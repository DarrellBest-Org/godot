"""Painted skin of made-up people: a person's settings must show, the right way round, and the same every time."""

from __future__ import annotations

import sys
import time
import tracemalloc
from dataclasses import replace
from itertools import pairwise
from pathlib import Path
from types import SimpleNamespace

import numpy as np
import pytest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import ageing  # noqa: E402
import bones  # noqa: E402
import expressions  # noqa: E402
import folds  # noqa: E402
import groom  # noqa: E402
import ict_face  # noqa: E402
import person_skin  # noqa: E402
from person import Person, load  # noqa: E402
from skin_maps import LUMINANCE, Atlas, Noise, QuickNoise, Regions, bounced, near  # noqa: E402

SIZE = 256
WHO = Person(seed=3, age=22, melanin=0.1, redness=0.4, freckles=0.0)


def _marks() -> np.ndarray:
    """68 landmarks (Multi-PIE order) of a plain face on the front of `_atlas`, in centimetres."""
    flat = np.zeros((68, 2))
    angle = np.linspace(np.pi, 2.0 * np.pi, 17)
    flat[:17] = np.stack([7.0 * np.cos(angle), 1.0 + 7.5 * np.sin(angle)], 1)
    for start, x in ((17, -4.0), (22, 4.0)):
        flat[start : start + 5] = np.stack([x + np.linspace(-1.8, 1.8, 5), 5.0 + np.array([0, 0.4, 0.5, 0.4, 0])], 1)
    flat[27:31] = np.stack([np.zeros(4), np.linspace(3.5, 0.6, 4)], 1)
    flat[31:36] = np.stack([np.linspace(-1.3, 1.3, 5), np.full(5, -0.6)], 1)
    eye = np.array([[-1.4, 3.4], [-0.6, 3.9], [0.6, 3.9], [1.4, 3.4], [0.6, 3.0], [-0.6, 3.0]])
    flat[36:42], flat[42:48] = eye - np.array([3.2, 0.0]), eye + np.array([3.2, 0.0])
    for start, count, wide, high in ((48, 12, 2.4, 0.8), (60, 8, 2.0, 0.08)):
        angle = np.pi - np.arange(count) * 2.0 * np.pi / count
        flat[start : start + count] = np.stack([wide * np.cos(angle), -3.0 + high * np.sin(angle)], 1)
    return np.column_stack([flat, _depth(*flat.T)])


def _depth(x: np.ndarray, y: np.ndarray) -> np.ndarray:
    return 10.0 * np.sqrt(np.clip(1.0 - (x / 9.0) ** 2 - (y / 14.0) ** 2, 0.04, 1.0))


@pytest.fixture(scope="module")
def atlas() -> Atlas:
    x, y = np.meshgrid(np.linspace(-7.5, 7.5, SIZE), np.linspace(10.0, -8.0, SIZE))
    position = np.stack([x, y, _depth(x, y)], -1).astype(np.float32)
    normal = position / np.linalg.norm(position, axis=-1, keepdims=True)
    return Atlas(position, normal, np.ones((SIZE, SIZE), bool))


@pytest.fixture(scope="module")
def regions() -> Regions:
    return Regions(_marks())


def _colour(maps: dict[str, np.ndarray], where: np.ndarray) -> np.ndarray:
    return ((maps["albedo"][where] / 255.0) ** 2.2).mean(0)


def test_same_person_same_bytes(atlas: Atlas, regions: Regions) -> None:
    who = replace(WHO, age=60, freckles=0.6)
    first, second = person_skin.paint(atlas, regions, who), person_skin.paint(atlas, regions, who)
    assert set(first) == {"albedo", "normal", "surface"}
    for name in first:
        assert first[name].dtype == np.uint8 and first[name].shape == (SIZE, SIZE, 3)
        assert np.array_equal(first[name], second[name]), name
    other = person_skin.paint(atlas, regions, replace(who, seed=4))
    assert not np.array_equal(first["albedo"], other["albedo"])


def test_melanin_darkens_and_never_greys(atlas: Atlas, regions: Regions) -> None:
    cheek = near(atlas.position, regions.marks[35] + [2.4, 0.4, -1.0], 1.5) > 0.2
    colours = [
        _colour(person_skin.paint(atlas, regions, replace(WHO, melanin=m)), cheek) for m in (0.0, 0.25, 0.5, 0.75, 1.0)
    ]
    light = [colour @ LUMINANCE for colour in colours]
    assert all(b < 0.8 * a for a, b in pairwise(light)), light
    assert light[-1] < 0.06 < 0.35 < light[0]
    for red, green, blue in colours:
        assert red > 1.2 * green and green > 1.05 * blue


def test_blood_shows_on_pale_skin_more_than_on_dark(atlas: Atlas, regions: Regions) -> None:
    cheek = near(atlas.position, regions.marks[35] + [2.4, 0.6, -1.0], 1.5) > 0.2

    def flush(melanin: float) -> float:
        ratio = []
        for redness in (0.0, 1.0):
            red, green, _ = _colour(
                person_skin.paint(atlas, regions, replace(WHO, melanin=melanin, redness=redness)), cheek
            )
            ratio.append(red / green)
        return ratio[1] / ratio[0]

    assert flush(0.05) > 1.15
    assert 1.02 < flush(0.95) < flush(0.05)


def test_freckles_speckle_the_nose(atlas: Atlas, regions: Regions) -> None:
    p = atlas.position
    nose = near(p, regions.marks[30], 1.8) > 0.2
    plain = person_skin.paint(atlas, regions, WHO)
    freckled = person_skin.paint(atlas, regions, replace(WHO, freckles=1.0))
    speckle = [maps["albedo"][nose][:, 0].astype(float).std() for maps in (plain, freckled)]
    assert speckle[1] > 1.3 * speckle[0]


def test_eyes_and_scatter_follow_the_skin() -> None:
    pale, dark, old = (person_skin.eye_white(replace(WHO, **s)) for s in ({}, {"melanin": 0.95}, {"age": 80}))
    for white in (pale, dark, old):
        assert 0.95 > white[0] >= white[1] >= white[2] > 0.55
    assert dark[2] < pale[2] and old[2] < pale[2]
    assert [person_skin.scatter_profile(replace(WHO, melanin=m)) for m in (0.1, 0.9)] == [0, 1]


@pytest.mark.parametrize(
    "path", sorted((ROOT / "blender" / "character" / "people").glob("*.json")), ids=lambda p: p.stem
)
def test_example_people_load(path: Path) -> None:
    assert load(path) != Person()


def test_oily_skin_is_smoother(atlas: Atlas, regions: Regions) -> None:
    dry, oily = (person_skin.paint(atlas, regions, replace(WHO, oil=v))["surface"] for v in (0.0, 1.0))
    assert oily[..., 0].mean() < dry[..., 0].mean() - 5
    assert oily[..., 1].mean() > dry[..., 1].mean() + 40


def test_age_deepens_folds(atlas: Atlas, regions: Regions) -> None:
    depths = [
        folds.rest(atlas, regions, replace(WHO, age=age))[0][np.abs(atlas.position[..., 0]) < 4].std()
        for age in (20, 40, 60, 80)
    ]
    assert depths[0] == 0.0
    assert all(b > 1.4 * a for a, b in pairwise(depths)), depths
    assert folds.share_at_rest(replace(WHO, melanin=1.0, age=60)) < folds.share_at_rest(
        replace(WHO, melanin=0.0, age=60)
    )


def test_ageing_sags_the_face_but_keeps_the_lids_on_the_eyes() -> None:
    marks = _marks()
    pushes = ageing.pushes(marks, marks)
    assert np.abs(pushes[36:48]).max() < 1e-6, "the rims of the lids stay"
    assert pushes[30, 1] < -0.1, "the nose drops"
    lips = marks + pushes
    assert np.ptp(lips[48:60, 1]) < 0.85 * np.ptp(marks[48:60, 1]), "the lips thin"
    # A mild push: it may not fold the skin over itself.
    x, y = np.meshgrid(np.linspace(-7, 7, 57), np.linspace(8, -8, 65))
    face = np.stack([x, y, _depth(x, y)], -1)
    moved = face + ageing.pushes(face.reshape(-1, 3), marks).reshape(face.shape)
    assert np.diff(moved[..., 0], axis=1).min() > 0.0 and np.diff(moved[..., 1], axis=0).max() < 0.0


def test_a_heavy_brow_stands_out_over_eyes_that_stay(monkeypatch: pytest.MonkeyPatch) -> None:
    marks = _marks()
    monkeypatch.setattr(bones.ict_face, "FACE", (0, 68))

    def brow(ridge: float) -> np.ndarray:
        head = SimpleNamespace(vertices=marks.copy(), landmarks=marks, faces=[(i,) for i in range(68)])
        bones.set_brow(head, replace(WHO, brow_ridge=ridge))
        return head.vertices - marks

    heavy = brow(1.0)
    assert np.abs(brow(0.0)).max() == 0.0
    assert heavy[17:27, 2].max() > 0.2 and heavy[17:27, 1].min() < -0.2, "out and down over the eyes"
    assert np.abs(heavy[36:48]).max() < 1e-6, "the lids stay on the eyes"
    assert np.abs(heavy[:17]).max() == 0.0 and np.abs(heavy[48:]).max() == 0.0, "so does the rest of the face"


def test_lips_thin_and_fill_about_their_seam() -> None:
    marks = _marks()
    heights = [np.ptp((marks + bones.lips(marks, marks, full))[48:60, 1]) for full in (0.1, 0.5, 0.9)]
    assert heights[1] == pytest.approx(np.ptp(marks[48:60, 1])), "0.5 is the kit's own mouth"
    assert heights[0] < 0.8 * heights[1] and heights[2] > 1.2 * heights[1]
    assert np.abs(bones.lips(marks, marks, 0.1)[:48]).max() < 1e-6, "nothing but the mouth moves"


def test_lean_cheeks_are_hollow_on_both_sides() -> None:
    marks = _marks()
    hollows = 0.55 * marks[[48, 54]] + 0.45 * marks[[1, 15]] + [0.0, 0.3, 0.0]
    assert np.abs(bones.lean(hollows, marks, 0.0)).max() == 0.0
    move = bones.lean(hollows, marks, 1.0)
    assert move[0, 0] > 0.2 and move[1, 0] < -0.2 and move[:, 2].max() < -0.1, "in and back"


def test_eyes_sink_whole() -> None:
    marks = _marks()
    ball = np.random.default_rng(1).normal(size=(200, 3))
    ball /= np.linalg.norm(ball, axis=1, keepdims=True)
    centre = marks[36:42].mean(0) - [0.0, 0.0, 1.0]
    vertices = np.concatenate([centre + 1.25 * ball, [marks[8], marks[30]]])
    head = SimpleNamespace(vertices=vertices)
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(bones.ict_face, "eyeballs", lambda _: [(centre, 1.3)])
        bones.sink_eyes(head, 0.25)
    move = head.vertices - vertices
    assert np.allclose(move[:200], [0.0, 0.0, -0.25]), "a ball that bends is not an eye"
    assert np.abs(move[200:]).max() < 1e-9, "chin and nose stay"


def test_a_mouth_has_corners_and_no_straight_line() -> None:
    marks = _marks()
    move = bones.set_mouth(marks, marks)
    beside = marks[[48, 54]] + [[-0.2, -0.05, -0.1], [0.2, -0.05, -0.1]]
    assert bones.set_mouth(beside, marks)[:, 2].max() < -0.08, "the corners lie in"
    assert np.ptp(move[60:68, 1]) > 0.04, "the line between the lips rises and falls"
    assert np.abs(move[:48]).max() < 0.02, "nothing else moves"


def test_a_mouth_that_starts_lopsided_rests_level() -> None:
    marks = _marks()
    marks[54, 1] += 0.3
    corners = (marks + bones.set_mouth(marks, marks))[[48, 54], 1]
    assert abs(corners[0] - corners[1]) < 0.1, "one corner turned up reads as a smirk"


def test_the_corners_of_a_resting_mouth_do_not_hang() -> None:
    marks = _marks()
    after = marks + bones.set_mouth(marks, marks)
    under = after[[61, 62, 63, 65, 66, 67], 1].mean() - after[[48, 54], 1]
    assert (under > 0.0).all() and (under < 0.1).all(), "just under the middle: above it smirks, far below it sulks"


def test_brows_are_lower_and_straighter_than_the_marks(regions: Regions) -> None:
    drawn = [np.asarray(line) for line in groom.brow_lines(regions, replace(WHO, brow_ridge=0.0))]
    heavy = [np.asarray(line) for line in groom.brow_lines(regions, replace(WHO, brow_ridge=1.0))]
    for before, after in zip(drawn, heavy, strict=True):
        assert after[:, 1].mean() < before[:, 1].mean() - 0.05, "a heavy brow sits lower"
        bend = [np.abs(np.diff(line[:, 1], 2)).sum() for line in (before, after)]
        assert bend[1] < 0.8 * bend[0], "and arches less"


def test_no_face_is_its_own_mirror_image() -> None:
    marks = _marks()
    points = np.array([[x, y, 6.0] for x in (2.0, 3.5, 5.0) for y in (-4.0, 0.0, 5.0)])
    left, right = (bones.uneven(points * [side, 1.0, 1.0], marks, 3) for side in (-1.0, 1.0))
    apart = np.abs(right - left * [-1.0, 1.0, 1.0])
    assert apart.max() > 0.03 and np.abs(right).max() < 0.4, "enough to see, too little to disfigure"
    assert np.array_equal(right, bones.uneven(points, marks, 3)), "the same person every time"
    assert np.abs(bones.uneven(np.array([[0.0, marks[8, 1] - 3.0, 4.0]]), marks, 3)).max() == 0.0, "not on the neck"


def test_the_upper_lid_folds_above_its_rim() -> None:
    marks = _marks()
    for rim in (marks[36:40], marks[42:46]):
        middle = rim[1:3].mean(0)
        column = middle + np.linspace(-0.3, 1.5, 181)[:, None] * [0.0, 1.0, 0.0]
        above, depth = bones.lid_crease(column, marks)
        crease = column[np.abs(above).argmin(), 1] - middle[1]
        assert depth.min() > 0.9 and 0.2 < crease < 0.6, "a few millimetres over the lashes"
        assert column[bones.fold_lids(column, marks)[:, 2].argmin(), 1] == pytest.approx(middle[1] + crease, abs=0.1)
    assert np.abs(bones.fold_lids(marks[[8, 30, 51]], marks)).max() < 1e-6, "chin, nose and mouth stay"


def test_raised_brows_draw_no_crows_feet(regions: Regions) -> None:
    beside_eye, forehead = regions.marks[45] + np.array([1.2, 0.0, 0.0]), np.array([0.0, 8.0, 9.0])
    gathers = np.full((2, 2), 0.8)
    folds.spare_temples(gathers, ["browOuterUp_L", "eyeSquint_L"], np.stack([beside_eye, forehead]), regions, 1)
    assert gathers.tolist() == [[0.0, 0.8], [0.8, 0.8]]


def test_skin_throws_light_back_into_its_hollows() -> None:
    seen = np.array([0.0, 0.25, 0.5, 1.0])
    lit = bounced(seen)
    assert lit[[0, 3]] == pytest.approx([0.0, 1.0], abs=0.01), "no light from nowhere, and none added in the open"
    assert np.all(lit[1:3] > 1.1 * seen[1:3])
    assert bounced(seen, 0.8)[2] > lit[2] > bounced(seen, 0.05)[2], "pale skin throws back more"


def test_young_heads_are_left_alone() -> None:
    head = SimpleNamespace(vertices=np.ones((4, 3)))
    ageing.age(head, replace(WHO, age=22))
    assert np.array_equal(head.vertices, np.ones((4, 3)))


def test_spots_do_not_depend_on_the_map(atlas: Atlas) -> None:
    whole = person_skin.Scatter(1)(atlas.position, 0.5)[0]
    part = person_skin.Scatter(1)(atlas.position[40:80, 60:90], 0.5)[0]
    assert np.array_equal(whole[40:80, 60:90], part)


def test_quick_noise_is_as_strong_as_noise(atlas: Atlas) -> None:
    slow, quick = Noise(2)(atlas.position, 3.0), QuickNoise(2)(atlas.position, 3.0)
    assert abs(slow.std() - quick.std()) < 0.03 and abs(quick.mean()) < 0.05


@pytest.mark.parametrize(
    "wrong",
    [{"age": 12}, {"age": 99}, {"melanin": 1.2}, {"oil": -0.1}, {"beard": 2}, {"hair_style": "wig"}, {"sex": "robot"}],
)
def test_impossible_people_are_refused(wrong: dict) -> None:
    with pytest.raises(ValueError, match=next(iter(wrong))):
        Person(**wrong)


def test_a_sex_brings_its_own_defaults_and_leaves_what_is_given(tmp_path: Path) -> None:
    def read(text: str) -> Person:
        (tmp_path / "who.json").write_text(text, encoding="utf-8")
        return load(tmp_path / "who.json")

    woman, man = read('{"sex": "female"}'), read('{"sex": "male", "lips": 0.9}')
    assert woman.brow_ridge < Person().brow_ridge < man.brow_ridge
    assert woman.lips > Person().lips and man.lips == 0.9
    assert read("{}") == Person()


def test_only_women_have_no_beard_under_the_skin(atlas: Atlas) -> None:
    beard = np.ones(atlas.position.shape[:2], np.float32)
    shadow = {sex: person_skin._roots(atlas.position, beard, replace(WHO, sex=sex)) for sex in ("", "female", "male")}
    assert not shadow["female"].any() and shadow["male"].max() > 0.05
    assert np.array_equal(shadow["male"], shadow[""])


def test_unknown_settings_are_refused(tmp_path: Path) -> None:
    file = tmp_path / "who.json"
    file.write_text('{"age": 40, "shoe_size": 44}', encoding="utf-8")
    with pytest.raises(ValueError, match="shoe_size"):
        load(file)


def _srgb_to_linear(srgb: np.ndarray) -> np.ndarray:
    c = srgb / 255.0
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def _linear_to_lab(rgb: np.ndarray) -> np.ndarray:
    """Linear sRGB to CIE 1976 L*a*b* (D65), independently of person_skin."""
    matrix = np.array(
        [[0.4124564, 0.3575761, 0.1804375], [0.2126729, 0.7151522, 0.0721750], [0.0193339, 0.1191920, 0.9503041]]
    )
    xyz = rgb @ matrix.T / np.array([0.95047, 1.0, 1.08883])
    delta = 6.0 / 29.0
    f = np.where(xyz > delta**3, np.cbrt(np.maximum(xyz, 0.0)), xyz / (3.0 * delta**2) + 4.0 / 29.0)
    return np.stack([116.0 * f[..., 1] - 16.0, 500.0 * (f[..., 0] - f[..., 1]), 200.0 * (f[..., 1] - f[..., 2])], -1)


def _scatter_red_clamp(rgb: np.ndarray, reddest: float = 2.0) -> np.ndarray:
    """Reproduces skin_scatter.glsl's red-over-luminance clamp so warm-light greying is caught directly."""
    grey = float(rgb @ LUMINANCE)
    ratio = float(rgb[0]) / max(grey, 1e-6)
    keep = min(1.0, (reddest - 1.0) / max(ratio - 1.0, 1e-6))
    return grey + (rgb - grey) * keep


def test_lip_colour_in_lab_matches_published_ranges_and_holds_in_warm_light(atlas: Atlas, regions: Regions) -> None:
    lip_mask = regions.lips(atlas.position, soft=0.05) > 0.85
    cheek_mask = near(atlas.position, regions.marks[35] + [2.4, 0.4, -1.0], 1.5) > 0.2
    assert lip_mask.sum() > 200

    def lip_linear(who: Person) -> np.ndarray:
        albedo = person_skin.paint(atlas, regions, who)["albedo"]
        return _srgb_to_linear(albedo[lip_mask]).mean(0)

    # Published bare-lip Lab ranges (Caisey et al. 2008; Gozalo-Diaz et al. 2007):
    # fair L* 46..60, a* 14..22, b* 10..17; medium L* 39..53, a* 12..20, b* 10..17; dark L* 23..40, a* 8..17, b* 7..15.
    fair_lab = _linear_to_lab(lip_linear(replace(WHO, melanin=0.04, age=22)))
    med_lab = _linear_to_lab(lip_linear(replace(WHO, melanin=0.35, age=35)))
    dark_who = replace(WHO, melanin=0.95, age=30)
    dark_maps = person_skin.paint(atlas, regions, dark_who)
    dark_lab = _linear_to_lab(_srgb_to_linear(dark_maps["albedo"][lip_mask]).mean(0))
    dark_cheek_lab = _linear_to_lab(_srgb_to_linear(dark_maps["albedo"][cheek_mask]).mean(0))
    old_lab = _linear_to_lab(lip_linear(replace(WHO, melanin=0.10, age=68)))
    young_lab = _linear_to_lab(lip_linear(replace(WHO, melanin=0.10, age=22)))

    assert 46.0 <= fair_lab[0] <= 60.0 and 14.0 <= fair_lab[1] <= 22.0 and 10.0 <= fair_lab[2] <= 17.0, fair_lab
    assert 39.0 <= med_lab[0] <= 53.0 and 12.0 <= med_lab[1] <= 20.0 and 10.0 <= med_lab[2] <= 17.0, med_lab
    assert 23.0 <= dark_lab[0] <= 40.0 and 8.0 <= dark_lab[1] <= 17.0 and 7.0 <= dark_lab[2] <= 15.0, dark_lab
    assert dark_lab[0] - dark_cheek_lab[0] < 12.0, "dark-skin lips must not wash out far brighter than the cheek"
    assert old_lab[0] <= young_lab[0] and old_lab[1] >= 12.0 and old_lab[2] >= 10.0, (young_lab, old_lab)

    # Every example person stays inside published ranges and keeps rich chroma under warm sun and warm room light.
    warm_sun = np.array([1.0, 0.82, 0.60])
    for path in sorted((ROOT / "blender" / "character" / "people").glob("*.json")):
        who = load(path)
        rgb = lip_linear(who)
        lab = _linear_to_lab(rgb)
        assert 23.0 <= lab[0] <= 60.0 and 8.0 <= lab[1] <= 22.0 and 7.0 <= lab[2] <= 17.5, (path.stem, lab)
        # Keep R/Y below skin_scatter's red clamp in white light so warm light does not grey the lips out.
        assert float(rgb[0] / (rgb @ LUMINANCE)) < 1.95, (path.stem, rgb)
        lit = rgb * warm_sun
        clamped = _scatter_red_clamp(lit)
        c_raw = float(np.hypot(*_linear_to_lab(lit)[1:]))
        c_out = float(np.hypot(*_linear_to_lab(clamped)[1:]))
        assert c_out >= 0.85 * c_raw, (path.stem, c_out, c_raw)


@pytest.mark.parametrize("melanin", [0.04, 0.35])
def test_lips_are_redder_than_the_skin_around_them(atlas: Atlas, regions: Regions, melanin: float) -> None:
    albedo = _srgb_to_linear(person_skin.paint(atlas, regions, replace(WHO, melanin=melanin, redness=0.4))["albedo"])
    lips = regions.lips(atlas.position, soft=0.05) > 0.85
    chin = near(atlas.position, regions.marks[8] + [0.0, 1.2, 0.5], 0.9) > 0.5
    red, skin = (_linear_to_lab(albedo[where].mean(0)) for where in (lips, chin))
    turned = np.degrees(np.arctan2(skin[2], skin[1]) - np.arctan2(red[2], red[1]))
    assert turned > 8.0, "in hue: darker alone they are brown"


def test_irises_hardly_differ_between_people() -> None:
    def head(wide: float) -> SimpleNamespace:
        marks = _marks()
        for a, b in ((36, 39), (42, 45)):
            middle, half = (marks[a] + marks[b]) / 2.0, np.array([wide / 2.0, 0.0, 0.0])
            marks[a], marks[b] = middle - half, middle + half
        return SimpleNamespace(landmarks=marks)

    small, usual, large = (ict_face.iris(head(wide)) for wide in (2.5, 2.95, 3.5))
    assert small < usual < large
    assert usual == pytest.approx(0.59, abs=0.005)
    assert small > 0.55 and large < 0.63, "11.8 mm across, give or take one"


def test_resting_expression_is_alert_asymmetric_aged_and_never_smiles() -> None:
    people = [load(p) for p in sorted((ROOT / "blender" / "character" / "people").glob("*.json"))]
    for who in people:
        lids = expressions.rest_lid_heights(who)
        pose = expressions.rest_pose(who)
        assert lids == expressions.rest_lid_heights(who) and pose == expressions.rest_pose(who)
        # Alert MRD1 (3.3 to 4.4 mm, higher for young adults, settling slightly with age) and slight L/R asymmetry.
        assert 0.33 <= lids["L"] <= 0.44 and 0.33 <= lids["R"] <= 0.44, (who.seed, lids)
        assert 0.005 <= abs(lids["L"] - lids["R"]) <= 0.03, (who.seed, lids)
        assert not (expressions.REST_FORBIDDEN & set(pose)), "never a smile or parted lips at rest"
        assert all(0.0 <= weight <= 0.22 for weight in pose.values()), pose
        # Left and right sides of paired resting muscles differ subtly.
        for prefix in ("eyeSquint", "browDown", "mouthPress"):
            assert abs(pose[f"{prefix}_L"] - pose[f"{prefix}_R"]) > 0.003, (who.seed, prefix, pose)

    # Young vs old at the same seed: older face settles its upper lids and carries more brow/mouth corner weight.
    young, older = replace(WHO, seed=17, age=22), replace(WHO, seed=17, age=75)
    assert np.mean(list(expressions.rest_lid_heights(older).values())) < (
        np.mean(list(expressions.rest_lid_heights(young).values())) - 0.03
    )
    py, po = expressions.rest_pose(young), expressions.rest_pose(older)
    assert po["browDown_L"] + po["browDown_R"] > py["browDown_L"] + py["browDown_R"] + 0.05
    assert po["mouthFrown_L"] + po["mouthFrown_R"] > py["mouthFrown_L"] + py["mouthFrown_R"] + 0.05
    # Different seeds produce distinct resting expressions, and 50 seeds never smile.
    assert expressions.rest_pose(replace(WHO, seed=17)) != expressions.rest_pose(replace(WHO, seed=18))
    for seed in range(50):
        assert not (expressions.REST_FORBIDDEN & set(expressions.rest_pose(replace(WHO, seed=seed))))


def _write_obj(path: Path, vertices: np.ndarray) -> None:
    lines = [f"v {x:.6f} {y:.6f} {z:.6f}\n" for x, y, z in vertices]
    path.write_text("".join(lines), encoding="utf-8")


def test_rest_lids_applies_alert_lids_and_resting_expression_on_mesh(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Minimal synthetic kit with landmarks and two rigid eyeball spheres so rest_lids is verified geometrically.
    n_skin = 80
    n_eye = 20
    n_total = n_skin + 2 * n_eye
    marks = _marks()
    neutral = np.zeros((n_total, 3))
    neutral[:68] = marks
    l_centre, r_centre, tip = np.array([3.2, 3.4, 8.6]), np.array([-3.2, 3.4, 8.6]), 1.25
    rng = np.random.default_rng(7)
    unit_ball = rng.normal(size=(n_eye, 3))
    unit_ball /= np.linalg.norm(unit_ball, axis=1, keepdims=True)
    neutral[n_skin : n_skin + n_eye] = l_centre + tip * unit_ball
    neutral[n_skin + n_eye :] = r_centre + tip * unit_ball

    monkeypatch.setattr(ict_face, "LANDMARKS", list(range(68)))
    monkeypatch.setattr(ict_face, "EYE_VERTICES", ((n_skin, n_skin + n_eye), (n_skin + n_eye, n_total)))
    monkeypatch.setattr(ict_face, "eyeballs", lambda _: [(l_centre, tip), (r_centre, tip)])

    _write_obj(tmp_path / "generic_neutral_mesh.obj", neutral)
    for side, cols in expressions.LID_COLUMNS.items():
        up_ids = [up for up, _ in cols]
        low_ids = [low for _, low in cols]
        blink = neutral.copy()
        blink[up_ids, 1] -= 0.9
        blink[low_ids, 1] += 0.1
        _write_obj(tmp_path / f"eyeBlink_{side}.obj", blink)
        wide = neutral.copy()
        wide[up_ids, 1] += 0.6
        _write_obj(tmp_path / f"eyeWide_{side}.obj", wide)
        squint = neutral.copy()
        squint[low_ids, 1] += 0.25
        _write_obj(tmp_path / f"eyeSquint_{side}.obj", squint)
    for name, idx, dy in (("browDown_L", 24, -0.4), ("browDown_R", 19, -0.4), ("mouthPress_L", 54, 0.2)):
        shape = neutral.copy()
        shape[idx, 1] += dy
        _write_obj(tmp_path / f"{name}.obj", shape)

    who = replace(WHO, seed=11, age=24)
    # 1) Staring head (upper lid too high at +0.55 cm over eye centre): lowered toward alert MRD1.
    staring = ict_face.Head(neutral.copy(), np.zeros((0, 2)), [], [])
    staring.vertices[[37, 38, 43, 44], 1] = l_centre[1] + 0.55
    before_l = float(staring.landmarks[[43, 44], 1].mean() - l_centre[1])
    expressions.rest_lids(tmp_path, staring, who)
    after_l = float(staring.landmarks[[43, 44], 1].mean() - l_centre[1])
    after_r = float(staring.landmarks[[37, 38], 1].mean() - r_centre[1])
    assert after_l < before_l - 0.05 and after_l > 0.36, (before_l, after_l)
    assert after_l != pytest.approx(after_r, abs=1e-4), "left and right rest lids differ slightly"
    assert np.array_equal(staring.vertices[n_skin:], neutral[n_skin:]), "eyeballs stay rigid"
    assert staring.landmarks[24, 1] < neutral[24, 1] - 0.005, "resting brow tone applied"

    # 2) Sleepy head (upper lid too low at +0.29 cm): lifted to a more alert opening.
    sleepy = ict_face.Head(neutral.copy(), np.zeros((0, 2)), [], [])
    sleepy.vertices[[37, 38, 43, 44], 1] = l_centre[1] + 0.29
    expressions.rest_lids(tmp_path, sleepy, who)
    lifted_l = float(sleepy.landmarks[[43, 44], 1].mean() - l_centre[1])
    assert lifted_l > 0.35, f"sleepy lid was not lifted to alert height: {lifted_l:.3f} cm"

    # 3) Deterministic: same head + person gives identical vertices.
    again = ict_face.Head(neutral.copy(), np.zeros((0, 2)), [], [])
    again.vertices[[37, 38, 43, 44], 1] = l_centre[1] + 0.29
    expressions.rest_lids(tmp_path, again, who)
    assert np.array_equal(sleepy.vertices, again.vertices)


def test_skin_and_rest_efficiency_budget(atlas: Atlas, regions: Regions) -> None:
    people = [load(p) for p in sorted((ROOT / "blender" / "character" / "people").glob("*.json"))]
    tracemalloc.start()
    t0 = time.perf_counter()
    for who in people:
        maps = person_skin.paint(atlas, regions, who)
        assert maps["albedo"].shape == (SIZE, SIZE, 3)
        assert expressions.rest_pose(who)
        assert expressions.rest_lid_heights(who)
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    _, peak_bytes = tracemalloc.get_traced_memory()
    tracemalloc.stop()
    print(f"SKIN_REST_BUDGET {len(people)} people (256x256): {elapsed_ms:.0f} ms, peak={peak_bytes / 1e6:.1f} MB")
    assert elapsed_ms < 15_000.0, f"painting {len(people)} faces took {elapsed_ms:.0f} ms"
    assert peak_bytes < 150 * 1024 * 1024, f"peak memory {peak_bytes / 1e6:.1f} MB exceeds 150 MB"


def test_makeup_shows_where_it_is_put_on(atlas: Atlas, regions: Regions) -> None:
    import makeup

    maps = person_skin.paint(atlas, regions, WHO)
    bare = {name: image.copy() for name, image in maps.items()}
    makeup.put_on(maps, atlas, regions, WHO)
    assert all((maps[name] == bare[name]).all() for name in maps), "without makeup nothing changes"
    made_up = replace(WHO, makeup=0.8)
    makeup.put_on(maps, atlas, regions, made_up)
    lips = regions.lips(atlas.position) > 0.9
    was, now = _colour(bare, lips), _colour(maps, lips)
    assert now[0] / now[1] > 1.15 * was[0] / was[1], "redder lips"
    marks = regions.marks
    line = near(atlas.position, marks[[37, 38, 43, 44]], 0.075) > 0.6
    beside = near(atlas.position, marks[[37, 38, 43, 44]] + [0.0, 0.35, 0.0], 0.2) > 0.4
    assert beside.any()
    assert _colour(maps, line).mean() < 0.45 * _colour(bare, line).mean(), "a dark line along the lashes"
    assert _colour(maps, beside).mean() > 0.5 * _colour(bare, beside).mean(), "a thin one"
    chin = near(atlas.position, marks[[8]] + [0.0, 1.0, 0.0], 1.0) > 0.3
    assert _colour(maps, chin) == pytest.approx(_colour(bare, chin), rel=0.12), "and the skin keeps its tone"
    again = person_skin.paint(atlas, regions, made_up)
    makeup.put_on(again, atlas, regions, made_up)
    assert (again["albedo"] == maps["albedo"]).all()


def test_mascara_makes_lashes_darker_and_fuller() -> None:
    import inspect

    assert groom.widths(replace(WHO, makeup=1.0))["lashes"] > groom.LASH
    assert "lashes" not in groom.widths(WHO)
    assert inspect.signature(groom._lashes).parameters["mascara"].default == 0.0
