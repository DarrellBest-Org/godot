"""Maps for a body: what its mesh is too coarse to show."""

from __future__ import annotations

import numpy as np
from scipy import ndimage


def tangents(points: np.ndarray, normals: np.ndarray, uvs: np.ndarray, triangles: np.ndarray) -> np.ndarray:
    """glTF's tangents: along the texture's u, and in w on which side its v goes up. ``uvs`` count from the top."""
    a, b, c = (points[triangles[:, i]] for i in range(3))
    ua, ub, uc = (uvs[triangles[:, i]] for i in range(3))
    (du1, dv1), (du2, dv2) = (ub - ua).T, (uc - ua).T
    size = du1 * dv2 - du2 * dv1
    sign = np.sign(size)[:, None]
    along, down = np.zeros_like(points), np.zeros_like(points)
    for i in range(3):
        np.add.at(along, triangles[:, i], ((b - a) * dv2[:, None] - (c - a) * dv1[:, None]) * sign)
        np.add.at(down, triangles[:, i], ((c - a) * du1[:, None] - (b - a) * du2[:, None]) * sign)
    along -= normals * (along * normals).sum(1, keepdims=True)
    along /= np.maximum(np.linalg.norm(along, axis=1, keepdims=True), 1e-12)
    side = np.where((np.cross(normals, along) * down).sum(1) > 0.0, -1.0, 1.0)
    return np.concatenate([along, side[:, None]], 1)


def _spread(
    values: np.ndarray, at: np.ndarray, triangles: np.ndarray, size: int
) -> tuple[np.ndarray, np.ndarray, tuple]:
    """Which texels the mesh covers, the vertices' ``values`` on them, and for every texel the nearest covered one.
    ``at`` is where each vertex lies on the map, in texels."""
    a, b, c = (at[triangles[:, i]] for i in range(3))
    low = np.maximum(np.floor(np.minimum(np.minimum(a, b), c) - 0.5).astype(int), 0)
    wide, high = (np.minimum(np.ceil(np.maximum(np.maximum(a, b), c) + 0.5).astype(int), size) - low).clip(0).T
    area = (b[:, 0] - a[:, 0]) * (c[:, 1] - a[:, 1]) - (b[:, 1] - a[:, 1]) * (c[:, 0] - a[:, 0])
    count = np.where(np.abs(area) > 1e-9, wide * high, 0)
    which = np.repeat(np.arange(len(triangles)), count)
    step = np.arange(len(which)) - np.repeat(np.cumsum(count) - count, count)
    x, y = low[which, 0] + step % wide[which], low[which, 1] + step // wide[which]
    dx, dy, area = x + 0.5 - a[which, 0], y + 0.5 - a[which, 1], area[which]
    wb = (dx * (c - a)[which, 1] - dy * (c - a)[which, 0]) / area
    wc = ((b - a)[which, 0] * dy - (b - a)[which, 1] * dx) / area
    inside = (wb >= -0.02) & (wc >= -0.02) & (wb + wc <= 1.02)
    x, y, which, wb, wc = x[inside], y[inside], which[inside], wb[inside, None], wc[inside, None]
    out, covered = np.zeros((size, size, values.shape[1]), np.float32), np.zeros((size, size), bool)
    corner = triangles[which]
    out[y, x] = (1.0 - wb - wc) * values[corner[:, 0]] + wb * values[corner[:, 1]] + wc * values[corner[:, 2]]
    covered[y, x] = True
    nearest = ndimage.distance_transform_edt(~covered, return_distances=False, return_indices=True)
    return covered, out, tuple(nearest)


class Texels:
    """A mesh laid out on its texture, ``size`` texels wide. ``values`` has something for each vertex."""

    def __init__(self, values: dict[str, np.ndarray], uvs: np.ndarray, triangles: np.ndarray, size: int) -> None:
        columns = [value.reshape(len(uvs), -1) for value in values.values()]
        ends = np.cumsum([c.shape[1] for c in columns])[:-1]
        self.size = size
        self.covered, texels, self._nearest = _spread(np.concatenate(columns, 1), uvs * size, triangles, size)
        self._values = dict(zip(values, np.split(texels[self.covered], ends, -1), strict=True))

    def __getitem__(self, name: str) -> np.ndarray:
        """A value on every covered texel."""
        value = self._values[name]
        return value[:, 0] if value.shape[1] == 1 else value

    def facing(self, name: str) -> np.ndarray:
        value = self[name]
        return value / np.maximum(np.linalg.norm(value, axis=-1, keepdims=True), 1e-9)

    def image(self, values: np.ndarray) -> np.ndarray:
        """Values of the covered texels as a picture; gaps get their nearest texel's."""
        out = np.zeros((self.size, self.size, *values.shape[1:]), values.dtype)
        out[self.covered] = values
        return out[self._nearest]


def forms(at: Texels, height: np.ndarray) -> np.ndarray:
    """A tangent space normal map (8 bits) that makes the drawn mesh look like the smooth one with ``height`` on it, in
    metres for each covered texel. ``at`` has the smooth one's "position" and "normal", and the drawn mesh's own normal
    ("drawn") and "tangent"."""
    position, normal, mesh = at.image(at["position"]), at.image(at.facing("normal")), at.image(at.facing("drawn"))
    way, side = np.split(at.image(at["tangent"]), [3], -1)
    height, covered = at.image(height.astype(np.float32)), at.covered

    def across(values: np.ndarray, axis: int) -> np.ndarray:
        return np.gradient(values, axis=axis)

    right, down = across(position, 1), across(position, 0)
    rise, fall = across(height, 1), across(height, 0)
    rr, dd, rd = (right**2).sum(-1), (down**2).sum(-1), (right * down).sum(-1)
    area = rr * dd - rd**2
    good = area > 1e-3 * rr * dd + 1e-20
    area = np.where(good, area, 1.0)
    slope = right * ((dd * rise - rd * fall) / area)[..., None] + down * ((rr * fall - rd * rise) / area)[..., None]
    slope *= (good & covered)[..., None]
    steep = np.linalg.norm(slope, axis=-1, keepdims=True)
    slope *= np.minimum(1.0, 1.2 / np.maximum(steep, 1e-9))
    goal = normal - slope
    goal /= np.linalg.norm(goal, axis=-1, keepdims=True)
    along = way - mesh * (way * mesh).sum(-1, keepdims=True)
    along /= np.maximum(np.linalg.norm(along, axis=-1, keepdims=True), 1e-9)
    beside = np.cross(mesh, along) * np.sign(side)
    out = np.stack([(goal * axis).sum(-1) for axis in (along, beside, mesh)], -1)
    out[..., 2] = np.maximum(out[..., 2], 0.05)
    out /= np.linalg.norm(out, axis=-1, keepdims=True)
    return np.round(out * 127.5 + 127.5).astype(np.uint8)
