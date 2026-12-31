"""The skin of a made-up person, painted from anatomy: albedo, normal and surface maps like ``skin_maps.paint`` makes
from a scan's photo.

Colour is a tone (how much melanin, along measured human skin tones) with blood, thin yellow fat and hair roots showing
through. How much each varies at each size was set against photographs: skin differs from point to point far more in
light and dark, and in yellow and blue, than one expects; too little of it is what makes a face look like wax. Every
feature is a function of the position on the head, so face and body meet without a seam.
"""

from __future__ import annotations

from dataclasses import dataclass

import bones
import folds
import numpy as np
from ageing import years
from person import Person
from skin_maps import (
    LUMINANCE,
    Atlas,
    QuickNoise,
    Regions,
    _lines,
    _normals,
    _srgb,
    _texel_size,
    near,
    polyline,
    smooth,
)

# Skin with little blood in it, sRGB, by melanin. The last is darker than anyone: spots on the darkest skin reach it.
TONES = (
    (0.0, (214, 173, 156)),
    (0.25, (189, 142, 123)),
    (0.5, (151, 107, 88)),
    (0.75, (106, 74, 59)),
    (1.0, (67, 45, 36)),
    (1.5, (30, 20, 16)),
)
BLOOD = np.array([-0.07, -0.46, -0.30])  # log of what one unit of extra blood does to pale skin
YELLOW = np.array([0.0, -0.06, -0.40])  # and of fat and carotene under it
SHADOW = np.array([-0.32, -0.26, -0.16])  # and of dark hair roots, seen blue through skin


def scatter_profile(who: Person) -> int:
    """Which of AaaSkinScatter's profiles this skin has: 0 light, 1 dark."""
    return int(who.melanin > 0.5)


def eye_white(who: Person) -> list[float]:
    """Tint (sRGB) of the white of the eye: never white, yellower with age, and browner in dark-skinned people."""
    tint = np.array([0.76, 0.725, 0.69]) - who.melanin * np.array([0.06, 0.08, 0.11])
    return (tint - years(who) * np.array([0.02, 0.04, 0.08])).round(3).tolist()


class Scatter:
    """Points strewn through space, one in every cube of ``spacing``. Where the skin cuts the ball around one, it has a
    round spot: the same one on every map that shows that place."""

    def __init__(self, seed: int, lattice: int = 48) -> None:
        rng = np.random.default_rng(seed)
        self._lattice = lattice
        self._at = rng.random((lattice,) * 3 + (3,)).astype(np.float32)
        self._values = rng.random((lattice,) * 3 + (3,)).astype(np.float32)

    def __call__(self, position: np.ndarray, spacing: float) -> tuple[np.ndarray, np.ndarray]:
        """Distance (cm) to the nearest point, right up to half the spacing, and that point's three random numbers."""
        at = (position.reshape(-1, 3) / spacing).astype(np.float32)
        cell = np.floor(at - 0.5).astype(np.int32)
        best = np.full(len(at), np.inf, np.float32)
        found = np.zeros((len(at), 3), np.int32)
        for corner in range(8):
            here = cell + np.array([corner & 1, corner >> 1 & 1, corner >> 2 & 1], np.int32)
            index = here % self._lattice
            off = here + self._at[index[:, 0], index[:, 1], index[:, 2]] - at
            away = np.einsum("ij,ij->i", off, off)
            closer = away < best
            best[closer], found[closer] = away[closer], index[closer]
        values = self._values[found[:, 0], found[:, 1], found[:, 2]]
        shape = position.shape[:-1]
        return np.sqrt(best).reshape(shape) * spacing, values.reshape(*shape, 3)


@dataclass
class Places:
    """Soft masks, 0 to 1, of the parts of a head whose skin differs."""

    lips: np.ndarray
    lip_inside: np.ndarray
    beard: np.ndarray
    nose: np.ndarray
    wings: np.ndarray
    cheeks: np.ndarray
    ears: np.ndarray
    lids: np.ndarray
    rims: np.ndarray
    under_eyes: np.ndarray
    forehead: np.ndarray
    mouth: np.ndarray
    neck: np.ndarray


def places(p: np.ndarray, regions: Regions, noise: QuickNoise) -> Places:
    m = regions.marks
    # Nothing on a face has a clean edge.
    ragged = p + 0.45 * np.stack([noise.octaves(p, 0.9, 2), noise.octaves(p + 31.0, 0.9, 2), noise(p, 0.8, 11.0)], -1)
    near_lips = p + 0.06 * np.stack([noise(p, 4.0, 3.0), noise(p, 4.0, 7.0), np.zeros(p.shape[:-1])], -1)
    eyes = regions.eyes()
    width = np.abs(m[[0, 16], 0] - m[27, 0]).mean()
    # A band over the cheekbone, not a ball: from beside the nose up towards the ear.
    cheeks = np.max(
        [
            near(ragged, polyline(wing + np.array([[s * 1.7, 0.7, -0.8], [s * 3.4, 1.2, -2.2]]), 4), 3.3)
            for s, wing in ((-1.0, m[31]), (1.0, m[35]))
        ],
        axis=0,
    )
    rims = np.concatenate([polyline(m[[*range(a, a + 6), a]], 24) for a in (36, 42)])
    up = p[..., 1] - m[[19, 24], 1].mean()
    return Places(
        lips=regions.lips(near_lips, soft=0.11),
        lip_inside=near(p, np.concatenate([polyline(m[60:65], 12), polyline(m[[64, 65, 66, 67, 60]], 12)]), 0.55),
        beard=regions.beard(p),
        nose=near(ragged, m[[30]], 2.1),
        wings=near(ragged, m[[31, 35]] + [[-0.5, 0.2, -0.3], [0.5, 0.2, -0.3]], 1.1),
        cheeks=cheeks,
        ears=smooth(0.0, 1.2, np.abs(p[..., 0] - m[27, 0]) - width - 0.1) * smooth(-5.0, -2.0, p[..., 1]),
        lids=np.max([near(p, eye[None] + [[0.0, 0.35, 0.0]], 1.7) for eye in eyes], axis=0),
        rims=near(p, rims, 0.22),
        under_eyes=np.max(
            [
                near(p, eye + np.array([[-s * 0.7, -1.0, 0.0], [s * 0.4, -1.15, -0.1]]), 1.1)
                for s, eye in zip((-1.0, 1.0), eyes, strict=True)
            ],
            axis=0,
        ),
        forehead=smooth(0.6, 1.9, up) * (1.0 - smooth(5.0, 7.5, up)) * smooth(0.0, 4.0, p[..., 2]),
        mouth=near(p, m[[48, 51, 54, 57]], 1.9),
        neck=1.0 - smooth(-2.2, -0.4, p[..., 1] - m[8, 1] + 0.35 * np.maximum(m[8, 2] - p[..., 2], 0.0)),
    )


def tone(melanin: np.ndarray) -> np.ndarray:
    """Log of linear albedo for skin of this melanin."""
    at = [stop for stop, _ in TONES]
    values = np.log((np.array([colour for _, colour in TONES]) / 255.0) ** 2.2)
    return np.stack([np.interp(melanin, at, values[:, i]) for i in range(3)], -1).astype(np.float32)


def creases(p: np.ndarray, regions: Regions, noise: QuickNoise) -> np.ndarray:
    """Fine lines that run across the pull of the muscles, 0 to 1: level on the forehead and neck, slanting down the
    cheeks, upright around the mouth."""
    m = regions.marks
    p = p + [0.0, 0.16, 0.0] * noise(p, 1.3, 33.0)[..., None]
    side = np.where(p[..., 0] < m[27, 0], -1.0, 1.0)
    x, y = np.abs(p[..., 0] - m[27, 0]), p[..., 1]
    slant = np.stack([0.80 * x + 0.60 * y, 0.22 * (0.80 * y - 0.60 * x), 0.22 * p[..., 2]], -1) + 5.7 * side[..., None]
    upright = 1.0 - smooth(1.6, 3.0, np.linalg.norm(p - m[48:60].mean(0), axis=-1))
    cheek = smooth(1.2, 2.6, x) * (1.0 - smooth(-0.4, 1.4, y - m[27, 1])) * smooth(-2.0, 0.0, y - m[8, 1])
    total = np.zeros(p.shape[:-1], np.float32)
    for share, q in (
        ((1.0 - cheek) * (1.0 - upright), p * [0.18, 1.0, 0.18]),
        (cheek * (1.0 - upright), slant),
        (upright, p * [1.0, 0.2, 0.2]),
    ):
        lines = sum(
            weight * np.exp(-((noise(q, frequency, 9.0 * i) / 0.13) ** 2))
            for i, (frequency, weight) in enumerate(((2.6, 1.0), (5.5, 0.7)))
        )
        total += share * lines
    total *= smooth(-7.5, -4.0, y - m[8, 1])  # the chest has none
    return total * np.clip(0.6 + 0.9 * noise(p, 0.8, 21.0), 0.0, 1.3)


def paint(atlas: Atlas, regions: Regions, who: Person) -> dict[str, np.ndarray]:
    """``albedo`` (sRGB), ``normal`` (OpenGL, Y up) and ``surface`` (roughness / oil / cavity) as uint8 images."""
    noise = QuickNoise(who.seed)
    p = atlas.position
    texel = _texel_size(p)
    at = places(p, regions, noise)
    skin = 1.0 - at.lips
    old = years(who)
    pale = 1.0 - who.melanin
    sun = np.clip(0.8 * at.forehead + 0.7 * at.nose + 0.5 * at.cheeks + 0.5 * at.ears, 0.0, 1.0)

    wide, mid, small = noise.octaves(p, 0.35, 2), noise.octaves(p, 1.3, 2), noise.octaves(p, 4.2, 2)
    grain, dust = noise.octaves(p, 11.0, 2), noise(p, 27.0, 3.0)
    other, patches = noise.octaves(p, 0.6, 3), noise.octaves(p, 2.2, 3)

    # Pigment, in the units of who.melanin.
    uneven = 1.0 + 0.7 * old
    melanin = who.melanin + uneven * (0.035 * wide + 0.02 * mid + 0.01 * small + 0.02 * grain + 0.03 * dust)
    melanin += 0.05 * pale * (sun - 0.3) - 0.03 * at.neck
    melanin += 0.24 * at.lids + (0.09 + 0.03 * old) * at.under_eyes
    # Dark skin is unevenly dark: more around the eyes and mouth and at the edges of the face, less on the cheeks.
    ring = np.maximum(at.lids, 0.9 * at.under_eyes)
    deep = 4.0 * who.melanin * (1.15 - who.melanin)
    melanin += deep * (0.07 * ring + 0.055 * at.mouth + 0.03 * at.forehead - 0.045 * at.cheeks - 0.02 * at.nose)
    marks, raised = _marks(p, at, who, noise, sun)
    melanin += marks * skin

    # Blood.
    patchy = 0.55 + 0.45 * smooth(-0.70, 0.70, patches + 0.5 * mid)
    flush = 0.85 * at.cheeks * patchy + 0.85 * at.nose + 0.55 * at.wings + 1.30 * at.ears + 0.12 * at.neck
    flush += 0.32 * at.mouth * patchy - 0.10 * at.forehead
    # Even a face that never flushes has a redder nose, ears and cheeks than forehead.
    blood = 0.10 + 0.25 * who.redness + (0.25 + who.redness) * flush
    blood += 0.80 * at.lids + 0.55 * at.rims + 0.45 * at.under_eyes
    # Skin is mottled from a millimetre up, where blood pools in the small vessels: photographs of cheeks have as much
    # contrast in red as in light at 1 to 3 mm.
    mottled = 0.22 * noise.octaves(p, 3.1, 2) + 0.24 * noise.octaves(p, 6.3, 2) + 0.16 * noise(p, 13.0, 7.0)
    # Broad patches stay faint: under an open sky they read as blotches.
    blood += 0.09 * other + 0.10 * mid + 0.09 * patches + (1.0 + 0.9 * who.redness) * mottled + 0.12 * grain
    blood += _spots_of_blood(p, at, who, noise)

    # The middle of the face is pink to lilac, its rim yellow.
    yellow = 0.13 * wide + 0.12 * other + 0.09 * mid - 0.08 * patches + 0.06 * small + 0.10 * grain + 0.08 * dust
    yellow += 0.12 * noise.octaves(p, 4.7, 2)
    yellow += 0.02 + 0.06 * at.lids - 0.20 * at.under_eyes - 0.20 * at.nose - 0.14 * at.cheeks * patchy + 0.15 * old

    # Relief, in millimetres.
    pores = _pores(p, at, who)
    net = _lines(atlas, 0.06, np.random.default_rng(who.seed))
    lines = creases(p, regions, noise)
    fold, valleys = folds.rest(atlas, regions, who)
    # The net of fine furrows is what breaks a highlight up.
    leather = 0.7 * noise.octaves(p, 7.0, 2) + 0.5 * noise(p, 3.4, 2.0)
    height = (
        -1.5 * pores - 0.034 * net * skin + 0.012 * grain + (0.045 + 0.03 * old) * leather + 0.05 * mid + 0.08 * other
    )
    height -= (0.018 + 0.038 * old) * lines * skin
    height += fold * skin + raised
    above, deep_there = bones.lid_crease(p, regions.marks)
    crease = deep_there * np.exp(-(((above + 0.03 * mid) / 0.035) ** 2))
    height -= 0.35 * crease
    valleys = np.maximum(valleys, 0.8 * crease)
    for side, corner in ((-1.0, regions.marks[48]), (1.0, regions.marks[54])):
        fold_in = polyline(
            corner + np.array([[side * -0.10, 0.0, 0.0], [side * 0.12, -0.03, 0.0], [side * 0.25, -0.18, 0.0]]), 12
        )
        valleys = np.maximum(valleys, 0.7 * near(p, fold_in, 0.20))
    across = (p[..., 0] - regions.marks[48:60, 0].mean()) + 0.10 * noise.octaves(p, 3.0, 2)
    cracks = np.abs(np.sin(across * 15.0 + 2.6 * noise(p, 1.4))) ** 7 * np.clip(0.7 + 1.2 * noise(p, 1.9), 0.1, 1.3)
    cracks += 0.5 * np.abs(np.sin(across * 37.0 + 3.0 * noise(p, 2.3))) ** 4
    on_lips = smooth(0.45, 0.95, at.lips)
    height -= (0.05 + 0.04 * old) * cracks * on_lips

    # Colour.
    log = tone(np.clip(melanin, -0.05, 1.5))
    log = log + (np.clip(blood, -0.3, 2.2) * (1.0 - 0.72 * who.melanin))[..., None] * BLOOD
    log += (yellow * (1.0 - 0.6 * who.melanin))[..., None] * YELLOW
    roots = _roots(p, at.beard, who)
    log += roots[..., None] * SHADOW
    lip = _lip_colour(at, who, old, mid, small, patches)
    log = log * (1.0 - 0.9 * at.lips[..., None]) + np.log(lip) * 0.9 * at.lips[..., None]
    # Light that goes into pores, lines and folds comes out darker and redder.
    dents = 6.5 * pores + 0.09 * net * skin + (0.04 + 0.05 * old) * lines * skin + 0.10 * cracks * on_lips
    dents = dents - 0.10 * grain - 0.10 * dust - 0.11 * noise.octaves(p, 7.0, 2) - 0.03 * noise(p, 3.4, 2.0)
    log -= dents[..., None] * np.array([0.85, 1.0, 1.05])
    log -= (valleys * skin)[..., None] * np.array([0.32, 0.50, 0.53])
    albedo = _srgb(np.exp(log))

    cavity = np.clip(
        1.0 - 6.0 * pores - 0.14 * net * skin - 0.12 * lines - 0.6 * valleys - 0.3 * cracks * on_lips, 0.2, 1
    )
    # Dry skin scatters its shine, oily skin gathers it on the forehead and nose.
    tzone = np.clip(at.forehead * 0.7 + at.nose + 0.6 * at.wings, 0.0, 1.0)
    rough = 0.52 - 0.07 * (who.oil - 0.5) * (1.0 + tzone) + 0.03 * old - 0.05 * at.lips
    rough = rough + 0.05 * mid + 0.07 * patches + 0.10 * grain + 0.10 * dust + 0.07 * net * skin
    oil = 0.10 + who.oil * (0.35 + 0.75 * tzone) + 0.30 * at.lips + 0.25 * wide + 0.2 * mid - 0.15 * old
    surface = np.stack([rough, np.clip(oil, 0.0, 1.0), cavity], -1)
    return {
        "albedo": albedo,
        "normal": _normals(height * 0.1, texel, atlas),
        "surface": (np.clip(surface, 0, 1) * 255 + 0.5).astype(np.uint8),
    }


def _pores(p: np.ndarray, at: Places, who: Person) -> np.ndarray:
    """Depth of the pores in millimetres: wide on the nose and beside it, wider on oily and older skin."""
    coarse = np.clip(0.2 + at.nose + 0.8 * at.wings + 0.7 * at.cheeks + 0.2 * at.forehead + 0.4 * at.mouth, 0.0, 1.0)
    coarse = coarse * (1.0 - 0.8 * at.lids) * (0.75 + 0.4 * who.oil + 0.2 * years(who))
    depth = np.zeros(p.shape[:-1], np.float32)
    sag = p * [1.0, 0.72, 1.0]  # the cheeks' weight pulls them into slits
    for i, (spacing, small, large) in enumerate(((0.05, 0.011, 0.004), (0.082, 0.010, 0.013), (0.15, 0.016, 0.030))):
        away, dice = Scatter(who.seed + 21 + i)(sag, spacing)
        radius = (small + large * coarse) * (0.6 + 0.7 * dice[..., 0])
        deep = (0.008 + 0.040 * coarse) * (0.3 + 1.1 * dice[..., 1])
        depth = np.maximum(depth, deep * np.exp(-1.4 * (away / radius) ** 2))
    return depth * (1.0 - smooth(0.05, 0.4, at.lips))


def _marks(p: np.ndarray, at: Places, who: Person, noise: QuickNoise, sun: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Extra melanin of freckles, moles and the spots of age, and how far the moles stand out (mm)."""
    melanin = np.zeros(p.shape[:-1], np.float32)
    frayed = noise.octaves(p, 9.0, 2)
    clumps = smooth(-0.5, 0.5, noise.octaves(p, 0.9, 2))
    where = np.clip(0.25 + 1.0 * at.cheeks + 1.0 * at.nose + 0.5 * at.forehead + 0.2 * at.ears, 0.0, 1.0) * clumps
    where = where * (1.0 - 0.7 * at.lids)
    for i, (spacing, size) in enumerate(((0.20, 0.045), (0.31, 0.075), (0.52, 0.125))):
        away, dice = Scatter(who.seed + 31 + i)(p, spacing)
        radius = size * (0.55 + 0.75 * dice[..., 1])
        spot = 1.0 - smooth(0.35, 1.15, away / radius + 0.5 * frayed)
        there = smooth(0.0, 0.15, 2.4 * who.freckles * (0.25 + where) * where - 0.8 * dice[..., 0])
        melanin = np.maximum(melanin, spot * there * (0.35 + 0.65 * dice[..., 2]))
    melanin *= 0.05 + 0.33 * who.freckles

    away, dice = Scatter(who.seed + 41)(p, 2.7)
    radius = 0.055 + 0.10 * dice[..., 1] ** 2
    mole = (dice[..., 0] < 0.5) * (1.0 - smooth(0.4, 1.15, away / radius + 0.25 * frayed))
    melanin += mole * (0.22 + 0.25 * dice[..., 2])
    raised = 0.35 * (dice[..., 2] > 0.5) * mole

    spots = who.melanin < 0.7 and who.age > 45.0
    if spots:
        away, dice = Scatter(who.seed + 51)(p, 1.8)
        radius = 0.10 + 0.26 * dice[..., 1] ** 1.5
        patch = 1.0 - smooth(0.3, 1.25, away / radius + 0.6 * frayed + 0.6 * noise(p, 3.0, 13.0))
        some = dice[..., 0] < 0.3 + 0.9 * sun
        share = min((who.age - 45.0) / 25.0, 1.3) * (1.0 - who.melanin)
        melanin += patch * some * share * (0.06 + 0.15 * dice[..., 2])
    return melanin, raised


def _spots_of_blood(p: np.ndarray, at: Places, who: Person, noise: QuickNoise) -> np.ndarray:
    """Small red blemishes, and with the years the broken veins on the nose and cheeks."""
    away, dice = Scatter(who.seed + 61)(p, 1.5)
    radius = 0.07 + 0.16 * dice[..., 1]
    sore = (dice[..., 0] < 0.10 + 0.35 * who.oil) * (1.0 - smooth(0.1, 1.2, away / radius + 0.4 * noise(p, 5.0, 5.0)))
    out = 1.7 * sore * (0.15 + 0.45 * dice[..., 2]) * (1.0 - at.lips)
    threads = np.exp(-((noise.octaves(p, 2.7, 2) / 0.035) ** 2)) * smooth(-0.1, 0.4, noise(p, 1.1, 23.0))
    return out + 0.75 * who.redness * min(years(who) * 1.4, 1.0) * threads * np.clip(at.wings + 0.8 * at.cheeks, 0, 1)


def _roots(p: np.ndarray, beard: np.ndarray, who: Person) -> np.ndarray:
    """Roots of a shaven beard under the skin: a shadow, and dots where each hair comes out. ``groom.shade_scalp`` does
    one that is worn."""
    if who.sex == "female":
        return np.zeros(p.shape[:-1], np.float32)
    away, dice = Scatter(who.seed + 71)(p, 0.062)
    dots = np.exp(-((away / 0.013) ** 2)) * (0.4 + 0.9 * dice[..., 0])
    dark = 1.0 - smooth(0.0, 0.35, float(np.dot(who.hair_colour, LUMINANCE)))
    dark = dark * (1.0 - 0.6 * who.grey)
    return beard * dark * (0.10 + 0.16 * float(smooth(0.0, 0.5, np.array(who.beard)))) * (0.55 + 1.1 * dots)


def _lip_colour(
    at: Places, who: Person, old: float, mid: np.ndarray, small: np.ndarray, patches: np.ndarray
) -> np.ndarray:
    """Linear albedo of the red of the lips. Calibrated to published bare-lip Lab ranges across skin tones and ages,
    towards the red end of them: with as much yellow as the skin around them lips look brown. Enough green stays that
    warm light and skin scattering never desaturate them to grey."""
    fair = np.array([0.352, 0.143, 0.125], np.float32)
    tan = np.array([0.246, 0.099, 0.082], np.float32)
    dark = np.array([0.080, 0.034, 0.028], np.float32)
    inside_fair = np.array([0.335, 0.124, 0.108], np.float32)
    inside_dark = np.array([0.146, 0.056, 0.049], np.float32)
    m = float(who.melanin)
    step = min(m / 0.35, 1.0)
    pale = np.exp(np.log(fair) * (1.0 - step) + np.log(tan) * step)
    share = float(smooth(0.20, 1.0, np.array(m)))
    colour = np.exp(np.log(pale) * (1.0 - share) + np.log(dark) * share)
    # Ageing slightly darkens and softens lip redness (Caisey et al. 2008) instead of paling or greying it.
    colour = colour * np.array([1.0 - 0.14 * old, 1.0 - 0.06 * old, 1.0 - 0.08 * old], np.float32)
    inside = np.exp(np.log(inside_fair) * (1.0 - m) + np.log(inside_dark) * m)
    pink = (at.lip_inside**1.6 * (0.18 + 0.42 * share))[..., None]
    varied = 1.0 + 0.14 * mid + 0.11 * small + 0.14 * patches
    return np.clip((colour * (1.0 - pink) + inside * pink) * varied[..., None], 0.01, 0.8)
