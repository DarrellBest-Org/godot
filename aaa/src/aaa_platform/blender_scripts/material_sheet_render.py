"""Path-traced reference of the panels that ``addons/aaa_render/material_sheet.gd`` drew.

Reads the same ``request.json`` (maps as ``files``: absolute paths) and renders the ``sheet`` region of every material
under every light in Cycles: a square with a Principled BSDF fed by the same maps.

    python material_sheet_render.py -- <request.json> [samples]

Run it with Blender (``blender -b -P``) or with the ``bpy`` module's Python. Writes ``<id>_<light>_cycles.png`` and
prints one JSON line, ``REFERENCE {...}``.
"""

from __future__ import annotations

import json
import math
import sys
import time
from pathlib import Path

import bpy
from mathutils import Vector

REGION = "sheet"


def main(argv: list[str]) -> None:
    args = argv[argv.index("--") + 1 :] if "--" in argv else argv[1:]
    request = json.loads(Path(args[0]).read_text(encoding="utf-8"))
    samples = int(args[1]) if len(args) > 1 else 64
    out = Path(request["out"])
    started = time.monotonic()
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = samples
    scene.cycles.seed = 0
    scene.render.use_persistent_data = True  # keeps the maps loaded from one light to the next
    scene.cycles.use_adaptive_sampling = False
    scene.cycles.use_denoising = False
    scene.cycles.max_bounces = 2
    scene.cycles.pixel_filter_type = "BOX"  # a pixel is the plain average of the texels under it
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_mode = "RGB"
    scene.render.dither_intensity = 0.0
    scene.view_settings.view_transform = "Standard"
    scene.render.resolution_x = scene.render.resolution_y = int(request["panel"])
    scene.render.resolution_percentage = 100
    square = _square()
    sun, background = _stage()
    for name, maps in request["materials"].items():
        _show(square, maps["regions"][REGION])
        for light, setup in request["lights"].items():
            square.data.materials.clear()
            # Occlusion maps darken the light of the sky only, as in the engine.
            square.data.materials.append(_surface(maps["files"], occluded=setup["sun"] == 0.0))
            # Godot's sun of energy 1 lights a white surface to 1; Blender's strength is irradiance.
            sun.data.energy = math.pi * setup["sun"]
            sun.rotation_quaternion = Vector(setup["direction"]).to_track_quat("Z", "Y")
            background.inputs["Strength"].default_value = setup["sky"]
            scene.render.filepath = str(out / f"{name}_{light}_cycles.png")
            bpy.ops.render.render(write_still=True)
    report = {
        "blender": bpy.app.version_string,
        "samples": samples,
        "seconds": round(time.monotonic() - started, 1),
    }
    print("REFERENCE " + json.dumps(report))


def _square() -> bpy.types.Object:
    """One metre a side in the XY plane, facing +Z like Godot's QuadMesh."""
    mesh = bpy.data.meshes.new("Panel")
    mesh.from_pydata([(-0.5, -0.5, 0), (0.5, -0.5, 0), (0.5, 0.5, 0), (-0.5, 0.5, 0)], [], [(0, 1, 2, 3)])
    mesh.uv_layers.new(name="UVMap")
    square = bpy.data.objects.new("Panel", mesh)
    bpy.context.scene.collection.objects.link(square)
    return square


def _show(square: bpy.types.Object, region: list[float]) -> None:
    """Lays ``region`` of the maps on the square."""
    u, v, span = region
    top, bottom = 1.0 - v, 1.0 - v - span  # Blender counts v from the bottom of the image
    corners = [(u, bottom), (u + span, bottom), (u + span, top), (u, top)]
    for loop, uv in zip(square.data.uv_layers["UVMap"].data, corners, strict=True):
        loop.uv = uv
    square.data.update()


def _stage() -> tuple[bpy.types.Object, bpy.types.Node]:
    scene = bpy.context.scene
    lamp = bpy.data.lights.new("Sun", "SUN")
    lamp.angle = 0.0
    sun = bpy.data.objects.new("Sun", lamp)
    sun.rotation_mode = "QUATERNION"
    scene.collection.objects.link(sun)
    world = bpy.data.worlds.new("World")
    world.use_nodes = True
    background = world.node_tree.nodes["Background"]
    background.inputs["Color"].default_value = (1.0, 1.0, 1.0, 1.0)
    scene.world = world
    camera = bpy.data.cameras.new("View")
    camera.type = "ORTHO"
    camera.ortho_scale = 1.0
    placed = bpy.data.objects.new("View", camera)
    placed.location = (0.0, 0.0, 1.0)  # looks down -Z, +Y up, as in Godot
    scene.collection.objects.link(placed)
    scene.camera = placed
    return sun, background


def _surface(files: dict[str, str], *, occluded: bool) -> bpy.types.Material:
    material = bpy.data.materials.new("Surface")
    material.use_nodes = True
    nodes, links = material.node_tree.nodes, material.node_tree.links
    shader = nodes["Principled BSDF"]

    def texture(path: str, space: str) -> bpy.types.Node:
        node = nodes.new("ShaderNodeTexImage")
        node.image = bpy.data.images.load(path, check_existing=True)
        node.image.colorspace_settings.name = space
        node.interpolation = "Closest"
        return node

    links.new(texture(files["albedo"], "sRGB").outputs["Color"], shader.inputs["Base Color"])
    split = nodes.new("ShaderNodeSeparateColor")
    links.new(texture(files["arm"], "Non-Color").outputs["Color"], split.inputs["Color"])
    links.new(split.outputs["Green"], shader.inputs["Roughness"])
    links.new(split.outputs["Blue"], shader.inputs["Metallic"])
    bump = nodes.new("ShaderNodeNormalMap")
    links.new(texture(files["normal"], "Non-Color").outputs["Color"], bump.inputs["Color"])
    links.new(bump.outputs["Normal"], shader.inputs["Normal"])
    if occluded:
        black = nodes.new("ShaderNodeBsdfDiffuse")
        black.inputs["Color"].default_value = (0.0, 0.0, 0.0, 1.0)
        mix = nodes.new("ShaderNodeMixShader")
        links.new(split.outputs["Red"], mix.inputs[0])
        links.new(black.outputs["BSDF"], mix.inputs[1])
        links.new(shader.outputs["BSDF"], mix.inputs[2])
        links.new(mix.outputs["Shader"], nodes["Material Output"].inputs["Surface"])
    return material


if __name__ == "__main__":
    main(sys.argv)
