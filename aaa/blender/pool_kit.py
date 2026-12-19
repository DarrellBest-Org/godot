"""Builds the modular indoor-pool kit and exports one GLB per module.

Runs inside Blender or with the ``bpy`` Python module, the same way:

    blender -b -P blender/pool_kit.py -- --out game/kit/pool --blend blender/pool_kit.blend
    python blender/pool_kit.py --out game/kit/pool --blend blender/pool_kit.blend

Conventions (docs/ASSET_CONVENTIONS.md): metres, Blender Z up (exported Y up), modules on a 2 m grid with the
origin on the floor at the centre of the module's footprint, UV0 at 1 UV unit per metre, material slots named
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

#: Preview colours for the Blender materials. Godot replaces every slot by name at import.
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
        centre = (Vector(hi) + Vector(lo)) / 2
        bmesh.ops.scale(part, vec=size, verts=part.verts)
        if bevel > 0.0:
            bmesh.ops.bevel(part, geom=part.edges[:], offset=bevel, segments=1, affect="EDGES")
        bmesh.ops.translate(part, vec=centre, verts=part.verts)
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
    """Box-projects UV0 in metres, so tiling shaders and texel densities agree across modules."""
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


def floor(name: str, material: str) -> Module:
    m = Module(name)
    m.box((-1, -1, -0.2), (1, 1, 0), material, collide=True)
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


def build_modules(seed: int) -> list[Module]:
    rng = random.Random(seed)
    return [
        floor("pool_floor_2x2", "tile_floor"),
        floor("pool_basin_floor_2x2", "tile_pool"),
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


def realise(module: Module, collection: bpy.types.Collection) -> list[bpy.types.Object]:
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
        objects = realise(module, collection)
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
