"""HLOD proxies: one world cell seen from far off, drawn as one mesh with one material.

``build`` turns a cell (a scene) into a proxy at a res:// prefix:

- ``<out>.res``: the cell's static meshes merged into one surface and simplified, as far as Godot's automatic LODs go
  while no point of either surface is more than ``max_error`` from the other. That distance is measured here, over the
  whole cell and for each part of it, so a part cannot go missing unnoticed.
- ``<out>_albedo.png``, ``<out>_orm.png`` and, if something glows, ``<out>_emission.png``: the cell's materials baked
  into one atlas (hlod_bake.py).
- ``<out>.tscn``: a MeshInstance3D with both. Its place is the cell root's place.
- ``<out>.json``: the manifest: every file the cell depends on and its SHA-256, the settings, the material groups, what
  was left out and why, bounds, measured distances, and each output's size and SHA-256.

The same sources, settings and Godot build give the same bytes. ``check`` compares a manifest with the files on disk,
without Godot; ``build`` does nothing when that finds nothing changed. When to show the proxy instead of the cell is the
streamer's business, not decided here.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any

import numpy as np
from PIL import Image
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components

from aaa_platform import hlod_bake
from aaa_platform.errors import AaaError
from aaa_platform.hlod_bake import Floats, Ints, Look, Soup
from aaa_platform.impostors import IMPORT, bleed

if TYPE_CHECKING:
    from aaa_platform.config import Settings
    from aaa_platform.godot import Godot

# Part of every manifest: raise it when the same input would give another proxy, and every older proxy is stale.
BUILDER = 1
TOOL = "hlod_tool"
TOOL_SECONDS = 600
# Points of the source surface held against the proxy, and of the proxy against the source.
CHECK_POINTS = 600_000
# Each part of the cell (a node, or a copy in a MultiMesh) and each connected piece gets at least this many points, or
# all its corners if it has fewer. A heavy cell has tens of thousands of pieces: 16 for each cost some 30 s.
PART_POINTS = 16
PIECE_POINTS = 4
# While choosing levels of detail, every so many points are measured first.
ROUGH_STEP = 12
# Degrees between two faces past which their edge is sharp.
CREASE = 40.0
# The distance is measured in float32 on coordinates up to a few hundred metres.
ROUNDING_M = 0.002

# What a build writes or removes after the prefix: the manifest, the outputs it lists, and each picture's import
# settings, which Godot rewrites and the manifest therefore leaves out.
MANIFEST = ".json"
OUTPUTS = (".res", ".tscn", "_albedo.png", "_orm.png", "_emission.png")
SIDECARS = tuple(ending + ".import" for ending in OUTPUTS if ending.endswith(".png"))
TOUCHED = (MANIFEST, *OUTPUTS, *SIDECARS)

# Surfaces that are simplified, unwrapped and baked together. The tag is (number, drawn from behind too).
SOLID, SOLID_BOTH_SIDES, CUT_OUT, CUT_OUT_BOTH_SIDES = range(4)
GROUPS = ("solid", "solid_double_sided", "cut_out", "cut_out_double_sided")


@dataclass(frozen=True)
class Options:
    """``max_error``: metres the proxy may stray from the cell. ``texel``: metres a texel covers (coarser if the atlas
    would pass ``max_atlas`` pixels a side). The defaults suit a cell first replaced 500 m away: at 1440p and a 75
    degree view a pixel there is 0.53 m."""

    max_error: float = 0.25
    texel: float = 0.25
    max_atlas: int = 2048

    def check(self) -> None:
        if not 0.0 < self.max_error <= 100.0 or not 0.005 <= self.texel <= 100.0:
            raise AaaError("bad_argument", "max_error must be above 0 and up to 100 m, texel 0.005 to 100 m.")
        if not 64 <= self.max_atlas <= 4096:
            raise AaaError("bad_argument", "max_atlas must be 64-4096 pixels.")


@dataclass(frozen=True)
class Points:
    """Places on a surface, and the triangle each is on."""

    where: Floats
    triangle: Ints


@dataclass(frozen=True)
class Piece:
    """Triangles that hang together (vertex numbers), and whether they may be simplified."""

    index: Ints
    solid: bool


def default_prefix(cell: str) -> str:
    return "res://hlod/" + Path(cell.removeprefix("res://")).stem


def build(
    godot: Godot, cell: str, out: str | None = None, options: Options | None = None, force: bool = False
) -> dict[str, Any]:
    """Builds the proxy of ``cell`` at ``out`` (default res://hlod/<cell name>), or, unless ``force``, leaves an
    up-to-date one alone (``built`` is false then). Returns the manifest, with ``built``, ``seconds`` and, of those,
    ``import_seconds``: importing what changed in the project, which any Godot run would have had to do."""
    options = options or Options()
    options.check()
    settings = godot.settings
    if not settings.inside_project(cell).is_file():
        raise AaaError("not_found", f"No cell at {cell}.")
    prefix = default_prefix(cell) if out is None else out
    target = _target(settings, prefix)
    _refuse_sources(settings, target, [cell])
    _refuse_strangers(settings, target, prefix, cell)
    started = time.monotonic()
    if not force:
        state = check(settings, prefix)
        manifest = state.pop("manifest", None)
        if state["ok"] and manifest["cell"] == cell and manifest["settings"] == asdict(options):
            return {**manifest, "ok": True, "built": False, "seconds": round(time.monotonic() - started, 2)}
    importing = time.monotonic()
    godot.ensure_imported()
    imported = round(time.monotonic() - importing, 2)
    work = settings.artifacts / "hlod" / target.name
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    manifest = _build(godot, cell, prefix, target, options, work)
    seconds = round(time.monotonic() - started, 2)
    return {**manifest, "ok": True, "built": True, "seconds": seconds, "import_seconds": imported, "work": str(work)}


def check(settings: Settings, out: str) -> dict[str, Any]:
    """Whether the proxy at ``out`` (its res:// prefix) still stands for its cell: ``ok``, and every ``reasons`` why not
    (a source changed or gone, an output edited or missing, an older builder)."""
    path = _beside(_target(settings, out, write=False), MANIFEST)
    if not path.is_file():
        return {"ok": False, "proxy": out, "reasons": ["there is no manifest: not built"]}
    try:
        manifest = _json(path)
        if manifest.get("unfinished"):
            return {"ok": False, "proxy": out, "reasons": ["the last build did not finish"]}
        reasons = [] if manifest["builder"] == BUILDER else [f"made by builder {manifest['builder']}, now {BUILDER}"]
        for kind in ("sources", "outputs"):
            for entry in manifest[kind]:
                now = _digest(settings.inside_project(entry["path"]))
                if now != entry["sha256"]:
                    reasons.append(f"{kind[:-1]} {'missing' if now is None else 'changed'}: {entry['path']}")
        for entry in manifest["sources"]:
            # A source that had no import settings when built and has them now.
            settings_path = entry["path"] + ".import"
            if settings.inside_project(settings_path).is_file() and not any(
                other["path"] == settings_path for other in manifest["sources"]
            ):
                reasons.append(f"source added: {settings_path}")
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        return {"ok": False, "proxy": out, "reasons": [f"the manifest cannot be read: {error!r}"]}
    return {"ok": not reasons, "proxy": out, "reasons": reasons, "manifest": manifest}


def _beside(target: Path, ending: str) -> Path:
    return target.with_name(target.name + ending)


def _target(settings: Settings, prefix: str, write: bool = True) -> Path:
    """The prefix as a file path without its ending. Refuses one that names no file, and one whose files would lie
    outside the project or the folders this process may write to."""
    name = prefix.removeprefix("res://").rpartition("/")[2]
    if name in ("", ".", "..") or re.search(r'["\\\x00-\x1f]', prefix):
        raise AaaError("bad_path", f"Expected a prefix for the proxy's files, such as res://hlod/cell, got {prefix!r}.")
    target = settings.inside_project(prefix)
    for ending in TOUCHED:
        path = settings.inside_project(prefix + ending)
        if write:
            settings.writable(path)
    return target


def _refuse_sources(settings: Settings, target: Path, sources: list[str]) -> None:
    """A proxy must not replace what it is made from. Without regard to case: some file systems have none."""

    def key(path: Path) -> str:
        return str(path.resolve()).casefold()

    written = {key(_beside(target, ending)) for ending in TOUCHED}
    for source in sources:
        if key(settings.inside_project(source)) in written:
            raise AaaError("bad_path", f"The proxy would overwrite {source}, which the cell is made from.")


def _refuse_strangers(settings: Settings, target: Path, prefix: str, cell: str) -> None:
    """Only files that an earlier build for the same cell lists in its manifest may be replaced, and the import settings
    of its pictures. Also refuses what could not be replaced, so that a build fails before it has touched anything."""
    path = _beside(target, MANIFEST)
    ours: set[str] = set()
    if path.is_file():
        try:
            manifest = _json(path)
            other = manifest["cell"]
            listed = {settings.inside_project(entry["path"]) for entry in manifest["outputs"]}
        except (ValueError, KeyError, TypeError) as error:
            raise AaaError("bad_path", f"{prefix}{MANIFEST} is there and is no HLOD manifest: {error!r}") from None
        if other != cell:
            raise AaaError("bad_path", f"{prefix} is the proxy of {other}. Give this one another prefix (--out).")
        ours = {MANIFEST, *(ending for ending in OUTPUTS if _beside(target, ending) in listed)}
        ours |= {ending for ending in SIDECARS if ending.removesuffix(".import") in ours}
    for ending in TOUCHED:
        there = _beside(target, ending)
        if not there.exists() and not there.is_symlink():
            continue
        if ending not in ours:
            reason = "no HLOD build lists it"
        elif there.is_symlink() or not there.is_file():
            reason = "it is not a plain file"
        elif not there.stat().st_mode & stat.S_IWUSR:
            reason = "it is read-only"
        else:
            continue
        raise AaaError("bad_path", f"{prefix}{ending} is there and {reason}. Move it, or give another prefix.")
    folder = target.parent
    while not folder.exists():
        folder = folder.parent
    if not folder.is_dir() or not os.access(folder, os.W_OK):
        raise AaaError("bad_path", f"Cannot write the proxy's files into {folder}.")


def _begin(target: Path, prefix: str, cell: str) -> None:
    """Clears the last build away, so that nothing of it passes for this one's if this one stops half way. A manifest
    marked unfinished stays until the end: it claims the files for the next build."""
    outputs = [{"path": prefix + ending} for ending in OUTPUTS]
    _write_json(_beside(target, MANIFEST), {"builder": BUILDER, "cell": cell, "unfinished": True, "outputs": outputs})
    for ending in (*OUTPUTS, *SIDECARS):
        _beside(target, ending).unlink(missing_ok=True)


def _write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8", newline="\n")


def _digest(path: Path) -> str | None:
    """SHA-256 of a file; of a .import file only the settings ([params]), since the rest is Godot's own bookkeeping."""
    if not path.is_file():
        return None
    data = path.read_bytes()
    if path.suffix == ".import":
        found = re.search(rb"^\[params\]\s*$(.*?)(?=^\[|\Z)", data.replace(b"\r\n", b"\n"), re.MULTILINE | re.DOTALL)
        data = found.group(1).strip() if found else b""
    return hashlib.sha256(data).hexdigest()


def _sources(settings: Settings, dependencies: list[str]) -> list[dict[str, str]]:
    listed = []
    for path in dependencies:
        if not path.startswith("res://"):
            continue
        for name in (path, path + ".import"):
            digest = _digest(settings.inside_project(name))
            if digest is not None:
                listed.append({"path": name, "sha256": digest})
            elif name == path:
                raise AaaError("missing_source", f"The cell depends on {path}, which is not there.")
    return sorted(listed, key=lambda entry: entry["path"])


def _tool(godot: Godot, step: str, args: list[str]) -> None:
    result = godot.run_tool(TOOL, [step, *args], TOOL_SECONDS)
    if result["errors"] or not any(line.startswith("BUILD HLOD ") for line in result["lines"]):
        raise AaaError("hlod_failed", f"The HLOD {step} step failed.", errors=result["errors"][:20], log=result["log"])


def _json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def _floats(work: Path, name: str, width: int) -> Floats:
    return np.fromfile(work / f"{name}.bin", "<f4").reshape(-1, width)


def _ints(work: Path, name: str) -> Ints:
    return np.fromfile(work / f"{name}.bin", "<i4").astype(np.int64)


def _build(godot: Godot, cell: str, prefix: str, target: Path, options: Options, work: Path) -> dict[str, Any]:
    _tool(godot, "collect", [cell, str(work)])
    dump = _json(work / "cell.json")
    if not dump["instances"]:
        raise AaaError("empty_cell", f"{cell} has no static mesh to build a proxy from.", skipped=dump["skipped"][:20])
    sources = _sources(godot.settings, dump["dependencies"])
    _refuse_sources(godot.settings, target, [entry["path"] for entry in sources])
    looks, kinds = _looks(work, dump)
    soup, normals, parts = _soup(work, dump, kinds)
    flat = [name for name in dict.fromkeys(entry["part"] for entry in dump["instances"]) if name not in set(parts)]
    skipped = [*dump["skipped"], *({"part": name, "reason": "its triangles have no area"} for name in flat)]
    if not parts:
        raise AaaError("empty_cell", f"{cell} has no surface to build a proxy from.", skipped=skipped[:20])

    _begin(target, prefix, cell)
    proxy, added, points = _simplify(godot, work, soup, normals, options.max_error)
    area = float(hlod_bake.areas_and_normals(proxy)[0].sum())
    # The packing fills some two thirds at best: start near a texel that fits; the pack step coarsens it if need be.
    texel = max(options.texel, (area / (0.66 * options.max_atlas**2)) ** 0.5)
    _tool(godot, "pack", [str(work), prefix + ".res", repr(texel), str(options.max_atlas)])
    packed = _json(work / "packed.json")
    index = _ints(work, "packed_index").reshape(-1, 3)
    corners = _floats(work, "packed_position", 3)[index]
    uv = _floats(work, "packed_uv", 2)[index]
    group = _floats(work, "packed_tag", 2)[index[:, 0], 0].astype(np.int64)

    fit = _fit(soup, points, corners, parts, options.max_error)
    atlas = hlod_bake.bake(soup, looks, corners, uv, group, packed["width"], packed["height"], packed["texel"])
    material, images = _write_atlas(target, prefix, atlas)
    _beside(target, ".tscn").write_text(_scene(prefix, dump, material), encoding="utf-8", newline="\n")

    # Not the pictures' .import files: Godot fills those in when it imports.
    names = [f"{prefix}.res", f"{prefix}.tscn", *images]
    outputs = []
    for name in sorted(names):
        path = godot.settings.inside_project(name)
        outputs.append({"path": name, "bytes": path.stat().st_size, "sha256": _digest(path)})
    used = np.bincount(soup.material, minlength=len(looks))
    low, high = soup.position.reshape(-1, 3).min(axis=0), soup.position.reshape(-1, 3).max(axis=0)
    manifest = {
        "builder": BUILDER,
        "cell": cell,
        "settings": asdict(options),
        "engine": dump["engine"],
        "source_sha256": hashlib.sha256(json.dumps(sources, sort_keys=True).encode()).hexdigest(),
        "sources": sources,
        "parts": len(parts),
        "skipped": skipped,
        "warnings": dump["warnings"],
        "materials": [
            {"name": source["name"], "group": GROUPS[kinds[i]], "source_triangles": int(used[i])}
            for i, source in enumerate(dump["materials"])
        ],
        "groups": {
            name: {"source_triangles": int((soup.group == i).sum()), "proxy_triangles": int((group == i).sum())}
            for i, name in enumerate(GROUPS)
            if (soup.group == i).any()
        },
        "source": {"triangles": len(soup.position), "bounds": _rounded([*low, *high])},
        "proxy": {
            "triangles": packed["triangles"],  # with the backs of double-sided ones
            "vertices": packed["vertices"],
            "surfaces": packed["surfaces"],
            "bounds": _rounded(packed["bounds"]),
        },
        "fit": {**fit, "proxy_to_cell_max": round(added, 4)},
        "atlas": {
            "width": packed["width"],
            "height": packed["height"],
            "texel": round(packed["texel"], 4),
            "used": round(float(atlas.covered.mean()), 4),
        },
        "outputs": outputs,
    }
    # Last: until now the manifest says that the build is unfinished.
    _write_json(_beside(target, MANIFEST), manifest)
    return manifest


def _rounded(values: list[Any]) -> list[float]:
    return [round(float(value), 4) for value in values]


# --- the source ---------------------------------------------------------------------------------------------------


def _linear(srgb: np.ndarray) -> Floats:
    values = np.asarray(srgb, np.float32)
    out: Floats = np.where(values <= 0.04045, values / 12.92, ((values + 0.055) / 1.055) ** 2.4).astype(np.float32)
    return out


def _srgb_bytes(linear: Floats) -> np.ndarray:
    values = np.clip(linear, 0.0, 1.0)
    curved = np.where(values <= 0.0031308, values * 12.92, 1.055 * np.maximum(values, 0.0031308) ** (1 / 2.4) - 0.055)
    out: np.ndarray = np.rint(curved * 255.0).astype(np.uint8)
    return out


def _looks(work: Path, dump: dict[str, Any]) -> tuple[list[Look], list[int]]:
    """Each source material for the bake, and the group its surfaces go to."""

    def texture(number: int) -> Floats | None:
        if number < 0:
            return None
        entry = dump["textures"][number]
        raw = np.fromfile(work / f"texture_{number}.bin", np.uint8)
        return raw.reshape(entry["height"], entry["width"], 4).astype(np.float32) / 255.0

    def channel(number: int, weights: list[float]) -> Floats | None:
        picture = texture(number)
        return None if picture is None else (picture @ np.array(weights, np.float32))[..., None]

    looks, kinds = [], []
    for source in dump["materials"]:
        albedo = texture(source["albedo"])
        cut = False
        if albedo is not None:
            alpha = albedo[..., 3] * source["colour"][3]
            # Blended with holes in its texture is a leaf or a fence; blended evenly is a pane of glass, which from far
            # off is a surface and must not go missing.
            cut = source["alpha"] == "cut" or (source["alpha"] == "blend" and bool((albedo[..., 3] < 0.1).any()))
            mask = (alpha >= source["cutoff"]).astype(np.float32) if cut else np.ones_like(alpha)
            albedo = np.dstack([_linear(albedo[..., :3]) * mask[..., None], mask])
        glow = texture(source["emission_texture"])
        energy = source["emission_energy"]
        emission = _linear(np.array(source["emission"])) * energy
        looks.append(
            Look(
                colour=tuple(_linear(np.array(source["colour"][:3])).tolist()),
                albedo=albedo,
                vertex_colour=source["vertex_colour"],
                roughness=source["roughness"],
                roughness_map=channel(source["roughness_texture"], source["roughness_channel"]),
                metallic=source["metallic"],
                metallic_map=channel(source["metallic_texture"], source["metallic_channel"]),
                emission=tuple(emission.tolist()),
                emission_map=None
                if glow is None
                else _linear(glow[..., :3]) * (1.0 if source["emission_multiply"] else energy),
                emission_multiply=source["emission_multiply"],
                repeat=source["repeat"],
            )
        )
        both = source["double_sided"]
        kinds.append((CUT_OUT_BOTH_SIDES if both else CUT_OUT) if cut else (SOLID_BOTH_SIDES if both else SOLID))
    return looks, kinds


def _soup(work: Path, dump: dict[str, Any], kinds: list[int]) -> tuple[Soup, Floats, list[str]]:
    """Every instance's triangles in the cell's space, their corner normals, and the names of the parts that
    have any triangle with an area (``Soup.part`` counts through them)."""
    surfaces: dict[int, dict[str, np.ndarray]] = {}

    def surface(number: int) -> dict[str, np.ndarray]:
        if number not in surfaces:
            has = dump["surfaces"][number]
            count = has["vertices"]
            index = _ints(work, f"surface_{number}_index") if has["index"] else np.arange(count)
            index = index[: len(index) // 3 * 3].reshape(-1, 3)
            position = _floats(work, f"surface_{number}_position", 3)[index]
            flat = np.repeat(hlod_bake.areas_and_normals(position)[1][:, None], 3, axis=1)
            surfaces[number] = {
                "position": position,
                "normal": _floats(work, f"surface_{number}_normal", 3)[index] if has["normal"] else flat,
                "uv": _floats(work, f"surface_{number}_uv", 2)[index] if has["uv"] else np.zeros((len(index), 3, 2)),
                "colour": _floats(work, f"surface_{number}_colour", 4)[index][..., :3]
                if has["colour"]
                else np.ones((len(index), 3, 3)),
            }
        return surfaces[number]

    parts: dict[str, int] = {}
    blocks: dict[str, list[np.ndarray]] = {
        key: [] for key in ("position", "normal", "uv", "colour", "material", "group", "part")
    }
    for instance in dump["instances"]:
        local = surface(instance["surface"])
        source = dump["materials"][instance["material"]]
        numbers = np.array(instance["transform"], np.float64)
        basis, origin = numbers[:9].reshape(3, 3), numbers[9:]  # one axis a row, so a row vector times it is placed
        position = local["position"].astype(np.float64) @ basis + origin
        normal = local["normal"].astype(np.float64) @ np.linalg.pinv(basis).T
        normal /= np.maximum(np.linalg.norm(normal, axis=2, keepdims=True), 1e-30)
        uv, colour = _uv(source, local, position), local["colour"]
        if source["vertex_srgb"]:
            colour = _linear(colour)
        values = {"position": position, "normal": normal, "uv": uv, "colour": colour}
        if np.linalg.det(basis) < 0.0:  # mirrored: Godot turns the winding round to match, so must we
            values = {key: value[:, ::-1] for key, value in values.items()}
        count = len(position)
        part = parts.setdefault(instance["part"], len(parts))
        for key, value in values.items():
            blocks[key].append(value.astype(np.float32))
        blocks["material"].append(np.full(count, instance["material"], np.int64))
        blocks["group"].append(np.full(count, kinds[instance["material"]], np.int64))
        blocks["part"].append(np.full(count, part, np.int64))
    whole = {key: np.concatenate(value) for key, value in blocks.items()}
    normals = whole.pop("normal")
    solid = hlod_bake.areas_and_normals(whole["position"])[0] > 1e-10
    kept = {key: value[solid] for key, value in whole.items()}
    present, kept["part"] = np.unique(kept["part"], return_inverse=True)
    names = list(parts)
    return Soup(**kept), normals[solid], [names[i] for i in present]


def _uv(source: dict[str, Any], local: dict[str, np.ndarray], placed: np.ndarray) -> np.ndarray:
    scale, offset = np.array(source["uv_scale"]), np.array(source["uv_offset"])
    if not source["triplanar"]:
        out: np.ndarray = local["uv"] * scale[:2] + offset[:2]
        return out
    # One plane a triangle, the one it faces most, where Godot blends three.
    corners = local["position"] if source["triplanar"] == "local" else placed
    _, normal = hlod_bake.areas_and_normals(corners.astype(np.float32))
    spot = (corners * scale + offset) * np.array([1.0, -1.0, 1.0])
    axis = np.abs(normal).argmax(axis=1)
    planes = np.stack([spot[..., [2, 1]] * [-1.0, 1.0], spot[..., [0, 2]], spot[..., [0, 1]]])
    chosen: np.ndarray = planes[axis, np.arange(len(corners))]
    return chosen


# --- the proxy ----------------------------------------------------------------------------------------------------


def _simplify(godot: Godot, work: Path, soup: Soup, normals: Floats, max_error: float) -> tuple[Floats, float, Points]:
    """Writes the simplified proxy for the pack step (proxy_*.bin); returns its triangles, how far they get from the
    cell, and the points of the cell to measure from, some on every part and every piece. Cut-out cards keep their
    triangles and normals: a leaf card has nothing to simplify, and its normal may be bent on purpose."""
    corners: list[Floats] = []
    pieces: list[Piece] = []
    groups: list[int] = []
    bent: list[Floats] = []
    piece_of = np.zeros(len(soup.position), np.int64)
    base = 0
    for group in np.unique(soup.group).tolist():
        members = np.flatnonzero(soup.group == group)
        position, index = _weld(soup.position[members])
        solid = group in (SOLID, SOLID_BOTH_SIDES)
        for mine in _pieces(index) if solid else [np.arange(len(index))]:
            piece_of[members[mine]] = len(pieces)
            pieces.append(Piece(index[mine] + base, solid))
            groups.append(group)
            if not solid:
                bent.append(normals[members[mine]])
        corners.append(position)
        base += len(position)
    position = np.concatenate(corners)
    points = _points(soup.position, (soup.part, PART_POINTS), (piece_of, PIECE_POINTS))
    chosen, added = _coarsest(godot, work, position, pieces, points, piece_of[points.triangle], max_error)

    triangles = position[np.concatenate(chosen)]
    # The solid groups come first (their numbers are lower), the cards after them with the normals they had.
    solids = [triangles for triangles, piece in zip(chosen, pieces, strict=True) if piece.solid]
    normal = np.concatenate([*([_creased(np.concatenate(solids), position)] if solids else []), *bent])
    group_of = np.repeat(groups, [len(piece) for piece in chosen])
    both = np.isin(group_of, (SOLID_BOTH_SIDES, CUT_OUT_BOTH_SIDES))
    tag = np.repeat(np.stack([group_of, both], axis=1)[:, None], 3, axis=1)
    vertices = np.concatenate([triangles, np.round(normal, 3), tag], axis=2).reshape(-1, 8).astype(np.float32)
    vertices, index = np.unique(vertices, axis=0, return_inverse=True)
    vertices[:, 0:3].astype("<f4").tofile(work / "proxy_position.bin")
    vertices[:, 3:6].astype("<f4").tofile(work / "proxy_normal.bin")
    vertices[:, 6:8].astype("<f4").tofile(work / "proxy_tag.bin")
    index.astype("<i4").tofile(work / "proxy_index.bin")
    return triangles, added, points


def _creased(index: Ints, position: Floats) -> Floats:
    """A normal for each corner of the triangles: the mean, by area, of those at its vertex that turn less than CREASE
    degrees from its own. The source's normals do not fit once the shape has changed."""
    area, face = hlod_bake.areas_and_normals(position[index])
    vertex = index.reshape(-1)
    order = np.argsort(vertex, kind="stable")  # corners by vertex
    _, start, count = np.unique(vertex[order], return_index=True, return_counts=True)
    group = np.repeat(np.arange(len(start)), count)
    pairs = count[group]
    one = np.repeat(np.arange(len(order)), pairs)
    other = start[group[one]] + np.arange(len(one)) - np.repeat(np.cumsum(pairs) - pairs, pairs)
    a, b = order[one] // 3, order[other] // 3
    share = area[b] * (np.einsum("nc,nc->n", face[a], face[b]) > np.cos(np.radians(CREASE)))
    total = np.stack(
        [np.bincount(order[one], share * face[b][:, axis], minlength=len(vertex)) for axis in range(3)], axis=1
    )
    length = np.linalg.norm(total, axis=1, keepdims=True)
    out: Floats = np.where(length > 0.0, total / np.maximum(length, 1e-30), np.repeat(face, 3, axis=0))
    return out.astype(np.float32).reshape(-1, 3, 3)


def _pieces(index: Ints) -> list[Ints]:
    """The triangles of each thing that hangs together in the mesh: a house, a lamp, a crate. Each is simplified as far
    as it goes; a whole cell at once would go only as far as its most delicate piece."""
    count = int(np.max(index)) + 1
    links = (np.ones(2 * len(index), bool), (np.tile(index[:, 0], 2), index[:, 1:].T.reshape(-1)))
    _, label = connected_components(coo_matrix(links, shape=(count, count)), directed=False)
    mine = label[index[:, 0]]
    order = np.argsort(mine, kind="stable")
    return np.split(order, np.flatnonzero(np.diff(mine[order])) + 1)


def _coarsest(
    godot: Godot,
    work: Path,
    position: Floats,
    pieces: list[Piece],
    points: Points,
    point_piece: Ints,
    max_error: float,
) -> tuple[list[Ints], float]:
    """The triangles of the coarsest level of each piece at which the cell and the proxy keep within ``max_error`` of
    each other, and how far the proxy gets. A piece that strays takes its next finer level, down to the source."""
    with ThreadPoolExecutor(1) as pool:  # Godot simplifies meanwhile
        waiting = pool.submit(hlod_bake.Surface, position[np.concatenate([piece.index for piece in pieces])])
        levels = iter(_levels(godot, work, position, [piece.index for piece in pieces if piece.solid]))
        cell = waiting.result()
    choices = [[piece.index, *(next(levels) if piece.solid else [])] for piece in pieces]
    # A solid piece about a pixel large, a bolt or a door handle, may go altogether where the rest is near enough to
    # stand for it. Not a larger one, however near: a road marking is a colour as well as a shape.
    for whole, choice in zip(pieces, choices, strict=True):
        if whole.solid and float(np.linalg.norm(np.ptp(position[whole.index.reshape(-1)], axis=0))) <= 2 * max_error:
            choice.append(whole.index[:0])
    at = np.array([len(choice) - 1 for choice in choices])
    if not any(len(choice[-1]) for choice in choices):  # a cell of crumbs: something must be there to measure against
        at -= 1
    # Few points find most of what strays, and then only the pieces that just changed are looked at again; all points
    # of all pieces have the last word. A piece at its first level is the cell's own triangles, so it is not measured.
    everything = np.ones(len(choices), bool)
    step, open_ = ROUGH_STEP, everything
    while True:
        chosen = [choice[level] for choice, level in zip(choices, at, strict=True)]
        index = np.concatenate(chosen)
        piece = np.repeat(np.arange(len(chosen)), [len(triangles) for triangles in chosen])
        proxy = _points(position[index], (piece, PIECE_POINTS))
        proxy_piece = piece[proxy.triangle]
        worst = np.zeros(len(choices), np.float32)
        for surface, spots, owner in (
            (hlod_bake.Surface(position[index]), points.where, point_piece),
            (cell, proxy.where, proxy_piece),
        ):
            some = np.flatnonzero((open_ & (at > 0))[owner[::step]]) * step
            gap = surface.distances(spots[some], max_error, thorough=step == 1)
            np.maximum.at(worst, owner[some], gap)
        strays = (worst > max_error) & (at > 0)
        if strays.any():
            at[strays] -= 1
            open_ = strays
        elif open_ is not everything or step > 1:
            step, open_ = 1, everything
        else:
            return chosen, float(np.max(gap, initial=0.0))


def _levels(godot: Godot, work: Path, position: Floats, pieces: list[Ints]) -> list[list[Ints]]:
    """Godot's automatic LODs of each piece, finest first."""
    if not pieces:
        return []
    spans, vertices, faces = [], [], []
    for piece in pieces:
        used, renumbered = np.unique(piece, return_inverse=True)
        vertices.append(used)
        faces.append(renumbered.reshape(-1))
        spans.append([len(used), piece.size])
    order = np.concatenate(vertices)
    position[order].astype("<f4").tofile(work / "pieces_position.bin")
    np.concatenate(faces).astype("<i4").tofile(work / "pieces_index.bin")
    (work / "pieces.json").write_text(json.dumps(spans), encoding="utf-8")
    _tool(godot, "simplify", [str(work)])
    flat, start, levels = _ints(work, "levels_index"), 0, []
    for used, counts in zip(vertices, _json(work / "levels.json"), strict=True):
        mine = []
        for count in counts:
            if count:
                mine.append(used[flat[start : start + count]].reshape(-1, 3))
            start += count
        levels.append(mine)
    return levels


def _weld(corners: Floats) -> tuple[Floats, Ints]:
    """An indexed mesh of the corners. Those on the same 0.1 mm are one vertex, whatever their normals and materials, so
    that wall panels placed side by side join and the simplifier can flatten across the seam."""
    grid = np.rint(corners.reshape(-1, 3).astype(np.float64) / 1e-4).astype(np.int64)
    low = grid.min(axis=0)
    spans = (grid.max(axis=0) - low + 1).tolist()
    if spans[0] * spans[1] * spans[2] < 2**63:  # one number for each place sorts many times faster than three
        x, y, z = (grid - low).T
        _, first, index = np.unique((x * spans[1] + y) * spans[2] + z, return_index=True, return_inverse=True)
        kept = grid[first]
    else:
        kept, index = np.unique(grid, axis=0, return_inverse=True)
    return (kept * 1e-4).astype(np.float32), index.reshape(-1, 3)


def _points(triangles: Floats, *owners: tuple[Ints, int]) -> Points:
    """Corners and evenly spread points of the triangles. ``owners`` number what each triangle belongs to, with the
    points such a thing needs: one too small among many to have got them gets as many of its corners."""
    owner, weights = hlod_bake.spread(triangles, CHECK_POINTS // 2)
    corners = triangles.reshape(-1, 3)
    chosen = np.arange(0, len(corners), max(1, len(corners) // (CHECK_POINTS // 2)))
    inner = np.einsum("nk,nkc->nc", weights, triangles[owner]).astype(np.float32)
    more = [chosen]
    for whose, least in owners:
        got = np.bincount(whose[np.concatenate([chosen // 3, owner])], minlength=int(np.max(whose, initial=0)) + 1)
        lacking = np.flatnonzero(np.repeat(got[whose] < least, 3))
        lacking = lacking[np.argsort(whose[lacking // 3], kind="stable")]
        _, start, count = np.unique(whose[lacking // 3], return_index=True, return_counts=True)
        rank = np.arange(len(lacking)) - np.repeat(start, count)
        more.append(lacking[rank % np.repeat(-(-count // least), count) == 0])
    extra = np.concatenate(more)
    return Points(np.concatenate([corners[extra], inner]), np.concatenate([extra // 3, owner]))


def _fit(soup: Soup, points: Points, proxy: Floats, parts: list[str], max_error: float) -> dict[str, Any]:
    """How far the cell is from the saved proxy, which the unwrap may have taken slivers from. Refuses a proxy with a
    part of the cell missing, and to vouch for a part it has no point of."""
    unseen = np.flatnonzero(np.bincount(soup.part[points.triangle], minlength=len(parts)) == 0)
    if len(unseen):
        raise AaaError(
            "hlod_unmeasured",
            f"{len(unseen)} parts of the cell have no point to measure from.",
            parts=[parts[i] for i in unseen[:20]],
        )
    missing = hlod_bake.Surface(proxy).distances(points.where, max_error)
    worst = np.zeros(len(parts), np.float32)
    np.maximum.at(worst, soup.part[points.triangle], missing)
    gone = np.flatnonzero(worst > max_error + ROUNDING_M)
    if len(gone):
        raise AaaError(
            "hlod_incomplete",
            f"Parts of the cell are up to {float(np.max(worst)):.2f} m from the proxy, over {max_error} m.",
            parts=[{"part": parts[i], "distance": round(float(worst[i]), 3)} for i in gone[:20]],
        )
    return {
        "cell_to_proxy_max": round(float(np.max(missing)), 4),
        "cell_to_proxy_p99": round(float(np.quantile(missing, 0.99)), 4),
        "points": len(missing),
        "parts_checked": len(np.unique(soup.part[points.triangle])),
    }


# --- files --------------------------------------------------------------------------------------------------------


def _write_atlas(target: Path, prefix: str, atlas: hlod_bake.Atlas) -> tuple[dict[str, str], list[str]]:
    """Writes the atlas's pictures and their import settings; returns the material's properties and the pictures."""
    covered = atlas.covered
    properties: dict[str, str] = {}
    images: list[str] = []
    pictures: list[tuple[Path, Callable[[], np.ndarray]]] = []
    # VRAM compressed as BC7 or ASTC: BC1's 5 and 6 bit colours turn a flat grey roof green.
    # Roughness and metal do not show that, and BC7 takes Godot ten seconds for a large picture.
    plain = IMPORT.format(mode=2)
    fine = plain.replace("compress/high_quality=false", "compress/high_quality=true")

    def write(kind: str, pixels: Callable[[], np.ndarray]) -> None:
        path = target.with_name(f"{target.name}_{kind}.png")
        pictures.append((path, pixels))
        settings = plain if kind == "orm" else fine
        path.with_name(path.name + ".import").write_text(settings, encoding="utf-8", newline="\n")
        images.append(f"{prefix}_{kind}.png")

    albedo = _srgb_bytes(atlas.albedo)
    holes = covered & np.isin(atlas.group, (CUT_OUT, CUT_OUT_BOTH_SIDES))
    solid = covered & (atlas.alpha > 0.02)
    if holes.any():
        cutoff = hlod_bake.keep_coverage(atlas.alpha[holes])
        alpha = np.rint(np.clip(atlas.alpha, 0.0, 1.0) * 255.0).astype(np.uint8)
        write("albedo", lambda: np.dstack([bleed(albedo, solid), bleed(alpha, covered)]))
        properties["transparency"] = "2"
        properties["alpha_scissor_threshold"] = f"{cutoff:.4g}"
    else:
        write("albedo", lambda: bleed(albedo, solid))
    surface = np.dstack([np.ones_like(atlas.roughness), atlas.roughness, atlas.metallic])
    write("orm", lambda: bleed(np.rint(np.clip(surface, 0.0, 1.0) * 255.0).astype(np.uint8), covered))
    properties["roughness_texture_channel"] = "1"
    if bool((atlas.metallic[covered] > 0.0).any()):
        properties["metallic"] = "1.0"
        properties["metallic_texture_channel"] = "2"
    peak = float(np.max(atlas.emission))
    if peak > 0.0:
        write("emission", lambda: bleed(_srgb_bytes(atlas.emission / peak), covered))
        properties["emission_enabled"] = "true"
        properties["emission_energy_multiplier"] = f"{peak:.6g}"

    def save(some: slice) -> None:
        for path, pixels in pictures[some]:
            Image.fromarray(pixels()).save(path)

    hlod_bake.in_threads(save, len(pictures), 1)
    return properties, images


def _scene(prefix: str, dump: dict[str, Any], properties: dict[str, str]) -> str:
    """The proxy's scene, written by hand: Godot's saver gives resources random ids."""
    glows = "emission_enabled" in properties
    lines = ["[gd_scene format=3]", "", f'[ext_resource type="ArrayMesh" path="{prefix}.res" id="mesh"]']
    kinds = ["albedo", "orm", *(["emission"] if glows else [])]
    lines += [f'[ext_resource type="Texture2D" path="{prefix}_{kind}.png" id="{kind}"]' for kind in kinds]
    lines += ["", '[sub_resource type="StandardMaterial3D" id="material"]']
    lines += [f"{key} = {value}" for key, value in properties.items()]
    lines += ['albedo_texture = ExtResource("albedo")', 'roughness_texture = ExtResource("orm")']
    if "metallic" in properties:
        lines.append('metallic_texture = ExtResource("orm")')
    if glows:
        lines.append('emission_texture = ExtResource("emission")')
    lines += ["texture_filter = 5", "", f'[node name="{dump["name"]}Hlod" type="MeshInstance3D"]']
    if dump["root_transform"]:
        x, y, z = (dump["root_transform"][i : i + 3] for i in (0, 3, 6))
        numbers = [x[0], y[0], z[0], x[1], y[1], z[1], x[2], y[2], z[2], *dump["root_transform"][9:]]
        lines.append(f"transform = Transform3D({', '.join(f'{value:.9g}' for value in numbers)})")
    lines += ['mesh = ExtResource("mesh")', 'surface_material_override/0 = SubResource("material")', ""]
    return "\n".join(lines)
