"""Builds a civic hall's inner structure: gallery columns, gallery bays, iron railings, roof arches, the barrel vault.

    aaa kit export blender/hall_gallery_kit.py game/kit/hall

Conventions are in ``arch_core.py``. A gallery bay has the wall at Y = 0 and its front edge on +Y; columns stand at
its joints (X = +-2, Y = ``COLUMN_Y``). Roof pieces have Z = 0 at the springing, which is the top of the hall's walls,
and span Y. Damage never reaches a bay's side edges, so the bays line up in any order. The output is a pure function
of ``--seed``.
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
from arch_core import ArchModule, Point2, ceiling_frame, export_kit, fbm, noise2, noise3, rect

import bmesh  # isort: skip  (after bpy, which arch_core loads)
from mathutils import Matrix, Vector
from pool_kit import SKYLIGHT_ANGLE, VAULT_CZ, VAULT_HALF_ANGLE, VAULT_R

Vec3 = tuple[float, float, float]

BAY = 4.0
COLUMN_H = 3.30
COLUMN_Y = 2.25  # the column centres behind the wall face
FLOOR_Z, SOFFIT_Z = 3.85, 3.55  # the gallery floor and the plaster between its beams
BEAM_Y0, BEAM_Y1, EDGE_Y = 2.10, 2.40, 2.50  # the front beam, and how far its floor moulding projects
ARCH_X, ARCH_RISE = 1.78, 0.16  # the front beam's flat arch: half-span and rise from COLUMN_H
CROSS_X, CROSS_Z = 1.86, 3.35  # the side and the underside of the half cross beam at each joint
RAIL_H = 1.0


# --- shared shapes ------------------------------------------------------------------------------------------


def smooth01(t: float) -> float:
    t = max(0.0, min(1.0, t))
    return t * t * (3 - 2 * t)


def loft(
    m: ArchModule,
    rings: Sequence[Sequence[Sequence[float]]],
    material: str,
    bites: Sequence[Sequence[float]] | None = None,
    core: str = "hall_render",
    threshold: float = 0.012,
    smooth: bool = True,
) -> None:
    """Skins closed ``rings`` and caps both ends. Where ``bites`` (depth lost per point) passes ``threshold`` the
    face shows ``core`` instead."""
    part = bmesh.new()
    made = [[part.verts.new(p) for p in ring] for ring in rings]
    count = len(rings[0])
    lost = part.faces.layers.int.new("lost")
    for i, (a, b) in enumerate(itertools.pairwise(made)):
        for k in range(count):
            j = (k + 1) % count
            face = part.faces.new([a[k], a[j], b[j], b[k]])
            if bites:
                depth = (bites[i][k] + bites[i][j] + bites[i + 1][k] + bites[i + 1][j]) / 4
                face[lost] = int(depth > threshold)
    part.faces.new(made[0])
    part.faces.new(made[-1])
    bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
    if any(face[lost] for face in part.faces):
        broken = part.copy()
        layer = broken.faces.layers.int["lost"]
        bmesh.ops.delete(broken, geom=[f for f in broken.faces if not f[layer]], context="FACES")
        bmesh.ops.delete(part, geom=[f for f in part.faces if f[lost]], context="FACES")
        m.add(broken, core)  # flat facets: a break is not smooth
    m.add(part, material, smooth)


def rod(m: ArchModule, path: Sequence[Vec3], radius: float, up: Vec3 = (0, 0, 1), sides: int = 5) -> None:
    """A round iron bar bent along ``path``."""
    ring = [
        (radius * math.cos(2 * math.pi * k / sides), radius * math.sin(2 * math.pi * k / sides)) for k in range(sides)
    ]
    m.sweep(ring, path, up, "hall_iron")


def spiral(cx: float, cy: float, r0: float, r1: float, a0: float, a1: float, steps: int) -> list[Point2]:
    """A scroll round (cx, cy): the radius falls from ``r0`` to ``r1`` while the angle runs from ``a0`` to ``a1``."""
    out = []
    for i in range(steps + 1):
        t = i / steps
        r, a = r0 + (r1 - r0) * t**0.8, a0 + (a1 - a0) * t
        out.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    return out


# --- the column ---------------------------------------------------------------------------------------------

FLUTES, FLUTE_STEPS = 12, 5
#: How deep each of a flute's points lies: the flat arris between two flutes, then the hollow.
FLUTE_CUT = (0.0, 0.0, 0.78, 1.0, 0.78)
SHAFT_Z0, SHAFT_Z1, FLUTE_Z0, FLUTE_Z1 = 0.33, 2.64, 1.12, 2.58


def column_shaft(m: ArchModule, seed: int, wound: tuple[float, float] | None) -> None:
    """The shaft: a plain drum a person leans against, fluted above. ``wound`` = (angle, height) of a big bite."""
    zs = [SHAFT_Z0, SHAFT_Z0 + 0.025]
    zs += [0.52, 0.80]
    zs += [FLUTE_Z0 - 0.002, FLUTE_Z0 + 0.012, FLUTE_Z0 + 0.035]
    zs += [2.15]
    zs += [FLUTE_Z1 - 0.035, FLUTE_Z1 - 0.012, FLUTE_Z1 + 0.002, SHAFT_Z1]
    # Chips off the arrises between the flutes: (arris, height, half-length, depth).
    rng = random.Random(seed)
    chips = []
    for spot in (2.34,) if wound else (1.34, 1.72, 2.26):
        z = spot + rng.uniform(-0.04, 0.04)
        for flute in rng.sample(range(FLUTES), 2):
            chips.append((flute, z, rng.uniform(0.012, 0.026)))
        zs += [z - 0.050, z, z + 0.028, z + 0.055]
    dents = [(rng.uniform(0, 2 * math.pi), rng.choice((0.52, 0.80))) for _ in range(3)]
    if wound:
        zs = [z for z in zs if abs(z - wound[1]) > 0.33] + [wound[1] - 0.33 + 0.051 * i for i in range(14)]
    zs = sorted(zs)
    steps = FLUTES * FLUTE_STEPS
    rings, bites = [], []
    for z in zs:
        t = (z - SHAFT_Z0) / (SHAFT_Z1 - SHAFT_Z0)
        radius = 0.172 - 0.020 * t**1.6
        if z < SHAFT_Z0 + 0.02:
            radius += 0.012  # the shaft's foot flares into the base
        ends = max(0.0, min((z - FLUTE_Z0) / 0.035, (FLUTE_Z1 - z) / 0.035, 1.0))
        hollow = 0.019 * math.sqrt(max(0.0, 1 - (1 - ends) ** 2))
        ring, lost = [], []
        for s in range(steps):
            angle = 2 * math.pi * s / steps
            c, si = math.cos(angle), math.sin(angle)
            cut = hollow * FLUTE_CUT[s % FLUTE_STEPS]
            wear = 0.004 * max(0.0, noise3(c * 3, si * 3, z * 4.5, seed) - 0.5)
            for flute, height, deep in chips:
                if s in (flute * FLUTE_STEPS, flute * FLUTE_STEPS + 1) and -0.01 < z - height < 0.04:
                    wear = max(wear, deep * (0.7 + 0.5 * noise3(c * 20, si * 20, z * 40, seed + 1)))
            for a, height in dents:
                if abs(z - height) < 0.01 and math.cos(angle - a) > 0.985:
                    wear = max(wear, 0.007)
            gone = max(cut, wear)
            bite = 0.0
            if wound:
                turn = (angle - wound[0] + math.pi) % (2 * math.pi) - math.pi
                rag = noise3(c * 7, si * 7, z * 9, seed + 2) - 0.5
                inside = 1.0 - math.hypot(turn * radius / 0.165, (z - wound[1]) / 0.27) + rag * 0.5
                if inside > 0:
                    grit = noise3(c * 16, si * 16, z * 40, seed + 3)
                    bite = min(1.0, inside * 5.0) * (0.036 + 0.036 * min(1.0, inside * 1.5)) + 0.014 * grit
                    gone = max(gone, bite)
            r = radius - gone
            ring.append((r * c, r * si, z))
            lost.append(bite)
        rings.append(ring)
        bites.append(lost)
    loft(m, rings, "hall_stone", bites, threshold=0.02)
    if wound:  # the core's reinforcement, laid bare
        for turn, z0, z1 in ((-0.45, -0.22, 0.17), (0.38, -0.18, 0.23)):
            a = wound[0] + turn
            path = []
            for i in range(7):
                t = i / 6
                r = 0.100 + 0.022 * math.sin(math.pi * t) + (0.018 * t if turn < 0 else 0.0)
                path.append((r * math.cos(a), r * math.sin(a), wound[1] + z0 + (z1 - z0) * t))
            rod(m, path, 0.007, up=(math.cos(a), math.sin(a), 0))
        hoop = [
            (0.127 * math.cos(wound[0] + a), 0.127 * math.sin(wound[0] + a), wound[1] + 0.03 + 0.02 * a)
            for a in (-0.95, -0.45, 0.0, 0.38, 0.9)
        ]
        rod(m, hoop, 0.004)


def leaf(
    m: ArchModule,
    angle: float,
    foot: float,
    z0: float,
    height: float,
    width: float,
    lean: float,
    curl: float,
    seed: int,
    broken: bool = False,
) -> None:
    """A stylised water-leaf lying on the bell: a raised midrib, two swelling lobes, a point that rolls outward."""
    stops = (0.0, 0.2, 0.4, 0.55, 0.66, 0.77, 0.88, 1.0)
    line: list[tuple[Point2, Point2]] = []  # (radius, height) and the outward normal there
    for t in stops:
        if t <= 0.55:
            k = t / 0.55
            r, z = foot + lean * k**2, z0 + height * k
            slope = math.atan2(2 * lean * k, height)
        else:
            a = (t - 0.55) / 0.45 * math.radians(195)
            slope0 = math.atan2(2 * lean, height)
            slope = slope0 + a
            cx, cz = foot + lean + curl * math.cos(slope0), z0 + height - curl * math.sin(slope0)
            r, z = cx - curl * math.cos(slope), cz + curl * math.sin(slope)
        line.append(((r, z), (math.cos(slope), -math.sin(slope))))
    if broken:
        line = line[:5]
    part = bmesh.new()
    radial, along = Vector((math.cos(angle), math.sin(angle), 0)), Vector((-math.sin(angle), math.cos(angle), 0))
    fronts, backs = [], []
    last = len(line) - 1
    for i, ((r, z), (nr, nz)) in enumerate(line):
        t = stops[i]
        half = width / 2 * (0.74 + 0.28 * math.sin(math.pi * min(1.0, t * 1.15)))
        half *= 1.0 - 0.72 * max(0.0, (t - 0.5) / 0.5) ** 1.6  # drawn out to a point
        half *= 1.0 + 0.10 * (noise2(angle * 5, i * 1.7, seed) - 0.5)
        spot = radial * r + Vector((0, 0, z))
        normal = radial * nr + Vector((0, 0, nz))
        front = []
        for s, lift in (
            (-1.0, 0.003),
            (-0.58, 0.015),
            (-0.17, 0.006),
            (0.0, 0.017),
            (0.17, 0.006),
            (0.58, 0.015),
            (1.0, 0.003),
        ):
            front.append(part.verts.new(spot + along * (s * half) + normal * (lift if i < last else 0.006)))
        fronts.append(front)
        backs.append([part.verts.new(spot + along * (s * half * 0.9) - normal * 0.009) for s in (-1.0, 1.0)])
    for i in range(last):
        for k in range(6):
            part.faces.new([fronts[i][k], fronts[i][k + 1], fronts[i + 1][k + 1], fronts[i + 1][k]])
        part.faces.new([backs[i][1], backs[i][0], backs[i + 1][0], backs[i + 1][1]])
        part.faces.new([backs[i][0], fronts[i][0], fronts[i + 1][0], backs[i + 1][0]])
        part.faces.new([fronts[i][-1], backs[i][1], backs[i + 1][1], fronts[i + 1][-1]])
    part.faces.new([*fronts[0][::-1], *backs[0]])
    part.faces.new([*fronts[-1], *backs[-1][::-1]])
    bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
    m.add(part, "hall_stone", smooth=True)


def capital(m: ArchModule, seed: int, lost_corner: int | None) -> None:
    """Necking, a bell with a ring of rolled leaves, four corner scrolls that carry a hollow-sided abacus."""
    m.lathe(
        [(0.150, 2.63), (0.168, 2.635), (0.178, 2.648), (0.178, 2.660), (0.168, 2.672), (0.152, 2.678)],
        (0, 0, 0),
        "hall_stone",
        24,
    )
    m.lathe(
        [(0.139, 2.67), (0.139, 2.86), (0.154, 2.98), (0.185, 3.08), (0.196, 3.10), (0.196, 3.17)],
        (0, 0, 0),
        "hall_stone",
        18,
    )
    for k in range(8):
        gone = lost_corner is not None and k == (lost_corner * 2 + 2) % 8
        leaf(m, math.pi / 4 * k, 0.149, 2.675, 0.125, 0.128, 0.024, 0.021, seed + k, broken=gone)
    for k in range(4):
        leaf(m, math.pi / 2 * k, 0.150, 2.79, 0.225, 0.150, 0.036, 0.020, seed + 20 + k)
    for k in range(4):
        angle = math.pi / 4 + math.pi / 2 * k
        c, s = math.cos(angle), math.sin(angle)
        stem = [(0.152, 2.79), (0.160, 2.87), (0.172, 2.95), (0.192, 3.03), (0.218, 3.09), (0.238, 3.123)]
        coil = spiral(0.253, 3.083, 0.046, 0.010, math.radians(97), math.radians(97 - 540), 15)
        path = stem if k == lost_corner else [*stem, *coil]
        band = [(-0.007, -0.026), (0.007, -0.026), (0.001, -0.015), (0.001, 0.015), (0.007, 0.026), (-0.007, 0.026)]
        if k == lost_corner:
            path, tail = path[:4], path[3]
            m.worn_box(
                (-0.028, -0.032, -0.02),
                (0.022, 0.032, 0.03),
                "hall_render",
                chip=0.03,
                seed=seed + 60,
                cell=0.02,
                transform=Matrix.Translation((c * tail[0], s * tail[0], tail[1])) @ Matrix.Rotation(angle, 4, "Z"),
            )
        m.sweep([(-a, b) for a, b in band], [(c * r, s * r, z) for r, z in path], (-s, c, 0), "hall_stone")
        if k != lost_corner:  # the scroll's eye, right through the coil
            eye = Vector((c * 0.253, s * 0.253, 3.083))
            side = Vector((-s, c, 0))
            m.lathe([(0.006, -0.031), (0.013, -0.027), (0.013, 0.027), (0.006, 0.031)], eye, "hall_stone", 8, side)
    # The abacus: hollow sides, blunt corners, a moulded edge.
    rings = []
    for z, grow in (
        (3.135, -0.030),
        (3.160, -0.018),
        (3.180, -0.006),
        (3.188, -0.012),
        (3.205, -0.012),
        (3.212, 0.0),
        (3.290, 0.0),
        (3.300, -0.008),
    ):
        ring = []
        for k in range(4):
            turn = math.pi / 2 * k
            c, s = math.cos(turn), math.sin(turn)
            for i in range(9):
                v = -0.197 + 0.394 * i / 8
                x = 0.229 - 0.030 * (1 - (v / 0.197) ** 2) + grow
                y = v * (1 + grow / 0.229)
                corner = smooth01((abs(v) - 0.12) / 0.077)
                chip = max(0.0, noise3(k * 3.3 + v * 9, z * 14, 2.0, seed + 30) - 0.60) * 0.10 * (0.35 + corner)
                if lost_corner is not None and (k if v > 0 else (k - 1) % 4) == lost_corner:
                    chip += 0.045 * corner * (0.6 + 0.6 * noise2(z * 40, v * 30, seed + 31))
                x, y = x - chip, y - math.copysign(chip * corner, v)
                ring.append((x * c - y * s, x * s + y * c, z))
        rings.append(ring)
    loft(m, rings, "hall_stone")
    for k in range(4):  # a ripple boss in the middle of each side
        turn = math.pi / 2 * k
        out = Vector((math.cos(turn), math.sin(turn), 0))
        m.lathe(
            [(0.034, -0.012), (0.034, 0.006), (0.027, 0.010), (0.023, 0.004), (0.013, 0.013), (0.005, 0.016)],
            out * 0.197 + Vector((0, 0, 3.250)),
            "hall_stone",
            8,
            out,
        )


def column(name: str, seed: int, wound: tuple[float, float] | None, lost_corner: int | None) -> ArchModule:
    """A free-standing cast-stone column that carries the gallery's front beam."""
    m = ArchModule(name)
    m.worn_box((-0.23, -0.23, 0), (0.23, 0.23, 0.15), "hall_stone", radius=0.012, chip=0.035, seed=seed, cell=0.10)
    base = [(0.205, 0.145)]
    base += [(0.196 + 0.027 * math.cos(a), 0.178 + 0.028 * math.sin(a)) for a in (-1.4, -0.75, 0, 0.75, 1.4)]
    base += [(0.196, 0.212), (0.184, 0.224), (0.184, 0.252), (0.194, 0.260), (0.194, 0.268)]
    base += [(0.186 + 0.017 * math.cos(a), 0.290 + 0.018 * math.sin(a)) for a in (-1.2, -0.45, 0.45, 1.2)]
    base += [(0.184, 0.334)]
    m.lathe(base, (0, 0, 0), "hall_stone", 24)
    column_shaft(m, seed + 5, wound)
    capital(m, seed + 9, lost_corner)
    m.colliders.append(((-0.23, -0.23, 0), (0.23, 0.23, 0.33)))
    m.colliders.append(((-0.18, -0.18, 0.33), (0.18, 0.18, COLUMN_H)))
    return m


# --- the gallery --------------------------------------------------------------------------------------------


def arch_z(x: float) -> float:
    """The underside of the front beam: flat on the columns, a segment of a circle between them."""
    if abs(x) >= ARCH_X:
        return COLUMN_H
    radius = (ARCH_X**2 + ARCH_RISE**2) / (2 * ARCH_RISE)
    return COLUMN_H + ARCH_RISE - radius + math.sqrt(radius**2 - x * x)


def front_beam(m: ArchModule, seed: int, wound: tuple[float, float, float] | None) -> Callable[[float], float]:
    """The arched front beam with archivolt, sunk soffit panel, frieze, dentils and the moulded floor edge.
    ``wound`` = (x, half-width, depth) of a bite out of the floor's edge. Returns how much is lost at an x."""

    def missing(x: float) -> float:
        if not wound:
            return 0.0
        rag = fbm(x * 3.3, 4.2, seed + 3, 3) - 0.5
        return max(0.0, min(1.0, (1.0 - abs(x - wound[0]) / wound[1] + rag * 0.9) * 2.6))

    # Lengths of the moulded edge that have been knocked off: (from, to, depth, lowest height).
    rng = random.Random(seed + 5)
    chips = []
    for k in range(9):
        x0 = -1.72 + 0.39 * k + rng.uniform(0.0, 0.17)
        if rng.random() < 0.75 and missing(x0) == 0 and missing(x0 + 0.2) == 0:
            chips.append(
                (x0, x0 + rng.choice((0.05, 0.09, 0.14, 0.21)), rng.uniform(0.022, 0.065), rng.choice((3.74, 3.79)))
            )
    stops = {-2.0, 2.0, -ARCH_X, ARCH_X, -1.70, 1.70, -1.66, 1.66}
    stops |= {round(-1.60 + 3.2 * i / 34, 5) for i in range(35)}
    for x0, x1, _, _ in chips:
        inner = max(1, round((x1 - x0) / 0.045))
        stops |= {round(x0, 5), round(x1, 5)}
        stops |= {round(x0 + 0.013 + (x1 - x0 - 0.026) * i / inner, 5) for i in range(inner + 1)}
    if wound:
        stops |= {round(wound[0] + wound[1] * 1.3 * (i / 13 - 1), 5) for i in range(27)}
        ordered = sorted(stops)
        stops = {x for i, x in enumerate(ordered) if i in (0, len(ordered) - 1) or x - ordered[i - 1] > 0.0119}
    rings, bites = [], []
    for x in sorted(stops):
        zb = arch_z(x)
        sunk = 0.018 if abs(x) < 1.68 else 0.0
        section = [
            (2.10, FLOOR_Z),
            (2.10, 3.62),
            (2.10, zb + 0.05),
            (2.108, zb + 0.008),
            (2.118, zb),
            (2.146, zb),
            (2.154, zb + sunk),
            (2.346, zb + sunk),
            (2.354, zb),
            (2.376, zb),
            (2.384, zb + 0.008),
            (2.385, zb + 0.050),
            (2.396, zb + 0.054),
            (2.397, zb + 0.096),
            (2.412, zb + 0.102),
            (2.416, zb + 0.114),
            (2.410, zb + 0.126),
            (2.376, zb + 0.132),
            (2.374, 3.618),
            (2.388, 3.624),
            (2.396, 3.640),
            (2.396, 3.708),
            (2.436, 3.714),
            (2.440, 3.726),
            (2.452, 3.744),
            (2.478, 3.752),
            (2.480, 3.756),
            (2.480, 3.802),
            (2.488, 3.806),
            (2.493, 3.818),
            (2.500, 3.826),
            (2.500, 3.842),
            (2.492, FLOOR_Z),
            (2.36, FLOOR_Z),
            (2.22, FLOOR_Z),
        ]
        hold = smooth01((1.98 - abs(x)) / 0.15)
        gone = missing(x)
        ring, lost = [], []
        for y, z in section:
            y1, z1, bite = y, z, 0.0
            if y > 2.38:  # weather and knocks on whatever projects
                wear = max(0.0, noise2(x * 9, z * 21, seed + 7) - 0.55) * 0.012 * hold
                for x0, x1, deep, low in chips:
                    if x0 + 0.001 < x < x1 - 0.001 and z > low and y > 2.42:
                        rough = 0.65 + 0.7 * noise2(x * 37, z * 31, seed + 6)
                        wear = max(wear, y - EDGE_Y + deep * rough * min(1.0, 0.35 + (z - low) / 0.07))
                bite = max(0.0, min(wear, (y - 2.374) * 0.9))
                y1 = y - bite
            if gone > 0 and wound:
                floor_cut = FLOOR_Z - 0.27 * min(1.0, gone * 1.4) + 0.05 * (noise2(x * 13, 1.0, seed + 8) - 0.5)
                if z > floor_cut and y > BEAM_Y0 + 0.02:
                    slope = (z - floor_cut) * 0.42  # the break leans back towards the top
                    grit = 0.055 * (noise2(x * 19, z * 17, seed + 9) - 0.5) + 0.03 * (
                        noise2(x * 41, z * 43, seed + 10) - 0.5
                    )
                    back = max(BEAM_Y0 + 0.035, EDGE_Y - wound[2] * gone - slope * gone + grit)
                    if back < y:
                        bite = max(bite, y - back, 0.03)
                        y1 = back - (0.05 * (EDGE_Y - y) if z > FLOOR_Z - 0.01 else 0.0)
                        if z > FLOOR_Z - 0.01:
                            z1 = z - 0.012 * noise2(x * 27, y * 27, seed + 11)
            ring.append((x, y1, z1))
            lost.append(bite)
        rings.append(ring)
        bites.append(lost)
    loft(m, rings, "hall_stone", bites, threshold=0.014)
    return missing


def cross_beam(m: ArchModule, side: int, seed: int, amount: float) -> None:
    """Half of the beam from the wall to the front, plastered, its arris knocked off in lengths, on a console."""
    rng = random.Random(seed)
    chips = []
    y = 0.45
    while y < 1.9:
        y += rng.uniform(0.10, 0.45)
        length = rng.choice((0.07, 0.14, 0.24, 0.40)) * (1.0 + 2 * amount)
        if y + length < 2.05:
            chips.append((y, y + length, rng.uniform(0.6, 1.0)))
        y += length
    stops = [-0.02, 0.0, 0.3, 2.12]
    for y0, y1, _ in chips:
        inner = max(2, round((y1 - y0) / 0.035))
        stops += [y0, y1, *(y0 + 0.01 + (y1 - y0 - 0.02) * i / inner for i in range(inner + 1))]
    stops.sort()
    rings, bites = [], []
    for y in stops:
        ring, lost = [], []
        for inset, z, weight in (
            (-0.14, CROSS_Z, 0.0),
            (-0.07, CROSS_Z, 0.0),
            (-0.035, CROSS_Z, 0.7),
            (-0.008, CROSS_Z, 1.0),
            (0.0, CROSS_Z + 0.008, 1.0),
            (0.0, CROSS_Z + 0.04, 0.8),
            (0.0, CROSS_Z + 0.09, 0.35),
            (0.0, CROSS_Z + 0.14, 0.0),
            (0.0, SOFFIT_Z + 0.06, 0.0),
            (-0.14, SOFFIT_Z + 0.06, 0.0),
        ):
            grit = noise3(y * 21, inset * 60, z * 50, seed + 1)
            # Every point of the section starts and ends the break a little elsewhere, so its rim runs ragged.
            late = 0.012 + 0.10 * (1.1 - weight) * noise2(z * 90 + inset * 200, 0.4, seed + 3)
            gone = max(
                (d for y0, y1, d in chips if y0 + late * (y1 - y0) * 3 < y < y1 - late * (y1 - y0) * 2), default=0.0
            )
            gone *= 0.6 + 0.8 * noise2(y * 17, 1.3, seed + 2)
            bite = weight * gone * (0.018 + 0.016 * grit)
            bite = bite if bite > 0.007 else 0.0
            up = bite if z < CROSS_Z + 0.01 else 0.0
            inward = bite if inset > -0.01 else 0.0
            ring.append((side * (CROSS_X - inset + inward), y, z + up))
            lost.append(bite)
        rings.append(ring)
        bites.append(lost)
    loft(m, rings, "hall_plaster", bites, threshold=0.008)
    # The console at the wall: a scrolled bracket, half on each side of the joint.
    belly = [(0.0, CROSS_Z), (0.42, CROSS_Z), (0.42, CROSS_Z - 0.035), (0.40, CROSS_Z - 0.045)]
    belly += [
        (0.33 + 0.065 * math.cos(a), CROSS_Z - 0.105 + 0.06 * math.sin(a)) for a in (0.9, 0.3, -0.4, -1.1, -1.7, -2.3)
    ]
    belly += [(0.24, 3.215), (0.17, 3.175), (0.115, 3.115), (0.085, 3.04), (0.082, 3.0), (0.055, 2.965), (0.0, 2.95)]
    for inset, x0, x1 in ((0.0, CROSS_X + 0.035, 2.0), (0.014, CROSS_X + 0.01, CROSS_X + 0.035)):
        front = [(y - inset if y > 0 else -0.01, z + (inset if z < CROSS_Z - 0.02 else 0.004)) for y, z in belly]
        loft(m, [[(side * x, y, z) for y, z in front] for x in (x0, x1)], "hall_stone")


def soffit(m: ArchModule, seed: int, amount: float) -> None:
    """The ceiling between the beams: a coat of plaster that has dropped in patches from hollow clay blocks and
    their ribs, and the ribs' rusted bars hanging out of them."""
    half = CROSS_X

    def loss(u: float, v: float) -> float:
        broad = fbm(u * 0.95 + seed * 2.9, v * 0.95 + 1.7, seed, 4)
        ragged = fbm(u * 4.1, v * 4.1, seed + 40, 3)
        edge = max(0.0, 1.0 - min(half - abs(u), v, BEAM_Y0 - v) / 0.22)
        return broad * 0.8 + ragged * 0.2 + amount - 0.62 - edge * 0.5

    m.coat(rect(-half, 0.0, half, BEAM_Y0), [], loss, ceiling_frame(SOFFIT_Z), 0.026, 0.09, seed)
    m.box((-BAY / 2 + 0.001, -0.02, SOFFIT_Z + 0.045), (BAY / 2 - 0.001, BEAM_Y0 + 0.02, FLOOR_Z - 0.03), "hall_render")
    pitch = 2 * half / 9
    for i in range(9):
        x = -half + pitch * (i + 0.5)
        for j in range(5):  # clay blocks, a hair apart and never quite level
            y0, y1 = BEAM_Y0 * j / 5, BEAM_Y0 * (j + 1) / 5
            drop = 0.030 + 0.006 * noise2(i * 3.7, j * 5.1, seed + 50)
            m.box(
                (x - pitch / 2 + 0.035, y0 + 0.004, SOFFIT_Z + drop),
                (x + pitch / 2 - 0.035, y1 - 0.004, SOFFIT_Z + 0.05),
                "hall_brick",
            )
        if i == 0:
            continue
        rib = x - pitch / 2
        m.box((rib - 0.033, 0.0, SOFFIT_Z + 0.027), (rib + 0.033, BEAM_Y0, SOFFIT_Z + 0.05), "hall_render")
        bare: list[float] = []  # the longest stretch of this rib without plaster
        run: list[float] = []
        for k in range(3, 41):
            run = [*run, 0.05 * k] if loss(rib, 0.05 * k) > 0.01 else []
            bare = run if len(run) > len(bare) else bare
        if len(bare) < 5:
            continue
        v0, v1 = bare[0] - 0.05, bare[-1] + 0.05
        sag = 0.02 + 0.05 * noise2(i * 2.3, 0.5, seed + 51)
        if noise2(i * 4.9, 2.5, seed + 52) > 0.55 and v1 - v0 > 0.45:  # snapped: its end hangs down
            cut = v0 + (v1 - v0) * 0.72
            path = [(rib, v0, SOFFIT_Z + 0.022)]
            for k in range(1, 7):
                t = k / 6
                path.append((rib + 0.05 * t * t, v0 + (cut - v0) * t, SOFFIT_Z + 0.018 - 0.19 * t**2.4))
        else:
            path = [
                (rib, v0 + (v1 - v0) * k / 8, SOFFIT_Z + 0.022 - sag * math.sin(math.pi * k / 8) ** 1.5)
                for k in range(9)
            ]
        rod(m, path, 0.0075)
    # A cove run round the panel.
    cove = [
        (0.0, -0.075),
        (0.012, -0.075),
        (0.016, -0.058),
        (0.030, -0.034),
        (0.054, -0.016),
        (0.074, -0.012),
        (0.074, 0.0),
        (0.0, 0.0),
    ]
    path = [(-half, 0, SOFFIT_Z), (half, 0, SOFFIT_Z), (half, BEAM_Y0, SOFFIT_Z), (-half, BEAM_Y0, SOFFIT_Z)]
    m.sweep([(-a, b + 0.002) for a, b in cove], path, (0, 0, 1), "hall_plaster", closed_path=True)


def gallery_bay(name: str, seed: int, amount: float, wound: tuple[float, float, float] | None) -> ArchModule:
    """One bay of the gallery, from joint to joint."""
    m = ArchModule(name)
    rng = random.Random(seed)
    missing = front_beam(m, seed, wound)
    for side in (-1, 1):
        cross_beam(m, side, seed + 13 + side, amount * 0.6)
        # The block over the column, half of it; the archivolt dies into it.
        x0, x1 = sorted((side * 1.80, side * 1.9995))
        m.box((x0, 2.20, COLUMN_H - 0.003), (x1, 2.424, 3.616), "hall_stone", bevel=0.006)
        x0, x1 = sorted((side * 1.845, side * 1.9995))
        m.box((x0, 2.40, COLUMN_H + 0.05), (x1, 2.437, 3.575), "hall_stone", bevel=0.008)
        for radius, out in ((0.050, 0.0), (0.030, 0.007), (0.014, 0.014)):  # ripples cast into the spandrel
            m.lathe(
                [(radius, -0.01), (radius, 0.008 + out), (radius * 0.80, 0.014 + out)],
                (side * 1.53, 2.376, 3.548),
                "hall_stone",
                14,
                (0, 1, 0),
            )
    # The keystone, tapered, in two layers.
    for half0, half1, z0, z1, y1 in ((0.062, 0.090, 3.445, 3.632, 2.440), (0.040, 0.064, 3.462, 3.622, 2.456)):
        rings = []
        for y, grow in ((2.358, 0.0), (y1 - 0.008, 0.0), (y1, -0.008)):
            rings.append(
                [
                    (-half0 - grow, y, z0 - grow),
                    (half0 + grow, y, z0 - grow),
                    (half1 + grow, y, z1 + grow),
                    (-half1 - grow, y, z1 + grow),
                ]
            )
        loft(m, rings, "hall_stone", smooth=False)
    pitch = BAY / 38
    for i in range(38):
        x = -BAY / 2 + pitch * (i + 0.5)
        if rng.random() < 0.07 or max(missing(x - 0.05), missing(x + 0.05)) > 0.05:
            continue
        lo, hi = (x - pitch * 0.30, 2.385, 3.650), (x + pitch * 0.30, 2.431, 3.7135)
        if rng.random() < 0.10:  # snapped off half way
            hi = (hi[0], 2.411, hi[2])
        m.box(lo, hi, "hall_stone")
    soffit(m, seed + 21, amount)
    # The gallery's floor: stone flags with open joints over the screed, worn and a little uneven.
    for i, j in itertools.product(range(4), range(3)):
        y0, y1 = 0.7 * j, 0.7 * (j + 1)
        top = FLOOR_Z - 0.003 * noise2(i * 7.7, j * 5.3, seed + 60)
        gap = 0.003
        m.worn_box(
            (-2 + i + gap, y0 + gap, FLOOR_Z - 0.05),
            (-1 + i - gap, y1 - gap, top),
            "hall_stone",
            radius=0.005,
            chip=0.010,
            seed=seed + 61 + i * 3 + j,
            cell=0.25,
        )
    if wound:
        broken_edge(m, seed, wound)
    m.colliders += [
        ((-2.0, 0.0, SOFFIT_Z), (2.0, 2.46, FLOOR_Z)),
        ((-2.0, 2.10, COLUMN_H + 0.05), (2.0, 2.42, SOFFIT_Z)),
        ((-2.0, 0.0, CROSS_Z), (-CROSS_X, 2.10, SOFFIT_Z)),
        ((CROSS_X, 0.0, CROSS_Z), (2.0, 2.10, SOFFIT_Z)),
    ]
    return m


def broken_edge(m: ArchModule, seed: int, wound: tuple[float, float, float]) -> None:
    """What is left in the bite: bent bars, and a lump of the moulded edge still hanging from one of them."""
    at, wide, _ = wound
    for k, (dx, z, reach) in enumerate(
        ((-0.62, 3.76, 0.20), (-0.33, 3.71, 0.26), (0.02, 3.77, 0.17), (0.60, 3.75, 0.19))
    ):
        x = at + dx * wide
        droop = 0.05 + 0.20 * noise2(k * 3.1, 0.7, seed + 70)
        path = [
            (x + 0.05 * t * t * (1 if k % 2 else -1), 2.12 + reach * 1.25 * t, z - droop * t**2.2)
            for t in (0.0, 0.25, 0.5, 0.75, 1.0)
        ]
        rod(m, path, 0.0075)
    x = at + 0.30 * wide
    rod(
        m,
        [(x, 2.12, 3.74), (x, 2.28, 3.75), (x + 0.01, 2.39, 3.72), (x + 0.02, 2.435, 3.64), (x + 0.02, 2.44, 3.48)],
        0.0075,
        up=(1, 0, 0),
    )
    lump = [
        (-0.07, -0.05),
        (0.02, -0.055),
        (0.045, -0.030),
        (0.050, 0.010),
        (0.062, 0.014),
        (0.070, 0.030),
        (0.070, 0.050),
        (-0.06, 0.055),
        (-0.10, 0.0),
    ]
    place = Matrix.Translation((x + 0.02, 2.45, 3.47)) @ Matrix.Rotation(-0.5, 4, "X") @ Matrix.Rotation(0.22, 4, "Y")
    rings, bites = [], []
    for i in range(9):
        t = i / 8
        shrink = 1.0 - 0.16 * abs(2 * t - 1) ** 5
        ring, lost = [], []
        for k, (y, z) in enumerate(lump):
            kept = 1 <= k <= 6 and 1 <= i <= 7
            grit = (0.006 if kept else 0.05) * (noise3(t * 6, k * 2.7, 0.5, seed + 72) - 0.5)
            ring.append(
                tuple(place @ Vector((-0.17 + 0.34 * t + grit * 0.6, y * shrink + grit, z * shrink + grit * 0.6)))
            )
            lost.append(0.0 if kept else 1.0)
        rings.append(ring)
        bites.append(lost)
    loft(m, rings, "hall_stone", bites, threshold=0.5)


# --- the railing --------------------------------------------------------------------------------------------

BALUSTER_PITCH = 0.125
RAIL_FOOT, RAIL_MID, RAIL_TOP = 0.10, 0.795, 0.925  # undersides of the flat rails


def twisted_bar(m: ArchModule, x: float, z0: float, z1: float) -> None:
    """A square bar twisted between two forged collars."""
    rings = []
    a, b = z0 + (z1 - z0) * 0.20, z0 + (z1 - z0) * 0.80
    levels = (
        [(z0, 0.0), (a, 0.0)] + [(a + (b - a) * i / 14, math.pi / 4 * i) for i in range(1, 15)] + [(z1, math.pi * 3.5)]
    )
    for z, turn in levels:
        if z <= z1:
            rings.append(
                [
                    (
                        x + 0.0105 * math.cos(turn + math.pi / 4 + math.pi / 2 * k),
                        0.0105 * math.sin(turn + math.pi / 4 + math.pi / 2 * k),
                        z,
                    )
                    for k in range(4)
                ]
            )
    loft(m, rings, "hall_iron")
    for z in (a, b):
        m.lathe([(0.011, -0.014), (0.018, -0.008), (0.018, 0.008), (0.011, 0.014)], (x, 0, z), "hall_iron", 8)


def turned_bar(m: ArchModule, x: float, z0: float, z1: float) -> None:
    """A cast baluster: a slender vase shape between beads."""
    h = z1 - z0
    outline = [
        (0.013, 0.0),
        (0.008, 0.03),
        (0.008, 0.10),
        (0.017, 0.13),
        (0.008, 0.16),
        (0.0145, 0.32),
        (0.009, 0.62),
        (0.007, 0.80),
        (0.016, 0.84),
        (0.008, 0.87),
        (0.008, 0.97),
        (0.013, 1.0),
    ]
    m.lathe([(r, z * h) for r, z in outline], (x, 0, z0), "hall_iron", 8)


def flat_bar(
    m: ArchModule,
    points: Sequence[Point2],
    width: float = 0.007,
    depth: float = 0.018,
    closed: bool = False,
    y: float = 0.0,
) -> None:
    """Flat iron on edge, bent along (x, z) ``points``."""
    a, b = width / 2, depth / 2
    m.sweep(
        [(-a, -b), (a, -b), (a, b), (-a, b)], [(x, y, z) for x, z in points], (0, 1, 0), "hall_iron", closed_path=closed
    )


def ripple_panel(m: ArchModule) -> None:
    """The bay's centrepiece: a drop's rings on still water, and a breaking wave curling into each corner."""
    z0, z1, half = RAIL_FOOT + 0.022, RAIL_MID, 0.405
    zc = (z0 + z1) / 2
    for side in (-1, 1):
        m.box((side * half - 0.007, -0.011, z0), (side * half + 0.007, 0.011, z1), "hall_iron")
    for radius, count, depth in ((0.085, 18, 0.022), (0.155, 24, 0.018), (0.225, 30, 0.022)):
        ring = [
            (radius * math.cos(2 * math.pi * i / count), zc + radius * math.sin(2 * math.pi * i / count))
            for i in range(count)
        ]
        flat_bar(m, ring, depth=depth, closed=True)
    for k in range(8):
        a = math.pi / 4 * k
        c, s = math.cos(a), math.sin(a)
        reach = half if k % 4 == 0 else (z1 - z0) / 2 if k % 2 == 0 else 0.225
        flat_bar(m, [(0.02 * c, zc + 0.02 * s), (reach * c, zc + reach * s)], 0.007, 0.012)
    m.lathe(
        [(0.044, -0.013), (0.044, 0.010), (0.038, 0.017), (0.028, 0.013), (0.022, 0.024), (0.010, 0.030)],
        (0, 0, zc),
        "hall_brass",
        14,
        (0, 1, 0),
    )
    for sx, sz in itertools.product((-1, 1), repeat=2):
        curl = spiral(0.312, 0.245, 0.074, 0.016, math.radians(-15), math.radians(-15 + 520), 24)
        tail = [(half - 0.004, 0.045), (0.398, 0.10), (0.391, 0.17)]
        flat_bar(m, [(sx * x, zc + sz * z) for x, z in [*tail, *curl]], 0.008, 0.018)
        crest = spiral(0.196, 0.283, 0.040, 0.012, math.radians(35), math.radians(35 + 400), 13)
        flat_bar(m, [(sx * x, zc + sz * z) for x, z in [(0.262, 0.190), (0.246, 0.262), *crest]], 0.007, 0.016)


#: The timber handrail's section (Y, Z above the iron top rail).
HANDRAIL = [
    (-0.022, 0.0),
    (0.022, 0.0),
    (0.026, 0.012),
    (0.036, 0.018),
    (0.040, 0.030),
    (0.036, 0.046),
    (0.022, 0.057),
    (0.0, 0.061),
    (-0.022, 0.057),
    (-0.036, 0.046),
    (-0.040, 0.030),
    (-0.036, 0.018),
    (-0.026, 0.012),
]


def handrail(m: ArchModule, x0: float, x1: float, seed: int, ragged: tuple[bool, bool] = (False, False)) -> None:
    """A length of moulded timber rail; ``ragged`` ends are snapped and splintered."""
    steps = max(2, round((x1 - x0) / 0.16))
    rings = []
    for i in range(steps + 1):
        x = x0 + (x1 - x0) * i / steps
        ring = []
        for k, (y, z) in enumerate(HANDRAIL):
            wear = 1.0 - 0.10 * max(0.0, noise3(x * 5, y * 30, z * 30, seed) - 0.55) * 2
            shift = 0.0
            if (i == 0 and ragged[0]) or (i == steps and ragged[1]):
                shift = 0.13 * noise2(k * 1.9, 3.3 + i, seed + 2) * (1 if i == 0 else -1)
            ring.append((x + shift, y * wear, RAIL_H - 0.061 + z * (wear if z > 0.03 else 1.0)))
        rings.append(ring)
    loft(m, rings, "hall_joinery")


def railing(name: str, seed: int, damaged: bool) -> ArchModule:
    """The gallery's railing for one bay: iron with a guilloche frieze under a varnished rail."""
    m = ArchModule(name)
    hit, reach = 1.12, 0.78  # where something heavy went through the damaged one
    lost = {11, 13} if damaged else set()
    stubs = {10, 12} if damaged else set()
    for side in (-1, 1):
        x = side * 1.974
        m.box((x - 0.022, -0.022, 0.012), (x + 0.022, 0.022, RAIL_H - 0.06), "hall_iron", bevel=0.004)
        m.box((x - 0.024, -0.055, 0.0), (x + 0.024, 0.055, 0.014), "hall_iron", bevel=0.003)
        m.rivets([(x, -0.040, 0.014), (x, 0.040, 0.014)], (0, 0, 1), 0.009, "hall_iron")
        for z in (0.055, RAIL_MID - 0.03):
            m.box((x - 0.0255, -0.029, z), (x + 0.0255, 0.029, z + 0.02), "hall_iron", bevel=0.004)
        # A stay from the post back to the floor keeps the crowd from pushing the rail over.
        flat = [(x, -0.02, 0.52), (x, -0.10, 0.40), (x, -0.20, 0.16), (x, -0.26, 0.012), (x, -0.31, 0.007)]
        m.sweep([(-0.005, -0.011), (0.005, -0.011), (0.005, 0.011), (-0.005, 0.011)], flat, (1, 0, 0), "hall_iron")
    xs = [-1.955 + 3.91 * i / 16 for i in range(17)]
    for z, w, t in ((RAIL_FOOT, 0.018, 0.022), (RAIL_MID, 0.016, 0.014), (RAIL_TOP, 0.020, 0.014)):
        m.sweep([(-w, 0.0), (w, 0.0), (w, t), (-w, t)], [(x, 0, z) for x in xs], (0, 0, 1), "hall_iron")
    for k in range(4, 16):
        for side in (-1, 1):
            x = side * BALUSTER_PITCH * k
            code = k if side > 0 else -k
            z0, z1 = RAIL_FOOT + 0.02, RAIL_MID + 0.002
            if code in lost:
                continue
            if code in stubs:  # snapped off: a stump below
                z1 = z0 + 0.16 + 0.12 * noise2(k * 2.1, 0.4, seed)
                turned_bar(m, x, z0, z1) if k % 2 else m.box(
                    (x - 0.0075, -0.0075, z0), (x + 0.0075, 0.0075, z1), "hall_iron"
                )
                continue
            (turned_bar if k % 2 else twisted_bar)(m, x, z0, z1)
    ripple_panel(m)
    middle, swing = (RAIL_MID + 0.014 + RAIL_TOP) / 2, (RAIL_TOP - RAIL_MID - 0.014) / 2 - 0.003
    for phase, y in ((0, 0.0045), (1, -0.0045)):
        wave = []
        for i in range(97):
            t = i / 96
            wave.append((-1.95 + 3.9 * t, middle + swing * math.cos(math.pi * (32 * t + phase))))
        flat_bar(m, wave, 0.007, 0.012, y=y)
    if damaged:
        kink = m.bm.verts[:]
        for v in kink:
            push = smooth01(1.0 - abs(v.co.x - hit) / reach)
            _shove(v.co, push)
        handrail(m, -1.998, hit - reach, seed)
        first = len(m.bm.verts)
        handrail(m, hit - reach, hit - 0.01, seed, (False, True))
        handrail(m, hit + 0.05, 1.998, seed + 1, (True, False))
        for v in list(m.bm.verts)[first:]:
            _shove(v.co, max(0.0, 1.0 - abs(v.co.x - hit) / reach) * 1.06)
    else:
        handrail(m, -1.998, 0.37, seed)
        handrail(m, 0.3715, 1.998, seed + 1)
    m.colliders.append(((-2.0, -0.04, 0.0), (2.0, 0.04, RAIL_H)))
    return m


def _shove(p: Vector, push: float) -> None:
    """Moves a point of the damaged railing outward and down, more the higher it is."""
    high = max(0.0, (p.z - RAIL_FOOT) / (RAIL_H - RAIL_FOOT))
    p.y += 0.27 * push * high**1.5
    p.z -= 0.17 * push * high**1.3


# --- the roof -----------------------------------------------------------------------------------------------


def roof_point(theta: float, r: float) -> Point2:
    """(y, z) at ``theta`` from the crown on an arc of radius ``r`` round the vault's centre."""
    return r * math.sin(theta), VAULT_CZ + r * math.cos(theta)


ARCH_OUT = VAULT_R - 0.08  # the roof arch's outer flange
ARCH_DEPTH, ARCH_FOOT = 0.55, 0.205  # its depth, and what it narrows to at the shoe
SHOE_H = 0.08
WEB_FROM = 0.66  # from here to the foot the web is solid (share of the half arch)


def arch_line(u: float, inset: float, inner: bool) -> Point2:
    """A point on the roof arch: ``u`` runs -1..1 from foot to foot, ``inset`` goes into the girder from the chosen
    flange. Both flanges end level on the shoe."""
    t = abs(u)
    depth = ARCH_DEPTH + (ARCH_FOOT - ARCH_DEPTH) * smooth01((t - 0.60) / 0.40)
    out_end = math.acos((SHOE_H - VAULT_CZ) / ARCH_OUT)
    in_end = math.acos((SHOE_H - VAULT_CZ) / (ARCH_OUT - ARCH_FOOT))
    if inner:
        return roof_point(u * in_end, ARCH_OUT - depth + inset)
    return roof_point(u * out_end, ARCH_OUT - inset)


def roof_arch(name: str) -> ArchModule:
    """A riveted steel arch: two T-shaped flanges, plate web at the feet, crossed angles between."""
    m = ArchModule(name)
    steel = "hall_iron"
    steps = 40
    us = [2 * i / steps - 1 for i in range(steps + 1)]
    tee = [
        (0.0, -0.08),
        (0.0, 0.08),
        (0.020, 0.08),
        (0.020, 0.011),
        (0.105, 0.011),
        (0.105, -0.011),
        (0.020, -0.011),
        (0.020, -0.08),
    ]
    for inner in (False, True):
        path = [(0.0, *arch_line(u, 0.0, inner)) for u in us]
        # Along +Y, tangent x X points down: into the girder from the outer flange, out of it from the inner.
        profile = [(-a if inner else a, b) for a, b in tee]
        m.sweep(profile, path, (1, 0, 0), steel, smooth=True)

    def at(u: float, inset: float, inner: bool, x: float) -> Vector:
        return Vector((x, *arch_line(u, inset, inner)))

    def angle(p: Vector, q: Vector, side: int) -> None:
        """A 75 mm angle lying on the ``side`` face of the web plane."""
        legs = [
            (-0.0375, 0.0115),
            (0.0375, 0.0115),
            (0.0375, 0.062),
            (0.0285, 0.062),
            (0.0285, 0.0205),
            (-0.0375, 0.0205),
        ]
        m.sweep([(a, side * b) for a, b in legs], [p, q], (1, 0, 0), steel, smooth=False)

    def studs(p: Vector, q: Vector, distances: Sequence[float], side: int, lift: float) -> None:
        run = (q - p).normalized()
        m.rivets([p + run * d + Vector((side * lift, 0, 0)) for d in distances], (side, 0, 0), 0.014, steel)

    panels = 16
    nodes = [-WEB_FROM + 2 * WEB_FROM * i / panels for i in range(panels + 1)]
    for a, b in itertools.pairwise(nodes):
        for side, (p, q) in (
            (1, (at(a, 0.055, False, 0), at(b, 0.055, True, 0))),
            (-1, (at(a, 0.055, True, 0), at(b, 0.055, False, 0))),
        ):
            angle(p, q, side)
            length = (q - p).length
            studs(p, q, (0.075, 0.135, length - 0.135, length - 0.075), side, 0.0195)
        centre = at((a + b) / 2, 0.0, False, 0).lerp(at((a + b) / 2, 0.0, True, 0), 0.5)
        m.tube(tuple(centre - Vector((0.026, 0, 0))), tuple(centre + Vector((0.026, 0, 0))), 0.024, steel, 8)
    per_m = WEB_FROM * 2 / (panels * 0.555)  # change of u per metre along the arch, near enough
    for u, inner in itertools.product(nodes, (False, True)):
        plate = [(-0.19, 0.06), (-0.10, 0.225), (0.10, 0.225), (0.19, 0.06)]
        rings = [[at(u + d * per_m, inset, inner, x) for d, inset in plate] for x in (-0.0095, 0.0095)]
        loft(m, rings, steel, smooth=False)
        for side in (-1, 1):
            spots = [at(u + d * per_m, 0.075, inner, side * 0.011) for d in (-0.145, 0.145)]
            m.rivets(spots, (side, 0, 0), 0.014, steel)
    for sign in (-1, 1):
        # The plate web and its stiffeners.
        line = [WEB_FROM - 0.012 + (1.0 - WEB_FROM + 0.012) * i / 10 for i in range(11)]
        rings = []
        for u in line:
            p, q = arch_line(sign * u, 0.03, False), arch_line(sign * u, 0.03, True)
            rings.append([(-0.007, *p), (0.007, *p), (0.007, *q), (-0.007, *q)])
        loft(m, rings, steel, smooth=False)
        for i in range(5):
            u = sign * (WEB_FROM + 0.03 + 0.068 * i)
            for side in (-1, 1):
                p, q = at(u, 0.026, False, 0), at(u, 0.036, True, 0)
                angle(p, q, side)
                length = (q - p).length
                studs(p, q, (0.05, length / 2, length - 0.05), side, 0.0195)
        # The bearing shoe: two plates, ribs either side, anchor bolts.
        near, far = sorted((sign * 5.70, sign * 6.02))
        m.box((-0.19, near, 0.0), (0.19, far, 0.032), steel, bevel=0.005)
        m.box((-0.13, near + 0.012, 0.032), (0.13, far - 0.012, SHOE_H + 0.004), steel, bevel=0.005)
        for side, y in itertools.product((-1, 1), (5.775, 5.925)):
            fin = [(0.01, 0.07), (0.115, 0.07), (0.115, 0.10), (0.03, 0.27), (0.01, 0.27)]
            rings = [[(side * x, sign * y + dy, z) for x, z in fin] for dy in (-0.007, 0.007)]
            loft(m, rings, steel, smooth=False)
        for side, y in itertools.product((-1, 1), (5.755, 5.95)):
            m.tube((side * 0.16, sign * y, 0.03), (side * 0.16, sign * y, 0.056), 0.021, steel, 6)
            m.tube((side * 0.16, sign * y, 0.05), (side * 0.16, sign * y, 0.085), 0.011, steel, 6)
    return m


BOARD_W = 0.18
SKIN_IN, SKIN_OUT = 0.034, 0.075  # the solid sheathing above the boards


def plank(
    m: ArchModule,
    x0: float,
    x1: float,
    t0: float,
    t1: float,
    r0: float,
    r1: float,
    snapped: tuple[bool, bool],
    seed: int,
    transform: Matrix | None = None,
) -> None:
    """A board along X between the angles ``t0`` and ``t1``; a ``snapped`` end is splintered."""
    broken = any(snapped)
    cuts = 4 if broken else 1
    across = [t0 + (t1 - t0) * k / cuts for k in range(cuts + 1)]
    rings = []
    for x, end, inward in ((x0, 0, 1), (x1, 1, -1)):
        ring = []
        for r, order in ((r0, across), (r1, across[::-1])):
            for t in order:
                shift = 0.0
                if snapped[end]:
                    shift = 0.16 * noise2(t * 160, 5.5 + end, seed) * inward + 0.02 * noise2(t * 300, r * 60, seed + 1)
                p = Vector((x + shift, *roof_point(t, r)))
                ring.append(transform @ p if transform else p)
        rings.append(ring)
    loft(m, rings, "hall_boards", smooth=False)


def vault(name: str, seed: int, open_roof: bool) -> ArchModule:
    """Four metres of the barrel roof: boards on steel purlins and tee ribs under a solid sheathing, and a glazed
    band along the crown. ``open_roof`` tears one ragged hole right through."""
    m = ArchModule(name)
    rng = random.Random(seed)
    half = BAY / 2
    arc = VAULT_HALF_ANGLE - SKYLIGHT_ANGLE
    count = round(arc * VAULT_R / BOARD_W)
    step = arc / count
    hole_at = SKYLIGHT_ANGLE + arc * 0.42
    # Boards whose nails have let go at one end, clear of the purlins: (side, board).
    purlins = [arc * (k + 0.75) / 5 for k in range(5)]
    free = [i for i in range(2, count - 3) if min(abs((i + 0.5) * step - p) for p in purlins) * VAULT_R > 0.16]
    slipped = {(-1, rng.choice(free))}
    if open_roof:
        slipped |= {(1, rng.choice(free[: len(free) // 3])), (1, rng.choice(free[-len(free) // 3 :]))}
    for side in (-1, 1):
        for i in range(count):
            t0 = side * (SKYLIGHT_ANGLE + step * i)
            t1 = side * (SKYLIGHT_ANGLE + step * (i + 1))
            mid = abs(t0 + t1) / 2
            gap: tuple[float, float] | None = None
            if open_roof and side > 0:
                away = (mid - hole_at) * VAULT_R / 0.45
                if abs(away) < 1.0:
                    wide = 0.44 * math.sqrt(1 - away * away) + 0.08
                    lean = 0.35 + 0.25 * (noise2(i * 1.7, 0.3, seed) - 0.5)
                    gap = (lean - wide * (0.8 + 0.4 * rng.random()), lean + wide * (0.8 + 0.4 * rng.random()))
            # The sheathing: strips that share their edges, so no light gets between them.
            spans = [(-half, half, (False, False))]
            if gap:
                spans = [(-half, gap[0], (False, True)), (gap[1], half, (True, False))]
            for k, (a, b, snap) in enumerate(spans):
                plank(m, a, b, t0, t1, VAULT_R + SKIN_IN, VAULT_R + SKIN_OUT, snap, seed + i * 7 + k)
            # The boards below it, in random lengths, each a little off its neighbours.
            joint = rng.choice((-1.0, 1.0, 0.0)) + 0.0
            pieces = [(-half, joint - 0.002, (False, False)), (joint + 0.002, half, (False, False))]
            if gap:
                pieces = [
                    (-half, gap[0] - rng.uniform(0.0, 0.12), (False, True)),
                    (gap[1] + rng.uniform(0.0, 0.12), half, (True, False)),
                ]
            hangs = (side, i) in slipped and not gap
            if hangs:
                pieces = [(-half, -1.0, (False, False)), (-0.94, 0.985, (False, False)), (1.0, half, (False, False))]
            slack = side * rng.uniform(0.002, 0.005) / VAULT_R
            for k, (a, b, snap) in enumerate(pieces):
                sit = rng.uniform(0.0, 0.007)
                roll = rng.random()
                if not gap and not hangs and roll < 0.035:  # gone: the sheathing shows
                    continue
                if not gap and not hangs and roll < 0.075:  # rotted through part of the way
                    b, snap = a + (b - a) * rng.uniform(0.4, 0.75), (False, True)
                turn = None
                if hangs and k == 1:
                    # Its nails have let go at one end: it hangs from the other.
                    y, z = roof_point((t0 + t1) / 2, VAULT_R)
                    pivot = Vector((b - 0.02, y, z - 0.004))
                    drop = Matrix.Rotation(-rng.uniform(0.12, 0.45), 4, "Y") @ Matrix.Rotation(
                        rng.uniform(-0.15, 0.15), 4, "X"
                    )
                    turn = Matrix.Translation(pivot) @ drop @ Matrix.Translation(-pivot)
                plank(
                    m,
                    a,
                    b,
                    t0 + slack,
                    t1 - slack,
                    VAULT_R + sit,
                    VAULT_R + sit + 0.024,
                    snap,
                    seed + 900 + i * 5 + k,
                    turn,
                )
    beam = [
        (-0.031, 0.0),
        (0.031, 0.0),
        (0.031, 0.009),
        (0.005, 0.012),
        (0.005, 0.061),
        (0.031, 0.064),
        (0.031, 0.073),
        (-0.031, 0.073),
        (-0.031, 0.064),
        (-0.005, 0.061),
        (-0.005, 0.012),
        (-0.031, 0.009),
    ]

    def along(outline: Sequence[Point2], theta: float, r: float) -> None:
        """An X-long section: ``outline`` is (across, up) at the angle ``theta``."""
        ring = []
        for a, b in outline:
            y, z = roof_point(theta, r + b)
            ring.append((y + a * math.cos(theta), z - a * math.sin(theta)))
        loft(m, [[(x, y, z) for y, z in ring] for x in (-half, half)], "hall_iron", smooth=False)

    for side, k in itertools.product((-1, 1), range(5)):
        along(beam, side * (SKYLIGHT_ANGLE + purlins[k]), VAULT_R - 0.0785)
    tee = [
        (-0.03, 0.0),
        (0.03, 0.0),
        (0.03, -0.008),
        (0.005, -0.008),
        (0.005, -0.05),
        (-0.005, -0.05),
        (-0.005, -0.008),
        (-0.03, -0.008),
    ]
    for side, x in itertools.product((-1, 1), (-1.0, 1.0)):
        path = [(x, *roof_point(side * (SKYLIGHT_ANGLE + arc * i / 12), VAULT_R - 0.001)) for i in range(13)]
        m.sweep([(-b if side > 0 else b, a) for a, b in tee], path, (1, 0, 0), "hall_iron", smooth=True)
    for side in (-1, 1):  # the wall plate the boards land on closes the eaves
        y0, y1 = sorted((side * 6.09, side * 6.44))
        m.box((-half, y0, -0.01), (half, y1, 0.125), "hall_boards")
    skylight(m, along, seed, rng)
    return m


def skylight(m: ArchModule, along: Callable, seed: int, rng: random.Random) -> None:
    """The glazed crown: channel curbs, a ridge, T-section bars every half metre, panes with some gone or broken."""
    half = BAY / 2
    for side in (-1, 1):
        curb = [
            (0.0, -0.09),
            (0.055, -0.09),
            (0.055, -0.080),
            (0.010, -0.080),
            (0.010, 0.10),
            (0.055, 0.10),
            (0.055, 0.11),
            (0.0, 0.11),
        ]
        along([(-side * (a - 0.006), b) for a, b in curb], side * SKYLIGHT_ANGLE, VAULT_R)
        along(
            [(side * a, b) for a, b in ((-0.006, 0.028), (0.03, 0.028), (0.03, 0.10), (-0.006, 0.10))],
            side * SKYLIGHT_ANGLE,
            VAULT_R,
        )
    ridge = [
        (-0.035, -0.10),
        (0.035, -0.10),
        (0.035, -0.088),
        (0.007, -0.084),
        (0.007, 0.03),
        (0.045, 0.036),
        (0.045, 0.048),
        (0.0, 0.064),
        (-0.045, 0.048),
        (-0.045, 0.036),
        (-0.007, 0.03),
        (-0.007, -0.084),
        (-0.035, -0.088),
    ]
    along(ridge, 0.0, VAULT_R)
    lines = [SKYLIGHT_ANGLE * k / 2 for k in range(3)]
    r = VAULT_R + 0.03
    for i, side, (a0, a1) in itertools.product(range(9), (-1, 1), itertools.pairwise(lines)):
        x = max(-half + 0.017, min(half - 0.017, -half + 0.5 * i))
        (y0, z0), (y1, z1) = roof_point(side * a0, r), roof_point(side * a1, r)
        place = Matrix.Translation((x, (y0 + y1) / 2, (z0 + z1) / 2)) @ Matrix.Rotation(
            math.atan2(z1 - z0, y1 - y0), 4, "X"
        )
        length = math.hypot(y1 - y0, z1 - z0) / 2 + 0.003
        m.box((-0.017, -length, -0.004), (0.017, length, 0.003), "hall_iron", transform=place)
        m.box((-0.004, -length, -0.045), (0.004, length, -0.004), "hall_iron", transform=place)
    for side in (-1, 1):
        along(
            [(-0.016, 0.022), (0.016, 0.022), (0.016, 0.036), (0.004, 0.036), (-0.016, 0.036)], side * lines[1], VAULT_R
        )

    def glaze(points: Sequence[tuple[float, float]], side: int, a0: float, a1: float) -> None:
        (y0, z0), (y1, z1) = roof_point(side * a0, r + 0.006), roof_point(side * a1, r + 0.006)
        part = bmesh.new()
        part.faces.new([part.verts.new((x, y0 + (y1 - y0) * v, z0 + (z1 - z0) * v)) for x, v in points])
        m.add(part, "glass")

    for i, side, (a0, a1) in itertools.product(range(8), (-1, 1), itertools.pairwise(lines)):
        x0, x1 = -half + 0.5 * i, -half + 0.5 * (i + 1)
        corners = [(x0, 0.0), (x1, 0.0), (x1, 1.0), (x0, 1.0)]
        roll = rng.random()
        if roll < 0.22:
            continue
        if roll < 0.40:  # shards left in the putty
            hole = ((x0 + x1) / 2 + rng.uniform(-0.08, 0.08), rng.uniform(0.35, 0.65))
            for p, q in itertools.pairwise([*corners, corners[0]]):
                keep = rng.uniform(0.3, 0.85)
                if rng.random() < 0.3:
                    continue
                t = rng.uniform(0.3, 0.7)
                foot = (p[0] + (q[0] - p[0]) * t, p[1] + (q[1] - p[1]) * t)
                glaze(
                    [p, q, (foot[0] + (hole[0] - foot[0]) * keep, foot[1] + (hole[1] - foot[1]) * keep)], side, a0, a1
                )
            continue
        glaze(corners, side, a0, a1)


# --- the kit ------------------------------------------------------------------------------------------------


def build_modules(seed: int) -> list[ArchModule]:
    return [
        column("hall_column_a", seed + 41, None, None),
        column("hall_column_b", seed + 42, (2.05, 1.42), 1),
        gallery_bay("hall_gallery_4_a", seed + 51, 0.03, None),
        gallery_bay("hall_gallery_4_b", seed + 52, 0.08, (0.62, 0.52, 0.33)),
        railing("hall_railing_4_a", seed + 61, False),
        railing("hall_railing_4_b", seed + 62, True),
        roof_arch("hall_roof_arch"),
        vault("hall_vault_4_a", seed + 71, False),
        vault("hall_vault_4_b", seed + 72, True),
    ]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument("--out", type=Path, required=True, help="directory for the .glb files")
    parser.add_argument("--blend", type=Path, help="also save the editable source here")
    parser.add_argument("--seed", type=int, default=7)
    args = parser.parse_args(argv)
    export_kit(build_modules(args.seed), args.out, args.blend)
    return 0


if __name__ == "__main__":
    own = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]
    sys.exit(main(own))
