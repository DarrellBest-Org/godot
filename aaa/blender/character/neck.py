"""Ends a head's neck on another body: on a ring of points around that body's neck, in the body's own skin colour.

A body that already has a neck keeps it up to the ring, and the head goes above. ``--neck`` of build_head.py takes a
JSON file, in metres and in any axes (the head bone's, for a head that hangs from it):

    head       where the head goes: "eyes" (the point between the eyeballs' centres), the directions "right" (+X in
               glTF, towards the wearer's left hand), "up" and "front", and "size" (1 is the face kit's own)
    neck_up    the direction the neck runs in at the ring, upwards
    ring       at least 8 points around the neck in one plane across neck_up, in order, where the body stops
    below      as many points a little further down: the slope there is continued upwards
    skin       optional, for each point whether the body shows skin there. Where it does not (a collar), the neck stays
               inside instead of ending on the ring
    normals    optional, the direction the body's skin faces at each point of the ring, as the game shades it. Otherwise
               it is worked out from ring and below
    roughness  optional, of the body's skin (0 mirror to 1 matte; 0.86 unless given)
    shine      optional, how strongly the body's skin reflects lights against this head's (1 the same, 0 not at all):
               the other body is often drawn by another shader
    detail     optional, 0 to 1: how much of its own detail (pores, spots, oil) the body's skin has. The neck keeps
               its own the nearer to the ring for it
    shoulders  optional, what long hair falls on: "points" on the skin and clothes below the ring, a few a square
               centimetre, and the "normals" there
    colours    linear albedo of the body's skin, one for each point or a single one
    paint      optional, how the body's skin is painted (body_skin.recipe): the neck then carries the same pattern
               on over the ring, instead of running into one plain colour

The neck above the ring is bent onto it within a few centimetres and goes on for a little below it, inside the body.
"""

from __future__ import annotations

import json
from dataclasses import dataclass
from pathlib import Path

import body_skin
import ict_face
import numpy as np
from scipy import ndimage
from skin_maps import smooth

REACH = (6.5, 7.5)  # cm above the ring over which the neck takes the body's shape, in front and behind
COLOUR_REACH = 5.0  # and its colour
SHEEN_REACH = 4.0  # and its sheen: clothed bodies are painted without pores or oil
MOTTLE = (3.0, 1.0)  # this far (cm) over the ring the skin's own mottling fades, by this share
ROUGH = 0.86  # how rough bodies are, for one that does not say
TONE = 0.35  # share of the way to that colour the whole head goes: a face and its neck are one skin
STILL_REACH = 3.0  # and over which expressions fade: the body below does not move with them
UNDER = 0.8  # how far the neck goes on inside the body
INSET = 0.7  # how far inside it is there: bodies are uneven, and it must not come out through them
GAP = 0.5  # between the neck and clothes
COLUMN = (1.0, 4.5)  # this far (cm) outside the neck's own outline is chin or shoulder, and stays where it is
TURNS = 128


@dataclass(frozen=True)
class _Outline:
    """A closed line around the neck's axis: its distance from the axis by angle."""

    radius: np.ndarray

    def __call__(self, angle: np.ndarray) -> np.ndarray:
        at = np.linspace(-np.pi, np.pi, len(self.radius), endpoint=False)
        return np.interp(angle, at, self.radius, period=2.0 * np.pi)


def _around(angle: np.ndarray, values: np.ndarray) -> np.ndarray:
    """``values`` at evenly spaced angles, from scattered ones."""
    order = np.argsort(angle)
    even = np.linspace(-np.pi, np.pi, TURNS, endpoint=False)
    return np.interp(even, angle[order], values[order], period=2.0 * np.pi)


class Neck:
    """A ring in the kit space (cm) of one head."""

    def __init__(self, file: Path, head: ict_face.Head) -> None:
        values = json.loads(file.read_text(encoding="utf-8"))
        missing = {"head", "neck_up", "ring", "below", "colours"} - set(values)
        if missing:
            raise ValueError(f"{file}: missing {', '.join(sorted(missing))}")
        place = values["head"]
        axes = np.array([place[name] for name in ("right", "up", "front")], float)
        if np.abs(axes @ axes.T - np.eye(3)).max() > 0.01 or np.linalg.det(axes) < 0.0:
            raise ValueError(f"{file}: right, up and front must be unit vectors square to each other, right-handed")
        eyes = np.mean([centre for centre, _ in ict_face.eyeballs(head)], axis=0)
        scale = 0.01 * float(place.get("size", 1.0))
        # Columns of the node that holds the head (it is in metres), and where it goes.
        self.mount = np.column_stack([axes.T * scale * 100.0, np.array(place["eyes"]) - axes.T @ eyes * scale])

        def to_kit(points: list[list[float]]) -> np.ndarray:
            return (np.array(points, float) - place["eyes"]) @ axes.T / scale + eyes

        self.given = np.array(values["ring"], float)
        ring, below = to_kit(values["ring"]), to_kit(values["below"])
        if len(ring) < 8 or ring.shape != below.shape:
            raise ValueError(f"{file}: ring and below must be the same number of points, 8 or more")
        self.rough = float(values.get("roughness", ROUGH))
        self.shine = float(values.get("shine", 1.0))
        if not 0.0 <= self.shine <= 1.0:
            raise ValueError(f"{file}: shine must be 0 to 1")
        self._plain = 1.0 - 0.7 * float(np.clip(values.get("detail", 0.0), 0.0, 1.0))
        self._paint = values.get("paint")
        self._facing = None
        if "normals" in values:
            facing = np.array(values["normals"], float) @ axes.T
            if facing.shape != ring.shape:
                raise ValueError(f"{file}: normals must be one for each point of the ring")
        skin = np.array(values.get("skin", [True] * len(ring)), bool)
        up = axes @ np.array(values["neck_up"], float)
        self.up = up / np.linalg.norm(up)
        front = np.array([0.0, 0.0, 1.0]) - self.up * self.up[2]
        self.front = front / np.linalg.norm(front)
        self.side = np.cross(self.up, self.front)
        self.middle = (ring.max(0) + ring.min(0)) / 2.0
        _, angle, radius = self.place(ring)
        height, low_angle, low = self.place(below)
        drop = -float(height.mean())
        if drop <= 0.05:
            raise ValueError(f"{file}: below must lie under ring")
        self._skin = _Outline(_around(angle, skin.astype(float)))
        self._ring = _Outline(_around(angle, radius))
        if "normals" in values:
            out, along = self._directions(angle)
            parts = (facing * out).sum(1), (facing * along).sum(1), facing @ self.up
            self._facing = [_Outline(_around(angle, part)) for part in parts]
        self.shoulders = None
        if "shoulders" in values:
            on, off = (np.array(values["shoulders"][name], float) for name in ("points", "normals"))
            if on.ndim != 2 or on.shape != off.shape or on.shape[1] != 3 or len(on) < 8:
                raise ValueError(f"{file}: shoulders need as many normals as points, 8 or more")
            self.shoulders = to_kit(on), off @ axes.T
        slope = np.clip((self._ring.radius - _around(low_angle, low)) / drop, -0.8, 0.8)
        self._slope = _Outline(ndimage.gaussian_filter1d(slope, TURNS / 40.0, mode="wrap"))
        colours = np.broadcast_to(np.maximum(np.array(values["colours"], float).reshape(-1, 3), 0.002), (len(ring), 3))
        self._colours = [_Outline(_around(angle, colours[:, i])) for i in range(3)]

    def place(self, points: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Height over the ring, angle around the neck (0 in front) and distance from its axis."""
        off = points - self.middle
        side, front = off @ self.side, off @ self.front
        return off @ self.up, np.arctan2(side, front), np.hypot(side, front)

    def _directions(self, angle: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """Away from the neck's axis, and around it."""
        sin, cos = np.sin(angle)[:, None], np.cos(angle)[:, None]
        return self.side * sin + self.front * cos, self.side * cos - self.front * sin

    def _section(self, vertices: np.ndarray, triangles: np.ndarray, height: float) -> np.ndarray:
        """Outline of the skin at a height over the ring."""
        up = self.place(vertices)[0] - height
        edges = np.unique(np.sort(np.concatenate([triangles[:, [0, 1]], triangles[:, [1, 2]]]), axis=1), axis=0)
        a, b = edges[(up[edges[:, 0]] < 0.0) != (up[edges[:, 1]] < 0.0)].T
        share = (up[a] / (up[a] - up[b]))[:, None]
        _, angle, radius = self.place(vertices[a] * (1.0 - share) + vertices[b] * share)
        if len(angle) < 16 or np.diff(np.sort(angle), append=np.sort(angle)[0] + 2.0 * np.pi).max() > 0.8:
            raise ValueError("the ring does not go around this head's neck: is it in the right place?")
        return _around(angle, radius)

    def fit(self, head: ict_face.Head, triangles: np.ndarray) -> None:
        """Bends the neck so that it runs into the ring with the slope the body has there."""
        skin = slice(0, ict_face.SKIN_VERTICES)
        vertices = head.vertices[skin]
        height, angle, radius = self.place(vertices)
        here = self._section(vertices, triangles, 0.0)
        share = np.clip(self._skin.radius, 0.0, 1.0)
        inside = np.minimum(here, self._ring.radius - GAP)
        goal = _Outline(inside + (self._ring.radius - inside) * share)
        slope = _Outline(self._slope.radius * share)
        # A neck widens to the shoulders sooner than this one may: it takes the body's outline, not a shift to it. The
        # chin leaves less room for that than the nape.
        reach = REACH[0] + (REACH[1] - REACH[0]) * (0.5 - 0.5 * np.cos(angle))
        runs_on = goal(angle) + slope(angle) * reach / 4.0 * (1.0 - np.exp(-4.0 * np.maximum(height, 0.0) / reach))
        chin = smooth(1.9, 1.3, np.abs(angle))  # only in front does something stand out that must stay
        column = 1.0 - chin * smooth(COLUMN[0], COLUMN[1], radius - runs_on) + smooth(0.8, 0.0, height)
        moved = radius + (runs_on - radius) * smooth(reach, 0.0, height) * np.minimum(column, 1.0)
        self._goal, self._runs = goal, slope
        moved = np.where(height > 0.0, moved, radius)
        out = (vertices - self.middle - self.up * height[:, None]) / np.maximum(radius, 1e-6)[:, None]
        head.vertices[skin] = self.settle(vertices + out * (moved - radius)[:, None], 0.0)

    def settle(self, points: np.ndarray, inset: float = INSET) -> np.ndarray:
        """Puts the points at the ring's height on it, and those under it ``inset`` inside the body. ``fit`` comes
        first."""
        height, angle, radius = self.place(points)
        goal = self._goal(angle) + self._runs(angle) * height - inset * np.clip(-height / UNDER, 0.0, 1.0)
        out = (points - self.middle - self.up * height[:, None]) / np.maximum(radius, 1e-6)[:, None]
        mine = (height < 1e-3) & (height > -4.0)  # the rest is cut away
        return np.where(mine[:, None], points + out * (goal - radius)[:, None], points)

    def normals(self, points: np.ndarray, own: np.ndarray) -> np.ndarray:
        """``own``, the head's normals, running into those of the body at the ring: the light must not show the edge."""
        height, angle, radius = self.place(points)
        step = 0.05
        bend = (self._goal(angle + step) - self._goal(angle - step)) / (2.0 * step * np.maximum(radius, 1e-6))
        out, along = self._directions(angle)
        body = out - along * bend[:, None] - self.up * self._runs(angle)[:, None]
        if self._facing is not None:
            outward, onward, upward = (part(angle)[:, None] for part in self._facing)
            body = out * outward + along * onward + self.up * upward
        body /= np.linalg.norm(body, axis=1, keepdims=True)
        mixed = own + (body - own) * smooth(1.5, 0.0, height)[:, None]
        return mixed / np.linalg.norm(mixed, axis=1, keepdims=True)

    def follow(self, points: np.ndarray) -> np.ndarray:
        """Share of the neck's own movement (against the head) that each point goes along with: 1 at the ring, 0 on the
        chin and the back of the head."""
        height, angle, radius = self.place(points)
        reach = 4.0 - 1.2 * np.cos(angle)  # the chin is lower than the hairline
        return smooth(reach, 0.0, height) * smooth(COLUMN[1], COLUMN[0], radius - self._ring(angle))

    def still(self, points: np.ndarray) -> np.ndarray:
        """Share of an expression that each point keeps."""
        return smooth(0.0, STILL_REACH, self.place(points)[0])

    def colour(self, albedo: np.ndarray, position: np.ndarray, own: list[_Outline]) -> np.ndarray:
        """The albedo (sRGB, 8 bits) with the neck running into the body's skin colour. ``own`` is the head's colour
        just over the ring, from ``colour_at_ring``."""
        height, angle, _ = self.place(position)
        near, much, skin = self._carried(position)
        share = TONE + (1.0 - TONE) * smooth(COLOUR_REACH, 0.3, height)
        out = np.empty_like(albedo)
        for i, (goal, mine) in enumerate(zip(self._colours, own, strict=True)):
            # High up the angle around the neck means nothing: there it is the change of tone as a whole.
            whole = np.log(goal.radius.mean() / mine.radius.mean())
            local = np.log(goal(angle) / mine(angle))
            gain = np.exp((whole + (local - whole) * smooth(COLOUR_REACH, 0.3, height)) * share)
            value = albedo[..., i] * gain ** (1.0 / 2.2)
            plain = 255.0 * goal(angle) ** (1.0 / 2.2)
            if skin is None:
                value += MOTTLE[1] * smooth(MOTTLE[0] * self._plain, 0.0, height) * (plain - value)
            else:
                value[near] += much * (255.0 * np.exp(np.minimum(skin.colour[:, i], 0.0) / 2.2) - value[near])
            out[..., i] = np.clip(np.round(value), 0, 255)
        return out

    def sheen(self, surface: np.ndarray, normal: np.ndarray, position: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        """The surface and normal maps (8 bits) with the neck running into skin as plain as the body's. If the file
        says how that is painted it has pores and furrows, and the neck keeps its own up to there."""
        near, much, skin = self._carried(position)
        if skin is not None:
            surface = surface.astype(np.float32)
            body = 255.0 * np.clip(np.stack([skin.rough, skin.oil, skin.cavity], 1), 0.0, 1.0)
            surface[near] += much[:, None] * (body - surface[near])
            return np.round(surface).astype(np.uint8), normal
        share = smooth(SHEEN_REACH * self._plain, 0.2, self.place(position)[0])[..., None]
        plain = ((surface, np.array([self.rough, 0.0, 1.0]) * 255.0), (normal, np.array([127.5, 127.5, 255.0])))
        surface, normal = (np.round(own + share * (goal - own)).astype(np.uint8) for own, goal in plain)
        return surface, normal

    def _carried(self, position: np.ndarray) -> tuple[np.ndarray, np.ndarray, body_skin.Skin | None]:
        """Where the neck has some of the body's own skin, how much of it, and that skin: the pattern goes on over the
        ring, and fades into the head's own where nothing tells one from the other."""
        height = self.place(position)[0]
        near = (height < body_skin.CARRIED) & (height > -2.0)
        much = smooth(body_skin.CARRIED, 0.5, height[near])
        if self._paint is None or not near.any():
            return near, much, None
        there = 0.01 * position[near] @ self.mount[:, :3].T + self.mount[:, 3]
        return near, much, body_skin.carried_on(self._paint, there)

    def dull(self, points: np.ndarray) -> np.ndarray:
        """Share of its shine that the skin at these points loses, to reflect lights like the body."""
        return (1.0 - self.shine) * smooth(SHEEN_REACH, 0.2, self.place(points)[0])

    def colour_at_ring(self, atlases: list[tuple[np.ndarray, np.ndarray, np.ndarray]]) -> list[_Outline]:
        """The head's own linear colour just over the ring, by angle, from each atlas's albedo, positions and mask."""
        texels, sums = np.zeros(TURNS), np.zeros((TURNS, 3))
        for albedo, position, covered in atlases:
            height, angle, radius = self.place(position)
            band = covered & (np.abs(height - 0.6) < 0.8) & (radius < self._ring.radius.max() + 2.0)
            part = ((angle[band] / (2.0 * np.pi) + 0.5) * TURNS).astype(int) % TURNS
            linear = (albedo[band] / 255.0) ** 2.2
            texels += np.bincount(part, minlength=TURNS)
            sums += np.stack([np.bincount(part, linear[:, i], TURNS) for i in range(3)], -1)
        # An angle without a texel takes its neighbours' colour.
        texels = ndimage.gaussian_filter1d(texels + 1e-6, 4.0, mode="wrap")
        sums = ndimage.gaussian_filter1d(sums + 1e-6 * sums.sum(0) / max(sums.sum(), 1e-6), 4.0, axis=0, mode="wrap")
        return [_Outline(np.maximum(sums[:, i] / texels, 0.002)) for i in range(3)]

    def keeps(self, points: np.ndarray) -> np.ndarray:
        """Whether something at these points (roots of hair) stays on the head."""
        return self.place(points)[0] > 0.1

    def end(self) -> np.ndarray:
        """A point on the plane, across ``up``, that the head ends at."""
        return self.middle - self.up * UNDER
