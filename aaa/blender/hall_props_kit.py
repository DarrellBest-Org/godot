"""Builds the fittings of a derelict 1920s swimming hall that no scan library has: diving gear, cubicles, signs.

    aaa kit export blender/hall_props_kit.py game/kit/hall

Free-standing pieces have their origin on the floor in the middle of the footprint; wall pieces have the wall at
Y = 0 and the room on +Y, so a reader stands on +Y and sees +X on the left. Conventions are in ``arch_core.py``. The
signs carry UV0 0..1 over their printed face on a slot named after the texture (``hall_signs.py`` paints those).
The output is a pure function of ``--seed``.
"""

from __future__ import annotations

import argparse
import itertools
import math
import random
import sys
from collections.abc import Callable, Sequence
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bpy  # isort: skip  (loads bmesh and mathutils)
import bmesh
import pool_kit
from arch_core import ArchModule, Point2, noise2, noise3
from hall_signs import SIGNS, glyph, set_line
from mathutils import Matrix, Vector
from mathutils.geometry import delaunay_2d_cdt

Point3 = Sequence[float]
SIGN_SLOTS = {name: (0.80, 0.79, 0.74, 1.0) for name in SIGNS}
pool_kit.MATERIALS.update(SIGN_SLOTS)

IRON, JOINERY, WOOD, STONE = "hall_iron", "hall_joinery", "wood", "hall_stone"
BRASS, ENAMEL, METAL, GLASS = "hall_brass", "hall_enamel", "metal", "glass"
ROUND = "round"  # face attribute, see soften()
DARK = "hall_boards"  # the darkest slot there is: matting, silt, the void behind a door, rust-brown reinforcement


# --- helpers -------------------------------------------------------------------------------------------------


def turn(degrees: float, axis: str, at: Point3 = (0, 0, 0)) -> Matrix:
    """A rotation round ``axis`` through the point ``at``."""
    move = Matrix.Translation(Vector(at))
    return move @ Matrix.Rotation(math.radians(degrees), 4, axis) @ move.inverted()


def shift(x: float, y: float, z: float) -> Matrix:
    return Matrix.Translation((x, y, z))


class Props(ArchModule):
    """An architecture module with the joiner's and pipe fitter's parts added."""

    def stamp(self, part: Props, matrix: Matrix) -> None:
        """Adds another module's geometry (consumed), moved by ``matrix``. Colliders are not copied."""
        slots = [self.slot(name) for name in part.slots]
        for face in part.bm.faces:
            face.material_index = slots[face.material_index]
        bmesh.ops.transform(part.bm, matrix=matrix, verts=part.bm.verts)
        scratch = bpy.data.meshes.new("scratch")
        part.bm.to_mesh(scratch)
        part.bm.free()
        self.bm.from_mesh(scratch)
        bpy.data.meshes.remove(scratch)
        self.smooth = self.smooth or part.smooth

    def round_off(self, part: bmesh.types.BMesh, material: str) -> None:
        """Adds a bar of few sides that is to shade as a round one (see :func:`soften`)."""
        layer = part.faces.layers.int.new(ROUND)
        for face in part.faces:
            face[layer] = 1
        self.add(part, material, smooth=True)

    def pipe(
        self,
        points: Sequence[Point3],
        radius: float,
        material: str,
        segments: int = 8,
        bend: float = 0.0,
        steps: int = 4,
        flat: float = 1.0,
        closed: bool = False,
    ) -> None:
        """A tube along ``points``; ``bend`` rounds the corners to that radius, ``flat`` squashes the section."""
        path = _fillet([Vector(p) for p in points], bend, steps, closed) if bend else [Vector(p) for p in points]
        count = len(path)
        tangents = []
        for k in range(count):
            before = path[k] - path[k - 1] if k or closed else path[1] - path[0]
            after = path[(k + 1) % count] - path[k] if k < count - 1 or closed else before
            tangents.append((before.normalized() + after.normalized()).normalized())
        seed = Vector((0, 0, 1)) if abs(tangents[0].z) < 0.9 else Vector((1, 0, 0))
        side = (seed - tangents[0] * seed.dot(tangents[0])).normalized()
        part = bmesh.new()
        rings = []
        for point, tangent in zip(path, tangents, strict=True):
            side = (side - tangent * side.dot(tangent)).normalized()
            other = tangent.cross(side)
            ring = []
            for s in range(segments):
                a = 2 * math.pi * (s + 0.5) / segments
                ring.append(part.verts.new(point + side * (radius * math.cos(a) * flat) + other * radius * math.sin(a)))
            rings.append(ring)
        for ring0, ring1 in list(itertools.pairwise(rings)) + ([(rings[-1], rings[0])] if closed else []):
            for s in range(segments):
                t = (s + 1) % segments
                part.faces.new([ring0[s], ring0[t], ring1[t], ring1[s]])
        if not closed:
            part.faces.new(rings[0][::-1])
            part.faces.new(rings[-1])
        bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
        self.round_off(part, material)

    def strap(self, points: Sequence[Point3], width: float, thick: float, across: Point3, material: str) -> None:
        """A flat bar bent along ``points``; ``across`` is the direction of its width."""
        half, t = width / 2, thick / 2
        self.sweep([(-t, -half), (t, -half), (t, half), (-t, half)], points, across, material, smooth=False)

    def angle(self, a: Point3, b: Point3, out: Point3, size: float, material: str, thick: float = 0.006) -> None:
        """An L-section steel bar from ``a`` to ``b``: one leg along ``out``, the other square to it."""
        profile = [(0, 0), (size, 0), (size, thick), (thick, thick), (thick, size), (0, size)]
        self.sweep(profile, [a, b], out, material, smooth=False)

    def bolt(self, at: Point3, normal: Point3, size: float, material: str = METAL) -> None:
        """A hexagon head on a washer; ``size`` is the head's radius."""
        profile = [(size * 0.98, 0.0), (size, size * 0.62), (size * 0.72, size * 0.8)]
        self.lathe(profile, at, material, segments=6, axis=normal)

    def disc(self, at: Point3, normal: Point3, radius: float, thick: float, material: str, segments: int = 12) -> None:
        profile = [(radius, 0.0), (radius, thick * 0.7), (radius - thick * 0.3, thick)]
        self.lathe(profile, at, material, segments=segments, axis=normal)

    def slab(self, outline: Sequence[Point2], frame: Matrix, thick: float, material: str, chamfer: float = 0.0) -> None:
        """A convex or simple outline (counter-clockwise) extruded from depth 0 to ``thick``."""
        self.cutout([outline], frame, thick, material, chamfer)

    def cutout(
        self, outlines: Sequence[Sequence[Point2]], frame: Matrix, thick: float, material: str, chamfer: float = 0.0
    ) -> None:
        """The union of ``outlines`` cut from plate of the given thickness, its front arris chamfered."""
        verts: list[Vector] = []
        edges: list[tuple[int, int]] = []
        for outline in outlines:
            start, count = len(verts), len(outline)
            verts += [Vector(p) for p in outline]
            edges += [(start + k, start + (k + 1) % count) for k in range(count)]
        out_verts, _, faces, *_ = delaunay_2d_cdt(verts, edges, [], 0, 1e-5)
        part = bmesh.new()
        made = [part.verts.new((v.x, v.y, 0.0)) for v in out_verts]
        for face in faces:
            mid = sum((out_verts[k] for k in face), Vector((0.0, 0.0))) / len(face)
            if any(_within(mid, outline) for outline in outlines):
                part.faces.new([made[k] for k in face])
        bmesh.ops.delete(part, geom=[v for v in part.verts if not v.link_faces], context="VERTS")
        bmesh.ops.dissolve_limit(part, angle_limit=0.02, verts=part.verts[:], edges=part.edges[:])
        part.normal_update()
        for face in part.faces:
            if face.normal.z < 0:
                face.normal_flip()
        back = part.faces[:]
        grown = bmesh.ops.extrude_face_region(part, geom=back, use_keep_orig=True)["geom"]
        front = [g for g in grown if isinstance(g, bmesh.types.BMFace)]
        lifted = [g for g in grown if isinstance(g, bmesh.types.BMVert)]
        bmesh.ops.translate(part, vec=(0, 0, thick - chamfer), verts=lifted)
        if chamfer:
            part.normal_update()
            bmesh.ops.inset_region(part, faces=front, thickness=chamfer, depth=chamfer, use_even_offset=True)
        bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
        bmesh.ops.transform(part, matrix=frame, verts=part.verts)
        self.add(part, material)

    def loft(
        self,
        rings: Sequence[Sequence[Point3]],
        material: str,
        smooth: bool = True,
        capped: bool = True,
        closed: bool = False,
        rounded: bool = False,
    ) -> None:
        """A skin over closed rings of equal length; ``closed`` joins the last ring to the first."""
        part = bmesh.new()
        made = [[part.verts.new(p) for p in ring] for ring in rings]
        count = len(rings[0])
        for ring0, ring1 in list(itertools.pairwise(made)) + ([(made[-1], made[0])] if closed else []):
            for s in range(count):
                t = (s + 1) % count
                part.faces.new([ring0[s], ring0[t], ring1[t], ring1[s]])
        if capped and not closed:
            part.faces.new(made[0][::-1])
            part.faces.new(made[-1])
        bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
        if rounded:
            self.round_off(part, material)
        else:
            self.add(part, material, smooth)


def _fillet(points: list[Vector], radius: float, steps: int, closed: bool) -> list[Vector]:
    out: list[Vector] = []
    for k, corner in enumerate(points):
        if not closed and k in (0, len(points) - 1):
            out.append(corner)
            continue
        to_a, to_b = points[k - 1] - corner, points[(k + 1) % len(points)] - corner
        reach = min(radius, to_a.length * 0.49, to_b.length * 0.49)
        a, b = corner + to_a.normalized() * reach, corner + to_b.normalized() * reach
        if to_a.normalized().dot(to_b.normalized()) < -0.999:
            out.append(corner)
            continue
        for s in range(steps + 1):
            t = s / steps
            out.append(a * (1 - t) ** 2 + corner * (2 * t * (1 - t)) + b * t * t)
    return out


def _within(p: Vector, loop: Sequence[Point2]) -> bool:
    inside = False
    for k, (x1, y1) in enumerate(loop):
        x0, y0 = loop[k - 1]
        if (y0 > p.y) != (y1 > p.y) and p.x < (x1 - x0) * (p.y - y0) / (y1 - y0) + x0:
            inside = not inside
    return inside


def facing(y: float = 0.0) -> Matrix:
    """(u, v, depth) for something read from the room: u runs to the reader's right (-X), v up, depth to +Y."""
    return Matrix(((-1, 0, 0, 0), (0, 0, 1, y), (0, 1, 0, 0), (0, 0, 0, 1)))


def lettering(m: Props, text: str, cap: float, at: Matrix, thick: float, material: str, weight: float = 0.17) -> None:
    """A centred line of cut letters, its middle at the origin of ``at``."""
    width, placed = set_line(text, weight)
    for char, x, _ in placed:
        outlines = [
            [((x - width / 2 + px) * cap, (py - 0.5) * cap) for px, py in outline] for outline in glyph(char, weight)[1]
        ]
        if outlines:
            m.cutout(outlines, at, thick, material)


# --- radiator and drain ---------------------------------------------------------------------------------------


def radiator(name: str) -> Props:
    """A cast-iron column radiator: 13 sections of three columns, on feet, piped at both ends."""
    m = Props(name)
    count, pitch, low, high = 13, 0.078, 0.135, 0.715
    x0 = -pitch * (count - 1) / 2
    ring = [(0.0145 * math.cos(math.pi * (k + 0.5) / 4), 0.0235 * math.sin(math.pi * (k + 0.5) / 4)) for k in range(8)]
    for i in range(count):
        x = x0 + i * pitch
        # The outer pair of columns and the bends that join them: one closed loop, a flattened oval in section.
        rings = []
        for cz, start in ((high - 0.066, 0), (low + 0.066, 180)):
            for k in range(8):
                c, s = (f(math.radians(start + 180 * k / 7)) for f in (math.cos, math.sin))
                rings.append([(x + a, (0.079 + b) * c, cz + (0.066 + b * 0.98) * s) for b, a in ring])
        m.loft(rings, IRON, closed=True, rounded=True)
        # The middle column swells where it runs into the headers.
        rows = [
            (0.034, low),
            (0.034, low + 0.055),
            (0.0205, low + 0.10),
            (0.0205, high - 0.10),
            (0.034, high - 0.055),
            (0.034, high - 0.004),
        ]
        rings = [
            [(x + min(r, 0.0265) * math.cos(math.pi * k / 4), r * math.sin(math.pi * k / 4), z) for k in range(8)]
            for r, z in rows
        ]
        m.loft(rings, IRON, rounded=True)
        for z in (low + 0.045, high - 0.045):  # the nipple ports that screw one section to the next
            half = pitch / 2 - 0.0012
            profile = [(0.030, -half), (0.034, -half + 0.004), (0.034, half - 0.004), (0.030, half)]
            m.lathe(profile, (x, 0, z), IRON, 10, (1, 0, 0))
    end = -x0 + pitch / 2
    for side in (-1, 1):  # cast feet under the end sections
        x = side * -x0
        for y in (-0.062, 0.062):
            toe = math.copysign(0.030, y)
            rows3 = [
                (0.0, toe, 0.027, 0.034),
                (0.012, toe, 0.027, 0.034),
                (0.035, toe * 0.5, 0.017, 0.020),
                (0.085, 0.0, 0.015, 0.018),
                (0.150, 0.0, 0.020, 0.026),
            ]
            rings = [
                [(x + a * math.cos(math.pi * k / 4), y + dy + b * math.sin(math.pi * k / 4), z) for k in range(8)]
                for z, dy, a, b in rows3
            ]
            m.loft(rings, IRON, rounded=True)
    # Bushings and plugs, then the valve at one end and the lockshield at the other.
    for side, z in itertools.product((-1, 1), (low + 0.045, high - 0.045)):
        m.lathe(
            [(0.036, 0.0), (0.036, 0.007), (0.025, 0.009), (0.025, 0.016)], (side * end, 0, z), IRON, 8, (side, 0, 0)
        )
    m.lathe(
        [(0.008, 0), (0.008, 0.02), (0.005, 0.021), (0.005, 0.03)],
        (-end - 0.014, 0, high - 0.045),
        BRASS,
        8,
        (-1, 0, 0),
    )
    z = low + 0.045
    for side in (-1, 1):
        x = side * (end + 0.014)
        m.lathe(
            [(0.017, 0), (0.017, 0.012), (0.023, 0.014), (0.023, 0.034), (0.016, 0.037), (0.016, 0.05)],
            (x, 0, z),
            BRASS,
            8,
            (side, 0, 0),
        )
        vx = x + side * 0.066
        body = [
            (0.016, -0.055),
            (0.021, -0.050),
            (0.021, -0.034),
            (0.018, -0.030),
            (0.027, -0.014),
            (0.028, 0.010),
            (0.020, 0.024),
            (0.020, 0.036),
            (0.012, 0.040),
            (0.009, 0.062),
        ]
        m.lathe(body, (vx, 0, z), BRASS, 12)
        if side > 0:
            wheel = [(0.010, 0.056), (0.030, 0.058), (0.036, 0.064), (0.036, 0.074), (0.028, 0.080), (0.008, 0.077)]
            m.lathe(wheel, (vx, 0, z), WOOD, 12)
            m.bolt((vx, 0, z + 0.077), (0, 0, 1), 0.006, BRASS)
        else:
            m.lathe([(0.017, 0.040), (0.017, 0.074), (0.012, 0.080)], (vx, 0, z), BRASS, 8)
        m.pipe([(vx, 0, z - 0.05), (vx + side * 0.002, 0, -0.01)], 0.0135, IRON, 8)
        m.lathe([(0.034, 0.0), (0.033, 0.005), (0.016, 0.012)], (vx, 0, 0), IRON, 12)
    m.colliders.append(((-end - 0.1, -0.11, 0), (end + 0.1, 0.11, high)))
    return m


def drain_grate(name: str, seed: int, open_channel: bool = False) -> Props:
    """Two meters of slotted channel grate in four castings. Silted level with the floor, or with ``open_channel`` a
    real channel under it for a floor that leaves the slot."""
    m = Props(name)
    rng = random.Random(seed)
    half, top, bottom = 0.09, 0.004, -0.016
    lost = {(0, 13), (2, 6), (2, 7), (3, 15)}
    for piece in range(4):
        x0, x1 = -1 + 0.5 * piece + 0.0015, -0.5 + 0.5 * piece - 0.0015
        lift = rng.uniform(-0.0012, 0.0008)
        lean = turn(rng.uniform(-0.25, 0.25), "X") @ shift(0, 0, lift)
        for y0, y1 in ((-half, -half + 0.022), (half - 0.022, half)):
            m.box((x0, y0, bottom), (x1, y1, top), IRON, bevel=0.0018, transform=lean)
        for x in (x0, x1 - 0.014):
            m.box((x, -half + 0.02, bottom), (x + 0.014, half - 0.02, top), IRON, bevel=0.0015, transform=lean)
        m.box((x0, -0.006, bottom), (x1, 0.006, top - 0.0004), IRON, transform=lean)
        bars, inner = 20, x1 - x0 - 0.028
        for k in range(bars):
            x = x0 + 0.014 + inner * (k + 0.5) / bars
            for side in (-1, 1):
                if (piece, k) in lost and (side > 0 or k % 2 == 0):
                    # What is left of a broken bar: a jagged stub.
                    m.box(
                        (x - 0.006, side * 0.052, bottom),
                        (x + 0.006, side * 0.069, top - 0.002),
                        IRON,
                        bevel=0.003,
                        transform=lean @ turn(9, "Z", (x, side * 0.06, 0)),
                    )
                    continue
                lo, hi = sorted((side * 0.005, side * (half - 0.021)))
                # Only what can be seen from above: the worn top, its rounded arrises, the sides.
                part = bmesh.new()
                section = [
                    (-0.0050, bottom),
                    (-0.0068, top - 0.0019),
                    (-0.0050, top - 0.0004),
                    (0.0050, top - 0.0004),
                    (0.0068, top - 0.0019),
                    (0.0050, bottom),
                ]
                a, b = ([part.verts.new(lean @ Vector((x + dx, y, z))) for dx, z in section] for y in (lo, hi))
                for j in range(5):
                    part.faces.new([a[j], a[j + 1], b[j + 1], b[j]])
                m.add(part, IRON)
        for y in (-half + 0.011, half - 0.011):
            for x in (x0 + 0.03, x1 - 0.03):
                m.lathe([(0.0062, 0.0), (0.0052, 0.0016)], (x, y, top + lift - 0.0004), METAL, 8)
    if open_channel:
        m.sweep(
            [
                (-half, 0.0),
                (-half, -0.13),
                (half, -0.13),
                (half, 0.0),
                (half - 0.016, 0.0),
                (half - 0.02, -0.07),
                (0.05, -0.105),
                (-0.05, -0.105),
                (-half + 0.02, -0.07),
                (-half + 0.016, 0.0),
            ],
            [(-1, 0, 0), (1, 0, 0)],
            (0, 0, 1),
            STONE,
        )
    else:
        part = bmesh.new()
        part.faces.new([part.verts.new((x, y, 0.0012)) for x, y in ((-1, -0.08), (1, -0.08), (1, 0.08), (-1, 0.08))])
        m.add(part, DARK)
    return m


# --- the guard's chair ---------------------------------------------------------------------------------------


def guard_chair(name: str, seed: int) -> Props:
    """The lifeguard's high chair, facing -Y: tube legs, rungs up the front, a slatted seat, a bent canopy hoop."""
    m = Props(name)
    rng = random.Random(seed)
    seat = 1.90
    tube = 0.021

    def leg(side: int, front: bool, z: float) -> Vector:
        t = z / seat
        y = (-0.60 + 0.31 * t) if front else (0.58 - 0.32 * t)
        return Vector((side * (0.42 - 0.12 * t), y, z))

    for side in (-1, 1):
        m.pipe(
            [
                leg(side, True, 0.012),
                leg(side, True, seat + 0.27),
                leg(side, False, seat + 0.27) + Vector((0, 0.02, 0)),
            ],
            tube,
            IRON,
            10,
            bend=0.10,
        )
        back = leg(side, False, seat)
        m.pipe([leg(side, False, 0.012), back, back + Vector((-side * 0.01, 0.13, 0.98))], tube, IRON, 10, bend=0.10)
        for front in (True, False):
            foot = leg(side, front, 0.0)
            m.box((foot.x - 0.06, foot.y - 0.06, 0), (foot.x + 0.06, foot.y + 0.06, 0.010), IRON, bevel=0.003)
            m.lathe([(0.034, 0.008), (0.030, 0.026), (0.022, 0.030)], foot, IRON, 10)
            for dx, dy in ((-0.043, -0.043), (0.043, 0.043), (-0.043, 0.043), (0.043, -0.043)):
                m.bolt((foot.x + dx, foot.y + dy, 0.010), (0, 0, 1), 0.009)
        # Side ties and a crossed brace, bolted where the bars meet.
        for z in (0.34, 1.12):
            m.pipe([leg(side, True, z), leg(side, False, z)], 0.014, IRON, 8)
        a, b = leg(side, True, 0.36), leg(side, False, 1.10)
        c, d = leg(side, False, 0.36), leg(side, True, 1.10)
        out = Vector((side * 0.004, 0, 0))
        for p, q, off in ((a, b, out), (c, d, -out)):
            along = (q - p).normalized()
            m.strap([p + off, q + off], 0.026, 0.005, along.cross(Vector((1, 0, 0))), IRON)
        mid = (a + b) / 2 + out
        m.bolt(mid + out, (side, 0, 0), 0.009)
        # A timber arm on the side loop.
        front_arm, back_arm = leg(side, True, seat + 0.27), leg(side, False, seat + 0.27)
        m.box(
            (front_arm.x - 0.035, front_arm.y + 0.03, seat + 0.288),
            (front_arm.x + 0.035, back_arm.y - 0.01, seat + 0.312),
            WOOD,
            bevel=0.007,
            transform=turn(rng.uniform(-1, 1), "Z", front_arm),
        )
    # Rungs: the third has been bent by a foot.
    for k in range(6):
        z = 0.30 + 0.235 * k
        a, b = leg(-1, True, z), leg(1, True, z)
        middle = (a + b) / 2 + Vector((0, -0.005, -0.035 if k == 2 else 0))
        m.pipe([a, a.lerp(middle, 0.55), middle, b.lerp(middle, 0.55), b], 0.0155, IRON, 8)
        for p, s in ((a, 1), (b, -1)):
            m.lathe([(0.026, -0.012), (0.026, 0.012)], p, IRON, 8, (s, 0, 0))
    for z in (0.34, 1.12):
        m.pipe([leg(-1, False, z), leg(1, False, z)], 0.014, IRON, 8)
    for s in (-1, 1):
        a, b = leg(-s, False, 0.36) + Vector((0, 0.004 * s, 0)), leg(s, False, 1.10) + Vector((0, 0.004 * s, 0))
        m.strap([a, b], 0.026, 0.005, (b - a).normalized().cross(Vector((0, 1, 0))), IRON)
    # The footrest: two brackets off the front legs and three slats.
    rest = 1.46
    for side in (-1, 1):
        root = leg(side, True, rest)
        m.angle(
            root + Vector((-side * 0.02, 0.05, 0)), root + Vector((-side * 0.02, -0.27, 0)), (0, 0, -1), 0.032, IRON
        )
        m.pipe([root + Vector((-side * 0.012, -0.22, -0.02)), leg(side, True, rest - 0.27)], 0.010, IRON, 6)
    for k in range(3):
        y = leg(1, True, rest).y - 0.065 - 0.085 * k
        warp = turn(rng.uniform(-0.8, 0.8), "Y") @ turn(rng.uniform(-0.6, 0.6), "Z", (0, y, 0))
        m.box(
            (-0.37, y - 0.036, rest + 0.002),
            (0.37, y + 0.036, rest + 0.024),
            WOOD,
            bevel=0.005,
            transform=warp if k != 2 else warp @ turn(2.2, "Y", (0.33, y, rest)),
        )
        for side in (-1, 1):
            m.rivets([(side * 0.325, y, rest + 0.0235)], (0, 0, 1), 0.007, METAL)
    # The seat on an angle-iron frame, one slat split short.
    y0, y1 = -0.31, 0.27
    corners = [(-0.31, y0), (0.31, y0), (0.31, y1), (-0.31, y1)]
    for (ax, ay), (bx, by) in itertools.pairwise([*corners, corners[0]]):
        # Butted, not mitred: every piece stops a hair short and the cross pieces sit lower, so no faces share a plane.
        cross = abs(ax - bx) > 0.1
        tx, ty = (math.copysign(0.0012, bx - ax), 0.0) if cross else (0.0, math.copysign(0.0024, by - ay))
        z = seat - (0.0009 if cross else 0.0)
        m.angle((ax + tx, ay + ty, z), (bx - tx, by - ty, z), (0, 0, -1), 0.036, IRON)
    for k in range(6):
        y = y0 + 0.052 + 0.0952 * k
        right = 0.305 if k != 3 else 0.02
        m.box(
            (-0.305, y - 0.040, seat + 0.001),
            (right, y + 0.040, seat + 0.025),
            WOOD,
            bevel=0.006,
            transform=turn(rng.uniform(-0.5, 0.5), "X", (0, y, seat)),
        )
        m.rivets([(sx, y, seat + 0.0245) for sx in (-0.285, 0.285) if sx < right], (0, 0, 1), 0.007, METAL)
    rail = leg(1, False, seat)
    for k, z in enumerate((0.30, 0.43, 0.56)):  # back slats
        y = rail.y + 0.13 * z / 0.98 - 0.030
        m.box(
            (-0.325, y - 0.011, seat + z - 0.048),
            (0.325, y + 0.011, seat + z + 0.048),
            WOOD,
            bevel=0.006,
            transform=turn(rng.uniform(-0.7, 0.7) - (3.0 if k == 2 else 0), "Y", (-0.29, y, seat + z)),
        )
        for side in (-1, 1):
            m.rivets([(side * 0.292, y - 0.0105, seat + z)], (0, -1, 0), 0.008, METAL)
    # The canopy's frame: a socket on each back post, two hoops and a ridge; the front hoop is bent down.
    top = Vector((0.29, rail.y + 0.13, seat + 0.98))
    for side in (-1, 1):
        m.lathe(
            [(0.029, -0.10), (0.031, -0.095), (0.031, 0.02), (0.024, 0.028)],
            (side * top.x, top.y - 0.005, top.z),
            IRON,
            10,
            (0, 0.13, 0.98),
        )
    hoops = [(0.02, 0.42, 0.0), (-0.36, 0.40, 0.0), (-0.70, 0.27, 0.11)]
    crowns = []
    for y, rise, skew in hoops:
        points = []
        for k in range(13):
            a = math.pi * k / 12
            droop = -skew * 0.9 * max(0.0, math.cos(a)) ** 2
            points.append(
                (
                    0.29 * math.cos(a) + skew * math.sin(a),
                    top.y + y * math.sin(a) ** 0.35 if 0 < k < 12 else top.y,
                    top.z + 0.02 + rise * math.sin(a) ** 0.8 + droop * math.sin(a),
                )
            )
        m.pipe(points, 0.0085, IRON, 6)
        crowns.append(points[6])
    m.pipe([crowns[0], crowns[1], crowns[2]], 0.007, IRON, 6)
    for (y, _, _), crown in zip(hoops, crowns, strict=True):
        m.lathe([(0.014, -0.012), (0.014, 0.012)], (crown[0], top.y + y, crown[2]), METAL, 8, (0, 1, 0))
    # A hook and a rest for the lifebuoy on the reader's left side.
    z = 1.36
    post = leg(-1, False, z)
    m.lathe([(0.027, -0.028), (0.027, 0.028)], post, IRON, 10)
    hook = [(0, 0, 0), (-0.05, 0.01, -0.005), (-0.10, 0.015, -0.02), (-0.125, 0.015, 0.0), (-0.128, 0.015, 0.035)]
    m.pipe([post + Vector(p) for p in hook], 0.008, IRON, 6)
    m.colliders += [
        ((-0.46, -0.64, 0), (0.46, 0.62, 0.05)),
        ((-0.40, -0.52, 0.05), (0.40, 0.50, seat + 0.03)),
        ((-0.33, 0.24, seat), (0.33, 0.42, seat + 0.95)),
    ]
    return m


# --- diving gear ---------------------------------------------------------------------------------------------


def springboard(name: str, seed: int) -> Props:
    """The one-metre springboard: a steel stand, a sliding fulcrum with its foot wheel, a matted timber plank."""
    m = Props(name)
    y_back, y_tip, half = 1.30, -2.90, 0.25
    fulcrum = -0.42

    def level(y: float) -> float:  # the board's underside: straight to the fulcrum, drooping beyond it
        beyond = max(0.0, (fulcrum - y) / (fulcrum - y_tip))
        sag = max(0.0, (y - fulcrum) / (y_back - fulcrum))
        return 0.948 + 0.030 * (1 - sag) - 0.105 * beyond**1.9

    count = 26
    rings, mat_rings = [], []
    for k in range(count + 1):
        y = y_back + (y_tip - y_back) * k / count
        z = level(y)
        thick = 0.050 if y > fulcrum - 0.3 else 0.050 - 0.018 * (fulcrum - 0.3 - y) / (fulcrum - 0.3 - y_tip)
        h = half - (0.02 if k == count else 0.0)
        c = 0.008
        rings.append(
            [
                (-h, y, z + c),
                (-h + c, y, z),
                (h - c, y, z),
                (h, y, z + c),
                (h, y, z + thick - c),
                (h - c, y, z + thick),
                (-h + c, y, z + thick),
                (-h, y, z + thick - c),
            ]
        )
        mat_rings.append((y, z + thick))
    m.loft(rings, WOOD, smooth=False)

    def top(y: float) -> float:
        for (ya, za), (yb, zb) in itertools.pairwise(mat_rings):
            if yb <= y <= ya:
                return za + (zb - za) * (y - ya) / (yb - ya)
        return mat_rings[-1][1]

    # Coir matting, ribbed across, worn through near the tip and lifting at its front corner.
    part = bmesh.new()
    strips = []
    y, k = 1.02, 0
    while y > y_tip + 0.03:
        ragged = 0.008 * (noise2(y * 9, 1.0, seed) - 0.5)
        left, right = -0.225 + ragged, 0.225 + 0.008 * (noise2(y * 9, 5.0, seed) - 0.5)
        near_end = max(0.0, (y_tip + 0.25 - y) / 0.25)
        z = top(y) + (0.0105 if k % 2 else 0.0055)
        row = []
        for s in range(5):
            x = left + (right - left) * s / 4
            curl = 0.055 * near_end**2 * max(0.0, (s - 1.5) / 2.5) ** 2
            wear = 0.004 * noise2(x * 8, y * 8, seed + 2)
            row.append((x, y + curl * 0.3, z + curl - wear))
        strips.append(row)
        y -= 0.030
        k += 1
    made = [
        [
            part.verts.new((r[0][0], r[0][1], top(r[0][1]) - 0.001)),
            *[part.verts.new(p) for p in r],
            part.verts.new((r[4][0], r[4][1], r[4][2] - 0.012)),
        ]
        for r in strips
    ]
    for a, b in itertools.pairwise(made):
        for s in range(6):
            part.faces.new([a[s], a[s + 1], b[s + 1], b[s]])
    part.normal_update()
    if sum(f.normal.z for f in part.faces) < 0:
        bmesh.ops.reverse_faces(part, faces=part.faces[:])
    m.add(part, DARK)
    for y in (1.02, -0.95):  # brass strips that hold it down
        z = top(y)
        slope = turn(math.degrees(math.atan2(top(y - 0.05) - top(y + 0.05), 0.1)), "X", (0, y, z))
        m.box(
            (-0.247, y - 0.016, z + 0.004),
            (0.247, y + 0.016, z + 0.0135),
            BRASS,
            bevel=0.003,
            transform=slope.inverted(),
        )
        m.rivets([(x, y, z + 0.013) for x in (-0.22, -0.11, 0.0, 0.11, 0.22)], (0, 0, 1), 0.006, METAL)
    tip = level(y_tip)
    m.box((-0.232, y_tip - 0.005, tip - 0.002), (0.232, y_tip + 0.03, tip + 0.0005), BRASS)
    # Stiffening straps under the plank, bolted through.
    for y in (0.75, 0.10, -1.35, -2.2):
        z = level(y)
        m.box((-0.245, y - 0.02, z - 0.007), (0.245, y + 0.02, z + 0.001), IRON, bevel=0.002)
        for x in (-0.2, 0.2):
            m.bolt((x, y, z - 0.007), (0, 0, -1), 0.009)

    # The stand: two channels on splayed legs.
    beam = 0.74
    channel = [
        (-0.025, -0.05),
        (0.025, -0.05),
        (0.025, -0.042),
        (-0.017, -0.042),
        (-0.017, 0.042),
        (0.025, 0.042),
        (0.025, 0.05),
        (-0.025, 0.05),
    ]
    for side in (-1, 1):
        x = side * 0.31
        # tangent x up points to -X for a run along -Y, so the channel's back turns outward on both sides.
        profile = channel if side > 0 else [(-a, b) for a, b in channel]
        m.sweep(profile, [(x, 1.38, beam), (x, -0.86, beam)], (0, 0, 1), IRON, smooth=False)
        for y_top, y_foot in ((1.18, 1.36), (-0.62, -0.86)):
            foot = (side * 0.40, y_foot, 0.0)
            m.pipe([(foot[0], foot[1], 0.012), (x, y_top, beam - 0.045)], 0.030, IRON, 10)
            m.box((foot[0] - 0.085, foot[1] - 0.085, 0), (foot[0] + 0.085, foot[1] + 0.085, 0.014), IRON, bevel=0.004)
            m.lathe([(0.046, 0.012), (0.043, 0.030), (0.031, 0.036)], foot, IRON, 10)
            for dx, dy in itertools.product((-0.06, 0.06), repeat=2):
                m.bolt((foot[0] + dx, foot[1] + dy, 0.014), (0, 0, 1), 0.012)
        m.pipe([(side * 0.385, 1.33, 0.13), (side * 0.33, -0.70, beam - 0.10)], 0.016, IRON, 8)
        m.pipe([(side * 0.385, -0.83, 0.13), (side * 0.33, 1.23, beam - 0.10)], 0.016, IRON, 8)
        # The rack the fulcrum carriage runs on.
        m.box((x - 0.022, -0.80, beam + 0.05), (x + 0.022, 0.20, beam + 0.058), IRON)
        for k in range(20):
            y = -0.77 + 0.049 * k
            m.box((x - 0.018, y - 0.008, beam + 0.057), (x + 0.018, y + 0.008, beam + 0.070), IRON)
    for y, z in ((1.33, beam), (0.42, beam - 0.02), (-0.80, beam)):
        m.pipe([(-0.30, y, z), (0.30, y, z)], 0.021, IRON, 8)
    for y, z in ((1.33, 0.13), (-0.83, 0.13)):
        m.pipe([(-0.385, y, z), (0.385, y, z)], 0.021, IRON, 8)
    # Fulcrum: a timber-faced roller between bearings, moved by a spoked foot wheel.
    axle = level(fulcrum) - 0.062
    m.lathe(
        [(0.020, -0.29), (0.056, -0.27), (0.062, -0.262), (0.062, 0.262), (0.056, 0.27), (0.020, 0.29)],
        (0, fulcrum, axle),
        WOOD,
        16,
        (1, 0, 0),
    )
    for x in (-0.18, 0.18):
        m.lathe([(0.0632, -0.012), (0.0632, 0.012)], (x, fulcrum, axle), IRON, 16, (1, 0, 0))
    m.pipe([(-0.34, fulcrum, axle), (0.47, fulcrum, axle)], 0.016, METAL, 8)
    for side in (-1, 1):
        x = side * 0.31
        cheek = [
            (fulcrum - 0.10, beam + 0.066),
            (fulcrum + 0.10, beam + 0.066),
            (fulcrum + 0.045, axle + 0.035),
            (fulcrum, axle + 0.050),
            (fulcrum - 0.045, axle + 0.035),
        ]
        frame = Matrix(((0, 0, 1, x - 0.009), (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 0, 1)))
        m.slab(cheek, frame, 0.018, IRON)
        m.bolt((x + side * 0.009, fulcrum - 0.06, beam + 0.085), (side, 0, 0), 0.010)
        m.bolt((x + side * 0.009, fulcrum + 0.06, beam + 0.085), (side, 0, 0), 0.010)
    wheel_x = 0.455
    rim = [
        (wheel_x, fulcrum + 0.17 * math.cos(2 * math.pi * k / 20), axle + 0.17 * math.sin(2 * math.pi * k / 20))
        for k in range(20)
    ]
    m.pipe(rim, 0.0135, IRON, 6, closed=True)
    m.lathe([(0.034, -0.022), (0.034, 0.018), (0.022, 0.026)], (wheel_x, fulcrum, axle), IRON, 10, (1, 0, 0))
    for k in range(5):
        a = 2 * math.pi * k / 5 + 0.3
        m.pipe(
            [
                (wheel_x, fulcrum + 0.025 * math.cos(a), axle + 0.025 * math.sin(a)),
                (wheel_x, fulcrum + 0.165 * math.cos(a), axle + 0.165 * math.sin(a)),
            ],
            0.010,
            IRON,
            6,
        )
    # The plank's rear anchor: a hinge pin through two lugs on a cross plate.
    m.box((-0.33, 1.13, beam + 0.05), (0.33, 1.27, beam + 0.064), IRON, bevel=0.003)
    for x in (-0.20, 0.20):
        for dx in (-0.024, 0.016):
            m.box((x + dx, 1.165, beam + 0.06), (x + dx + 0.008, 1.235, 0.935), IRON, bevel=0.002)
        m.box((x - 0.05, 1.12, 0.939), (x + 0.05, 1.28, 0.949), IRON, bevel=0.002)
        for y in (1.15, 1.25):
            m.lathe([(0.013, 0.0), (0.011, 0.005), (0.006, 0.007)], (x, y, top(y)), METAL, 8)
    m.pipe([(-0.25, 1.20, 0.905), (0.25, 1.20, 0.905)], 0.010, METAL, 8)
    # Handrails: a loop each side; somebody's weight has folded the +X one outward.
    for side in (-1, 1):
        x = side * 0.345
        bent = 0.17 if side > 0 else 0.0
        drop = 0.06 if side > 0 else 0.0
        rail = [
            (x, 1.30, beam),
            (x, 1.32, 1.86),
            (x + bent * 0.35, 0.72, 1.86 - drop * 0.4),
            (x + bent, 0.10, 1.86 - drop),
            (x + bent * 0.55, -0.62, 1.86 - drop * 0.6),
            (x, -0.66, beam),
        ]
        m.pipe(rail, 0.0205, IRON, 10, bend=0.13, steps=5)
        mid = [
            (x, 1.315, 1.42),
            (x + bent * 0.3, 0.72, 1.42),
            (x + bent * 0.85, 0.10, 1.39 - drop * 0.6),
            (x + bent * 0.4, -0.64, 1.42),
        ]
        m.pipe(mid, 0.0135, IRON, 8, bend=0.10, steps=3)
        m.pipe(
            [(x, 0.42, beam), (x + bent * 0.2, 0.42, 1.30), (x + bent * 0.68, 0.42, 1.86 - drop * 0.75)],
            0.017,
            IRON,
            8,
            bend=0.1,
        )
        for y in (1.30, 0.42, -0.66):
            m.box((x - 0.012, y - 0.045, beam - 0.045), (x + 0.012, y + 0.045, beam + 0.045), IRON, bevel=0.003)
            m.bolt((x + side * 0.012, y - 0.028, beam), (side, 0, 0), 0.009)
            m.bolt((x + side * 0.012, y + 0.028, beam), (side, 0, 0), 0.009)
    # Steps up the back: raked strings and three grooved timber treads.
    for side in (-1, 1):
        a, b = (side * 0.25, 1.80, 0.0), (side * 0.25, 1.36, beam + 0.03)
        m.strap([a, b], 0.075, 0.009, (0, 0.86, 0.51), IRON)
        m.pipe([(side * 0.25, 1.36, beam), (side * 0.31, 1.34, beam)], 0.012, IRON, 6)
    for k in range(3):
        z = 0.21 + 0.215 * k
        y = 1.80 - 0.44 * z / (beam + 0.03)
        m.box((-0.245, y - 0.075, z - 0.017), (0.245, y + 0.075, z + 0.017), WOOD, bevel=0.005)
        for g in range(3):
            m.box((-0.225, y - 0.052 + 0.045 * g, z + 0.0165), (0.225, y - 0.040 + 0.045 * g, z + 0.0205), IRON)
    m.colliders += [
        ((-0.42, -0.90, 0), (0.42, 1.40, beam + 0.05)),
        ((-half, y_tip, 0.86), (half, y_back, 1.03)),
        ((-0.38, -0.68, beam), (-0.32, 1.33, 1.88)),
        ((0.32, -0.68, beam), (0.52, 1.33, 1.86)),
    ]
    m.hulls.append([(x, y, z) for x in (-0.25, 0.25) for y, z in ((1.88, 0), (1.40, 0), (1.40, 0.78))])
    return m


def dive_tower(name: str, seed: int) -> Props:
    """The three-metre stage: two board-marked concrete fins that swell into the deck, spalled to the bars."""
    m = Props(name)
    deck, under = 3.0, 2.84
    hx, y_front, y_back = 0.70, -1.50, 1.10
    #: Where the concrete has burst off its steel: (x, y, z), radius, depth.
    spalls = [
        ((-0.70, -1.10, 2.88), 0.34, 0.075),
        ((0.55, -1.50, 2.90), 0.30, 0.070),
        ((0.70, 0.35, 2.86), 0.26, 0.06),
        ((-0.30, 1.10, 2.86), 0.24, 0.055),
        ((-0.62, -0.42, 1.15), 0.32, 0.050),
        ((0.62, 0.68, 0.70), 0.30, 0.050),
        ((0.62, -0.42, 2.0), 0.24, 0.045),
    ]

    def bite(p: Vector) -> float:
        deepest = 0.0
        for (x, y, z), radius, depth in spalls:
            d = (p - Vector((x, y, z))).length / radius
            ragged = 0.55 * (noise3(p.x * 13, p.y * 13, p.z * 13, seed) - 0.5)
            deepest = max(deepest, depth * min(1.0, max(0.0, (1 - d + ragged) * 3.0)))
        chip = max(0.0, noise3(p.x * 9, p.y * 9, p.z * 9, seed + 5) - 0.70) * 0.10
        return max(deepest, chip)

    # Fins: (height, front y, back y). The front runs up and out under the diver like a bracket.
    form = [
        (0.0, -0.46, 0.86),
        (0.35, -0.44, 0.84),
        (0.8, -0.42, 0.81),
        (1.25, -0.41, 0.78),
        (1.7, -0.42, 0.76),
        (2.05, -0.47, 0.76),
        (2.3, -0.58, 0.79),
        (2.5, -0.76, 0.85),
        (2.65, -0.97, 0.93),
        (2.76, -1.17, 1.0),
        (under + 0.01, -1.34, 1.05),
    ]
    stations: list[tuple[float, float, float]] = []
    for (z0, a0, b0), (z1, a1, b1) in itertools.pairwise(form):
        cuts = max(1, round((z1 - z0) / 0.10))
        stations += [
            (z0 + (z1 - z0) * k / cuts, a0 + (a1 - a0) * k / cuts, b0 + (b1 - b0) * k / cuts) for k in range(cuts)
        ]
    stations.append(form[-1])
    for side in (-1, 1):
        centre, wide = side * 0.50, 0.105
        rings = []
        boards = 6
        for z, front, back in stations:
            taper = wide * (1.12 - 0.16 * min(1.0, z / 2.2))
            # Upright shuttering: each board stands a little in or out of its neighbour and left a fin at the joint.
            outline: list[tuple[float, float, float]] = []
            for face, order in ((-1, range(boards)), (1, range(boards - 1, -1, -1))):
                for b in order:
                    step = 0.0065 * (noise2(b * 3.7 + face, side * 2.0, seed + 2) - 0.5)
                    ends = [(b + 0.02) / boards, (b + 0.98) / boards]
                    for t in ends if face < 0 else ends[::-1]:
                        arris = 0.014 if t < 0.03 or t > 0.97 else 0.0
                        outline.append((centre + face * (taper + step - arris), front + (back - front) * t, z))
            ring = []
            for x, y, zz in outline:
                p = Vector((x, y, zz))
                edge = min(abs(y - front), abs(y - back)) < 0.1 * (back - front)
                b = bite(p) if edge else bite(p) * 0.35
                p.x -= math.copysign(b * 0.6, x - centre)
                if edge:
                    p.y += b if y < (front + back) / 2 else -b
                ring.append(p)
            rings.append(ring)
        m.loft(rings, STONE)
        for z in (0.62, 1.24, 1.86):  # day joints of the pour
            k = min(range(len(stations)), key=lambda i, z=z: abs(stations[i][0] - z))
            zz, front, back = stations[k]
            for face in (-1, 1):
                x = centre + face * wide * (1.12 - 0.16 * min(1.0, zz / 2.2))
                m.box((x - 0.005, front + 0.04, zz - 0.007), (x + 0.005, back - 0.04, zz + 0.004), STONE)
        # Upright bars and their links, 3 cm in; they show where the cover is gone.
        for t in (0.0, 1.0):
            for dx in (-0.065, 0.065):
                bar = [(centre + dx, (f + 0.036) if t < 0.5 else (b - 0.036), z) for z, f, b in form]
                m.pipe(bar, 0.009, DARK, 5)
        for z, front, back in (stations[k] for k in (6, 7, 10, 12, 20, 22)):
            links = [
                (centre - 0.072, front + 0.030, z),
                (centre + 0.072, front + 0.030, z),
                (centre + 0.072, back - 0.030, z),
                (centre - 0.072, back - 0.030, z),
            ]
            m.pipe(links, 0.005, DARK, 4, closed=True)
    m.worn_box((-0.74, -0.60, -0.08), (0.74, 1.0, 0.14), STONE, radius=0.02, chip=0.04, seed=seed, cell=0.14)
    for z, y in ((1.30, 0.18), (2.62, -0.45), (2.62, 0.62)):
        m.worn_box(
            (-0.42, y - 0.09, z - 0.12),
            (0.42, y + 0.09, z + 0.12),
            STONE,
            radius=0.012,
            chip=0.03,
            seed=seed + 3,
            cell=0.16,
        )

    # The deck slab: top and bottom kept whole in the middle, its rim a chain that the spalls eat into.
    rim: list[tuple[float, float, float, float]] = []  # x, y, outward normal
    corners = [(-hx, y_front), (hx, y_front), (hx, y_back), (-hx, y_back)]
    for k, (ax, ay) in enumerate(corners):
        bx, by = corners[(k + 1) % 4]
        length = math.hypot(bx - ax, by - ay)
        steps = round(length / 0.062)
        nx, ny = (by - ay) / length, -(bx - ax) / length
        rim += [(ax + (bx - ax) * s / steps, ay + (by - ay) * s / steps, nx, ny) for s in range(steps)]
    levels = [
        (under, 0.012, 0.55),
        (under + 0.014, 0.0, 1.0),
        (under + 0.055, 0.0, 1.0),
        (under + 0.10, 0.0, 0.62),
        (deck - 0.012, 0.0, 0.22),
        (deck, 0.012, 0.20),
    ]
    rings = []
    for z, inset, share in levels:
        ring = []
        for x, y, nx, ny in rim:
            corner = abs(abs(x) - hx) < 1e-6 and (abs(y - y_front) < 1e-6 or abs(y - y_back) < 1e-6)
            n = Vector((math.copysign(0.75, x), math.copysign(0.75, y), 0)) if corner else Vector((nx, ny, 0))
            p = Vector((x, y, z))
            ring.append(p - n * (inset + bite(p) * share))
        rings.append(ring)
    m.loft(rings, STONE)
    for x in (-hx + 0.030, -0.35, 0.0, 0.35, hx - 0.030):
        m.pipe([(x, y_front + 0.028, under + 0.045), (x, y_back - 0.028, under + 0.045)], 0.009, DARK, 6)
    for k in range(13):
        y = y_front + 0.030 + (y_back - y_front - 0.06) * k / 12
        sag = -0.022 if k in (1, 2) else 0.0
        m.pipe(
            [(-hx + 0.024, y, under + 0.030 + sag), (-hx + 0.16, y, under + 0.030), (hx - 0.024, y, under + 0.030)],
            0.0065,
            DARK,
            5,
        )
    # A steel nosing along the diving edge, one end sprung loose, and a strip of matting.
    m.strap(
        [
            (-0.62, y_front - 0.006, deck - 0.016),
            (0.10, y_front - 0.006, deck - 0.016),
            (0.36, y_front - 0.030, deck - 0.012),
        ],
        0.045,
        0.006,
        (0, 0, 1),
        IRON,
    )
    m.box((-0.42, y_front + 0.05, deck - 0.002), (0.42, y_back - 0.12, deck + 0.007), DARK, bevel=0.003)
    for y in (y_front + 0.07, -0.2, y_back - 0.14):
        m.box((-0.43, y - 0.014, deck), (0.43, y + 0.014, deck + 0.0105), IRON, bevel=0.002)

    # Rails: posts on flanges, two runs a side, returned across the back up to the ladder gap.
    for side in (-1, 1):
        x = side * 0.625
        for z, r in ((deck + 1.0, 0.021), (deck + 0.52, 0.015)):
            start = [(x, -1.088, z)] if z < deck + 0.9 else [(x, -1.16, deck + 0.03), (x, -1.02, z)]
            # The top run turns down to meet the ladder; the lower one ends against it.
            end = side * 0.27
            down = [(end, 1.195, z)] if z < deck + 0.9 else [(end, 1.19, 3.62), (end, 1.21, 2.86)]
            sway = 0.035 if side < 0 else 0.0
            m.pipe(
                [
                    *start,
                    (x - sway, -0.2, z - sway * 0.4),
                    (x, 1.03, z),
                    (side * 0.27, 1.03, z),
                    *down,
                ],
                r,
                IRON,
                10 if r > 0.02 else 8,
                bend=0.10,
            )
        for y in (-0.42, 0.32, 1.03):
            m.pipe([(x, y, deck), (x, y, deck + 0.99)], 0.0185, IRON, 8)
        for y in (-1.16, -0.42, 0.32, 1.03):
            m.lathe([(0.050, -0.002), (0.048, 0.009), (0.028, 0.011), (0.026, 0.034)], (x, y, deck), IRON, 10)
            for a in (45, 165, 285):
                c, s = math.cos(math.radians(a)), math.sin(math.radians(a))
                m.bolt((x + 0.038 * c, y + 0.038 * s, deck + 0.009), (0, 0, 1), 0.007)

    # The ladder: raked strings of flat bar, treads of folded plate, held off the slab by brackets.
    foot_y, head_y = 1.86, 1.21
    rake = Vector((0, head_y - foot_y, 2.90)).normalized()
    for side in (-1, 1):
        a, b = Vector((side * 0.27, foot_y, 0.0)), Vector((side * 0.27, head_y, 2.90))
        m.strap([a, b], 0.075, 0.011, rake.cross(Vector((1, 0, 0))), IRON)
        m.box((side * 0.27 - 0.05, foot_y - 0.06, 0), (side * 0.27 + 0.05, foot_y + 0.06, 0.01), IRON, bevel=0.003)
        for dy in (-0.042, 0.042):
            m.bolt((side * 0.27 + side * 0.028, foot_y + dy, 0.01), (0, 0, 1), 0.009)
        m.strap([(side * 0.27, head_y + 0.02, 2.88), (side * 0.27, y_back - 0.01, 2.88)], 0.06, 0.010, (0, 0, 1), IRON)
        grip = [
            a + rake * 0.75 + Vector((0, 0.02, 0)),
            a + rake * 0.78 + Vector((side * 0.03, 0.17, 0.0)),
            b + Vector((side * 0.03, 0.17, -0.40)),
            b + Vector((0, 0.02, -0.33)),
        ]
        m.pipe(grip, 0.014, IRON, 8, bend=0.07)
    for k in range(1, 11):
        z = 2.90 * k / 11
        y = foot_y + (head_y - foot_y) * k / 11
        tilt = turn(7 if k == 4 else 0, "Y", (-0.26, y, z))
        m.strap([tilt @ Vector(p) for p in ((-0.262, y, z), (0.262, y, z))], 0.105, 0.007, (0, 1, 0), IRON)
        m.box((-0.262, y + 0.046, z - 0.026), (0.262, y + 0.053, z + 0.001), IRON, transform=tilt)
        for g in range(2):
            m.box(
                (-0.24, y - 0.030 + 0.034 * g, z + 0.003),
                (0.24, y - 0.022 + 0.034 * g, z + 0.0065),
                IRON,
                transform=tilt,
            )
    m.colliders += [
        ((-0.74, -0.60, 0), (0.74, 1.0, 0.14)),
        ((-0.62, -0.46, 0), (-0.38, 0.86, 2.4)),
        ((0.38, -0.46, 0), (0.62, 0.86, 2.4)),
        ((-0.62, -1.0, 2.4), (0.62, 0.95, under)),
        ((-hx, y_front, under), (hx, y_back, deck)),
        ((-0.65, -1.18, deck), (-0.60, 1.05, deck + 1.02)),
        ((0.60, -1.18, deck), (0.65, 1.05, deck + 1.02)),
        ((-0.65, 1.0, deck), (-0.27, 1.06, deck + 1.02)),
        ((0.27, 1.0, deck), (0.65, 1.06, deck + 1.02)),
    ]
    m.hulls.append([(x, y, z) for x in (-0.28, 0.28) for y, z in ((1.92, 0), (1.80, 0), (1.16, 2.92), (1.28, 2.92))])
    return m


# --- wall pieces ---------------------------------------------------------------------------------------------


def clock(name: str, seed: int) -> Props:
    """The hall clock, stopped at 4:47: origin at the dial's middle on the wall."""
    m = Props(name)
    rng = random.Random(seed)
    face_y, radius = 0.085, 0.545
    case = [
        (0.50, 0.0),
        (0.585, 0.0),
        (0.60, 0.012),
        (0.60, 0.050),
        (0.625, 0.060),
        (0.648, 0.082),
        (0.650, 0.102),
        (0.636, 0.122),
        (0.612, 0.128),
        (0.606, 0.118),
        (0.594, 0.118),
        (0.588, 0.140),
        (0.566, 0.146),
        (0.552, 0.138),
        (0.548, 0.112),
        (0.546, face_y - 0.003),
        (0.50, face_y - 0.004),
    ]
    m.lathe(case, (0, 0, 0), IRON, 56, (0, 1, 0))
    dome = [(radius, face_y), (0.46, face_y + 0.004), (0.30, face_y + 0.007), (0.05, face_y + 0.008)]
    m.lathe(dome, (0, 0, 0), ENAMEL, 40, (0, 1, 0))
    dial = facing(face_y + 0.0035)
    for minute in range(60):
        spin = dial @ Matrix.Rotation(-2 * math.pi * minute / 60, 4, "Z")
        if minute % 15 == 0:
            continue
        if minute % 5 == 0:
            m.slab([(-0.013, 0.375), (0.013, 0.375), (0.019, 0.478), (-0.019, 0.478)], spin, 0.008, IRON)
        m.slab([(-0.0032, 0.492), (0.0032, 0.492), (0.0032, 0.518), (-0.0032, 0.518)], spin, 0.004, IRON)
    for text, u, v in (("12", 0, 0.415), ("3", 0.425, 0), ("6", 0, -0.415), ("9", -0.425, 0)):
        lettering(m, text, 0.135, dial @ shift(u, v, 0), 0.008, IRON, 0.16)
    ring = [(0.486, 0.0), (0.488, 0.0022), (0.484, 0.0022), (0.482, 0.0)]
    m.sweep(
        [(a - 0.485, b) for a, b in ring],
        [
            (0.485 * math.cos(2 * math.pi * k / 48), face_y + 0.002, 0.485 * math.sin(2 * math.pi * k / 48))
            for k in range(48)
        ],
        (0, 1, 0),
        IRON,
        closed_path=True,
    )
    # Hands: spade hour hand, long tapering minute hand, a cap on the arbor.
    hour, minute = 360 * (4 + 47 / 60) / 12, 360 * 47 / 60
    pointer = facing(face_y + 0.018) @ Matrix.Rotation(-math.radians(hour), 4, "Z")
    m.slab(
        [(-0.013, -0.07), (0.013, -0.07), (0.010, 0.15), (0.034, 0.215), (0.0, 0.325), (-0.034, 0.215), (-0.010, 0.15)],
        pointer,
        0.004,
        IRON,
        0.001,
    )
    pointer = facing(face_y + 0.026) @ Matrix.Rotation(-math.radians(minute), 4, "Z")
    m.slab(
        [(-0.016, -0.13), (0.016, -0.13), (0.011, 0.0), (0.006, 0.465), (0.0, 0.48), (-0.006, 0.465), (-0.011, 0.0)],
        pointer,
        0.0035,
        IRON,
        0.001,
    )
    m.lathe(
        [(0.030, 0.0), (0.030, 0.028), (0.022, 0.034), (0.010, 0.036)], (0, face_y + 0.006, 0), BRASS, 14, (0, 1, 0)
    )
    # Glass, struck low on the reader's right: cracks run from the blow to the rim, two splinters have dropped out.
    hit = Vector((0.20, -0.17))
    rays = 13
    angles = [2 * math.pi * (k + rng.uniform(-0.32, 0.32)) / rays for k in range(rays)]
    reach = 0.549

    def rim(angle: float) -> Vector:
        d = Vector((math.cos(angle), math.sin(angle)))
        b = hit.dot(d)
        return hit + d * (-b + math.sqrt(b * b - hit.length_squared + reach * reach))

    jag = [
        [(rng.uniform(0.25, 0.42), rng.uniform(-0.02, 0.02)), (rng.uniform(0.6, 0.75), rng.uniform(-0.025, 0.025))]
        for _ in range(rays)
    ]

    def crack(k: int) -> list[Vector]:
        end = rim(angles[k])
        run = end - hit
        side = Vector((-run.y, run.x)).normalized()
        return [hit + run * t + side * off for t, off in jag[k]] + [end]

    for k in range(rays):
        j = (k + 1) % rays
        a, b = crack(k), crack(j)
        # Polar angles round the dial's own centre, for the shard's edge under the bezel.
        p0, p1 = math.atan2(a[-1].y, a[-1].x), math.atan2(b[-1].y, b[-1].x)
        sweep = (p1 - p0) % (2 * math.pi)
        arc = [
            Vector((reach * math.cos(p0 + sweep * s / 5), reach * math.sin(p0 + sweep * s / 5))) for s in range(1, 5)
        ]
        inner, outer = [a[0], a[1], b[1], b[0]], [a[1], a[2], *arc, b[2], b[1]]
        pieces = [[hit, a[0], b[0]], inner, outer]
        for part, outline in enumerate(pieces):
            if part == 0 or (part == 1 and k in (2, 3, 4)) or (part == 2 and k == 3):
                continue
            mid = sum(outline, Vector((0.0, 0.0))) / len(outline)
            shrunk = [mid + (p - mid) * (1 - 0.0009 / max(0.02, (p - mid).length)) for p in outline]
            tilt = Matrix.Rotation(rng.uniform(-0.007, 0.007), 4, "X") @ Matrix.Rotation(
                rng.uniform(-0.007, 0.007), 4, "Y"
            )
            place = facing(0.1255) @ shift(mid.x, mid.y, 0) @ tilt @ shift(-mid.x, -mid.y, 0)
            m.slab([(p.x, p.y) for p in shrunk], place, 0.003, GLASS)
    # The bracket: an angle shelf on two scrolled straps, pinned to the wall; the feed comes down in conduit.
    m.box((-0.34, 0.0, -0.668), (0.34, 0.12, -0.656), IRON, bevel=0.003)
    m.box((-0.34, 0.0, -0.735), (0.34, 0.010, -0.660), IRON, bevel=0.003)
    for side in (-1, 1):
        x = side * 0.24
        scroll = [
            (x, 0.105, -0.668),
            (x, 0.112, -0.70),
            (x, 0.095, -0.735),
            (x, 0.060, -0.765),
            (x, 0.030, -0.805),
            (x, 0.022, -0.850),
            (x, 0.040, -0.880),
            (x, 0.066, -0.872),
            (x, 0.070, -0.846),
            (x, 0.052, -0.838),
        ]
        m.strap(scroll, 0.032, 0.007, (1, 0, 0), IRON)
        m.box((x - 0.022, 0, -0.875), (x + 0.022, 0.010, -0.72), IRON, bevel=0.003)
        m.bolt((x, 0.010, -0.745), (0, 1, 0), 0.010)
        m.bolt((x, 0.010, -0.862), (0, 1, 0), 0.009)
        m.bolt((side * 0.31, 0.010, -0.70), (0, 1, 0), 0.011)
    m.pipe([(0, 0.030, 0.58), (0, 0.030, 1.05)], 0.011, METAL, 8)
    m.lathe([(0.018, -0.02), (0.018, 0.02)], (0, 0.030, 0.655), METAL, 8)
    m.box((-0.028, 0.0, 0.85), (0.028, 0.044, 0.868), METAL, bevel=0.003)
    m.colliders.append(((-0.65, 0, -0.88), (0.65, 0.145, 0.65)))
    return m


LETTERS = "HALCYON BATHS"
CAP = 0.42


def letters(name: str) -> Props:
    """HALCYON BATHS in cast bronze letters on pins, origin under the middle of the line, on its baseline. The T is
    gone from its pins; the N has swung down from its last one."""
    m = Props(name)
    weight, tracking, thick, off = 0.165, 0.31, 0.034, 0.028
    width, placed = set_line(LETTERS, weight, tracking)
    for index, (char, x, w) in enumerate(placed):
        if char == " ":
            continue
        shapes = [[(px * CAP, py * CAP) for px, py in outline] for outline in glyph(char, weight)[1]]
        frame = facing(off) @ shift((x - width / 2) * CAP, 0, 0)
        pins = _pins(char, w, weight)
        hanging, gone = char == "N", char == "T"
        if hanging:
            pin = pins[0]
            middle = Vector((w * CAP / 2, CAP / 2))
            arm = middle - Vector(pin)
            swing = math.atan2(-1, 0) - math.atan2(arm.y, arm.x)  # until its weight hangs under the pin
            swung = (
                frame
                @ shift(pin[0], pin[1], 0)
                @ Matrix.Rotation(swing * 0.93, 4, "Z")
                @ Matrix.Rotation(0.05, 4, "X")
                @ shift(-pin[0], -pin[1], 0)
            )
            m.cutout(shapes, swung, thick, BRASS, 0.0045)
        elif not gone:
            lean = Matrix.Rotation(math.radians((-0.5, 0.35, 0.0, -0.3, 0.5)[index % 5]), 4, "Z")
            m.cutout(shapes, frame @ lean, thick, BRASS, 0.0045)
        for k, (u, v) in enumerate(pins):
            at = frame @ Vector((u, v, 0))
            length = off + 0.002
            end = Vector((at.x, length, at.z))
            if gone or (hanging and k > 0):  # bare studs, bent down by what tore off them
                m.pipe(
                    [(at.x, 0, at.z), (at.x, 0.022, at.z), (at.x + 0.002, 0.040, at.z - 0.010 - 0.006 * (k % 2))],
                    0.0058,
                    IRON,
                    6,
                )
            else:
                m.pipe([(at.x, 0, at.z), end], 0.0065, IRON, 6)
            m.lathe([(0.0145, 0.0), (0.0135, 0.004), (0.0065, 0.006)], (at.x, 0, at.z), IRON, 8, (0, 1, 0))
    return m


def _pins(char: str, width: float, weight: float) -> list[Point2]:
    """Where a letter is pinned, in meters from its left foot: always behind metal."""
    h = weight / 2
    spots: dict[str, list[Point2]] = {
        "H": [(h, 0.85), (width - h, 0.85), (h, 0.15), (width - h, 0.15)],
        "A": [(width / 2, 0.88), (0.15, 0.15), (width - 0.15, 0.15)],
        "L": [(h, 0.85), (h, 0.10), (width - 0.1, h)],
        "C": [(0.5, 1 - h), (0.5, h), (h, 0.5)],
        "Y": [(0.13, 0.92), (width - 0.13, 0.92), (width / 2, 0.12)],
        "O": [(0.5, 1 - h), (0.5, h), (h, 0.5), (1 - h, 0.5)],
        "N": [(width - h, 0.90), (h, 0.88), (h, 0.12), (width - h, 0.12)],
        "B": [(h, 0.88), (h, 0.12), (width - h - 0.01, 0.30)],
        "T": [(0.12, 1 - h), (width - 0.12, 1 - h), (width / 2, 0.12)],
        "S": [(width / 2, 1 - h), (width / 2, h), (width / 2, 0.525)],
    }
    return [(u * CAP, v * CAP) for u, v in spots[char]]


def wall_lamp(name: str) -> Props:
    """A swan-neck lamp: origin at its wall plate's middle, the shade out over the deck and knocked askew."""
    m = Props(name)
    m.lathe(
        [(0.062, 0.0), (0.062, 0.008), (0.052, 0.014), (0.030, 0.020), (0.024, 0.045)], (0, 0, 0), IRON, 16, (0, 1, 0)
    )
    for a in (30, 150, 270):
        c, s = math.cos(math.radians(a)), math.sin(math.radians(a))
        m.bolt((0.047 * c, 0.014, 0.047 * s), (0, 1, 0), 0.007)
    neck = [
        (0, 0.03, 0),
        (0, 0.10, 0.005),
        (0, 0.15, 0.10),
        (0, 0.21, 0.20),
        (0, 0.31, 0.235),
        (0, 0.405, 0.18),
        (0, 0.42, 0.075),
    ]
    m.pipe(neck, 0.0125, IRON, 10, bend=0.2, steps=4)
    m.strap([(0, 0.02, -0.045), (0, 0.075, -0.010), (0, 0.140, 0.080)], 0.018, 0.004, (1, 0, 0), IRON)
    head = Props("head")
    head.lathe(
        [(0.016, 0.03), (0.024, 0.026), (0.026, 0.0), (0.036, -0.006), (0.036, -0.050), (0.030, -0.056)],
        (0, 0, 0),
        IRON,
        14,
    )
    shade = [
        (0.034, -0.030),
        (0.060, -0.040),
        (0.105, -0.066),
        (0.150, -0.104),
        (0.176, -0.142),
        (0.182, -0.150),
        (0.180, -0.156),
        (0.174, -0.153),
        (0.146, -0.110),
        (0.101, -0.072),
        (0.056, -0.046),
        (0.030, -0.040),
    ]
    head.lathe(shade, (0, 0, 0), ENAMEL, 40)
    bulb = [
        (0.014, -0.050),
        (0.015, -0.070),
        (0.027, -0.092),
        (0.032, -0.113),
        (0.028, -0.134),
        (0.015, -0.146),
        (0.003, -0.149),
    ]
    head.lathe(bulb, (0, 0, 0), GLASS, 14)
    head.lathe([(0.0165, -0.046), (0.0165, -0.072)], (0, 0, 0), BRASS, 12)
    # The guard: hoops and ribs of wire, one rib sprung out of its hoop.
    rib = [(0.040, -0.048), (0.066, -0.075), (0.074, -0.115), (0.064, -0.158), (0.036, -0.186), (0.0, -0.194)]
    for k in range(6):
        a = math.pi * k / 3
        out = 1.35 if k == 1 else 1.0
        points = [
            (r * (out if 1 < i < 5 else 1) * math.cos(a), r * (out if 1 < i < 5 else 1) * math.sin(a), z)
            for i, (r, z) in enumerate(rib)
        ]
        head.pipe(points, 0.0021, METAL, 5)
    for r, z in ((0.041, -0.050), (0.0755, -0.115), (0.050, -0.174)):
        head.pipe(
            [(r * math.cos(math.pi * k / 9), r * math.sin(math.pi * k / 9), z) for k in range(18)],
            0.0023,
            METAL,
            5,
            closed=True,
        )
    m.stamp(
        head,
        shift(0, 0.42, 0.058) @ Matrix.Rotation(math.radians(9), 4, "Y") @ Matrix.Rotation(math.radians(-6), 4, "X"),
    )
    return m


# --- joinery -------------------------------------------------------------------------------------------------


def framed_panel(
    m: Props,
    size: tuple[float, float],
    rows: Sequence[tuple[float, float]],
    thick: float,
    stile: float,
    columns: int = 1,
    both: bool = True,
    skip: Callable[[int, int], bool] | None = None,
) -> None:
    """A panelled frame in the XZ plane, X 0..width, Z 0..height, Y centred on 0: stiles, rails, and in each opening a
    panel held by a moulding. ``rows`` are the (bottom, top) of the panel openings."""
    width, height = size
    half = thick / 2
    for x in (0.0, width - stile):
        m.box((x, -half, 0), (x + stile, half, height), JOINERY, bevel=0.0035)
    edges = [0.0, *[z for row in rows for z in row], height]
    for z0, z1 in zip(edges[::2], edges[1::2], strict=True):
        m.box((stile - 0.001, -half + 0.0006, z0), (width - stile + 0.001, half - 0.0006, z1), JOINERY, bevel=0.003)
    inner = width - 2 * stile
    muntin = stile * 0.85
    cell = (inner - muntin * (columns - 1)) / columns
    for r, (z0, z1) in enumerate(rows):
        for c in range(columns):
            x0 = stile + c * (cell + muntin)
            if c:
                m.box((x0 - muntin, -half + 0.0006, z0 - 0.001), (x0, half - 0.0006, z1 + 0.001), JOINERY, bevel=0.003)
            if skip and skip(r, c):
                continue
            m.box((x0 - 0.004, -0.005, z0 - 0.004), (x0 + cell + 0.004, 0.005, z1 + 0.004), JOINERY)
            loop = [(x0, 0, z0), (x0 + cell, 0, z0), (x0 + cell, 0, z1), (x0, 0, z1)]
            for face in (-1, 1) if both else (1,):
                bead = [(0.0, 0.004), (0.022, 0.004), (0.016, half * 0.55), (0.0, half * 0.92)]
                m.sweep([(a, face * b) for a, b in bead], loop, (0, 1, 0), JOINERY, closed_path=True, smooth=False)


def louvred_door(width: float, height: float, seed: int, broken: int = -1) -> Props:
    """A half door: a stout frame with raking slats above and a short panel below. X 0..width from the hinge side."""
    m = Props("door")
    rng = random.Random(seed)
    stile, half = 0.072, 0.017
    split = 0.46
    for x in (0.0, width - stile):
        m.box((x, -half, 0), (x + stile, half, height), JOINERY, bevel=0.0035)
    for z0, z1 in ((0, 0.10), (split - 0.04, split + 0.04), (height - 0.075, height)):
        m.box((stile - 0.001, -half + 0.0006, z0), (width - stile + 0.001, half - 0.0006, z1), JOINERY, bevel=0.003)
    m.box((stile - 0.004, -0.005, 0.096), (width - stile + 0.004, 0.005, split - 0.036), JOINERY)
    loop = [(stile, 0, 0.10), (width - stile, 0, 0.10), (width - stile, 0, split - 0.04), (stile, 0, split - 0.04)]
    for face in (-1, 1):
        m.sweep(
            [(a, face * b) for a, b in ((0.0, 0.004), (0.018, 0.004), (0.0, 0.015))],
            loop,
            (0, 1, 0),
            JOINERY,
            closed_path=True,
            smooth=False,
        )
    low, high = split + 0.04, height - 0.075
    count = round((high - low) / 0.045)
    for k in range(count):
        z = low + (high - low) * (k + 0.5) / count
        lean = shift(width / 2, 0, z) @ Matrix.Rotation(math.radians(38 + rng.uniform(-2, 2)), 4, "X")
        span = width / 2 - stile + 0.002
        if k == broken:
            m.box(
                (-span, -0.024, -0.004),
                (-span * 0.25, 0.024, 0.004),
                JOINERY,
                transform=lean @ turn(7, "Y", (-span, 0, 0)),
            )
            continue
        if k == broken + 1 and broken >= 0:
            continue
        m.box((-span, -0.024, -0.004), (span, 0.024, 0.004), JOINERY, transform=lean)
    # A ring pull and a bolt.
    m.box((width - 0.055, half, height * 0.55), (width - 0.018, half + 0.003, height * 0.55 + 0.10), BRASS, bevel=0.001)
    m.pipe(
        [
            (width - 0.036, half + 0.002, height * 0.55 + 0.018),
            (width - 0.036, half + 0.028, height * 0.55 + 0.022),
            (width - 0.036, half + 0.028, height * 0.55 + 0.078),
            (width - 0.036, half + 0.002, height * 0.55 + 0.082),
        ],
        0.0045,
        BRASS,
        6,
        bend=0.012,
        steps=2,
    )
    return m


def cubicles(name: str, seed: int) -> Props:
    """Three changing cubicles in a row, doors to +Y: panelled partitions on iron shoes, a cornice with numbered
    plates, benches and hooks inside. The middle door hangs from its lower hinge."""
    m = Props(name)
    rng = random.Random(seed)
    length, deep, top, lift = 2.70, 1.0, 2.10, 0.13
    pitch = length / 3
    front, back = deep / 2, -deep / 2
    post = 0.055
    for k in range(4):  # partitions
        x = -length / 2 + pitch * k
        x = min(max(x, -length / 2 + 0.02), length / 2 - 0.02)
        side = Props("side")
        framed_panel(side, (deep - post, top - lift - 0.10), ((0.12, 0.86), (0.95, 1.78)), 0.034, 0.085)
        m.stamp(side, shift(x, back, lift) @ Matrix.Rotation(math.radians(90), 4, "Z"))
        for y in (back + 0.05, front - post / 2):
            m.lathe([(0.032, 0.0), (0.030, 0.008), (0.013, 0.016), (0.013, lift + 0.012)], (x, y, 0), IRON, 10)
        m.box((x - post / 2, front - post, lift - 0.01), (x + post / 2, front, top), JOINERY, bevel=0.005)
    for k in range(3):  # backs
        x = -length / 2 + pitch * k + 0.02
        panel = Props("back")
        framed_panel(
            panel,
            (pitch - 0.04, top - lift - 0.10),
            ((0.12, 0.86), (0.95, 1.78)),
            0.030,
            0.080,
            columns=2,
            skip=lambda r, c, k=k: (k, r, c) == (2, 0, 1),
            both=False,
        )
        m.stamp(panel, shift(x, back + 0.016, lift))
        if k == 2:  # its lost panel leans in the corner
            m.box(
                (0, -0.005, 0),
                (0.29, 0.005, 0.74),
                JOINERY,
                transform=shift(1.02, back + 0.17, 0.02)
                @ Matrix.Rotation(math.radians(8), 4, "X")
                @ Matrix.Rotation(math.radians(6), 4, "Y"),
            )
    # Head: a fascia along the front under a small cornice, a plain rail along the back.
    m.box((-length / 2, front - 0.042, top - 0.21), (length / 2, front - 0.012, top - 0.005), JOINERY, bevel=0.003)
    m.box((-length / 2, back, top - 0.10), (length / 2, back + 0.04, top), JOINERY, bevel=0.003)
    crown = [
        (0.0, 0.0),
        (0.012, 0.004),
        (0.016, 0.022),
        (0.034, 0.040),
        (0.050, 0.046),
        (0.050, 0.064),
        (-0.05, 0.064),
        (-0.05, 0.0),
    ]
    m.sweep(
        [(-a, b) for a, b in crown],
        [
            (-length / 2 - 0.02, back, top - 0.012),
            (-length / 2 - 0.02, front - 0.005, top - 0.012),
            (length / 2 + 0.02, front - 0.005, top - 0.012),
            (length / 2 + 0.02, back, top - 0.012),
        ],
        (0, 0, 1),
        JOINERY,
        smooth=False,
    )
    for k in range(3):
        mid = -length / 2 + pitch * (k + 0.5)
        # Numbers run left to right for a reader in front.
        number = str(16 - k)
        droop = Matrix.Rotation(math.radians(-14 if k == 2 else 0), 4, "Z")
        plate = facing(front - 0.012) @ shift(-mid, top - 0.112, 0) @ droop
        oval = [(0.062 * math.cos(2 * math.pi * s / 20), 0.044 * math.sin(2 * math.pi * s / 20)) for s in range(20)]
        m.slab(oval, plate, 0.004, ENAMEL, 0.0015)
        lettering(m, number, 0.046, plate @ shift(0, 0, 0.0038), 0.0012, IRON, 0.18)
        for u in (-0.052, 0.052):
            if k == 2 and u > 0:
                continue
            m.rivets([plate @ Vector((u, 0, 0.0038))], (0, 1, 0), 0.0045, METAL)
        # Bench: two bearers, three slats; the middle one has dropped at one end.
        for x in (mid - pitch / 2 + 0.024, mid + pitch / 2 - 0.056):
            m.box((x, back + 0.04, 0.385), (x + 0.032, back + 0.42, 0.430), JOINERY, bevel=0.003)
        for s in range(3):
            y = back + 0.095 + 0.125 * s
            tilt = turn(rng.uniform(-0.4, 0.4), "Z", (mid, y, 0))
            if k == 1 and s == 2:
                tilt = turn(13, "Y", (mid - pitch / 2 + 0.04, y, 0.43)) @ turn(-3, "Z", (mid - pitch / 2, y, 0))
            m.box(
                (mid - pitch / 2 + 0.028, y - 0.055, 0.430),
                (mid + pitch / 2 - 0.028, y + 0.055, 0.454),
                WOOD,
                bevel=0.005,
                transform=tilt,
            )
        # A hook rail.
        m.box((mid - 0.30, back + 0.030, 1.61), (mid + 0.30, back + 0.050, 1.70), JOINERY, bevel=0.004)
        for x in (mid - 0.2, mid, mid + 0.2):
            if (k, x) == (0, mid):
                m.rivets([(x, back + 0.050, 1.665), (x, back + 0.050, 1.635)], (0, 1, 0), 0.004, IRON)
                continue
            m.disc((x, back + 0.050, 1.655), (0, 1, 0), 0.019, 0.004, BRASS, 8)
            y = back + 0.052
            m.pipe([(x, y, 1.66), (x, y + 0.045, 1.655), (x, y + 0.062, 1.705)], 0.0045, BRASS, 5, bend=0.03, steps=2)
            m.pipe([(x, y, 1.65), (x, y + 0.022, 1.615), (x, y + 0.040, 1.640)], 0.0042, BRASS, 5, bend=0.02, steps=2)
    # Doors, hinged on their +X post (a reader's left).
    wide, high, base = pitch - post - 0.012, 1.42, 0.34
    for k in range(3):
        hinge_x = -length / 2 + pitch * (k + 1) - post / 2 - 0.006
        if k == 2:
            hinge_x -= 0.008
        door = louvred_door(wide - (0.012 if k in (0, 2) else 0), high, seed + k, broken=9 if k == 0 else -1)
        hung = shift(hinge_x, front - 0.026, base) @ Matrix.Rotation(math.pi, 4, "Z")
        swing = {2: 4.0, 1: 21.0, 0: 58.0}[k]
        opened = hung @ Matrix.Rotation(math.radians(-swing), 4, "Z") @ Matrix.Diagonal((1, -1, 1, 1))
        if k == 1:  # the top hinge has torn out: the door has pivoted on the lower one until its corner met the floor
            opened = opened @ turn(18.5, "Y", (0.0, 0, 0.20)) @ turn(-3, "X", (0, 0, 0.2))
        _mirror_faces(door)
        m.stamp(door, opened)
        for index, z in enumerate((0.20, high - 0.20)):
            if k == 1 and index == 1:
                m.box(
                    (hinge_x + 0.002, front - 0.030, base + z - 0.045),
                    (hinge_x + 0.006, front + 0.028, base + z + 0.045),
                    IRON,
                    bevel=0.001,
                    transform=turn(-35, "Z", (hinge_x, front, 0)) @ turn(8, "X", (hinge_x, front, base + z)),
                )
                continue
            m.pipe(
                [
                    (hinge_x + 0.002, front + 0.002, base + z - 0.045),
                    (hinge_x + 0.002, front + 0.002, base + z + 0.045),
                ],
                0.006,
                IRON,
                6,
            )
            m.box(
                (hinge_x + 0.004, front - 0.002, base + z - 0.045),
                (hinge_x + 0.034, front + 0.0025, base + z + 0.045),
                IRON,
            )
            m.rivets([(hinge_x + 0.022, front + 0.002, base + z + dz) for dz in (-0.03, 0.03)], (0, 1, 0), 0.004, METAL)
    for k in range(4):
        x = min(max(-length / 2 + pitch * k, -length / 2 + 0.02), length / 2 - 0.02)
        m.colliders.append(((x - 0.02, back, 0), (x + 0.02, front, top)))
    m.colliders += [
        ((-length / 2, back, 0), (length / 2, back + 0.04, top)),
        ((-length / 2, back, 0.38), (length / 2, back + 0.42, 0.455)),
        ((length / 2 - pitch, front - 0.05, base), (length / 2, front, base + high)),
    ]
    return m


def _mirror_faces(m: Props) -> None:
    """Turns every face over, for a part that is about to be mirrored."""
    bmesh.ops.reverse_faces(m.bm, faces=m.bm.faces[:])


def door_leaf(width: float, height: float, seed: int, lead: bool) -> Props:
    """A panelled leaf with four wired lights: X 0..width from the hinges, room side +Y, 46 mm thick."""
    m = Props("leaf")
    rng = random.Random(seed)
    half, stile = 0.023, 0.105
    lock, split = 0.92, 1.10  # the lock rail
    head = height - 0.12
    for x in (0.0, width - stile):
        m.box((x, -half, 0.006), (x + stile, half, height), JOINERY, bevel=0.004)
    for z0, z1 in ((0.006, 0.24), (lock, split), (head, height)):
        m.box((stile - 0.001, -half + 0.0006, z0), (width - stile + 0.001, half - 0.0006, z1), JOINERY, bevel=0.003)
    x0, x1 = stile, width - stile
    # Below: one raised and fielded panel.
    m.box((x0 - 0.004, -0.007, 0.236), (x1 + 0.004, 0.007, lock + 0.004), JOINERY)
    m.box((x0 + 0.055, 0.0, 0.24 + 0.055), (x1 - 0.055, 0.016, lock - 0.055), JOINERY, bevel=0.008)
    loop = [(x0, 0, 0.24), (x1, 0, 0.24), (x1, 0, lock), (x0, 0, lock)]
    bead = [
        (0.0, 0.005),
        (0.030, 0.005),
        (0.026, 0.014),
        (0.014, 0.018),
        (0.008, half + 0.005),
        (-0.006, half + 0.005),
        (-0.006, half - 0.002),
    ]
    m.sweep(bead, loop, (0, 1, 0), JOINERY, closed_path=True, smooth=False)
    # Above: four lights, glazing bars with a bead round each.
    bar = 0.030
    mid_x, mid_z = (x0 + x1) / 2, (split + head) / 2
    m.box((mid_x - bar / 2, -half + 0.004, split), (mid_x + bar / 2, half - 0.004, head), JOINERY, bevel=0.003)
    m.box((x0, -half + 0.0046, mid_z - bar / 2), (x1, half - 0.0046, mid_z + bar / 2), JOINERY, bevel=0.003)
    lights = [(x0, mid_x - bar / 2), (mid_x + bar / 2, x1)]
    levels = [(split, mid_z - bar / 2), (mid_z + bar / 2, head)]
    for index, ((a, b), (c, d)) in enumerate(itertools.product(lights, levels)):
        loop = [(a, 0, c), (b, 0, c), (b, 0, d), (a, 0, d)]
        m.sweep([(0.0, 0.004), (0.011, 0.004), (0.0, 0.017)], loop, (0, 1, 0), JOINERY, closed_path=True, smooth=False)
        state = {(True, 1): "broken", (True, 2): "gone", (False, 0): "broken"}.get((lead, index), "whole")
        hit = (a + (b - a) * rng.uniform(0.35, 0.65), c + (d - c) * rng.uniform(0.35, 0.65))
        _wired_light(m, (a, b, c, d), state, hit, rng)
    # Brass: push plate, kicking plate, a D handle with its roses, hinges.
    px = width - stile / 2
    m.box((px - 0.036, half - 0.001, 1.13), (px + 0.036, half + 0.0025, 1.43), BRASS, bevel=0.0012)
    m.rivets([(px + dx, half + 0.0022, z) for dx in (-0.026, 0.026) for z in (1.142, 1.418)], (0, 1, 0), 0.004, BRASS)
    m.box((0.03, half - 0.001, 0.03), (width - 0.03, half + 0.002, 0.205), BRASS, bevel=0.001)
    m.rivets(
        [(0.045 + (width - 0.09) * k / 4, half + 0.0018, z) for k in range(5) for z in (0.045, 0.19)],
        (0, 1, 0),
        0.004,
        BRASS,
    )
    m.pipe(
        [(px, half, 0.80), (px, half + 0.052, 0.805), (px, half + 0.052, 1.045), (px, half, 1.05)],
        0.0085,
        BRASS,
        8,
        bend=0.028,
        steps=3,
    )
    for z in (0.80, 1.05):
        m.lathe([(0.020, 0.0), (0.019, 0.004), (0.010, 0.007)], (px, half, z), BRASS, 10, (0, 1, 0))
    for z in (0.28, 1.30, height - 0.28):
        m.pipe([(-0.004, half + 0.004, z - 0.05), (-0.004, half + 0.004, z + 0.05)], 0.0075, BRASS, 8)
    if lead:
        m.box((width - 0.012, half - 0.001, 0.02), (width + 0.022, half + 0.010, height - 0.004), JOINERY, bevel=0.004)
    return m


def _wired_light(m: Props, box: tuple[float, float, float, float], state: str, hit: Point2, rng: random.Random) -> None:
    """Georgian wired glass: a square mesh cast in the pane. Broken, the wire holds shards round a hole."""
    a, b, c, d = box
    cu, cv = hit
    hole = {"whole": 0.0, "broken": 0.085, "gone": 9.0}[state]
    if state == "whole":
        m.box((a, -0.003, c), (b, 0.003, d), GLASS)
    elif state == "broken":
        rim = [(a, c), ((a + b) / 2, c), (b, c), (b, (c + d) / 2), (b, d), ((a + b) / 2, d), (a, d), (a, (c + d) / 2)]
        jag = []
        for x, z in rim:
            length = math.hypot(x - cu, z - cv)
            r = hole * rng.uniform(0.6, 1.5)
            jag.append((cu + (x - cu) / length * r, cv + (z - cv) / length * r))
        for k in range(8):
            j = (k + 1) % 8
            tilt = turn(rng.uniform(-0.8, 0.8), "X", (cu, 0, cv))
            m.slab(
                [rim[k], rim[j], jag[j], jag[k]],
                tilt @ Matrix(((1, 0, 0, 0), (0, 0, -1, 0.003), (0, 1, 0, 0), (0, 0, 0, 1))),
                0.006,
                GLASS,
            )
    pitch, wire = 0.0265, 0.00075
    part = bmesh.new()

    def strand(p: Point2, q: Point2) -> None:
        length = math.hypot(q[0] - p[0], q[1] - p[1])
        pieces = max(1, round(length / 0.09)) if state != "whole" else 1
        nx, nz = -(q[1] - p[1]) / length * wire, (q[0] - p[0]) / length * wire
        previous = None
        for k in range(pieces + 1):
            t = k / pieces
            x, z = p[0] + (q[0] - p[0]) * t, p[1] + (q[1] - p[1]) * t
            near = max(0.0, 1 - math.hypot(x - cu, z - cv) / 0.13) if state == "broken" else 0.0
            y = 0.0036 + 0.028 * near**1.5
            pair = [part.verts.new((x + nx, y, z + nz)), part.verts.new((x - nx, y, z - nz))]
            if previous:
                part.faces.new([previous[0], previous[1], pair[1], pair[0]])
            previous = pair

    if state != "gone":
        for k in range(1, round((b - a) / pitch)):
            strand((a + pitch * k, c), (a + pitch * k, d))
        for k in range(1, round((d - c) / pitch)):
            strand((a, c + pitch * k), (b, c + pitch * k))
    if state == "gone":  # splinters left in the putty
        for x, z, dx, dz in ((a, c, 0.07, 0.05), (b, c, -0.05, 0.13), (a, d, 0.05, -0.09), (b, d, -0.10, -0.04)):
            corner = [(x, z), (x + dx, z), (x, z + dz)]
            m.slab(corner, Matrix(((1, 0, 0, 0), (0, 0, -1, 0.003), (0, 1, 0, 0), (0, 0, 0, 1))), 0.006, GLASS)
    part.normal_update()
    for face in part.faces:
        if face.normal.y < 0:
            face.normal_flip()
    if part.faces:
        m.add(part, METAL)
    else:
        part.free()


def double_door(name: str, seed: int) -> Props:
    """The hall's street doors in a stone surround, applied to the wall face: all of it stands on +Y."""
    m = Props(name)
    half_w, height = 0.85, 2.60
    leaf_y = 0.062
    # The closing panel: right behind the leaves, so an open leaf shows dark.
    m.box((-half_w - 0.02, 0.002, 0), (half_w + 0.02, 0.012, height + 0.02), DARK)
    # Timber frame with a stop.
    for side in (-1, 1):
        lo, hi = sorted((side * (half_w - 0.002), side * (half_w + 0.055)))
        m.box((lo, 0.004, 0), (hi, 0.098, height + 0.055), JOINERY, bevel=0.004)
    m.box((-half_w - 0.05, 0.004, height + 0.004), (half_w + 0.05, 0.0975, height + 0.0545), JOINERY, bevel=0.004)
    wide = half_w - 0.005
    for side in (-1, 1):
        lead = side > 0
        leaf = door_leaf(wide - 0.002, height - 0.008, seed + side, lead)
        if side > 0:  # hinged on +X, running to -X
            _mirror_faces(leaf)
            place = (
                shift(half_w - 0.004, leaf_y, 0.004)
                @ Matrix.Rotation(math.radians(-15), 4, "Z")
                @ Matrix.Diagonal((-1, 1, 1, 1))
            )
        else:
            place = shift(-half_w + 0.004, leaf_y, 0.004)
        m.stamp(leaf, place)
    # Stone: a moulded architrave on plinth blocks, a frieze with a reeded tablet, a hood on consoles.
    out = half_w + 0.055
    section = [
        (0.0, 0.0),
        (0.0, 0.110),
        (0.010, 0.118),
        (0.055, 0.118),
        (0.062, 0.128),
        (0.110, 0.128),
        (0.118, 0.142),
        (0.140, 0.158),
        (0.165, 0.160),
        (0.180, 0.150),
        (0.180, 0.0),
    ]
    path = [(out, 0, 0.27), (out, 0, height + 0.055), (-out, 0, height + 0.055), (-out, 0, 0.27)]
    m.sweep([(-a, b) for a, b in section], path, (0, 1, 0), STONE, smooth=False)
    for side in (-1, 1):
        lo, hi = sorted((side * (out - 0.004), side * (out + 0.195)))
        m.worn_box((lo, 0.0, -0.06), (hi, 0.178, 0.30), STONE, radius=0.010, chip=0.030, seed=seed + side)
    z = height + 0.235
    m.worn_box(
        (-out - 0.18, 0.0, z - 0.004), (out + 0.18, 0.105, z + 0.25), STONE, radius=0.006, chip=0.02, seed=seed + 5
    )
    reeds = [(-0.40, 0.0)]
    for k in range(9):
        a, b = -0.40 + 0.80 * k / 9, -0.40 + 0.80 * (k + 1) / 9
        reeds += [(a + 0.004, 0.0), ((a + b) / 2 - 0.022, 0.019), ((a + b) / 2 + 0.022, 0.019), (b - 0.004, 0.0)]
    reeds += [(0.40, 0.0), (0.40, -0.02), (-0.40, -0.02)]
    m.slab(reeds, Matrix(((1, 0, 0, 0), (0, 1, 0, 0.106), (0, 0, 1, z + 0.045), (0, 0, 0, 1))), 0.16, STONE)
    hood = [
        (0.0, 0.0),
        (0.112, 0.0),
        (0.118, 0.018),
        (0.150, 0.034),
        (0.200, 0.040),
        (0.214, 0.062),
        (0.250, 0.070),
        (0.256, 0.078),
        (0.256, 0.128),
        (0.240, 0.136),
        (0.0, 0.165),
    ]
    steps = 64
    rings = []
    for k in range(steps + 1):
        x = (-out - 0.25) + 2 * (out + 0.25) * k / steps
        lost = max(0.0, noise2(x * 8.3, 3.0, seed) * 0.6 + noise2(x * 29, 9.0, seed) * 0.4 - 0.68) * 0.40
        if abs(x - 0.62) < 0.13:  # a length of the drip has fallen
            lost = max(lost, 0.075 * min(1.0, (0.13 - abs(x - 0.62)) * 25) * (0.7 + 0.6 * noise2(x * 40, 2.0, seed)))
        ring = []
        for a, b in hood:
            grit = 0.010 * (noise2(x * 31, a * 60 + b * 40, seed + 3) - 0.5) if lost > 0.01 and a > 0.15 else 0.0
            ring.append((x, a - lost * max(0.0, (a - 0.12) / 0.136) + grit, z + 0.25 + b))
        rings.append(ring)
    m.loft(rings, STONE)
    for side in (-1, 1):  # consoles
        x = side * (out + 0.095)
        scroll = [
            (0.0, 0.0),
            (0.112, 0.015),
            (0.135, 0.040),
            (0.140, 0.075),
            (0.128, 0.105),
            (0.132, 0.150),
            (0.165, 0.200),
            (0.195, 0.225),
            (0.200, 0.262),
            (0.0, 0.262),
        ]
        frame = Matrix(((0, 0, 1, x - 0.055), (1, 0, 0, 0), (0, 1, 0, z), (0, 0, 0, 1)))
        m.slab(scroll, frame, 0.11, STONE)
        for dx in (-0.030, 0.0, 0.030):
            m.sweep(
                [(-0.009, 0.0), (0.009, 0.0), (0.005, 0.007), (-0.005, 0.007)],
                [
                    (x + dx, 0.140, z + 0.045),
                    (x + dx, 0.129, z + 0.100),
                    (x + dx, 0.133, z + 0.145),
                    (x + dx, 0.166, z + 0.195),
                ],
                (0, 1, 0),
                STONE,
            )
    m.worn_box((-out, 0.0, 0.0), (out, 0.150, 0.004), STONE, radius=0.002, chip=0.0, seed=seed + 8, cell=0.5)
    m.colliders += [
        ((-out - 0.19, 0, 0), (-half_w, 0.17, z + 0.4)),
        ((half_w, 0, 0), (out + 0.19, 0.17, z + 0.4)),
        ((-half_w, 0, 0), (half_w, 0.09, height)),
    ]
    m.hulls.append(
        [(x, y, zz) for zz in (0.0, height) for x, y in ((half_w, 0.04), (half_w, 0.09), (0.02, 0.31), (0.02, 0.24))]
    )
    return m


# --- signs ---------------------------------------------------------------------------------------------------


def sign(name: str, seed: int) -> Props:
    """A pressed plate: 1.5 mm steel whose edge is rolled back 9 mm, a little sprung from the wall. Origin at its
    middle; the printed face stands 14 mm off the wall."""
    spec = SIGNS[name]
    m = Props(f"hall_{name}")
    rng = random.Random(seed)
    hw, hh, r = spec.width / 2, spec.height / 2, spec.corner
    corner = rng.choice([(-1, -1), (1, -1), (1, 1)])
    curl = rng.uniform(0.010, 0.020)

    def face_y(x: float, z: float) -> float:
        """The bent face: slow buckles held down at the screws, one corner prised forward."""
        wave = 0.006 * (noise2(x * 5.0 + seed, z * 5.0, seed) - 0.5) + 0.003 * math.sin(x * 9 + seed)
        reach = (x / hw * corner[0] + z / hh * corner[1]) - 1.25
        return 0.014 + wave + curl * max(0.0, reach) ** 2 / 0.5625

    outline: list[Point2] = []
    for cx, cz, start in ((1, 1, 0), (-1, 1, 90), (-1, -1, 180), (1, -1, 270)):
        arc = [math.radians(start + 22.5 * k) for k in range(5)]
        outline += [(cx * (hw - r) + r * math.cos(t), cz * (hh - r) + r * math.sin(t)) for t in arc]
    rim: list[Point2] = []
    for k, (x1, z1) in enumerate(outline):
        x0, z0 = outline[k - 1]
        cuts = max(1, round(math.hypot(x1 - x0, z1 - z0) / 0.075))
        rim += [(x0 + (x1 - x0) * s / cuts, z0 + (z1 - z0) * s / cuts) for s in range(1, cuts + 1)]
    grid = [Vector(p) for p in rim]
    edges = [(k, (k + 1) % len(rim)) for k in range(len(rim))]
    nx, nz = round(spec.width / 0.06), round(spec.height / 0.06)
    grid += [
        Vector((-hw + 2 * hw * (i + 0.5) / nx, -hh + 2 * hh * (j + 0.5) / nz)) for i in range(nx) for j in range(nz)
    ]
    verts, _, faces, *_ = delaunay_2d_cdt(grid, edges, [], 1, 1e-5)
    for material, depth, front in ((name, 0.0, True), (IRON, -0.0015, False)):
        part = bmesh.new()
        made = [part.verts.new((v.x, face_y(v.x, v.y) + depth, v.y)) for v in verts]
        for face in faces:
            part.faces.new([made[k] for k in face])
        part.normal_update()
        for face in part.faces:
            if (face.normal.y > 0) != front:
                face.normal_flip()
        m.add(part, material, smooth=True)
    # The rolled edge.
    rolls = [
        (0.0, 0.0),
        (0.0022, -0.0012),
        (0.0030, -0.0040),
        (0.0022, -0.0080),
        (-0.0040, -0.0090),
        (-0.0055, -0.0045),
    ]
    rings = []
    for out, depth in rolls:
        ring = []
        for k, (x, z) in enumerate(rim):
            (xa, za), (xb, zb) = rim[k - 1], rim[(k + 1) % len(rim)]
            length = math.hypot(xb - xa, zb - za)
            ox, oz = (zb - za) / length, -(xb - xa) / length
            ring.append((x + ox * out, face_y(x, z) + depth, z + oz * out))
        rings.append(ring)
    m.loft(rings, name, capped=False)
    # Screws; the one at the prised corner has pulled out, leaving its hole's rust in the paint.
    s = spec.screw
    for sx, sz in itertools.product((-1, 1), repeat=2):
        if (sx, sz) == corner:
            continue
        x, z = sx * (hw - s), sz * (hh - s)
        m.lathe(
            [(0.0088, 0.0), (0.0088, 0.0012), (0.0062, 0.0014), (0.0056, 0.0034), (0.0030, 0.0046)],
            (x, face_y(x, z) - 0.0004, z),
            METAL,
            12,
            (0, 1, 0),
        )
        m.box(
            (x - 0.0050, face_y(x, z) + 0.0036, z - 0.0006),
            (x + 0.0050, face_y(x, z) + 0.0044, z + 0.0006),
            IRON,
            transform=turn(rng.uniform(0, 90), "Y", (x, 0, z)),
        )
    return m


def map_sign(mesh: bpy.types.Mesh, name: str) -> None:
    """UV0 0..1 over the printed face, upright and readable from the room."""
    spec = SIGNS[name]
    slot = next(k for k, material in enumerate(mesh.materials) if material.name == name)
    layer = mesh.uv_layers[0].data
    for polygon in mesh.polygons:
        if polygon.material_index != slot:
            continue
        for loop in polygon.loop_indices:
            p = mesh.vertices[mesh.loops[loop].vertex_index].co
            u, v = 0.5 - p.x / spec.width, 0.5 + p.z / spec.height
            layer[loop].uv = (min(max(u, 0.0), 1.0), min(max(v, 0.0), 1.0))  # the rolled edge repeats the last texel


def soften(mesh: bpy.types.Mesh) -> None:
    """The kit marks every edge over 40 degrees sharp, which shows the sides of an eight-sided pipe: between two faces
    tagged :data:`ROUND` the limit is 62."""
    tags = mesh.attributes.get(ROUND)
    sharp = mesh.attributes.get("sharp_edge")
    if tags is None or sharp is None:
        return
    sides: dict[int, list[int]] = {}
    for polygon in mesh.polygons:
        if tags.data[polygon.index].value:
            for loop in polygon.loop_indices:
                sides.setdefault(mesh.loops[loop].edge_index, []).append(polygon.index)
    normals = [polygon.normal.copy() for polygon in mesh.polygons]
    limit = math.cos(math.radians(62))
    for edge, faces in sides.items():
        if len(faces) == 2 and normals[faces[0]].dot(normals[faces[1]]) > limit:
            sharp.data[edge].value = False
    mesh.attributes.remove(tags)


# --- the kit -------------------------------------------------------------------------------------------------


def build_modules(seed: int) -> list[Props]:
    return [
        radiator("hall_radiator"),
        guard_chair("hall_guard_chair", seed + 1),
        springboard("hall_springboard", seed + 2),
        dive_tower("hall_dive_tower", seed + 3),
        clock("hall_clock", seed + 4),
        cubicles("hall_cubicle_row_3", seed + 5),
        double_door("hall_double_door", seed + 6),
        drain_grate("hall_drain_grate_2", seed + 7),
        drain_grate("hall_drain_grate_2_open", seed + 7, open_channel=True),
        letters("hall_letters"),
        wall_lamp("hall_wall_lamp"),
        *(sign(name, seed + 20 + k) for k, name in enumerate(SIGNS)),
    ]


def export(modules: Sequence[Props], out: Path, blend: Path | None = None) -> None:
    """As ``arch_core.export_kit``, with the signs' faces mapped before they are written."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.unit_settings.system = "METRIC"
    out.mkdir(parents=True, exist_ok=True)
    for index, module in enumerate(modules):
        name = module.name
        collection = bpy.data.collections.new(name)
        scene.collection.children.link(collection)
        objects = pool_kit.realize(module, collection)
        soften(objects[0].data)
        if name.removeprefix("hall_") in SIGNS:
            map_sign(objects[0].data, name.removeprefix("hall_"))
        pool_kit.export_glb(objects, out / f"{name}.glb")
        for obj in objects:
            obj.location = ((index % 6) * 6.0, (index // 6) * 8.0, 0.0)
        low, high = ([f(v.co[a] for v in objects[0].data.vertices) for a in range(3)] for f in (min, max))
        spans = " ".join(f"{a:.2f}..{b:.2f}" for a, b in zip(low, high, strict=True))
        print(f"KIT {name} tris={sum(len(p.vertices) - 2 for p in objects[0].data.polygons)} xyz={spans}")
    if blend:
        blend.parent.mkdir(parents=True, exist_ok=True)
        bpy.ops.wm.save_as_mainfile(filepath=str(blend.resolve()), compress=True)
    print(f"KIT OK {len(modules)} modules -> {out}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument("--out", type=Path, required=True, help="directory for the .glb files")
    parser.add_argument("--blend", type=Path, help="also save the editable source here")
    parser.add_argument("--seed", type=int, default=7)
    args = parser.parse_args(argv)
    export(build_modules(args.seed), args.out, args.blend)
    return 0


if __name__ == "__main__":
    own = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]
    sys.exit(main(own))
