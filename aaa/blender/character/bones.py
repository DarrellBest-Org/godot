"""What the kit's identities hardly vary and real faces do: the bone over the eyes, which puts them in shadow, how lean
the cheeks are, how full the lips, and how much one half of a face differs from the other. Kit space, centimetres."""

from __future__ import annotations

import ict_face
import numpy as np
from person import Person
from skin_maps import Noise, near, smooth

CREASE = 0.40  # how far (cm) over the rim of the upper lid its skin folds in
UNEVEN = 0.13  # how far (cm) one side of a face stands off the mirror image of the other, about


def shape(head: ict_face.Head, who: Person) -> None:
    """Gives the head this person's bones and fat."""
    sink_eyes(head, 0.28 * who.brow_ridge)
    set_brow(head, who)
    p, marks = head.vertices[: ict_face.SKIN_VERTICES], head.landmarks
    p = p + fold_lids(p, marks)
    clear = _clear_of_lids(p, marks)
    # Eyes and teeth are not moved, so the skin next to them is not either.
    move = (lean(p, marks, who.lean) + (1.0 - who.symmetry) * uneven(p, marks, who.seed)) * clear
    p = p + move + lips(p, marks, who.lips)
    if who.sex:
        p = p + by_sex(p, marks, who.sex) * clear
    head.vertices[: ict_face.SKIN_VERTICES] = p + set_mouth(p, marks)


def sink_eyes(head: ict_face.Head, deep: float) -> None:
    """Moves the eyes with lids and lashes back by ``deep`` cm: under a strong brow they lie in its shade."""
    p, move = head.vertices, np.zeros(len(head.vertices))
    for centre, radius in ict_face.eyeballs(head):
        aside = np.linalg.norm((p - centre)[:, :2], axis=1)
        # The whole eyeball keeps its shape; the skin around it follows less and less.
        move = np.maximum(move, smooth(3.1, 1.75, aside) * (p[:, 2] > centre[2] - 1.5 * radius))
    head.vertices = p - deep * move[:, None] * [0.0, 0.0, 1.0]


def set_mouth(p: np.ndarray, m: np.ndarray) -> np.ndarray:
    """The move that gives a mouth its corners, a line that is not straight, and the hollow under the lower lip."""
    seam, half = m[60:68].mean(0), 0.5 * np.ptp(m[[48, 54], 0])
    aside, up = np.abs(p[:, 0] - seam[0]) / half, p[:, 1] - seam[1]
    front = smooth(-2.5, -1.2, p[:, 2] - seam[2])
    move = np.zeros_like(p)
    line = np.interp(aside, [0.0, 0.25, 0.55, 0.8, 1.0, 1.3], [-0.03, 0.0, 0.04, 0.0, -0.02, 0.0])
    move[:, 1] = line * np.exp(-((up / 0.55) ** 2)) * front
    lips_meet = m[[61, 62, 63, 65, 66, 67], 1].mean()
    for side, corner in ((-1.0, m[48]), (1.0, m[54])):
        # At rest the corners lie just under the middle of the mouth, both alike: else it smirks. Lower, it sulks.
        level = 0.85 * (lips_meet - 0.05 - corner[1])
        move += near(p, corner[None], 1.0)[:, None] * [0.0, level, 0.0]
        move += near(p, (corner + np.array([side * 0.20, -0.05, -0.1]))[None], 0.55)[:, None] * [0.0, 0.0, -0.16]
        move += near(p, (corner + np.array([side * 0.40, 0.10, -0.2]))[None], 1.0)[:, None] * [side * 0.02, 0.0, 0.04]
        move += near(p, (corner + np.array([side * 0.15, -0.75, -0.1]))[None], 0.7)[:, None] * [0.0, 0.0, -0.09]
    under = m[57] + np.array([[-0.7, -0.5, 0.0], [0.0, -0.55, 0.0], [0.7, -0.5, 0.0]])
    return move + near(p, under, 0.8)[:, None] * [0.0, 0.0, -0.13]


def lean(p: np.ndarray, m: np.ndarray, amount: float) -> np.ndarray:
    """The move of points ``p`` for cheeks this lean."""
    move = np.zeros_like(p)
    for side, eye, wing, corner, ear, jaw in (
        (-1.0, m[36:42].mean(0), m[31], m[48], m[1], m[4]),
        (1.0, m[42:48].mean(0), m[35], m[54], m[15], m[12]),
    ):
        hollow = 0.55 * corner + 0.45 * ear + [0.0, 0.3, 0.0]
        move += near(p, hollow[None], 3.7)[:, None] * [-side * 0.42, 0.0, -0.26]
        bone = 0.5 * eye + 0.5 * ear + [side * 0.2, -1.4, 0.4]
        move += near(p, bone[None], 1.9)[:, None] * [side * 0.16, 0.05, 0.16]
        move += near(p, (jaw + np.array([0.0, 0.4, 0.0]))[None], 2.0)[:, None] * [side * 0.18, 0.0, 0.0]
        beside = 0.5 * wing + 0.5 * corner + [side * 0.55, 0.0, -0.2]
        move += near(p, beside[None], 0.9)[:, None] * [0.0, 0.0, -0.18]  # the start of the smile line
    return amount * move


def by_sex(p: np.ndarray, m: np.ndarray, sex: str) -> np.ndarray:
    """What the measures of ``sexes`` do not say: women have a rounder forehead, fuller cheeks, arched brows and a chin
    that narrows; men a flatter forehead, a square chin and corners at the jaw."""
    chin, move = m[8], np.zeros_like(p)
    man = sex == "male"
    high = m[19:25].mean(0) + np.array([0.0, 2.4, -0.6])
    move += near(p, high[None], 4.6)[:, None] * [0.0, 0.0, -0.10 if man else 0.16]
    for side, beside, corner, eye, brow in (
        (-1.0, m[7], m[4], m[36:42].mean(0), m[18]),
        (1.0, m[9], m[12], m[42:48].mean(0), m[25]),
    ):
        square = beside + np.array([side * 0.55, 0.45, 0.0])
        move += near(p, square[None], 1.7)[:, None] * (
            [side * 0.20, -0.06, 0.08] if man else [-side * 0.20, 0.03, -0.04]
        )
        move += near(p, corner[None], 2.4)[:, None] * ([side * 0.16, -0.05, 0.0] if man else [-side * 0.12, 0.04, 0.0])
        cheek = eye + np.array([side * 1.1, -2.1, 0.6])
        move += near(p, cheek[None], 2.3)[:, None] * ([0.0, 0.0, -0.04] if man else [side * 0.04, 0.05, 0.16])
        if not man:
            move += near(p, (brow + np.array([-side * 0.3, 0.1, 0.0]))[None], 1.5)[:, None] * [0.0, 0.16, 0.05]
    return move + near(p, (chin + np.array([0.0, 0.5, 0.2]))[None], 1.3)[:, None] * [0.0, 0.0, 0.10 if man else 0.03]


def lid_crease(p: np.ndarray, m: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """How far (cm) points lie above the crease of the upper lid, and how deep it is there, 0 to 1."""
    above = np.full(p.shape[:-1], 9.0, np.float32)
    depth = np.zeros(p.shape[:-1], np.float32)
    for rim in (m[36:40], m[42:46]):
        width = rim[3, 0] - rim[0, 0]
        t = (p[..., 0] - rim[0, 0]) / width
        # A parabola over the four marks of the rim, a little wider than the eye.
        arc = np.polyval(np.polyfit((rim[:, 0] - rim[0, 0]) / width, rim[:, 1], 2), np.clip(t, -0.15, 1.15))
        here = smooth(-0.12, 0.15, t) * smooth(1.12, 0.85, t) * smooth(-3.0, -1.5, p[..., 2] - rim[:, 2].mean())
        line = arc + CREASE * (0.45 + 0.55 * np.clip(4.0 * t * (1.0 - t), 0.0, 1.0))
        mine = here > depth
        above = np.where(mine, p[..., 1] - line, above)
        depth = np.where(mine, here, depth)
    return above, depth


def fold_lids(p: np.ndarray, m: np.ndarray) -> np.ndarray:
    """The move that folds the skin in over the upper lid: the kit's lids are smooth cushions up to the brow."""
    above, depth = lid_crease(p, m)
    into = -0.10 * np.exp(-((above / 0.13) ** 2))
    fold = np.exp(-(((above - 0.27) / 0.20) ** 2))
    return depth[..., None] * np.stack([0.0 * into, -0.09 * fold, into + 0.07 * fold], -1)


def uneven(p: np.ndarray, m: np.ndarray, seed: int) -> np.ndarray:
    """No face is its own mirror image: slow noise that differs from side to side, fading out at the neck."""
    noise = Noise(seed + 81)
    move = np.stack([noise(p, 0.16, 11.0 * i) for i in range(3)], -1)
    # A mouth shows the least of it: there it would be a twisted lip.
    calm = 1.0 - 0.7 * near(p, m[48:60].mean(0)[None], 3.2)
    return UNEVEN * move * (calm * smooth(m[8, 1] - 2.0, m[8, 1] + 1.0, p[:, 1]))[:, None]


def lips(p: np.ndarray, m: np.ndarray, full: float) -> np.ndarray:
    """The move that makes lips thinner (``full`` under 0.5) or fuller, about the line where they meet."""
    seam = m[60:68].mean(0)
    up = p[:, 1] - seam[1]
    here = (1.0 - smooth(0.7, 1.9, np.abs(up))) * (1.0 - smooth(2.6, 4.0, np.abs(p[:, 0] - seam[0])))
    here *= smooth(-2.5, -1.2, p[:, 2] - seam[2])
    out = np.zeros_like(p)
    out[:, 1] = 1.4 * (full - 0.5) * here * up
    out[:, 2] = 0.45 * (full - 0.5) * here * np.exp(-((up / 0.6) ** 2))
    return out


def _clear_of_lids(p: np.ndarray, m: np.ndarray) -> np.ndarray:
    """0 on the rims of the lids, which must keep fitting the eyeballs, to 1."""
    rims = np.concatenate([m[36:42], m[42:48]])
    away = np.min(np.linalg.norm(p[:, None] - rims[None], axis=-1), axis=1)
    return np.clip((away - 0.15) / 0.5, 0.0, 1.0)[:, None]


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
    head.vertices[face] = p + who.brow_ridge * move * _clear_of_lids(p, m)
