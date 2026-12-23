"""Asset audit: finds what in a Godot project wastes disk space, GPU memory or frame time.

Extends ``validate.py`` with a fast, Godot-free static pass backed by an incremental mtime+size cache:

- ``unused``: assets that no scene, resource, script or config file references directly or transitively.
- ``unsure``: unreferenced assets matched by a computed path in a script (``%``, ``+``, ``format``, ``path_join``,
  ``DirAccess``) — listed for human review, never as ``unused`` and never counted in guaranteed savings.
- ``duplicate``: byte-identical files (including Git LFS pointers matched by OID) keeping one canonical copy.
- ``oversized_texture``: textures larger than they can show (UI/2D rect, small 3D decal/mesh, ``process/size_limit``
  or ``max_texture`` budget).
- ``missing_mipmaps``: 2D textures (>= 32 px) imported with ``mipmaps/generate=false``.
- ``uncompressed_texture``: 2D textures (>= 32 px) imported without VRAM compression (not mode 2 or 4).
- ``no_lods``: imported 3D meshes with LOD generation switched off (reusing ``validate.py``'s rules).
- ``too_many_materials``: models (``.glb``, ``.gltf``, ``.obj``) or scene mesh nodes exceeding the material budget.
- ``empty_process``: GDScript ``_process`` / ``_physics_process`` or C# ``_Process`` / ``_PhysicsProcess`` bodies that
  do nothing (``pass``, bare ``return``, comments or docstrings only).

Every finding carries ``size_bytes``, ``savings_bytes``, ``vram_savings_bytes``, ``detail`` and ``fix``.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import re
import resource
import struct
import time
from collections import defaultdict
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.validate import (
    COMPRESS_MODE,
    DEFAULT_MAX_TEXTURE,
    FOLDER,
    IMAGE_SUFFIXES,
    IMPORTER,
    LODS_SWITCH,
    MESH_IMPORTERS,
    MESH_LODS,
    OWN_LEVELS,
    UID,
    VRAM_COMPRESSED,
    _any_image_size,
)

CACHE_VERSION = 1
DEFAULT_MAX_MATERIALS = 8
DEFAULT_MAX_TEXELS_PER_METER = 2048.0
MIN_TEXTURE_FOR_MIP_COMPRESS = 32
HIDPI_FACTOR = 2.0
VRAM_COMPRESSED_MODES = frozenset({VRAM_COMPRESSED, 4})  # 2 = VRAM Compressed, 4 = Basis Universal
HDR_SUFFIXES = frozenset({".hdr", ".exr"})
MODEL_SUFFIXES = frozenset({".glb", ".gltf", ".obj"})
AUDIO_SUFFIXES = frozenset({".wav", ".ogg", ".mp3"})
ASSET_SUFFIXES = IMAGE_SUFFIXES | MODEL_SUFFIXES | AUDIO_SUFFIXES | frozenset({".fbx", ".dae", ".splat"})
SCRIPT_SUFFIXES = frozenset({".gd", ".cs"})
SCENE_RESOURCE_SUFFIXES = frozenset({".tscn", ".tres", ".material"})
BINARY_RESOURCE_SUFFIXES = frozenset({".res", ".scn", ".lmbake"})
TEXT_REF_SUFFIXES = (
    SCENE_RESOURCE_SUFFIXES
    | SCRIPT_SUFFIXES
    | frozenset({".gdshader", ".gdshaderinc", ".cfg", ".json", ".godot", ".txt"})
)
# Only check for Git LFS pointers when a file is smaller than this many bytes.
LFS_MAX_BYTES = 256
LFS_PREFIX = b"version https://git-lfs.github.com/spec/v1\n"
LFS_OID = re.compile(rb"^oid sha256:([0-9a-fA-F]{64})\r?$", re.MULTILINE)
LFS_SIZE = re.compile(rb"^size (\d+)\r?$", re.MULTILINE)

# Reference extraction patterns.
RES_TOKEN = re.compile(r"(?:res|uid)://[^\s\"'<>()\[\],;{}\\]+")
BYTES_TOKEN = re.compile(rb"(?:res|uid)://[A-Za-z0-9_./:-]+")
IMPORT_MIPMAPS = re.compile(r"^mipmaps/generate=(true|false)", re.MULTILINE)
IMPORT_SIZE_LIMIT = re.compile(r"^process/size_limit=(\d+)", re.MULTILINE)
IMPORT_SOURCE_FILE = re.compile(r'^source_file="([^"]+)"', re.MULTILINE)
IMPORT_ROUGHNESS_SRC = re.compile(r'^roughness/src_normal="([^"]+)"', re.MULTILINE)
IMPORT_SCRIPT_PATH = re.compile(r'^import_script/path="([^"]+)"', re.MULTILINE)
VIEWPORT_WIDTH = re.compile(r"^window/size/viewport_width=(\d+)", re.MULTILINE)
VIEWPORT_HEIGHT = re.compile(r"^window/size/viewport_height=(\d+)", re.MULTILINE)
OBJ_USEMTL = re.compile(r"^\s*usemtl\s+(\S+)", re.MULTILINE)

# Computed path detection in GDScript / C#.
STRING_LITERAL = re.compile(r'"([^"\\]*(?:\\.[^"\\]*)*)"|\'([^\'\\]*(?:\\.[^\'\\]*)*)\'')
TEMPLATE_PLACEHOLDER = re.compile(r"(%%|%(?:[-+0 #]*\d*(?:\.\d+)?[diuoxXeEfFgGcrs])|\{[^{}]*\})")
GDSCRIPT_BINDING = re.compile(
    r'^\s*(?:const|var)\s+([A-Za-z_]\w*)(?:\s*:\s*[^=]+)?\s*:?=\s*(?:"(res://[^"]+)"|\'(res://[^\']+)\')',
    re.MULTILINE,
)
CS_BINDING = re.compile(
    r'\b(?:const|readonly|static|var|string)\s+(?:string\s+)?([A-Za-z_]\w*)\s*=\s*"(res://[^"]+)"',
)
DIR_ACCESS_LITERAL = re.compile(
    r'(?:DirAccess\.(?:open|get_files_at|get_directories_at)|Directory\.(?:GetFiles|EnumerateFiles))\s*\(\s*"(res://[^"]+)"'
)
PATH_JOIN_LITERAL = re.compile(r'"(res://[^"]+)"\.path_join\s*\(')
CS_PATH_COMBINE = re.compile(r'Path\.Combine\s*\(\s*"(res://[^"]+)"')

# Scene / resource parsing for texture display bounds and material slot counts.
TSCN_SECTION = re.compile(r"^\[(\w+)([^\]]*)\]", re.MULTILINE)
ATTR_ID = re.compile(r'\bid="([^"]+)"')
ATTR_PATH = re.compile(r'\bpath="(res://[^"]+)"')
ATTR_TYPE = re.compile(r'\btype="([^"]+)"')
ATTR_NAME = re.compile(r'\bname="([^"]+)"')
EXT_REF = re.compile(r'ExtResource\(\s*"([^"]+)"\s*\)')
SUB_REF = re.compile(r'SubResource\(\s*"([^"]+)"\s*\)')
PROP_LINE = re.compile(r"^([A-Za-z0-9_/]+)\s*=\s*(.+)$", re.MULTILINE)
VEC2 = re.compile(r"Vector2\(\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*\)")
VEC3 = re.compile(r"Vector3\(\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*\)")
RECT2 = re.compile(r"Rect2\(\s*[-+\d.eE]+\s*,\s*[-+\d.eE]+\s*,\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*\)")
TRANSFORM3D = re.compile(
    r"Transform3D\(\s*"
    r"([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*,\s*"
    r"([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*,\s*"
    r"([-+\d.eE]+)\s*,\s*([-+\d.eE]+)\s*,\s*([-+\d.eE]+)"
)
SURFACE_MAT_PROP = re.compile(r"^surface_material_override/(\d+)$")

# Empty _process / _physics_process detection.
GD_PROCESS_DEF = re.compile(r"^([ \t]*)func\s+(_(?:physics_)?process)\s*\(")
CS_PROCESS_DEF = re.compile(r"\bvoid\s+(_(?:Physics)?Process)\s*\([^)]*\)\s*\{")

UI_TEX_NODES = frozenset({"TextureRect", "NinePatchRect", "TextureButton", "TouchScreenButton"})
UI_TEX_PROPS = frozenset({"texture", "texture_normal", "texture_pressed", "texture_hover", "texture_disabled"})
PRIMITIVE_MESH_TYPES = frozenset({"QuadMesh", "PlaneMesh", "BoxMesh", "SphereMesh", "CylinderMesh"})
MATERIAL_TEX_PROPS = frozenset(
    {
        "albedo_texture",
        "normal_texture",
        "roughness_texture",
        "metallic_texture",
        "orm_texture",
        "ao_texture",
        "emission_texture",
        "heightmap_texture",
        "detail_albedo",
        "detail_normal",
    }
)


@dataclass(frozen=True)
class Finding:
    """One space- or time-wasting item found in the project."""

    kind: str
    severity: str  # "warning" or "info" (unsure)
    path: str
    size_bytes: int
    savings_bytes: int
    vram_savings_bytes: int
    detail: str
    fix: str


def _current_memory_bytes() -> int:
    """Peak resident set size of the current process in bytes (zero-overhead OS lookup)."""
    usage = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    # On Linux ru_maxrss is KiB; on macOS it is bytes.
    return int(usage * 1024 if os.uname().sysname == "Linux" else usage)


def _scan_lfs(path: Path, stat_size: int) -> tuple[int, str | None]:
    """If ``path`` is a Git LFS pointer, returns ``(real_size, sha256_oid)``; else ``(stat_size, None)``."""
    if stat_size == 0 or stat_size > LFS_MAX_BYTES:
        return stat_size, None
    try:
        raw = path.read_bytes()
    except OSError:
        return stat_size, None
    if not raw.startswith(LFS_PREFIX):
        return stat_size, None
    oid_m = LFS_OID.search(raw)
    size_m = LFS_SIZE.search(raw)
    if oid_m and size_m:
        return int(size_m.group(1)), oid_m.group(1).decode("ascii")
    return stat_size, None


def _fast_image_size(path: Path) -> tuple[int, int] | None:
    """Reads image dimensions from header bytes (fast path for PNG/BMP, Pillow fallback for everything else)."""
    try:
        with path.open("rb") as fh:
            head = fh.read(32)
    except OSError:
        return None
    if len(head) >= 24 and head[:8] == b"\x89PNG\r\n\x1a\n" and head[12:16] == b"IHDR":
        w, h = struct.unpack(">II", head[16:24])
        return (w, h) if w > 0 and h > 0 else None
    if len(head) >= 26 and head[:2] == b"BM":
        w, h = struct.unpack("<ii", head[18:26])
        return (abs(w), abs(h)) if w != 0 and h != 0 else None
    if path.suffix.lower() in HDR_SUFFIXES:
        return _hdr_size(path)
    try:
        with _any_image_size(), Image.open(path) as img:
            w, h = img.size
            return (w, h) if w > 0 and h > 0 else None
    except (OSError, ValueError):
        return None


def _hdr_size(path: Path) -> tuple[int, int] | None:
    """Reads Radiance ``.hdr`` resolution line (``-Y H +X W``) without decoding pixels."""
    if path.suffix.lower() != ".hdr":
        return None
    try:
        with path.open("rb") as fh:
            chunk = fh.read(4096)
    except OSError:
        return None
    match = re.search(rb"[-+]Y\s+(\d+)\s+[-+]X\s+(\d+)", chunk)
    if match:
        h, w = int(match.group(1)), int(match.group(2))
        return (w, h) if w > 0 and h > 0 else None
    return None


def _estimate_vram_bytes(width: int, height: int, *, compressed: bool, mipmaps: bool, hdr: bool) -> int:
    """Approximate GPU texture memory in bytes (BC7/BC6H ~1 B/px, RGBA8 4 B/px, RGBA16F 8 B/px; +33% for mips)."""
    bpp = 1 if compressed else (8 if hdr else 4)
    base = width * height * bpp
    return int(base * 4 // 3) if mipmaps else base


def _round_target_dim(value: float, ceiling: int) -> int:
    """Rounds a required pixel count up to the next power-of-two (min 16, max ``ceiling``)."""
    clamped = max(16.0, min(float(ceiling), value))
    power = 16
    while power < clamped and power < ceiling:
        power *= 2
    return min(power, ceiling)


def _scan_import(path: Path, res_import: str) -> dict[str, Any]:
    """Extracts texture, mesh LOD and reference metadata from one ``.import`` file."""
    text = path.read_text(encoding="utf-8", errors="replace")
    importer_m = IMPORTER.search(text)
    importer = importer_m.group(1) if importer_m else ""
    uid_m = UID.search(text)
    uid = uid_m.group(1) if uid_m else ""
    compress_m = COMPRESS_MODE.search(text)
    compress_mode = int(compress_m.group(1)) if compress_m else None
    mip_m = IMPORT_MIPMAPS.search(text)
    mipmaps = (mip_m.group(1) == "true") if mip_m else None
    limit_m = IMPORT_SIZE_LIMIT.search(text)
    size_limit = int(limit_m.group(1)) if limit_m else 0

    lod_detail = ""
    lod_fix = ""
    if importer in MESH_IMPORTERS:
        switch = LODS_SWITCH.search(text)
        overrides = {name: int(val) for name, val in MESH_LODS.findall(text)}
        if switch is not None and switch.group(2) == "false":
            enabled = sorted(name for name, val in overrides.items() if val == 1)
            but = f"; only {', '.join(enabled)} override it to Enable" if enabled else ""
            lod_detail = f"imported without LODs ({switch.group(1)}=false){but}"
            lod_fix = f"Set {switch.group(1)}=true in {res_import} and reimport."
        else:
            without = sorted(name for name, val in overrides.items() if val == 2)
            if without:
                lod_detail = f"meshes imported without LODs: {', '.join(without)}"
                lod_fix = f"Remove generate/lods=2 override for {', '.join(without)} in {res_import} and reimport."

    extra_refs: list[str] = []
    source_m = IMPORT_SOURCE_FILE.search(text)
    own_source = source_m.group(1) if source_m else res_import.removesuffix(".import")
    for pattern in (IMPORT_SCRIPT_PATH, IMPORT_ROUGHNESS_SRC):
        found = pattern.search(text)
        if found and found.group(1).startswith("res://") and found.group(1) != own_source:
            extra_refs.append(found.group(1))

    return {
        "imp": importer,
        "uid": uid,
        "cm": compress_mode,
        "mip": mipmaps,
        "lim": size_limit,
        "ld": lod_detail,
        "lf": lod_fix,
        "xr": extra_refs,
    }


def _scan_model(path: Path) -> dict[str, Any]:
    """Reads material counts, own-LOD status and external texture URIs from ``.glb``, ``.gltf`` or ``.obj``."""
    suffix = path.suffix.lower()
    if suffix == ".obj":
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return {}
        mats = sorted(set(OBJ_USEMTL.findall(text)))
        return {"mc": len(mats), "mm": len(mats), "mn": path.stem, "imgs": [], "own": False}

    doc: dict[str, Any] | None = None
    if suffix == ".glb":
        try:
            with path.open("rb") as fh:
                header = fh.read(20)
                if len(header) < 20 or header[:4] != b"glTF" or header[16:20] != b"JSON":
                    return {}
                json_len = int.from_bytes(header[12:16], "little")
                if json_len > 32 * 1024 * 1024:
                    return {}
                doc = json.loads(fh.read(json_len))
        except (OSError, ValueError):
            return {}
    elif suffix == ".gltf":
        try:
            doc = json.loads(path.read_text(encoding="utf-8", errors="replace"))
        except (OSError, ValueError):
            return {}
    if not isinstance(doc, dict):
        return {}

    materials = doc.get("materials", [])
    total_mats = len(materials) if isinstance(materials, list) else 0
    max_mesh_mats = 0
    max_mesh_name = ""
    for mesh in doc.get("meshes", []) or []:
        if not isinstance(mesh, dict):
            continue
        prims = mesh.get("primitives", [])
        count = len(prims) if isinstance(prims, list) else 0
        if count > max_mesh_mats:
            max_mesh_mats = count
            max_mesh_name = str(mesh.get("name", ""))

    # Own-LOD check (matches validate._brings_own_levels).
    own_lods = False
    if suffix == ".glb":
        nodes = doc.get("nodes", [])
        if isinstance(nodes, list):
            names = {str(n.get("name", "")) for n in nodes if isinstance(n, dict) and "mesh" in n}
            full = {name for name in names if not name.endswith(OWN_LEVELS)}
            own_lods = bool(full) and names == full | {name + lvl for name in full for lvl in OWN_LEVELS}

    # External image URIs for .gltf transitive dependency tracking.
    imgs: list[str] = []
    if suffix == ".gltf":
        for img in doc.get("images", []) or []:
            if isinstance(img, dict):
                uri = img.get("uri", "")
                if isinstance(uri, str) and uri and not uri.startswith("data:"):
                    imgs.append(uri)

    return {"mc": total_mats, "mm": max_mesh_mats, "mn": max_mesh_name, "imgs": imgs, "own": own_lods}


# --- Script scanning: computed paths + empty _process ------------------------------------------------------


def _strip_gdscript_comments(line: str) -> str:
    """Removes a trailing ``#`` comment outside quotes in one GDScript line."""
    in_quote = ""
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if in_quote:
            if ch == "\\":
                escaped = True
            elif ch == in_quote:
                in_quote = ""
        elif ch in ('"', "'"):
            in_quote = ch
        elif ch == "#":
            return line[:idx]
    return line


def _strip_gdscript_multiline_strings(text: str) -> list[str]:
    """Splits GDScript into lines, blanking out interior lines of triple-quoted strings (preserving line numbers)."""
    lines = text.splitlines()
    out: list[str] = []
    delim: str | None = None
    for line in lines:
        if delim is not None:
            pos = line.find(delim)
            if pos == -1:
                out.append("")
                continue
            delim = None
            line = line[pos + 3 :]
        cleaned = _strip_gdscript_comments(line)
        # Check if a triple-quoted string opens and stays open on this line.
        idx = 0
        while idx < len(cleaned):
            if cleaned[idx : idx + 3] in ('"""', "'''"):
                token = cleaned[idx : idx + 3]
                end = cleaned.find(token, idx + 3)
                if end == -1:
                    delim = token
                    cleaned = cleaned[:idx]
                    break
                idx = end + 3
            else:
                idx += 1
        out.append(cleaned)
    return out


def _template_to_regex(template: str) -> str | None:
    """Converts a ``res://`` string containing ``%s``/``%d`` or ``{...}`` placeholders into a regex string."""
    if not template.startswith("res://"):
        return None
    parts: list[str] = []
    pos = 0
    found = False
    first_match: re.Match[str] | None = None
    for match in TEMPLATE_PLACEHOLDER.finditer(template):
        if first_match is None:
            first_match = match
        parts.append(re.escape(template[pos : match.start()]))
        tok = match.group(0)
        if tok == "%%":
            parts.append("%")
        else:
            parts.append(".+")
            found = True
        pos = match.end()
    if not found or first_match is None:
        return None
    parts.append(re.escape(template[pos:]))
    # Guard against an unconstrained "res://%s" matching every file in the entire project.
    literal_prefix = template[: first_match.start()]
    literal_suffix = template[pos:]
    if literal_prefix == "res://" and not literal_suffix:
        return None
    return "^" + "".join(parts) + "$"


def _pattern_from_concat_line(line: str, bindings: dict[str, str]) -> list[tuple[str, str]]:
    """Extracts computed ``res://`` patterns from ``+`` concatenation, ``%``, ``.format``, ``path_join``, etc."""
    patterns: list[tuple[str, str]] = []
    if (
        "+" not in line
        and "%" not in line
        and "format" not in line
        and "path_join" not in line
        and "DirAccess" not in line
        and "Path.Combine" not in line
        and "Directory." not in line
    ):
        return patterns

    # Expand single-hop const/var bindings on this line (e.g. `DIR + name + ".png"` -> `"res://dir/" + name + ".png"`).
    expanded = line
    for name, val in bindings.items():
        if name in expanded:
            expanded = re.sub(rf"\b{re.escape(name)}\b", f'"{val}"', expanded)

    # 1. DirAccess / Directory listing on a res:// folder.
    for match in DIR_ACCESS_LITERAL.finditer(expanded):
        folder = match.group(1).rstrip("/")
        if folder != "res:/":
            patterns.append((f"^{re.escape(folder)}/.+$", match.group(1)))

    # 2. "res://...".path_join(...) or Path.Combine("res://...", ...).
    for pat in (PATH_JOIN_LITERAL, CS_PATH_COMBINE):
        for match in pat.finditer(expanded):
            folder = match.group(1).rstrip("/")
            if folder != "res:/":
                patterns.append((f"^{re.escape(folder)}/.+$", match.group(1)))

    # 3. String concatenation containing a res:// literal: `"res://dir/pre_" + x + ".png"`.
    if "+" in expanded and "res://" in expanded:
        # Walk string literals and '+' operators in order inside the expression.
        tokens = re.findall(r'"([^"\\]*(?:\\.[^"\\]*)*)"|\'([^\'\\]*(?:\\.[^\'\\]*)*)\'|(\+)', expanded)
        # Find any res:// literal adjacent to a '+' operator.
        for idx, (dq, sq, plus) in enumerate(tokens):
            if plus:
                continue
            lit = dq or sq
            if not lit.startswith("res://"):
                continue
            # Check if followed by '+' (meaning dynamic suffix).
            if idx + 1 < len(tokens) and tokens[idx + 1][2] == "+":
                # Collect any trailing literal suffix like `".png"` after another `+`.
                suffix = ""
                for j in range(idx + 2, len(tokens)):
                    other = tokens[j][0] or tokens[j][1]
                    if other and not other.startswith("res://") and "." in other:
                        suffix = other
                        break
                if lit == "res://" and not suffix:
                    continue
                regex = f"^{re.escape(lit)}.+{re.escape(suffix)}$" if suffix else f"^{re.escape(lit)}.+$"
                patterns.append((regex, lit + ("..." + suffix if suffix else "...")))

    # 4. Template strings using expanded bindings: `DIR % x` or `DIR.format(...)`.
    for match in STRING_LITERAL.finditer(expanded):
        lit = match.group(1) if match.group(1) is not None else match.group(2)
        if lit and lit.startswith("res://"):
            rx = _template_to_regex(lit)
            if rx is not None:
                patterns.append((rx, lit))

    return patterns


def _find_empty_gdscript_processes(lines: list[str]) -> list[tuple[str, int]]:
    """Finds ``func _process`` / ``func _physics_process`` definitions whose body does nothing."""
    found: list[tuple[str, int]] = []
    n = len(lines)
    idx = 0
    while idx < n:
        line = lines[idx]
        match = GD_PROCESS_DEF.match(line)
        if not match:
            idx += 1
            continue
        def_indent = len(match.group(1).expandtabs(4))
        func_name = match.group(2)
        start_line = idx + 1  # 1-indexed

        # Advance past a possibly multi-line signature to the ':' ending it.
        sig_line = line
        paren_depth = sig_line.count("(") - sig_line.count(")")
        sig_end = idx
        while paren_depth > 0 and sig_end + 1 < n:
            sig_end += 1
            sig_line = lines[sig_end]
            paren_depth += sig_line.count("(") - sig_line.count(")")
        colon_pos = sig_line.find(":")
        # Handle inline single-line body: `func _process(_d) -> void: pass`
        after_colon = ""
        if colon_pos != -1:
            # Find the last ':' outside type annotations (after the closing ')').
            close_paren = sig_line.rfind(")")
            search_from = close_paren + 1 if close_paren != -1 else 0
            body_colon = sig_line.find(":", search_from)
            if body_colon != -1:
                after_colon = sig_line[body_colon + 1 :].strip()

        if after_colon:
            if _is_noop_gd_statement(after_colon):
                found.append((func_name, start_line))
            idx = sig_end + 1
            continue

        # Multi-line body: collect lines strictly more indented than def_indent.
        body_stmts: list[str] = []
        j = sig_end + 1
        while j < n:
            stripped = lines[j].strip()
            if not stripped:
                j += 1
                continue
            indent = len(lines[j][: len(lines[j]) - len(lines[j].lstrip(" \t"))].expandtabs(4))
            if indent <= def_indent:
                break
            body_stmts.append(stripped)
            j += 1
        if all(_is_noop_gd_statement(stmt) for stmt in body_stmts):
            found.append((func_name, start_line))
        idx = j
    return found


def _is_noop_gd_statement(stmt: str) -> bool:
    """Whether a single stripped GDScript statement does nothing at runtime."""
    if stmt in ("pass", "return", "return null", ";"):
        return True
    if (stmt.startswith('"') and stmt.endswith('"')) or (stmt.startswith("'") and stmt.endswith("'")):
        return True
    # Multiple semicolon-separated no-ops (`pass; return`).
    if ";" in stmt:
        return all(_is_noop_gd_statement(part.strip()) for part in stmt.split(";") if part.strip())
    return False


CS_COMMENT_OR_STRING = re.compile(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|(/\*[\s\S]*?\*/|//[^\n]*)')


def _strip_cs_comments(text: str) -> str:
    """Removes C# ``//`` and ``/* ... */`` comments outside string literals, preserving line numbers."""
    return CS_COMMENT_OR_STRING.sub(
        lambda m: ("\n" * m.group(1).count("\n")) if m.group(1) is not None else m.group(0),
        text,
    )


def _find_empty_cs_processes(text: str) -> list[tuple[str, int]]:
    """Finds C# ``_Process`` / ``_PhysicsProcess`` overrides whose block body does nothing."""
    no_comments = _strip_cs_comments(text)
    found: list[tuple[str, int]] = []
    for match in CS_PROCESS_DEF.finditer(no_comments):
        func_name = match.group(1)
        brace_start = match.end() - 1
        depth = 1
        pos = brace_start + 1
        while pos < len(no_comments) and depth > 0:
            ch = no_comments[pos]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
            pos += 1
        if depth == 0:
            body = no_comments[brace_start + 1 : pos - 1].strip()
            if body in ("", ";", "return;"):
                line_no = no_comments.count("\n", 0, match.start()) + 1
                found.append((func_name, line_no))
    return found


def _scan_script(text: str, suffix: str) -> dict[str, Any]:
    """Extracts exact refs, computed-path patterns and empty ``_process`` callbacks from a ``.gd`` or ``.cs`` file."""
    refs: set[str] = set()
    patterns: list[tuple[str, str]] = []
    seen_rx: set[str] = set()

    if suffix == ".gd":
        lines = _strip_gdscript_multiline_strings(text)
        code = "\n".join(lines)
        bindings = {m.group(1): (m.group(2) or m.group(3)) for m in GDSCRIPT_BINDING.finditer(code)}
        empty_procs = _find_empty_gdscript_processes(lines) if "_process" in code else []
    else:
        code = _strip_cs_comments(text)
        lines = code.splitlines()
        bindings = {m.group(1): m.group(2) for m in CS_BINDING.finditer(code)}
        empty_procs = _find_empty_cs_processes(text) if "Process" in text else []

    # Scan string literals for exact references and inline template patterns.
    if "res://" in code or "uid://" in code:
        for match in STRING_LITERAL.finditer(code):
            lit = match.group(1) if match.group(1) is not None else match.group(2)
            if not lit:
                continue
            if lit.startswith(("res://", "uid://")):
                rx = _template_to_regex(lit)
                if rx is not None:
                    if rx not in seen_rx:
                        seen_rx.add(rx)
                        patterns.append((rx, lit))
                elif not lit.endswith("/"):
                    refs.add(lit)

    # Scan line-level dynamic expressions (+, path_join, DirAccess, bound consts/vars).
    for line in lines:
        if "res://" not in line and not any(name in line for name in bindings):
            continue
        for rx, snippet in _pattern_from_concat_line(line, bindings):
            if rx not in seen_rx:
                seen_rx.add(rx)
                patterns.append((rx, snippet))

    return {
        "r": sorted(refs),
        "p": [[rx, snip] for rx, snip in patterns],
        "ep": [[fn, ln] for fn, ln in empty_procs],
    }


# --- Scene / resource scanning: refs, folders, texture display bounds, material counts ---------------------


def _safe_float(text: str, default: float = 0.0) -> float:
    """Parses a finite float from scene text, falling back to ``default`` on NaN, infinity or syntax errors."""
    try:
        value = float(text)
    except ValueError:
        return default
    return value if math.isfinite(value) else default


def _transform_scale(value: str) -> tuple[float, float, float]:
    """Axis scale lengths of a ``Transform3D(...)`` literal (defaults to 1, 1, 1)."""
    match = TRANSFORM3D.search(value)
    if not match:
        return (1.0, 1.0, 1.0)
    vals = [_safe_float(g, 0.0) for g in match.groups()]
    # Godot Transform3D serializes row-major basis rows: (xx, xy, xz, yx, yy, yz, zx, zy, zz).
    sx = math.sqrt(vals[0] ** 2 + vals[3] ** 2 + vals[6] ** 2)
    sy = math.sqrt(vals[1] ** 2 + vals[4] ** 2 + vals[7] ** 2)
    sz = math.sqrt(vals[2] ** 2 + vals[5] ** 2 + vals[8] ** 2)
    return (sx or 1.0, sy or 1.0, sz or 1.0)


def _primitive_extent_m(mesh_type: str, props: dict[str, str]) -> tuple[float, float] | None:
    """Approximate largest single-face physical UV span ``(w_m, h_m)`` of a Godot primitive mesh."""
    if mesh_type in ("QuadMesh", "PlaneMesh"):
        m = VEC2.search(props.get("size", ""))
        return (abs(_safe_float(m.group(1), 1.0)), abs(_safe_float(m.group(2), 1.0))) if m else (1.0, 1.0)
    if mesh_type == "BoxMesh":
        m = VEC3.search(props.get("size", ""))
        dims = (
            sorted(
                [
                    abs(_safe_float(m.group(1), 1.0)),
                    abs(_safe_float(m.group(2), 1.0)),
                    abs(_safe_float(m.group(3), 1.0)),
                ]
            )
            if m
            else [1.0, 1.0, 1.0]
        )
        return (dims[2], dims[1])
    if mesh_type == "SphereMesh":
        r = abs(_safe_float(props.get("radius", "0.5"), 0.5))
        h = abs(_safe_float(props.get("height", str(2.0 * r)), 2.0 * r))
        return (2.0 * math.pi * r, math.pi * h * 0.5)
    if mesh_type == "CylinderMesh":
        rt = abs(_safe_float(props.get("top_radius", "0.5"), 0.5))
        rb = abs(_safe_float(props.get("bottom_radius", "0.5"), 0.5))
        h = abs(_safe_float(props.get("height", "2.0"), 2.0))
        return (2.0 * math.pi * max(rt, rb), h)
    return None


def _scan_scene_or_resource(
    text: str,
    res_path: str,
    suffix: str,
    viewport: tuple[int, int],
) -> dict[str, Any]:
    """Parses a ``.tscn``, ``.tres`` or ``.material`` for references, folder properties, texture display bounds
    and material slot counts."""
    refs: set[str] = set()
    folders = list(FOLDER.findall(text))
    # Display bounds per texture res:// path: list of [kind, w, h] or "unbounded".
    # Kinds: "px" (absolute pixels), "m" (world metres), "scale" (Sprite2D scale factor), "sp3d" (Sprite3D m/px factor).
    bounds: dict[str, list[Any]] = defaultdict(list)
    unbounded: set[str] = set()
    material_overruns: list[list[Any]] = []  # [node_or_res_name, slot_count]

    sections = list(TSCN_SECTION.finditer(text))
    ext_map: dict[str, tuple[str, str]] = {}  # id -> (type, res:// path)
    sub_meshes: dict[str, tuple[str, dict[str, str]]] = {}  # id -> (type, props)
    sub_materials: dict[str, tuple[str, dict[str, str], list[str]]] = {}  # id -> (type, props, tex_paths)
    # Track which textures are assigned via sub_materials so we know if any remain unused by bounded nodes.
    bound_sub_mats: set[str] = set()

    # Pass 1: ext_resource and sub_resource definitions.
    for idx, sec in enumerate(sections):
        kind, header = sec.group(1), sec.group(2)
        end = sections[idx + 1].start() if idx + 1 < len(sections) else len(text)
        body = text[sec.end() : end]

        if kind == "ext_resource":
            path_m = ATTR_PATH.search(header)
            id_m = ATTR_ID.search(header)
            type_m = ATTR_TYPE.search(header)
            if path_m:
                refs.add(path_m.group(1))
                if id_m:
                    ext_map[id_m.group(1)] = (type_m.group(1) if type_m else "", path_m.group(1))
            continue

        if kind == "sub_resource":
            sub_id_m = ATTR_ID.search(header)
            sub_type_m = ATTR_TYPE.search(header)
            sub_id = sub_id_m.group(1) if sub_id_m else ""
            sub_type = sub_type_m.group(1) if sub_type_m else ""
            # Avoid regex-scanning giant inline vertex/data arrays: skip lines > 2048 chars.
            props = {m.group(1): m.group(2).strip() for m in PROP_LINE.finditer(body) if len(m.group(2)) < 512}
            if sub_type in PRIMITIVE_MESH_TYPES and sub_id:
                sub_meshes[sub_id] = (sub_type, props)
            elif sub_type in ("StandardMaterial3D", "ORMMaterial3D") and sub_id:
                tex_paths: list[str] = []
                for pkey, pval in props.items():
                    if pkey in MATERIAL_TEX_PROPS:
                        ext_m = EXT_REF.search(pval)
                        if ext_m and ext_m.group(1) in ext_map:
                            tex_paths.append(ext_map[ext_m.group(1)][1])
                sub_materials[sub_id] = (sub_type, props, tex_paths)
            elif sub_type == "ArrayMesh":
                surfaces = body.count('"primitive":')
                if surfaces > 0:
                    material_overruns.append([sub_id or "ArrayMesh", surfaces])
            elif "Material" in sub_type or "Shader" in sub_type:
                for ext_m in EXT_REF.finditer(body):
                    if ext_m.group(1) in ext_map:
                        unbounded.add(ext_map[ext_m.group(1)][1])
            continue

        if kind == "resource" and suffix in (".tres", ".material"):
            # Standalone .tres material/resource: textures referenced here can be used anywhere unless bounded.
            for ext_m in EXT_REF.finditer(body):
                if ext_m.group(1) in ext_map:
                    unbounded.add(ext_map[ext_m.group(1)][1])

    # Any raw res:// or uid:// tokens in the file (skip huge binary/packed array lines for speed).
    if "res://" in text or "uid://" in text:
        for token in RES_TOKEN.findall(text):
            refs.add(token)

    # Pass 2: [node] sections for UI, Sprite, Decal, MeshInstance3D bounds & material counts.
    for idx, sec in enumerate(sections):
        if sec.group(1) != "node":
            continue
        header = sec.group(2)
        node_type_m = ATTR_TYPE.search(header)
        node_name_m = ATTR_NAME.search(header)
        node_type = node_type_m.group(1) if node_type_m else ""
        node_name = node_name_m.group(1) if node_name_m else "Node"
        end = sections[idx + 1].start() if idx + 1 < len(sections) else len(text)
        body = text[sec.end() : end]
        props = {m.group(1): m.group(2).strip() for m in PROP_LINE.finditer(body) if len(m.group(2)) < 512}

        # Check material slot overrides on any MeshInstance3D / node.
        slot_indices = {int(sm.group(1)) for key in props if (sm := SURFACE_MAT_PROP.match(key))}
        if slot_indices:
            material_overruns.append([node_name, len(slot_indices)])

        # 1. UI texture controls (TextureRect, NinePatchRect, TextureButton, TouchScreenButton).
        if node_type in UI_TEX_NODES:
            al = _safe_float(props.get("anchor_left", "0"))
            ar = _safe_float(props.get("anchor_right", "0"))
            at = _safe_float(props.get("anchor_top", "0"))
            ab = _safe_float(props.get("anchor_bottom", "0"))
            ol = _safe_float(props.get("offset_left", "0"))
            or_ = _safe_float(props.get("offset_right", "0"))
            ot = _safe_float(props.get("offset_top", "0"))
            ob = _safe_float(props.get("offset_bottom", "0"))
            sc_m = VEC2.search(props.get("scale", ""))
            sx, sy = (
                (abs(_safe_float(sc_m.group(1), 1.0)), abs(_safe_float(sc_m.group(2), 1.0))) if sc_m else (1.0, 1.0)
            )
            w = abs(or_ - ol) if abs(ar - al) < 1e-6 else abs(ar - al) * viewport[0] + abs(or_ - ol)
            h = abs(ob - ot) if abs(ab - at) < 1e-6 else abs(ab - at) * viewport[1] + abs(ob - ot)
            if w <= 0 or h <= 0:
                min_m = VEC2.search(props.get("custom_minimum_size", ""))
                if min_m:
                    w, h = abs(_safe_float(min_m.group(1))), abs(_safe_float(min_m.group(2)))
            for tprop in UI_TEX_PROPS:
                if tprop not in props:
                    continue
                ext_m = EXT_REF.search(props[tprop])
                if not ext_m or ext_m.group(1) not in ext_map:
                    continue
                tpath = ext_map[ext_m.group(1)][1]
                if w > 0 and h > 0 and sx > 0 and sy > 0:
                    bounds[tpath].append(["px", w * sx * HIDPI_FACTOR, h * sy * HIDPI_FACTOR])
                else:
                    unbounded.add(tpath)
            continue

        # 2. Sprite2D: bounded when explicitly downscaled (`scale < 1`).
        if node_type == "Sprite2D" and "texture" in props:
            ext_m = EXT_REF.search(props["texture"])
            if ext_m and ext_m.group(1) in ext_map:
                tpath = ext_map[ext_m.group(1)][1]
                sc_m = VEC2.search(props.get("scale", ""))
                if sc_m:
                    sx, sy = abs(_safe_float(sc_m.group(1), 1.0)), abs(_safe_float(sc_m.group(2), 1.0))
                    if props.get("region_enabled") == "true":
                        rm = RECT2.search(props.get("region_rect", ""))
                        if rm:
                            rw = abs(_safe_float(rm.group(1)))
                            rh = abs(_safe_float(rm.group(2)))
                            if rw > 0 and rh > 0 and sx > 0 and sy > 0:
                                bounds[tpath].append(["px", rw * sx * HIDPI_FACTOR, rh * sy * HIDPI_FACTOR])
                                continue
                    if 0.0 < sx < 1.0 or 0.0 < sy < 1.0:
                        bounds[tpath].append(["scale", (sx or 1.0) * HIDPI_FACTOR, (sy or 1.0) * HIDPI_FACTOR])
                        continue
                unbounded.add(tpath)
            continue

        # 3. Decal (3D): projected face is size.x by size.z metres.
        if node_type == "Decal":
            sz_m = VEC3.search(props.get("size", ""))
            dx, dz = (
                (abs(_safe_float(sz_m.group(1), 2.0)), abs(_safe_float(sz_m.group(3), 2.0))) if sz_m else (2.0, 2.0)
            )
            tx, _ty, tz = _transform_scale(props.get("transform", ""))
            for key in ("texture_albedo", "texture_normal", "texture_orm", "texture_emission"):
                if key not in props:
                    continue
                ext_m = EXT_REF.search(props[key])
                if ext_m and ext_m.group(1) in ext_map:
                    bounds[ext_map[ext_m.group(1)][1]].append(["m", dx * tx, dz * tz])
            continue

        # 4. Sprite3D: world size is pixel_size * texture_px * scale.
        if node_type == "Sprite3D" and "texture" in props:
            ext_m = EXT_REF.search(props["texture"])
            if ext_m and ext_m.group(1) in ext_map:
                tpath = ext_map[ext_m.group(1)][1]
                px_size = abs(_safe_float(props.get("pixel_size", "0.01"), 0.01))
                tx, ty, _tz = _transform_scale(props.get("transform", ""))
                bounds[tpath].append(["sp3d", px_size * tx, px_size * ty])
            continue

        # 5. MeshInstance3D with primitive mesh + inline StandardMaterial3D/ORMMaterial3D.
        if node_type == "MeshInstance3D":
            mesh_sub = SUB_REF.search(props.get("mesh", ""))
            mesh_entry = sub_meshes.get(mesh_sub.group(1)) if mesh_sub else None
            extent = _primitive_extent_m(*mesh_entry) if mesh_entry else None
            tx, ty, tz = _transform_scale(props.get("transform", ""))
            max_scale = max(tx, ty, tz)
            mat_vals = [
                pval for pkey, pval in props.items() if pkey == "material_override" or SURFACE_MAT_PROP.match(pkey)
            ]
            if mesh_entry and "material" in mesh_entry[1]:
                mat_vals.append(mesh_entry[1]["material"])
            for pval in mat_vals:
                mat_sub = SUB_REF.search(pval)
                if not mat_sub or mat_sub.group(1) not in sub_materials:
                    continue
                mat_id = mat_sub.group(1)
                _mtype, mprops, mtex = sub_materials[mat_id]
                bound_sub_mats.add(mat_id)
                if extent is None or mprops.get("uv1_triplanar") == "true":
                    unbounded.update(mtex)
                    continue
                uv_m = VEC3.search(mprops.get("uv1_scale", ""))
                uvx = abs(_safe_float(uv_m.group(1), 1.0)) if uv_m else 1.0
                uvy = abs(_safe_float(uv_m.group(2), 1.0)) if uv_m else 1.0
                span_w = (extent[0] * max_scale) / (uvx or 1.0)
                span_h = (extent[1] * max_scale) / (uvy or 1.0)
                for tpath in mtex:
                    bounds[tpath].append(["m", span_w, span_h])
            continue

        # Any other node referencing a texture directly (e.g. script property, Light3D projector, Sky) -> unbounded.
        for ext_m in EXT_REF.finditer(body):
            eid = ext_m.group(1)
            if eid in ext_map and "Texture" in ext_map[eid][0]:
                unbounded.add(ext_map[eid][1])

    # Any sub_material not attached to a bounded MeshInstance3D -> its textures are unbounded.
    for mat_id, (_mtype, _mprops, mtex) in sub_materials.items():
        if mat_id not in bound_sub_mats:
            unbounded.update(mtex)

    # Remove own path if present.
    refs.discard(res_path)
    return {
        "r": sorted(refs),
        "f": folders,
        "b": dict(bounds),
        "u": sorted(unbounded),
        "mo": material_overruns,
    }


def _walk_project(project: Path) -> list[tuple[str, Path, int, int]]:
    """Fast recursive ``os.scandir`` matching ``godot.project_files`` skip rules.
    Returns ``(rel_posix, path, mtime_ns, stat_size)`` sorted by ``rel_posix``."""
    results: list[tuple[str, Path, int, int]] = []
    root_str = str(project)
    stack: list[tuple[str, str]] = [(root_str, "")]
    while stack:
        dir_path, rel_prefix = stack.pop()
        try:
            with os.scandir(dir_path) as it:
                entries = list(it)
        except OSError:
            continue
        subdirs: list[tuple[str, str]] = []
        for entry in entries:
            name = entry.name
            if entry.is_dir(follow_symlinks=False):
                if name.startswith("."):
                    continue
                sub_path = Path(entry.path)
                if (sub_path / ".gdignore").exists() or (sub_path / "project.godot").exists():
                    continue
                sub_rel = f"{rel_prefix}{name}/"
                subdirs.append((entry.path, sub_rel))
            elif entry.is_file(follow_symlinks=False):
                try:
                    st = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                rel = f"{rel_prefix}{name}"
                results.append((rel, Path(entry.path), st.st_mtime_ns, st.st_size))
        for sub in subdirs:
            stack.append(sub)
    results.sort(key=lambda item: item[0])
    return results


def _hash_head(path: Path) -> str:
    try:
        with path.open("rb") as fh:
            return hashlib.blake2b(fh.read(4096), digest_size=16).hexdigest()
    except OSError:
        return ""


def _hash_full(path: Path) -> str:
    hasher = hashlib.blake2b(digest_size=32)
    try:
        with path.open("rb") as fh:
            while chunk := fh.read(65536):
                hasher.update(chunk)
    except OSError:
        return ""
    return hasher.hexdigest()


class AssetAuditor:
    """Finds space- and time-wasting assets and scripts in a Godot project, with an incremental cache."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings

    def audit(
        self,
        under: list[str] | None = None,
        *,
        max_texture: int = DEFAULT_MAX_TEXTURE,
        max_materials: int = DEFAULT_MAX_MATERIALS,
        max_texels_per_meter: float = DEFAULT_MAX_TEXELS_PER_METER,
        use_cache: bool = True,
        cache_path: Path | None = None,
        strict: bool = False,
    ) -> dict[str, Any]:
        t0 = time.perf_counter()
        cpu0 = time.process_time()

        if isinstance(max_texture, bool) or max_texture < 1:
            raise AaaError("bad_argument", "max_texture must be at least 1 pixel.")
        if isinstance(max_materials, bool) or max_materials < 1:
            raise AaaError("bad_argument", "max_materials must be at least 1.")
        if (
            isinstance(max_texels_per_meter, bool)
            or not math.isfinite(max_texels_per_meter)
            or max_texels_per_meter <= 0.0
        ):
            raise AaaError("bad_argument", "max_texels_per_meter must be a positive finite number.")

        project = self.settings.require_project().resolve()
        roots = [self._folder(project, prefix) for prefix in under or ["res://"]]
        root_prefixes = tuple(
            "" if root == project else root.relative_to(project).as_posix().rstrip("/") + "/" for root in roots
        )

        def in_scope(rel: str) -> bool:
            return any(prefix == "" or rel.startswith(prefix) for prefix in root_prefixes)

        viewport = self._project_viewport(project)
        all_files = _walk_project(project)

        resolved_cache = cache_path or self._default_cache_path(project)
        cache_entries: dict[str, dict[str, Any]] = {}
        cache_loaded = False
        if use_cache:
            cache_entries, cache_loaded = self._load_cache(resolved_cache, viewport)

        new_cache: dict[str, dict[str, Any]] = {}
        cache_hits = 0
        cache_dirty = not cache_loaded

        # Per-file metadata pass (served from cache when mtime_ns and stat_size match).
        for rel, path, mtime_ns, stat_size in all_files:
            cached = cache_entries.get(rel)
            if cached is not None and cached.get("m") == mtime_ns and cached.get("s") == stat_size:
                new_cache[rel] = cached
                cache_hits += 1
                continue
            cache_dirty = True
            new_cache[rel] = self._analyze_file(rel, path, mtime_ns, stat_size, viewport)

        if len(new_cache) != len(cache_entries):
            cache_dirty = True

        # --- Build project-wide maps from per-file facts ---------------------------------------------------
        by_rel = {rel: path for rel, path, _m, _s in all_files}
        uid_to_res: dict[str, str] = {}
        import_by_source: dict[str, dict[str, Any]] = {}
        folder_children: dict[str, list[str]] = defaultdict(list)

        for rel, _path, _m, _s in all_files:
            parent = rel.rsplit("/", 1)[0] if "/" in rel else ""
            folder_children[parent].append("res://" + rel)
            entry = new_cache[rel]
            if rel.endswith(".import"):
                imp = entry.get("imp")
                if imp:
                    src_rel = rel.removesuffix(".import")
                    import_by_source[src_rel] = imp
                    if imp.get("uid"):
                        uid_to_res[imp["uid"]] = "res://" + src_rel
            elif rel.endswith(".uid") and entry.get("uid"):
                uid_to_res[entry["uid"]] = "res://" + rel.removesuffix(".uid")

        # --- Reference graph (exact references + computed-path patterns) -----------------------------------
        direct_used: set[str] = set()
        dynamic_patterns: list[tuple[re.Pattern[str], str, str]] = []  # (compiled, snippet, script_res)
        tex_bounds: dict[str, list[Any]] = defaultdict(list)
        tex_unbounded: set[str] = set()

        def resolve_ref(token: str) -> str:
            return uid_to_res.get(token, token) if token.startswith("uid://") else token

        for rel, _path, _m, _s in all_files:
            entry = new_cache[rel]
            res = "res://" + rel
            # 1. Exact tokens in scenes, resources, scripts, config, binary resources.
            for tok in entry.get("r", ()):
                resolved = resolve_ref(tok)
                if resolved != res:
                    direct_used.add(resolved)
            # 2. Extra refs from .import (import_script/path, roughness/src_normal).
            imp = entry.get("imp")
            if imp:
                for tok in imp.get("xr", ()):
                    direct_used.add(resolve_ref(tok))
            # 3. Folder properties in scenes/resources mark direct children of that folder as used.
            for folder_res in entry.get("f", ()):
                folder_rel = folder_res.removeprefix("res://").strip("/")
                for child_res in folder_children.get(folder_rel, ()):
                    direct_used.add(child_res)
            # 4. Computed path patterns from scripts.
            for rx_str, snippet in entry.get("p", ()):
                try:
                    dynamic_patterns.append((re.compile(rx_str), snippet, res))
                except re.error:
                    continue
            # 5. Texture display bounds from scenes/resources.
            for tpath, items in entry.get("b", {}).items():
                tex_bounds[resolve_ref(tpath)].extend(items)
            for tpath in entry.get("u", ()):
                tex_unbounded.add(resolve_ref(tpath))
            # Textures referenced in scripts or configs have unconstrained display sizes.
            if Path(rel).suffix.lower() in SCRIPT_SUFFIXES or rel == "project.godot":
                for tok in entry.get("r", ()):
                    resolved = resolve_ref(tok)
                    if Path(resolved).suffix.lower() in IMAGE_SUFFIXES:
                        tex_unbounded.add(resolved)

        # Transitive closure:
        # - A used .gltf uses its external image URIs (and those textures are unconstrained by our scene bounds).
        # - A used .lmbake uses its sibling .exr lightmap texture.
        used = set(direct_used)
        queue = list(used)
        while queue:
            cur = queue.pop()
            if not cur.startswith("res://"):
                continue
            cur_rel = cur.removeprefix("res://")
            cur_entry = new_cache.get(cur_rel)
            if cur_entry is None:
                continue
            model = cur_entry.get("mod")
            if model and model.get("imgs"):
                base_dir = Path(cur_rel).parent
                for uri in model["imgs"]:
                    target_rel = os.path.normpath((base_dir / uri).as_posix())
                    target_res = "res://" + target_rel
                    tex_unbounded.add(target_res)
                    if target_res not in used:
                        used.add(target_res)
                        queue.append(target_res)
            if cur_rel.endswith(".lmbake"):
                sibling_exr = "res://" + cur_rel.removesuffix(".lmbake") + ".exr"
                if sibling_exr not in used:
                    used.add(sibling_exr)
                    queue.append(sibling_exr)

        # --- Duplicate file detection (3-stage lazy bucketing: size -> 4 KiB head -> full hash) ------------
        size_groups: dict[int, list[str]] = defaultdict(list)
        for rel, _path, _m, _s in all_files:
            if rel.endswith((".import", ".uid")):
                continue
            eff_size = int(new_cache[rel]["es"])
            if eff_size > 0:
                size_groups[eff_size].append(rel)

        dup_groups: dict[tuple[int, str], list[str]] = defaultdict(list)
        for eff_size, rels in size_groups.items():
            if len(rels) < 2:
                continue
            head_groups: dict[str, list[str]] = defaultdict(list)
            for rel in rels:
                entry = new_cache[rel]
                if entry.get("oid"):
                    head_groups["lfs:" + entry["oid"]].append(rel)
                    continue
                hh = entry.get("hh")
                if not hh:
                    hh = _hash_head(by_rel[rel])
                    entry["hh"] = hh
                    cache_dirty = True
                if hh:
                    head_groups[hh].append(rel)
            for _hh, hrels in head_groups.items():
                if len(hrels) < 2:
                    continue
                for rel in hrels:
                    entry = new_cache[rel]
                    if entry.get("oid"):
                        ch = "lfs:" + entry["oid"]
                    else:
                        ch = entry.get("ch")
                        if not ch:
                            ch = _hash_full(by_rel[rel])
                            entry["ch"] = ch
                            cache_dirty = True
                    if ch:
                        dup_groups[(eff_size, ch)].append(rel)

        findings: list[Finding] = []

        # Emit duplicate findings (canonical copy prefers used files, then shortest/first path).
        for (eff_size, _ch), rels in dup_groups.items():
            if len(rels) < 2:
                continue
            ordered = sorted(rels, key=lambda r: (("res://" + r) not in used, len(r), r))
            canonical = "res://" + ordered[0]
            for dup_rel in ordered[1:]:
                if not in_scope(dup_rel):
                    continue
                dup_res = "res://" + dup_rel
                findings.append(
                    Finding(
                        kind="duplicate",
                        severity="warning",
                        path=dup_res,
                        size_bytes=eff_size,
                        savings_bytes=eff_size,
                        vram_savings_bytes=0,
                        detail=f"byte-identical to {canonical} ({eff_size} bytes)",
                        fix=f"Delete {dup_res} and point references to {canonical}.",
                    )
                )

        # --- Per-file findings in scope --------------------------------------------------------------------
        for rel, _path, _m, _s in all_files:
            if not in_scope(rel):
                continue
            res = "res://" + rel
            entry = new_cache[rel]
            eff_size = int(entry["es"])
            suffix = Path(rel).suffix.lower()

            # 1. Unused vs unsure assets.
            if not rel.endswith((".import", ".uid")):
                imp = import_by_source.get(rel)
                is_csv = imp is not None and imp.get("imp") == "csv_translation"
                is_candidate = (imp is not None and not is_csv) or suffix in ASSET_SUFFIXES
                if is_candidate and res not in used:
                    matched_dyn = self._match_dynamic(res, dynamic_patterns)
                    if matched_dyn is not None:
                        snippet, script_res = matched_dyn
                        findings.append(
                            Finding(
                                kind="unsure",
                                severity="info",
                                path=res,
                                size_bytes=eff_size,
                                savings_bytes=0,
                                vram_savings_bytes=0,
                                detail=(
                                    f"not directly referenced, but matches computed path {snippet!r} in {script_res}"
                                ),
                                fix=(
                                    f"Check whether {script_res} loads {res} at run time; "
                                    "delete if unused or preload explicitly."
                                ),
                            )
                        )
                    else:
                        vram_saved = 0
                        img_sz = entry.get("img")
                        if img_sz and imp and imp.get("imp") == "texture":
                            vram_saved = _estimate_vram_bytes(
                                img_sz[0],
                                img_sz[1],
                                compressed=imp.get("cm") in VRAM_COMPRESSED_MODES,
                                mipmaps=bool(imp.get("mip", True)),
                                hdr=suffix in HDR_SUFFIXES,
                            )
                        findings.append(
                            Finding(
                                kind="unused",
                                severity="warning",
                                path=res,
                                size_bytes=eff_size,
                                savings_bytes=eff_size,
                                vram_savings_bytes=vram_saved,
                                detail=f"no scene, resource, script or config file references it ({eff_size} bytes)",
                                fix=f"Delete {res} (and its .import file, if any).",
                            )
                        )

            # 2. Texture checks: oversized, missing mipmaps, missing VRAM compression.
            if suffix in IMAGE_SUFFIXES and entry.get("img"):
                w, h = int(entry["img"][0]), int(entry["img"][1])
                imp = import_by_source.get(rel)
                is_hdr = suffix in HDR_SUFFIXES
                is_2d_tex = imp is not None and imp.get("imp") == "texture"
                compressed = (imp.get("cm") in VRAM_COMPRESSED_MODES) if is_2d_tex and imp else True
                mipmaps = bool(imp.get("mip", True)) if is_2d_tex and imp else True

                # 2a. Oversized texture (larger than it can show).
                oversized = self._check_oversized_texture(
                    res,
                    w,
                    h,
                    eff_size,
                    imp=imp,
                    bounds=tex_bounds.get(res),
                    is_unbounded=(res in tex_unbounded),
                    max_texture=max_texture,
                    max_texels_per_meter=max_texels_per_meter,
                    compressed=compressed,
                    mipmaps=mipmaps,
                    hdr=is_hdr,
                )
                if oversized is not None:
                    findings.append(oversized)

                # 2b. Missing mipmaps / compression on 2D textures >= 32 px.
                if is_2d_tex and imp is not None and max(w, h) >= MIN_TEXTURE_FOR_MIP_COMPRESS:
                    if imp.get("mip") is False:
                        findings.append(
                            Finding(
                                kind="missing_mipmaps",
                                severity="warning",
                                path=res,
                                size_bytes=eff_size,
                                savings_bytes=0,
                                vram_savings_bytes=0,
                                detail=(
                                    f"{w}x{h} texture imported with mipmaps/generate=false "
                                    "(shimmering and extra GPU bandwidth)"
                                ),
                                fix=f"Set mipmaps/generate=true in {res}.import and reimport.",
                            )
                        )
                    cm = imp.get("cm")
                    if cm is not None and cm not in VRAM_COMPRESSED_MODES:
                        cur_vram = _estimate_vram_bytes(w, h, compressed=False, mipmaps=mipmaps, hdr=is_hdr)
                        cmp_vram = _estimate_vram_bytes(w, h, compressed=True, mipmaps=mipmaps, hdr=is_hdr)
                        vram_saved = max(0, cur_vram - cmp_vram)
                        findings.append(
                            Finding(
                                kind="uncompressed_texture",
                                severity="warning",
                                path=res,
                                size_bytes=eff_size,
                                savings_bytes=0,
                                vram_savings_bytes=vram_saved,
                                detail=(
                                    f"{w}x{h} texture uses compress/mode={cm} (uncompressed in VRAM, "
                                    f"~{cur_vram} bytes vs ~{cmp_vram} bytes compressed)"
                                ),
                                fix=f"Set compress/mode=2 (VRAM Compressed) in {res}.import and reimport.",
                            )
                        )

            # 3. Meshes with no LOD.
            if rel.endswith(".import"):
                imp = entry.get("imp")
                if imp and imp.get("ld"):
                    src_rel = rel.removesuffix(".import")
                    src_entry = new_cache.get(src_rel)
                    if src_entry is not None:
                        mod = src_entry.get("mod") or {}
                        if not mod.get("own"):
                            src_size = int(src_entry["es"])
                            findings.append(
                                Finding(
                                    kind="no_lods",
                                    severity="warning",
                                    path="res://" + src_rel,
                                    size_bytes=src_size,
                                    savings_bytes=0,
                                    vram_savings_bytes=0,
                                    detail=imp["ld"],
                                    fix=imp["lf"],
                                )
                            )

            # 4. Too many materials on models or scene mesh nodes.
            mod = entry.get("mod")
            if mod:
                eff_mats = max(int(mod.get("mc", 0)), int(mod.get("mm", 0)))
                if eff_mats > max_materials:
                    mesh_note = (
                        f"; mesh '{mod['mn']}' has {mod['mm']} surfaces"
                        if mod.get("mn") and int(mod.get("mm", 0)) > max_materials
                        else ""
                    )
                    findings.append(
                        Finding(
                            kind="too_many_materials",
                            severity="warning",
                            path=res,
                            size_bytes=eff_size,
                            savings_bytes=0,
                            vram_savings_bytes=0,
                            detail=f"{eff_mats} materials (budget: {max_materials}){mesh_note}",
                            fix=(
                                f"Merge materials into an atlas or trim sheet so {res} "
                                f"uses at most {max_materials} materials."
                            ),
                        )
                    )
            for node_name, slot_count in entry.get("mo", ()):
                if int(slot_count) > max_materials:
                    findings.append(
                        Finding(
                            kind="too_many_materials",
                            severity="warning",
                            path=res,
                            size_bytes=eff_size,
                            savings_bytes=0,
                            vram_savings_bytes=0,
                            detail=f"node '{node_name}' has {slot_count} material slots (budget: {max_materials})",
                            fix=f"Combine surfaces on '{node_name}' in {res} to at most {max_materials} materials.",
                        )
                    )

            # 5. Scripts with _process / _physics_process that do nothing.
            for func_name, line_no in entry.get("ep", ()):
                findings.append(
                    Finding(
                        kind="empty_process",
                        severity="warning",
                        path=res,
                        size_bytes=eff_size,
                        savings_bytes=0,
                        vram_savings_bytes=0,
                        detail=f"{func_name} (line {line_no}) does nothing but still runs every frame",
                        fix=f"Delete the empty {func_name} function in {res} (line {line_no}).",
                    )
                )

        if use_cache and cache_dirty:
            self._save_cache(resolved_cache, viewport, new_cache)

        # Deterministic sort: highest disk savings, then VRAM savings, then kind and path.
        findings.sort(key=lambda f: (f.kind == "unsure", -f.savings_bytes, -f.vram_savings_bytes, f.kind, f.path))

        # Deduplicate reclaimable bytes per file so no single file is ever double-counted.
        disk_by_path: dict[str, int] = {}
        vram_by_path: dict[str, int] = {}
        unsure_bytes = 0
        counts: dict[str, int] = defaultdict(int)
        for f in findings:
            counts[f.kind] += 1
            if f.kind == "unsure":
                unsure_bytes += f.size_bytes
            else:
                if f.savings_bytes > disk_by_path.get(f.path, 0):
                    disk_by_path[f.path] = f.savings_bytes
                if f.vram_savings_bytes > vram_by_path.get(f.path, 0):
                    vram_by_path[f.path] = f.vram_savings_bytes

        disk_savings = sum(disk_by_path.values())
        vram_savings = sum(vram_by_path.values())
        actionable = [f for f in findings if f.kind != "unsure"]
        unsure = [f for f in findings if f.kind == "unsure"]
        elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        cpu_ms = round((time.process_time() - cpu0) * 1000.0, 2)

        return {
            "ok": (len(actionable) == 0) if strict else True,
            "findings": [asdict(f) for f in actionable],
            "unsure": [asdict(f) for f in unsure],
            "counts": dict(sorted(counts.items())),
            "disk_savings_bytes": disk_savings,
            "vram_savings_bytes": vram_savings,
            "total_savings_bytes": disk_savings + vram_savings,
            "unsure_bytes": unsure_bytes,
            "scanned": {
                "files": len(all_files),
                "cache_hits": cache_hits,
                "cache_used": cache_loaded,
            },
            "limits": {
                "max_texture": max_texture,
                "max_materials": max_materials,
                "max_texels_per_meter": max_texels_per_meter,
            },
            "elapsed_ms": elapsed_ms,
            "cpu_ms": cpu_ms,
            "memory_bytes": _current_memory_bytes(),
        }

    def _folder(self, project: Path, prefix: str) -> Path:
        if not prefix.startswith("res://"):
            raise AaaError("bad_argument", f"Folders to audit are res:// paths, not {prefix!r}.")
        folder = (project / prefix.removeprefix("res://")).resolve()
        if not folder.is_relative_to(project) or not folder.is_dir():
            raise AaaError("not_found", f"{prefix} is not a folder in the project.")
        return folder

    @staticmethod
    def _project_viewport(project: Path) -> tuple[int, int]:
        cfg = project / "project.godot"
        try:
            text = cfg.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return (1920, 1080)
        w_m = VIEWPORT_WIDTH.search(text)
        h_m = VIEWPORT_HEIGHT.search(text)
        return (int(w_m.group(1)) if w_m else 1920, int(h_m.group(1)) if h_m else 1080)

    def _default_cache_path(self, project: Path) -> Path:
        key = hashlib.sha256(str(project).encode("utf-8")).hexdigest()[:16]
        return self.settings.artifacts / "audit_cache" / f"{key}.json"

    @staticmethod
    def _load_cache(path: Path, viewport: tuple[int, int]) -> tuple[dict[str, dict[str, Any]], bool]:
        if not path.is_file():
            return {}, False
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}, False
        if (
            not isinstance(data, dict)
            or data.get("version") != CACHE_VERSION
            or data.get("viewport") != list(viewport)
            or not isinstance(data.get("files"), dict)
        ):
            return {}, False
        return data["files"], True

    @staticmethod
    def _save_cache(path: Path, viewport: tuple[int, int], entries: dict[str, dict[str, Any]]) -> None:
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
            payload = {"version": CACHE_VERSION, "viewport": list(viewport), "files": entries}
            tmp.write_text(json.dumps(payload, separators=(",", ":")), encoding="utf-8")
            tmp.replace(path)
        except OSError:
            pass

    @staticmethod
    def _analyze_file(rel: str, path: Path, mtime_ns: int, stat_size: int, viewport: tuple[int, int]) -> dict[str, Any]:
        eff_size, lfs_oid = _scan_lfs(path, stat_size)
        entry: dict[str, Any] = {"m": mtime_ns, "s": stat_size, "es": eff_size}
        if lfs_oid:
            entry["oid"] = lfs_oid
            return entry  # LFS pointer text has no local image/model/scene content to parse.

        suffix = Path(rel).suffix.lower()
        res = "res://" + rel

        if suffix == ".import":
            entry["imp"] = _scan_import(path, res)
            return entry

        if suffix == ".uid":
            try:
                uid_val = path.read_text(encoding="utf-8", errors="replace").strip()
                if uid_val.startswith("uid://"):
                    entry["uid"] = uid_val
            except OSError:
                pass
            return entry

        if suffix in IMAGE_SUFFIXES:
            size = _fast_image_size(path)
            if size is not None:
                entry["img"] = [size[0], size[1]]
            return entry

        if suffix in MODEL_SUFFIXES:
            mod = _scan_model(path)
            if mod:
                entry["mod"] = mod
            return entry

        if suffix in SCRIPT_SUFFIXES:
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                return entry
            entry.update(_scan_script(text, suffix))
            return entry

        if suffix in SCENE_RESOURCE_SUFFIXES:
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                return entry
            entry.update(_scan_scene_or_resource(text, res, suffix, viewport))
            return entry

        if suffix in TEXT_REF_SUFFIXES or rel == "project.godot":
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                return entry
            if "res://" in text or "uid://" in text:
                entry["r"] = sorted(set(RES_TOKEN.findall(text)) - {res})
            return entry

        if suffix in BINARY_RESOURCE_SUFFIXES and stat_size > 0:
            try:
                raw = path.read_bytes()
            except OSError:
                return entry
            if b"res://" in raw or b"uid://" in raw:
                found = {m.decode("ascii", errors="ignore") for m in BYTES_TOKEN.findall(raw)}
                found.discard(res)
                if found:
                    entry["r"] = sorted(found)
            return entry

        return entry

    @staticmethod
    def _match_dynamic(res: str, patterns: list[tuple[re.Pattern[str], str, str]]) -> tuple[str, str] | None:
        for compiled, snippet, script_res in patterns:
            if compiled.match(res):
                return snippet, script_res
        return None

    @staticmethod
    def _check_oversized_texture(
        res: str,
        w: int,
        h: int,
        eff_size: int,
        *,
        imp: dict[str, Any] | None,
        bounds: list[Any] | None,
        is_unbounded: bool,
        max_texture: int,
        max_texels_per_meter: float,
        compressed: bool,
        mipmaps: bool,
        hdr: bool,
    ) -> Finding | None:
        reason = ""
        target_w, target_h = w, h

        # 1. Explicit import process/size_limit smaller than the source image on disk.
        size_limit = int(imp.get("lim", 0)) if imp else 0
        if size_limit > 0 and max(w, h) > size_limit:
            scale = size_limit / max(w, h)
            target_w = max(1, round(w * scale))
            target_h = max(1, round(h * scale))
            reason = f"{w}x{h} source exceeds import process/size_limit={size_limit}"

        # 2. Global texture dimension budget.
        elif max(w, h) > max_texture:
            scale = max_texture / max(w, h)
            target_w = max(1, round(w * scale))
            target_h = max(1, round(h * scale))
            reason = f"{w}x{h} exceeds max_texture budget ({max_texture} px)"

        # 3. Every usage of the texture has a known display size strictly smaller than the texture.
        elif bounds and not is_unbounded:
            max_show_w = 0.0
            max_show_h = 0.0
            for item in bounds:
                bkind = item[0]
                if bkind == "px":
                    sw, sh = float(item[1]), float(item[2])
                elif bkind == "scale":
                    sw, sh = w * float(item[1]), h * float(item[2])
                elif bkind == "m":
                    sw, sh = float(item[1]) * max_texels_per_meter, float(item[2]) * max_texels_per_meter
                elif bkind == "sp3d":
                    sw = w * float(item[1]) * max_texels_per_meter
                    sh = h * float(item[2]) * max_texels_per_meter
                else:
                    continue
                if sw > max_show_w:
                    max_show_w = sw
                if sh > max_show_h:
                    max_show_h = sh
            if max_show_w > 0.0 and max_show_h > 0.0:
                tw = _round_target_dim(max_show_w, max_texture)
                th = _round_target_dim(max_show_h, max_texture)
                if tw < w and th < h and (tw * th) <= 0.5 * (w * h):
                    target_w, target_h = tw, th
                    reason = (
                        f"{w}x{h} texture is larger than its largest display size "
                        f"(at most ~{round(max_show_w)}x{round(max_show_h)} px)"
                    )

        if not reason:
            return None

        ratio = (target_w * target_h) / max(1, w * h)
        disk_saved = max(0, round(eff_size * (1.0 - ratio)))
        cur_vram = _estimate_vram_bytes(w, h, compressed=compressed, mipmaps=mipmaps, hdr=hdr)
        tgt_vram = _estimate_vram_bytes(target_w, target_h, compressed=compressed, mipmaps=mipmaps, hdr=hdr)
        # If process/size_limit already clamps GPU upload, VRAM saving is 0; disk saving is real.
        vram_saved = 0 if (size_limit > 0 and max(w, h) > size_limit) else max(0, cur_vram - tgt_vram)
        return Finding(
            kind="oversized_texture",
            severity="warning",
            path=res,
            size_bytes=eff_size,
            savings_bytes=disk_saved,
            vram_savings_bytes=vram_saved,
            detail=reason,
            fix=(
                f"Downscale {res} to {target_w}x{target_h} "
                f"(or set process/size_limit={max(target_w, target_h)} in {res}.import)."
            ),
        )
