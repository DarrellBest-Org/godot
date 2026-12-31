"""Path-traces a USD file from one of its cameras under given distant lights: the source render `aaa usd-compare` holds
the game's picture against.

The scene comes in through Blender's own USD importer, which shares no code with the platform's (usd_scene.py), so a
mistake in either shows as a difference. What Blender's importer is known to leave out is put back from the stage: the
material of a shape without points (UsdGeomSphere and the like), the display colour of a mesh without a material, and
opacity, which it reads as light passing through solid glass.

    python usd_render.py -- <scene.usd> <out.png> <config.json>       (the config of gdscripts/usd_shot.gd)

Run it with Blender (``blender -b -P``) or with the ``bpy`` module's Python. Prints one line, ``REFERENCE {...}``.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import bpy
from mathutils import Vector

SAMPLES = 64


def main(argv: list[str]) -> None:
    args = argv[argv.index("--") + 1 :] if "--" in argv else argv[1:]
    source, out = Path(args[0]), Path(args[1])
    config = json.loads(Path(args[2]).read_text(encoding="utf-8"))
    bpy.ops.wm.read_factory_settings(use_empty=True)
    bpy.ops.wm.usd_import(filepath=str(source), import_lights=False, create_world_material=False)
    _restore_materials(source)
    for material in bpy.data.materials:
        _thin(material)
    for light in config["lights"]:
        _sun(light)
    _render(config, out)
    print("REFERENCE " + json.dumps({"ok": True, "out": str(out), "blender": bpy.app.version_string}))


def _restore_materials(source: Path) -> None:
    bpy.utils.expose_bundled_modules()
    from pxr import Usd, UsdGeom, UsdShade

    stage = Usd.Stage.Open(str(source))
    for prim in stage.Traverse():
        shape = bpy.data.objects.get(prim.GetName())
        if not prim.IsA(UsdGeom.Gprim) or shape is None or shape.type != "MESH" or shape.material_slots:
            continue
        material = UsdShade.MaterialBindingAPI(prim).ComputeBoundMaterial()[0]
        if material:
            shape.data.materials.append(bpy.data.materials[material.GetPrim().GetName()])
        elif "displayColor" in shape.data.attributes:
            shape.data.materials.append(_display_colour())


def _display_colour() -> bpy.types.Material:
    material = bpy.data.materials.new("display_color")
    material.use_nodes = True
    nodes = material.node_tree.nodes
    colour = nodes.new("ShaderNodeAttribute")
    colour.attribute_name = "displayColor"
    surface = nodes["Principled BSDF"]
    surface.inputs["Roughness"].default_value = 0.8
    material.node_tree.links.new(colour.outputs["Color"], surface.inputs["Base Color"])
    return material


def _thin(material: bpy.types.Material) -> None:
    material.cycles.emission_sampling = "NONE"  # a glowing surface shows its glow and lights nothing, as in the game
    surface = next((n for n in material.node_tree.nodes if n.bl_idname == "ShaderNodeBsdfPrincipled"), None)
    if surface is None:
        return
    through = surface.inputs["Transmission Weight"]
    if not through.is_linked and through.default_value > 0:
        surface.inputs["Alpha"].default_value = 1.0 - through.default_value
        through.default_value = 0.0


def _sun(light: dict) -> None:
    lamp = bpy.data.lights.new("Sun", type="SUN")
    lamp.energy = light["irradiance"]
    lamp.color = light["color"]
    lamp.angle = 0.0
    sun = bpy.data.objects.new("Sun", lamp)
    x, y, z = light["toward"]
    sun.rotation_mode = "QUATERNION"
    sun.rotation_quaternion = Vector((x, -z, y)).to_track_quat("Z", "Y")  # Y up to Blender's Z up
    bpy.context.scene.collection.objects.link(sun)


def _render(config: dict, out: Path) -> None:
    scene = bpy.context.scene
    scene.camera = bpy.data.objects[config["camera"].rsplit("/", 1)[-1]]
    scene.world = bpy.data.worlds.new("Black")  # a new world is dark grey
    scene.world.color = (0.0, 0.0, 0.0)
    scene.world.use_nodes = True
    scene.world.node_tree.nodes["Background"].inputs["Strength"].default_value = 0.0
    scene.render.engine = "CYCLES"
    scene.cycles.device = "CPU"
    scene.cycles.samples = SAMPLES
    scene.cycles.use_denoising = False
    # Direct light only, as the game's half is lit: this compares the import, not the two renderers' bounce light.
    scene.cycles.max_bounces = 0
    scene.cycles.transparent_max_bounces = 16
    scene.render.resolution_x, scene.render.resolution_y = config["size"]
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = True
    scene.render.image_settings.color_mode = "RGBA"
    scene.view_settings.view_transform = "Standard"
    scene.render.filepath = str(out)
    out.parent.mkdir(parents=True, exist_ok=True)
    bpy.ops.render.render(write_still=True)


if __name__ == "__main__":
    main(sys.argv)
