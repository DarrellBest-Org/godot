"""Builds a head for the aaa_character shaders: ``head.glb`` (skin, mouth, teeth, tear line, eyeballs), its maps, its
hair (``*.hair``) and ``head.json``.

    python build_head.py <ICT-FaceKit/FaceXModel> <out dir> --scan <scan.gltf> --photo <colour.jpg> --fit <fit.npz>
    python build_head.py <ICT-FaceKit/FaceXModel> <out dir> --person people/goatee_45.json [--neck neck.json]

The first form is a scanned person (``fit_scan.py`` makes the fit) and also saves what they wear as ``garment``. The
second makes up a person: the kit's shapes mixed at random and painted skin; ``--neck`` ends their neck on another body
(``neck.py`` describes the file). Run with Blender's Python (``bpy`` 5.2,
numpy, scipy, Pillow). Same inputs, same files. Metres, +Y up, facing +Z in glTF.
"""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import replace
from pathlib import Path

import bpy
import numpy as np
from mathutils import Vector
from PIL import Image
from scipy import ndimage
from scipy.spatial import cKDTree

import bmesh  # isort: skip  (part of bpy: it only exists once bpy is loaded)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ageing
import bones
import expressions
import fit_scan
import folds
import glb_tangents
import godot_import
import groom
import guides
import ict_face
import neck
import openness
import outside
import person
import person_skin
import scan_maps
import skin_maps

GARMENT_TRIANGLES = 40000
IRIS_SIZE = 1.25  # scans of people in daylight squint: their eyes open less wide than the average the ratio comes from
COLLAR = -7.0  # nothing above this height (cm in kit space, the chin is at about -9) is clothing
EYE_RINGS, EYE_SEGMENTS = 48, 64


def to_blender(points: np.ndarray) -> np.ndarray:
    """Kit space (cm, Y up, facing +Z) to Blender's (m, Z up, facing -Y), which glTF export turns back."""
    return np.stack([points[..., 0], -points[..., 2], points[..., 1]], -1) * 0.01


def from_blender(points: np.ndarray) -> np.ndarray:
    return np.stack([points[..., 0], points[..., 2], -points[..., 1]], -1) * 100.0


def add_part(
    head: ict_face.Head, name: str, ranges: list[tuple[int, int]], materials: list[str], subdivide: int
) -> bpy.types.Object:
    """One object from polygon ranges, one material each, UVs moved into the 0-1 tile."""
    picked = [(i, slot) for slot, (start, end) in enumerate(ranges) for i in range(start, end)]
    used = np.unique([v for i, _ in picked for v in head.faces[i]])
    index = {int(v): n for n, v in enumerate(used)}
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(
        to_blender(head.vertices[used]).tolist(), [], [[index[v] for v in head.faces[i]] for i, _ in picked]
    )
    layer = mesh.uv_layers.new(name="UVMap")
    for polygon, (i, slot) in zip(mesh.polygons, picked, strict=True):
        polygon.material_index = slot
        uvs = head.uvs[head.face_uvs[i]]
        tile = np.floor(uvs.mean(0))
        for loop, uv in zip(polygon.loop_indices, uvs, strict=True):
            layer.data[loop].uv = uv - tile
    for material in materials:
        mesh.materials.append(bpy.data.materials.get(material) or bpy.data.materials.new(material))
    mesh.shade_smooth()
    thing = bpy.data.objects.new(name, mesh)
    bpy.context.scene.collection.objects.link(thing)
    if subdivide:
        modifier = thing.modifiers.new("smooth", "SUBSURF")
        modifier.levels = modifier.render_levels = subdivide
        with bpy.context.temp_override(object=thing, active_object=thing, selected_objects=[thing]):
            bpy.ops.object.modifier_apply(modifier=modifier.name)
    return thing


def cage_of(thing: bpy.types.Object, head: ict_face.Head, ranges: list[tuple[int, int]]) -> np.ndarray:
    """The kit polygon each polygon of a part comes from: subdivision keeps their order, a quad for each corner."""
    cage = np.array([i for start, end in ranges for i in range(start, end)])
    if len(thing.data.polygons) != len(cage):
        cage = np.repeat(cage, [len(head.faces[i]) for i in cage])
    return cage


def cut_neck(thing: bpy.types.Object, cage: np.ndarray, join: neck.Neck) -> np.ndarray:
    """Cuts the skin off under the ring. Returns the kit polygons of what is left."""
    mesh = bmesh.new()
    mesh.from_mesh(thing.data)
    came_from = mesh.faces.layers.int.new("cage")
    mesh.faces.ensure_lookup_table()
    for face, polygon in zip(mesh.faces, cage, strict=True):
        face[came_from] = int(polygon)
    # A line of vertices on the ring itself, then the end a little below it.
    for middle, below in ((join.middle, False), (join.end(), True)):
        bmesh.ops.bisect_plane(
            mesh,
            geom=[*mesh.verts, *mesh.edges, *mesh.faces],
            dist=1e-7,
            plane_co=to_blender(middle),
            plane_no=to_blender(join.up) * 100.0,
            clear_inner=below,
        )
    placed = to_blender(join.settle(from_blender(np.array([vertex.co for vertex in mesh.verts]))))
    for vertex, place in zip(mesh.verts, placed, strict=True):
        vertex.co = place
    # Tangents need triangles or quads.
    bmesh.ops.triangulate(mesh, faces=[face for face in mesh.faces if len(face.verts) > 4])
    cage = np.array([face[came_from] for face in mesh.faces])
    mesh.faces.layers.int.remove(came_from)
    mesh.to_mesh(thing.data)
    mesh.free()
    points, own = (np.empty(len(thing.data.vertices) * 3, np.float32) for _ in range(2))
    thing.data.vertices.foreach_get("co", points)
    thing.data.vertices.foreach_get("normal", own)
    normals = join.normals(from_blender(points.reshape(-1, 3)), from_blender(own.reshape(-1, 3)) * 0.01)
    thing.data.normals_split_custom_set_from_vertices((to_blender(normals) * 100.0).tolist())
    return cage


def tie(thing: bpy.types.Object, cage: np.ndarray, rig: expressions.Rig, join: neck.Neck | None = None) -> None:
    """Writes where each vertex lies on the rig into the second and third UV layers: triangle and first weight, second
    weight and the shine that ``join`` takes away. A vertex is tied to the polygon it comes from (``cage``), so never
    across the lips."""
    mesh = thing.data
    points = np.empty(len(mesh.vertices) * 3, np.float32)
    mesh.vertices.foreach_get("co", points)
    points = points.reshape(-1, 3)[:, [0, 2, 1]] * [100.0, 100.0, -100.0]
    owner = np.empty(len(points), int)
    counts, vertices = np.empty(len(mesh.polygons), np.int32), np.empty(len(mesh.loops), np.int32)
    mesh.polygons.foreach_get("loop_total", counts)
    mesh.loops.foreach_get("vertex_index", vertices)
    owner[vertices] = np.repeat(cage, counts)
    at = rig.place(points, owner)[vertices]
    dull = np.zeros(len(points)) if join is None else join.dull(points)
    for name, values in (("Rig", at[:, :2]), ("RigMore", np.stack([at[:, 2], dull[vertices]], 1))):
        # glTF turns v over.
        mesh.uv_layers.new(name=name, do_init=False).data.foreach_set(
            "uv", np.stack([values[:, 0], 1.0 - values[:, 1]], 1).astype(np.float32).ravel()
        )


def eye_profile(tip: float, iris: float) -> np.ndarray:
    """Side view of an eyeball (distance from the axis, height along it), ``tip`` from its centre to the front of the
    cornea.

    The cornea has the proportions of the Gullstrand-Le Grand eye: a dome of 7.8 mm radius over an iris of 5.9, set on
    the globe.
    """
    dome, limbus = 7.8 / 5.9 * iris, iris
    base = tip - dome + np.sqrt(dome**2 - limbus**2)
    globe = np.hypot(base, limbus)
    centre = tip - dome
    angle = np.concatenate(
        [np.linspace(0.0, 0.62, EYE_RINGS // 2, endpoint=False), np.linspace(0.62, np.pi, EYE_RINGS // 2 + 1)]
    )
    radius = np.full_like(angle, globe)
    along = centre * np.cos(angle) + np.sqrt(np.maximum(dome**2 - (centre * np.sin(angle)) ** 2, 0.0))
    blend = 1.0 / (1.0 + np.exp((angle - np.arcsin(limbus / globe)) / 0.022))
    radius = radius + (np.maximum(along, globe) - globe) * blend
    return np.stack([radius * np.sin(angle), radius * np.cos(angle)], -1)


def add_eye(name: str, centre: np.ndarray, tip: float, iris: float) -> bpy.types.Object:
    """An eyeball looking along +Z in kit space. UV: the front of the eye flattened, centre at the pupil, 1 unit = the
    globe's width.
    """
    profile = eye_profile(tip, iris)
    turn = np.linspace(0.0, 2.0 * np.pi, EYE_SEGMENTS, endpoint=False)
    points = [[0.0, 0.0, profile[0, 1]]]
    for r, h in profile[1:-1]:
        points += [[r * np.cos(t), r * np.sin(t), h] for t in turn]
    points.append([0.0, 0.0, profile[-1, 1]])
    faces: list[list[int]] = []
    rings = len(profile) - 2
    for s in range(EYE_SEGMENTS):
        n = (s + 1) % EYE_SEGMENTS
        faces.append([0, 1 + s, 1 + n])
        for k in range(rings - 1):
            a, b = 1 + k * EYE_SEGMENTS, 1 + (k + 1) * EYE_SEGMENTS
            faces.append([a + s, b + s, b + n, a + n])
        last = 1 + (rings - 1) * EYE_SEGMENTS
        faces.append([last + s, len(points) - 1, last + n])
    mesh = bpy.data.meshes.new(name)
    local = np.array(points)
    mesh.from_pydata(to_blender(local).tolist(), [], faces)
    layer = mesh.uv_layers.new(name="UVMap")
    for loop in mesh.loops:
        x, y, _ = local[loop.vertex_index]
        layer.data[loop.index].uv = (0.5 + 0.5 * x / tip, 0.5 + 0.5 * y / tip)
    mesh.materials.append(bpy.data.materials.get("eye") or bpy.data.materials.new("eye"))
    mesh.shade_smooth()
    thing = bpy.data.objects.new(name, mesh)
    thing.location = to_blender(centre)
    bpy.context.scene.collection.objects.link(thing)
    return thing


def lids(rim: np.ndarray, centre: np.ndarray, tip: float) -> list[float]:
    """Height of the middle of the open eye and half its opening, in eye radii: eye.gdshader's lid_shade y and z."""
    low, high = rim[[4, 5], 1].mean(), rim[[1, 2], 1].mean()
    return [round(float(v), 4) for v in (((low + high) / 2.0 - centre[1]) / tip, (high - low) / 2.0 / tip)]


def corners(thing: bpy.types.Object, slot: int) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Kit-space positions and normals and UVs of one material's triangles, corner by corner."""
    mesh = thing.data
    mesh.calc_loop_triangles()
    count = len(mesh.loop_triangles)
    loops, vertices, slots = np.empty(count * 3, np.int32), np.empty(count * 3, np.int32), np.empty(count, np.int32)
    mesh.loop_triangles.foreach_get("loops", loops)
    mesh.loop_triangles.foreach_get("vertices", vertices)
    mesh.loop_triangles.foreach_get("material_index", slots)
    points, normals = np.empty(len(mesh.vertices) * 3, np.float32), np.empty(len(mesh.vertices) * 3, np.float32)
    mesh.vertices.foreach_get("co", points)
    mesh.vertices.foreach_get("normal", normals)
    uvs = np.empty(len(mesh.loops) * 2, np.float32)
    mesh.uv_layers[0].data.foreach_get("uv", uvs)
    keep = slots == slot

    def back(values: np.ndarray, scale: float) -> np.ndarray:
        values = values.reshape(-1, 3)[vertices].reshape(-1, 3, 3)[keep]
        return np.stack([values[..., 0], values[..., 2], -values[..., 1]], -1) * scale

    return back(points, 100.0), back(normals, 1.0), uvs.reshape(-1, 2)[loops].reshape(-1, 3, 2)[keep].astype(np.float64)


def add_garment(points: np.ndarray, triangles: np.ndarray) -> None:
    """The scanned clothing, thinned out, given thickness. No UVs: cloth.gdshader maps its weave by position."""
    mesh = bpy.data.meshes.new("Garment")
    mesh.from_pydata(to_blender(points).tolist(), [], triangles.tolist())
    mesh.materials.append(bpy.data.materials.get("cloth") or bpy.data.materials.new("cloth"))
    mesh.shade_smooth()
    thing = bpy.data.objects.new("Garment", mesh)
    bpy.context.scene.collection.objects.link(thing)
    smooth = thing.modifiers.new("smooth", "CORRECTIVE_SMOOTH")
    smooth.use_only_smooth, smooth.iterations, smooth.factor = True, 6, 0.5
    thin = thing.modifiers.new("thin", "DECIMATE")
    thin.ratio = min(1.0, GARMENT_TRIANGLES / 2 / max(len(triangles), 1))
    with bpy.context.temp_override(object=thing, active_object=thing, selected_objects=[thing]):
        for modifier in list(thing.modifiers):
            bpy.ops.object.modifier_apply(modifier=modifier.name)
    add_collar(thing)
    thick = thing.modifiers.new("thick", "SOLIDIFY")
    thick.thickness, thick.offset = 0.0012, 1.0
    with bpy.context.temp_override(object=thing, active_object=thing, selected_objects=[thing]):
        for modifier in list(thing.modifiers):
            bpy.ops.object.modifier_apply(modifier=modifier.name)


def skin_triangles(head: ict_face.Head) -> np.ndarray:
    faces = [f for f in head.faces[: ict_face.MOUTH[0]] if len(f) == 4]
    return np.array([t for f in faces for t in ([f[0], f[1], f[2]], [f[0], f[2], f[3]])])


def tuck(head: ict_face.Head, cloth: np.ndarray) -> None:
    """Pulls the skin under the clothes inwards, so it never pokes through them."""
    skin = slice(0, ict_face.SKIN_VERTICES)
    normals = ict_face.vertex_normals(head.vertices[skin], skin_triangles(head))
    away = cKDTree(cloth).query(head.vertices[skin])[0]
    depth = 0.7 * skin_maps.smooth(1.2, 0.3, away)
    head.vertices[skin] -= normals * depth[:, None]


def dim_under(albedo: np.ndarray, atlas: skin_maps.Atlas, cloth: np.ndarray) -> np.ndarray:
    """Darkens skin (8-bit sRGB) down inside the clothes. Real-time lights reach in there through their soft shadows,
    and a gap at the collar would show skin as bright as the neck."""
    middle = cloth[:, [0, 2]].mean(axis=0)
    bins = 64

    def around(points: np.ndarray) -> np.ndarray:
        angle = np.arctan2(points[..., 0] - middle[0], points[..., 2] - middle[1])
        return ((angle / (2.0 * np.pi) + 0.5) * bins).astype(int) % bins

    rim = np.full(bins, -np.inf)
    np.maximum.at(rim, around(cloth), cloth[:, 1])
    below = rim[around(atlas.position)] - atlas.position[..., 1]
    light = 1.0 - 0.8 * skin_maps.smooth(0.3, 1.8, below)
    return np.round(albedo * light[..., None]).astype(np.uint8)


def add_collar(cloth: bpy.types.Object) -> None:
    """Evens out the neck opening of a scanned garment and sews a ribbed band onto it."""
    mesh = bmesh.new()
    mesh.from_mesh(cloth.data)
    bmesh.ops.remove_doubles(mesh, verts=mesh.verts, dist=1e-5)
    open_edges = dict.fromkeys(e for e in mesh.edges if e.is_boundary)  # ordered, so every build is the same
    loops = []
    while open_edges:
        edge = next(iter(open_edges))
        del open_edges[edge]
        loop, last = [edge.verts[0], edge.verts[1]], edge.verts[1]
        while follow := next((e for e in last.link_edges if e in open_edges), None):
            del open_edges[follow]
            last = follow.other_vert(last)
            loop.append(last)
        loops.append(loop)
    # The neck is the long loop highest up.
    neck = max((loop for loop in loops if len(loop) > 60), key=lambda loop: np.mean([v.co.z for v in loop]))
    line = np.array([v.co for v in neck])
    even = np.stack([ndimage.gaussian_filter1d(line[:, i], len(line) / 45.0, mode="wrap") for i in range(3)], -1)
    even[:, 2] = ndimage.gaussian_filter1d(even[:, 2], len(line) / 25.0, mode="wrap")
    tree = cKDTree(line)
    for vertex in mesh.verts:
        away, index = tree.query(vertex.co)
        if away < 0.02:
            vertex.co += Vector((even[index] - line[index]) * float(skin_maps.smooth(0.02, 0.0, away)))
    mesh.to_mesh(cloth.data)
    mesh.free()

    step = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(np.vstack([even, even[:1]]), axis=0), axis=1))])
    count = 420
    at = np.linspace(0.0, step[-1], count, endpoint=False)
    path = np.stack([np.interp(at, step, np.append(even[:, i], even[0, i])) for i in range(3)], -1)
    along = np.roll(path, -4, 0) - np.roll(path, 4, 0)
    along /= np.linalg.norm(along, axis=1, keepdims=True)
    # The band stands up from the shirt and leans on the neck.
    out = path - path.mean(0)
    out[:, 2] = 0.0
    out /= np.linalg.norm(out, axis=1, keepdims=True)
    up = np.array([0.0, 0.0, 1.0]) - 0.35 * out
    up -= along * (up * along).sum(1, keepdims=True)
    up /= np.linalg.norm(up, axis=1, keepdims=True)
    side = np.cross(along, up)
    side *= np.sign((side * out).sum(1, keepdims=True))
    turn = np.linspace(0.0, 2.0 * np.pi, 20, endpoint=False)
    rib = 1.0 + 0.16 * np.cos(np.arange(count) * np.pi)  # every other segment stands out
    height, thick = np.sign(np.sin(turn)) * np.abs(np.sin(turn)) ** 0.8 * 0.0075, np.cos(turn) * 0.0013
    rings = (
        path[:, None]
        + up[:, None] * (height[None, :, None] + 0.003)
        + side[:, None] * (thick[None] * rib[:, None])[..., None]
    )
    faces = [
        [r * 20 + s, r * 20 + (s + 1) % 20, (r + 1) % count * 20 + (s + 1) % 20, (r + 1) % count * 20 + s]
        for r in range(count)
        for s in range(20)
    ]
    band = bpy.data.meshes.new("Collar")
    band.from_pydata(rings.reshape(-1, 3).tolist(), [], faces)
    band.materials.append(cloth.data.materials[0])
    band.update()
    shape = bmesh.new()
    shape.from_mesh(band)
    bmesh.ops.recalc_face_normals(shape, faces=shape.faces)
    shape.to_mesh(band)
    shape.free()
    band.shade_smooth()
    bpy.context.scene.collection.objects.link(bpy.data.objects.new("Collar", band))


def scan_photo(
    atlas: skin_maps.Atlas, source: scan_maps.ColourCloud, regions: skin_maps.Regions, light: scan_maps.Light | None
) -> tuple[skin_maps.Photo, scan_maps.Light]:
    """The scan's photo on ``atlas``, unlit. The light is fitted on the first atlas (the face), then handed on."""
    raw, away = scan_maps.transfer(source, atlas)
    skin = scan_maps.looks_like_skin(raw)
    p = atlas.position
    chin = regions.marks[8, 1]
    # Clothes only reach the neck; grey hair higher up is not skin-coloured either. Keep well clear of the collar.
    hem = ndimage.minimum_filter(skin, int(0.5 / np.median(skin_maps._texel_size(p)[0])))
    above = skin_maps.smooth(chin - 2.0, chin - 0.5, p[..., 1])
    skin = np.maximum(ndimage.gaussian_filter(hem, 3) * (away < 0.3), above)
    if light is None:
        brows = np.max([skin_maps.near(p, line[::6], 1.2) for line in regions.brows()], axis=0)
        bare = (
            atlas.covered
            & (away < 0.1)
            & (skin > 0.9)
            & (regions.beard(p) < 0.05)
            & (regions.lips(p) < 0.05)
            & (brows < 0.05)
        )
        bare &= p[..., 1] < regions.marks[19, 1] + 3.5  # below the hair
        light = scan_maps.fit_light(raw, atlas.normal, bare)
    # Under hair the skull is well below what the scanner saw.
    reach = 1.0 + 6.0 * skin_maps.smooth(regions.marks[19, 1] + 3.5, regions.marks[19, 1] + 5.0, p[..., 1])
    trust = skin * (1.0 - skin_maps.smooth(0.12, 0.30, away / reach)) * skin_maps.smooth(0.004, 0.02, raw.max(-1))
    trust = ndimage.gaussian_filter(trust, 3) * trust
    texel = skin_maps._texel_size(p)
    colour = np.clip(scan_maps.delight(raw, atlas.normal, light), 0.004, 0.85)
    grows = np.maximum(regions.beard(p), skin_maps.smooth(regions.marks[27, 1], regions.marks[27, 1] + 1.0, p[..., 1]))
    hair = scan_maps.looks_like_hair(colour, texel, scan_maps.SKIN_ALBEDO) * grows
    return skin_maps.Photo(colour, trust, scan_maps.photo_relief(raw, texel), hair, scan_maps.SKIN_ALBEDO), light


def tucked_away(atlas: skin_maps.Atlas, head: ict_face.Head, shapes: dict[str, np.ndarray]) -> np.ndarray:
    """1 on the skin a blink pulls out of the crease over the eye: the photo has a dark, squeezed sliver there."""
    skin = slice(0, ict_face.SKIN_VERTICES)
    travel = np.linalg.norm(shapes["eyeBlink_L"][skin] + shapes["eyeBlink_R"][skin], axis=1)
    away, near = cKDTree(head.vertices[skin]).query(atlas.position, k=3, workers=-1)
    share = 1.0 / (away + 1e-3)
    hidden = skin_maps.smooth(0.05, 0.20, (travel[near] * share).sum(-1) / share.sum(-1))
    return ndimage.gaussian_filter(hidden, 0.06 / np.median(skin_maps._texel_size(atlas.position)[0]))


def main(argv: list[str]) -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("kit", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--person", type=Path, help="a JSON file of person.Person's settings")
    parser.add_argument("--neck", type=Path, help="a JSON file with the ring of another body to end the neck on")
    parser.add_argument("--size", type=int, default=4096, help="pixels across the face maps; the body's are half")
    parser.add_argument("--light", action="store_true", help="a third of the triangles, for people a few metres away")
    parser.add_argument("--scan", type=Path)
    parser.add_argument("--photo", type=Path)
    parser.add_argument("--fit", type=Path)
    options = parser.parse_args(argv)
    who = person.load(options.person) if options.person else person.Person()
    if options.neck and options.scan:
        parser.error("--neck is for made-up people: a scanned head keeps its own neck")
    out = options.out
    out.mkdir(parents=True, exist_ok=True)

    source, join = None, None
    if options.scan:
        if not (options.photo and options.fit):
            parser.error("--scan needs --photo and --fit")
        head = ict_face.load(options.kit, 0, 0.0)
        fit = dict(np.load(options.fit))
        head.vertices = fit["vertices"]
        scan = fit_scan.load_scan(options.scan)
        with Image.open(options.photo) as photo:
            source = scan_maps.cloud(scan, photo, fit, low=-24.0)
        garment = scan_maps.garment(scan, source, fit, COLLAR)
        tuck(head, garment[0])
    else:
        head = ict_face.load(options.kit, who.seed, who.spread, who.sex)
        bones.shape(head, who)
        ageing.age(head, who)
        head.vertices[: ict_face.SKIN_VERTICES] = fit_scan.close_lips(head.vertices)[: ict_face.SKIN_VERTICES]
        expressions.rest_lids(options.kit, head, who)
        if options.neck:
            join = neck.Neck(options.neck, head)
            join.fit(head, skin_triangles(head))

    bpy.ops.wm.read_factory_settings(use_empty=True)
    shapes = expressions.load(options.kit, head)
    if join is not None:
        kept = join.still(head.vertices)[:, None]
        shapes = {name: shape * kept for name, shape in shapes.items()}
    rig = expressions.Rig(head, shapes, who.seed)
    if join is not None:
        rig.follows = join.follow(rig.vertices)
    if source is None:
        folds.spare_temples(rig.gathers, rig.names, rig.vertices, skin_maps.Regions(head.landmarks), who.seed)
    parts: list[tuple[str, list[tuple[int, int]], list[str], int]] = [
        ("Skin", [ict_face.FACE, ict_face.HEAD_AND_NECK], ["skin_face", "skin_body"], 1),
        ("Mouth", [ict_face.MOUTH, ict_face.SOCKETS], ["gums", "gums"], 1),
        ("Teeth", [ict_face.TEETH, ict_face.GUMS], ["teeth", "gums"], 0),
        ("Tears", [ict_face.TEARS], ["tears"], 1),
    ]
    for part, ranges, looks, subdivide in parts:
        thing = add_part(head, part, ranges, looks, 0 if options.light else subdivide)
        cage = cage_of(thing, head, ranges)
        if part == "Skin" and join is not None:
            cage = cut_neck(thing, cage, join)
        tie(thing, cage, rig, join if part == "Skin" else None)
    skin = bpy.data.objects["Skin"]
    bpy.data.objects["Teeth"].location.y += 0.006  # behind closed lips they must not show through the seam
    eyes = ict_face.eyeballs(head)
    iris = ict_face.iris(head)
    if source is not None:  # the opening of a real eye is two and a half irises wide
        corners_ = head.landmarks[[36, 39, 42, 45]]
        iris = 0.2 * float(np.linalg.norm(corners_[[0, 2]] - corners_[[1, 3]], axis=1).mean()) * IRIS_SIZE
    for name, (centre, tip) in zip(("EyeL", "EyeR"), eyes, strict=True):
        add_eye(name, centre, tip, iris)
    if source is not None:
        add_garment(*garment)

    regions = skin_maps.Regions(head.landmarks)
    light, skins, painted = None, [], []
    if source is None:
        bare = head.vertices[: ict_face.SKIN_VERTICES]
        seen, facing = openness.of_vertices(bare, skin_triangles(head))
        wide, _ = openness.of_vertices(bare, skin_triangles(head), openness.WIDE_REACH)
    for slot, (name, pixels) in enumerate((("face", options.size), ("body", options.size // 2))):
        atlas = skin_maps.enlarge(skin_maps.rasterize(*corners(skin, slot), pixels // 2), 2)
        photo = None
        if source is not None:
            photo, light = scan_photo(atlas, source, regions, light)
            photo.trust *= 1.0 - tucked_away(atlas, head, shapes)
        if photo is not None:
            maps = skin_maps.paint(atlas, regions, who, photo=photo)
        else:
            maps = person_skin.paint(atlas, regions, who)
            open_ = openness.shade(atlas, bare, seen, facing)
            sky = openness.sky(atlas, bare, wide, facing)
            # Lamps and the sun do not know of it, so a little of the shade goes into the colour as well.
            painted_in = (open_ * sky**openness.PAINTED)[..., None] ** (1.0 / 2.2)
            maps["albedo"] = np.round(maps["albedo"] * painted_in).astype(np.uint8)
            maps["surface"][..., 2] = np.round(maps["surface"][..., 2] * open_ * sky)
        if name == "face":
            maps["folds"] = folds.paint(atlas, regions, who.seed)
        painted.append((name, atlas, maps, photo.hair if photo else None))
    if join is not None:
        own = join.colour_at_ring([(maps["albedo"], atlas.position, atlas.covered) for _, atlas, maps, _ in painted])
    for name, atlas, maps, photo_hair in painted:
        if join is not None:
            maps["albedo"] = join.colour(maps["albedo"], atlas.position, own)
            maps["surface"], maps["normal"] = join.sheen(maps["surface"], maps["normal"], atlas.position)
        skins.append(groom.Skin(atlas, (maps["albedo"] / 255.0) ** 2.2, photo_hair))
        if source is None:
            top = bare[:, 1].max()
            maps["albedo"] = groom.shade_scalp(maps["albedo"], atlas, head.landmarks, top, who)
            maps["surface"] = groom.dull_scalp(maps["surface"], atlas, head.landmarks, top, who)
        elif name == "body":
            maps["albedo"] = dim_under(maps["albedo"], atlas, garment[0])
        for kind, image in maps.items():
            if kind in ("albedo", "surface"):
                Image.fromarray(image).save(
                    out / f"{name}_{kind}.jpg", quality=95 if kind == "albedo" else 90, subsampling=0
                )
            else:
                Image.fromarray(image).save(out / f"{name}_{kind}.png")

    scalp: groom.Strands | None = None
    strands = groom.grow(skins[0], skins[1], head, who, join)
    for name, hair in strands.items():
        if join is not None:
            stays = join.keeps(hair.held)
            skin = None if hair.skin is None else hair.skin[stays]
            hair = replace(
                hair,
                points=hair.points[stays],
                normals=hair.normals[stays],
                colours=hair.colours[stays],
                stands=hair.held[stays],
                skin=skin,
                follows=None if hair.follows is None else hair.follows[stays],
            )
        parts = (ict_face.LASHES,) if name == "lashes" else (ict_face.FACE, ict_face.HEAD_AND_NECK)
        groom.write(out / f"{name}.hair", hair, rig.nearest(hair.held, parts), groom.widths(who).get(name, 0.0))
        if name == "scalp":
            scalp = hair
    rig.write(out / "head.rig")

    bpy.ops.export_scene.gltf(
        filepath=str(out / "head.glb"),
        export_format="GLB",
        export_yup=True,
        export_tangents=True,
        export_materials="EXPORT",
        export_image_format="NONE",
        export_cameras=False,
        export_lights=False,
    )
    glb_tangents.settle(out / "head.glb")
    if scalp is not None:  # against the head as it is drawn: the export splits some quads the other way
        guides.make(out / "scalp.hair", scalp, outside.of_head(out / "head.glb"))
    rims = (head.landmarks[42:48], head.landmarks[36:42])
    teeth = np.unique([i for polygon in head.faces[slice(*ict_face.TEETH)] for i in polygon])
    sidecar = {
        "source": options.scan.name if options.scan else f"seed {who.seed}",
        "expressions": rig.names,
        "iris_tint": list(who.iris),
        "teeth_front": round(float(head.vertices[teeth, 2].max()) * 0.01, 6),
        "landmarks": (head.landmarks * 0.01).round(6).tolist(),
        "eyes": [
            {
                "centre": (centre * 0.01).round(6).tolist(),
                "tip": round(tip * 0.01, 6),
                "iris": round(iris * 0.01, 6),
                "lids": lids(rim, centre, tip),
            }
            for (centre, tip), rim in zip(eyes, rims, strict=True)
        ],
    }
    if source is None:
        sidecar["widths"] = groom.widths(who)
        sidecar["taper"] = 0.7  # cut hair is nearly as thick at its ends: thinner, they let the light through
        # Hair is darker and redder until sun and washing have bleached it. Grey hair has nothing to bleach.
        sidecar["root_pigment"] = 1.1 * (1.0 - who.grey)
        sidecar["roughness"] = 0.54  # as far as the scales of real hair spread its shine; smoother looks wet
        sidecar["scatter"] = groom.scatter(who)
        sidecar["forward"] = 1.0  # soft light goes on through hair more than back: a gold edge with a lamp behind it
        sidecar["sclera_tint"] = person_skin.eye_white(who)
        sidecar["skin_profile"] = person_skin.scatter_profile(who)
    if join is not None:
        sidecar["mount"] = join.mount.T.round(6).tolist()
    (out / "head.json").write_text(json.dumps(sidecar, indent=1) + "\n", encoding="utf-8")
    triangles = {
        o.name: sum(len(p.vertices) - 2 for p in o.data.polygons) for o in bpy.data.objects if o.type == "MESH"
    }
    counts = {name: len(hair.points) for name, hair in strands.items()}
    godot_import.write(out)
    print("HEAD", json.dumps({"triangles": triangles, "strands": counts, "eyes": sidecar["eyes"]}))


if __name__ == "__main__":
    main(sys.argv[1:])
