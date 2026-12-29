"""The map of what sewing leaves on cloth: hems, stitches, seams and ribs, from a garment's pattern."""

import sys
from pathlib import Path

import numpy as np
import pytest

pytest.importorskip("scipy")
sys.path.insert(0, str(Path(__file__).parents[1] / "blender" / "character"))
import patterns
import stitches

from test_patterns import WOMAN


@pytest.fixture(scope="module")
def shirt() -> tuple[patterns.Pattern, patterns.Cloth, stitches.Sheet, np.ndarray]:
    pattern = patterns.load("t_shirt", WOMAN)
    sheet = stitches.lay(pattern)
    return pattern, patterns.cut(pattern, 0.02), sheet, stitches.draw(pattern, sheet, 2048)


def _at(shirt, piece: str, spots: np.ndarray) -> np.ndarray:
    _, _, sheet, image = shirt
    spots = spots + sheet.at[piece]
    x, y = (spots[:, 0], sheet.size - spots[:, 1])
    scale = image.shape[0] / sheet.size
    return image[(y * scale).astype(int), (x * scale).astype(int)].astype(float) / 255.0


def test_the_pieces_lie_apart_and_inside_the_map(shirt) -> None:
    pattern, cloth, sheet, _ = shirt
    uvs = sheet.uvs(cloth)
    assert uvs.min() > 0.0 and uvs.max() < sheet.size
    boxes = []
    for name, outline in pattern.outlines.items():
        points = np.concatenate([line for _, line in outline]) + sheet.at[name]
        boxes.append((points.min(0), points.max(0)))
    for i, (low, high) in enumerate(boxes):
        for other_low, other_high in boxes[:i]:
            assert (low > other_high).any() or (other_low > high).any()


def test_a_folded_hem_is_two_layers_and_the_middle_of_the_front_is_one(shirt) -> None:
    pattern, cloth, _, _ = shirt
    layers = stitches.folded(pattern, cloth)
    front = cloth.piece == cloth.names.index("front")
    low = cloth.points[front, 1].min()
    assert (layers[front & (cloth.points[:, 1] < low + 0.015)] == 2.0).all()
    assert (layers[front & (cloth.points[:, 1] > low + 0.05)] == 1.0).all()


def test_ribs_are_on_the_collar_and_plain_cloth_is_flat(shirt) -> None:
    pattern = shirt[0]
    sewn = dict(pattern.outlines["band_front"])
    line = np.concatenate([line for name, line in sewn.items() if name.startswith("sewn")])
    middle = np.concatenate([line for name, line in sewn.items() if name.startswith("top")])
    band = np.array([0.5 * (line[:, 1].min() + middle[:, 1].min())])
    across = np.linspace(-0.012, 0.012, 60)
    collar = _at(shirt, "band_front", np.stack([across, np.repeat(band, 60)], 1))
    front = _at(shirt, "front", np.stack([across, np.full(60, 0.3)], 1))
    assert collar[:, 0].std() > 0.1
    assert front[:, :2].std() < 0.01 and front[:, 2].min() > 0.98


def test_the_same_pattern_gives_the_same_map(shirt) -> None:
    pattern, _, sheet, image = shirt
    assert (stitches.draw(pattern, sheet, 2048) == image).all()


def test_a_collar_is_evened_out_and_keeps_its_width(shirt) -> None:
    import sew

    pattern, cloth, _, _ = shirt
    place = np.arange(len(cloth.points))
    # A flat collar with one point of its edge pulled 8 mm out of the cloth.
    spots = np.column_stack([cloth.points, np.zeros(len(cloth.points))])
    band = cloth.piece == cloth.names.index("band_front")
    pulled = np.flatnonzero(band)[np.argmax(np.where(band, cloth.points[:, 1], -np.inf)[band])]
    spots[pulled, 2] = 0.008
    moves = sew.sprung(pattern, cloth, place, spots, cloth.triangles)
    assert abs((spots + moves)[pulled, 2]) < 0.006
    outline = pattern.outlines["band_front"]
    line = np.concatenate([patterns.evenly(x, 400) for edge, x in outline if edge.startswith("sewn")])
    away = np.linalg.norm(cloth.points[:, None] - line[None], axis=2).min(1)
    seam, top = band & (away < 1e-4), band & (away > away[band].max() - 0.001)

    def width(at: np.ndarray) -> np.ndarray:
        return np.linalg.norm(at[top][:, None, :2] - at[seam][None, :, :2], axis=2).min(1)

    assert np.median(np.abs(width(spots + moves) - width(spots))) < 0.001
    assert np.abs(width(spots + moves) - width(spots)).max() < 0.003
