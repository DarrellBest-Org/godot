"""Skin texture maps painted from anatomy: albedo, normal and surface (roughness, oil, cavity).

`paint` fills in what a scan's photo does not show; ``person_skin.py`` paints people who have no photo at all, with the
helpers here.

Colour follows what skin is made of (Donner and Jensen 2006): melanin darkens, blood reddens, and both vary over the
face: blood in the cheeks, nose, ears and lips, melanin in freckles and moles, a grey-blue beard shadow, thin dark skin
under the eyes. Relief is pores (dense on the nose and cheeks), the fine net of lines between them, lip creases and
faint forehead lines. Everything is a function of position on the head in centimetres, so the maps have no seams, and
of a seed.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np
from person import Person
from PIL import Image, ImageDraw
from scipy import ndimage
from scipy.spatial import cKDTree

BASE_ALBEDO = np.array([0.60, 0.375, 0.27])  # linear; light skin with little blood or melanin
BLOOD = np.array([0.93, 0.62, 0.62])  # what one unit of extra blood does to it
MELANIN = np.array([0.66, 0.50, 0.38])
BEARD = np.array([0.72, 0.76, 0.84])
LUMINANCE = np.array([0.2126, 0.7152, 0.0722])


@dataclass
class Atlas:
    """One UV tile of the head: position (cm) and normal of every texel, and which texels are on the mesh."""

    position: np.ndarray
    normal: np.ndarray
    covered: np.ndarray


def rasterize(positions: np.ndarray, normals: np.ndarray, uvs: np.ndarray, size: int, fill: bool = True) -> Atlas:
    """Texel positions from triangles: (n, 3, 3) positions and normals, (n, 3, 2) uvs in 0-1, v up.

    ``fill`` spreads the nearest texel into the gaps, so filtering near a border reads skin.
    """
    position = np.zeros((size, size, 3), np.float32)
    normal = np.zeros((size, size, 3), np.float32)
    covered = np.zeros((size, size), bool)
    pixels = uvs * size
    pixels[..., 1] = size - pixels[..., 1]
    for corners, p, n in zip(pixels, positions, normals, strict=True):
        x0, y0 = np.maximum(np.floor(corners.min(0) - 0.5).astype(int), 0)
        x1, y1 = np.minimum(np.ceil(corners.max(0) + 0.5).astype(int), size)
        a, b, c = corners
        area = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
        if abs(area) < 1e-9 or x1 <= x0 or y1 <= y0:
            continue
        x, y = np.meshgrid(np.arange(x0, x1) + 0.5, np.arange(y0, y1) + 0.5)
        wb = ((x - a[0]) * (c[1] - a[1]) - (y - a[1]) * (c[0] - a[0])) / area
        wc = ((b[0] - a[0]) * (y - a[1]) - (b[1] - a[1]) * (x - a[0])) / area
        inside = (wb >= -0.02) & (wc >= -0.02) & (wb + wc <= 1.02)
        if not inside.any():
            continue
        weights = np.stack([1.0 - wb - wc, wb, wc], -1)[inside]
        at = (y[inside].astype(int), x[inside].astype(int))
        position[at], normal[at], covered[at] = weights @ p, weights @ n, True
    if fill:
        nearest = ndimage.distance_transform_edt(~covered, return_distances=False, return_indices=True)
        position, normal = position[tuple(nearest)], normal[tuple(nearest)]
    normal /= np.maximum(np.linalg.norm(normal, axis=-1, keepdims=True), 1e-6)
    return Atlas(position, normal, covered)


def enlarge(atlas: Atlas, factor: int) -> Atlas:
    def up(image: np.ndarray) -> np.ndarray:
        size = image.shape[0] * factor
        planes = [
            np.asarray(Image.fromarray(image[..., i]).resize((size, size), Image.Resampling.BICUBIC)) for i in range(3)
        ]
        return np.stack(planes, -1)

    return Atlas(up(atlas.position), up(atlas.normal), atlas.covered.repeat(factor, 0).repeat(factor, 1))


class Noise:
    """Seeded smooth noise over 3D positions: a periodic random lattice read with cubic interpolation. Mean 0, about -1
    to 1.
    """

    def __init__(self, seed: int, lattice: int = 48) -> None:
        values = np.random.default_rng(seed).uniform(-1.0, 1.0, (lattice,) * 3).astype(np.float32)
        self._lattice = lattice
        self._values = values

    def __call__(self, position: np.ndarray, frequency: float, offset: float = 0.0) -> np.ndarray:
        at = position.reshape(-1, 3) * frequency + offset
        cell = np.floor(at).astype(np.int32)
        t = (at - cell).astype(np.float32)
        t = t * t * (3.0 - 2.0 * t)
        out = np.zeros(len(at), np.float32)
        for corner in range(8):
            step = np.array([corner & 1, corner >> 1 & 1, corner >> 2 & 1])
            index = (cell + step) % self._lattice
            weight = np.where(step, t, 1.0 - t).prod(-1)
            out += weight * self._values[index[:, 0], index[:, 1], index[:, 2]]
        return out.reshape(position.shape[:-1])

    def octaves(self, position: np.ndarray, frequency: float, count: int) -> np.ndarray:
        total = sum(self(position, frequency * 2.03**i, 17.3 * i) * 0.5**i for i in range(count))
        return total / sum(0.5**i for i in range(count))


class QuickNoise(Noise):
    """`Noise` several times faster, its lattice turned so its rows never lie along the face. Scans keep `Noise`: their
    maps must not change."""

    TURN = np.array([[0.36, 0.48, -0.80], [-0.80, 0.60, 0.0], [0.48, 0.64, 0.60]], np.float32)

    def __call__(self, position: np.ndarray, frequency: float, offset: float = 0.0) -> np.ndarray:
        at = position.reshape(-1, 3).astype(np.float32) @ self.TURN * np.float32(frequency) + np.float32(offset)
        cell = np.floor(at)
        t = at - cell
        at = (cell + t * t * (3.0 - 2.0 * t)) % self._lattice
        return ndimage.map_coordinates(self._values, at.T, order=1, mode="grid-wrap", output=np.float32).reshape(
            position.shape[:-1]
        )


def smooth(low: float, high: float, value: np.ndarray) -> np.ndarray:
    t = np.clip((value - low) / (high - low), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def bounced(seen: np.ndarray, albedo: float = 0.3) -> np.ndarray:
    """The light in a hollow that sees this share of the sky, with what its own skin throws back into it (the fit of
    Jimenez et al. 2016, "Practical Realtime Strategies for Accurate Indirect Occlusion")."""
    a, b, c = 2.0404 * albedo - 0.3324, -4.7951 * albedo + 0.6417, 2.7552 * albedo + 0.6903
    return np.maximum(seen, ((seen * a + b) * seen + c) * seen)


def near(position: np.ndarray, points: np.ndarray, radius: float) -> np.ndarray:
    """1 on any of the points, falling smoothly to 0 at ``radius`` centimetres."""
    distance = np.min([np.linalg.norm(position - p, axis=-1) for p in np.atleast_2d(points)], axis=0)
    return 1.0 - smooth(0.0, radius, distance)


def polyline(points: np.ndarray, count: int) -> np.ndarray:
    """``count`` points evenly along a smooth curve through ``points``."""
    along = np.linspace(0.0, len(points) - 1.0, count)
    return np.stack([ndimage.map_coordinates(points[:, i], [along], order=3, mode="nearest") for i in range(3)], -1)


@dataclass
class Photo:
    """A scan's photo on this atlas, its light already taken out."""

    colour: np.ndarray  # linear albedo
    trust: np.ndarray  # 1 where the photo shows this spot, 0 where it does not
    relief: np.ndarray  # millimetres
    hair: np.ndarray  # 1 where the photo shows hair rather than skin
    skin: np.ndarray  # the usual albedo of skin (3)


@dataclass
class Regions:
    """Where things are on a head, from its 68 landmarks (Multi-PIE order), in centimetres."""

    marks: np.ndarray

    def lips(self, p: np.ndarray, soft: float = 0.05) -> np.ndarray:
        """The red of the lips, as a soft mask: inside the outer lip outline seen from the front. ``soft``: blur of its
        edge in centimetres."""
        outline = np.vstack([polyline(self.marks[48:55], 40), polyline(self.marks[[54, 55, 56, 57, 58, 59, 48]], 40)])
        low, high = outline[:, :2].min(0) - 0.6, outline[:, :2].max(0) + 0.6
        scale = 120.0
        size = np.ceil((high - low) * scale).astype(int)
        image = Image.new("L", tuple(size))
        ImageDraw.Draw(image).polygon([tuple(q) for q in (outline[:, :2] - low) * scale], fill=255)
        mask = ndimage.gaussian_filter(np.asarray(image, np.float32) / 255.0, soft * scale)
        at = (p[..., :2] - low) * scale
        flat = ndimage.map_coordinates(mask, [at[..., 1], at[..., 0]], order=1, mode="constant")
        return flat * (p[..., 2] > outline[:, 2].min() - 1.0)

    def beard(self, p: np.ndarray) -> np.ndarray:
        """Where a beard grows: jaw, chin, upper lip and the front of the throat, off the lips and the high cheeks."""
        m = self.marks
        mouth, nose, chin, ear = m[48:60].mean(0), m[33], m[8], (m[1] + m[15]) / 2.0
        side = np.abs(p[..., 0] - mouth[0])
        # The cheek line runs from the corner of the nose down past the mouth, then up to the sideburn.
        jaw = np.abs(m[2, 0] - mouth[0])
        line = (
            nose[1]
            - 0.1
            - 2.6 * smooth(1.6, 4.5, side)
            + (ear[1] - nose[1] + 3.0) * smooth(0.78 * jaw, 1.08 * jaw, side)
        )
        below = 1.0 - smooth(-0.45, 0.35, p[..., 1] - line)
        throat = smooth(chin[1] - 5.5, chin[1] - 2.5, p[..., 1])
        front = smooth(ear[2] - 2.6, ear[2] - 1.2, p[..., 2])
        under_lip = near(p, m[[57]] + [[0.0, -0.75, 0.0]], 0.9) * (1.0 - near(p, m[[57]] + [[0.0, -0.9, 0.1]], 0.5))
        return below * throat * front * (1.0 - self.lips(p)) * (1.0 - 0.6 * under_lip)

    def brows(self) -> list[np.ndarray]:
        """The line of each eyebrow, from the nose outwards."""
        return [polyline(self.marks[[21, 20, 19, 18, 17]], 60), polyline(self.marks[[22, 23, 24, 25, 26]], 60)]

    def eyes(self) -> list[np.ndarray]:
        return [self.marks[36:42].mean(0), self.marks[42:48].mean(0)]


def _pores(atlas: Atlas, regions: Regions, rng: np.random.Generator) -> np.ndarray:
    """Depth of the pores in millimetres (0 between them): dimples scattered over the skin, bigger on the nose and
    cheeks.
    """
    size = atlas.position.shape[0]
    p = atlas.position
    texel = _texel_size(p)  # cm
    area = texel[0] * texel[1] * atlas.covered
    m = regions.marks
    coarse = np.maximum(
        near(p, m[[29, 30, 31, 35]], 2.4), 0.75 * near(p, m[[31, 35]] + [[-1.6, 0.2, -1], [1.6, 0.2, -1]], 2.8)
    )
    coarse = np.maximum(coarse, 0.45 * near(p, (m[[20, 23]] + [[0, 2.5, 0]]), 3.5))
    lips = regions.lips(p)
    density = (110.0 + 60.0 * coarse) * (1.0 - smooth(0.05, 0.4, lips))  # per square centimetre
    chosen = np.argwhere(rng.random((size, size)) < density * area)
    depth = np.zeros((size, size), np.float32)
    for row, column in chosen:
        strength = coarse[row, column]
        radius = (0.0085 + 0.0105 * strength) * rng.lognormal(0.0, 0.3)  # cm
        sx, sy = texel[0][row, column], texel[1][row, column]
        rx, ry = int(np.ceil(2.0 * radius / sx)), int(np.ceil(2.0 * radius / sy))
        if rx < 1 or ry < 1 or rx > 40 or ry > 40:
            continue
        y0, y1, x0, x1 = max(row - ry, 0), min(row + ry + 1, size), max(column - rx, 0), min(column + rx + 1, size)
        dy, dx = np.mgrid[y0 - row : y1 - row, x0 - column : x1 - column]
        turn = rng.uniform(0.0, np.pi)
        u = (dx * sx * np.cos(turn) + dy * sy * np.sin(turn)) / radius
        v = (-dx * sx * np.sin(turn) + dy * sy * np.cos(turn)) / (radius * rng.uniform(0.6, 1.0))
        dimple = (0.018 + 0.050 * strength) * rng.uniform(0.5, 1.2) * np.exp(-(u * u + v * v) * 1.6)
        depth[y0:y1, x0:x1] = np.maximum(depth[y0:y1, x0:x1], dimple)
    return depth


def _texel_size(position: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    dx = np.linalg.norm(np.gradient(position, axis=1), axis=-1)
    dy = np.linalg.norm(np.gradient(position, axis=0), axis=-1)
    return np.maximum(ndimage.gaussian_filter(dx, 4), 1e-4), np.maximum(ndimage.gaussian_filter(dy, 4), 1e-4)


def _lines(atlas: Atlas, spacing: float, rng: np.random.Generator) -> np.ndarray:
    """The net of fine lines between pores: 1 on a line, 0 inside a patch (borders of random cells ``spacing`` cm
    apart).
    """
    p = atlas.position
    texel = _texel_size(p)
    seeds = p[rng.random(p.shape[:2]) < texel[0] * texel[1] * atlas.covered / spacing**2]
    seeds = seeds + rng.normal(0.0, spacing * 0.15, seeds.shape)
    out = np.zeros(p.shape[:2], np.float32)
    where = np.nonzero(atlas.covered)
    distance = cKDTree(seeds).query(p[where], k=2, eps=0.05, workers=-1)[0]
    out[where] = np.exp(-(((distance[:, 1] - distance[:, 0]) / (0.22 * spacing)) ** 2))
    return out


def paint(
    atlas: Atlas, regions: Regions, who: Person, *, photo: Photo | None = None, stubble: float = 0.6
) -> dict[str, np.ndarray]:
    """``albedo`` (sRGB), ``normal`` (OpenGL, Y up) and ``surface`` (roughness / oil / cavity) as uint8 images.

    With a ``photo`` the colour and part of the relief come from it, and the paint fills what the scan could not see:
    lid margins, the inside of the lips, behind the ears, under the shirt.
    """
    rng = np.random.default_rng(who.seed)
    noise = Noise(who.seed)
    p = atlas.position
    m = regions.marks
    size = p.shape[0]
    lips = regions.lips(p)
    beard = regions.beard(p)
    nose_tip = near(p, m[[30]], 2.0)
    cheeks = near(p, m[[31, 35]] + [[-2.6, 0.3, -1.6], [2.6, 0.3, -1.6]], 3.6)
    ears = smooth(0.0, 1.2, np.abs(p[..., 0] - m[27, 0]) - np.abs(m[[0, 16], 0] - m[27, 0]).mean() - 0.1) * smooth(
        -5.0, -2.0, p[..., 1]
    )
    lids = np.max([near(p, eye[None] * [1, 1, 1], 1.9) for eye in regions.eyes()], axis=0)
    under_eyes = np.max([near(p, eye[None] + [[0.0, -1.35, 0.0]], 1.5) for eye in regions.eyes()], axis=0)

    # Pigment. Mottling at several sizes is what makes skin look alive rather than painted.
    wide, mid, small = noise.octaves(p, 0.35, 3), noise.octaves(p, 1.6, 3), noise.octaves(p, 9.0, 3)
    blood = 0.22 + 0.16 * wide + 0.34 * mid + 0.20 * small
    blood += 0.55 * cheeks + 0.50 * nose_tip + 0.65 * ears + 0.28 * lids + 0.20 * under_eyes - 0.12 * beard
    melanin = 0.12 + 0.10 * noise.octaves(p, 0.5, 2) + 0.09 * noise.octaves(p, 5.0, 3) + 0.22 * lids + 0.10 * under_eyes
    spots = np.zeros((size, size), np.float32)
    texel = _texel_size(p)
    chance = texel[0] * texel[1] * atlas.covered
    for per_cm2, radius, strength in ((0.9, 0.055, 0.35), (0.018, 0.11, 1.5)):  # freckles, moles
        for row, column in np.argwhere(rng.random((size, size)) < per_cm2 * chance):
            r = radius * rng.lognormal(0.0, 0.35)
            rx, ry = int(np.ceil(1.6 * r / texel[0][row, column])), int(np.ceil(1.6 * r / texel[1][row, column]))
            y0, y1, x0, x1 = max(row - ry, 0), min(row + ry + 1, size), max(column - rx, 0), min(column + rx + 1, size)
            away = np.linalg.norm(p[y0:y1, x0:x1] - p[row, column], axis=-1) + 0.12 * r * small[y0:y1, x0:x1]
            spot = strength * rng.uniform(0.4, 1.0) * (1.0 - smooth(0.45 * r, 1.25 * r, away))
            spots[y0:y1, x0:x1] = np.maximum(spots[y0:y1, x0:x1], spot)
    melanin += spots * (1.0 - lips)

    pores = _pores(atlas, regions, rng)
    lines = _lines(atlas, 0.055, rng)
    blood += 0.10 * (lines - 0.3)

    colour = (
        BASE_ALBEDO * BLOOD ** np.clip(blood, -0.5, 2.5)[..., None] * MELANIN ** np.clip(melanin, 0.0, 3.0)[..., None]
    )
    colour *= BEARD ** (0.55 * stubble * beard * (0.85 + 0.4 * mid))[..., None]
    lip_colour = np.array([0.42, 0.17, 0.145]) * (1.0 + 0.16 * mid + 0.10 * small)[..., None]
    colour = colour * (1.0 - 0.85 * lips[..., None]) + lip_colour * 0.85 * lips[..., None]
    colour *= (1.0 - 1.8 * np.clip(pores, 0.0, 0.1))[..., None]
    trust = np.zeros((size, size), np.float32)
    if photo is not None:
        # Off the rims of the eyes: the photo has lashes and eyeballs there.
        lid_rims = np.concatenate([polyline(m[[*range(a, a + 6), a]], 60) for a in (36, 42)])
        trust = photo.trust * smooth(0.05, 0.18, cKDTree(lid_rims).query(p, workers=-1)[0].astype(np.float32))
        # Skin under the brows sees mostly other skin: unlit, the photo is still too orange and too dark there.
        sockets = np.max([near(p, eye[None] + [[0.0, 0.9, 0.0]], 2.8) for eye in regions.eyes()], axis=0)
        wide_ = ndimage.gaussian_filter(photo.colour, (0.35 / np.median(texel[1]), 0.35 / np.median(texel[0]), 0))
        bright = (wide_ @ LUMINANCE / (photo.skin @ LUMINANCE))[..., None]
        even = photo.skin * np.sqrt(np.clip(bright, 0.05, 1.5)) / np.clip(wide_, 0.01, 1.0)
        photo.colour = np.clip(photo.colour * even ** (0.8 * smooth(0.0, 0.6, sockets))[..., None], 0.004, 0.85)
        # Strands grow where the photo has hair: keep its tone under them, not its hairs.
        soft = ndimage.gaussian_filter(photo.colour, (0.12 / np.median(texel[1]), 0.12 / np.median(texel[0]), 0))
        seen = photo.colour + (soft - photo.colour) * (0.75 * photo.hair)[..., None]
        # Where the photo is blind, the paint takes the tone of the skin around it.
        reach = [0.8 / float(np.median(t)) for t in texel[::-1]]
        known = trust * (1.0 - photo.hair) * (1.0 - lips)
        weight = ndimage.gaussian_filter(known, reach)[..., None]
        ratio = np.log(np.clip(photo.colour, 0.01, 1.0) / np.clip(colour, 0.01, 1.0)) * known[..., None]
        tone = ndimage.gaussian_filter(ratio, (*reach, 0)) / (weight + 0.02)
        colour = colour * np.exp(tone * (1.0 - lips)[..., None])
        colour = colour * (1.0 - trust[..., None]) + seen * trust[..., None]

    # Relief, in millimetres.
    height = -pores * (1.0 - 0.8 * lips) - 0.016 * lines * (1.0 - lips) + 0.010 * noise.octaves(p, 22.0, 2) + 0.05 * mid
    mouth = m[48:60].mean(0)
    around = (p[..., 0] - mouth[0]) + 0.10 * noise.octaves(p, 3.0, 2)
    creases = (
        np.abs(np.sin(around * 17.0 + 2.2 * noise(p, 1.4))) ** 6
        + 0.6 * np.abs(np.sin(around * 41.0 + 3.0 * noise(p, 2.3))) ** 4
    )
    height -= 0.055 * creases * smooth(0.45, 0.95, lips)
    brow = m[[19, 24]].mean(0)
    forehead = (
        smooth(0.8, 1.8, p[..., 1] - brow[1])
        * (1.0 - smooth(4.0, 5.5, p[..., 1] - brow[1]))
        * (1.0 - smooth(3.0, 5.5, np.abs(p[..., 0])))
    )
    waves = (p[..., 1] - brow[1]) * 5.2 + 1.5 * noise(p, 0.45) + 0.12 * p[..., 0] ** 2
    height -= (
        0.07 * np.exp(-((np.abs((waves / np.pi) % 1.0 - 0.5) / 0.11) ** 2)) * forehead * (0.6 + 0.6 * noise(p, 0.7))
    )

    if photo is not None:
        height = height * (1.0 - 0.45 * trust) + photo.relief * trust * (1.0 - 0.85 * photo.hair)
    normal = _normals(height * 0.1, texel, atlas)
    cavity = np.clip(1.0 - 7.0 * pores - 0.18 * lines * (1.0 - lips) - 0.3 * creases * lips, 0.25, 1.0)
    rough = 0.50 + 0.035 * mid + 0.03 * small - 0.05 * nose_tip - 0.10 * lips + 0.03 * cheeks + 0.05 * lines
    oil = np.clip(0.45 + 0.55 * nose_tip + 0.35 * forehead + 0.45 * lips + 0.25 * wide, 0.0, 1.0)
    surface = np.stack([rough, oil, cavity], -1)
    return {"albedo": _srgb(colour), "normal": normal, "surface": (np.clip(surface, 0, 1) * 255 + 0.5).astype(np.uint8)}


def _normals(height: np.ndarray, texel: tuple[np.ndarray, np.ndarray], atlas: Atlas) -> np.ndarray:
    right = np.gradient(height, axis=1) / texel[0]
    up = -np.gradient(height, axis=0) / texel[1]
    normal = np.stack([-right, -up, np.ones_like(height)], -1)
    normal[~ndimage.binary_erosion(atlas.covered, iterations=3)] = (0.0, 0.0, 1.0)
    normal /= np.linalg.norm(normal, axis=-1, keepdims=True)
    return ((normal * 0.5 + 0.5) * 255 + 0.5).astype(np.uint8)


def _srgb(linear: np.ndarray) -> np.ndarray:
    linear = np.clip(linear, 0.0, 1.0)
    encoded = np.where(linear <= 0.0031308, linear * 12.92, 1.055 * linear ** (1 / 2.4) - 0.055)
    return (encoded * 255 + 0.5).astype(np.uint8)
