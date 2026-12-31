"""What is laid on a garment: a collar that folds over, an overlap, buttons, and slits that are tacked shut."""

import json
import sys
from pathlib import Path

import numpy as np
import pytest

pytest.importorskip("scipy")
sys.path.insert(0, str(Path(__file__).parents[1] / "blender" / "character"))
import laid
import net
import patterns
import sew

MEASURED = {"stature": 1.78, "chest": 0.875, "waist": 0.635, "hips": 0.905, "neck": 0.313, "shoulders": 0.33}


def _coat() -> patterns.Pattern:
    return patterns.load("coat", MEASURED)


def _flat() -> tuple[patterns.Pattern, patterns.Cloth, laid.Host]:
    """The coat's pieces where they lie on the table, facing up."""
    pattern = _coat()
    cloth = patterns.cut(pattern.part(False), 0.02)
    points = np.column_stack([cloth.points, np.zeros(len(cloth.points))])
    points[cloth.piece == cloth.names.index("sleeve-"), 0] -= 2.0  # both sleeves have the same flat coordinates
    up = np.tile([0.0, 0.0, 1.0], (len(points), 1))
    return pattern, cloth, laid.Host(points, up, cloth.points, cloth.triangles, cloth.piece, cloth.names)


def test_the_coat_has_what_makes_a_coat() -> None:
    pattern = _coat()
    on, base = pattern.part(True), pattern.part(False)
    assert {"revers", "overlap", "underlap", "vent_lap", "vent_under", "flap+", "flap-"} == set(on.outlines)
    assert not on.seams
    assert not set(on.outlines) & set(base.outlines)
    lapel = dict(on.outlines["revers"])
    assert lapel["lapel_top+"][-1, 1] > 0.08, "a lapel is over 8 cm wide"
    notch = lapel["collar_end+"]
    assert notch[-1, 1] < notch[0, 1] - 0.02 and notch[-1, 1] < lapel["lapel_top+"][-1, 1] - 0.03, "and notched"


def test_an_overlap_reaches_over_the_other_front_and_goes_with_its_own() -> None:
    _, _, host = _flat()
    across = np.array([[-0.03, 0.3], [0.03, 0.3]])
    points, _, goes = laid.on_cloth(host, "front+", across, np.array([0.005, 0.005]))
    assert points == pytest.approx(np.column_stack([across, [0.005, 0.005]]), abs=1e-6)
    own = host.names.index("front+")
    assert (host.piece[goes.indices] == own).all()
    assert np.asarray(goes.sum(1)).ravel() == pytest.approx(1.0)
    assert host.points[goes[0].indices, 0].min() == pytest.approx(0.0, abs=1e-9), "it hangs from the edge"


def test_an_overlap_can_lean_on_the_other_front() -> None:
    """Buttoned over it, it goes with that one the more, the further it reaches."""
    _, _, host = _flat()
    across = np.array([[0.03, 0.3], [-0.5 * laid.LEANS, 0.3], [-1.5 * laid.LEANS, 0.3]])
    points, _, goes = laid.on_cloth(host, "front+", across, np.zeros(3), 1.0)
    assert points[:, :2] == pytest.approx(across, abs=1e-6)
    other = np.asarray(goes[:, host.piece == host.names.index("front-")].sum(1)).ravel()
    assert other == pytest.approx([0.0, 0.5, 1.0], abs=1e-4)
    assert np.asarray(goes.sum(1)).ravel() == pytest.approx(1.0)


def test_what_is_folded_over_lies_on_the_cloth_and_stays_off_it() -> None:
    x, y = np.meshgrid(np.linspace(-0.2, 0.2, 41), np.linspace(0.0, 0.3, 31))
    points = np.column_stack([x.ravel(), y.ravel(), np.zeros(x.size)])
    at = np.arange(x.size).reshape(x.shape)
    a, b, c, d = at[:-1, :-1].ravel(), at[:-1, 1:].ravel(), at[1:, 1:].ravel(), at[1:, :-1].ravel()
    triangles = np.concatenate([np.stack([a, b, c], 1), np.stack([a, c, d], 1)])
    up = np.tile([0.0, 0.0, 1.0], (len(points), 1))
    host = laid.Host(points, up, points[:, :2], triangles, np.zeros(len(points), int), ["sheet"])
    line = np.column_stack([np.linspace(-0.15, 0.15, 61), np.full(61, 0.3), np.zeros(61)])
    down = np.tile([0.0, -1.0, 0.0], (61, 1))
    grid = laid.folded_over(host, line, down, up[:61], 0.08, 0.004)
    assert grid[:, 0] == pytest.approx(line, abs=1e-6)
    fallen = grid[10:-10, 5:]
    assert fallen[..., 2].min() > 0.003 and fallen[..., 2].max() < 0.012
    assert (np.diff(fallen[..., 1], axis=1) < 0.0).all()
    assert 0.3 - grid[30, 20, 1] == pytest.approx(0.08, abs=0.012), "it reaches as far as it is wide"


def test_an_edge_that_is_sewn_down_has_no_hem() -> None:
    flat = np.array([[0.0, 0.0], [0.1, 0.0], [0.1, 0.1], [0.0, 0.1]])
    faces, up = np.array([[0, 1, 2], [0, 2, 3]]), np.tile([0.0, 0.0, 1.0], (4, 1))
    spots = np.column_stack([flat, np.zeros(4)])
    whole = sew.hemmed(spots, up, np.arange(4), faces, flat)
    down = sew.hemmed(spots, up, np.arange(4), faces, flat, flat[:, 1] == 0.0)
    assert len(whole.triangles) - len(faces) == 4 * 4 and len(down.triangles) - len(faces) == 3 * 4


def test_buttons_are_sewn_on_as_one_piece() -> None:
    pattern, _, host = _flat()
    rows = laid.buttons(pattern, host)
    assert len(rows) == 3 + 2 * 3, "three in front and three on each sleeve"
    for one in rows[3:]:
        on = {host.names[k] for k in host.piece[one.goes.indices]}
        near = host.piece[np.linalg.norm(host.points - one.points.mean(0), axis=1).argmin()]
        assert on <= {"sleeve+", "sleeve-"} and len(on) == 1
        assert host.names[near] in on, "it lies on the sleeve that it goes with"
    for one in rows:
        assert (one.goes != one.goes[np.zeros(len(one.points), int)]).nnz == 0, "all of it goes with one place"
        assert one.points[:, 2].min() > -1e-6
        assert np.ptp(one.points[:, :2], axis=0) == pytest.approx(np.ptp(one.points[:, 0]), rel=0.02)


def test_a_slit_is_shut_while_it_hangs_and_open_after() -> None:
    cloth = patterns.cut(_coat().part(False), 0.02)
    left, right = cloth.edges["front+", "open"], cloth.edges["front-", "open"][::-1]
    shut, opened = sew.closed(cloth, True), sew.closed(cloth)
    assert (shut[left] == shut[right]).all()
    # The two edges run opposite ways; only where the front is buttoned are both still one place.
    assert (opened[left] != opened[right]).sum() == len(left) - 1


@pytest.mark.parametrize("folded_over", [False, True])
def test_the_fold_under_a_slit_goes_with_its_own_side(folded_over: bool) -> None:
    """At a slit the nearest edge may be the other side's, and cloth sewn to both is torn when it opens."""
    x, y = np.meshgrid(np.linspace(0.0, 0.2, 11), np.linspace(0.0, 0.4, 21))
    half = np.column_stack([x.ravel(), y.ravel(), np.zeros(x.size)])
    at = np.arange(x.size).reshape(x.shape)
    a, b, c, d = at[:-1, :-1].ravel(), at[:-1, 1:].ravel(), at[1:, 1:].ravel(), at[1:, :-1].ravel()
    one = np.concatenate([np.stack([a, b, c], 1), np.stack([a, c, d], 1)])
    spots = np.concatenate([half, half * [-1.0, 1.0, 1.0]])  # two sheets whose edges touch and are not sewn
    normals = np.tile([0.0, 0.0, 1.0], (len(spots), 1))
    garment = sew.hemmed(
        spots,
        normals,
        np.arange(len(spots)),
        np.concatenate([one, one[:, ::-1] + len(half)]),
        spots[:, :2],
        (spots[:, 1] < 0.101) & folded_over,  # these edges have no hem
    )
    total = garment.place.max() + 1
    places, ways = np.zeros((2, total, 3))
    places[garment.place], ways[garment.place] = garment.points, garment.normals
    faces = garment.place[garment.triangles][: garment.sheet]
    body = np.array([[0.0, 0.2, -1.0]] * 4), np.tile([0.0, 0.0, 1.0], (4, 1))
    made = net.make(
        places, ways, faces, sew.rim(faces), np.zeros((total, 2)), body, garment.place, 1.0, sew.hung_edge(garment)
    )
    side = np.sign(garment.points[made.vertex[made.shares.astype(int)], 0])
    share = made.shares % 1.0
    corners = garment.place[garment.triangles]
    on_left = np.zeros(total, bool)
    for _ in range(3):  # everything that is joined to the left sheet by a triangle
        on_left[: len(half)] = True
        on_left[corners[on_left[corners].any(1)]] = True
    own = np.where(on_left[garment.place], 1.0, -1.0)
    wrong = (share > 0.01) & (side == -own[:, None])
    assert not wrong.any()
    hem = garment.points[len(spots) :]
    assert (
        np.linalg.norm(garment.points[made.vertex[made.shares[len(spots) :, 0].astype(int)]] - hem, axis=1).max() < 0.04
    )


def test_what_is_laid_on_moves_as_the_cloth_under_it() -> None:
    from scipy.sparse import csr_matrix

    shares = np.array([[0.9, 1.05, 2.03, 3.01], [1.9, 0.05, 2.03, 3.01]])
    shares = np.pad(shares, ((0, 0), (0, net.GOES - 4)))
    of = net.Net(np.arange(4), *(np.zeros(4),) * 3, np.zeros((4, 16), int), shares)
    got = net.shared(csr_matrix([[0.5, 0.5], [1.0, 0.0]]), of)
    points, share = np.floor(got).astype(int), got % 1.0
    assert {0, 1} == set(points[0, :2]) and share[0, 0] == pytest.approx(share[0, 1], abs=1e-6)
    assert points[1, 0] == 0 and share.sum(1) == pytest.approx(1.0, abs=0.01)


def test_the_look_of_a_garment_is_plain_data() -> None:
    look = json.loads((patterns.GARMENTS / "coat.json").read_text(encoding="utf-8"))["look"]
    assert look == _coat().look and look["twill"] == 1.0


def test_a_skirt_goes_with_both_legs_and_more_so_in_the_middle() -> None:
    from types import SimpleNamespace

    x, y = np.meshgrid(np.linspace(-0.25, 0.25, 41), np.linspace(0.4, 1.2, 41))
    spots = np.column_stack([x.ravel(), y.ravel(), np.full(x.size, 0.1)])
    legs = np.column_stack([spots[:, 0] > 0.0, spots[:, 0] <= 0.0]).astype(float)
    body = SimpleNamespace(joint=lambda _: np.array([0.1, 0.9, 0.0]))
    out = sew.between_legs(legs, spots, body)  # type: ignore[arg-type]
    assert out.sum(1) == pytest.approx(1.0)
    high, low = spots[:, 1] > 0.88, spots[:, 1] < 0.6
    assert (out[high] == legs[high]).all(), "a shirt is as it was"
    middle, side = low & (np.abs(spots[:, 0]) < 0.01), low & (spots[:, 0] > 0.2)
    assert out[middle] == pytest.approx(0.5, abs=0.12)
    assert out[side, 0].min() > 0.95


@pytest.mark.parametrize("buttons", [0, 2])
def test_a_garment_with_nothing_laid_on_it_stays_as_it_is(buttons: int) -> None:
    import stitches

    pattern = patterns.load("t_shirt", MEASURED)
    cloth = patterns.cut(pattern, 0.02)
    if buttons:
        on = cloth.names[0].rstrip("+-")
        pattern.buttons = [{"on": on, "at": [0.05, 0.3], "wide": 0.01, "count": buttons, "step": [0, -0.05]}]
    points = np.column_stack([cloth.points, np.zeros(len(cloth.points))])
    sheet = stitches.lay(pattern)
    up = np.tile([0.0, 0.0, 1.0], (len(points), 1))
    plain = sew.hemmed(points, up, np.arange(len(points)), cloth.triangles, sheet.uvs(cloth))
    dressed, goes, _ = sew.dress(pattern, cloth, plain, sheet, 0.02)
    assert (dressed.triangles[: len(plain.triangles)] == plain.triangles).all()
    assert goes.shape == (len(dressed.points) - len(plain.points), len(plain.points))
    assert (len(dressed.points) > len(plain.points)) == bool(buttons)


def test_an_edge_that_is_sewn_down_starts_on_the_other_side_of_the_cloth() -> None:
    """Level with it the two would flicker."""
    pattern, cloth, host = _flat()
    on = pattern.part(True)
    on.outlines = {name: lines for name, lines in on.outlines.items() if "along" not in on.about[name]["laid"]}
    _, pieces = laid.lay(on, host, cloth, np.zeros_like(host.points), 0.01)
    for name, side in (("flap+", 1.0), ("underlap", -1.0), ("vent_under", -1.0)):
        one = pieces[name]
        assert one.sewn_down.any()
        assert one.points[one.sewn_down, 2] * side == pytest.approx(-laid.SUNK, abs=1e-4)
        assert (one.points[:, 2] * side).max() > 0.0029
