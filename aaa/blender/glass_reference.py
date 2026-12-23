"""Path-traced reference frames for the panes of addons/aaa_render/glass_check.gd: the same shots.json, in Cycles.

    aaa kit run blender/glass_reference.py -- OUT_DIR SHOTS.json [SAMPLES]

A pane is a real slab of glass: two faces (Glass BSDF; the back one rough where the shot asks, as frosted glass is
ground on one side) round an absorbing volume. Its front face is where the game's quad is. Writes <name>.f32: rows of
linear RGB 32-bit floats, top row first. Only panes of kind "glass" with constant parameters are supported.
"""

from __future__ import annotations

import json
import math
import sys
from pathlib import Path
from typing import Any

import bpy
import numpy as np
from mathutils import Euler, Matrix, Vector

#: Godot (y up, camera down -z) to Blender (z up).
TO_BLENDER = Matrix(((1, 0, 0), (0, 0, -1), (0, 1, 0)))


def _material(name: str) -> tuple[Any, Any, Any]:
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    material.node_tree.nodes.clear()
    return material, material.node_tree.nodes, material.node_tree.links


def _mesh(name: str, corners: list[Vector], faces: list[tuple[int, ...]], materials: list[Any]) -> Any:
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata([TO_BLENDER @ c for c in corners], [], faces)
    for material in materials:
        mesh.materials.append(material)
    thing = bpy.data.objects.new(name, mesh)
    bpy.context.collection.objects.link(thing)
    return mesh


def _square(size: float, z: float) -> list[Vector]:
    h = size / 2
    return [Vector((-h, -h, z)), Vector((h, -h, z)), Vector((h, h, z)), Vector((-h, h, z))]


def _backdrop(shot: dict[str, Any]) -> None:
    material, nodes, links = _material("backdrop")
    picture = nodes.new("ShaderNodeTexImage")
    picture.image = bpy.data.images.load(shot["backdrop"])
    light = nodes.new("ShaderNodeEmission")
    links.new(picture.outputs["Color"], light.inputs["Color"])
    links.new(light.outputs[0], nodes.new("ShaderNodeOutputMaterial").inputs["Surface"])
    mesh = _mesh("backdrop", _square(shot["backdrop_size"], shot.get("backdrop_z", 0.0)), [(0, 1, 2, 3)], [material])
    layer = mesh.uv_layers.new()
    for loop, uv in zip(layer.data, [(0, 0), (1, 0), (1, 1), (0, 1)], strict=True):
        loop.uv = uv


def _glass(params: dict[str, Any]) -> Any:
    """One material for the whole slab: Cycles only knows it has left a volume by the material it entered through.
    The rough face is told by the ray meeting it from inside."""
    material, nodes, links = _material("glass")
    surface = nodes.new("ShaderNodeBsdfGlass")
    surface.distribution = "GGX"
    surface.inputs["Color"].default_value = (1, 1, 1, 1)
    surface.inputs["IOR"].default_value = params["ior"]
    rough = nodes.new("ShaderNodeMath")
    rough.operation = "MULTIPLY"
    rough.inputs[1].default_value = params.get("roughness", 0.0)
    links.new(nodes.new("ShaderNodeNewGeometry").outputs["Backfacing"], rough.inputs[0])
    links.new(rough.outputs[0], surface.inputs["Roughness"])
    output = nodes.new("ShaderNodeOutputMaterial")
    links.new(surface.outputs[0], output.inputs["Surface"])
    colour = params.get("absorption_color", [1.0, 1.0, 1.0])
    if min(colour) < 1.0:
        volume = nodes.new("ShaderNodeVolumeAbsorption")
        # Blender's volume loses (1 - colour) * density a metre in each channel.
        loss = [-math.log(c) / params["absorption_distance"] for c in colour]
        density = max(loss) * 1.0001
        volume.inputs["Density"].default_value = density
        volume.inputs["Color"].default_value = (*(1.0 - v / density for v in loss), 1.0)
        links.new(volume.outputs[0], output.inputs["Volume"])
    return material


def _pane(pane: dict[str, Any]) -> None:
    params = pane["params"]
    turn = Euler((0.0, math.radians(pane.get("yaw", 0.0)), 0.0)).to_matrix()
    at = Vector((pane.get("x", 0.0), 0.0, pane["z"]))
    corners = _square(pane["size"], 0.0) + _square(pane["size"], -params["thickness"])
    faces = [(0, 1, 2, 3), (7, 6, 5, 4), (0, 4, 5, 1), (1, 5, 6, 2), (2, 6, 7, 3), (3, 7, 4, 0)]
    _mesh("pane", [turn @ c + at for c in corners], faces, [_glass(params)])


def _render(shot: dict[str, Any], size: list[int], samples: int, out: Path) -> None:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    world = bpy.data.worlds.new("world")
    scene.world = world
    world.use_nodes = True
    world.node_tree.nodes["Background"].inputs["Color"].default_value = (*shot.get("sky", [0.0, 0.0, 0.0]), 1.0)
    if "backdrop" in shot:
        _backdrop(shot)
    for pane in shot["panes"]:
        _pane(pane)
    lens = bpy.data.cameras.new("camera")
    camera = bpy.data.objects.new("camera", lens)
    bpy.context.collection.objects.link(camera)
    camera.location = TO_BLENDER @ Vector((0.0, 0.0, shot.get("camera_z", 2.0)))
    camera.rotation_euler = (math.pi / 2, 0.0, 0.0)
    lens.sensor_fit = "VERTICAL"
    if "ortho" in shot:
        lens.type = "ORTHO"
        lens.ortho_scale = shot["ortho"]
    else:
        lens.angle = math.radians(shot["fov"])
    scene.camera = camera
    scene.render.engine = "CYCLES"
    scene.cycles.samples = samples
    scene.cycles.use_denoising = False
    scene.cycles.seed = 1
    scene.cycles.max_bounces = scene.cycles.transmission_bounces = scene.cycles.glossy_bounces = 16
    scene.cycles.blur_glossy = 0.0
    scene.cycles.sample_clamp_indirect = 0.0
    scene.render.resolution_x, scene.render.resolution_y = size
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "OPEN_EXR"
    scene.render.image_settings.color_depth = "32"
    scene.render.filepath = str(out / f"{shot['name']}.exr")
    bpy.ops.render.render(write_still=True)
    image = bpy.data.images.load(scene.render.filepath)
    image.colorspace_settings.name = "Non-Color"
    pixels = np.zeros(size[0] * size[1] * 4, np.float32)
    image.pixels.foreach_get(pixels)
    pixels.reshape(size[1], size[0], 4)[::-1, :, :3].tofile(out / f"{shot['name']}.f32")
    print(f"REFERENCE {shot['name']}")


def main() -> None:
    args = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]
    out, shots = Path(args[0]), json.loads(Path(args[1]).read_text())
    out.mkdir(parents=True, exist_ok=True)
    for shot in shots["shots"]:
        _render(shot, shots["size"], int(args[2]) if len(args) > 2 else 128, out)


if __name__ == "__main__":
    main()
