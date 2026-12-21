"""Finding the game camera that sees what a reference photo sees, when its pose is only roughly known.

A street photo's GPS and compass are off by meters and degrees, and a survey compares nonsense when the camera
looks past the building in the photo. This searches yaw, pitch, field of view and (optionally) position around
a starting guess for the render whose structure matches the photo best.

Structure, not color: the score is the correlation of blurred edge maps, so it follows where walls, windows,
curbs and rooflines are, and ignores the material and lighting gaps that the look comparison is there to
measure. The search is a pattern search (try each step up and down, keep what helps, halve the steps when
nothing does), which needs no gradients and few renders.
"""

from __future__ import annotations

import itertools
import json
import math
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image

from aaa_platform import compare as image_compare
from aaa_platform.compare import FloatImage
from aaa_platform.errors import AaaError

Capture = Callable[[dict[str, Any], str], Path]

# Starting step and the smallest step worth taking, per parameter (degrees or meters).
STEPS = {"yaw": 8.0, "pitch": 4.0, "fov": 8.0, "x": 1.0, "y": 0.25, "z": 1.0}
MIN_STEPS = {"yaw": 0.25, "pitch": 0.25, "fov": 0.5, "x": 0.05, "y": 0.02, "z": 0.05}
FOV_RANGE = (15.0, 120.0)
PITCH_RANGE = (-89.0, 89.0)
BLUR_RADII = (2, 8)  # pixels at the scoring width
SCORE_WIDTH = 160
DEFAULT_BUDGET = 60
MAX_BUDGET = 500  # each render is a frame in a live run: about 2 s on llvmpipe, so 500 is a quarter hour
IMPROVEMENT = 1e-4  # smaller score gains are noise


@dataclass
class Pose:
    position: list[float]
    pitch: float
    yaw: float
    roll: float
    fov: float

    @classmethod
    def from_camera(cls, camera: dict[str, Any]) -> Pose:
        pitch, yaw, roll = (float(v) for v in camera["rotation_degrees"])
        return cls([float(v) for v in camera["position"]], pitch, yaw, roll, float(camera.get("fov") or 75.0))

    def camera(self) -> dict[str, Any]:
        return {
            "position": [round(v, 4) for v in self.position],
            "rotation_degrees": [round(self.pitch, 3), round(self.yaw, 3), round(self.roll, 3)],
            "fov": round(self.fov, 3),
        }

    def moved(self, parameter: str, delta: float) -> Pose:
        pose = Pose(list(self.position), self.pitch, self.yaw, self.roll, self.fov)
        if parameter == "yaw":
            pose.yaw = (pose.yaw + delta + 180.0) % 360.0 - 180.0
        elif parameter == "pitch":
            pose.pitch = min(max(pose.pitch + delta, PITCH_RANGE[0]), PITCH_RANGE[1])
        elif parameter == "fov":
            pose.fov = min(max(pose.fov + delta, FOV_RANGE[0]), FOV_RANGE[1])
        else:
            pose.position["xyz".index(parameter)] += delta
        return pose

    def key(self) -> tuple[float, ...]:
        return (*(round(v, 3) for v in self.position), round(self.pitch, 3), round(self.yaw, 3), round(self.fov, 3))


def score_size(render_size: tuple[int, int]) -> tuple[int, int]:
    width, height = render_size
    return SCORE_WIDTH, max(1, round(height * SCORE_WIDTH / width))


def edge_map(image: Path, size: tuple[int, int]) -> FloatImage:
    """Blurred edge strength at a fine and a coarse scale, each zero-mean and unit-norm, stacked. The coarse
    scale keeps the score rising from far off (a wide basin); the fine one sharpens the final pose."""
    gy, gx = np.gradient(image_compare.luminance(image_compare.load(image, size)))
    magnitude = np.hypot(gx, gy)
    scales = []
    for radius in BLUR_RADII:
        edges = image_compare.box_blur(magnitude, radius)
        edges = edges - edges.mean()
        norm = float(np.sqrt((edges**2).sum()))
        scales.append(edges / norm if norm > 1e-12 else edges)
    return np.stack(scales) / math.sqrt(len(scales))


def structure_score(reference_edges: FloatImage, candidate: Path, size: tuple[int, int]) -> float:
    """Correlation in [-1, 1] of the candidate's edge map with the reference's: 1 for the same structure."""
    return float((reference_edges * edge_map(candidate, size)).sum())


@dataclass
class Search:
    reference: Path
    capture: Capture
    out: Path
    budget: int = DEFAULT_BUDGET
    parameters: tuple[str, ...] = ("yaw", "pitch", "fov", "x", "y", "z")
    renders: int = 0
    history: list[dict[str, Any]] = field(default_factory=list)
    _scores: dict[tuple[float, ...], float] = field(default_factory=dict)
    _reference_edges: FloatImage | None = None
    _size: tuple[int, int] = (0, 0)

    def score(self, pose: Pose) -> float:
        key = pose.key()
        if key in self._scores:
            return self._scores[key]
        if self.renders >= self.budget:
            return -math.inf
        render = self.capture(pose.camera(), f"fit_{self.renders:03d}")
        self.renders += 1
        if self._reference_edges is None:  # the render size is known only after the first capture
            with Image.open(render) as first:
                self._size = score_size(first.size)
            self._reference_edges = edge_map(self.reference, self._size)
        value = structure_score(self._reference_edges, render, self._size)
        self._scores[key] = value
        self.history.append({"render": str(render), "camera": pose.camera(), "score": round(value, 4)})
        return value

    def run(self, start: Pose) -> tuple[Pose, float, float]:
        """Hooke-Jeeves: explore each parameter up and down; after a successful exploration jump again by the
        same total move (field of view and yaw trade off against each other, and the jump follows that ridge
        instead of creeping along it); halve the steps when exploring finds nothing."""
        base, base_score = start, self.score(start)
        start_score = base_score
        steps = {name: STEPS[name] for name in self.parameters}
        while self.renders < self.budget and any(steps[n] >= MIN_STEPS[n] for n in self.parameters):
            point, score = self._explore(base, base_score, steps)
            if score <= base_score + IMPROVEMENT:
                # One parameter at a time cannot cross a diagonal valley: a field of view a few degrees too wide
                # is partly made up for by turning, and neither move alone then helps (a pool view stopped at
                # yaw 34 / fov 78 against 30 / 70). Try the pairs together before shrinking the steps.
                point, score = self._explore_pairs(base, base_score, steps)
            if score <= base_score + IMPROVEMENT:
                steps = {name: step / 2.0 for name, step in steps.items()}
                continue
            while self.renders < self.budget:  # keep jumping while it pays
                jump = self._jump(base, point)
                base, base_score = point, score
                jumped, jumped_score = self._explore(jump, self.score(jump), steps)
                if jumped_score <= base_score + IMPROVEMENT:
                    break
                point, score = jumped, jumped_score
            if score > base_score:
                base, base_score = point, score
        return base, base_score, start_score

    def _explore(self, pose: Pose, score: float, steps: dict[str, float]) -> tuple[Pose, float]:
        for name in self.parameters:
            if steps[name] < MIN_STEPS[name]:
                continue
            for direction in (1.0, -1.0):
                candidate = pose.moved(name, direction * steps[name])
                value = self.score(candidate)
                if value > score + IMPROVEMENT:
                    pose, score = candidate, value
                    break
        return pose, score

    def _explore_pairs(self, pose: Pose, score: float, steps: dict[str, float]) -> tuple[Pose, float]:
        """The best of every two-parameter diagonal move at the current steps, if it beats ``score``."""
        live = [name for name in self.parameters if steps[name] >= MIN_STEPS[name]]
        best, best_score = pose, score
        for first, second in itertools.combinations(live, 2):
            for sign_a, sign_b in itertools.product((1.0, -1.0), repeat=2):
                if self.renders >= self.budget:
                    return best, best_score
                candidate = pose.moved(first, sign_a * steps[first]).moved(second, sign_b * steps[second])
                value = self.score(candidate)
                if value > best_score + IMPROVEMENT:
                    best, best_score = candidate, value
        return best, best_score

    @staticmethod
    def _jump(base: Pose, point: Pose) -> Pose:
        jump = point.moved("pitch", point.pitch - base.pitch).moved("fov", point.fov - base.fov)
        jump = jump.moved("yaw", (point.yaw - base.yaw + 180.0) % 360.0 - 180.0)
        for index, axis in enumerate("xyz"):
            jump = jump.moved(axis, point.position[index] - base.position[index])
        return jump


def fit(
    reference: Path,
    start_camera: dict[str, Any],
    capture: Capture,
    out: Path,
    *,
    budget: int = DEFAULT_BUDGET,
    move_position: bool = True,
) -> dict[str, Any]:
    """Searches around ``start_camera`` for the pose whose render matches ``reference`` best, rendering at most
    ``budget`` frames through ``capture(camera, name)``. ``move_position`` False keeps the position (a photo
    whose spot is surveyed) and fits only the view."""
    if not reference.is_file():
        raise AaaError("no_reference", f"No reference photo at {reference}.")
    if not 2 <= budget <= MAX_BUDGET:
        raise AaaError("bad_budget", f"The render budget must be 2 to {MAX_BUDGET}.")
    for name in ("position", "rotation_degrees"):
        value = start_camera.get(name)
        if not (isinstance(value, list) and len(value) == 3 and all(isinstance(v, int | float) for v in value)):
            raise AaaError("bad_camera", f"The start camera needs {name} as three numbers.")
    out.mkdir(parents=True, exist_ok=True)
    # The view first: turning and zooming explain most of a rough guess's error, and moving the camera too
    # early trades position against rotation into a wrong pose that scores almost as well. Then all at once.
    view = ("yaw", "pitch", "fov")
    # Budget accounting: one Search counts every render. Phase one may spend up to half the budget; phase two
    # raises the cap to the full budget, so it gets the rest (more if phase one finished early). Scores of
    # poses already rendered are reused, never rendered twice.
    search = Search(reference, capture, out, budget=budget // 2 if move_position else budget, parameters=view)
    best, best_score, start_score = search.run(Pose.from_camera(start_camera))
    if move_position:
        search.budget, search.parameters = budget, (*view, "x", "y", "z")
        best, best_score, _ = search.run(best)
    best_render = next(h["render"] for h in search.history if h["camera"] == best.camera())
    side_by_side = out / "fit_side_by_side.png"
    _side_by_side(reference, Path(best_render), side_by_side)
    report = {
        "ok": True,
        "camera": best.camera(),
        "score": round(best_score, 4),
        "start_score": round(start_score, 4),
        "renders": search.renders,
        "budget": budget,
        "budget_spent": search.renders >= budget,
        "render": best_render,
        "side_by_side": str(side_by_side),
        "history": search.history,
    }
    (out / "fit.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    return report


def _side_by_side(reference: Path, render: Path, out: Path) -> None:
    with Image.open(render) as candidate:
        size = candidate.size
        left = Image.open(reference).convert("RGB").resize(size, Image.Resampling.BILINEAR)
        pair = Image.new("RGB", (size[0] * 2, size[1]))
        pair.paste(left, (0, 0))
        pair.paste(candidate.convert("RGB"), (size[0], 0))
    pair.save(out)
