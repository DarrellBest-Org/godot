"""What years do to the shape of a head: skin slides down, fat leaves the temples and cheeks, lips lose their red.

A smooth push on every point near a place, sized in centimetres at 80 years. The wrinkles themselves are too fine for
the mesh: ``folds.rest`` puts them in the maps.
"""

from __future__ import annotations

import folds
import ict_face
import numpy as np
from person import Person
from skin_maps import near, polyline, smooth

# Parts that no skin hangs on: bone, and eyeballs that the lids must keep fitting.
STILL = (ict_face.SOCKETS, ict_face.GUMS, ict_face.TEETH)


def years(who: Person) -> float:
    """How far the face has aged: 0 until 28, 1 at 80. Dark skin is hurt less by the sun and shows it later."""
    return max(who.age - 28.0 - 6.0 * who.melanin, 0.0) / 52.0


def age(head: ict_face.Head, who: Person) -> None:
    """Moves the head's vertices to ``who.age``. Kit heads are young adults."""
    share = years(who) ** 1.2
    if share > 0.0:
        moving = np.ones(len(head.vertices), bool)
        for part in STILL:
            moving[np.unique([i for polygon in head.faces[slice(*part)] for i in polygon])] = False
        for start, end in ict_face.EYE_VERTICES:
            moving[start:end] = False
        head.vertices[moving] += share * pushes(head.vertices[moving], head.landmarks)


def pushes(p: np.ndarray, m: np.ndarray) -> np.ndarray:
    """The move of points ``p`` at 80 years, on a head with landmarks ``m``."""
    out = np.zeros_like(p)

    def push(at: np.ndarray, off: tuple[float, float, float], radius: float, way: tuple[float, float, float]) -> None:
        """Moves what lies within ``radius`` of ``at`` + ``off``; x points away from the middle of the face."""
        out[:] += near(p, at + mirror * off, radius)[:, None] * mirror * way

    smiles = folds.smile_lines(m)
    for side, smile, eye, wing, corner, jaw, tail, ear in (
        (-1.0, smiles[0], m[36:42].mean(0), m[31], m[48], m[5], m[17], m[1]),
        (1.0, smiles[1], m[42:48].mean(0), m[35], m[54], m[11], m[26], m[15]),
    ):
        mirror = np.array([side, 1.0, 1.0])
        push(0.45 * corner + 0.55 * jaw, (0.6, 0.0, 0.0), 2.1, (0.38, -0.85, 0.28))  # jowl
        push(corner, (0.5, -1.5, 0.0), 1.1, (0.0, -0.10, -0.36))  # the dent in front of it
        push(wing, (2.3, -0.4, -0.8), 2.4, (0.05, -0.60, 0.26))  # cheek fat slides onto the smile line
        push(smile[::4], (0.0, 0.0, 0.0), 0.8, (0.0, 0.0, -0.34))
        push(0.5 * (corner + ear), (0.0, 0.6, 0.0), 2.6, (-0.60, 0.0, -0.18))  # hollow cheek
        push(tail, (1.1, 0.8, -1.2), 2.6, (-0.55, 0.0, -0.12))  # hollow temple
        push(ear, (0.9, -2.6, -1.0), 2.0, (0.0, -0.35, 0.0))  # ear lobe
        push(eye, (0.5, 1.7, 0.0), 1.5, (0.0, -0.40, 0.06))  # brow and the skin under it
        push(eye, (0.5, 0.9, 0.0), 0.9, (0.0, -0.32, 0.14))  # fold over the lid
        push(eye, (0.0, -1.15, 0.0), 0.8, (0.0, -0.12, 0.26))  # bag
        push(eye, (-0.4, -2.0, 0.0), 0.9, (0.0, 0.0, -0.22))  # groove under it
    push(m[30], (0.0, 0.0, 0.0), 1.7, (0.0, -0.22, 0.0))
    push(m[8], (0.0, -1.6, -2.8), 3.0, (0.0, -0.65, 0.0))

    # Lips thin towards the line where they meet.
    seam = m[60:68].mean(0)
    up = p[:, 1] - seam[1]
    at_lips = (1.0 - smooth(0.7, 2.0, np.abs(up))) * (1.0 - smooth(2.6, 4.0, np.abs(p[:, 0] - seam[0])))
    at_lips *= smooth(-2.5, -1.2, p[:, 2] - seam[2])
    out[:, 1] -= 0.32 * at_lips * up
    out[:, 2] -= 0.10 * at_lips

    # The rims of the lids stay on the eyeballs.
    rims = np.concatenate([polyline(m[[*range(a, a + 6), a]], 40) for a in (36, 42)])
    away = np.min(np.linalg.norm(p[:, None] - rims[None], axis=-1), axis=1)
    return out * smooth(0.12, 0.75, away)[:, None]
