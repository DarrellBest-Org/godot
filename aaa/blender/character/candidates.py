"""A sheet of clay faces, one for each seed, to choose a person's bone structure from before building the head.

Usage: python candidates.py KIT PERSON.json OUT.jpg [--first 0] [--columns 10] [--rows 4]

The settings of the person apply to every face; only the seed differs. It counts up from ``--first``, along the rows
from the top left. Choosing one of 80 takes two minutes and beats correcting a face that came out wrong. Two builds of
the same seed give the same bones, so the face on the sheet is the one ``build_head.py`` makes.
"""

from __future__ import annotations

import argparse
import copy
import dataclasses
import math
from pathlib import Path

import ageing
import bones
import bpy
import expressions
import fit_scan
import ict_face
import numpy as np
import person

WIDTH, HEIGHT = 24.0, 27.0  # cm for each face
TURN = math.radians(-20.0)  # three quarters shows the nose, the jaw and the brow at once
PIXELS = 200  # across a face
BRIDGE = 27  # the landmark between the eyes


def seeds(first: int, columns: int, rows: int) -> list[list[int]]:
    """Which seed stands where on the sheet."""
    return [[first + row * columns + column for column in range(columns)] for row in range(rows)]


def material(name: str, colour: tuple[float, float, float], roughness: float) -> bpy.types.Material:
    made = bpy.data.materials.new(name)
    made.use_nodes = True
    surface = made.node_tree.nodes["Principled BSDF"]
    surface.inputs["Base Color"].default_value = (*colour, 1.0)
    surface.inputs["Roughness"].default_value = roughness
    return made


def ball(
    parent: bpy.types.Object, at: tuple[float, float, float], size: tuple[float, float, float], look: bpy.types.Material
) -> None:
    bpy.ops.mesh.primitive_uv_sphere_add(radius=1.0, segments=24, ring_count=12)
    made = bpy.context.object
    made.scale, made.location, made.parent = size, (at[0], -at[2], at[1]), parent
    made.data.materials.append(look)
    made.data.polygons.foreach_set("use_smooth", [True] * len(made.data.polygons))


def face(kit: Path, neutral: ict_face.Head, shapes: np.ndarray, who: person.Person) -> ict_face.Head:
    """The bones, the age and the resting lids and lips of this person, as ``build_head.py`` makes them."""
    head = copy.copy(neutral)
    head.vertices = ict_face.mix(neutral.vertices, shapes, who.seed, who.spread, who.sex, who.measures)
    bones.shape(head, who)
    ageing.age(head, who)
    skin = slice(ict_face.SKIN_VERTICES)
    head.vertices[skin] = fit_scan.close_lips(head.vertices)[skin]
    expressions.rest_lids(kit, head, who)
    return head


def stand(head: ict_face.Head, at: tuple[float, float], looks: dict[str, bpy.types.Material]) -> None:
    middle = head.landmarks[BRIDGE]
    mesh = bpy.data.meshes.new("face")
    mesh.from_pydata([(x, -z, y) for x, y, z in head.vertices - middle], [], head.faces[: ict_face.HEAD_AND_NECK[1]])
    mesh.materials.append(looks["skin"])
    mesh.polygons.foreach_set("use_smooth", [True] * len(mesh.polygons))
    made = bpy.data.objects.new("face", mesh)
    bpy.context.scene.collection.objects.link(made)
    made.location, made.rotation_euler[2] = (at[0], 0.0, at[1]), TURN
    for centre, radius in ict_face.eyeballs(head):
        x, y, z = centre - middle
        ball(made, (x, y, z + radius - 1.31), (1.25, 1.25, 1.25), looks["eye"])
        ball(made, (x, y, z + radius - 0.06), (0.58, 0.06, 0.58), looks["iris"])


def light_and_camera(columns: int, rows: int, out: Path) -> None:
    scene = bpy.context.scene
    lens = bpy.data.cameras.new("sheet")
    lens.type, lens.ortho_scale = "ORTHO", max(columns * WIDTH, rows * HEIGHT)
    camera = bpy.data.objects.new("sheet", lens)
    camera.location = ((columns - 1) * WIDTH / 2, -200.0, -(rows - 1) * HEIGHT / 2 - 2.0)
    camera.rotation_euler = (math.pi / 2, 0.0, 0.0)
    scene.collection.objects.link(camera)
    scene.camera = camera
    sun = bpy.data.lights.new("sun", "SUN")
    sun.energy, sun.angle = 3.2, 0.05
    lamp = bpy.data.objects.new("sun", sun)
    lamp.rotation_euler = (math.radians(52.0), 0.0, math.radians(35.0))
    scene.collection.objects.link(lamp)
    scene.world = bpy.data.worlds.new("sky")
    scene.world.use_nodes = True
    sky = scene.world.node_tree.nodes["Background"]
    sky.inputs[0].default_value, sky.inputs[1].default_value = (0.35, 0.42, 0.5, 1.0), 0.7
    scene.render.engine = "CYCLES"
    scene.cycles.samples, scene.cycles.use_denoising = 12, False
    scene.render.resolution_x = columns * PIXELS
    scene.render.resolution_y = round(rows * PIXELS * HEIGHT / WIDTH)
    scene.render.image_settings.file_format = "JPEG"
    scene.render.filepath = str(out.resolve())


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("kit", type=Path, help="ICT-FaceKit's FaceXModel folder")
    parser.add_argument("person", type=Path, help="settings, as for build_head.py --person")
    parser.add_argument("out", type=Path, help="the sheet, a .jpg")
    parser.add_argument("--first", type=int, default=0, help="seed of the first face")
    parser.add_argument("--seeds", help="only these, with commas between them, instead of counting up")
    parser.add_argument("--columns", type=int, default=10)
    parser.add_argument("--rows", type=int, default=4)
    args = parser.parse_args()
    who = person.load(args.person)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    looks = {
        "skin": material("skin", (0.55, 0.38, 0.30), 0.5),
        "eye": material("eye", (0.60, 0.57, 0.54), 0.2),
        "iris": material("iris", (0.05, 0.04, 0.03), 0.2),
    }
    neutral = ict_face.load(args.kit, 0, 0.0)
    shapes = np.array([ict_face._vertices(path) - neutral.vertices for path in sorted(args.kit.glob("identity*.obj"))])
    sheet = seeds(args.first, args.columns, args.rows)
    if args.seeds:
        some = [int(seed) for seed in args.seeds.split(",")]
        sheet = [some[i : i + args.columns] for i in range(0, len(some), args.columns)]
    for row, line in enumerate(sheet):
        for column, seed in enumerate(line):
            made = face(args.kit, neutral, shapes, dataclasses.replace(who, seed=seed))
            stand(made, (column * WIDTH, -row * HEIGHT), looks)
    light_and_camera(args.columns, len(sheet), args.out)
    bpy.ops.render.render(write_still=True)


if __name__ == "__main__":
    main()
