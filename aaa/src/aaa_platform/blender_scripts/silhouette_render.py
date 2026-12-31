"""Path-traced reference of the displaced tile that ``addons/aaa_render/silhouette_check.gd`` drew.

Reads that script's ``scene.json`` (tile, cameras) and ``heights.f32`` (the height field), builds the displaced tile
as a mesh and renders every view in Cycles with a clear background, so the picture's alpha is the tile's outline.

    python silhouette_render.py -- <folder> [samples]

Run it with Blender (``blender -b -P``) or with the ``bpy`` module's Python. Writes ``<view>_cycles.png`` and prints
one JSON line, ``REFERENCE {...}``.
"""

from __future__ import annotations

import json
import math
import sys
import time
from pathlib import Path

import bpy
import numpy as np
from mathutils import Matrix, Vector


def main(argv: list[str]) -> None:
    args = argv[argv.index("--") + 1 :] if "--" in argv else argv[1:]
    folder = Path(args[0])
    samples = int(args[1]) if len(args) > 1 else 32
    info = json.loads((folder / "scene.json").read_text(encoding="utf-8"))
    started = time.monotonic()
    bpy.ops.wm.read_factory_settings(use_empty=True)
    _tile(info, np.fromfile(folder / "heights.f32", dtype="<f4"))
    _light()
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = samples
    scene.cycles.seed = 0
    scene.cycles.use_adaptive_sampling = False
    scene.cycles.use_denoising = False
    scene.cycles.max_bounces = 2
    scene.cycles.pixel_filter_type = "BOX"  # a pixel's alpha is the share of that pixel the tile covers
    scene.render.film_transparent = True
    scene.render.image_settings.file_format = "PNG"
    scene.render.image_settings.color_mode = "RGBA"
    scene.view_settings.view_transform = "Standard"
    scene.render.resolution_x, scene.render.resolution_y = info["size"]
    scene.render.resolution_percentage = 100
    for name, view in info["views"].items():
        _camera(view)
        scene.render.filepath = str(folder / f"{name}_cycles.png")
        bpy.ops.render.render(write_still=True)
    report = {
        "ok": True,
        "blender": bpy.app.version_string,
        "samples": samples,
        "seconds": round(time.monotonic() - started, 1),
    }
    print("REFERENCE " + json.dumps(report))


def _to_blender(vector: list[float]) -> tuple[float, float, float]:
    x, y, z = vector
    return x, -z, y


def _tile(info: dict, heights: np.ndarray) -> None:
    """The relief as a grid, closed by four sides that reach ``skirt_m`` down."""
    columns, rows = info["cells"]
    width, length = info["tile_m"]
    if heights.size != (columns + 1) * (rows + 1):
        raise SystemExit(f"Error: heights.f32 has {heights.size} heights, not {(columns + 1) * (rows + 1)}")
    x, y = np.meshgrid(
        width * (np.arange(columns + 1) / columns - 0.5), -length * (np.arange(rows + 1) / rows - 0.5)
    )  # Godot's z is Blender's -y
    down = (heights.reshape(rows + 1, columns + 1).astype(np.float64) - 1.0) * info["depth_m"]
    top = np.stack([x, y, down], axis=-1).reshape(-1, 3)
    number = np.arange(top.shape[0]).reshape(rows + 1, columns + 1)
    a, b, c, d = number[:-1, :-1], number[1:, :-1], number[1:, 1:], number[:-1, 1:]
    # Two triangles a cell, split along the same diagonal as Godot's.
    faces = np.concatenate([np.stack(t, axis=-1).reshape(-1, 3) for t in ((a, b, d), (d, b, c))])
    rim = np.concatenate([number[0, :-1], number[:-1, -1], number[-1, :0:-1], number[:0:-1, 0]])
    bottom = top[rim]
    bottom[:, 2] = -info["skirt_m"]
    low = np.arange(rim.size) + top.shape[0]
    after, low_after = np.roll(rim, -1), np.roll(low, -1)
    sides = np.concatenate([np.stack([rim, after, low], axis=-1), np.stack([after, low_after, low], axis=-1)])
    mesh = bpy.data.meshes.new("Tile")
    mesh.from_pydata(np.concatenate([top, bottom]).tolist(), [], np.concatenate([faces, sides]).tolist())
    mesh.update()
    material = bpy.data.materials.new("Stone")
    material.use_nodes = True
    material.node_tree.nodes["Principled BSDF"].inputs["Base Color"].default_value = (0.3, 0.3, 0.3, 1.0)
    material.node_tree.nodes["Principled BSDF"].inputs["Roughness"].default_value = 0.8
    mesh.materials.append(material)
    bpy.context.scene.collection.objects.link(bpy.data.objects.new("Tile", mesh))


def _light() -> None:
    sun = bpy.data.lights.new("Sun", "SUN")
    sun.energy = 4.0
    lamp = bpy.data.objects.new("Sun", sun)
    lamp.rotation_mode = "QUATERNION"
    lamp.rotation_quaternion = Vector(_to_blender([-0.66, 0.64, 0.38])).to_track_quat("Z", "Y")
    bpy.context.scene.collection.objects.link(lamp)
    world = bpy.data.worlds.new("World")
    world.use_nodes = True
    world.node_tree.nodes["Background"].inputs["Color"].default_value = (0.35, 0.35, 0.35, 1.0)
    bpy.context.scene.world = world


def _camera(view: dict) -> None:
    camera = bpy.data.cameras.new("View")
    camera.sensor_fit = "VERTICAL"  # Godot's fov is the vertical one; see reference_render.py
    camera.sensor_height = 24.0
    camera.lens = camera.sensor_height / (2.0 * math.tan(math.radians(view["fov_degrees"]) / 2.0))
    camera.clip_start = 0.05
    placed = bpy.data.objects.new("View", camera)
    bpy.context.scene.collection.objects.link(placed)
    axes = [_to_blender(axis) for axis in view["basis"]]
    origin = _to_blender(view["origin"])
    placed.matrix_world = Matrix(
        [[axes[0][i], axes[1][i], axes[2][i], origin[i]] for i in range(3)] + [[0.0, 0.0, 0.0, 1.0]]
    )
    bpy.context.scene.camera = placed


if __name__ == "__main__":
    main(sys.argv)
