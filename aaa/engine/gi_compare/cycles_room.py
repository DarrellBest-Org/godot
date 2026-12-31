"""The test room path traced by Blender Cycles: a reference that shares no code with the engine.

    python cycles_room.py -- ROOM.json OUT_FOLDER [SAMPLES] [--matte]

ROOM.json is what `room.gd` writes beside a picture. Run it with Blender (`blender -b --python-exit-code 1 -P`) or with
the Python of the `bpy` module. It writes linear light, nothing tonemapped, as height x width x 3 float arrays:

    reference.npy  the mean of two renders with different seeds
    noise.npy      half the difference between the two, to tell how far the reference itself can be trusted
    direct.npy     sunlight before any bounce, to leave sunlit pixels out (all zero without a sun)

and `reference.png` to look at, clipped at 1 as the room's linear tonemapper does, and `reference.json`.
--matte leaves the surfaces' gloss out, to tell how much of a difference it can explain.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import sys
import time
from pathlib import Path
from typing import Any

import bpy
import numpy as np
from mathutils import Matrix, Vector

TO_BLENDER = Matrix(((1, 0, 0), (0, 0, -1), (0, 1, 0)))  # Godot has Y up, Blender Z.
IOR = 1.5  # Reflects 4% head on, as Godot's default `specular` of 0.5 does.
BOUNCES = 64
SEEDS = (1, 2)


def to_linear(srgb: list[float]) -> list[float]:
    return [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in srgb]


def _material(color: list[float], matte: bool) -> bpy.types.Material:
    material = bpy.data.materials.new("surface")
    material.use_nodes = True
    surface = material.node_tree.nodes["Principled BSDF"]
    surface.inputs["Base Color"].default_value = (*to_linear(color), 1.0)
    surface.inputs["Roughness"].default_value = 1.0
    surface.inputs["IOR"].default_value = 1.0 if matte else IOR
    return material


def _add_shape(shape: dict[str, Any], matte: bool) -> None:
    at = TO_BLENDER @ Vector(shape["at"])
    if "diameter" in shape:
        bpy.ops.mesh.primitive_uv_sphere_add(segments=64, ring_count=32, radius=shape["diameter"] / 2, location=at)
        bpy.ops.object.shade_smooth()
    else:
        x, y, z = shape["size"]
        bpy.ops.mesh.primitive_cube_add(size=1.0, location=at, scale=(x, z, y))
    bpy.context.object.data.materials.append(_material(shape["color"], matte))


def _add_sky(color: list[float]) -> bpy.types.Node:
    world = bpy.data.worlds.new("sky")
    bpy.context.scene.world = world
    world.use_nodes = True
    background: bpy.types.Node = world.node_tree.nodes["Background"]
    background.inputs["Color"].default_value = (*to_linear(color), 1.0)
    return background


def _add_sun(sun: dict[str, Any]) -> None:
    light = bpy.data.lights.new("sun", type="SUN")
    light.energy = sun["energy"] * math.pi  # Godot's energy 1 lights a white surface to 1; Blender takes W/m2.
    light.angle = 0.0
    lamp = bpy.data.objects.new("sun", light)
    bpy.context.collection.objects.link(lamp)
    lamp.rotation_mode = "QUATERNION"
    lamp.rotation_quaternion = (TO_BLENDER @ Vector(sun["toward"])).to_track_quat("Z", "Y")


def _add_camera(view: dict[str, Any]) -> None:
    lens = bpy.data.cameras.new("camera")
    lens.sensor_fit = "VERTICAL"
    lens.angle = math.radians(view["fov"])
    lens.clip_start = 0.05
    camera = bpy.data.objects.new("camera", lens)
    bpy.context.collection.objects.link(camera)
    axes = Matrix([TO_BLENDER @ Vector(view[axis]) for axis in "xyz"]).transposed()
    camera.matrix_world = Matrix.Translation(TO_BLENDER @ Vector(view["position"])) @ axes.to_4x4()
    bpy.context.scene.camera = camera


def _build(room: dict[str, Any], size: list[int], matte: bool) -> bpy.types.Node:
    """The room, ready to render. Returns the sky's node."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    for shape in room["shapes"]:
        _add_shape(shape, matte)
    sky = _add_sky(room["sky"])
    if room["sun"]:
        _add_sun(room["sun"])
    _add_camera(room["camera"])
    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    cycles = scene.cycles
    cycles.device = "CPU"
    cycles.use_denoising = cycles.use_adaptive_sampling = False
    cycles.sample_clamp_direct = cycles.sample_clamp_indirect = cycles.blur_glossy = 0.0
    cycles.max_bounces = cycles.diffuse_bounces = cycles.glossy_bounces = BOUNCES
    cycles.caustics_reflective = True
    scene.render.resolution_x, scene.render.resolution_y = size
    scene.render.resolution_percentage = 100
    scene.render.use_persistent_data = True
    scene.render.image_settings.file_format = "OPEN_EXR"
    scene.render.image_settings.color_depth = "32"
    return sky


def _render(out: Path, samples: int, seed: int) -> np.ndarray:
    scene = bpy.context.scene
    scene.cycles.samples, scene.cycles.seed = samples, seed
    file = out / "render.exr"
    scene.render.filepath = str(file)
    bpy.ops.render.render(write_still=True)
    image = bpy.data.images.load(str(file))
    image.colorspace_settings.name = "Non-Color"
    width, height = image.size
    pixels = np.zeros(width * height * 4, np.float32)
    image.pixels.foreach_get(pixels)
    bpy.data.images.remove(image)
    file.unlink()
    return pixels.reshape(height, width, 4)[::-1, :, :3].copy()


def _save_png(linear: np.ndarray, path: Path) -> None:
    height, width = linear.shape[:2]
    srgb = np.where(linear <= 0.0031308, linear * 12.92, 1.055 * np.maximum(linear, 0.0031308) ** (1 / 2.4) - 0.055)
    pixels = np.ones((height, width, 4), np.float32)
    pixels[..., :3] = srgb.clip(0.0, 1.0)[::-1]
    image = bpy.data.images.new("reference", width, height)
    image.pixels.foreach_set(pixels.ravel())
    image.file_format = "PNG"
    image.save(filepath=str(path))


def _arguments() -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="cycles_room.py", description="Path trace the test room with Cycles.")
    parser.add_argument("room", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("samples", type=int, nargs="?", default=1024, help="per pixel, for each of the two renders")
    parser.add_argument("--matte", action="store_true", help="surfaces without gloss")
    return parser.parse_args(sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:])


def main() -> None:
    args = _arguments()
    report = json.loads(args.room.read_text(encoding="utf-8"))
    room, size = report["room"], report["size"]
    args.out.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    sky = _build(room, size, args.matte)
    first, second = (_render(args.out, args.samples, seed) for seed in SEEDS)
    reference = (first + second) / 2
    direct = np.zeros_like(reference)
    if room["sun"]:
        sky.inputs["Strength"].default_value = 0.0
        bpy.context.scene.cycles.max_bounces = 0
        direct = _render(args.out, 16, SEEDS[0])
    for name, light in (("reference", reference), ("noise", (first - second) / 2), ("direct", direct)):
        np.save(args.out / f"{name}.npy", light.astype(np.float32))
    _save_png(reference, args.out / "reference.png")
    receipt = {
        "renderer": f"Blender {bpy.app.version_string} Cycles, CPU",
        "blender_hash": bpy.app.build_hash.decode(),
        "samples": args.samples * len(SEEDS),
        "seeds": list(SEEDS),
        "bounces": BOUNCES,
        "denoised": False,
        "matte": args.matte,
        "size": size,
        "room": room,
        "sha256": hashlib.sha256((args.out / "reference.npy").read_bytes()).hexdigest(),
        "seconds": round(time.monotonic() - started, 1),
    }
    (args.out / "reference.json").write_text(json.dumps(receipt, indent=2), encoding="utf-8")
    print("REFERENCE " + json.dumps({key: receipt[key] for key in ("renderer", "samples", "seconds", "sha256")}))


if __name__ == "__main__":
    main()
