"""The numbers behind an HLOD proxy (hlod.py): how far one surface is from another, and a texture atlas that carries
the source surfaces' materials on the proxy. Pure numpy: no Godot, no files.

A texel takes its look from the source surface nearest to it, not from interpolated UVs, so the proxy may merge walls
whose textures tile, and drop a window's reveal, and still show the window. Nothing here is random: the same input gives
the same bytes."""

from __future__ import annotations

import os
from collections.abc import Callable, Sequence
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field

import numpy as np
import numpy.typing as npt
from scipy.spatial import cKDTree

Floats = npt.NDArray[np.float32]
Ints = npt.NDArray[np.int64]

# Source samples each texel averages, and how sharply it tells layers apart: a road marking 1 cm above the road must not
# mix with it. Layers are told apart only where they lie over each other, within this share of a texel.
NEIGHBOURS = 8
LAYER_M = 0.0015
OVERLAP = 0.6
# Points per square texel of source surface, and the most of them (memory).
SAMPLES_PER_TEXEL = 4.0
MAX_SAMPLES = 4_000_000
# Sample points whose triangles are tried for the nearest one to a point: few, then more where that was not enough.
CANDIDATES = (4, 32, 256)
CHUNK = 262_144
# Rows one thread works on at a time. Every row is computed by itself, so neither this nor the cores change the result.
ROWS = 32_768
# A texel this many texels outside a triangle still belongs to it: thin triangles hold no texel centre, and filtering
# reads past the edge.
GUTTER = 2.0


def in_threads(work: Callable[[slice], None], count: int, rows: int = ROWS) -> None:
    """Calls ``work`` with each slice of ``rows`` out of ``count`` on all cores (numpy and the tree drop the GIL)."""
    slices = [slice(start, min(start + rows, count)) for start in range(0, count, rows)]
    if len(slices) < 2:
        for some in slices:
            work(some)
        return
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        list(pool.map(work, slices))  # a list, so that an exception in a thread is raised here


@dataclass(frozen=True)
class Look:
    """One source material, with its textures as linear float pictures [y, x, channel]. ``albedo`` is premultiplied by
    its own cut-out mask, in the fourth channel."""

    colour: tuple[float, float, float] = (1.0, 1.0, 1.0)
    albedo: Floats | None = None
    vertex_colour: bool = False
    roughness: float = 1.0
    roughness_map: Floats | None = None  # one channel
    metallic: float = 0.0
    metallic_map: Floats | None = None
    emission: tuple[float, float, float] = (0.0, 0.0, 0.0)
    emission_map: Floats | None = None
    emission_multiply: bool = False
    repeat: bool = True


@dataclass
class Soup:
    """Source triangles, three corners each. ``colour`` is linear."""

    position: Floats  # [triangle, 3, xyz]
    uv: Floats  # [triangle, 3, 2], the material's scale and offset applied
    colour: Floats  # [triangle, 3, 3]
    material: Ints
    group: Ints
    part: Ints


@dataclass
class Atlas:
    """What the proxy's material reads, linear, [y, x, channel]. ``covered``: texels some triangle uses."""

    albedo: Floats
    alpha: Floats
    roughness: Floats
    metallic: Floats
    emission: Floats
    covered: npt.NDArray[np.bool_]
    group: Ints = field(repr=False)  # of each texel, -1 where uncovered


def areas_and_normals(triangles: Floats) -> tuple[npt.NDArray[np.float64], Floats]:
    """Area and unit normal of [n, 3, 3] triangles. Godot's front faces are clockwise, so the cross product is turned
    round to point out of the front."""
    corners = triangles.astype(np.float64)
    cross = np.cross(corners[:, 2] - corners[:, 0], corners[:, 1] - corners[:, 0])
    length = np.linalg.norm(cross, axis=1)
    return length / 2.0, (cross / np.maximum(length, 1e-30)[:, None]).astype(np.float32)


def spread(triangles: Floats, count: int) -> tuple[Ints, Floats]:
    """``count`` points spread evenly over the triangles by area: each one's triangle and barycentric weights."""
    area, _ = areas_and_normals(triangles)
    total = float(area.sum())
    if total <= 0.0 or count <= 0:
        return np.zeros(0, np.int64), np.zeros((0, 3), np.float32)
    steps = (np.arange(count) + 0.5) * (total / count)
    chosen = np.minimum(np.searchsorted(np.cumsum(area), steps), len(area) - 1).astype(np.int64)
    # The R2 sequence (Roberts 2018): evenly spread, and the same every time.
    index = np.arange(1, count + 1, dtype=np.float64)
    u, v = (index * 0.7548776662466927) % 1.0, (index * 0.5698402909980532) % 1.0
    outside = u + v > 1.0
    u, v = np.where(outside, 1.0 - u, u), np.where(outside, 1.0 - v, v)
    return chosen, np.stack([1.0 - u - v, u, v], axis=1).astype(np.float32)


def _at(corners: Floats, triangle: Ints, weights: Floats) -> Floats:
    out: Floats = np.einsum("nk,nkc->nc", weights, corners[triangle]).astype(np.float32)
    return out


def closest_weights(points: npt.NDArray[np.float64], triangles: npt.NDArray[np.float64]) -> npt.NDArray[np.float64]:
    """Barycentric weights of the point of ``triangles[i]`` ([n, 3, d], any d) closest to ``points[i]``."""
    a, b, c = triangles[:, 0], triangles[:, 1], triangles[:, 2]
    ab, ac, ap = b - a, c - a, points - a
    d00, d01, d11 = (np.einsum("ij,ij->i", p, q) for p, q in ((ab, ab), (ab, ac), (ac, ac)))
    d20, d21 = np.einsum("ij,ij->i", ap, ab), np.einsum("ij,ij->i", ap, ac)
    area = d00 * d11 - d01 * d01
    flat = area <= 1e-12 * np.maximum(d00 * d11, 1e-30)
    safe = np.where(flat, 1.0, area)
    v, w = (d11 * d20 - d01 * d21) / safe, (d00 * d21 - d01 * d20) / safe
    best = np.stack([1.0 - v - w, v, w], axis=1)
    inside = ~flat & (best >= 0.0).all(axis=1)
    nearest = np.where(inside, 0.0, np.inf)  # inside: the projection itself; else the best of the three edges
    for i, j in ((0, 1), (1, 2), (2, 0)):
        start, along = triangles[:, i], triangles[:, j] - triangles[:, i]
        t = np.einsum("ij,ij->i", points - start, along) / np.maximum(np.einsum("ij,ij->i", along, along), 1e-30)
        t = np.clip(t, 0.0, 1.0)
        distance = np.linalg.norm(points - start - along * t[:, None], axis=1)
        weights = np.zeros_like(best)
        weights[:, i], weights[:, j] = 1.0 - t, t
        better = distance < nearest
        best[better], nearest[better] = weights[better], distance[better]
    return best


class Surface:
    """Triangles ([n, 3, 3]) to measure distances to, by way of points spread over them."""

    def __init__(self, triangles: Floats, samples: int = 400_000) -> None:
        self.triangles = triangles
        area, _ = areas_and_normals(triangles)
        owner, weights = spread(triangles, samples)
        # A triangle too small to have been given a point gets its centre, and if it is long its corners.
        small = np.flatnonzero(np.bincount(owner, minlength=len(triangles)) == 0)
        self.reach = 2.0 * float(np.sqrt(area.sum() / samples))
        sides = np.linalg.norm(triangles[small] - np.roll(triangles[small], 1, axis=1), axis=2).max(axis=1)
        long = small[sides > self.reach]
        spots = [_at(triangles, owner, weights), triangles[small].mean(axis=1), triangles[long].reshape(-1, 3)]
        self.owners = np.concatenate([owner, small, np.repeat(long, 3)])
        self.tree = cKDTree(np.concatenate(spots))

    def distances(self, points: Floats, enough: float = 0.0, thorough: bool = True) -> Floats:
        """How far each point is from the surface. Exact to the triangles tried, those of the nearest sample points, so
        never less than the true distance; points left farther than ``enough`` that may still be nearer try more."""
        best = np.full(len(points), np.inf, np.float32)
        left = np.arange(len(points))
        for candidates in CANDIDATES if thorough else CANDIDATES[:-1]:
            k = min(candidates, len(self.owners))
            nearest = np.zeros(len(left), np.float32)

            def measure(rows: slice, left: Ints = left, k: int = k, nearest: Floats = nearest) -> None:
                some = left[rows]
                away, found = self.tree.query(points[some], k=k)
                nearest[rows] = away.reshape(len(some), k)[:, 0]
                near = self.triangles[self.owners[found.reshape(-1)]].astype(np.float64)
                repeated = np.repeat(points[some].astype(np.float64), k, axis=0)
                spot = np.einsum("nk,nkc->nc", closest_weights(repeated, near), near)
                best[some] = np.linalg.norm(repeated - spot, axis=1).reshape(len(some), k).min(axis=1)

            in_threads(measure, len(left), max(1, ROWS // k))
            left = left[(best[left] > enough) & (nearest <= enough + self.reach)]
        return best


def mipmaps(picture: Floats) -> list[Floats]:
    """The picture and its halvings down to one pixel, each the plain average of what it covers. An odd side repeats its
    last row or column first."""
    levels = [picture]
    while max(levels[-1].shape[:2]) > 1:
        last = levels[-1]
        height, width = last.shape[:2]
        last = np.pad(last, ((0, height % 2), (0, width % 2), (0, 0)), mode="edge")
        levels.append(
            ((last[0::2, 0::2] + last[1::2, 0::2] + last[0::2, 1::2] + last[1::2, 1::2]) * 0.25).astype(np.float32)
        )
    return levels


def read(levels: Sequence[Floats], uv: Floats, level: Ints, repeat: bool) -> Floats:
    """The mipmapped picture at each uv, bilinear, from each point's own level."""
    out = np.zeros((len(uv), levels[0].shape[2]), np.float32)
    level = np.clip(level, 0, len(levels) - 1)
    for number in np.unique(level):
        chosen = level == number
        picture = levels[int(number)]
        size = np.array([picture.shape[1], picture.shape[0]])
        at = uv[chosen].astype(np.float64)
        at = (at % 1.0 if repeat else np.clip(at, 0.0, 1.0)) * size - 0.5
        low = np.floor(at).astype(np.int64)
        part = (at - low).astype(np.float32)
        total = np.zeros((len(at), picture.shape[2]), np.float32)
        for dx, dy in ((0, 0), (1, 0), (0, 1), (1, 1)):
            x, y = low[:, 0] + dx, low[:, 1] + dy
            x, y = (x % size[0], y % size[1]) if repeat else (np.clip(x, 0, size[0] - 1), np.clip(y, 0, size[1] - 1))
            weight = (part[:, 0] if dx else 1.0 - part[:, 0]) * (part[:, 1] if dy else 1.0 - part[:, 1])
            total += picture[y, x] * weight[:, None]
        out[chosen] = total
    return out


# Channels of a source sample: albedo (premultiplied by alpha), alpha, roughness, metallic, emission.
ALBEDO, ALPHA, ROUGHNESS, METALLIC, EMISSION, CHANNELS = slice(0, 3), 3, 4, 5, slice(6, 9), 9


def sample_looks(soup: Soup, looks: Sequence[Look], triangle: Ints, weights: Floats, spacing: float) -> Floats:
    """What the source looks like at each sample, its textures read from the mipmap that fits the spacing."""
    out = np.zeros((len(triangle), CHANNELS), np.float32)
    area, _ = areas_and_normals(soup.position)
    edges = (soup.uv[:, 1:] - soup.uv[:, :1]).astype(np.float64)
    uv_area = np.abs(edges[:, 0, 0] * edges[:, 1, 1] - edges[:, 0, 1] * edges[:, 1, 0]) / 2.0
    density = np.sqrt(uv_area / np.maximum(area, 1e-12))  # of the texture's side per metre
    uv = _at(soup.uv, triangle, weights)
    for number, look in enumerate(looks):
        chosen = np.flatnonzero(soup.material[triangle] == number)
        if len(chosen) == 0:
            continue
        spot = uv[chosen]

        def picture(source: Floats, spot: Floats = spot, chosen: Ints = chosen, look: Look = look) -> Floats:
            pixels = density[triangle[chosen]] * spacing * float(np.sqrt(source.shape[0] * source.shape[1]))
            level = np.rint(np.log2(np.maximum(pixels, 1.0))).astype(np.int64)
            return read(mipmaps(source), spot, level, look.repeat)

        some = np.zeros((len(chosen), CHANNELS), np.float32)
        colour = np.tile(np.array([*look.colour, 1.0], np.float32), (len(chosen), 1))
        if look.albedo is not None:
            colour *= picture(look.albedo)
        if look.vertex_colour:
            colour[:, :3] *= _at(soup.colour, triangle[chosen], weights[chosen])
        some[:, :4] = colour
        some[:, ROUGHNESS] = look.roughness
        if look.roughness_map is not None:
            some[:, ROUGHNESS] *= picture(look.roughness_map)[:, 0]
        some[:, METALLIC] = look.metallic
        if look.metallic_map is not None:
            some[:, METALLIC] *= picture(look.metallic_map)[:, 0]
        some[:, EMISSION] = np.array(look.emission, np.float32)
        if look.emission_map is not None:
            glow = picture(look.emission_map)
            some[:, EMISSION] = some[:, EMISSION] * glow if look.emission_multiply else some[:, EMISSION] + glow
        out[chosen] = some
    return out


def texels(uv: Floats, width: int, height: int) -> tuple[Ints, Ints, Floats]:
    """Which triangle ([n, 3, 2] uvs in 0..1) each covered texel belongs to: flat texel index, triangle, and the
    barycentric weights of the triangle's point nearest the texel's centre."""
    corners = uv.astype(np.float64) * np.array([width, height])
    low = np.maximum(np.floor(corners.min(axis=1) - GUTTER), 0).astype(np.int64)
    high = np.minimum(np.ceil(corners.max(axis=1) + GUTTER), [width, height]).astype(np.int64)
    spans = np.maximum(high - low, 0)
    counts = spans[:, 0] * spans[:, 1]
    best = np.full(width * height, np.inf)
    owner = np.full(width * height, -1, np.int64)
    weight = np.zeros((width * height, 3), np.float32)
    ends = np.cumsum(counts)
    first = 0
    while first < len(uv):
        base = ends[first - 1] if first else 0
        last = max(first + 1, int(np.searchsorted(ends, base + 4 * CHUNK, side="right")))
        triangle = np.repeat(np.arange(first, last), counts[first:last])
        offset = np.arange(len(triangle)) - np.repeat(ends[first:last] - counts[first:last] - base, counts[first:last])
        across = spans[triangle, 0]
        x, y = low[triangle, 0] + offset % across, low[triangle, 1] + offset // across
        centre = np.stack([x + 0.5, y + 0.5], axis=1)
        weights, distance = np.empty((len(triangle), 3)), np.empty(len(triangle))

        def measure(
            rows: slice,
            triangle: Ints = triangle,
            centre: npt.NDArray[np.float64] = centre,
            weights: npt.NDArray[np.float64] = weights,
            distance: npt.NDArray[np.float64] = distance,
        ) -> None:
            mine = corners[triangle[rows]]
            weights[rows] = closest_weights(centre[rows], mine)
            distance[rows] = np.linalg.norm(np.einsum("nk,nkc->nc", weights[rows], mine) - centre[rows], axis=1)

        in_threads(measure, len(triangle))
        keep = np.flatnonzero(distance <= GUTTER)
        flat = y[keep] * width + x[keep]
        order = np.lexsort((triangle[keep], distance[keep], flat))
        flat, kept = flat[order], keep[order]
        head = np.concatenate([[True], flat[1:] != flat[:-1]]) if len(flat) else np.zeros(0, bool)
        flat, kept = flat[head], kept[head]
        better = distance[kept] < best[flat]
        flat, kept = flat[better], kept[better]
        best[flat], owner[flat], weight[flat] = distance[kept], triangle[kept], weights[kept]
        first = last
    covered = np.flatnonzero(owner >= 0)
    return covered, owner[covered], weight[covered]


@dataclass(frozen=True)
class _Nearest:
    """Samples of the source: where, which way they face and what they look like."""

    tree: cKDTree
    spots: Floats
    normals: Floats
    looks: Floats
    texel: float

    def look(self, where: Floats, normal: Floats) -> Floats:
        """What a texel at each place, facing ``normal``, should look like."""
        k = min(NEIGHBOURS, len(self.spots))
        distance, found = self.tree.query(where, k=k)
        distance, found = distance.reshape(len(where), k), found.reshape(len(where), k)
        facing = np.einsum("nkc,nc->nk", self.normals[found], normal)
        above = np.abs(np.einsum("nkc,nc->nk", self.spots[found] - where[:, None], normal))
        usable = facing > 0.2
        usable[~usable.any(axis=1)] = True  # nothing faces this way: whatever is nearest
        beside = np.sqrt(np.maximum(distance**2 - above**2, 0.0))
        near = np.where(usable, beside, np.inf).min(axis=1, keepdims=True)
        here = usable & (beside <= np.maximum(near, OVERLAP * self.texel))
        layer = np.where(here, above, np.inf).min(axis=1, keepdims=True)
        fade = np.abs(above - layer) / LAYER_M + (beside**2 - near**2) / (0.5 * self.texel**2)
        share = np.where(usable, np.exp(-np.clip(fade, 0.0, 60.0)), 0.0)
        share /= share.sum(axis=1, keepdims=True)
        out: Floats = np.einsum("nk,nkc->nc", share.astype(np.float32), self.looks[found])
        return out


def bake(
    soup: Soup, looks: Sequence[Look], proxy: Floats, uv: Floats, group: Ints, width: int, height: int, texel: float
) -> Atlas:
    """The atlas of the proxy's triangles ([n, 3, 3] positions, [n, 3, 2] uvs, a group each). A texel averages the
    nearest source samples of its own group that face its way and lie in the layer nearest to it."""
    covered, owner, weights = texels(uv, width, height)
    where = _at(proxy, owner, weights)
    _, proxy_normal = areas_and_normals(proxy)
    result = np.zeros((len(covered), CHANNELS), np.float32)
    source_area, source_normal = areas_and_normals(soup.position)
    for number in np.unique(group):
        mine = np.flatnonzero(group[owner] == number)
        members = np.flatnonzero(soup.group == number)
        if len(mine) == 0 or len(members) == 0:
            continue
        area = float(source_area[members].sum())
        count = int(min(MAX_SAMPLES, max(len(members), area / texel**2 * SAMPLES_PER_TEXEL)))
        chosen, at = spread(soup.position[members], count)
        triangle = members[chosen]
        look = sample_looks(soup, looks, triangle, at, float(np.sqrt(area / count)))
        spots = _at(soup.position, triangle, at)
        tree = cKDTree(spots)
        nearest = _Nearest(tree, spots, source_normal[triangle], look, texel)

        def colour(rows: slice, mine: Ints = mine, nearest: _Nearest = nearest) -> None:
            some = mine[rows]
            result[some] = nearest.look(where[some], proxy_normal[owner[some]])

        in_threads(colour, len(mine))

    flat = np.zeros((height * width, CHANNELS), np.float32)
    flat[covered] = result
    full = flat.reshape(height, width, CHANNELS)
    mask = np.zeros(height * width, bool)
    mask[covered] = True
    groups = np.full(height * width, -1, np.int64)
    groups[covered] = group[owner]
    alpha = full[..., ALPHA]
    return Atlas(
        albedo=full[..., ALBEDO] / np.maximum(alpha, 1e-3)[..., None],
        alpha=alpha,
        roughness=full[..., ROUGHNESS],
        metallic=full[..., METALLIC],
        emission=full[..., EMISSION],
        covered=mask.reshape(height, width),
        group=groups.reshape(height, width),
    )


def keep_coverage(alpha: Floats) -> float:
    """The cut-off at which as large a share of the texels stays as the source covered: leaves smaller than a texel
    average to an alpha that a cut at one half would throw away, or keep whole."""
    if alpha.size == 0:
        return 0.5
    share = float(alpha.mean())
    return float(np.clip(np.quantile(alpha, 1.0 - share), 0.02, 0.98))
