"""Moves a scan's photo onto the clean head's UVs and takes the photo's lighting out of it.

A scan's texture is a photo: the light of the day it was taken is in it. Left in, a face lit by the game is lit twice.
Low, smooth light depends only on which way the skin faces, so it is found by fitting second-order spherical harmonics
of the surface normal to the photo's log colour, and divided out. What is left (redness, freckles, stubble, wrinkles)
is albedo.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import TYPE_CHECKING

import numpy as np
import skin_maps
from PIL import Image
from scipy import ndimage
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

if TYPE_CHECKING:
    from fit_scan import Scan  # it needs Blender; the maps do not

SKIN_ALBEDO = np.array([0.52, 0.32, 0.235])  # linear, the median light skin the delit photo is scaled to


@dataclass
class ColourCloud:
    """The scan's photo as coloured points on its surface, one per texel, in kit space."""

    points: np.ndarray
    normals: np.ndarray
    colours: np.ndarray  # linear


def cloud(scan: Scan, photo: Image.Image, fit: dict[str, np.ndarray], low: float) -> ColourCloud:
    """Every photo texel that lies on the scan above ``low`` (kit-space height, centimetres)."""
    points = (scan.points - fit["translation"]) @ fit["rotation"] / float(fit["scale"])
    normals = scan.normals @ fit["rotation"]
    keep = points[scan.triangles][..., 1].max(1) > low
    size = photo.width
    atlas = skin_maps.rasterize(
        points[scan.triangles[keep]], normals[scan.triangles[keep]], scan.uvs[keep].copy(), size, fill=False
    )
    pixels = np.asarray(photo.convert("RGB"), np.float32)[atlas.covered] / 255.0
    linear = np.where(pixels <= 0.04045, pixels / 12.92, ((pixels + 0.055) / 1.055) ** 2.4)
    return ColourCloud(atlas.position[atlas.covered], atlas.normal[atlas.covered], linear.astype(np.float32))


def transfer(source: ColourCloud, atlas: skin_maps.Atlas, neighbours: int = 4) -> tuple[np.ndarray, np.ndarray]:
    """The photo's linear colour at every texel of the atlas, and how far away (cm) the nearest photo point was."""
    where = np.nonzero(atlas.covered)
    tree = cKDTree(source.points)
    distance, index = tree.query(atlas.position[where], k=neighbours, eps=0.1, workers=-1)
    weight = 1.0 / np.maximum(distance - distance[:, :1] + 0.004, 1e-4) ** 2
    weight *= np.maximum((source.normals[index] * atlas.normal[where][:, None]).sum(-1), 0.02)
    weight /= weight.sum(1, keepdims=True)
    out = np.zeros((*atlas.covered.shape, 3), np.float32)
    away = np.full(atlas.covered.shape, 10.0, np.float32)
    out[where] = (source.colours[index] * weight[..., None]).sum(1)
    away[where] = distance[:, 0]
    nearest = ndimage.distance_transform_edt(~atlas.covered, return_distances=False, return_indices=True)
    return out[tuple(nearest)], away[tuple(nearest)]


def _harmonics(normal: np.ndarray) -> np.ndarray:
    x, y, z = normal[..., 0], normal[..., 1], normal[..., 2]
    return np.stack([np.ones_like(x), x, y, z, x * y, y * z, x * z, x * x - y * y, 3.0 * z * z - 1.0], -1)


@dataclass
class Light:
    """The light in a photo, as it changes skin's log colour."""

    harmonics: np.ndarray  # 9: brightness by which way the skin faces
    level: float  # brightness of typical skin
    hue: np.ndarray  # 3: what the light and the camera add to typical skin's colour, relative to its brightness


def fit_light(colour: np.ndarray, normal: np.ndarray, bare: np.ndarray) -> Light:
    """The light, from ``bare`` skin (a mask: no hair, lips or shirt)."""
    y, x = np.nonzero(bare)
    pick = np.random.default_rng(0).choice(len(y), min(len(y), 60000), replace=False)
    basis = _harmonics(normal[y[pick], x[pick]])
    logs = np.log(np.maximum(colour[y[pick], x[pick]], 1e-3))
    goal = logs.mean(-1)
    keep = np.ones(len(pick), bool)
    for _ in range(4):  # drop what is not plain skin (moles, stray hair) and fit again
        harmonics = np.linalg.lstsq(
            np.vstack([basis[keep], np.eye(9) * 3.0]), np.append(goal[keep], np.zeros(9)), rcond=None
        )[0]
        error = np.abs(goal - basis @ harmonics)
        keep = error < np.quantile(error, 0.85)
    return Light(harmonics, float(np.median(basis @ harmonics)), np.median(logs - goal[:, None], axis=0))


def delight(colour: np.ndarray, normal: np.ndarray, light: Light, strength: float = 0.9) -> np.ndarray:
    """The photo with its light divided out and its typical skin set to ``SKIN_ALBEDO``.

    Only brightness follows the shape of the face. The drift in hue is partly the face itself (a red nose, a tanned
    forehead) and partly sky and ground, so it is toned down everywhere alike: dividing out a fitted hue leaves
    blotches.
    """
    shading = strength * (_harmonics(normal) @ light.harmonics - light.level) + light.level
    logs = np.log(np.maximum(colour, 1e-4)) - shading[..., None] - light.hue
    grey = logs.mean(-1, keepdims=True)
    logs = grey + 0.7 * (logs - grey)
    return SKIN_ALBEDO * np.exp(logs)


def photo_relief(colour: np.ndarray, texel: tuple[np.ndarray, np.ndarray]) -> np.ndarray:
    """Relief in millimetres guessed from the photo: on evenly lit skin, pores and creases are darker than their
    surroundings.
    """
    value = np.log(np.maximum(colour @ np.array([0.3, 0.5, 0.2]), 0.01))
    around = float(np.median(texel[0]))
    fine = ndimage.gaussian_filter(value, 0.010 / around) - ndimage.gaussian_filter(value, 0.05 / around)
    broad = ndimage.gaussian_filter(value, 0.03 / around) - ndimage.gaussian_filter(value, 0.20 / around)
    return np.clip(0.10 * fine, -0.05, 0.03) + np.clip(0.28 * broad, -0.12, 0.06)


def looks_like_skin(colour: np.ndarray) -> np.ndarray:
    """Skin and hair are redder than blue; the shirt is not. Soft mask."""
    return skin_maps.smooth(1.05, 1.45, colour[..., 0] / np.maximum(colour[..., 2], 1e-3))


def looks_like_hair(colour: np.ndarray, texel: tuple[np.ndarray, np.ndarray], skin: np.ndarray) -> np.ndarray:
    """0 bare skin, 1 hair: darker or greyer than ``skin`` (a linear colour), seen a millimetre or so wide."""
    soft = ndimage.gaussian_filter(colour, (*(0.09 / float(np.median(t)) for t in texel[::-1]), 0))
    luminance = np.array([0.2126, 0.7152, 0.0722])
    deficit = 1.0 - soft @ luminance / (skin @ luminance)
    dark = skin_maps.smooth(0.12, 0.55, deficit)
    grey = skin_maps.smooth(0.18, 0.50, 1.0 - soft[..., 0] / np.maximum(soft[..., 2], 1e-3) / (skin[0] / skin[2]))
    return np.maximum(dark, grey * skin_maps.smooth(-0.05, 0.12, deficit))  # a pale shine on the forehead is grey too


def garment(
    scan: Scan, source: ColourCloud, fit: dict[str, np.ndarray], collar: float
) -> tuple[np.ndarray, np.ndarray]:
    """Vertices (kit space) and triangles of the clothes: scan triangles below ``collar`` that are not skin."""
    points = (scan.points - fit["translation"]) @ fit["rotation"] / float(fit["scale"])
    # Texture charts split the scan's vertices: weld them so smoothing does not open the seams.
    _, first, weld = np.unique(points.round(4), axis=0, return_index=True, return_inverse=True)
    points, triangles = points[first], weld.ravel()[scan.triangles]
    centres = points[triangles].mean(1)
    colour = source.colours[cKDTree(source.points).query(centres, k=8, workers=-1)[1]].mean(1)
    cloth = 1.0 - looks_like_skin(colour)
    near = cKDTree(centres).query(centres, k=60, workers=-1)[1]
    for _ in range(3):  # a vote among neighbours cleans the border of the collar
        cloth = cloth[near].mean(1)
    keep = (cloth > 0.5) & (centres[:, 1] < collar)
    keep &= triangles[:, 0] != triangles[:, 1]
    # One piece only: crumbs of dark skin or hair are not clothes.
    count, piece = connected_components(
        coo_matrix(
            (np.ones(3 * keep.sum()), (triangles[keep].ravel(), np.roll(triangles[keep], 1, 1).ravel())),
            (len(points),) * 2,
        ),
        directed=False,
    )
    piece = piece[triangles[:, 0]]
    keep &= piece == np.bincount(piece[keep], minlength=count).argmax()
    used, index = np.unique(triangles[keep], return_inverse=True)
    return points[used], index.reshape(-1, 3)
