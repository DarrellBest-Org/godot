"""USD into Godot (docs/COMMANDS.md, "USD import"): converts, imports, then counts in the engine what arrived.

Godot has no importer for USD. The file becomes a binary glTF (usd_scene.py reads it, usd_gltf.py writes it), which
Godot imports like any other model. The report is made from the engine's side: every mesh the stage draws is looked up
by its prim path in the imported scene, with its triangles, its materials and the parts of them that must be in use.
``ok`` is true only when that is what the engine holds, each mesh and surface once, and nothing besides.
"""

from __future__ import annotations

import importlib.util
import json
import math
import re
import shutil
from collections import Counter
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import TYPE_CHECKING, Any

from PIL import Image

from aaa_platform import compare as image_compare
from aaa_platform.errors import AaaError

if TYPE_CHECKING:
    from aaa_platform.blender import Blender
    from aaa_platform.godot import Godot
    from aaa_platform.usd_scene import Scene

SUFFIXES = (".usd", ".usda", ".usdc", ".usdz")
POST_IMPORT = "res://addons/aaa_assets/usd_post_import.gd"
RENDER_SCRIPT = Path(__file__).parent / "blender_scripts" / "usd_render.py"
DEFAULT_SSIM = 0.95
# The whole picture hides one wrong object (a cube that lost its vertex colours still left 0.975), so its worst tile of
# 64 has a floor too. On the reference scene a right import keeps 0.87 there, and that cube brought it to 0.71.
MIN_TILE_SSIM = 0.8
BACKGROUND = 0.5
# Without distant lights of its own a scene is lit by these: from the front right, and weaker from the left.
STUDIO = (
    {"toward": [0.35, 0.8, 0.49], "color": [1.0, 1.0, 1.0], "irradiance": 2.2},
    {"toward": [-0.7, 0.5, 0.51], "color": [1.0, 1.0, 1.0], "irradiance": 0.9},
)
Readable = Callable[[Path], Path]


def require_usd(source: Path) -> None:
    if source.suffix.lower() not in SUFFIXES:
        raise AaaError("bad_request", f"{source.name} is not a USD file ({', '.join(SUFFIXES)}).")
    if not source.is_file():
        raise AaaError("no_file", f"No file at {source}.")
    if importlib.util.find_spec("pxr") is None:
        raise AaaError("no_usd", "Reading USD needs the usd-core package: pip install 'aaa-platform[usd]'.")


def convert(source: Path, target: Path, readable: Readable, provenance: dict[str, str]) -> dict[str, Any]:
    """Writes ``target`` (.glb) and returns what the USD file holds and what the model must show."""
    from aaa_platform import usd_gltf, usd_scene

    scene = usd_scene.read(source, readable)
    if not scene.inventory:
        raise AaaError("usd_empty", f"{source.name} draws no meshes.", excluded=scene.excluded, skipped=scene.skipped)
    credit = ", ".join(value for value in provenance.values() if value)
    names = usd_gltf.write(target, scene, credit)
    return {
        "inventory": scene.inventory,
        "materials": scene.materials,
        "unread_materials": scene.unread_materials,
        "material_names": names,
        "material_parts": _parts(scene, names),
        "excluded": scene.excluded,
        "skipped": scene.skipped,
        "warnings": scene.warnings,
        "layers": scene.layers,
    }


def _parts(scene: Scene, names: dict[str, str]) -> dict[str, list[str]]:
    """What each material must have switched on in the engine, by its name there."""
    name_of = {path: name for name, path in names.items()}
    parts: dict[str, list[str]] = {}
    for look in (group.look for groups in scene.meshes.values() for group in groups if group.look):
        used = [part for part in ("base_image", "normal_image", "orm_image") if getattr(look, part)]
        used += ["emission"] if any(look.emissive) else []
        used += ["vertex_color"] if look.color_primvar else []
        used += [look.alpha_mode.lower()] if look.alpha_mode != "OPAQUE" else []
        parts[name_of[look.path]] = used
    return parts


def import_usd(
    godot: Godot, source: Path, out: str, readable: Readable, *, provenance: dict[str, str]
) -> dict[str, Any]:
    require_usd(source)
    target = godot.settings.writable(godot.settings.inside_project(out))
    if target.suffix != ".glb":
        raise AaaError("bad_request", "out must be a res:// path ending in .glb.")
    expected = convert(source, target, readable, provenance)
    _forget(godot, target)
    godot.import_assets()
    if _keep_materials(godot, target):
        _forget(godot, target)
        godot.import_assets()
    found = _in_engine(godot, out)
    report = {**judge(expected, found), "source": str(source), "model": out, "provenance": provenance}
    record = target.with_suffix(".usd.json")
    record.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return {**report, "report": str(record)}


def _forget(godot: Godot, target: Path) -> None:
    """Drops the imported copy, so that Godot imports again. It goes by file times in whole seconds, and would keep the
    old copy when the model or its settings change within the second they were last imported in."""
    settings = target.with_name(target.name + ".import")
    if not settings.is_file():
        return
    for copy in re.findall(
        r'^path="(res://\.godot/imported/[^"]+)"', settings.read_text(encoding="utf-8"), re.MULTILINE
    ):
        godot.settings.inside_project(copy).unlink(missing_ok=True)


def _keep_materials(godot: Godot, target: Path) -> bool:
    """Import settings a USD model needs, laid over the project's defaults: the prims' names are theirs (Godot would
    turn a mesh called hull_col into a collision shape) and so are their materials (a kit's import script swaps them for
    the project's by name). Returns whether anything changed."""
    settings = target.with_name(target.name + ".import")
    text = settings.read_text(encoding="utf-8")
    script = POST_IMPORT if godot.settings.inside_project(POST_IMPORT).is_file() else ""
    wanted = {
        "nodes/use_name_suffixes": "false",
        "nodes/use_node_type_suffixes": "false",
        "import_script/path": f'"{script}"',
    }
    changed = text
    for key, value in wanted.items():
        line = re.compile(rf"^{re.escape(key)}=.*$", re.MULTILINE)
        if not line.search(changed):
            raise AaaError("import_failed", f"{settings.name} has no setting {key}.")
        changed = line.sub(f"{key}={value}", changed)
    if changed != text:
        settings.write_text(changed, encoding="utf-8")
    return changed != text


def _in_engine(godot: Godot, model: str) -> list[dict[str, Any]]:
    report = godot.run_tool("usd_check", [model])
    line = next((text for text in report["lines"] if text.startswith("BUILD USD ")), None)
    if line is None:
        raise AaaError("usd_check_failed", f"Godot could not open {model}.", errors=report["errors"], log=report["log"])
    meshes: list[dict[str, Any]] = json.loads(line.removeprefix("BUILD USD "))["meshes"]
    return meshes


def judge(expected: dict[str, Any], found: list[dict[str, Any]]) -> dict[str, Any]:
    """Compares the stage's inventory with the meshes the engine holds. Both are counted: each prim path once, no mesh
    the stage does not have, and each mesh with the surfaces it should have, as many times as it should have them."""
    names: dict[str, str] = expected["material_names"]
    in_engine: dict[str, list[dict[str, Any]]] = {}
    for mesh in found:
        in_engine.setdefault(mesh["usd_path"], []).append(mesh)
    wanted = {mesh["path"] for mesh in expected["inventory"]}
    lost_meshes = [path for path in wanted if path not in in_engine]
    unexpected = [path or "(no prim path)" for path, meshes in in_engine.items() if path not in wanted for _ in meshes]
    repeated = {path: len(meshes) for path, meshes in in_engine.items() if path in wanted and len(meshes) > 1}
    faults: list[str] = []
    arrived: set[str] = set()
    for mesh in expected["inventory"]:
        for here in in_engine.get(mesh["path"], []):
            faults += _surface_faults(mesh, here, names)
            for surface in here["surfaces"]:
                material = names.get(surface["material"])
                missing = [part for part in expected["material_parts"].get(surface["material"], [])
                           if part not in surface["used"]]  # fmt: skip
                if missing:
                    faults.append(f"{mesh['path']}: material {material} without its {', '.join(missing)}")
                elif material and material in mesh["materials"] and material not in expected["unread_materials"]:
                    arrived.add(material)
    lost_materials = [material for material in expected["materials"] if material not in arrived]
    meshes, materials = len(expected["inventory"]), len(expected["materials"])
    return {
        "ok": not (lost_meshes or unexpected or repeated or lost_materials or faults),
        "meshes": {
            "expected": meshes,
            "imported": meshes - len(lost_meshes),
            "lost": sorted(lost_meshes),
            "unexpected": sorted(unexpected),
            "repeated": repeated,
        },
        "materials": {"expected": materials, "imported": materials - len(lost_materials), "lost": lost_materials},
        "faults": faults,
        **{
            key: expected[key] for key in ("unread_materials", "excluded", "skipped", "warnings", "layers", "inventory")
        },
    }


def _surface_faults(mesh: dict[str, Any], here: dict[str, Any], names: dict[str, str]) -> list[str]:
    """Surfaces too few or too many, as material and triangle count. Godot names the material of a surface that has
    none in the file, so a name that is not ours means none."""
    wanted = Counter((surface["material"], surface["triangles"]) for surface in mesh["surfaces"])
    present = Counter((names.get(surface["material"]), surface["triangles"]) for surface in here["surfaces"])

    def told(what: str, surfaces: Counter[tuple[str | None, int]]) -> list[str]:
        return [
            f"{mesh['path']}: {count} {what} surface(s) of {triangles} triangles with {material or 'no material'}"
            for (material, triangles), count in surfaces.items()
        ]

    return told("missing", wanted - present) + told("unexpected", present - wanted)


def compare_usd(
    godot: Godot,
    blender: Blender,
    source: Path,
    model: str,
    out: Path,
    readable: Readable,
    *,
    camera: str | None = None,
    reference: Path | None = None,
    width: int = 1280,
    threshold: float = DEFAULT_SSIM,
) -> dict[str, Any]:
    """The source rendered by Cycles against the imported model rendered by Godot: one camera, the same direct light."""
    require_usd(source)
    from aaa_platform import usd_scene

    if not 64 <= width <= 4096:
        raise AaaError("bad_request", "width must be between 64 and 4096.")
    if not godot.settings.inside_project(model).is_file():
        raise AaaError("no_file", f"No model at {model}: run usd-import first.")
    sight = usd_scene.sight(source, readable)
    if camera is None:
        camera = next(iter(sight.cameras), None)
    if camera is None or camera not in sight.cameras:
        raise AaaError("no_camera", f"No perspective camera {camera or ''} in {source.name}.", cameras=[*sight.cameras])
    out.mkdir(parents=True, exist_ok=True)
    config = out / "view.json"
    size = [width, max(16, round(width / sight.cameras[camera]))]
    lights = _exposed(sight.lights or STUDIO, reach=2 * sight.extent)
    config.write_text(
        json.dumps({"camera": camera, "size": size, "background": [BACKGROUND] * 3, "lights": lights}, indent=2),
        encoding="utf-8",
    )
    source_picture = out / "source.png"
    if reference is None:
        render_source(blender, source, source_picture, config)
    else:
        shutil.copyfile(reference, source_picture)
    godot_picture = out / "godot.png"
    shot = godot.run_tool("usd_shot", [model, str(godot_picture), str(config)], rendered=True)
    if not godot_picture.is_file():
        raise AaaError("usd_shot_failed", f"Godot drew no picture of {model}.", errors=shot["errors"], log=shot["log"])
    report = image_compare.compare(source_picture, godot_picture, out, threshold=threshold)
    worst = report["worst_tiles"][0]["ssim"]
    passed = bool(report["passed"]) and worst >= MIN_TILE_SSIM
    verdict = {"passed": passed, "verdict": "pass" if passed else "fail", "min_tile_ssim": MIN_TILE_SSIM}
    inputs = {"camera": camera, "source": str(source), "model": model, "source_render": str(source_picture)}
    result = {**report, **verdict, **inputs}
    (out / "report.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    return result


def _exposed(lights: Sequence[dict[str, Any]], reach: float) -> list[dict[str, Any]]:
    """The lights brought to where all of them together show a white wall as white. Files are lit for all sorts of
    exposures (50,000 is a usual sun), and a burnt-out picture would compare nothing."""
    total = sum(light["irradiance"] * max(light["color"]) for light in lights)
    scale = math.pi / total if total > 0 else 0.0
    return [{**light, "irradiance": light["irradiance"] * scale, "reach": reach} for light in lights]


def render_source(blender: Blender, source: Path, picture: Path, config: Path) -> None:
    """The USD file path-traced by Cycles, over the flat background the game's picture has."""
    blender.run_script(RENDER_SCRIPT, [str(source), str(picture), str(config)])
    _on_background(picture)


def _on_background(path: Path) -> None:
    with Image.open(path) as image:
        drawn = image.convert("RGBA")
    backdrop = Image.new("RGBA", drawn.size, (round(BACKGROUND * 255),) * 3 + (255,))
    backdrop.alpha_composite(drawn)
    backdrop.convert("RGB").save(path)
