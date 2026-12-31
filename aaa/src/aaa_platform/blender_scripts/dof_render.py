"""Path-traced reference of the depth of field scene that ``slices/dof/dof_edges.gd`` drew.

Reads that script's ``scene.json`` (camera, lens, quads) and ``picture_<n>.png``, and renders every case in Cycles
through a round, open aperture. All surfaces only emit, so a pixel is what the lens gathers and nothing else.

    python dof_render.py -- <folder> [samples]

Run it with Blender (``blender -b -P``) or with the ``bpy`` module's Python. Writes ``<case>_cycles.rgbf`` (linear RGB
32-bit floats, top row first) and prints one JSON line, ``REFERENCE {...}``.
"""

from __future__ import annotations

import json
import math
import sys
import time
from pathlib import Path

import bpy
import numpy as np


def main(argv: list[str]) -> None:
    args = argv[argv.index("--") + 1 :] if "--" in argv else argv[1:]
    folder = Path(args[0])
    samples = int(args[1]) if len(args) > 1 else 256
    info = json.loads((folder / "scene.json").read_text(encoding="utf-8"))
    started = time.monotonic()
    for case, quads in info["cases"].items():
        bpy.ops.wm.read_factory_settings(use_empty=True)
        _settings(info["size"], samples)
        _camera(info)
        for number, quad in enumerate(quads):
            _quad(f"{case}_{number}", quad, folder)
        picture = folder / f"{case}_cycles.exr"
        bpy.context.scene.render.filepath = str(picture)
        bpy.ops.render.render(write_still=True)
        _raw(picture).tofile(folder / f"{case}_cycles.rgbf")
        picture.unlink()
    report = {
        "blender": bpy.app.version_string,
        "samples": samples,
        "seconds": round(time.monotonic() - started, 1),
    }
    print("REFERENCE " + json.dumps(report))


def _settings(size: list[int], samples: int) -> None:
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = samples
    scene.cycles.seed = 0
    scene.cycles.use_adaptive_sampling = False
    scene.cycles.use_denoising = False
    scene.cycles.max_bounces = 0
    scene.cycles.sample_clamp_direct = 0.0  # the wall is brighter than white
    scene.cycles.pixel_filter_type = "BOX"
    scene.render.image_settings.file_format = "OPEN_EXR"
    scene.render.image_settings.color_mode = "RGB"
    scene.render.image_settings.color_depth = "32"
    scene.render.resolution_x, scene.render.resolution_y = size
    scene.render.resolution_percentage = 100


def _camera(info: dict) -> None:
    """Godot's camera is at the origin and looks down -Z with Y up, as Blender's own does, so the axes stay."""
    camera = bpy.data.cameras.new("Lens")
    camera.sensor_fit = "VERTICAL"
    camera.sensor_height = info["sensor_mm"]
    # Blender frames by the focal length alone. Focused close, a lens sits further from the sensor and sees less, which
    # is in Godot's field of view, so the framing comes from that and the aperture from the real focal length.
    camera.lens = info["sensor_mm"] / (2.0 * math.tan(math.radians(info["fov_degrees"]) / 2.0))
    camera.clip_start, camera.clip_end = 0.05, 100.0
    camera.dof.use_dof = True
    camera.dof.focus_distance = info["focus_m"]
    camera.dof.aperture_fstop = camera.lens / (info["focal_mm"] / info["f_stop"])
    placed = bpy.data.objects.new("Lens", camera)
    bpy.context.scene.collection.objects.link(placed)
    bpy.context.scene.camera = placed


def _quad(name: str, quad: dict, folder: Path) -> None:
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(quad["corners"], [], [(0, 1, 2, 3)])
    across, down = quad["repeats"]
    # Godot's v runs down from the picture's top, Blender's up from its bottom.
    corners = ((0.0, 1.0), (across, 1.0), (across, 1.0 - down), (0.0, 1.0 - down))
    layer = mesh.uv_layers.new(name="UVMap")
    for loop in mesh.loops:
        layer.data[loop.index].uv = corners[loop.vertex_index]
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    nodes, links = material.node_tree.nodes, material.node_tree.links
    nodes.clear()
    texture = nodes.new("ShaderNodeTexImage")
    texture.image = bpy.data.images.load(str(folder / f"picture_{quad['picture']}.png"), check_existing=True)
    texture.image.colorspace_settings.name = "sRGB"
    emission = nodes.new("ShaderNodeEmission")
    emission.inputs["Strength"].default_value = quad["light"]
    output = nodes.new("ShaderNodeOutputMaterial")
    links.new(texture.outputs["Color"], emission.inputs["Color"])
    links.new(emission.outputs["Emission"], output.inputs["Surface"])
    mesh.materials.append(material)
    bpy.context.scene.collection.objects.link(bpy.data.objects.new(name, mesh))


def _raw(path: Path) -> np.ndarray:
    image = bpy.data.images.load(str(path))
    width, height = image.size
    pixels = np.empty(width * height * 4, np.float32)
    image.pixels.foreach_get(pixels)
    return pixels.reshape(height, width, 4)[::-1, :, :3]


if __name__ == "__main__":
    main(sys.argv)
