"""Builds the modular indoor-pool kit and exports one GLB per module.

Runs inside Blender or with the ``bpy`` Python module, the same way:

    blender -b -P blender/pool_kit.py -- --out game/kit/pool --blend sources/pool_kit.blend
    python blender/pool_kit.py --out game/kit/pool --blend sources/pool_kit.blend

Conventions (docs/ASSET_CONVENTIONS.md): meters, Blender Z up (exported Y up), modules on a 2 m grid with the
origin on the floor at the center of the module's footprint, UV0 at 1 UV unit per meter, material slots named
after the Godot material that the import script assigns (``game/materials/<slot>.tres``), and collision as
``-convcolonly`` boxes that Godot turns into static bodies. The output is a pure function of ``--seed``.
"""

from __future__ import annotations

import argparse
import itertools
import math
import random
import sys
from dataclasses import dataclass, field
from pathlib import Path

import bpy  # isort: skip  (the bpy module must load first: it provides bmesh and mathutils)
import bmesh
from mathutils import Matrix, Vector

Vec3 = tuple[float, float, float]

#: Preview colors for the Blender materials. Godot replaces every slot by name at import.
MATERIALS: dict[str, tuple[float, float, float, float]] = {
    "tile_floor": (0.62, 0.66, 0.62, 1.0),
    "tile_wall": (0.70, 0.78, 0.76, 1.0),
    "tile_pool": (0.45, 0.66, 0.70, 1.0),
    "plaster": (0.74, 0.70, 0.62, 1.0),
    "concrete": (0.48, 0.47, 0.45, 1.0),
    "stone": (0.66, 0.63, 0.58, 1.0),
    "metal": (0.55, 0.56, 0.58, 1.0),
    "metal_painted": (0.30, 0.36, 0.34, 1.0),
    "glass": (0.70, 0.80, 0.78, 0.25),
    "wood": (0.42, 0.28, 0.16, 1.0),
}

WALL_T = 0.3  # wall thickness
TILE_PROUD = 0.01  # how far the tiled dado stands out from the plaster above it
DADO_H = 2.0  # height of the tiled part of a wall
BASIN_DEPTH = 1.8
PANE_W, PANE_H = 0.66, 1.16


@dataclass
class Module:
    """One kit piece: visual geometry in a bmesh plus the boxes that become its collision."""

    name: str
    bm: bmesh.types.BMesh = field(default_factory=bmesh.new)
    colliders: list[tuple[Vec3, Vec3]] = field(default_factory=list)
    hulls: list[list[Vec3]] = field(default_factory=list)
    slots: list[str] = field(default_factory=list)
    smooth: bool = False

    def slot(self, material: str) -> int:
        if material not in self.slots:
            self.slots.append(material)
        return self.slots.index(material)

    def box(
        self,
        lo: Vec3,
        hi: Vec3,
        material: str,
        bevel: float = 0.0,
        collide: bool = False,
        transform: Matrix | None = None,
    ) -> None:
        """An axis-aligned box from ``lo`` to ``hi``, optionally chamfered and moved by ``transform``."""
        part = bmesh.new()
        bmesh.ops.create_cube(part, size=1.0)
        size = Vector(hi) - Vector(lo)
        center = (Vector(hi) + Vector(lo)) / 2
        bmesh.ops.scale(part, vec=size, verts=part.verts)
        if bevel > 0.0:
            bmesh.ops.bevel(part, geom=part.edges[:], offset=bevel, segments=1, affect="EDGES")
        bmesh.ops.translate(part, vec=center, verts=part.verts)
        if transform is not None:
            bmesh.ops.transform(part, matrix=transform, verts=part.verts)
        self._merge(part, material)
        if collide:
            self.colliders.append((lo, hi))

    def tube(self, a: Vec3, b: Vec3, radius: float, material: str, segments: int = 10) -> None:
        """A capped cylinder from ``a`` to ``b``."""
        part = bmesh.new()
        axis = Vector(b) - Vector(a)
        bmesh.ops.create_cone(part, cap_ends=True, segments=segments, radius1=radius, radius2=radius, depth=axis.length)
        rotation = Vector((0.0, 0.0, 1.0)).rotation_difference(axis.normalized()).to_matrix().to_4x4()
        bmesh.ops.transform(part, matrix=Matrix.Translation((Vector(a) + Vector(b)) / 2) @ rotation, verts=part.verts)
        for face in part.faces:
            face.smooth = len(face.verts) == 4
        self._merge(part, material)
        self.smooth = True

    def _merge(self, part: bmesh.types.BMesh, material: str) -> None:
        index = self.slot(material)
        for face in part.faces:
            face.material_index = index
        scratch = bpy.data.meshes.new("scratch")
        part.to_mesh(scratch)
        part.free()
        self.bm.from_mesh(scratch)
        bpy.data.meshes.remove(scratch)


def project_uvs(bm: bmesh.types.BMesh) -> None:
    """Box-projects UV0 in meters, so tiling shaders and texel densities agree across modules."""
    layer = bm.loops.layers.uv.verify()
    for face in bm.faces:
        n = face.normal
        ax, ay, az = abs(n.x), abs(n.y), abs(n.z)
        for loop in face.loops:
            p = loop.vert.co
            if az >= ax and az >= ay:
                loop[layer].uv = (p.x, p.y)
            elif ay >= ax:
                loop[layer].uv = (p.x, p.z)
            else:
                loop[layer].uv = (p.y, p.z)


# --- modules -------------------------------------------------------------------------------------------------


def floor(name: str, material: str, half_depth: float = 1.0) -> Module:
    """A deck slab 2 m along X and 2 * half_depth along Y, top at 0."""
    m = Module(name)
    m.box((-1, -half_depth, -0.2), (1, half_depth, 0), material, collide=True)
    return m


def _dado(m: Module, x0: float, x1: float, z0: float = 0.0, z1: float = DADO_H) -> None:
    half = WALL_T / 2 + TILE_PROUD
    m.box((x0, -half, z0), (x1, half, z1), "tile_wall")


def wall_solid() -> Module:
    m = Module("pool_wall_solid_2x4")
    _dado(m, -1, 1)
    m.box((-1, -WALL_T / 2, DADO_H), (1, WALL_T / 2, 4), "plaster")
    m.box((-1, -WALL_T / 2 - 0.025, DADO_H), (1, WALL_T / 2 + 0.025, DADO_H + 0.05), "stone", bevel=0.008)
    m.colliders.append(((-1, -WALL_T / 2, 0), (1, WALL_T / 2, 4)))
    return m


def _window_frame(m: Module, z0: float, z1: float, half_w: float = 0.7) -> None:
    """A steel frame with one vertical and one horizontal bar: four panes of PANE_W x PANE_H."""
    bar, depth = 0.04, 0.05
    for x in (-half_w, half_w - bar):
        m.box((x, -depth, z0), (x + bar, depth, z1), "metal_painted")
    for z in (z0, z1 - bar):
        m.box((-half_w, -depth, z), (half_w, depth, z + bar), "metal_painted")
    m.box((-bar / 2, -depth, z0), (bar / 2, depth, z1), "metal_painted")
    mid = (z0 + z1) / 2
    m.box((-half_w, -depth, mid - bar / 2), (half_w, depth, mid + bar / 2), "metal_painted")


def wall_window() -> Module:
    m = Module("pool_wall_window_2x4")
    sill, head = 1.0, 3.4
    for x0, x1 in ((-1.0, -0.7), (0.7, 1.0)):
        _dado(m, x0, x1)
        m.box((x0, -WALL_T / 2, DADO_H), (x1, WALL_T / 2, 4), "plaster")
        m.colliders.append(((x0, -WALL_T / 2, 0), (x1, WALL_T / 2, 4)))
    _dado(m, -0.7, 0.7, 0.0, sill)
    m.box((-0.74, -WALL_T / 2 - 0.05, sill - 0.05), (0.74, WALL_T / 2 + 0.05, sill), "stone", bevel=0.008)
    m.box((-0.7, -WALL_T / 2, head), (0.7, WALL_T / 2, 4), "plaster")
    m.colliders.append(((-0.7, -WALL_T / 2, 0), (0.7, WALL_T / 2, sill)))
    m.colliders.append(((-0.7, -WALL_T / 2, head), (0.7, WALL_T / 2, 4)))
    # Glass or not, nobody walks through a window: one thin collider fills the opening.
    m.colliders.append(((-0.7, -0.03, sill), (0.7, 0.03, head)))
    _window_frame(m, sill, head)
    return m


def wall_upper(window: bool) -> Module:
    m = Module("pool_wall_upper_window_2x3" if window else "pool_wall_upper_2x3")
    if not window:
        m.box((-1, -WALL_T / 2, 0), (1, WALL_T / 2, 3), "plaster", collide=True)
        return m
    sill, head = 0.3, 2.7
    for x0, x1 in ((-1.0, -0.7), (0.7, 1.0)):
        m.box((x0, -WALL_T / 2, 0), (x1, WALL_T / 2, 3), "plaster")
    m.box((-0.7, -WALL_T / 2, 0), (0.7, WALL_T / 2, sill), "plaster")
    m.box((-0.7, -WALL_T / 2, head), (0.7, WALL_T / 2, 3), "plaster")
    m.colliders.append(((-1, -WALL_T / 2, 0), (1, WALL_T / 2, 3)))
    _window_frame(m, sill, head)
    return m


def wall_door() -> Module:
    m = Module("pool_wall_door_2x4")
    head = 2.2
    for x0, x1 in ((-1.0, -0.6), (0.6, 1.0)):
        _dado(m, x0, x1)
        m.box((x0, -WALL_T / 2, DADO_H), (x1, WALL_T / 2, 4), "plaster")
        m.colliders.append(((x0, -WALL_T / 2, 0), (x1, WALL_T / 2, 4)))
    m.box((-0.6, -WALL_T / 2, head), (0.6, WALL_T / 2, 4), "plaster")
    m.colliders.append(((-0.6, -WALL_T / 2, head), (0.6, WALL_T / 2, 4)))
    # The threshold: floors stop at the wall faces, so the opening needs its own walkable slab.
    m.box((-0.6, -WALL_T / 2, -0.2), (0.6, WALL_T / 2, 0), "stone", collide=True)
    for x in (-0.6, 0.55):
        m.box((x, -WALL_T / 2 - 0.02, 0), (x + 0.05, WALL_T / 2 + 0.02, head), "metal_painted")
    m.box((-0.6, -WALL_T / 2 - 0.02, head - 0.05), (0.6, WALL_T / 2 + 0.02, head), "metal_painted")
    return m


def column() -> Module:
    m = Module("pool_column")
    m.box((-0.25, -0.25, 0), (0.25, 0.25, 7), "concrete", bevel=0.03, collide=True)
    m.box((-0.27, -0.27, 0), (0.27, 0.27, 1.2), "tile_wall")
    m.box((-0.29, -0.29, 1.2), (0.29, 0.29, 1.25), "stone", bevel=0.008)
    return m


def beam() -> Module:
    m = Module("pool_beam_12")
    m.box((-0.2, -6.0, -0.7), (0.2, 6.0, 0), "concrete", bevel=0.02)
    return m


def ceiling(rng: random.Random | None) -> Module:
    """A 2 x 2 m slab. With ``rng`` it is broken: a ragged hole through it lets a shaft of daylight in."""
    m = Module("pool_ceiling_2x2_broken" if rng else "pool_ceiling_2x2")
    if rng is None:
        m.box((-1, -1, 0), (1, 1, 0.2), "concrete")
        return m
    part = bmesh.new()
    bmesh.ops.create_grid(part, x_segments=10, y_segments=10, size=1.0)
    cx, cy = rng.uniform(-0.2, 0.2), rng.uniform(-0.2, 0.2)
    lobes = [(rng.uniform(0.35, 0.6), rng.uniform(0, math.tau)) for _ in range(3)]

    def inside(p: Vector) -> bool:
        angle = math.atan2(p.y - cy, p.x - cx)
        radius = 0.45 + sum(0.12 * math.sin(k * angle + phase) * amp for k, (amp, phase) in enumerate(lobes, 2))
        return math.hypot(p.x - cx, p.y - cy) < radius

    holes = [f for f in part.faces if inside(f.calc_center_median())]
    bmesh.ops.delete(part, geom=holes, context="FACES")
    for vert in part.verts:  # roughen the broken rim, keep the outer edge on the grid
        if vert.is_boundary and max(abs(vert.co.x), abs(vert.co.y)) < 0.99:
            vert.co.x += rng.uniform(-0.04, 0.04)
            vert.co.y += rng.uniform(-0.04, 0.04)
    extruded = bmesh.ops.extrude_face_region(part, geom=part.faces[:])
    bmesh.ops.translate(part, vec=(0, 0, 0.2), verts=[e for e in extruded["geom"] if isinstance(e, bmesh.types.BMVert)])
    bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
    m._merge(part, "concrete")
    return m


def coping(broken: bool) -> Module:
    """The stone edge of the basin: lies on the deck along +X and overhangs the basin (-Y) by 5 cm."""
    m = Module("pool_coping_2_broken" if broken else "pool_coping_2")
    spans = ((-1.0, -0.28), (0.14, 1.0)) if broken else ((-1.0, 1.0),)
    for x0, x1 in spans:
        m.box((x0, -0.05, 0), (x1, 0.35, 0.04), "stone", bevel=0.012)
    return m


def basin_wall() -> Module:
    m = Module("pool_basin_wall_2")
    # Stops 20 cm short of the deck: the deck slab's own edge closes the gap, so no two faces share a plane.
    m.box((-1, 0, -BASIN_DEPTH), (1, 0.2, -0.2), "tile_pool", collide=True)
    return m


def steps() -> Module:
    """Nine steps down into the basin along -Y. Collision is a ramp, so a capsule walks it smoothly."""
    m = Module("pool_steps_2")
    count, rise, run = 9, BASIN_DEPTH / 9, 0.3
    for i in range(count):
        m.box((-1, -(i + 1) * run, -BASIN_DEPTH), (1, -i * run, -(i + 1) * rise + rise), "tile_pool")
    length = count * run
    m.hulls.append([(x, y, z) for x in (-1, 1) for y, z in ((0, 0), (0, -BASIN_DEPTH), (-length, -BASIN_DEPTH))])
    return m


def ladder() -> Module:
    m = Module("pool_ladder")
    r = 0.022
    for x in (-0.25, 0.25):
        m.tube((x, 0.35, 0), (x, 0.35, 0.85), r, "metal")
        m.tube((x, 0.35, 0.85), (x, -0.12, 0.85), r, "metal")
        m.tube((x, -0.12, 0.85), (x, -0.12, -1.3), r, "metal")
    for z in (-0.2, -0.5, -0.8, -1.1):
        m.tube((-0.25, -0.12, z), (0.25, -0.12, z), r * 0.9, "metal")
    return m


def bench() -> Module:
    m = Module("pool_bench_2")
    for i in range(5):
        y = -0.2 + i * 0.1
        m.box((-0.9, y - 0.042, 0.42), (0.9, y + 0.042, 0.45), "wood", bevel=0.004)
    for x in (-0.7, 0.7):
        m.box((x - 0.02, -0.22, 0), (x + 0.02, -0.18, 0.42), "metal_painted")
        m.box((x - 0.02, 0.18, 0), (x + 0.02, 0.22, 0.42), "metal_painted")
        m.box((x - 0.02, -0.22, 0.39), (x + 0.02, 0.22, 0.42), "metal_painted")
    m.colliders.append(((-0.9, -0.25, 0), (0.9, 0.25, 0.45)))
    return m


def starting_block() -> Module:
    m = Module("pool_starting_block")
    m.box((-0.25, -0.3, 0), (0.25, 0.3, 0.4), "concrete", bevel=0.02, collide=True)
    m.box((-0.26, -0.31, 0.4), (0.26, 0.31, 0.43), "tile_floor")
    return m


def pipe_run() -> Module:
    """A wall pipe along +X, 6 cm off the wall face at Y = 0."""
    m = Module("pool_pipe_run_2")
    m.tube((-1, -0.09, 0), (1, -0.09, 0), 0.035, "metal", segments=12)
    for x in (-0.6, 0.6):
        m.box((x - 0.02, -0.14, -0.05), (x + 0.02, 0, 0.05), "metal_painted")
    return m


def breaker_box() -> Module:
    """A wall-mounted switch box, back on the wall at Y = 0 and facing -Y: the slice's interactable."""
    m = Module("pool_breaker_box")
    m.box((-0.2, -0.14, -0.3), (0.2, 0, 0.3), "metal_painted", bevel=0.01, collide=True)
    m.box((-0.03, -0.19, -0.05), (0.03, -0.14, 0.12), "metal")
    m.tube((0, -0.07, 0.3), (0, -0.07, 0.9), 0.02, "metal")
    return m


def debris(tag: str, rng: random.Random) -> Module:
    """A pile of broken concrete and tile: seeded, so each variant is the same on every export."""
    m = Module(f"pool_debris_{tag}")
    for _ in range(rng.randint(9, 14)):
        sx, sy, sz = rng.uniform(0.08, 0.4), rng.uniform(0.08, 0.3), rng.uniform(0.03, 0.14)
        spread = rng.uniform(0.0, 0.7)
        angle = rng.uniform(0, math.tau)
        place = Matrix.Translation((math.cos(angle) * spread, math.sin(angle) * spread, sz * 0.5))
        tilt = Matrix.Rotation(rng.uniform(-0.3, 0.3), 4, "X") @ Matrix.Rotation(rng.uniform(0, math.tau), 4, "Z")
        material = "tile_floor" if rng.random() < 0.25 else "concrete"
        m.box(
            (-sx / 2, -sy / 2, -sz / 2),
            (sx / 2, sy / 2, sz / 2),
            material,
            bevel=min(sx, sy, sz) * 0.2,
            transform=place @ tilt,
        )
    return m


def glass_pane(tag: str, rng: random.Random | None) -> Module:
    """A pane in the XZ plane. With ``rng`` only shards along the frame are left."""
    m = Module(f"pool_glass_pane_{tag}")
    w, h, t = PANE_W / 2, PANE_H / 2, 0.003
    if rng is None:
        m.box((-w, -t, -h), (w, t, h), "glass")
        return m
    part = bmesh.new()
    rim = [(-w, -h), (w, -h), (w, h), (-w, h)]
    for i in range(4):
        (x0, z0), (x1, z1) = rim[i], rim[(i + 1) % 4]
        cuts = sorted(rng.uniform(0.1, 0.9) for _ in range(rng.randint(1, 3)))
        points = [0.0, *cuts, 1.0]
        for a, b in itertools.pairwise(points):
            if rng.random() < 0.35:
                continue
            mid, depth = (a + b) / 2, rng.uniform(0.12, 0.5)
            base_a = Vector((x0 + (x1 - x0) * a, 0, z0 + (z1 - z0) * a))
            base_b = Vector((x0 + (x1 - x0) * b, 0, z0 + (z1 - z0) * b))
            tip = Vector((x0 + (x1 - x0) * mid, 0, z0 + (z1 - z0) * mid)) * (1 - depth)
            part.faces.new([part.verts.new(base_a), part.verts.new(base_b), part.verts.new(tip)])
    m._merge(part, "glass")
    return m


# --- the hall's architecture: arched window bays, a vaulted roof, steel trusses, gables -------------------

HALL_H = 7.0  # wall height to the springing of the vault
VAULT_SPAN = 6.15  # half the vault's span, wall face to wall face plus the wall's half thickness
VAULT_RISE = 3.0
VAULT_R = (VAULT_SPAN**2 + VAULT_RISE**2) / (2 * VAULT_RISE)
VAULT_CZ = VAULT_RISE - VAULT_R  # the arc's centre below the springing line
VAULT_HALF_ANGLE = math.asin(VAULT_SPAN / VAULT_R)
SKYLIGHT_ANGLE = math.radians(9.0)  # half-width of the glazed band at the crown
ARCH_A, ARCH_SILL, ARCH_SPRING = 0.7, 1.0, 5.3  # the window bay's half-width, sill and springing


def _prism(m: Module, outline: list[tuple[float, float]], y0: float, y1: float, material: str) -> None:
    """An outline in the XZ plane (counter-clockwise seen from -Y), extruded from y0 to y1."""
    part = bmesh.new()
    front = [part.verts.new((x, y0, z)) for x, z in outline]
    back = [part.verts.new((x, y1, z)) for x, z in outline]
    part.faces.new(list(reversed(front)))
    part.faces.new(back)
    count = len(outline)
    for i in range(count):
        j = (i + 1) % count
        part.faces.new([front[i], front[j], back[j], back[i]])
    bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
    m._merge(part, material)


def _bar(m: Module, a: tuple[float, float], b: tuple[float, float], width: float, depth: float, material: str) -> None:
    """A rectangular bar in the XZ plane from a to b (x, z), ``width`` across, ``depth`` along Y."""
    ax, az = a
    bx, bz = b
    length = math.hypot(bx - ax, bz - az)
    angle = math.atan2(bz - az, bx - ax)
    transform = Matrix.Translation(((ax + bx) / 2, 0, (az + bz) / 2)) @ Matrix.Rotation(-angle, 4, "Y")
    m.box((-length / 2, -depth / 2, -width / 2), (length / 2, depth / 2, width / 2), material, transform=transform)


def _arc(cx: float, cz: float, r: float, a0: float, a1: float, steps: int) -> list[tuple[float, float]]:
    return [
        (cx + r * math.cos(a0 + (a1 - a0) * i / steps), cz + r * math.sin(a0 + (a1 - a0) * i / steps))
        for i in range(steps + 1)
    ]


def arch_bay(name: str, rng: random.Random) -> Module:
    """A 2 m wide, full-height wall bay with a tall round-headed steel window: piers, tiled dado, stone sill and
    archivolt, a mullion grid with a fan in the arch, and glass with seeded missing and broken panes."""
    m = Module(name)
    a, sill, spring, top = ARCH_A, ARCH_SILL, ARCH_SPRING, HALL_H
    half = WALL_T / 2
    for x0, x1 in ((-1.0, -a), (a, 1.0)):
        _dado(m, x0, x1)
        m.box((x0, -half, DADO_H), (x1, half, top), "plaster")
        m.colliders.append(((x0, -half, 0), (x1, half, top)))
    _dado(m, -a, a, 0.0, sill)
    m.box((-a - 0.05, -half - 0.06, sill - 0.06), (a + 0.05, half + 0.06, sill), "stone", bevel=0.01)
    m.colliders.append(((-a, -half, 0), (a, half, sill)))
    # The spandrel over the arch: everything between the semicircle and the top of the bay.
    arc = _arc(0.0, spring, a, 0.0, math.pi, 24)
    _prism(m, [*arc, (-a, top), (a, top)][::-1], -half, half, "plaster")
    m.colliders.append(((-a, -half, spring + a), (a, half, top)))
    m.colliders.append(((-a, -0.03, sill), (a, 0.03, spring + a)))
    # Archivolt: stone voussoirs standing proud of both faces, with a keystone.
    for side in (-1, 1):
        y0, y1 = (half, half + 0.05) if side > 0 else (-half - 0.05, -half)
        for i in range(12):
            t0, t1 = math.pi * i / 12, math.pi * (i + 1) / 12
            outline = [
                (a * math.cos(t0), spring + a * math.sin(t0)),
                ((a + 0.22) * math.cos(t0), spring + (a + 0.22) * math.sin(t0)),
                ((a + 0.22) * math.cos(t1), spring + (a + 0.22) * math.sin(t1)),
                (a * math.cos(t1), spring + a * math.sin(t1)),
            ]
            _prism(m, outline[::-1], y0, y1, "stone")
        m.box((-0.09, y0 - 0.01, spring + a - 0.02), (0.09, y1 + 0.01, spring + a + 0.32), "stone", bevel=0.01)
    # Steel: jambs, mullions, transoms, the fan.
    bar, depth = 0.035, 0.05
    columns = (-a, -a / 2, 0.0, a / 2, a)
    for x in columns:
        z_top = spring + math.sqrt(max(a * a - x * x, 0.0))
        m.box((x - bar / 2, -depth / 2, sill), (x + bar / 2, depth / 2, z_top), "metal_painted")
    rows = [sill + (spring - sill) * i / 6 for i in range(7)]
    for z in rows:
        m.box((-a, -depth / 2, z - bar / 2), (a, depth / 2, z + bar / 2), "metal_painted")
    rim = _arc(0.0, spring, a - bar / 2, 0.0, math.pi, 16)
    for p0, p1 in itertools.pairwise(rim):
        _bar(m, p0, p1, bar, depth, "metal_painted")
    for i in range(1, 6):
        t = math.pi * i / 6
        _bar(m, (0.0, spring), (a * math.cos(t), spring + a * math.sin(t)), bar * 0.8, depth, "metal_painted")
    # Glass: one thin pane per opening of the grid; about a quarter are gone and some are cracked out.
    glass_t = 0.004
    for (x0, x1), (z0, z1) in itertools.product(itertools.pairwise(columns), itertools.pairwise(rows)):
        if rng.random() < 0.22:
            continue
        m.box((x0, -glass_t, z0), (x1, glass_t, z1), "glass")
    for i in range(6):
        if rng.random() < 0.25:
            continue
        t0, t1 = math.pi * i / 6, math.pi * (i + 1) / 6
        fan = [(0.0, spring), *_arc(0.0, spring, a, t0, t1, 4)]
        _prism(m, fan[::-1], -glass_t, glass_t, "glass")
    return m


def _vault_point(theta: float, r: float) -> tuple[float, float]:
    """(y, z) on a vault arc of radius r around the vault's centre, theta from the crown."""
    return r * math.sin(theta), VAULT_CZ + r * math.cos(theta)


def vault(name: str, rng: random.Random) -> Module:
    """A 4 m length (along X) of the barrel-vaulted roof, springing at Z = 0 from both walls: timber boarding
    on purlins, and a glazed skylight band at the crown with seeded missing panes."""
    m = Module(name)
    steps = 28
    thetas = [-VAULT_HALF_ANGLE + 2 * VAULT_HALF_ANGLE * i / steps for i in range(steps + 1)]
    inner, outer = VAULT_R, VAULT_R + 0.06
    for t0, t1 in itertools.pairwise(thetas):
        if abs((t0 + t1) / 2) < SKYLIGHT_ANGLE:
            continue
        y0, z0 = _vault_point(t0, inner)
        y1, z1 = _vault_point(t1, inner)
        y2, z2 = _vault_point(t1, outer)
        y3, z3 = _vault_point(t0, outer)
        part = bmesh.new()
        quad = []
        for x in (-2.0, 2.0):
            quad.append([part.verts.new((x, y, z)) for y, z in ((y0, z0), (y1, z1), (y2, z2), (y3, z3))])
        (a0, a1, a2, a3), (b0, b1, b2, b3) = quad
        for face in (
            [a0, a1, b1, b0],
            [a1, a2, b2, b1],
            [a2, a3, b3, b2],
            [a3, a0, b0, b3],
            [a3, a2, a1, a0],
            [b0, b1, b2, b3],
        ):
            part.faces.new(face)
        bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
        m._merge(part, "wood")
    # Purlins every few boards, under the boarding.
    for theta in thetas[2:-2:3]:
        if abs(theta) < SKYLIGHT_ANGLE:
            continue
        y, z = _vault_point(theta, inner - 0.07)
        spin = Matrix.Translation((0, y, z)) @ Matrix.Rotation(-theta, 4, "X")
        m.box((-2.0, -0.05, -0.07), (2.0, 0.05, 0.07), "metal_painted", transform=spin)
    # Skylight: a steel frame along the crown, glazing bars every 0.5 m, panes missing here and there.
    edge = [_vault_point(sign * SKYLIGHT_ANGLE, inner) for sign in (-1, 1)]
    for y, z in edge:
        m.box((-2.0, y - 0.06, z - 0.08), (2.0, y + 0.06, z + 0.1), "metal_painted")
    for i in range(9):
        x = -2.0 + 0.5 * i
        for sign in (-1, 1):
            t_lo, t_hi = sorted((0.0, sign * SKYLIGHT_ANGLE))
            for t0, t1 in itertools.pairwise([t_lo + (t_hi - t_lo) * k / 3 for k in range(4)]):
                y0, z0 = _vault_point(t0, inner + 0.02)
                y1, z1 = _vault_point(t1, inner + 0.02)
                mid = Matrix.Translation((x, (y0 + y1) / 2, (z0 + z1) / 2)) @ Matrix.Rotation(-(t0 + t1) / 2, 4, "X")
                half_len = math.hypot(y1 - y0, z1 - z0) / 2
                m.box((-0.02, -half_len, -0.03), (0.02, half_len, 0.03), "metal_painted", transform=mid)
    for i, sign in itertools.product(range(8), (-1, 1)):
        if rng.random() < 0.3:
            continue
        x0 = -2.0 + 0.5 * i
        t_lo, t_hi = sorted((0.0, sign * SKYLIGHT_ANGLE))
        part = bmesh.new()
        ring = []
        for t in (t_lo, t_hi):
            y, z = _vault_point(t, inner + 0.04)
            ring.append((y, z))
        (ya, za), (yb, zb) = ring
        verts = [part.verts.new(v) for v in ((x0, ya, za), (x0 + 0.5, ya, za), (x0 + 0.5, yb, zb), (x0, yb, zb))]
        part.faces.new(verts)
        m._merge(part, "glass")
    return m


def truss(name: str) -> Module:
    """A steel arched truss under the vault, in the YZ plane at X = 0: inner and outer chords and a zigzag web,
    landing on the columns at the springing (Z = 0)."""
    m = Module(name)
    steps = 26
    thetas = [-VAULT_HALF_ANGLE + 2 * VAULT_HALF_ANGLE * i / steps for i in range(steps + 1)]
    outer_r, inner_r = VAULT_R - 0.08, VAULT_R - 0.62

    def member(p: tuple[float, float], q: tuple[float, float], size: float) -> None:
        (y0, z0), (y1, z1) = p, q
        length = math.hypot(y1 - y0, z1 - z0)
        angle = math.atan2(z1 - z0, y1 - y0)
        place = Matrix.Translation((0, (y0 + y1) / 2, (z0 + z1) / 2)) @ Matrix.Rotation(angle, 4, "X")
        m.box(
            (-0.07, -length / 2 - 0.01, -size / 2),
            (0.07, length / 2 + 0.01, size / 2),
            "metal_painted",
            transform=place,
        )

    outer = [_vault_point(t, outer_r) for t in thetas]
    inner = [_vault_point(t, inner_r) for t in thetas]
    for chord in (outer, inner):
        for p, q in itertools.pairwise(chord):
            member(p, q, 0.12)
    for i in range(steps):
        member(inner[i], outer[i + 1] if i % 2 == 0 else outer[i], 0.06)
        member(inner[i + 1], outer[i + 1], 0.05)
    # Bearing plates where the truss meets the column heads.
    for sign in (-1, 1):
        y, _ = outer[0] if sign < 0 else outer[-1]
        m.box((-0.22, y - 0.25, -0.05), (0.22, y + 0.25, 0.08), "metal_painted")
    return m


def gable(name: str) -> Module:
    """The end wall above the springing: plaster filling the vault's profile, X across the hall (like a wall
    module), with a stone band at the springing."""
    m = Module(name)
    half = WALL_T / 2
    steps = 28
    profile = [
        _vault_point(-VAULT_HALF_ANGLE + 2 * VAULT_HALF_ANGLE * i / steps, VAULT_R + 0.1) for i in range(steps + 1)
    ]
    outline = [(y, max(z, 0.0)) for y, z in profile]
    _prism(m, outline[::-1] + [(VAULT_SPAN + 0.1, 0.0), (-VAULT_SPAN - 0.1, 0.0)][::-1], -half, half, "plaster")
    m.box((-VAULT_SPAN - 0.1, -half - 0.04, -0.05), (VAULT_SPAN + 0.1, half + 0.04, 0.12), "stone", bevel=0.01)
    m.colliders.append(((-VAULT_SPAN, -half, 0), (VAULT_SPAN, half, VAULT_RISE)))
    return m


def column_tall() -> Module:
    """A full-height pier against the wall with a tiled base and a moulded stone capital under the truss."""
    m = Module("pool_column_tall")
    m.box((-0.25, -0.25, 0), (0.25, 0.25, HALL_H - 0.3), "concrete", bevel=0.03, collide=True)
    m.box((-0.27, -0.27, 0), (0.27, 0.27, 1.2), "tile_wall")
    m.box((-0.29, -0.29, 1.2), (0.29, 0.29, 1.25), "stone", bevel=0.008)
    m.box((-0.3, -0.3, HALL_H - 0.3), (0.3, 0.3, HALL_H - 0.15), "stone", bevel=0.02)
    m.box((-0.34, -0.34, HALL_H - 0.15), (0.34, 0.34, HALL_H), "stone", bevel=0.02)
    return m


def build_modules(seed: int) -> list[Module]:
    rng = random.Random(seed)
    return [
        floor("pool_floor_2x2", "tile_floor"),
        floor("pool_basin_floor_2x2", "tile_pool"),
        # The 1 m strips of deck between the basin's long edges and the 2 m grid (a slit to the outside before).
        floor("pool_floor_2x1", "tile_floor", half_depth=0.5),
        wall_solid(),
        wall_window(),
        wall_door(),
        wall_upper(window=False),
        wall_upper(window=True),
        column(),
        beam(),
        ceiling(None),
        ceiling(random.Random(rng.random())),
        coping(broken=False),
        coping(broken=True),
        basin_wall(),
        steps(),
        ladder(),
        bench(),
        starting_block(),
        pipe_run(),
        breaker_box(),
        *(debris(tag, random.Random(rng.random())) for tag in "abc"),
        glass_pane("whole", None),
        *(glass_pane(f"broken_{tag}", random.Random(rng.random())) for tag in "ab"),
        *(arch_bay(f"pool_arch_bay_{tag}", random.Random(rng.random())) for tag in "abc"),
        *(vault(f"pool_vault_4_{tag}", random.Random(rng.random())) for tag in "ab"),
        truss("pool_truss"),
        gable("pool_gable"),
        column_tall(),
    ]


# --- scene and export ----------------------------------------------------------------------------------------


def material(name: str) -> bpy.types.Material:
    mat = bpy.data.materials.get(name)
    if mat is None:
        mat = bpy.data.materials.new(name)
        mat.diffuse_color = MATERIALS[name]
        mat.use_nodes = True
        shader = mat.node_tree.nodes.get("Principled BSDF")
        if shader is not None:
            shader.inputs["Base Color"].default_value = MATERIALS[name]
            shader.inputs["Alpha"].default_value = MATERIALS[name][3]
    return mat


def realize(module: Module, collection: bpy.types.Collection) -> list[bpy.types.Object]:
    """Turns a module into Blender objects: the mesh plus one ``-convcolonly`` box per collider."""
    bmesh.ops.remove_doubles(module.bm, verts=module.bm.verts[:], dist=1e-5)
    # Triangulate here with fixed methods: the glTF exporter's own n-gon fill is not stable between runs,
    # and exports must be byte-identical for the same seed (reviewable diffs, cacheable imports).
    bmesh.ops.triangulate(module.bm, faces=module.bm.faces[:], quad_method="BEAUTY", ngon_method="BEAUTY")

    # Some bmesh ops (extrude, delete) leave element order depending on memory layout; sort so the
    # exported buffers depend only on the geometry.
    def spot(co: Vector) -> tuple[float, ...]:
        return (round(co.x, 5), round(co.y, 5), round(co.z, 5))

    def by_rank(elements: list, key) -> dict[int, int]:  # bmesh sorts by number only
        return {element.index: rank for rank, element in enumerate(sorted(elements, key=key))}

    module.bm.verts.index_update()
    ranks = by_rank(module.bm.verts[:], lambda v: spot(v.co))
    module.bm.verts.sort(key=lambda v: ranks[v.index])
    module.bm.faces.index_update()
    ranks = by_rank(module.bm.faces[:], lambda f: (f.material_index, sorted(spot(v.co) for v in f.verts)))
    module.bm.faces.sort(key=lambda f: ranks[f.index])
    module.bm.normal_update()
    project_uvs(module.bm)
    mesh = bpy.data.meshes.new(module.name)
    module.bm.to_mesh(mesh)
    module.bm.free()
    for slot in module.slots:
        mesh.materials.append(material(slot))
    if module.smooth:
        mesh.set_sharp_from_angle(angle=math.radians(40))
    objects = [bpy.data.objects.new(module.name, mesh)]
    for index, (lo, hi) in enumerate(module.colliders):
        shape = bmesh.new()
        bmesh.ops.create_cube(shape, size=1.0)
        bmesh.ops.scale(shape, vec=Vector(hi) - Vector(lo), verts=shape.verts)
        bmesh.ops.translate(shape, vec=(Vector(hi) + Vector(lo)) / 2, verts=shape.verts)
        col_mesh = bpy.data.meshes.new(f"{module.name}_col{index}")
        shape.to_mesh(col_mesh)
        shape.free()
        objects.append(bpy.data.objects.new(f"{module.name}_col{index}-convcolonly", col_mesh))
    for index, points in enumerate(module.hulls):
        shape = bmesh.new()
        for point in points:
            shape.verts.new(point)
        bmesh.ops.convex_hull(shape, input=shape.verts[:])
        hull_mesh = bpy.data.meshes.new(f"{module.name}_hull{index}")
        shape.to_mesh(hull_mesh)
        shape.free()
        objects.append(bpy.data.objects.new(f"{module.name}_hull{index}-convcolonly", hull_mesh))
    for obj in objects:
        collection.objects.link(obj)
    return objects


def export_glb(objects: list[bpy.types.Object], path: Path) -> None:
    bpy.ops.object.select_all(action="DESELECT")
    for obj in objects:
        obj.select_set(True)
    bpy.context.view_layer.objects.active = objects[0]
    bpy.ops.export_scene.gltf(
        filepath=str(path),
        export_format="GLB",
        use_selection=True,
        export_yup=True,
        export_apply=True,
        export_materials="EXPORT",
        export_cameras=False,
        export_lights=False,
        export_animations=False,
    )


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", type=Path, required=True, help="directory for the .glb files")
    parser.add_argument("--blend", type=Path, help="also save the editable source here")
    parser.add_argument("--seed", type=int, default=7, help="seed of the broken and debris variants")
    args = parser.parse_args(argv)

    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.unit_settings.system = "METRIC"
    scene.unit_settings.scale_length = 1.0
    args.out.mkdir(parents=True, exist_ok=True)

    modules = build_modules(args.seed)
    for index, module in enumerate(modules):
        name = module.name
        collection = bpy.data.collections.new(name)
        scene.collection.children.link(collection)
        objects = realize(module, collection)
        export_glb(objects, args.out / f"{name}.glb")
        for obj in objects:  # lay the kit out in rows in the .blend; the exports stay at the origin
            obj.location = ((index % 6) * 4.0, (index // 6) * 14.0, 0.0)
        print(f"KIT {name} tris={sum(len(p.vertices) - 2 for p in objects[0].data.polygons)}")
    if args.blend:
        args.blend.parent.mkdir(parents=True, exist_ok=True)
        bpy.ops.wm.save_as_mainfile(filepath=str(args.blend.resolve()), compress=True)
    print(f"KIT OK {len(modules)} modules -> {args.out}")
    return 0


if __name__ == "__main__":
    own = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]
    sys.exit(main(own))
