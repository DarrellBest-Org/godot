"""Path-traces the portrait slice in Cycles: the same head, strands, maps, camera, lamps and sky as portrait.tscn.

    python portrait_reference.py <aaa/game> <out.png> [--view view_1_portrait] [--size 1000] [--samples 64] [--linear]
        [--face mouthSmile_L=0.8,mouthSmile_R=0.8]

It is the yardstick for the aaa_character shaders. Skin is a random walk, hair a Principled Hair curve per strand, the
cornea refracts to a real iris disc. Only the inputs are shared with Godot. The lamps match: a Godot spot of energy E
with attenuation 2 is a Blender spot of E x 4 pi^2 watts. Keep VIEWS and LAMPS equal to build_portrait.gd's.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any

import bpy
import numpy as np
from mathutils import Vector

sys.path.insert(0, str(Path(__file__).resolve().parent))
import expressions
import groom

VIEWS = {
    "view_1_portrait": (15.0, (0.28, 0.03, 1.25), (0.0, -0.012, 0.03)),
    "view_2_close": (12.0, (0.3, 0.03, 0.9), (0.015, 0.0, 0.09)),
    "view_3_side": (13.0, (-0.95, 0.03, 0.65), (-0.01, -0.005, 0.02)),
    "view_4_eye": (6.0, (0.12, 0.05, 0.7), (0.032, 0.035, 0.09)),
}
LAMPS = (((0.75, 0.55, 0.85), 1.98, (1.0, 0.95, 0.88)), ((-0.8, 0.45, -0.75), 1.56, (0.85, 0.92, 1.0)))
SKY_ENERGY = 0.45
BACKDROP = (0.128, 0.137, 0.142)  # sRGB, as it comes out in the Godot frame: it is not part of the comparison
CLOTH_TINT, FUZZ_TINT = (0.17, 0.175, 0.19), (0.45, 0.46, 0.5)
WIDTHS = {"scalp": 0.00007, "beard": 0.00009, "brows": 0.00007, "fuzz": 0.00002, "lashes": 0.00008}
# Metres. AaaSkinScatter's light-skin profile (0.80, 0.38, 0.20 mm) as the mean free path of Cycles' random walk.
SKIN_RADIUS = (0.00656, 0.00207, 0.00087)
# The same for its dark-skin profile (0.55, 0.25, 0.15 mm), less certain: the two part ways in dark skin.
DARK_SKIN_RADIUS = (0.0019, 0.0006, 0.0003)
PUPIL, PHOTO_PUPIL, IRIS_DEPTH = 0.36, 0.32, 0.576  # eye.gdshader's
# The mouth: mouth.gdshader's colours (sRGB) and kit numbers. Keep them equal.
TONGUE, TONGUE_COAT, PAPILLAE = (0.72, 0.4, 0.38), (0.76, 0.55, 0.51), (0.7, 0.27, 0.27)
GUM, MUCOSA, LINING = (0.77, 0.47, 0.45), (0.66, 0.28, 0.27), (0.64, 0.31, 0.28)
ENAMEL, ENAMEL_NECK, ENAMEL_TIP = (0.87, 0.83, 0.75), (0.82, 0.71, 0.55), (0.79, 0.8, 0.79)
TONGUE_POLYGON = 16579  # of the kit: the tongue comes last in its gums
BITE_FRONT, BITE_BACK = (18150, 20176), (17099, 19286)  # kit vertices: tips of an upper and a lower tooth
FLESH_RADIUS = (0.003, 0.001, 0.0007)
ENAMEL_RADIUS = (0.0012, 0.0009, 0.0006)


def linear(colour: tuple[float, ...]) -> tuple[float, ...]:
    return tuple(c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in colour)


def place(point: tuple[float, ...]) -> Vector:
    """Godot's axes (Y up) to Blender's (Z up)."""
    return Vector((point[0], -point[2], point[1]))


class Nodes:
    """A material's node tree, with less typing."""

    def __init__(self, name: str) -> None:
        self.material = bpy.data.materials.new(name)
        self.material.use_nodes = True
        self.tree = self.material.node_tree
        self.tree.nodes.clear()

    def add(self, kind: str, inputs: dict[str | int, Any] | None = None, **settings: Any) -> Any:
        node = self.tree.nodes.new(kind)
        for key, value in settings.items():
            setattr(node, key, value)
        for key, value in (inputs or {}).items():
            if isinstance(value, bpy.types.NodeSocket):
                self.tree.links.new(value, node.inputs[key])
            else:
                node.inputs[key].default_value = value
        return node

    def math(self, operation: str, a: Any, b: Any) -> Any:
        return self.add("ShaderNodeMath", {0: a, 1: b}, operation=operation).outputs[0]

    def vector(self, operation: str, a: Any, b: Any) -> Any:
        other = "Scale" if operation == "SCALE" else 1
        return self.add("ShaderNodeVectorMath", {0: a, other: b}, operation=operation).outputs[0]

    def ramp(self, value: Any, low: float, high: float, start: float, end: float) -> Any:
        inputs = {0: value, 1: low, 2: high, 3: start, 4: end}
        return self.add("ShaderNodeMapRange", inputs, interpolation_type="SMOOTHSTEP").outputs[0]

    def image(self, path: Path, at: Any = None, *, colour: bool = False, **settings: Any) -> Any:
        picture = bpy.data.images.load(str(path), check_existing=True)
        picture.colorspace_settings.name = "sRGB" if colour else "Non-Color"
        inputs = {} if at is None else {0: at}
        return self.add("ShaderNodeTexImage", inputs, image=picture, **settings).outputs[0]

    def done(self, shader: Any) -> Any:
        self.add("ShaderNodeOutputMaterial", {0: shader})
        return self.material


def skin(folder: Path, part: str, radius: tuple[float, ...]) -> Any:
    n = Nodes(f"skin_{part}")
    surface = n.add("ShaderNodeSeparateColor", {0: n.image(folder / f"{part}_surface.jpg")})
    oil = n.math("SUBTRACT", 1.0, n.math("MULTIPLY", surface.outputs[1], 0.25))
    colour = n.image(folder / f"{part}_albedo.jpg", colour=True)
    normal = n.image(folder / f"{part}_normal.png")
    if (folder / f"{part}_folds.png").exists():
        shown = n.add("ShaderNodeAttribute", attribute_name="folded").outputs["Fac"]
        folds = n.image(folder / f"{part}_folds.png")
        valleys = n.add("ShaderNodeSeparateColor", {0: folds}).outputs[2]
        light = n.math("ADD", 1.0, n.math("MULTIPLY", shown, n.math("SUBTRACT", valleys, 1.0)))
        colour = n.vector("SCALE", colour, light)
        tilt = n.vector("MULTIPLY", n.vector("SUBTRACT", folds, (0.5, 0.5, 0.5)), (1.0, 1.0, 0.0))
        normal = n.vector("ADD", normal, n.vector("SCALE", tilt, shown))
    inputs = {
        "Base Color": colour,
        "Roughness": n.math("MULTIPLY", surface.outputs[0], oil),
        "Specular IOR Level": n.math("MULTIPLY", surface.outputs[2], 0.35),
        "Normal": n.add("ShaderNodeNormalMap", {"Color": normal}).outputs[0],
        "Subsurface Weight": 1.0,
        "Subsurface Radius": radius,
        "Subsurface Scale": 1.0,
    }
    return n.done(n.add("ShaderNodeBsdfPrincipled", inputs, subsurface_method="RANDOM_WALK_SKIN").outputs[0])


def cloth(textures: Path) -> Any:
    n = Nodes("cloth")
    at = n.add("ShaderNodeTexCoord").outputs["Object"]
    at = n.add("ShaderNodeMapping", {0: at, "Scale": (1.0 / 0.012,) * 3}).outputs[0]
    weave = n.image(textures / "knit_height.png", at, projection="BOX", projection_blend=0.3)
    inputs = {
        "Base Color": (*linear(CLOTH_TINT), 1.0),
        "Roughness": 0.85,
        "Specular IOR Level": 0.3,
        "Sheen Weight": 0.35,
        "Sheen Roughness": 0.45,
        "Sheen Tint": (*linear(FUZZ_TINT), 1.0),
        "Normal": n.add("ShaderNodeBump", {"Height": weave, "Strength": 0.6, "Distance": 0.0002}).outputs[0],
    }
    return n.done(n.add("ShaderNodeBsdfPrincipled", inputs).outputs[0])


def tears() -> Any:
    n = Nodes("tears")
    clear = n.add("ShaderNodeBsdfTransparent").outputs[0]
    shine = n.add("ShaderNodeBsdfAnisotropic", {"Roughness": 0.18}).outputs[0]
    fresnel = n.add("ShaderNodeFresnel", {0: 1.34}).outputs[0]
    return n.done(n.add("ShaderNodeMixShader", {0: fresnel, 1: clear, 2: shine}).outputs[0])


def smooth(low: float, high: float, value: np.ndarray) -> np.ndarray:
    t = np.clip((value - low) / (high - low), 0.0, 1.0)
    return t * t * (3.0 - 2.0 * t)


def mouth_parts(thing: Any, rig: expressions.Face) -> None:
    """What mouth.gdshader works out for each vertex, as attributes: where it is at rest, and which tissue."""
    mesh = thing.data
    points = np.empty(len(mesh.vertices) * 3, np.float32)
    mesh.vertices.foreach_get("co", points)
    mesh.attributes.new("rest", "FLOAT_VECTOR", "POINT").data.foreach_set("vector", points)
    x, up, forward = points[::3], points[2::3], -points[1::3]
    vertices = np.empty(len(mesh.loops), np.int32)
    mesh.loops.foreach_get("vertex_index", vertices)
    ties = np.empty(len(mesh.loops) * 2, np.float32)
    mesh.uv_layers[1].data.foreach_get("uv", ties)
    triangle = np.zeros(len(mesh.vertices))
    triangle[vertices] = ties[::2]
    front, back = rig.rest[list(BITE_FRONT)].mean(0), rig.rest[list(BITE_BACK)].mean(0)
    along = np.clip((forward - back[2]) / (front[2] - back[2]), 0.0, 1.2)
    bite = np.abs(up - (back[1] + (front[1] - back[1]) * along))
    parts = {
        "tongue": triangle >= 2 * TONGUE_POLYGON,
        "coat": smooth(0.088, 0.068, forward) * smooth(0.014, 0.004, np.abs(x)),
        "mucosa": smooth(0.011, 0.018, bite),
        "neck": smooth(0.003, 0.0095, bite),
        "tip": smooth(0.002, 0.0, bite) * smooth(0.082, 0.09, forward),
    }
    for name, values in parts.items():
        mesh.attributes.new(name, "FLOAT", "POINT").data.foreach_set("value", values.astype(np.float32))


def mixed(n: Nodes, share: Any, a: Any, b: Any) -> Any:
    a, b = ((*linear(c), 1.0) if isinstance(c, tuple) else c for c in (a, b))
    return n.add("ShaderNodeMix", {0: share, 6: a, 7: b}, data_type="RGBA").outputs[2]


def wet(name: str, tissue: str) -> Any:
    """Flesh inside the mouth ("gums" or "lining") or "teeth", as mouth.gdshader paints it."""
    n = Nodes(name)

    def part(attribute: str) -> Any:
        return n.add("ShaderNodeAttribute", attribute_name=attribute).outputs["Fac"]

    at = n.add("ShaderNodeAttribute", attribute_name="rest").outputs["Vector"]

    def noise(size: float) -> Any:
        return n.add("ShaderNodeTexNoise", {"Vector": at, "Scale": 1.0 / size, "Detail": 1.0}).outputs[0]

    lumps, rough, radius, ior = noise(0.004), 0.2, FLESH_RADIUS, 1.4
    if tissue == "teeth":
        colour = mixed(n, part("neck"), ENAMEL, ENAMEL_NECK)
        colour = mixed(n, n.math("MULTIPLY", part("tip"), 0.6), colour, ENAMEL_TIP)
        height, rough, radius, ior = n.math("MULTIPLY", lumps, 0.00012), 0.12, ENAMEL_RADIUS, 1.55
    elif tissue == "lining":
        colour, height = mixed(n, 0.0, LINING, LINING), n.math("MULTIPLY", lumps, 0.0005)
    else:
        gum = mixed(n, part("mucosa"), GUM, MUCOSA)
        dots = n.add("ShaderNodeTexVoronoi", {"Vector": at, "Scale": 1.0 / 0.0016}).outputs["Distance"]
        dots = n.math("MULTIPLY", n.ramp(dots, 0.32, 0.16, 0.0, 1.0), part("tongue"))
        coat = n.math("MULTIPLY", part("coat"), n.ramp(noise(0.003), 0.3, 0.7, 0.3, 1.0))
        tongue = mixed(n, n.math("MULTIPLY", dots, 0.25), mixed(n, coat, TONGUE, TONGUE_COAT), PAPILLAE)
        colour = mixed(n, part("tongue"), gum, tongue)
        carpet = n.math("MULTIPLY", noise(0.0005), n.math("MULTIPLY", part("tongue"), 0.0003))
        height = n.math("ADD", n.math("MULTIPLY", lumps, 0.0004), carpet)
        height = n.math("ADD", height, n.math("MULTIPLY", dots, 0.00005))
        rough = n.math("ADD", 0.2, n.math("MULTIPLY", part("tongue"), 0.1))
    inputs = {
        "Base Color": colour,
        "Roughness": rough,
        "IOR": ior,
        "Normal": n.add("ShaderNodeBump", {"Height": height, "Strength": 1.0, "Distance": 1.0}).outputs[0],
        "Subsurface Weight": 1.0,
        "Subsurface Radius": radius,
        "Subsurface Scale": 1.0,
    }
    return n.done(n.add("ShaderNodeBsdfPrincipled", inputs, subsurface_method="RANDOM_WALK").outputs[0])


def eyeball(textures: Path, tip: float, iris: float, tint: tuple[float, ...]) -> Any:
    """White tissue with a window of glass over the iris. Shadow rays pass the glass, so the lamps reach the iris."""
    n = Nodes("eyeball")
    uv = n.add("ShaderNodeUVMap").outputs[0]
    photo = n.image(textures / "sclera.jpg", uv, colour=True, extension="EXTEND")
    inputs = {
        "Base Color": n.vector("MULTIPLY", photo, linear(tint)),
        "Roughness": 0.05,
        "Specular IOR Level": 0.42,
        "Subsurface Weight": 1.0,
        "Subsurface Radius": SKIN_RADIUS,
        "Subsurface Scale": 0.4,
    }
    white = n.add("ShaderNodeBsdfPrincipled", inputs).outputs[0]
    glass = n.add("ShaderNodeBsdfGlass", {"Roughness": 0.0, "IOR": 1.376}).outputs[0]
    shadow = n.add("ShaderNodeLightPath").outputs["Is Shadow Ray"]
    clear = n.add("ShaderNodeBsdfTransparent").outputs[0]
    cornea = n.add("ShaderNodeMixShader", {0: shadow, 1: glass, 2: clear}).outputs[0]
    middle = n.add("ShaderNodeVectorMath", {0: uv, 1: (0.5, 0.5, 0.0)}, operation="SUBTRACT").outputs[0]
    away = n.add("ShaderNodeVectorMath", {0: middle}, operation="LENGTH").outputs["Value"]
    rim = 0.5 * iris / tip
    edge = n.ramp(away, 0.87 * rim, 1.06 * rim, 0.0, 1.0)
    return n.done(n.add("ShaderNodeMixShader", {0: edge, 1: cornea, 2: white}).outputs[0])


def add_iris(textures: Path, ball: Any, tip: float, iris: float, tint: tuple[float, ...]) -> None:
    """A flat disc behind the cornea with the iris photo stretched to the pupil, as eye.gdshader does it."""
    around, rings = 96, (0.0, 0.18, 0.35, 0.374, 0.5, 0.65, 0.8, 0.9, 1.0, 1.08)
    points, uvs, radii = [], [], []
    for r in rings:
        photo = r / PUPIL * PHOTO_PUPIL if r < PUPIL else PHOTO_PUPIL + (1 - PHOTO_PUPIL) * (r - PUPIL) / (1 - PUPIL)
        for step in range(around):
            c, s = math.cos(2 * math.pi * step / around), math.sin(2 * math.pi * step / around)
            points.append((r * iris * c, -(tip - IRIS_DEPTH * iris), r * iris * s))
            uvs.append((0.5 + 0.5 * min(photo, 1.0) * c, 0.5 + 0.5 * min(photo, 1.0) * s))
            radii.append(r)
    faces = [
        (a * around + s, a * around + (s + 1) % around, (a + 1) * around + (s + 1) % around, (a + 1) * around + s)
        for a in range(len(rings) - 1)
        for s in range(around)
    ]
    mesh = bpy.data.meshes.new("iris")
    mesh.from_pydata(points, [], faces)
    mesh.attributes.new("off_axis", "FLOAT", "POINT").data.foreach_set("value", radii)
    layer = mesh.uv_layers.new(name="UVMap")
    for loop in mesh.loops:
        layer.data[loop.index].uv = uvs[loop.vertex_index]
    n = Nodes("iris")
    radius = n.add("ShaderNodeAttribute", attribute_name="off_axis").outputs["Fac"]
    shade = n.math("MULTIPLY", n.ramp(radius, PUPIL - 0.03, PUPIL + 0.035, 0, 1), n.ramp(radius, 0.8, 1, 1, 0.28))
    photo = n.image(textures / "iris.png", n.add("ShaderNodeUVMap").outputs[0], colour=True, extension="EXTEND")
    tinted = n.add("ShaderNodeVectorMath", {0: photo, 1: linear(tint)}, operation="MULTIPLY").outputs[0]
    dark = n.add("ShaderNodeVectorMath", {0: tinted, "Scale": shade}, operation="SCALE").outputs[0]
    mesh.materials.append(n.done(n.add("ShaderNodeBsdfDiffuse", {0: dark}).outputs[0]))
    disc = bpy.data.objects.new("iris", mesh)
    disc.location = ball.matrix_world.translation
    bpy.context.scene.collection.objects.link(disc)


def folds_shown(gathered: np.ndarray) -> np.ndarray:
    """As in skin.gdshader: folds start late, then deepen."""
    return np.clip((gathered - 0.1) * 1.2, 0.0, 1.2)


def pose(thing: Any, face: expressions.Face) -> None:
    """Moves a mesh with the face rig, as rig_mesh in rig.gdshaderinc does; its UV layers say where it is tied."""
    mesh = thing.data
    vertices = np.empty(len(mesh.loops), np.int32)
    mesh.loops.foreach_get("vertex_index", vertices)
    tie = np.zeros((len(mesh.vertices), 4), np.float32)
    for n, layer in enumerate(mesh.uv_layers[1:3]):
        uv = np.empty(len(mesh.loops) * 2, np.float32)
        layer.data.foreach_get("uv", uv)
        uv = uv.reshape(-1, 2)
        tie[vertices, 2 * n], tie[vertices, 2 * n + 1] = uv[:, 0], 1.0 - uv[:, 1]
    second, third = tie[:, 1], tie[:, 2]
    share = np.stack([1.0 - second - third, second, third], 1)
    corners = face.corners[np.round(tie[:, 0]).astype(int)]
    step = np.einsum("nc,ncx->nx", share, (face.moved - face.rest)[corners])
    folded = mesh.attributes.new("folded", "FLOAT", "POINT")
    folded.data.foreach_set("value", folds_shown((share * face.folded[corners]).sum(1)).astype(np.float32))
    points = np.empty(len(mesh.vertices) * 3, np.float32)
    mesh.vertices.foreach_get("co", points)
    points += np.stack([step[:, 0], -step[:, 2], step[:, 1]], 1).astype(np.float32).ravel()
    mesh.vertices.foreach_set("co", points)
    mesh.normals_split_custom_set([(0.0, 0.0, 0.0)] * len(mesh.loops))  # worked out again from the moved surface


def add_hair(path: Path, width: float, rig: expressions.Face) -> None:
    points, _, colours, ties = groom.read(path)
    points = expressions.follow(points, rig.rest[rig.corners[ties]], rig.moved[rig.corners[ties]])
    strands, per = points.shape[:2]
    curves = bpy.data.hair_curves.new(path.stem)
    curves.add_curves([per] * strands)
    blender = np.stack([points[..., 0], -points[..., 2], points[..., 1]], -1).astype(np.float32)
    curves.attributes["position"].data.foreach_set("vector", blender.ravel())
    radius = curves.attributes.get("radius") or curves.attributes.new("radius", "FLOAT", "POINT")
    along = width / 2.0 * (1.0 - 0.65 * np.linspace(0.0, 1.0, per) ** 2)
    radius.data.foreach_set("value", np.tile(along, strands).astype(np.float32))
    tone = curves.attributes.new("tone", "FLOAT_COLOR", "CURVE")
    tone.data.foreach_set("color", np.hstack([colours, np.ones((strands, 1))]).astype(np.float32).ravel())
    n = Nodes(path.stem)
    colour = n.add("ShaderNodeAttribute", attribute_name="tone").outputs["Color"]
    fibre = n.add("ShaderNodeBsdfHairPrincipled", parametrization="COLOR")
    n.tree.links.new(colour, fibre.inputs["Color"])
    fibre.inputs["Roughness"].default_value = fibre.inputs["Radial Roughness"].default_value = 0.3
    curves.materials.append(n.done(fibre.outputs[0]))
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(path.stem, curves))


def add_sky(panorama: Path) -> None:
    """The slice's sky as light only: the camera sees the plain backdrop."""
    world = bpy.data.worlds.new("sky")
    bpy.context.scene.world = world
    world.use_nodes = True
    tree = world.node_tree
    link, new = tree.links.new, tree.nodes.new
    picture = new("ShaderNodeTexEnvironment")
    picture.image = bpy.data.images.load(str(panorama))
    turn = new("ShaderNodeMapping")
    turn.inputs["Rotation"].default_value = (0.0, 0.0, math.radians(90.0))  # Godot's panorama is centred on -Z
    link(new("ShaderNodeTexCoord").outputs["Generated"], turn.inputs[0])
    link(turn.outputs[0], picture.inputs[0])
    light, backdrop, mix = new("ShaderNodeBackground"), new("ShaderNodeBackground"), new("ShaderNodeMixShader")
    link(picture.outputs[0], light.inputs[0])
    light.inputs[1].default_value = SKY_ENERGY
    backdrop.inputs[0].default_value = (*linear(BACKDROP), 1.0)
    link(new("ShaderNodeLightPath").outputs["Is Camera Ray"], mix.inputs[0])
    link(light.outputs[0], mix.inputs[1])
    link(backdrop.outputs[0], mix.inputs[2])
    link(mix.outputs[0], tree.nodes["World Output"].inputs[0])


def aim(thing: Any, at: tuple[float, ...], target: tuple[float, ...]) -> None:
    thing.location = place(at)
    thing.rotation_euler = (place(target) - place(at)).to_track_quat("-Z", "Y").to_euler()
    bpy.context.scene.collection.objects.link(thing)


def main(argv: list[str]) -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("game", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--view", choices=VIEWS, default="view_1_portrait")
    parser.add_argument("--size", type=int, default=1000)
    parser.add_argument("--samples", type=int, default=64)
    parser.add_argument("--linear", action="store_true", help="no AgX, for measuring against a linear Godot frame")
    parser.add_argument("--head", type=Path, help="folder of another head than the slice's")
    parser.add_argument("--face", default="", help="expressions, as jawOpen=0.5,mouthSmile_L=1")
    options = parser.parse_args(argv)
    face = {name: float(value) for name, value in (part.split("=") for part in options.face.split(",") if part)}
    slice_folder = options.game / "slices" / "portrait"
    textures = options.game / "addons" / "aaa_character" / "textures"
    head = options.head or slice_folder / "head"

    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    bpy.ops.import_scene.gltf(filepath=str(head / "head.glb"))
    measures = json.loads((head / "head.json").read_text(encoding="utf-8"))
    radius = DARK_SKIN_RADIUS if measures.get("skin_profile") == 1 else SKIN_RADIUS
    looks = {
        "skin_face": skin(head, "face", radius),
        "skin_body": skin(head, "body", radius),
        "cloth": cloth(textures),
        "tears": tears(),
        "teeth": wet("teeth", "teeth"),
        "gums": wet("gums", "gums"),
        "lining": wet("lining", "lining"),
    }
    rig = expressions.read(head / "head.rig", face, measures["expressions"])
    for name in ("Mouth", "Teeth"):
        mouth_parts(bpy.data.objects[name], rig)
    for name in ("Skin", "Mouth", "Teeth", "Tears") if face else ():
        pose(bpy.data.objects[name], rig)
    for thing in [o for o in scene.objects if o.type == "MESH"]:
        for slot in thing.material_slots:
            look = "lining" if thing.name == "Mouth" else slot.material.name.split(".")[0]
            slot.material = looks.get(look, slot.material)
    white = tuple(measures.get("sclera_tint", (1.0, 1.0, 1.0)))
    for name, eye in zip(("EyeL", "EyeR"), measures["eyes"], strict=True):
        ball = bpy.data.objects[name]
        ball.data.materials.clear()
        ball.data.materials.append(eyeball(textures, eye["tip"], eye["iris"], white))
        add_iris(textures, ball, eye["tip"], eye["iris"], tuple(measures["iris_tint"]))
    for name, width in (WIDTHS | measures.get("widths", {})).items():
        if (head / f"{name}.hair").exists():
            add_hair(head / f"{name}.hair", width, rig)
    add_sky(slice_folder / "studio.hdr")
    for at, energy, colour in LAMPS:
        lamp = bpy.data.lights.new("lamp", "SPOT")
        lamp.energy = energy * 4.0 * math.pi**2
        lamp.color = linear(colour)
        lamp.spot_size, lamp.spot_blend, lamp.shadow_soft_size = math.radians(32.0), 0.15, 0.08
        aim(bpy.data.objects.new("lamp", lamp), at, (0.0, -0.02, 0.02))
    fov, at, target = VIEWS[options.view]
    camera = bpy.data.cameras.new("camera")
    camera.angle, camera.clip_start = math.radians(fov), 0.01
    scene.camera = bpy.data.objects.new("camera", camera)
    aim(scene.camera, at, target)

    scene.render.engine = "CYCLES"
    scene.cycles.samples = options.samples
    scene.cycles.use_denoising = True
    scene.cycles.max_bounces = 12
    scene.cycles.transparent_max_bounces = 16
    scene.cycles_curves.shape = "RIBBONS"
    scene.render.resolution_x = scene.render.resolution_y = options.size
    scene.view_settings.view_transform = "Standard" if options.linear else "AgX"
    scene.render.filepath = str(options.out.resolve())
    bpy.ops.render.render(write_still=True)


if __name__ == "__main__":
    main(sys.argv[1:])
