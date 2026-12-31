"""Makeup: what is put on a face over its skin. An even base, a little colour on the cheeks, shaded lids, a line along
the lashes, filled brows and lipstick, all as strong as ``makeup`` of the person; groom.py puts the mascara on."""

from __future__ import annotations

import groom
import numpy as np
import person_skin
from person import Person
from scipy.ndimage import gaussian_filter
from skin_maps import Atlas, Regions, _texel_size, near, polyline, smooth

BASE = 1.2  # cm over which a base evens out the skin's colour
SHADE = np.array([0.30, 0.19, 0.14])  # linear: a matte brown, for lids and brows, and over it for the line
LINER = np.array([0.012, 0.009, 0.008])


def _over(skin: np.ndarray, colour: np.ndarray, share: np.ndarray) -> np.ndarray:
    return skin * (1.0 - share[..., None]) + colour * share[..., None]


def put_on(maps: dict[str, np.ndarray], atlas: Atlas, regions: Regions, who: Person) -> None:
    """Changes the colour and the shine of these maps of the skin."""
    if not who.makeup:
        return
    p, m, much = atlas.position, regions.marks, who.makeup
    at = person_skin.places(p, regions, person_skin.QuickNoise(who.seed))
    colour = (maps["albedo"] / 255.0) ** 2.2
    bare = 1.0 - np.maximum(at.lips, at.beard * who.beard)
    covered = atlas.covered.astype(np.float32)
    wide = BASE / float(np.median(_texel_size(p)[0][atlas.covered > 0]))
    whole = np.maximum(gaussian_filter(covered, wide), 1e-3)
    even = np.stack([gaussian_filter(colour[..., i] * covered, wide) / whole for i in range(3)], -1)
    face = smooth(m[8, 1] - 2.5, m[8, 1] + 0.5, p[..., 1]) * smooth(-6.0, -2.0, p[..., 2] - m[30, 2] + 4.0)
    colour = _over(colour, even, 0.3 * much * face * bare)

    # Concealer: what is darker and redder under the eyes than the cheek below it goes most of the way to that.
    cheek = np.median(colour[(at.cheeks > 0.6) & (atlas.covered > 0)], 0)
    tired = np.clip(at.under_eyes + 0.6 * at.lids, 0.0, 1.0)
    colour = _over(colour, np.maximum(colour, 0.5 * colour + 0.5 * cheek), 0.9 * min(1.5 * much, 1.0) * tired * bare)
    for side, wing, ear in ((-1.0, m[31], m[1]), (1.0, m[35], m[15])):
        apple = polyline(
            np.stack([wing + np.array([side * 2.3, 0.9, -0.6]), 0.45 * wing + 0.55 * ear + np.array([0.0, 1.2, 0.0])]),
            12,
        )
        colour *= 1.0 - (0.45 * much * near(p, apple, 1.7) ** 1.5 * bare)[..., None] * np.array([0.05, 0.36, 0.34])
        hollow = polyline(
            np.stack([0.55 * m[48 if side < 0 else 54] + 0.45 * ear, ear + np.array([0.0, -0.6, 0.0])]), 12
        )
        colour *= 1.0 - (0.30 * much * near(p, hollow, 1.6) * bare)[..., None] * np.array([0.45, 0.60, 0.65])

    for upper, lower in (((36, 37, 38, 39), (39, 40, 41, 36)), ((42, 43, 44, 45), (45, 46, 47, 42))):
        eye = np.linalg.norm(p - m[list(upper + lower)].mean(0), axis=-1) < 3.5
        whole_face, p = p, p[eye]
        top, under = polyline(m[list(upper)], 60), polyline(m[list(lower)], 60)
        outer = top[0] if upper[0] == 36 else top[-1]
        above = top + np.array([0.0, 0.28, 0.0])
        out = smooth(1.6, 0.2, np.linalg.norm(p - outer, axis=-1))
        shade = np.clip(near(p, above, 0.55) * (0.45 + 0.55 * out), 0.0, 1.0)
        lid = _over(colour[eye], SHADE * colour[eye] / 0.35, 0.5 * much * shade)
        flick = polyline(np.stack([outer, outer + np.array([np.sign(outer[0] - m[27, 0]) * 0.32, 0.12, -0.12])]), 16)
        line = np.maximum(near(p, top, 0.075), 0.7 * near(p, flick, 0.06))
        line = np.maximum(line, 0.2 * near(p, under, 0.07))
        colour[eye] = _over(lid, LINER, np.clip(1.15 * much * line, 0.0, 0.8))
        p = whole_face

    lines = groom.brow_lines(regions, who)
    brow = np.clip(groom._brow_growth(p.reshape(-1, 3), lines, who), 0.0, 1.0).reshape(p.shape[:-1])
    light = float(np.clip(np.array(who.hair_colour)[0], 0.02, 0.12))  # a pencil's brown, lighter for light hair
    colour = _over(colour, light * np.array([1.0, 0.62, 0.42]), 0.4 * much * brow)

    lips = smooth(0.35, 0.75, at.lips)
    colour = _over(colour, np.array(who.lipstick) * (0.8 + 0.2 * colour[..., :1] / 0.3), 0.8 * much * lips)
    maps["albedo"] = np.round(np.clip(colour, 0.0, 1.0) ** (1.0 / 2.2) * 255.0).astype(np.uint8)
    surface = maps["surface"].astype(np.float32)
    surface[..., 0] *= 1.0 - 0.25 * much * lips
    surface[..., 1] += (150.0 - surface[..., 1]) * 0.5 * much * lips
    maps["surface"] = np.round(np.clip(surface, 0.0, 255.0)).astype(np.uint8)
