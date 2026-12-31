"""Pieces that lie on a garment once it hangs: a turned collar with its lapels, the front that laps over the other one,
pocket flaps and buttons. Each has its own thickness and goes wherever the cloth goes that it is sewn to.

A piece with ``laid`` in a garment's file (patterns.py) is not draped. ``laid`` says where it goes:

- ``on``: a piece, in whose own flat coordinates it is drawn, moved by ``at``. Drawn past the piece's edge it reaches
  over the other half of a pair, but still goes with its own; ``leans`` is how much of it (0 to 1) goes with that other
  half, ``LEANS`` past the edge and further, as a front does that is buttoned over the other one.
- ``along``: edges that follow each other from the middle of the back. It is folded there and falls outwards: across
  is the way along those edges, and up in the drawing is how far it reaches over the cloth.
- ``off``: how high it lies (metres; below 0 it lies under the cloth), and ``from``: its edge that is sewn down,
  where it starts from nothing.
"""

from __future__ import annotations

from dataclasses import dataclass

import build_body
import numpy as np
import patterns
from scipy.ndimage import gaussian_filter1d, map_coordinates
from scipy.sparse import csr_matrix, diags
from scipy.spatial import cKDTree

OFF = 0.003  # metres
RISES = 0.006  # metres from the edge where it is sewn down over which a piece comes up to its height
SUNK = 0.0015  # metres that this edge starts on the other side of the cloth: level with it, the two would flicker
STEP = 0.004  # metres between the points of what is folded over
ROLL = 0.003  # metres that a fold stands higher than what falls from it
SETTLES = 0.2  # how quickly stiff cloth sinks back onto what it lies on: metres down for each metre on
LEANS = 0.04  # metres
ROUND = 28  # corners of a button


@dataclass
class Laid:
    """A piece's points in space, and for each the shares of the garment's vertices that it goes with."""

    points: np.ndarray
    normals: np.ndarray
    flat: np.ndarray
    triangles: np.ndarray
    goes: csr_matrix  # (points, vertices of the garment)
    over: csr_matrix  # the same for the cloth that it lies nearest to on its own side
    sewn_down: np.ndarray  # which points are on the edge where it starts


@dataclass
class Host:
    """The garment that they lie on, without its hems."""

    points: np.ndarray
    normals: np.ndarray
    flat: np.ndarray
    triangles: np.ndarray
    piece: np.ndarray
    names: list[str]

    def some(self, names: set[str]) -> np.ndarray:
        """The triangles of these pieces."""
        numbers = [i for i, name in enumerate(self.names) if name in names]
        return self.triangles[np.isin(self.piece[self.triangles[:, 0]], numbers)]


def within(corners: np.ndarray, points: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """For each point its triangle, of those near it, and its shares of the corners (triangles, 3, 2 or 3)."""
    near = cKDTree(corners.mean(1)).query(points, k=min(16, len(corners)))[1].reshape(len(points), -1)
    a, b, c = corners[near].transpose(2, 0, 1, 3)
    u, v, w = b - a, c - a, points[:, None] - a
    uu, uv, vv = (u * u).sum(-1), (u * v).sum(-1), (v * v).sum(-1)
    wu, wv = (w * u).sum(-1), (w * v).sum(-1)
    area = np.maximum(uu * vv - uv * uv, 1e-18)
    second, third = (vv * wu - uv * wv) / area, (uu * wv - uv * wu) / area
    share = np.clip(np.stack([1.0 - second - third, second, third], -1), 0.0, None)
    share /= share.sum(-1, keepdims=True)
    away = np.linalg.norm((share[..., None] * corners[near]).sum(2) - points[:, None], axis=-1)
    best, row = away.argmin(1), np.arange(len(points))
    return near[row, best], share[row, best]


def _goes(triangles: np.ndarray, share: np.ndarray, count: int) -> csr_matrix:
    rows = np.repeat(np.arange(len(triangles)), 3)
    return csr_matrix((share.ravel(), (rows, triangles.ravel())), (len(triangles), count))


def _other(name: str) -> str:
    return name[:-1] + {"+": "-", "-": "+"}[name[-1]] if name[-1] in "+-" else name


def _up(outline: list[tuple[str, np.ndarray]], begins: str | None, flat: np.ndarray, off: float) -> np.ndarray:
    lines = [patterns.evenly(line, 200) for edge, line in outline if edge.rstrip("+-") == begins]
    if not lines:
        return np.full(len(flat), off)
    x = np.clip(cKDTree(np.concatenate(lines)).query(flat)[0] / RISES, 0.0, 1.0)
    x = x * x * (3.0 - 2.0 * x)
    return off * x - np.sign(off) * SUNK * (1.0 - x)


def on_cloth(
    host: Host, name: str, flat: np.ndarray, up: np.ndarray, leans: float = 0.0
) -> tuple[np.ndarray, np.ndarray, csr_matrix]:
    """Where flat points of the piece ``name`` are, ``up`` metres over the cloth, which way is up there, and what they
    go with: past its edge as much as it ``leans`` with the other half."""
    own, other = host.some({name}), host.some({_other(name)})
    at, share = within(host.flat[own], flat)
    goes = _goes(own[at], share, len(host.points))
    points, normals = goes @ host.points, goes @ host.normals
    # Only what lies past its edge is on the other half: two sleeves have the same flat coordinates.
    far = np.linalg.norm(goes @ host.flat - flat, axis=1)
    past = np.flatnonzero(far > 1e-5)
    if len(past) and len(other):
        at, share = within(host.flat[other], flat[past])
        points[past] = (host.points[other[at]] * share[..., None]).sum(1)
        normals[past] = (host.normals[other[at]] * share[..., None]).sum(1)
        if leans > 0.0:
            much = leans * np.clip(far / LEANS, 0.0, 1.0)  # even: a curve would show as stripes between coarse points
            whole, theirs = np.tile(other[:1], (len(flat), 1)), np.zeros((len(flat), 3))
            whole[past], theirs[past] = other[at], share
            goes = diags(1.0 - much) @ goes + diags(much) @ _goes(whole, theirs, len(host.points))
    normals /= np.linalg.norm(normals, axis=1, keepdims=True)
    return points + up[:, None] * normals, normals, goes


def folded_over(
    host: Host, line: np.ndarray, inwards: np.ndarray, normal: np.ndarray, far: float, off: float
) -> np.ndarray:
    """Cloth that falls from the points of ``line`` over the outside, first in the direction ``normal``, then
    ``inwards``: (points of the line, steps, 3)."""
    sheet = np.unique(host.triangles)
    tree, points, normals = cKDTree(host.points[sheet]), host.points[sheet], host.normals[sheet]

    def above(at: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
        away, near = tree.query(at, k=6)
        close = 1.0 / (away + 0.002) ** 2
        close /= close.sum(1, keepdims=True)
        way = (normals[near] * close[..., None]).sum(1)
        way /= np.maximum(np.linalg.norm(way, axis=1, keepdims=True), 1e-9)
        return (((at[:, None] - points[near]) * way[:, None]).sum(-1) * close).sum(1), way

    out, at, way = [line], line, inwards + normal
    way /= np.linalg.norm(way, axis=1, keepdims=True)
    for k in range(1, int(np.ceil(far / STEP)) + 2):
        gone = k * STEP
        if k == 2:  # around the fold
            way = inwards
        new = at + STEP * way
        high, outwards = above(new)
        wanted = off + ROLL * np.exp(-(((gone - 0.008) / 0.012) ** 2))
        # It cannot enter what it lies on, and bridges the hollows: cloth this stiff does not follow them.
        moved = np.where(high < wanted, wanted - high, -np.minimum(high - wanted, SETTLES * STEP))
        if gone > STEP:
            new = new + moved[:, None] * outwards
        new = gaussian_filter1d(new, 1.5, axis=0, mode="nearest")
        way = new - at
        way /= np.maximum(np.linalg.norm(way, axis=1, keepdims=True), 1e-9)
        out.append(new)
        at = new
    # The fold of a pressed collar is one clean curve from end to end.
    grid = np.stack(out, 1)
    grid[:, 1:] = gaussian_filter1d(grid, 1.5, axis=1, mode="nearest")[:, 1:]
    return grid


def _chain(host: Host, cloth: patterns.Cloth, along: list[str], side: str) -> np.ndarray:
    """The points of the garment on these edges, one after the other, from the middle of the back."""
    out: list[int] = []
    for text in along:
        piece, _, edge = text.partition(".")
        keys = [(piece + side, edge), (piece, edge + side), (piece + side, edge + side)]
        row = cloth.edges[next(key for key in keys if key in cloth.edges)]
        ends = row[[0, -1]]
        if not out:
            turned = abs(cloth.points[ends[0], 0]) > abs(cloth.points[ends[1], 0])
        else:
            away = np.linalg.norm(host.points[ends] - host.points[out[-1]], axis=1)
            turned = away[1] < away[0]
        out += (row[::-1] if turned else row).tolist()[bool(out) :]
    return np.array(out)


def over_edge(
    host: Host, cloth: patterns.Cloth, along: list[str], inwards: np.ndarray, flat: np.ndarray, off: float
) -> tuple[np.ndarray, csr_matrix]:
    """Where flat points of a piece that is folded over the edges ``along`` are, and what they go with."""
    points = np.empty((len(flat), 3))
    left, right = (_chain(host, cloth, along, side) for side in "+-")
    lines = np.concatenate([right[::-1], left[1:]])  # both ends meet in the middle of the back
    line = host.points[lines]
    far = np.concatenate([[0.0], np.linalg.norm(np.diff(line, axis=0), axis=1).cumsum()])
    middle = far[len(right) - 1]
    steps = np.linspace(0.0, far[-1], int(np.ceil(far[-1] / 0.005)) + 1)

    def evenly(values: np.ndarray, soft: float) -> np.ndarray:
        row = np.stack([np.interp(steps, far, values[:, i]) for i in range(3)], 1)
        return gaussian_filter1d(row, soft, axis=0, mode="nearest")

    way, normal = evenly(inwards[lines], 4.0), evenly(host.normals[lines], 4.0)
    for each in (way, normal):
        each /= np.linalg.norm(each, axis=1, keepdims=True)
    grid = folded_over(host, evenly(line, 0.6), way, normal, float(flat[:, 1].max()), off)
    # As long as the drawing on either side, whatever the cloth has given.
    halves = np.abs(flat[:, 0]).max()
    x = np.where(
        flat[:, 0] >= 0.0, middle + flat[:, 0] / halves * (far[-1] - middle), middle * (1 + flat[:, 0] / halves)
    )
    where = np.stack([x / steps[1], flat[:, 1] / STEP])
    for i in range(3):
        points[:, i] = map_coordinates(grid[..., i], where, order=1, mode="nearest")
    goes = csr_matrix((len(flat), len(host.points)))
    for side, here in (("+", flat[:, 0] >= 0.0), ("-", flat[:, 0] < 0.0)):
        own = host.some({name for name in host.names if not name.endswith({"+": "-", "-": "+"}[side])})
        at, share = within(host.points[own], points[here])
        some = np.flatnonzero(here)
        goes = goes + csr_matrix((share.ravel(), (np.repeat(some, 3), own[at].ravel())), (len(flat), len(host.points)))
    return points, goes


def lay(
    pattern: patterns.Pattern, host: Host, cloth: patterns.Cloth, inwards: np.ndarray, spacing: float
) -> tuple[patterns.Cloth, dict[str, Laid]]:
    """Every piece of the pattern that is laid on. ``inwards``: from each open edge of the garment into its cloth."""
    cut = patterns.cut(pattern, spacing)
    out = {}
    for number, name in enumerate(cut.names):
        here = np.flatnonzero(cut.piece == number)
        flat = cut.points[here]
        triangles = cut.triangles[cut.piece[cut.triangles[:, 0]] == number] - here[0]
        how, outline = pattern.about[name]["laid"], pattern.outlines[name]
        off = patterns.value(how.get("off", OFF), pattern.sizes)
        up = _up(outline, how.get("from"), flat, off)
        if "along" in how:
            points, goes = over_edge(host, cloth, how["along"], inwards, flat, off)
            over = goes
        else:
            on = how["on"] + (name[-1] if name[-1] in "+-" else "")
            shift = np.array([patterns.value(x, pattern.sizes) for x in how.get("at", [0, 0])])
            shift[0] *= -1.0 if name.endswith("-") else 1.0
            points, _, goes = on_cloth(host, on, flat + shift, up, how.get("leans", 0.0))
            over = on_cloth(host, on, flat + shift, up)[2]
        a, b, c = points[triangles].transpose(1, 0, 2)
        facing = np.asarray(goes @ host.normals)
        if (np.cross(b - a, c - a) * facing[triangles[:, 0]]).sum() < 0.0:
            triangles = triangles[:, ::-1]
        normals = build_body.normals(points, triangles)
        down = flat[:, 1] < 1e-6 if "along" in how else up * np.sign(off) < 0.05 * SUNK - SUNK
        if "along" not in how:
            normals[down] = facing[down]
        normals /= np.linalg.norm(normals, axis=1, keepdims=True)
        out[name] = Laid(points, normals, flat, triangles, goes, over, down)
    return cut, out


def button(wide: float) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """A sewing button with a raised rim: points (its face towards +z, from 0 up), normals and triangles."""
    r = 0.5 * wide
    rows = np.array([[0.0, 0.10], [0.55, 0.10], [0.72, 0.17], [0.88, 0.19], [1.0, 0.11], [0.97, 0.0]]) * r
    turn = np.arange(ROUND) * 2.0 * np.pi / ROUND
    ring = np.stack([np.cos(turn), np.sin(turn)], 1)
    points = np.concatenate([np.column_stack([far * ring, np.full(ROUND, high)]) for far, high in rows[1:]])
    points = np.concatenate([points, [[0.0, 0.0, rows[0, 1]]]])
    k, beside = np.arange(ROUND), np.roll(np.arange(ROUND), -1)
    faces = [np.stack([np.full(ROUND, len(points) - 1), k, beside], 1)]
    for row in range(len(rows) - 2):
        a, b = row * ROUND, (row + 1) * ROUND
        faces += [np.stack([a + k, b + k, b + beside], 1), np.stack([a + k, b + beside, a + beside], 1)]
    triangles = np.concatenate(faces)
    return points, build_body.normals(points, triangles), triangles


def buttons(pattern: patterns.Pattern, host: Host) -> list[Laid]:
    out = []
    for each in pattern.buttons:
        for on in [each["on"]] if each["on"] in host.names else [each["on"] + "+", each["on"] + "-"]:
            points, normals, triangles = button(patterns.value(each["wide"], pattern.sizes))
            at = np.array([patterns.value(x, pattern.sizes) for x in each["at"]])
            step = np.array([patterns.value(x, pattern.sizes) for x in each.get("step", [0, 0])])
            spots = at + np.arange(each.get("count", 1))[:, None] * step
            spots[:, 0] *= -1.0 if on.endswith("-") else 1.0
            up = np.full(len(spots), patterns.value(each.get("off", 0.0), pattern.sizes))
            middle, facing, goes = on_cloth(host, on, spots, up)
            for i in range(len(spots)):
                x = np.cross([0.0, 1.0, 0.0], facing[i])
                x /= np.linalg.norm(x)
                turned = np.stack([x, np.cross(facing[i], x), facing[i]])
                same = (csr_matrix(np.ones((len(points), 1))) @ goes[i]).tocsr()
                nothing = np.zeros(len(points), bool)
                out.append(
                    Laid(middle[i] + points @ turned, normals @ turned, points[:, :2], triangles, same, same, nothing)
                )
    return out
