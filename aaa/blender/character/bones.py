"""The bone over the eyes, which the kit's identities hardly vary: a heavy one is what puts the eyes in shadow."""

from __future__ import annotations

import ict_face
import numpy as np
from person import Person
from skin_maps import near


def set_brow(head: ict_face.Head, who: Person) -> None:
    """Moves the skin over the eyes out and down by ``who.brow_ridge``; the lids and all that no skin hangs on stay."""
    face = np.unique([i for polygon in head.faces[slice(*ict_face.FACE)] for i in polygon])
    p, m = head.vertices[face], head.landmarks
    move = np.zeros_like(p)
    for side, brow, eye in ((-1.0, m[17:22], m[36:42]), (1.0, m[22:27], m[42:48])):
        order = brow[np.argsort(np.abs(brow[:, 0] - m[27, 0]))]
        inner_part = order[0], order[3]  # it runs out towards the temple
        ridge = 0.5 * (brow[1:4].mean(0) + brow.mean(0)) + [0.0, -0.35, 0.0]
        bone = np.linspace(*inner_part, 24) + np.array([0.0, -0.25, 0.0])
        move += near(p, bone, 1.35)[:, None] * [0.0, -0.32, 0.30]
        move += near(p, ridge[None], 1.5)[:, None] * [side * 0.04, -0.14, 0.12]
        # The hollow between the nose and the inner corner of the eye.
        inner = eye[np.abs(eye[:, 0] - m[27, 0]).argmin()]
        move += near(p, inner[None] + [-side * 0.25, 0.75, 0.0], 0.8)[:, None] * [0.0, 0.0, -0.16]
    rims = np.concatenate([m[36:42], m[42:48]])
    away = np.min(np.linalg.norm(p[:, None] - rims[None], axis=-1), axis=1)
    still = np.clip((away - 0.15) / 0.5, 0.0, 1.0)
    head.vertices[face] = p + who.brow_ridge * move * still[:, None]
