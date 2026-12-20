"""Path-traced clay reference of a game view, to measure the game's lighting against ground truth.

Input is what the platform's ``gdscripts/scene_export.gd`` writes: ``scene.glb`` (geometry) and ``scene.json`` (views,
sun, sky, see-through materials). Every surface becomes the same grey clay as the game's clay override, the
see-through materials (glass, water) become clear,
the sun and the sky HDRI match the game's, and Cycles renders the view with AgX, as Godot tonemaps.

    python reference_render.py -- <scene dir> <view name> <out.png> [width height samples]

Run it with Blender (``blender -b -P``) or with the ``bpy`` module's Python. Prints one JSON line,
``REFERENCE {...}``.
"""

from __future__ import annotations

import json
import math
import struct
import sys
import tempfile
import time
from pathlib import Path

import bpy
import numpy as np
from mathutils import Matrix

CLAY_ALBEDO = 0.5


def main(argv: list[str]) -> None:
    args = argv[argv.index("--") + 1 :] if "--" in argv else argv[1:]
    scene_dir, view, out = Path(args[0]), args[1], Path(args[2])
    width, height, samples = (int(a) for a in args[3:6]) if len(args) >= 6 else (640, 360, 64)
    info = json.loads((scene_dir / "scene.json").read_text(encoding="utf-8"))
    started = time.monotonic()

    bpy.ops.wm.read_factory_settings(use_empty=True)
    with tempfile.TemporaryDirectory() as tmp:
        glb = Path(tmp) / "scene.glb"
        _strip_unsupported(scene_dir / "scene.glb", glb)
        bpy.ops.import_scene.gltf(filepath=str(glb))
    _clay(set(info.get("see_through", [])))
    warnings = []
    if info.get("sun"):
        _sun(info["sun"])
    else:
        warnings.append("no visible DirectionalLight3D: rendered without a sun")
    if info.get("sky"):
        _sky(info["sky"], info.get("sun"))
    else:
        warnings.append("no PanoramaSkyMaterial sky: rendered with a flat grey sky")
        _flat_sky()
    _camera(info["views"][view], width, height)

    scene = bpy.context.scene
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = samples
    scene.cycles.use_denoising = True
    scene.cycles.max_bounces = 6
    scene.render.resolution_x, scene.render.resolution_y = width, height
    scene.render.resolution_percentage = 100
    scene.view_settings.view_transform = "AgX"
    # Godot's tonemap_exposure is a linear multiplier; Blender's exposure is in stops.
    scene.view_settings.exposure = math.log2(info.get("exposure", 1.0))
    scene.render.filepath = str(out)
    out.parent.mkdir(parents=True, exist_ok=True)
    bpy.ops.render.render(write_still=True)
    print(
        "REFERENCE "
        + json.dumps(
            {
                "ok": True,
                "out": str(out),
                "view": view,
                "samples": samples,
                "warnings": warnings,
                "seconds": round(time.monotonic() - started, 1),
            }
        )
    )


def _strip_unsupported(source: Path, target: Path) -> None:
    """Godot writes KHR_node_visibility as required; Blender's importer refuses it. Drop it (the exporter
    already removed hidden nodes) and rewrite the GLB's JSON chunk."""
    data = source.read_bytes()
    length = struct.unpack_from("<I", data, 12)[0]
    document = json.loads(data[20 : 20 + length])
    for key in ("extensionsUsed", "extensionsRequired"):
        if key in document:
            document[key] = [e for e in document[key] if e != "KHR_node_visibility"]
    for node in document.get("nodes", []):
        node.get("extensions", {}).pop("KHR_node_visibility", None)
    chunk = json.dumps(document, separators=(",", ":")).encode()
    chunk += b" " * (-len(chunk) % 4)
    rest = data[20 + length :]
    total = 12 + 8 + len(chunk) + len(rest)
    target.write_bytes(data[:8] + struct.pack("<I", total) + struct.pack("<I", len(chunk)) + b"JSON" + chunk + rest)


def _clay(see_through: set[str]) -> None:
    clay = bpy.data.materials.new("clay")
    clay.use_nodes = True
    bsdf = clay.node_tree.nodes["Principled BSDF"]
    bsdf.inputs["Base Color"].default_value = (CLAY_ALBEDO, CLAY_ALBEDO, CLAY_ALBEDO, 1.0)
    bsdf.inputs["Roughness"].default_value = 0.8
    clear = bpy.data.materials.new("see_through")
    clear.use_nodes = True
    nodes = clear.node_tree.nodes
    nodes.remove(nodes["Principled BSDF"])
    transparent = nodes.new("ShaderNodeBsdfTransparent")
    clear.node_tree.links.new(transparent.outputs[0], nodes["Material Output"].inputs["Surface"])
    for obj in bpy.data.objects:
        if obj.type != "MESH":
            continue
        if not obj.material_slots:
            obj.data.materials.append(clay)
        for slot in obj.material_slots:
            # Blender suffixes repeated names (glass.001).
            name = slot.material.name.split(".")[0] if slot.material else ""
            slot.material = clear if name in see_through else clay


def _to_blender(v: list[float]) -> tuple[float, float, float]:
    """glTF/Godot (Y up, -Z forward) to Blender (Z up): (x, y, z) -> (x, -z, y), as the importer converts."""
    return (v[0], -v[2], v[1])


def _sun(sun: dict) -> None:
    light = bpy.data.lights.new("Sun", type="SUN")
    # Godot multiplies a directional light's energy by pi outside physical light units (light_storage.cpp),
    # so energy E gives an irradiance of pi * E. Blender's sun strength is irradiance in W/m^2.
    light.energy = sun["energy"] * math.pi
    light.color = sun["color"]
    light.angle = math.radians(sun["angular_distance"])
    obj = bpy.data.objects.new("Sun", light)
    bpy.context.scene.collection.objects.link(obj)
    toward = np.array(_to_blender(sun["toward_light"]))
    # A sun lamp shines down its local -Z: point local +Z at the sun.
    obj.rotation_mode = "QUATERNION"
    obj.rotation_quaternion = _rotation_to((0.0, 0.0, 1.0), toward)


def _flat_sky() -> None:
    world = bpy.data.worlds.new("World")
    bpy.context.scene.world = world
    world.use_nodes = True
    world.node_tree.nodes["Background"].inputs["Color"].default_value = (0.5, 0.5, 0.5, 1.0)


def _sky(sky: dict, sun: dict | None) -> None:
    """The game's HDRI, turned so its brightest spot (the photographed sun) lines up with the sun lamp. This
    assumes the game turns its sky the same way (the pool's build_pool.gd does, in _sky_yaw); found from the
    image, not from either engine's convention. Without a sun the HDRI keeps Blender's default orientation."""
    world = bpy.data.worlds.new("World")
    bpy.context.scene.world = world
    world.use_nodes = True
    nodes, links = world.node_tree.nodes, world.node_tree.links
    background = nodes["Background"]
    background.inputs["Strength"].default_value = sky["energy"]
    image = bpy.data.images.load(sky["hdri"])
    texture = nodes.new("ShaderNodeTexEnvironment")
    texture.image = image
    mapping = nodes.new("ShaderNodeMapping")
    coords = nodes.new("ShaderNodeTexCoord")
    links.new(coords.outputs["Generated"], mapping.inputs["Vector"])
    links.new(mapping.outputs["Vector"], texture.inputs["Vector"])
    links.new(texture.outputs["Color"], background.inputs["Color"])
    if sun is None:
        return
    pixels = np.array(image.pixels[:], dtype=np.float32).reshape(image.size[1], image.size[0], image.channels)
    lum = pixels[..., :3].mean(axis=2)
    _, col = np.unravel_index(int(np.argmax(lum)), lum.shape)
    u = (col + 0.5) / image.size[0]
    # Blender's equirectangular lookup: u = atan2(y, -x) / 2pi + 0.5 (Blender images are stored bottom-up).
    pixel_azimuth = (u - 0.5) * 2.0 * math.pi
    toward = _to_blender(sun["toward_light"])
    sun_azimuth = math.atan2(toward[1], -toward[0])
    mapping.inputs["Rotation"].default_value = (0.0, 0.0, pixel_azimuth - sun_azimuth)


def _camera(view: dict, width: int, height: int) -> None:
    camera = bpy.data.cameras.new("View")
    # Godot's fov is vertical (keep height). Set the lens from the sensor height directly: angle_y alone is
    # applied against the sensor width on some versions, which widened the view.
    camera.sensor_fit = "VERTICAL"
    camera.sensor_height = 24.0
    camera.lens = camera.sensor_height / (2.0 * math.tan(math.radians(view["fov_degrees"]) / 2.0))
    camera.clip_start = 0.05
    obj = bpy.data.objects.new("View", camera)
    bpy.context.scene.collection.objects.link(obj)
    bpy.context.scene.camera = obj
    x, y, z = (np.array(_to_blender(axis)) for axis in view["basis"])
    # Godot basis columns are the camera's right, up and back; Blender cameras look down -Z with Y up.
    matrix = np.identity(4)
    matrix[:3, 0], matrix[:3, 1], matrix[:3, 2] = x, y, z
    matrix[:3, 3] = _to_blender(view["origin"])
    # mathutils.Matrix takes rows; a bare nested list assigned to matrix_world would be read as columns.
    obj.matrix_world = Matrix([list(row) for row in matrix])


def _rotation_to(source: tuple[float, float, float], target: np.ndarray) -> tuple[float, float, float, float]:
    a = np.array(source) / np.linalg.norm(source)
    b = target / np.linalg.norm(target)
    axis = np.cross(a, b)
    s, c = np.linalg.norm(axis), float(np.dot(a, b))
    if s < 1e-8:
        return (1.0, 0.0, 0.0, 0.0) if c > 0 else (0.0, 1.0, 0.0, 0.0)
    axis /= s
    angle = math.atan2(s, c)
    return (math.cos(angle / 2), *(axis * math.sin(angle / 2)))


if __name__ == "__main__":
    main(sys.argv)
