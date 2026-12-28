#!/usr/bin/env python3
"""Measures what course.gd wrote: foot slide while planted, path error at 1 s, and jumps of the joints.

measure.py run.json [...]                         one line for each run; exit code 1 when a limit is missed
measure.py --plot out.png locked.json loose.json  the speed of planted feet with and without the lock, and the path
"""

import json
import sys
from pathlib import Path

import numpy as np

REST_TOE = 0.007  # Height of the toe bone of the test skeleton at rest, in metres.
MAX_SLIDE = 0.02
MAX_ERROR = 0.10


class Run:
    def __init__(self, path):
        with Path(path).open(encoding="utf-8") as file:
            data = json.load(file)
        frames = data["frames"]
        self.starts = np.array(data["starts"])
        self.time = np.array([f["time"] for f in frames])
        self.step = float(np.median(np.diff(self.time)))
        self.position = np.array([f["position"] for f in frames])
        self.in_1s = np.array([f["in_1s"] for f in frames])
        self.toes = np.array([[foot[:3] for foot in f["feet"]] for f in frames])
        self.joints = np.array([f["joints"] for f in frames])
        self.animations = [f["animation"] for f in frames]
        contact = np.array([[foot[4] for foot in f["feet"]] for f in frames])
        # Planted: the recording has the foot on the ground, and there it is. What the lock thinks does not count.
        self.planted = contact & (self.toes[:, :, 1] < REST_TOE + 0.02)

    def slides(self):
        """The farthest each planted foot got from where it was planted."""
        result = []
        for foot in range(2):
            start = None
            for i, planted in enumerate(self.planted[:, foot]):
                if planted and start is None:
                    start = i
                    result.append(0.0)
                elif not planted:
                    start = None
                if planted:
                    way = self.toes[i, foot, [0, 2]] - self.toes[start, foot, [0, 2]]
                    result[-1] = max(result[-1], float(np.linalg.norm(way)))
        return np.array(result)

    def planted_speed(self, foot):
        speed = np.linalg.norm(np.diff(self.toes[:, foot][:, [0, 2]], axis=0), axis=1) / self.step
        both = self.planted[1:, foot] & self.planted[:-1, foot]
        return np.where(both, speed, np.nan)

    def path_errors(self):
        """How far the character is from where it said it would be, when the wish stayed the same in between."""
        frames = round(1 / self.step)
        error = np.linalg.norm(self.position[frames:] - self.in_1s[:-frames], axis=1)
        steady = [not np.any((self.starts > t - 0.04) & (self.starts < t + 1.04)) for t in self.time[:-frames]]
        return error[np.array(steady)]


def plot(out, locked, loose):
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    figure, axes = plt.subplots(3, 1, figsize=(11, 11), height_ratios=[1, 1, 1.7], layout="constrained")
    top = max(np.nanmax([run.planted_speed(f) for f in range(2)]) for run in (locked, loose))
    for axis, run, name in ((axes[0], loose, "Foot lock off"), (axes[1], locked, "Foot lock on")):
        slides = run.slides() * 100
        for foot, color, label in ((0, "#2a78d6", "Left"), (1, "#eb6834", "Right")):
            axis.plot(run.time[1:], run.planted_speed(foot), color=color, linewidth=1.6, label=label)
        axis.set_title(
            f"{name}: farthest slide {slides.max():.1f} cm, average {slides.mean():.2f} cm, {len(slides)} plants",
            loc="left",
        )
        axis.set_ylim(-0.03 * top, top * 1.05)
        axis.set_ylabel("Speed of planted foot (m/s)")
        axis.set_xlim(run.time[0], run.time[-1])
        axis.legend(frameon=False, loc="upper right", ncols=2)
    axes[1].set_xlabel("Time (s)")
    axis = axes[2]
    axis.plot(*locked.position.T, color="#33322e", linewidth=2, label="Walked")
    every = max(1, round(0.25 / locked.step))
    frames = round(1 / locked.step)
    axis.plot(*locked.in_1s[:-frames:every].T, "o", color="#eda100", markersize=4, label="Foreseen 1 s before")
    axis.set_aspect("equal", adjustable="datalim")
    axis.set_xlabel("X (m)")
    axis.set_ylabel("Z (m)")
    axis.set_title(
        f"Path: farthest off {locked.path_errors().max() * 100:.1f} cm while the wish stayed the same", loc="left"
    )
    axis.text(
        0.99,
        0.02,
        "Points beside the path were foreseen before the wish changed.",
        ha="right",
        transform=axis.transAxes,
        color="#66645e",
    )
    axis.legend(frameon=False)
    for axis in axes:
        axis.spines[["top", "right"]].set_visible(False)
        axis.grid(color="#e4e2dc", linewidth=0.6)
        axis.set_axisbelow(True)
    figure.savefig(out, dpi=130)


def main():
    arguments = sys.argv[1:]
    if not arguments or (arguments[0] == "--plot" and len(arguments) != 4):
        sys.exit(__doc__)
    if arguments[0] == "--plot":
        plot(arguments[1], Run(arguments[2]), Run(arguments[3]))
        return
    missed = False
    for path in arguments:
        run = Run(path)
        slides, errors = run.slides(), run.path_errors()
        jumps = np.linalg.norm(np.diff(run.joints, 2, axis=0), axis=2)
        changes = sum(a != b for a, b in zip(run.animations, run.animations[1:], strict=False))
        ok = slides.max() <= MAX_SLIDE and errors.max() <= MAX_ERROR
        missed |= not ok
        print(
            f"{path}: {'ok' if ok else 'MISSED'}  slide max {slides.max() * 100:.2f} cm"
            f" mean {slides.mean() * 100:.2f} cm over {len(slides)} plants"
            f"  path error at 1 s max {errors.max() * 100:.1f} cm mean {errors.mean() * 100:.1f} cm"
            f"  joint jump max {jumps.max() * 100:.1f} cm  clip changes {changes}"
        )
    sys.exit(missed)


if __name__ == "__main__":
    main()
