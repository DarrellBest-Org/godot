"""Shared building blocks for architecture kits: mouldings, turned parts, broken plaster, chipped edges.

``pool_kit.Module`` gives boxes and tubes; this module adds what makes a building read as built and then neglected:
profiles swept along a path (cornices, architraves, handrails), lathed parts (balusters, column drums), stone and
concrete whose edges are rounded and chipped, and plaster coats with a real thickness that have come away from the
masonry behind in ragged patches.

Conventions for every architecture kit: meters, Blender Z up, a wall module's origin on the floor at the middle of
its run, X along the wall, **the room on +Y** and the finished wall face at Y = 0. Output is a pure function of the
seeds passed in: all noise comes from :func:`noise2` and :func:`noise3`, never from global random state.
"""

from __future__ import annotations

import itertools
import math
import sys
from collections.abc import Callable, Sequence
from pathlib import Path

import bpy  # isort: skip  (loads bmesh and mathutils)
import bmesh
from mathutils import Matrix, Vector
from mathutils.geometry import delaunay_2d_cdt

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pool_kit

Point2 = tuple[float, float]
Field = Callable[[float, float], float]

#: Material slots of the architecture kits (preview colours), next to the pool kit's own.
MATERIALS: dict[str, tuple[float, float, float, float]] = {
    "hall_plaster": (0.72, 0.64, 0.48, 1.0),
    "hall_render": (0.55, 0.50, 0.44, 1.0),
    "hall_brick": (0.48, 0.25, 0.17, 1.0),
    "hall_stone": (0.66, 0.63, 0.58, 1.0),
    "hall_iron": (0.16, 0.26, 0.22, 1.0),
    "hall_boards": (0.22, 0.17, 0.13, 1.0),
    "hall_joinery": (0.20, 0.30, 0.32, 1.0),
    "hall_enamel": (0.85, 0.83, 0.76, 1.0),
    "hall_brass": (0.60, 0.45, 0.20, 1.0),
}
pool_kit.MATERIALS.update(MATERIALS)


# --- deterministic noise ------------------------------------------------------------------------------------


def _hash(ix: int, iy: int, iz: int, seed: int) -> float:
    n = (ix * 374761393 + iy * 668265263 + iz * 2147483647 + seed * 1274126177) & 0xFFFFFFFF
    n = ((n ^ (n >> 13)) * 1274126177) & 0xFFFFFFFF
    n = ((n ^ (n >> 16)) * 2246822519) & 0xFFFFFFFF
    return ((n ^ (n >> 15)) & 0xFFFFFF) / 0xFFFFFF


def noise3(x: float, y: float, z: float, seed: int = 0) -> float:
    """Smooth value noise in 0..1."""
    ix, iy, iz = math.floor(x), math.floor(y), math.floor(z)
    fx, fy, fz = (v * v * (3 - 2 * v) for v in (x - ix, y - iy, z - iz))
    total = 0.0
    for dx, dy, dz in itertools.product((0, 1), repeat=3):
        weight = (fx if dx else 1 - fx) * (fy if dy else 1 - fy) * (fz if dz else 1 - fz)
        total += weight * _hash(ix + dx, iy + dy, iz + dz, seed)
    return total


def noise2(x: float, y: float, seed: int = 0) -> float:
    return noise3(x, y, 0.0, seed)


def fbm(x: float, y: float, seed: int = 0, octaves: int = 4) -> float:
    """Fractal noise, roughly 0..1 around 0.5."""
    total, amp, norm = 0.0, 0.5, 0.0
    for octave in range(octaves):
        total += amp * noise2(x, y, seed + octave * 101)
        norm += amp
        x, y, amp = x * 2.03 + 11.3, y * 2.03 + 5.7, amp * 0.5
    return total / norm


# --- modules ------------------------------------------------------------------------------------------------


class ArchModule(pool_kit.Module):
    """A kit piece with architectural shapes. Same export path as the pool kit's modules."""

    def add(self, part: bmesh.types.BMesh, material: str, smooth: bool = False) -> None:
        """Merges ``part`` (consumed) into the module."""
        if smooth:
            for face in part.faces:
                face.smooth = True
            self.smooth = True
        self._merge(part, material)

    def sweep(
        self,
        profile: Sequence[Point2],
        path: Sequence[Sequence[float]],
        up: Sequence[float],
        material: str,
        closed_profile: bool = True,
        closed_path: bool = False,
        smooth: bool = True,
    ) -> None:
        """Extrudes ``profile`` along ``path`` with mitred corners.

        A profile point (a, b) lies ``a`` along (tangent x up) and ``b`` along ``up``; ``up`` must not be parallel to
        the path. Ends are capped when the profile is closed and the path is open."""
        points = [Vector(p) for p in path]
        up_v = Vector(up).normalized()
        count = len(points)
        part = bmesh.new()
        rings = []
        for i, point in enumerate(points):
            before = points[i] - points[i - 1] if i > 0 or closed_path else points[1] - points[0]
            after = points[(i + 1) % count] - points[i] if i < count - 1 or closed_path else before
            d0, d1 = before.normalized(), after.normalized()
            side0, side1 = d0.cross(up_v).normalized(), d1.cross(up_v).normalized()
            miter = side0 + side1
            miter = miter.normalized() if miter.length > 1e-6 else side0
            stretch = 1.0 / max(miter.dot(side0), 0.35)
            tangent = (d0 + d1).normalized() if (d0 + d1).length > 1e-6 else d0
            lift = miter.cross(tangent).normalized()
            if lift.dot(up_v) < 0:
                lift = -lift
            rings.append([part.verts.new(point + miter * (a * stretch) + lift * b) for a, b in profile])
        span = len(profile) if closed_profile else len(profile) - 1
        loops = list(itertools.pairwise(rings)) + ([(rings[-1], rings[0])] if closed_path else [])
        for ring0, ring1 in loops:
            for k in range(span):
                j = (k + 1) % len(profile)
                part.faces.new([ring0[k], ring0[j], ring1[j], ring1[k]])
        if closed_profile and not closed_path:
            part.faces.new(list(reversed(rings[0])))
            part.faces.new(rings[-1])
        bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
        self.add(part, material, smooth)

    def lathe(
        self,
        profile: Sequence[Point2],
        at: Sequence[float],
        material: str,
        segments: int = 16,
        axis: Sequence[float] = (0, 0, 1),
        flutes: int = 0,
        flute_depth: float = 0.0,
        flute_range: Point2 = (0.0, 0.0),
    ) -> None:
        """Turns ``profile`` (radius, height) round ``axis`` from ``at``. ``flutes`` cuts that many hollows into the
        rings whose height lies in ``flute_range``."""
        part = bmesh.new()
        steps = segments if not flutes else flutes * 4
        rings = []
        for radius, height in profile:
            cut = flute_depth if flutes and flute_range[0] <= height <= flute_range[1] else 0.0
            ring = []
            for s in range(steps):
                angle = 2 * math.pi * s / steps
                r = radius - cut * max(0.0, math.sin(angle * flutes)) if cut else radius
                ring.append(part.verts.new((r * math.cos(angle), r * math.sin(angle), height)))
            rings.append(ring)
        for ring0, ring1 in itertools.pairwise(rings):
            for s in range(steps):
                t = (s + 1) % steps
                part.faces.new([ring0[s], ring0[t], ring1[t], ring1[s]])
        part.faces.new(list(reversed(rings[0])))
        part.faces.new(rings[-1])
        bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
        turn = Vector((0, 0, 1)).rotation_difference(Vector(axis).normalized()).to_matrix().to_4x4()
        bmesh.ops.transform(part, matrix=Matrix.Translation(Vector(at)) @ turn, verts=part.verts)
        self.add(part, material, smooth=True)

    def worn_box(
        self,
        lo: Sequence[float],
        hi: Sequence[float],
        material: str,
        radius: float = 0.012,
        chip: float = 0.02,
        seed: int = 0,
        cell: float = 0.09,
        collide: bool = False,
        transform: Matrix | None = None,
    ) -> None:
        """A block with rounded arrises that are chipped at random: cast stone and concrete. ``chip`` is the deepest
        bite out of an edge, ``cell`` the mesh size along it."""
        lo_v, hi_v = Vector(lo), Vector(hi)
        size = hi_v - lo_v
        part = bmesh.new()
        cuts = [max(1, min(40, round(size[k] / cell))) for k in range(3)]

        def stops(k: int) -> list[float]:
            inset = min(max(chip, radius) * 1.6, size[k] * 0.3)
            inner = [lo_v[k] + inset + (size[k] - 2 * inset) * i / cuts[k] for i in range(cuts[k] + 1)]
            return [lo_v[k], *inner, hi_v[k]]

        axes = [stops(0), stops(1), stops(2)]
        found: dict[tuple[int, int, int], bmesh.types.BMVert] = {}

        def vert(i: int, j: int, k: int) -> bmesh.types.BMVert:
            key = (i, j, k)
            if key not in found:
                index = (i, j, k)
                p = Vector((axes[0][i], axes[1][j], axes[2][k]))
                on = [index[a] in (0, len(axes[a]) - 1) for a in range(3)]
                if sum(on) >= 2:  # an arris or a corner: pull it in
                    n = noise3(p.x * 7 + 3.1, p.y * 7, p.z * 7, seed)
                    n2 = noise3(p.x * 19, p.y * 19, p.z * 19 + 7.7, seed + 1)
                    bite = radius * 0.45 + chip * max(0.0, n * 0.75 + n2 * 0.25 - 0.56) * 3.2
                    for a in range(3):
                        if on[a]:
                            p[a] += bite if index[a] == 0 else -bite
                found[key] = part.verts.new(p)
            return found[key]

        for a, b, c in ((0, 1, 2), (1, 2, 0), (2, 0, 1)):  # faces across axis c
            for end in (0, len(axes[c]) - 1):
                for i, j in itertools.product(range(len(axes[a]) - 1), range(len(axes[b]) - 1)):
                    corners = []
                    for di, dj in ((0, 0), (1, 0), (1, 1), (0, 1)):
                        index = [0, 0, 0]
                        index[a], index[b], index[c] = i + di, j + dj, end
                        corners.append(vert(*index))
                    part.faces.new(corners if end else corners[::-1])
        # Flat inner faces do not need their grid: dissolve what lies in one plane, keep the broken rim.
        bmesh.ops.dissolve_limit(
            part, angle_limit=math.radians(0.6), verts=part.verts[:], edges=part.edges[:], use_dissolve_boundaries=False
        )
        if transform is not None:
            bmesh.ops.transform(part, matrix=transform, verts=part.verts)
        self.add(part, material, smooth=True)
        if collide:
            corners = [Vector(c) for c in itertools.product(*zip(lo, hi, strict=True))]
            if transform is not None:
                corners = [transform @ c for c in corners]
            low = tuple(min(c[k] for c in corners) for k in range(3))
            high = tuple(max(c[k] for c in corners) for k in range(3))
            self.colliders.append((low, high))

    def rivets(self, points: Sequence[Sequence[float]], normal: Sequence[float], radius: float, material: str) -> None:
        """Dome-headed rivets on a plate."""
        turn = Vector((0, 0, 1)).rotation_difference(Vector(normal).normalized()).to_matrix().to_4x4()
        for point in points:
            part = bmesh.new()
            base = [
                part.verts.new((radius * math.cos(math.pi * k / 3), radius * math.sin(math.pi * k / 3), 0))
                for k in range(6)
            ]
            top = [
                part.verts.new(
                    (radius * 0.6 * math.cos(math.pi * k / 3), radius * 0.6 * math.sin(math.pi * k / 3), radius * 0.6)
                )
                for k in range(6)
            ]
            for k in range(6):
                j = (k + 1) % 6
                part.faces.new([base[k], base[j], top[j], top[k]])
            part.faces.new(top)
            bmesh.ops.transform(part, matrix=Matrix.Translation(Vector(point)) @ turn, verts=part.verts)
            self.add(part, material, smooth=True)

    def coat(
        self,
        outline: Sequence[Point2],
        holes: Sequence[Sequence[Point2]],
        loss: Field,
        frame: Matrix,
        thickness: float = 0.026,
        cell: float = 0.05,
        seed: int = 0,
        face: str = "hall_plaster",
        core: str = "hall_render",
    ) -> None:
        """A coat of plaster over ``outline`` minus ``holes``, gone wherever ``loss(u, v)`` is above 0.

        ``frame`` maps (u, v, depth) to the module: depth 0 is the finished face, negative goes into the wall. The
        broken rim steps back in two ragged layers, so the coat has thickness from close by and casts a line of
        shadow from far."""
        us, vs = [p[0] for p in outline], [p[1] for p in outline]
        u0, u1, v0, v1 = min(us), max(us), min(vs), max(vs)
        nu, nv = max(2, math.ceil((u1 - u0) / cell)), max(2, math.ceil((v1 - v0) / cell))
        du, dv = (u1 - u0) / nu, (v1 - v0) / nv
        rows = [[loss(u0 + i * du, v0 + j * dv) for i in range(nu + 1)] for j in range(nv + 1)]
        lines = _contours(rows, u0, v0, du, dv)
        rims = [_roughen(line, closed, cell * 0.45, 0.012, seed) for line, closed in lines]

        verts: list[Point2] = []
        edges: list[tuple[int, int]] = []

        def ring(points: Sequence[Point2], closed: bool) -> None:
            start = len(verts)
            verts.extend(points)
            edges.extend((start + k, start + k + 1) for k in range(len(points) - 1))
            if closed:
                edges.append((start + len(points) - 1, start))

        ring(outline, True)
        for hole in holes:
            ring(hole, True)
        for points, closed in rims:
            ring(points, closed)
        out_verts, _, out_faces, *_ = delaunay_2d_cdt([Vector(v) for v in verts], edges, [], 0, 1e-5)
        part = bmesh.new()
        made = [part.verts.new(frame @ Vector((v.x, v.y, 0.0))) for v in out_verts]
        rim_test = _Region(rows, u0, v0, du, dv, rims)
        for triangle in out_faces:
            mid = sum((Vector(out_verts[k]) for k in triangle), Vector((0.0, 0.0))) / len(triangle)
            if not _inside(mid, outline) or any(_inside(mid, hole) for hole in holes) or rim_test.lost(mid):
                continue
            part.faces.new([made[k] for k in triangle])
        bmesh.ops.delete(part, geom=[v for v in part.verts if not v.link_faces], context="VERTS")
        facing = (frame.to_3x3() @ Vector((0, 0, 1))).normalized()
        part.normal_update()
        for item in part.faces:
            if item.normal.dot(facing) < 0:
                item.normal_flip()
        self.add(part, face)

        part = bmesh.new()
        back = frame.inverted()
        for points, closed in rims:
            strip = []
            for k, (u, v) in enumerate(points):
                before = points[k - 1] if closed or k > 0 else points[k]
                after = points[(k + 1) % len(points)] if closed or k < len(points) - 1 else points[k]
                tu, tv = after[0] - before[0], after[1] - before[1]
                length = math.hypot(tu, tv) or 1.0
                # Contours run with the lost side on their left.
                nu_, nv_ = -tv / length, tu / length
                step1 = 0.001 + 0.006 * noise2(u * 23, v * 23, seed + 5)
                step2 = step1 + 0.004 + 0.026 * noise2(u * 15 + 9, v * 15, seed + 6)
                strip.append(
                    [
                        part.verts.new(frame @ Vector((u, v, 0.0))),
                        part.verts.new(frame @ Vector((u + nu_ * step1, v + nv_ * step1, -thickness * 0.35))),
                        part.verts.new(frame @ Vector((u + nu_ * step2, v + nv_ * step2, -thickness * 1.05))),
                    ]
                )
            pairs = list(itertools.pairwise(strip)) + ([(strip[-1], strip[0])] if closed else [])
            for a, b in pairs:
                mid = back @ ((a[0].co + b[0].co) / 2)
                spot = Vector((mid.x, mid.y))
                if not _inside(spot, outline) or any(_inside(spot, hole) for hole in holes):
                    continue  # the field is also defined where there is no wall
                for layer in range(2):
                    part.faces.new([a[layer], b[layer], b[layer + 1], a[layer + 1]])
        bmesh.ops.delete(part, geom=[v for v in part.verts if not v.link_faces], context="VERTS")
        if part.faces:
            part.normal_update()
            for item in part.faces:
                if item.normal.dot(facing) < 0:
                    item.normal_flip()
            self.add(part, core)
        else:
            part.free()

    def sheet(self, outline: Sequence[Point2], holes: Sequence[Sequence[Point2]], frame: Matrix, material: str) -> None:
        """A flat face with holes (the masonry behind a coat)."""
        verts: list[Point2] = []
        edges: list[tuple[int, int]] = []
        for loop in (outline, *holes):
            start = len(verts)
            verts.extend(loop)
            edges.extend((start + k, start + (k + 1) % len(loop)) for k in range(len(loop)))
        out_verts, _, out_faces, *_ = delaunay_2d_cdt([Vector(v) for v in verts], edges, [], 0, 1e-5)
        part = bmesh.new()
        made = [part.verts.new(frame @ Vector((v.x, v.y, 0.0))) for v in out_verts]
        facing = (frame.to_3x3() @ Vector((0, 0, 1))).normalized()
        for triangle in out_faces:
            mid = sum((Vector(out_verts[k]) for k in triangle), Vector((0.0, 0.0))) / len(triangle)
            if _inside(mid, outline) and not any(_inside(mid, hole) for hole in holes):
                part.faces.new([made[k] for k in triangle])
        part.normal_update()
        for item in part.faces:
            if item.normal.dot(facing) < 0:
                item.normal_flip()
        self.add(part, material)


# --- outlines -----------------------------------------------------------------------------------------------


def arch_outline(half_width: float, sill: float, spring: float, steps: int = 24) -> list[Point2]:
    """A round-headed opening, counter-clockwise from the bottom left."""
    arc = [
        (half_width * math.cos(math.pi * i / steps), spring + half_width * math.sin(math.pi * i / steps))
        for i in range(steps + 1)
    ]
    return [(-half_width, sill), (half_width, sill), *arc]


def rect(u0: float, v0: float, u1: float, v1: float) -> list[Point2]:
    return [(u0, v0), (u1, v0), (u1, v1), (u0, v1)]


def wall_frame(y: float = 0.0) -> Matrix:
    """(u, v, depth) of a coat on a wall whose finished face is at ``y``: u = X, v = Z, depth = Y."""
    return Matrix(((1, 0, 0, 0), (0, 0, 1, y), (0, 1, 0, 0), (0, 0, 0, 1)))


def ceiling_frame(z: float) -> Matrix:
    """A coat on the underside of a slab at height ``z``: u = X, v = Y, the face looks down."""
    return Matrix(((1, 0, 0, 0), (0, 1, 0, 0), (0, 0, -1, z), (0, 0, 0, 1)))


def _inside(p: Vector, loop: Sequence[Point2]) -> bool:
    inside = False
    x, y = p.x, p.y
    j = len(loop) - 1
    for i in range(len(loop)):
        xi, yi = loop[i]
        xj, yj = loop[j]
        if (yi > y) != (yj > y) and x < (xj - xi) * (y - yi) / (yj - yi) + xi:
            inside = not inside
        j = i
    return inside


class _Region:
    """Whether a point lies in the lost part: the sampled field away from the rims, and near a rim the side of its
    nearest segment (the rims are roughened, so there the field alone is a little off)."""

    def __init__(self, rows, u0, v0, du, dv, rims) -> None:
        self.rows, self.u0, self.v0, self.du, self.dv = rows, u0, v0, du, dv
        self.cells: dict[tuple[int, int], list[tuple[Point2, Point2]]] = {}
        for points, closed in rims:
            pairs = list(itertools.pairwise(points)) + ([(points[-1], points[0])] if closed else [])
            for a, b in pairs:
                key = self._key((a[0] + b[0]) / 2, (a[1] + b[1]) / 2)
                self.cells.setdefault(key, []).append((a, b))

    def _key(self, u: float, v: float) -> tuple[int, int]:
        return math.floor((u - self.u0) / self.du), math.floor((v - self.v0) / self.dv)

    def lost(self, p: Vector) -> bool:
        ku, kv = self._key(p.x, p.y)
        best, side = 1e9, 0.0
        for i, j in itertools.product((-1, 0, 1), repeat=2):
            for a, b in self.cells.get((ku + i, kv + j), ()):
                ab = (b[0] - a[0], b[1] - a[1])
                ap = (p.x - a[0], p.y - a[1])
                t = max(0.0, min(1.0, (ap[0] * ab[0] + ap[1] * ab[1]) / (ab[0] ** 2 + ab[1] ** 2 + 1e-12)))
                distance = math.hypot(ap[0] - ab[0] * t, ap[1] - ab[1] * t)
                if distance < best:
                    best, side = distance, ab[0] * ap[1] - ab[1] * ap[0]
        if best < min(self.du, self.dv) * 0.6:
            return side > 0
        i = max(0, min(len(self.rows[0]) - 2, ku))
        j = max(0, min(len(self.rows) - 2, kv))
        fu = (p.x - self.u0) / self.du - i
        fv = (p.y - self.v0) / self.dv - j
        low = self.rows[j][i] * (1 - fu) + self.rows[j][i + 1] * fu
        high = self.rows[j + 1][i] * (1 - fu) + self.rows[j + 1][i + 1] * fu
        return low * (1 - fv) + high * fv > 0


def _contours(rows, u0: float, v0: float, du: float, dv: float) -> list[tuple[list[Point2], bool]]:
    """Zero lines of a sampled field (marching squares), joined into chains, the positive side on their left."""
    nv, nu = len(rows) - 1, len(rows[0]) - 1
    starts: dict[tuple, tuple] = {}
    spots: dict[tuple, Point2] = {}

    def cross(i0: int, j0: int, i1: int, j1: int) -> tuple:
        key = (min(i0, i1), min(j0, j1), i0 == i1)
        if key not in spots:
            i0, i1, j0, j1 = min(i0, i1), max(i0, i1), min(j0, j1), max(j0, j1)
            a, b = rows[j0][i0], rows[j1][i1]
            t = min(max(a / (a - b), 0.02), 0.98)
            spots[key] = (u0 + (i0 + (i1 - i0) * t) * du, v0 + (j0 + (j1 - j0) * t) * dv)
        return key

    for j, i in itertools.product(range(nv), range(nu)):
        corners = [(i, j), (i + 1, j), (i + 1, j + 1), (i, j + 1)]
        up = [rows[y][x] > 0 for x, y in corners]
        if all(up) or not any(up):
            continue
        # Walking the cell counter-clockwise: a segment starts where we leave the positive side and ends where we
        # enter it, which keeps the positive side on the segment's left.
        leave = [k for k in range(4) if up[k] and not up[(k + 1) % 4]]
        enter = [k for k in range(4) if not up[k] and up[(k + 1) % 4]]
        for out in leave:
            back = next(k % 4 for k in range(out + 3, out - 1, -1) if k % 4 in enter)
            if len(leave) == 2:
                back = min(enter, key=lambda k, out=out: (out - k) % 4)
            a = cross(*corners[out], *corners[(out + 1) % 4])
            b = cross(*corners[back], *corners[(back + 1) % 4])
            starts[a] = b
    ends = set(starts.values())
    chains: list[tuple[list[Point2], bool]] = []
    todo = dict(sorted(starts.items()))
    for first in [k for k in todo if k not in ends] + list(todo):
        if first not in todo:
            continue
        keys, at = [first], first
        while at in todo:
            at = todo.pop(at)
            keys.append(at)
        closed = keys[0] == keys[-1]
        points = [spots[k] for k in (keys[:-1] if closed else keys)]
        if len(points) >= (6 if closed else 3):
            chains.append((points, closed))
    return chains


def _roughen(points: list[Point2], closed: bool, step: float, amount: float, seed: int) -> tuple[list[Point2], bool]:
    """Resamples a chain every ``step`` meters and shakes it sideways, as a break line runs."""
    out: list[Point2] = []
    pairs = list(itertools.pairwise(points)) + ([(points[-1], points[0])] if closed else [])
    for a, b in pairs:
        length = math.hypot(b[0] - a[0], b[1] - a[1])
        count = max(1, round(length / step))
        for k in range(count):
            t = k / count
            u, v = a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t
            nx, ny = -(b[1] - a[1]) / (length or 1), (b[0] - a[0]) / (length or 1)
            shake = (noise2(u * 31, v * 31, seed + 3) - 0.5) * 2 * amount
            end = not closed and not out
            out.append((u, v) if end else (u + nx * shake, v + ny * shake))
    if not closed:
        out.append(points[-1])
    return out, closed


# --- export -------------------------------------------------------------------------------------------------


def export_kit(modules: Sequence[pool_kit.Module], out: Path, blend: Path | None = None) -> None:
    """Writes one GLB per module (byte-identical for the same input) and, if asked, an editable .blend."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.unit_settings.system = "METRIC"
    out.mkdir(parents=True, exist_ok=True)
    for index, module in enumerate(modules):
        name = module.name
        collection = bpy.data.collections.new(name)
        scene.collection.children.link(collection)
        objects = pool_kit.realize(module, collection)
        pool_kit.export_glb(objects, out / f"{name}.glb")
        for obj in objects:
            obj.location = ((index % 6) * 6.0, (index // 6) * 14.0, 0.0)
        print(f"KIT {name} tris={sum(len(p.vertices) - 2 for p in objects[0].data.polygons)}")
    if blend:
        blend.parent.mkdir(parents=True, exist_ok=True)
        bpy.ops.wm.save_as_mainfile(filepath=str(blend.resolve()), compress=True)
    print(f"KIT OK {len(modules)} modules -> {out}")
