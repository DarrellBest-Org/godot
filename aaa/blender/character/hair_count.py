"""Counts the guide points of moving hair that are inside head, neck or trunk, in what hair_count.gd wrote down:

    python hair_count.py <recording> [<processes>]

Every point that the head does not hold, in every frame, against the skin as it is drawn: what is hidden under clothes
counts too, and nothing is left out because it was combed that way. A point is inside if the nearest skin faces away
from it and the skin goes all round it. Prints the counts as JSON, and exits with 1 if there is one.
"""

from __future__ import annotations

import json
import sys
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from functools import partial
from pathlib import Path

import numpy as np
import outside

REACH = 0.7  # metres from the hair's origin to which skin is looked at: no hair is longer

CELL = 0.03  # metres: the size of a group of triangles
FAR = 3.0  # times its own size from a group, it counts as one plate


@dataclass
class Part:
    """A piece of skin as it is built."""

    places: np.ndarray
    triangles: np.ndarray
    bones: np.ndarray
    weights: np.ndarray
    shapes: np.ndarray

    def posed(self, bones: np.ndarray, shapes: np.ndarray, relative: bool) -> np.ndarray:
        places = self.places.astype(float)
        for k in np.flatnonzero(shapes[: len(self.shapes)]):
            places += shapes[k] * (self.shapes[k] if relative else self.shapes[k] - self.places)
        out = np.zeros_like(places)
        for k in range(self.bones.shape[1]):
            to = bones[self.bones[:, k]]
            out += self.weights[:, k, None] * (np.einsum("vij,vi->vj", to[:, :3], places) + to[:, 3])
        return out


class Recording:
    def __init__(self, path: Path) -> None:
        self._data = np.memmap(path, np.uint8, "r")
        size = int(self._data[:4].view("<u4")[0])
        self.about = json.loads(bytes(self._data[4 : 4 + size]))
        self._at = 4 + size
        self.count = self.about["guides"] * self.about["points"]
        self.laid = self._take("<f4", self.count * 4).reshape(-1, 4)
        self.meshes: dict[int, list[Part]] = {}
        self._skins: dict[int, outside.Skin] = {}
        for part in self.about["parts"]:
            many, each = part["vertices"], part["each"]
            self.meshes.setdefault(part["mesh"], []).append(
                Part(
                    self._take("<f4", many * 3).reshape(-1, 3),
                    self._take("<i4", part["triangles"] * 3).reshape(-1, 3)[:, ::-1],  # Godot winds them the other way
                    self._take("<i4", many * each).reshape(-1, each),
                    self._take("<f4", many * each).reshape(-1, each),
                    self._take("<f4", part["shapes"] * many * 3).reshape(part["shapes"], many, 3),
                )
            )
        self._row = 12 * (1 + self.about["binds"] + 2) + self.about["shapes"] + 4 * self.count

    def _take(self, kind: str, count: int) -> np.ndarray:
        begin, self._at = self._at, self._at + 4 * count
        return self._data[begin : self._at].view(kind)

    def frame(self, number: int) -> tuple[np.ndarray, list[outside.Skin]]:
        """Where the guides' points are, and the skin of body and head, from the hair's origin."""
        begin = self._at + 4 * self._row * number
        row = self._data[begin : begin + 4 * self._row].view("<f4").astype(float)
        binds = self.about["binds"]
        moves = row[: 12 * (3 + binds)].reshape(-1, 4, 3).copy()
        moves[1:, 3] -= moves[0, 3]
        shapes = row[12 * (3 + binds) : -4 * self.count]
        skins = []
        for mesh, parts in self.meshes.items():
            bones = moves[1 : 1 + binds] if mesh == 0 else moves[1 + binds :]
            corners = [part.posed(bones, shapes, self.about["relative"]) for part in parts]
            first = np.cumsum([0] + [len(c) for c in corners[:-1]])
            triangles = np.concatenate([part.triangles + k for part, k in zip(parts, first, strict=True)])
            places = np.concatenate(corners)
            if mesh not in self._skins:  # which triangles hang together stays the same in every frame
                near = np.linalg.norm(places, axis=1) < REACH
                self._skins[mesh] = outside.Skin(places, triangles[near[triangles].all(1)])
            skins.append(self._skins[mesh].moved(places))
        return row[-4 * self.count :].reshape(-1, 4)[:, :3], skins


def winding(points: np.ndarray, corners: np.ndarray) -> np.ndarray:
    """How often the skin goes round each point: 1 inside, 0 outside (Van Oosterom and Strackee 1983). Triangles far
    from a point count together as one little plate (Barill et al. 2018), which is right to a hundredth."""
    if not len(points):
        return np.empty(0)
    middles = corners.mean(1)
    plates = 0.5 * np.cross(corners[:, 1] - corners[:, 0], corners[:, 2] - corners[:, 0])
    group = np.unique(np.floor(middles / CELL).astype(int), axis=0, return_inverse=True)[1].reshape(-1)
    count = np.bincount(group)
    centre = np.stack([np.bincount(group, middles[:, k]) / count for k in range(3)], 1)
    plate = np.stack([np.bincount(group, plates[:, k]) for k in range(3)], 1)
    size = np.zeros(len(count))
    np.maximum.at(size, group, np.linalg.norm(corners - centre[group][:, None], axis=2).max(1))
    cells = np.unique(np.floor(points / CELL).astype(int), axis=0, return_inverse=True)[1].reshape(-1)
    out = np.empty(len(points))
    for cell in range(cells.max() + 1):
        some = np.flatnonzero(cells == cell)
        here = points[some]
        middle = here.mean(0)
        room = np.linalg.norm(here - middle, axis=1).max()
        near = np.linalg.norm(centre - middle, axis=1) < FAR * size + room
        way = centre[~near] - here[:, None]
        far = (way * plate[~near]).sum(2) / np.linalg.norm(way, axis=2) ** 3
        a, b, c = (corners[None, near[group], k] - here[:, None] for k in range(3))
        la, lb, lc = (np.linalg.norm(v, axis=2) for v in (a, b, c))
        down = la * lb * lc + (a * b).sum(2) * lc + (b * c).sum(2) * la + (c * a).sum(2) * lb
        turned = np.arctan2((a * np.cross(b, c)).sum(2), down)
        out[some] = far.sum(1) / (4.0 * np.pi) + turned.sum(1) / (2.0 * np.pi)
    return out


def inside(points: np.ndarray, skin: outside.Skin) -> tuple[np.ndarray, np.ndarray]:
    """Which points are inside this skin, and how deep."""
    off = skin.above(points)[0]
    found = np.flatnonzero(off < 0.0)
    found = found[winding(points[found], skin.corners) > 0.5]
    return found, -off[found]


def count(path: Path, frames: np.ndarray) -> list[tuple[int, int, int, float]]:
    """For each point inside something: the frame, which point it is, in what (0 body, 1 head) and how deep."""
    recording = Recording(path)
    free = np.flatnonzero(recording.laid[:, 3] < 1.0)
    out = []
    for number in frames:
        points, skins = recording.frame(int(number))
        for mesh, skin in enumerate(skins):
            found, deep = inside(points[free], skin)
            out += [(int(number), int(free[i]), mesh, float(d)) for i, d in zip(found, deep, strict=True)]
    return out


def main(path: Path, processes: int) -> dict[str, object]:
    recording = Recording(path)
    shares = np.array_split(np.arange(recording.about["frames"]), processes * 4)
    with ProcessPoolExecutor(processes) as pool:
        found = [one for some in pool.map(partial(count, path), shares) for one in some]
    free = int((recording.laid[:, 3] < 1.0).sum())
    points = recording.about["points"]
    where = {"body": [one for one in found if one[2] == 0], "head": [one for one in found if one[2] == 1]}
    return {
        "recording": path.name,
        "frames": recording.about["frames"],
        "checked": free * recording.about["frames"],
        **{f"in_{name}": len(some) for name, some in where.items()},
        "deepest_mm": round(1000.0 * max((one[3] for one in found), default=0.0), 2),
        "frames_with_any": len({one[0] for one in found}),
        "guide_points": sorted({(one[1] // points, one[1] % points) for one in found})[:20],
    }


if __name__ == "__main__":
    report = main(Path(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) > 2 else 4)
    print(json.dumps(report))
    sys.exit(1 if report["in_body"] or report["in_head"] else 0)
