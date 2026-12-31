"""Asset validation: what in a project is broken or over budget, before an agent builds on it or ships it.

Two halves. Godot (the packaged ``dependency_check.gd``) finds references to files that do not exist and files
that fail to load. Python reads image headers and ``.import`` files directly, which needs no engine and stays
fast on a big project: textures over the size budget, block-compressed textures whose sides are not multiples
of four, meshes imported without LODs, and ``.import`` files left behind by a deleted source. The two meet for
unused assets: an imported file that no scene or resource depends on (Godot's list) and that no script or data
file names by exact path or uid (a script may build a path at run time, so this is a warning to check, not an error).
Python also reads the StandardMaterial3D and ORMMaterial3D values in scenes and resources and warns about ones no
real surface has (material ranges): lit albedo above 1, flat albedo darker than charcoal or brighter than snow,
part-metal without a texture, flat metal too dark to be metal.
Generated textures (provenance.py) must have a complete record that matches their bytes, and tile where it says they do
(texture_seams.py).

Each finding is an issue with a severity: ``error`` fails validation, ``warning`` is reported but passes.
"""

from __future__ import annotations

import contextlib
import json
import re
from collections.abc import Iterator
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from PIL import Image

from aaa_platform import provenance, texture_seams
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot, project_files

DEFAULT_MAX_TEXTURE = 4096
IMAGE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp", ".tga", ".bmp", ".exr", ".hdr"})
VRAM_COMPRESSED = 2  # compress/mode in a texture's .import: 0 lossless, 1 lossy, 2 VRAM compressed, ...
COMPRESS_MODE = re.compile(r"^compress/mode=(\d+)", re.MULTILINE)
# Mesh LODs in a 3D import: the scene importer's switch, the OBJ importer's, and the scene importer's per-mesh
# override in _subresources ("generate/lods": 0 default, 1 enable, 2 disable; resource_importer_scene.cpp).
MESH_IMPORTERS = frozenset({"scene", "wavefront_obj"})
IMPORTER = re.compile(r'^importer="([^"]+)"', re.MULTILINE)
LODS_SWITCH = re.compile(r"^((?:meshes/)?generate_lods)=(true|false)", re.MULTILINE)
MESH_LODS = re.compile(r'"([^"]+)": \{[^{}]*"generate/lods": (\d)')
# A mesh that brings its own levels of detail has these beside it in its .glb, as rubble_piece_set.gd reads them.
OWN_LEVELS = ("_mid", "_far")
MARKER = "BUILD DEPENDENCIES "
# Files whose uses Godot's dependency list already has (the pool's scene is 23 MB): not read again for names.
# Scripts are read: a load("res://...") is not in their dependency list. Buffers are binary.
GODOT_LISTED = frozenset({".tscn", ".scn", ".tres", ".res", ".material", ".lmbake", ".bin"})
# A res:// path or uid named in any file: ends at a quote, space, bracket or comma.
TOKEN = re.compile(r"(?:res|uid)://[^\s\"'<>()\[\],;]+")
# A folder set on a node or resource (`folder = "res://people/ada"`): the node loads what is in it, by name.
FOLDER = re.compile(r'^\w+ = "(res://[^"]+)"$', re.MULTILINE)
UID = re.compile(r'^uid="(uid://[^"]+)"', re.MULTILINE)
# Material ranges. Values are linear luminance of the albedo (Godot stores albedo_color in sRGB). Charcoal and
# fresh asphalt reflect about 0.02-0.04, fresh snow about 0.8-0.9; the darkest common metals (titanium, iron)
# about 0.5. The bounds below leave room on both sides, so a warning means a value no real surface has.
MATERIAL_TYPES = frozenset({"StandardMaterial3D", "ORMMaterial3D"})
SECTION = re.compile(r"^\[(\w+)([^\]]*)\]", re.MULTILINE)
SECTION_TYPE = re.compile(r'\btype="(\w+)"')
SECTION_ID = re.compile(r'\bid="([^"]+)"')
PROPERTY = re.compile(r"^(\w+) = (.+)$", re.MULTILINE)
COLOR = re.compile(r"Color\(([-+\d.eE]+), ([-+\d.eE]+), ([-+\d.eE]+)")
DARKEST_ALBEDO = 0.01
BRIGHTEST_ALBEDO = 0.95
DARKEST_METAL = 0.3


@contextlib.contextmanager
def _any_image_size() -> Iterator[None]:
    """Lifts Pillow's pixel limit, which guards decoding: a 16384 px texture is over it and must be reported."""
    limit = Image.MAX_IMAGE_PIXELS
    Image.MAX_IMAGE_PIXELS = None
    try:
        yield
    finally:
        Image.MAX_IMAGE_PIXELS = limit


@dataclass(frozen=True)
class Issue:
    severity: str  # "error" or "warning"
    kind: str
    path: str  # res:// path of the file the issue is in
    detail: str


def _brings_own_levels(model: Path) -> bool:
    """Whether every mesh in a .glb comes with a `_mid` and a `_far` version. False for a file that cannot be read."""
    if model.suffix != ".glb" or not model.is_file():
        return False
    with model.open("rb") as file:
        header = file.read(20)
        if len(header) < 20 or header[:4] != b"glTF" or header[16:20] != b"JSON":
            return False  # a Git LFS pointer, say
        try:
            nodes = json.loads(file.read(int.from_bytes(header[12:16], "little"))).get("nodes", [])
        except ValueError:
            return False
    names = {node.get("name", "") for node in nodes if "mesh" in node}
    full = {name for name in names if not name.endswith(OWN_LEVELS)}
    return bool(full) and names == full | {name + level for name in full for level in OWN_LEVELS}


class AssetValidator:
    def __init__(self, settings: Settings, godot: Godot) -> None:
        self.settings = settings
        self.godot = godot

    def validate(self, under: list[str] | None = None, max_texture: int = DEFAULT_MAX_TEXTURE) -> dict[str, Any]:
        if max_texture < 1:
            raise AaaError("bad_argument", "max_texture must be at least 1 pixel.")
        project = self.settings.require_project()
        roots = [self._folder(project, prefix) for prefix in under or ["res://"]]
        files = [path for root in roots for path in project_files(root)]

        issues = self._file_issues(project, files, max_texture)
        dependencies = self._dependency_issues(roots)
        issues += dependencies["issues"]
        issues += self._unused_issues(project, files, dependencies["used"])
        generated, generated_issues = self._generated_textures(project, files)
        issues += generated_issues
        issues.sort(key=lambda issue: (issue.severity != "error", issue.path, issue.kind))
        errors = sum(issue.severity == "error" for issue in issues)
        return {
            "ok": errors == 0,
            "errors": errors,
            "warnings": len(issues) - errors,
            "issues": [asdict(issue) for issue in issues],
            "scanned": {"files": len(files), "loaded_by_godot": dependencies["scanned"]},
            "generated": generated,
            "max_texture": max_texture,
            "log": dependencies["log"],
        }

    def _folder(self, project: Path, prefix: str) -> Path:
        if not prefix.startswith("res://"):
            raise AaaError("bad_argument", f"Folders to validate are res:// paths, not {prefix!r}.")
        folder = (project / prefix.removeprefix("res://")).resolve()
        if not folder.is_relative_to(project.resolve()) or not folder.is_dir():
            raise AaaError("not_found", f"{prefix} is not a folder in the project.")
        return folder

    def _file_issues(self, project: Path, files: list[Path], max_texture: int) -> list[Issue]:
        issues: list[Issue] = []
        present = set(files)
        for path in files:
            res = "res://" + path.relative_to(project).as_posix()
            if path.suffix == ".import" and path.with_suffix("") not in present and not path.with_suffix("").exists():
                issues.append(Issue("warning", "stale_import", res, "its source file is gone; delete the .import"))
            elif path.suffix == ".import":
                issues += self._lod_issues(path, res.removesuffix(".import"))
            elif path.suffix.lower() in IMAGE_SUFFIXES:
                issues += self._texture_issues(path, res, max_texture)
            elif path.suffix in (".tres", ".tscn"):
                issues += self._material_issues(path, res)
        return issues

    @staticmethod
    def has_lods(import_text: str) -> bool:
        """Whether a .import gives any mesh automatic LODs: a mesh importer with the switch on (Godot's default when
        absent), or the switch off but some mesh overriding it to Enable."""
        importer = IMPORTER.search(import_text)
        if importer is None or importer.group(1) not in MESH_IMPORTERS:
            return False
        switch = LODS_SWITCH.search(import_text)
        overrides = [int(value) for _, value in MESH_LODS.findall(import_text)]
        return switch is None or switch.group(2) == "true" or 1 in overrides

    @staticmethod
    def _lod_issues(settings: Path, res: str) -> list[Issue]:
        """A warning for a mesh import whose meshes get no LODs, all of them or some (G1: every imported mesh has
        LODs, made by Godot or its own). A warning, not an error: a mesh of a few dozen triangles has nothing to
        reduce."""
        text = settings.read_text(errors="replace", encoding="utf-8")
        importer = IMPORTER.search(text)
        if importer is None or importer.group(1) not in MESH_IMPORTERS:
            return []
        switch = LODS_SWITCH.search(text)
        overrides = {name: int(value) for name, value in MESH_LODS.findall(text)}
        if switch is not None and switch.group(2) == "false":
            if _brings_own_levels(settings.with_suffix("")):
                return []
            # Every mesh without its own Enable follows the switch, including meshes the file never lists.
            enabled = sorted(name for name, value in overrides.items() if value == 1)
            but = f"; only {', '.join(enabled)} override it to Enable" if enabled else ""
            return [Issue("warning", "no_lods", res, f"imported without LODs ({switch.group(1)}=false){but}")]
        without = sorted(name for name, value in overrides.items() if value == 2)
        if without:  # the switch is on (Godot's default), and these meshes override it to Disable
            return [Issue("warning", "no_lods", res, f"meshes imported without LODs: {', '.join(without)}")]
        return []

    @staticmethod
    def _material_issues(path: Path, res: str) -> list[Issue]:
        """StandardMaterial3D/ORMMaterial3D values outside what real surfaces reflect (see the bounds above)."""
        text = path.read_text(encoding="utf-8", errors="replace")
        if not any(name in text for name in MATERIAL_TYPES):
            return []
        sections = list(SECTION.finditer(text))
        file_type = ""
        problems = []
        for index, section in enumerate(sections):
            kind, header = section.group(1), section.group(2)
            if kind == "gd_resource":
                file_type = _attribute(SECTION_TYPE, header)
                continue
            material_type = file_type if kind == "resource" else _attribute(SECTION_TYPE, header)
            if kind not in ("resource", "sub_resource") or material_type not in MATERIAL_TYPES:
                continue
            end = sections[index + 1].start() if index + 1 < len(sections) else len(text)
            values = dict(PROPERTY.findall(text[section.end() : end]))
            name = values.get("resource_name", "").strip('"') or _attribute(SECTION_ID, header) or "resource"
            if material_type == "ORMMaterial3D":
                values["_orm"] = "true"
            problems += [f"{name}: {problem}" for problem in _material_problems(values)]
        return [Issue("warning", "material_range", res, " | ".join(problems))] if problems else []

    @staticmethod
    def _texture_issues(path: Path, res: str, max_texture: int) -> list[Issue]:
        try:
            with _any_image_size(), Image.open(path) as image:  # reads the header only
                width, height = image.size
        except (OSError, ValueError) as error:  # .hdr and some .exr files are not readable by Pillow
            if path.suffix.lower() in {".hdr", ".exr"}:
                return []
            return [Issue("error", "unreadable_image", res, str(error))]
        issues = []
        if max(width, height) > max_texture:
            issues.append(
                Issue("error", "texture_too_large", res, f"{width}x{height} is over the {max_texture} px budget")
            )
        settings = path.with_name(path.name + ".import")
        mode = (
            COMPRESS_MODE.search(settings.read_text(errors="replace", encoding="utf-8")) if settings.is_file() else None
        )
        if mode and int(mode.group(1)) == VRAM_COMPRESSED and (width % 4 or height % 4):
            issues.append(
                Issue(
                    "warning",
                    "texture_not_block_aligned",
                    res,
                    f"{width}x{height} is VRAM compressed, which works in 4x4 blocks; make both sides multiples of 4",
                )
            )
        return issues

    @staticmethod
    def _generated_textures(project: Path, files: list[Path]) -> tuple[list[dict[str, Any]], list[Issue]]:
        """Every generated texture among ``files`` with its seam, and an error for each that has no record, does not
        match it or does not tile as it says. ``files`` holds whole folders, so a record is there if its images are."""

        def res(path: Path) -> str:
            return "res://" + path.relative_to(project).as_posix()

        folders, problems = provenance.generated_folders(project)
        issues = [Issue("error", "bad_provenance", f"res://{provenance.GENERATED_FOLDERS}", text) for text in problems]
        measured, covered = [], set()
        for path in files:
            if not path.name.endswith(provenance.RECORD_SUFFIX):
                continue
            textures, problems = provenance.read_record(path)
            issues += [Issue("error", "bad_provenance", res(path), text) for text in problems]
            for texture in textures:
                covered.add(texture.path)
                seam, found = _check_generated(texture, res(texture.path))
                issues += found
                measured.append(
                    {
                        "path": res(texture.path),
                        "record": res(path),
                        "tiles": texture.tiles,
                        "seam": {k: round(v, 4) if isinstance(v, float) else v for k, v in asdict(seam).items()}
                        if seam
                        else None,
                    }
                )
        for path in files:
            if path.suffix.lower() not in IMAGE_SUFFIXES or path in covered:
                continue
            if any(path.resolve().is_relative_to(folder) for folder in folders):
                detail = f"generated, but no *{provenance.RECORD_SUFFIX} beside it lists it"
                issues.append(Issue("error", "missing_provenance", res(path), detail))
        return measured, issues

    def _dependency_issues(self, roots: list[Path]) -> dict[str, Any]:
        project = self.settings.require_project().resolve()
        args = ["res://" + root.relative_to(project).as_posix().removeprefix(".") for root in roots]
        result = self.godot.run_tool("dependency_check", args)
        line = next((line for line in result["lines"] if line.startswith(MARKER)), None)
        if line is None:
            raise AaaError(
                "script_failed",
                "The dependency check printed no report.",
                errors=result["errors"][:20],
                log=result["log"],
            )
        report = json.loads(line.removeprefix(MARKER))
        issues = [
            Issue("error", "missing_dependency", entry["file"], f"needs {entry['dependency']}, which does not exist")
            for entry in report["missing"]
        ]
        issues += [
            Issue("error", "load_failed", file, "Godot could not load it; see the log for the engine's reason")
            for file in report["load_failed"]
        ]
        return {"issues": issues, "scanned": report["scanned"], "used": set(report["used"]), "log": result["log"]}

    @staticmethod
    def _unused_issues(project: Path, files: list[Path], used: set[str]) -> list[Issue]:
        """Imported files under the validated folders that nothing in the whole project uses or names."""
        imported = [path for path in files if path.suffix == ".import" and path.with_suffix("").is_file()]
        if not imported:
            return []
        everything = list(project_files(project))
        sources = {path.with_suffix("") for path in everything if path.suffix == ".import"}
        # Every res:// and uid:// token in any file that is not itself an imported source (code in any language,
        # data, settings, other imports' settings), read once: exact tokens, so a.png is not named by a.png.bak.
        named: set[str] = set()
        for path in everything:
            if path in sources:
                continue
            if path.suffix in (".tscn", ".tres"):
                for value in FOLDER.findall(path.read_text(encoding="utf-8", errors="replace")):
                    folder = project / value.removeprefix("res://")
                    if folder.is_dir():
                        named |= {f"{value.rstrip('/')}/{child.name}" for child in folder.iterdir()}
            if path.suffix in GODOT_LISTED:
                continue
            tokens = set(TOKEN.findall(path.read_text(encoding="utf-8", errors="replace")))
            if path.suffix == ".import":  # an import names its own source and uid: that is not a use
                own = UID.search(path.read_text(encoding="utf-8", errors="replace"))
                tokens -= {"res://" + path.with_suffix("").relative_to(project).as_posix(), own and own.group(1)}
            named |= tokens
        issues = []
        for settings in imported:
            res = "res://" + settings.with_suffix("").relative_to(project).as_posix()
            text = settings.read_text(encoding="utf-8", errors="replace")
            uid = UID.search(text)
            if res in used or res in named or (uid and uid.group(1) in named):
                continue
            if 'importer="csv_translation"' in text:
                continue  # project.godot lists the .translation files Godot makes from it, not the .csv
            issues.append(Issue("warning", "unused", res, "no scene, resource, script or data file uses it"))
        return issues


def _check_generated(texture: provenance.GeneratedFile, res: str) -> tuple[texture_seams.Seam | None, list[Issue]]:
    """A recorded texture's worst seam (None if it does not repeat, or cannot be measured) and what is wrong."""
    issues = []
    if provenance.file_sha256(texture.path) != texture.sha256:
        issues.append(Issue("error", "provenance_mismatch", res, "changed since its record was written"))
    try:
        with _any_image_size(), Image.open(texture.path) as image:
            seam = texture_seams.measure(image, texture.tiles)
    except (OSError, ValueError, AaaError) as error:
        if texture.tiles != "none":
            issues.append(Issue("error", "texture_seam", res, f"its seams cannot be measured: {error}"))
        return None, issues
    if seam is not None and seam.ssim < texture_seams.MIN_SEAM_SSIM:
        issues.append(
            Issue(
                "error",
                "texture_seam",
                res,
                f"does not tile: SSIM {seam.ssim:.3f} across the {seam.axis} seam (channel {seam.channel}), "
                f"needs {texture_seams.MIN_SEAM_SSIM:.2f}",
            )
        )
    return seam, issues


def _attribute(pattern: re.Pattern[str], header: str) -> str:
    found = pattern.search(header)
    return found.group(1) if found else ""


def _material_problems(values: dict[str, str]) -> list[str]:
    """What is out of range in one material's saved properties (missing ones are Godot's defaults)."""
    if values.get("shading_mode") == "0":
        return []  # unshaded: its albedo is emitted light, not reflectance (a lamp's bulb)
    color = COLOR.match(values.get("albedo_color", "Color(1, 1, 1"))
    srgb = [float(channel) for channel in color.groups()] if color else [1.0, 1.0, 1.0]
    linear = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in srgb]
    luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    metallic = float(values.get("metallic", "0"))
    # With a texture, vertex colours or a detail map, albedo_color only tints them; glass (transparent or
    # refracting) uses it as a filter; an emissive surface's look is its emission: its brightness says nothing.
    flat = "albedo_texture" not in values and values.get("transparency", "0") == "0"
    flat = flat and not any(
        values.get(key) == "true"
        for key in ("vertex_color_use_as_albedo", "detail_enabled", "refraction_enabled", "emission_enabled")
    )
    problems = []
    if max(srgb) > 1:
        problems.append(
            f"albedo_color above 1 ({max(srgb):g}) reflects more light than it gets (for a glow, use emission)"
        )
    if values.get("_orm"):
        return problems  # ORMMaterial3D hides metallic (its metal is in orm_texture): only albedo above 1 is known
    if "metallic_texture" not in values and 0.05 < metallic < 0.95:
        problems.append(
            f"metallic {metallic:g}: a surface is metal (1) or not (0), so paint a mix in a metallic texture"
        )
    if flat and metallic >= 0.95 and luminance < DARKEST_METAL:
        problems.append(
            f"a metal with albedo luminance {luminance:.3f} (linear), but real metals reflect {DARKEST_METAL}+"
        )
    elif flat and metallic <= 0.05 and luminance < DARKEST_ALBEDO:
        problems.append(f"albedo luminance {luminance:.4f} (linear) is darker than charcoal ({DARKEST_ALBEDO}+)")
    elif flat and metallic <= 0.05 and luminance > BRIGHTEST_ALBEDO and max(srgb) <= 1:
        problems.append(f"albedo luminance {luminance:.3f} (linear) is brighter than snow (up to {BRIGHTEST_ALBEDO})")
    return problems
