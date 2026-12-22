"""Path-traced clay reference of a game view, to measure the game's lighting against ground truth.

Input is what the platform's ``gdscripts/scene_export.gd`` writes: ``scene.glb`` (geometry) and ``scene.json`` (views,
sun, sky, see-through materials). Every surface becomes the same grey clay as the game's clay override, the
see-through materials (glass, water) become clear (stained glass too, unless ``keep-glass`` is given: then it tints
the light by its image, as flat glass, which does not spread the light the way the game's can),
the sun and the sky HDRI match the game's, and Cycles renders the view with AgX, as Godot tonemaps.

    python reference_render.py -- <scene dir> <view name> <out.png> [width height samples] [keep-glass]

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
from mathutils import Matrix, Vector

CLAY_ALBEDO = 0.5
LEAD_ALPHA = (0.96, 0.99)  # stained glass from this opacity up is lead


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
    if "keep-glass" in args:
        for glass in info.get("stained_glass", []):
            _stained_glass(glass)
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
        obj["aaa_materials"] = [slot.material.name if slot.material else "" for slot in obj.material_slots]
        for slot in obj.material_slots:
            slot.material = clear if slot.material and _is_one_of(slot.material.name, see_through) else clay


def _is_one_of(name: str, names: set[str]) -> bool:
    """Whether an imported material is one of the game's: Blender suffixes repeated names (glass.001) and Godot's
    glTF export numbers different materials of one name (glass2)."""
    name = name.split(".")[0]
    return name in names or name.rstrip("0123456789") in names


def _stained_glass(glass: dict) -> None:
    """Gives each window's panes a transparent material tinted by its image, mapped over the window's rectangle.
    A pane is a thin box, so only the side the light enters by is tinted."""
    middles, materials = [], []
    for index, panel in enumerate(glass["panels"]):
        low, right, _, top = (np.array(_to_blender(corner)) for corner in panel["corners"])
        middles.append((right + top) / 2)
        materials.append(_pane(f"stained_{index}", panel["image"], low, right - low, top - low, glass["transmission"]))
    for obj in bpy.data.objects:
        names = obj.get("aaa_materials", [])
        if not any(_is_one_of(name, {glass["material"]}) for name in names):
            continue
        centre = np.mean([obj.matrix_world @ Vector(corner) for corner in obj.bound_box], axis=0)
        nearest = int(np.argmin([np.linalg.norm(centre - middle) for middle in middles]))
        for slot, name in zip(obj.material_slots, names, strict=False):
            if _is_one_of(name, {glass["material"]}):
                slot.material = materials[nearest]


def _pane(
    name: str, image: str, low: np.ndarray, across: np.ndarray, up: np.ndarray, transmission: float
) -> bpy.types.Material:
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    nodes, links = material.node_tree.nodes, material.node_tree.links
    nodes.remove(nodes["Principled BSDF"])
    texture = nodes.new("ShaderNodeTexImage")
    texture.image = bpy.data.images.load(image, check_existing=True)
    texture.image.alpha_mode = "CHANNEL_PACKED"
    position = nodes.new("ShaderNodeNewGeometry")
    combine = nodes.new("ShaderNodeCombineXYZ")
    for socket, axis in (("X", across), ("Y", up)):
        scale = axis / float(np.dot(axis, axis))
        dot = nodes.new("ShaderNodeVectorMath")
        dot.operation = "DOT_PRODUCT"
        dot.inputs[1].default_value = scale
        offset = nodes.new("ShaderNodeMath")
        offset.inputs[1].default_value = -float(np.dot(low, scale))
        links.new(position.outputs["Position"], dot.inputs[0])
        links.new(dot.outputs["Value"], offset.inputs[0])
        links.new(offset.outputs[0], combine.inputs[socket])
    links.new(combine.outputs[0], texture.inputs["Vector"])
    lead = nodes.new("ShaderNodeMapRange")  # the image's alpha: 1 is lead, as in stained_glass.gd's photograph
    lead.interpolation_type = "SMOOTHSTEP"
    for socket, value in (("From Min", LEAD_ALPHA[0]), ("From Max", LEAD_ALPHA[1]), ("To Min", 1.0), ("To Max", 0.0)):
        lead.inputs[socket].default_value = value
    links.new(texture.outputs["Alpha"], lead.inputs["Value"])
    clear = nodes.new("ShaderNodeVectorMath")
    clear.operation = "SCALE"
    links.new(texture.outputs["Color"], clear.inputs[0])
    links.new(lead.outputs["Result"], clear.inputs["Scale"])
    dim = nodes.new("ShaderNodeVectorMath")
    dim.operation = "SCALE"
    dim.inputs["Scale"].default_value = transmission
    links.new(clear.outputs[0], dim.inputs[0])
    front = nodes.new("ShaderNodeMix")
    front.data_type = "RGBA"
    front.inputs[7].default_value = (1.0, 1.0, 1.0, 1.0)
    links.new(position.outputs["Backfacing"], front.inputs[0])
    links.new(dim.outputs[0], front.inputs[6])
    transparent = nodes.new("ShaderNodeBsdfTransparent")
    links.new(front.outputs[2], transparent.inputs["Color"])
    links.new(transparent.outputs[0], nodes["Material Output"].inputs["Surface"])
    return material


def _to_blender(v: list[float]) -> tuple[float, float, float]:
    """glTF/Godot (Y up, -Z forward) to Blender (Z up): (x, y, z) -> (x, -z, y), as the importer converts."""
    return (v[0], -v[2], v[1])


def _srgb_to_linear(value: float) -> float:
    return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4


def _sun(sun: dict) -> None:
    light = bpy.data.lights.new("Sun", type="SUN")
    # Godot multiplies a directional light's energy by pi outside physical light units (light_storage.cpp),
    # so energy E gives an irradiance of pi * E. Blender's sun strength is irradiance in W/m^2.
    light.energy = sun["energy"] * math.pi
    # Godot's light colours are sRGB; Blender's are linear.
    light.color = [_srgb_to_linear(channel) for channel in sun["color"]]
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
