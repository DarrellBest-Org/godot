"""The ICT-FaceKit head (USC Institute for Creative Technologies, MIT licence) as numpy arrays.

A head here is the kit's average of light-stage scans plus a random mix of its 100 identity shapes: scan-true anatomy
that is nobody's likeness. Clone https://github.com/ICT-VGL/ICT-FaceKit and pass its ``FaceXModel`` folder.
Units are centimetres, Y up, facing +Z.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

import numpy as np
import sexes

SKIN_VERTICES = 11248  # face, head and neck come first
# Polygon ranges of the kit's parts (its README, "Face Model Topology").
FACE = (0, 9230)
HEAD_AND_NECK = (9230, 11144)
MOUTH = (11144, 13226)
SOCKETS = (13226, 14034)
GUMS = (14034, 17006)
TEETH = (17006, 21496)
TEARS = (24692, 25018)
LASHES = (25304, 26384)
EYE_VERTICES = ((21451, 22221), (23021, 23791))  # left, right eyeball (the wearer's)
# Multi-PIE 68 facial landmarks as vertex indices (same README).
LANDMARKS = [
    1225, 1888, 1052, 367, 1719, 1722, 2199, 1447, 966, 3661, 4390, 3927, 3924, 2608, 3272, 4088, 3443, 268, 493, 1914,
    2044, 1401, 3615, 4240, 4114, 2734, 2509, 978, 4527, 4942, 4857, 1140, 2075, 1147, 4269, 3360, 1507, 1542, 1537,
    1528, 1518, 1511, 3742, 3751, 3756, 3721, 3725, 3732, 5708, 5695, 2081, 0, 4275, 6200, 6213, 6346, 6461, 5518,
    5957, 5841, 5702, 5711, 5533, 6216, 6207, 6470, 5517, 5966,
]  # fmt: skip


def vertex_normals(vertices: np.ndarray, triangles: np.ndarray) -> np.ndarray:
    a, b, c = (vertices[triangles[:, i]] for i in range(3))
    face = np.cross(b - a, c - a)
    out = np.zeros_like(vertices)
    for i in range(3):
        np.add.at(out, triangles[:, i], face)
    return out / np.maximum(np.linalg.norm(out, axis=1, keepdims=True), 1e-12)


IRIS = 0.59  # cm, the radius of the iris in most people


@dataclass
class Head:
    vertices: np.ndarray
    uvs: np.ndarray
    faces: list[list[int]]
    face_uvs: list[list[int]]

    @property
    def landmarks(self) -> np.ndarray:
        return self.vertices[LANDMARKS]


def _vertices(path: Path) -> np.ndarray:
    with path.open() as lines:
        return np.array([line.split()[1:4] for line in lines if line.startswith("v ")], np.float64)


def mix(
    average: np.ndarray,
    moves: np.ndarray,
    seed: int,
    spread: float,
    sex: str = "",
    measures: dict[str, float] | None = None,
) -> np.ndarray:
    """Vertices of the face that ``seed`` draws: the ``average`` ones with every identity shape's ``moves``, brought to
    these ``measures`` (``sexes.aim``)."""
    weights = np.random.default_rng(seed).normal(size=len(moves)) * spread
    if sex:
        weights = sexes.settle(weights, *sexes.ways(average, moves), sex)
    if measures:
        weights = sexes.aim(average, moves, weights, measures)
    out = average.copy()
    for weight, move in zip(weights, moves, strict=True):
        out += weight * move
    return out


def load(folder: Path, seed: int, spread: float = 0.8, sex: str = "", measures: dict[str, float] | None = None) -> Head:
    """The average head moved along every identity shape by a normal draw of ``spread`` standard deviations, and to the
    average woman or man if ``sex`` is "female" or "male" (``sexes``)."""
    neutral = folder / "generic_neutral_mesh.obj"
    vertices = _vertices(neutral)
    uvs, faces, face_uvs = [], [], []
    with neutral.open() as lines:
        for line in lines:
            if line.startswith("vt "):
                uvs.append(line.split()[1:3])
            elif line.startswith("f "):
                corners = [corner.split("/") for corner in line.split()[1:]]
                faces.append([int(c[0]) - 1 for c in corners])
                face_uvs.append([int(c[1]) - 1 for c in corners])
    shapes = sorted(folder.glob("identity*.obj"))
    moves = np.array([_vertices(shape) - vertices for shape in shapes])
    return Head(mix(vertices, moves, seed, spread, sex, measures), np.array(uvs, np.float64), faces, face_uvs)


def iris(head: Head) -> float:
    """Radius of the iris (cm) of somebody made up. A real eye opens two and a half irises wide, but irises hardly
    differ between people, whatever their eyes: a wide eye shows more white, not a larger iris."""
    corners = head.landmarks[[36, 39, 42, 45]]
    usual = 0.2 * float(np.linalg.norm(corners[[0, 2]] - corners[[1, 3]], axis=1).mean())
    return IRIS * (usual / IRIS) ** 0.3


def eyeballs(head: Head) -> list[tuple[np.ndarray, float]]:
    """Centre and radius (to the cornea's tip) of each eyeball, left then right."""
    found = []
    for start, end in EYE_VERTICES:
        shell = head.vertices[start:end]
        # The white of the eye is a sphere; the bulge of the cornea is left out of the fit.
        back = shell[shell[:, 2] < np.median(shell[:, 2])]
        system = np.hstack([2.0 * back, np.ones((len(back), 1))])
        solved = np.linalg.lstsq(system, (back**2).sum(axis=1), rcond=None)[0]
        found.append((solved[:3], float(shell[:, 2].max() - solved[2])))
    return found
