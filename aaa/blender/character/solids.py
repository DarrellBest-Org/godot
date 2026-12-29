"""The outline of the trunk, the head and the legs, and how thick the arms are, for `AaaSolidBody`, which keeps the arms
out of the rest of the body.

Around each bone lies a tube: how far the skin is from the bone's line, in ``AROUND`` directions at ``ALONG`` heights.
"""

from __future__ import annotations

import numpy as np

ALONG, AROUND = 10, 24
# Which bones have a tube, up to which bone it goes, and whether it ends there, so that nothing goes on behind it.
TUBES = {
    "Hips": ("Spine", False),
    "Spine": ("Chest", False),
    "Chest": ("UpperChest", False),
    "UpperChest": ("Neck", True),
    "Head": ("", True),
    "LeftUpperLeg": ("LeftLowerLeg", False),
    "RightUpperLeg": ("RightLowerLeg", False),
    "LeftLowerLeg": ("LeftFoot", True),
    "RightLowerLeg": ("RightFoot", True),
}
BELOW = 0.09  # metres that the tube of the hips goes down from their bone
FOREARM = (0.0, 0.25, 0.5, 0.75, 1.0)  # from the elbow to the wrist


def _part(names: list[str], weights: np.ndarray, bone: str) -> np.ndarray:
    """The skin that a tube goes around: that of its leg, the head, or the trunk without arms and legs."""
    held = np.array(names)[weights.argmax(1)]
    if "Leg" in bone:
        return np.isin(held, [bone, bone.replace("Upper", "Lower"), bone.replace("Lower", "Upper")])
    if bone == "Head":
        return held == "Head"
    return np.isin(held, ["Hips", "Spine", "Chest", "UpperChest", "Neck", "LeftShoulder", "RightShoulder"])


def tubes(
    points: np.ndarray,
    weights: np.ndarray,
    rests: np.ndarray,
    names: list[str],
    shapes: dict[str, tuple[np.ndarray, np.ndarray]],
    worn: dict[str, tuple[np.ndarray, np.ndarray]],
    knees: dict[str, dict[int, np.ndarray]],
) -> dict[str, dict]:
    """``shapes``: how far each slider moves the points and the bones. ``worn``: points and weights of clothes.
    ``knees``: for each thigh, the points with the knee bent by so many degrees."""
    out = {}
    for bone, (to, ends) in TUBES.items():
        i, rest = names.index(bone), rests[names.index(bone)]
        skin = np.flatnonzero(_part(names, weights, bone))
        own = (points[skin] - rest[:3, 3]) @ rest[:3, :3]
        low = -BELOW if bone == "Hips" else 0.0
        high = (rests[names.index(to)][:3, 3] - rest[:3, 3]) @ rest[:3, 1] if to else own[:, 1].max()
        far = np.hypot(own[:, 0], own[:, 2])
        angle = np.arctan2(own[:, 0], own[:, 2])
        step, table, cells = (high - low) / (ALONG - 1), np.zeros((ALONG, AROUND)), {}
        for row, level in enumerate(np.linspace(low, high, ALONG)):
            for column, turn in enumerate(np.arange(AROUND) * 2.0 * np.pi / AROUND):
                aside = np.abs((angle - turn + np.pi) % (2.0 * np.pi) - np.pi) / (np.pi / AROUND)
                for wide in (1.0, 2.0, 3.0, 5.0):  # until some skin is found
                    near = (np.abs(own[:, 1] - level) < 0.5 * wide * max(step, 0.015)) & (aside < wide)
                    if near.any():
                        table[row, column] = np.percentile(far[near], 92.0)
                        cells[row, column] = np.flatnonzero(near)
                        break
        tube = {
            "low": round(float(low), 4),
            "high": round(float(high), 4),
            "ends": ends,
            "far": table.round(4).tolist(),
        }
        for degrees, posed in sorted(knees.get(bone, {}).items()):  # a bent kneecap stands out more
            now = (posed[skin] - rest[:3, 3]) @ rest[:3, :3]
            row, wide = (now[:, 1] - low) / step, np.hypot(now[:, 0], now[:, 2])
            column, more = np.arctan2(now[:, 0], now[:, 2]) * AROUND / (2.0 * np.pi), np.zeros_like(table)
            for cell in np.ndindex(*table.shape):
                aside = np.abs((column - cell[1] + AROUND / 2) % AROUND - AROUND / 2)
                near = (np.abs(row - cell[0]) < 0.75) & (aside < 0.75) & (wide < table[cell] + 0.03)
                if near.any() and cell[0] >= ALONG // 2:
                    more[cell] = max(np.percentile(wide[near], 85.0) - table[cell], 0.0)
            tube.setdefault("bent", []).append([degrees, more.round(4).tolist()])
        tube["worn"] = {}  # how much farther out clothes are than the skin
        for name, (cloth, held) in worn.items():
            here = (cloth[_part(names, held, bone)] - rest[:3, 3]) @ rest[:3, :3]
            row = (here[:, 1] - low) / step
            column = np.arctan2(here[:, 0], here[:, 2]) * AROUND / (2.0 * np.pi)
            wide = np.hypot(here[:, 0], here[:, 2])
            more = np.zeros_like(table)
            for cell in np.ndindex(*table.shape):
                aside = np.abs((column - cell[1] + AROUND / 2) % AROUND - AROUND / 2)
                near = (np.abs(row - cell[0]) < 0.75) & (aside < 0.75)
                if near.any():
                    more[cell] = max(np.percentile(wide[near], 90.0) - table[cell], 0.0)
            if more.any():
                tube["worn"][name] = more.round(4).tolist()
        tube["shapes"] = {}
        for name, (moved, heads) in shapes.items():
            now = own + (moved[skin] - heads[i]) @ rest[:3, :3]
            more, change = np.hypot(now[:, 0], now[:, 2]) - far, np.zeros_like(table)
            for cell, found in cells.items():
                change[cell] = more[found].mean()
            longer = float((heads[names.index(to)] - heads[i]) @ rest[:3, 1]) if to else 0.0
            if np.abs(change).max() > 5e-4 or abs(longer) > 5e-4:
                tube["shapes"][name] = {"longer": round(longer, 4), "far": change.round(4).tolist()}
        out[bone] = tube
    return out


def forearm(points: np.ndarray, weights: np.ndarray, rests: np.ndarray, names: list[str]) -> list[float]:
    """How thick the left forearm is: the usual distance of its skin from the line of the bone."""
    rest, wrist = rests[names.index("LeftLowerArm")], rests[names.index("LeftHand")][:3, 3]
    held = np.array(names)[weights.argmax(1)]
    arm = np.char.startswith(held, "LeftLowerArm") | np.isin(held, ["LeftUpperArm", "LeftHand"])
    own = (points[arm] - rest[:3, 3]) @ rest[:3, :3]
    long, far = np.linalg.norm(wrist - rest[:3, 3]), np.hypot(own[:, 0], own[:, 2])
    return [round(float(np.median(far[np.abs(own[:, 1] - t * long) < 0.012])), 4) for t in FOREARM]


def hand(points: np.ndarray, weights: np.ndarray, rests: np.ndarray, names: list[str], side: str) -> list[list]:
    """Balls that fill a hand: for each its bone, where it is from there (metres, on the bone's axes), its radius."""
    held, out = weights.argmax(1), []
    for i, name in enumerate(names):
        fingers = name.startswith(side) and name.endswith(("Metacarpal", "Proximal", "Intermediate", "Distal"))
        if not (fingers or name == side + "Hand") or (held == i).sum() < 8:
            continue
        own = (points[held == i] - rests[i][:3, 3]) @ rests[i][:3, :3]
        balls = []
        if fingers:
            low, high = np.percentile(own, [4.0, 96.0], axis=0)
            middle, thick = (low + high) / 2.0, min((high - low)[[0, 2]]) / 2.0
            if name.endswith("Distal"):  # the last ball of a finger ends where the finger does
                middle[1] = own[:, 1].max() - thick
            balls.append((middle, thick))
        else:  # a palm is flat: a ball in each quarter of it
            across = 0 if np.ptp(own[:, 0]) > np.ptp(own[:, 2]) else 2
            split = np.median(own[:, [across, 1]], axis=0)
            for quarter in range(4):
                there = own[((own[:, [across, 1]] > split) == [quarter & 1, quarter >> 1]).all(1)]
                low, high = np.percentile(there, [4.0, 96.0], axis=0)
                balls.append(((low + high) / 2.0, (high - low)[2 - across] / 2.0))
        out += [[name, *(round(float(x), 4) for x in ball), round(float(thick), 4)] for ball, thick in balls]
    return out
