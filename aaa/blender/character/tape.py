"""Measures a body as the US Army's survey of 2012 did (ANSUR II, 4,082 men and 1,986 women), and what it found.

``survey.json`` holds that survey's means and how its measurements go together, worked out by

    python tape.py <ANSUR_II_FEMALE_Public.csv> <ANSUR_II_MALE_Public.csv>

from the files at https://www.openlab.psu.edu/ansur2/. No single person can be read from it. Metres and kilograms.
"""

from __future__ import annotations

import csv
import json
import sys
from dataclasses import dataclass
from pathlib import Path

import numpy as np
from scipy.spatial import ConvexHull

SURVEY = Path(__file__).with_name("survey.json")
# Ours -> the survey's.
COLUMNS = {
    "stature": "stature", "weight": "weightkg", "chest": "chestcircumference", "waist": "waistcircumference",
    "hips": "buttockcircumference", "thigh": "thighcircumference", "calf": "calfcircumference",
    "neck": "neckcircumference", "crotch_height": "crotchheight", "knee_height": "lateralfemoralepicondyleheight",
    "span": "span", "chest_depth": "chestdepth", "foot": "footlength", "hand": "handlength",
    "chest_height": "chestheight", "waist_height": "waistheightomphalion",
    "shoulder_height": "acromialheight", "shoulder_breadth": "biacromialbreadth",
    "hand_breadth": "handbreadth", "hand_girth": "handcircumference", "wrist": "wristcircumference",
}  # fmt: skip
DENSITY = 1010.0  # kg per cubic metre, lungs included


@dataclass(frozen=True)
class Survey:
    names: list[str]
    mean: np.ndarray
    spread: np.ndarray  # covariance

    @classmethod
    def load(cls, sex: str) -> Survey:
        data = json.loads(SURVEY.read_text(encoding="utf-8"))
        return cls(data["names"], np.array(data[sex]["mean"]), np.array(data[sex]["covariance"]))

    def deviation(self, name: str) -> float:
        i = self.names.index(name)
        return float(np.sqrt(self.spread[i, i]))

    def given(self, **known: float) -> dict[str, float]:
        """What people with these measurements measure elsewhere, on average."""
        at = [self.names.index(name) for name in known]
        off = np.array(list(known.values())) - self.mean[at]
        out = self.mean + self.spread[:, at] @ np.linalg.solve(self.spread[np.ix_(at, at)], off) if at else self.mean
        return dict(zip(self.names, out.tolist(), strict=True))

    def left(self, name: str, *known: str) -> float:
        """How much (one standard deviation) people still differ in a measurement when the others are the same."""
        i, at = self.names.index(name), [self.names.index(other) for other in known]
        told = self.spread[i, at] @ np.linalg.solve(self.spread[np.ix_(at, at)], self.spread[at, i])
        return float(np.sqrt(self.spread[i, i] - told))

    def percentile(self, name: str, value: float) -> float:
        """Where a value lies among people, taking them as normally distributed."""
        from scipy.stats import norm

        return float(100.0 * norm.cdf((value - self.mean[self.names.index(name)]) / self.deviation(name)))


class Tape:
    """Measures bodies with one mesh. ``parts`` says for each vertex which bone holds it most, ``joints`` how much each
    counts for a bone's place, and ``middle`` which lie on the line between left and right."""

    def __init__(
        self, triangles: np.ndarray, parts: np.ndarray, joints: dict[str, np.ndarray], middle: np.ndarray
    ) -> None:
        self.triangles, self.joints = triangles, joints
        self.middle = middle[np.isin(parts[middle], ("Hips", "Spine", "LeftUpperLeg", "RightUpperLeg"))]
        edges = np.unique(
            np.sort(np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]], triangles[:, [2, 0]]]), 1), axis=0
        )
        self.used = np.unique(triangles)
        arm = np.array(
            [
                any(word in part for word in ("Arm", "Hand", "Thumb", "Index", "Middle", "Ring", "Little"))
                for part in parts
            ]
        )
        self.trunk = edges[~arm[edges].any(1)]
        self.hand = np.flatnonzero(
            np.char.startswith(parts.astype(str), "Left") & arm & ~np.char.endswith(parts.astype(str), "Arm")
        )
        self.foot = np.flatnonzero(np.isin(parts, ("LeftFoot", "LeftToes")))
        # Skin alone, not the clothes that come with the mesh.
        self.middle, self.hand, self.foot = (np.intersect1d(x, self.used) for x in (self.middle, self.hand, self.foot))

    def slice(self, vertices: np.ndarray, height: float, one_leg: bool = False) -> np.ndarray:
        below = vertices[:, 1] < height
        cut = self.trunk[below[self.trunk[:, 0]] != below[self.trunk[:, 1]]]
        a, b = vertices[cut[:, 0]], vertices[cut[:, 1]]
        if one_leg:
            left = (a[:, 0] > 0.0) & (b[:, 0] > 0.0)
            a, b = a[left], b[left]
        return (a + (b - a) * ((height - a[:, 1]) / (b[:, 1] - a[:, 1]))[:, None])[:, [0, 2]]

    def round(self, vertices: np.ndarray, height: float, one_leg: bool = False) -> float:
        """What a tape around the body reads: it goes straight over hollows."""
        points = self.slice(vertices, height, one_leg)
        return float(ConvexHull(points).area) if len(points) > 2 else 0.0

    def __call__(self, vertices: np.ndarray, at: Survey) -> dict[str, float]:
        body = vertices[self.used]
        vertices = vertices - [0.0, body[:, 1].min(), 0.0]
        body = vertices[self.used]
        tall = float(body[:, 1].max())
        a, b, c = (vertices[self.triangles[:, i]] for i in range(3))
        crotch = float(vertices[self.middle, 1].min())  # not where heavy thighs touch
        share = {
            name: at.mean[at.names.index(name)] / at.mean[at.names.index("stature")]
            for name in ("chest_height", "waist_height")
        }
        chest = self.slice(vertices, share["chest_height"] * tall)
        hips = [crotch + x * tall for x in np.arange(0.0, 0.1, 0.0125)]
        joint = {name: row @ vertices for name, row in self.joints.items()}
        reach = np.linalg.norm(vertices[self.hand] - joint["LeftHand"], axis=1).max()
        arm = [joint[name] for name in ("LeftUpperArm", "LeftLowerArm", "LeftHand")]
        return {
            "stature": tall,
            "weight": float(abs((a * np.cross(b, c)).sum() / 6.0)) * DENSITY,
            "chest": float(ConvexHull(chest).area),
            "waist": self.round(vertices, share["waist_height"] * tall),
            "hips": max(self.round(vertices, y) for y in hips),
            "thigh": self.round(vertices, crotch - 0.025, True),
            "calf": max(self.round(vertices, y * tall, True) for y in np.arange(0.17, 0.25, 0.01)),
            "neck": min(self.round(vertices, y * tall) for y in np.arange(0.83, 0.875, 0.005)),
            "crotch_height": crotch,
            "span": 2.0 * float(arm[0][0] + np.linalg.norm(arm[1] - arm[0]) + np.linalg.norm(arm[2] - arm[1]) + reach),
            "chest_depth": float(np.ptp(chest[:, 1])),
            "foot": float(np.ptp(vertices[self.foot][:, 2])),
            "hand": float(reach),
            "knee_height": float(joint["LeftLowerLeg"][1]),
        }  # fmt: skip


def _summary(path: Path) -> dict[str, list]:
    with path.open(encoding="latin-1", newline="") as file:
        rows = list(csv.DictReader(file))
    # Millimetres, and weight in tenths of a kilogram whatever its name says.
    table = np.array([[float(row[c]) * (0.1 if c == "weightkg" else 0.001) for c in COLUMNS.values()] for row in rows])
    return {
        "people": len(rows),
        "mean": table.mean(0).round(5).tolist(),
        "covariance": np.cov(table.T).round(8).tolist(),
    }


if __name__ == "__main__":
    women, men = (_summary(Path(name)) for name in sys.argv[1:3])
    about = "ANSUR II, US Army Natick, public release of 2017; https://www.openlab.psu.edu/ansur2/"
    data = {"source": about, "names": list(COLUMNS), "female": women, "male": men}
    SURVEY.write_text(json.dumps(data) + "\n", encoding="utf-8")
