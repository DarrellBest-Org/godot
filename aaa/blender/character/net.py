"""The net of points that moves a garment in the game (AaaClothMotion): coarser than the cloth, which follows it.

sew.py writes it beside the garment as ``<part>.net``: "ACN2", then little-endian uint32 points and vertices of the
garment. Per point:

- the vertex it is (uint32)
- how far it may leave the place where the body carries it, and how far it lies off what is under it (float32, metres)
- which skin it touches (uint32: 1 trunk and legs, 2 left arm, 4 right arm) and, for a point beside a slit, from bit 8
  on the number of the slit, from 1, with 16 if it is on the side that lies over the other and 32 if on the one under it
- ``BESIDE`` neighbours (uint32), itself where there is none; from ``ACROSS`` on those that lie across a fold

Per vertex, in the order of the numbers in the garment's second UVs: ``GOES`` float32, each a point (the whole part) and
its share (the rest), the greatest first. The cloth itself has four; what is laid over two halves goes with both.
"""

from __future__ import annotations

import struct
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from scipy.sparse import coo_matrix, csr_matrix
from scipy.sparse.csgraph import dijkstra
from scipy.spatial import cKDTree

GOES = 8  # points that a vertex goes with at most
SPACING = 0.024  # metres between points
BESIDE, ACROSS = 16, 9  # neighbours of a point, and which of them are across a fold
REACH = 0.09  # metres along the cloth in which a vertex looks for its points
LIES = 0.012  # metres off the body up to which cloth lies on it
HELD = 0.03  # metres around what lies on the shoulders that stay with them too
SWINGS = 0.10  # metres that cloth leaves its place at most
PUSHED = 0.5  # metres more for cloth that hangs from the hips, which a raised thigh pushes far
FREE = 0.45  # metres along the cloth from the shoulders at which it may
TRUNK, LEFT, RIGHT = 1, 2, 4
OVER, UNDER, SLIT = 16, 32, 256
LAPS = 0.07  # metres along the cloth from a slit in which its sides know which of them lies over the other


@dataclass
class Net:
    vertex: np.ndarray
    loose: np.ndarray
    off: np.ndarray
    touches: np.ndarray
    beside: np.ndarray  # (points, BESIDE)
    shares: np.ndarray  # (vertices, GOES)


def _graph(spots: np.ndarray, faces: np.ndarray) -> csr_matrix:
    edges = np.unique(np.sort(np.concatenate([faces[:, [0, 1]], faces[:, [1, 2]], faces[:, [2, 0]]]), 1), axis=0)
    long = np.maximum(np.linalg.norm(spots[edges[:, 0]] - spots[edges[:, 1]], axis=1), 1e-6)
    both = np.concatenate([edges, edges[:, ::-1]])
    return coo_matrix((np.tile(long, 2), tuple(both.T)), [len(spots)] * 2).tocsr()


def _spread(graph: csr_matrix, first: np.ndarray, spacing: float) -> np.ndarray:
    """Places at least ``spacing`` apart along the cloth, those of ``first`` before the others."""
    others = np.setdiff1d(np.unique(graph.nonzero()[0]), first)
    np.random.default_rng(1).shuffle(others)
    free, chosen = np.ones(graph.shape[0], bool), []
    for place in np.concatenate([first, others]):
        if free[place]:
            chosen.append(place)
            free[dijkstra(graph, indices=place, limit=spacing) < spacing] = False
    return np.array(chosen)


def _folds(triangles: np.ndarray) -> np.ndarray:
    """Pairs of points across an edge that two triangles share."""
    edges = np.sort(np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]]), 1)
    tips = np.concatenate([triangles[:, 2], triangles[:, 0], triangles[:, 1]])
    order = np.lexsort((tips, edges[:, 1], edges[:, 0]))
    edges, tips = edges[order], tips[order]
    twice = np.flatnonzero((edges[1:] == edges[:-1]).all(1))
    return np.stack([tips[twice], tips[twice + 1]], 1)


def make(
    spots: np.ndarray,
    normals: np.ndarray,
    faces: np.ndarray,
    rim: np.ndarray,
    arms: np.ndarray,
    under: tuple[np.ndarray, np.ndarray],
    place: np.ndarray,
    shoulders: float,
    hems: np.ndarray | None = None,
    slits: Sequence[tuple[np.ndarray, np.ndarray]] = (),
    free: np.ndarray | None = None,
) -> Net:
    """``spots``, ``normals`` and ``arms`` (the share of the left and the right arm in each) of the garment's places,
    ``faces`` of its cloth without the hems, whose rows come after it, ``rim`` its open edges, ``under`` points and
    normals of what it is worn over, ``place``: at which place each vertex is, ``shoulders``: from what height on
    cloth lies on them, ``hems``: the edge that each row of the hems hangs from, all of ``rim`` if not given, and
    ``slits``: the edge that lies over and the one that lies under, and ``free``: how much of each place hangs from the
    hips with legs under it."""
    graph = _graph(spots, faces)
    used = _spread(graph, np.unique(rim), SPACING)
    number = np.full(len(spots), -1)
    number[used] = np.arange(len(used))
    source = dijkstra(graph, indices=used, min_only=True, return_predecessors=True)[2]
    nearest = np.where(source >= 0, number[source * (source >= 0)], -1)  # the hems are not part of the graph

    corners = nearest[faces]
    whole = (corners[:, 0] != corners[:, 1]) & (corners[:, 1] != corners[:, 2]) & (corners[:, 2] != corners[:, 0])
    corners = corners[whole]
    first = np.unique(np.sort(corners, 1), axis=0, return_index=True)[1]
    triangles = corners[np.sort(first)]
    at = spots[used]
    pairs = np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]])
    beside = np.tile(np.arange(len(used))[:, None], (1, BESIDE))
    for kind, begin, end in ((pairs, 0, ACROSS), (_folds(triangles), ACROSS, BESIDE)):
        kind = np.unique(np.concatenate([kind, kind[:, ::-1]]), axis=0)
        kind = kind[kind[:, 0] != kind[:, 1]]
        for i in range(len(used)):
            some = kind[kind[:, 0] == i, 1]
            some = some[np.argsort(np.linalg.norm(at[some] - at[i], axis=1), kind="stable")][: end - begin]
            beside[i, begin : begin + len(some)] = some

    away, close = cKDTree(under[0]).query(spots, k=4)
    off = np.clip(((spots[:, None] - under[0][close]) * under[1][close]).sum(2).mean(1), 0.0, None)
    lies = np.flatnonzero((off < LIES) & (away[:, 0] < 2.0 * LIES) & (normals[:, 1] > 0.5) & (spots[:, 1] > shoulders))
    lies = lies[np.isin(lies, np.unique(faces))]
    far = dijkstra(graph, indices=lies, min_only=True)
    swings = np.clip((far - HELD) / (FREE - HELD), 0.0, 1.0)
    touches = np.full(len(used), TRUNK)
    for side, bit in enumerate((LEFT, RIGHT)):
        touches[arms[used, side] > 0.5] |= bit
    for which, both in enumerate(slits, 1):
        over, below = (dijkstra(graph, indices=edge, min_only=True)[used] for edge in both)
        beside_it = (np.minimum(over, below) < LAPS) & (np.abs(over - below) > 1e-6)
        touches[beside_it] |= which * SLIT + np.where(over < below, OVER, UNDER)[beside_it]

    along = dijkstra(graph, indices=used, limit=REACH)
    order = np.argsort(along, axis=0, kind="stable")[:5]
    near = np.take_along_axis(along, order, 0)
    last = np.where(np.isfinite(near[4]), near[4], REACH)
    share = np.where(np.isfinite(near[:4]), np.maximum(1.0 - near[:4] / np.maximum(last, 1e-9), 1e-3) ** 2, 0.0)
    share = (share / np.maximum(share.sum(0), 1e-9)).T
    # The part of a hem that is folded under goes with the edge that it hangs from: at a slit the nearest edge may be
    # that of the other side.
    of = np.arange(len(spots))
    sheets, edge = faces.max() + 1, np.unique(rim) if hems is None else hems
    if (len(spots) - sheets) % max(len(edge), 1):
        raise ValueError("the rows of the hems are not as long as the edge they hang from")
    of[sheets:] = np.tile(edge, (len(spots) - sheets) // max(len(edge), 1))
    shares = order[:4].T[of] + np.minimum(share[of], 0.998)
    vertex = np.full(len(spots), -1)
    vertex[place[::-1]] = np.arange(len(place))[::-1]
    return Net(
        vertex[used],
        (SWINGS + PUSHED * (0.0 if free is None else free[used])) * swings[used] ** 1.5,
        off[used],
        touches,
        beside,
        np.pad(shares[place], ((0, 0), (0, GOES - 4))),
    )


def shared(goes: csr_matrix, net: Net) -> np.ndarray:
    """``Net.shares`` of vertices that go with those of the net in these shares."""
    count = len(net.shares)
    points = np.floor(net.shares).astype(int)
    of = coo_matrix(
        ((net.shares - points).ravel(), (np.repeat(np.arange(count), GOES), points.ravel())), (count, len(net.vertex))
    )
    rows = (goes @ of.tocsr()).toarray()
    order = np.argsort(-rows, axis=1, kind="stable")[:, :GOES]
    share = np.take_along_axis(rows, order, 1)
    return order + np.minimum(share / np.maximum(share.sum(1, keepdims=True), 1e-9), 0.998)


def write(path: Path, net: Net) -> None:
    rows = np.zeros(len(net.vertex), [("vertex", "<u4"), ("room", "<f4", 2), ("touches", "<u4", 1 + BESIDE)])
    rows["vertex"], rows["room"] = net.vertex, np.stack([net.loose, net.off], 1)
    rows["touches"] = np.column_stack([net.touches, net.beside])
    counts = struct.pack("<II", len(net.vertex), len(net.shares))
    path.write_bytes(b"ACN2" + counts + rows.tobytes() + net.shares.astype("<f4").tobytes())
