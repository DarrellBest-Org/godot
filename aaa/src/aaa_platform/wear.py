"""Geometry-driven wear: a scene's shape baked into a small 3D texture that surface shaders read for where dirt,
water and rust go, so wear follows the geometry instead of noise.

``aaa wear <res:// scene>`` dumps the scene's triangles (``gdscripts/wear_dump.gd``), lays them on a voxel grid and
writes one RGBA8 volume per scene, each channel a field in 0..1:

- **R, surfaces nearby** (divided by 4): how many surfaces are close, from the surface area in a Gaussian
  neighbourhood (volumetric obscurance, Loos and Sloan 2010), normalized so a flat wall reads 1 at 0.15 m from
  it. An inside corner reads about 1.7, a three-way corner about 2.1, an outside edge under 0.85. Shaders put
  grime in crevices and chip outside edges. Only surfaces facing open air count (see ``open_air_of``), and skins on
  one another (plaster on brick) count once (see ``one_layer``).
- **G, run-off**: water that gets in where the sky shows (through openings and see-through materials, never
  through solid ones) and runs down along surfaces, fading with the distance it has run. Streaks start at sills,
  openings and leaking edges and stop where the surface turns away.
- **B, rust run-off**: the same flow from metal surfaces, falling straight down (it also drips through air onto
  floors), fading faster.
- **A, sky exposure**: the share of an upward cone of rays that leaves the volume or passes only see-through
  surfaces.

The bake is deterministic (a fixed-seed sampler) and takes seconds. Output: ``<out>.png`` (the slices, one per
voxel layer in Y, laid out in a grid row by row; within a slice rows are Z, columns X), its ``.import``
(Godot's 3D texture importer, lossless) and ``<out>.json`` (origin, size, voxel, stats). The ``AaaWearVolume`` node
(``addons/aaa_render/wear_volume.gd``) hands it to every material whose shader includes
``addons/aaa_render/shaders/wear.gdshaderinc``.
"""

from __future__ import annotations

import json
import math
import re
from pathlib import Path
from typing import TYPE_CHECKING, Any

import numpy as np
from PIL import Image
from scipy import ndimage

from aaa_platform.errors import AaaError

if TYPE_CHECKING:
    from aaa_platform.godot import Godot

SOLID, SEE_THROUGH, METAL = 0, 1, 2
# Surfaces-nearby neighbourhood (sigma) and the distance off the surface shaders sample at, both in meters
# (wear.gdshaderinc uses the same offset). With the offset equal to sigma a flat wall reads 1, an inside corner
# about 1.7, a three-way corner about 2.1 and an outside edge 0.5-0.85; at a much smaller offset an inside
# corner would read like a flat wall (each wall covers only half the neighbourhood there).
NEARBY_SIGMA_M = 0.15
SAMPLE_OFFSET_M = 0.15
# How far water and rust run before they fade to 1/e (meters).
RUNOFF_LENGTH_M = 3.0
RUST_LENGTH_M = 1.6
# A voxel carries run-off when at least this many surfaces are nearby (flat wall = 1 at one voxel).
CARRY_THRESHOLD = 0.45
MAX_VOXELS = 24_000_000
MAX_IMAGE_SIDE = 4096  # the texture budget `aaa validate` holds every image to

IMPORT = """[remap]

importer="3d_texture"
type="CompressedTexture3D"

[params]

compress/mode=0
compress/high_quality=false
compress/lossy_quality=0.7
compress/hdr_compression=1
compress/channel_pack=0
mipmaps/generate=false
mipmaps/limit=-1
slices/horizontal={columns}
slices/vertical={rows}
"""


def bake(godot: Godot, scene: str, out: str | None = None, voxel: float | None = None) -> dict[str, Any]:
    """Bakes the wear volume of ``scene`` to ``out`` (a res:// prefix; default the scene's path + ``_wear``)."""
    settings = godot.settings
    settings.inside_project(scene)
    prefix = out or scene.removesuffix(".tscn") + "_wear"
    if not prefix.startswith("res://"):
        raise AaaError("bad_path", f"The wear volume prefix must be a res:// path, got {prefix!r}.")
    target = settings.inside_project(prefix)
    work = settings.artifacts / "wear" / target.name
    work.mkdir(parents=True, exist_ok=True)
    result = godot.run_tool("wear_dump", [scene, str(work)])
    line = next((line for line in result["lines"] if line.startswith("BUILD WEAR ")), None)
    if line is None:
        raise AaaError(
            "wear_failed", f"The wear dump of {scene} failed.", errors=result["errors"][:20], log=result["log"]
        )
    dump: dict[str, Any] = json.loads(line[len("BUILD WEAR ") :])
    triangles = np.fromfile(work / "triangles.f32", dtype=np.float32).reshape(-1, 3, 3)
    classes = np.fromfile(work / "classes.u8", dtype=np.uint8)
    step = float(voxel if voxel is not None else dump["voxel"])
    volume, stats = compute(triangles, classes, np.array(dump["origin"]), np.array(dump["size"]), step)
    write(volume, target)
    sidecar = {
        "scene": scene,
        "origin": dump["origin"],
        "size": dump["size"],
        "voxel": step,
        "shape_xyz": [int(volume.shape[2]), int(volume.shape[0]), int(volume.shape[1])],
        "triangles": dump["triangles"],
        "per_class": dump["per_class"],
        **stats,
    }
    target.with_name(target.name + ".json").write_text(json.dumps(sidecar, indent=2) + "\n", encoding="utf-8")
    return {**sidecar, "texture": prefix + ".png", "volume_node": dump["volume_node"], "log": result["log"]}


def compute(
    triangles: np.ndarray, classes: np.ndarray, origin: np.ndarray, size: np.ndarray, voxel: float
) -> tuple[np.ndarray, dict[str, Any]]:
    """The volume as uint8 [y, z, x, rgba] and its stats. Pure numpy: tests call it on synthetic geometry."""
    if voxel <= 0.0:
        raise AaaError("bad_argument", "The voxel size must be positive.")
    shape = tuple(max(1, math.ceil(float(s) / voxel)) for s in (size[1], size[2], size[0]))  # y, z, x
    if math.prod(shape) > MAX_VOXELS or slice_grid(*shape) is None:
        raise AaaError("too_large", f"A {voxel} m voxel gives a {shape} grid; use a larger voxel or a smaller box.")
    # Two passes: the first finds the open air (air connected to the box's sides: the rooms, through their
    # openings, and the outdoors); the second counts only surfaces that face it. Faces sealed inside geometry
    # (the end caps where two wall modules butt together, the backs of tiles) would otherwise read as crevices
    # and put a grime seam at every module joint.
    raw = splat(triangles[classes != SEE_THROUGH], origin, voxel, shape)
    open_air = open_air_of(raw > 0.15)
    area = {
        kind: splat(triangles[classes == kind], origin, voxel, shape, open_air) for kind in (SOLID, SEE_THROUGH, METAL)
    }
    opaque = area[SOLID] + area[METAL]

    layers = one_layer(triangles[classes != SEE_THROUGH], origin, voxel, shape, open_air)
    sigma = NEARBY_SIGMA_M / voxel
    offset = SAMPLE_OFFSET_M / voxel
    flat = math.exp(-(offset**2) / (2.0 * sigma * sigma)) / (math.sqrt(2.0 * math.pi) * sigma)
    nearby = ndimage.gaussian_filter(layers, sigma, mode="constant") / flat

    solid = opaque > 0.15  # a sheet's own voxels
    # Walls and roofs are thickened so no ray slips through a diagonal seam; metal is not: window frames, mullions
    # and grilles are thin, and thickening them would close every window to the sky.
    sky = sky_exposure(ndimage.binary_dilation(area[SOLID] > 0.15) | (area[METAL] > 0.15))
    # Water and rust run along surfaces and through air, never through a solid: the flow stops at blocked voxels.
    carries = (nearby >= CARRY_THRESHOLD) & ~solid
    # A sill or a wall face just under an opening sees only a slice of the sky, yet takes all the rain that comes
    # through: the source is the sky share scaled up (a tenth of the sky through a window is already a wet wall).
    wet = np.clip(2.5 * sky, 0.0, 1.0)
    runoff = flow_down(wet * carries, carries, math.exp(-voxel / RUNOFF_LENGTH_M))
    runoff = ndimage.gaussian_filter(runoff, (0.0, 0.6, 0.6))
    metal_near = np.clip(ndimage.gaussian_filter(area[METAL], 1.0, mode="constant") / (flat * 0.5), 0.0, 1.0)
    rust = flow_down(metal_near, ~solid | (metal_near > 0.0), math.exp(-voxel / RUST_LENGTH_M))

    channels = [np.clip(nearby / 4.0, 0.0, 1.0), np.clip(runoff, 0.0, 1.0), np.clip(rust, 0.0, 1.0), sky]
    volume = np.stack([np.round(c * 255.0).astype(np.uint8) for c in channels], axis=-1)
    near_surface = (nearby >= CARRY_THRESHOLD) & ~solid  # where shaders read: off the surfaces, not inside them
    stats = {
        "near_surface_voxels": int(near_surface.sum()),
        "mean_runoff_near_surfaces": round(float(runoff[near_surface].mean()) if near_surface.any() else 0.0, 4),
        "mean_rust_near_surfaces": round(float(rust[near_surface].mean()) if near_surface.any() else 0.0, 4),
        "mean_sky_near_surfaces": round(float(sky[near_surface].mean()) if near_surface.any() else 0.0, 4),
        "crevice_share": round(float((nearby[near_surface] > 1.6).mean()) if near_surface.any() else 0.0, 4),
    }
    return volume, stats


def open_air_of(solid: np.ndarray) -> np.ndarray:
    """Air voxels connected (face to face) to the sides of the box. Pockets sealed inside geometry are left out.
    A box with no opening to its sides at all keeps its largest air pocket instead."""
    labels, count = ndimage.label(~solid)
    if count == 0:
        return np.zeros_like(solid)
    sides = np.concatenate([labels[[0, -1]].ravel(), labels[:, [0, -1]].ravel(), labels[:, :, [0, -1]].ravel()])
    touching = np.unique(sides[sides > 0])
    if len(touching) == 0:
        touching = np.array([np.argmax(np.bincount(labels.ravel())[1:]) + 1])
    out: np.ndarray = np.isin(labels, touching)
    return out


def one_layer(
    triangles: np.ndarray, origin: np.ndarray, voxel: float, shape: tuple[int, ...], open_air: np.ndarray
) -> np.ndarray:
    """``splat``, with skins that lie on one another counted once: plaster 3 cm in front of its brick is one wall, not
    an inside corner. The surfaces are split by the way they face (six ways); in each column of voxels along that way,
    what faces the same way within a voxel either side shares the area of a single sheet."""
    normals = np.cross(triangles[:, 1] - triangles[:, 0], triangles[:, 2] - triangles[:, 0]).astype(np.float64)
    normals /= np.maximum(np.linalg.norm(normals, axis=1, keepdims=True), 1e-12)
    axis = np.abs(normals).argmax(axis=1)
    along = normals[np.arange(len(normals)), axis]
    total = np.zeros(shape, dtype=np.float64)
    for xyz_axis, grid_axis in ((0, 2), (1, 0), (2, 1)):  # the grid is y, z, x
        for sign in (-1.0, 1.0):
            chosen = (axis == xyz_axis) & (along * sign > 0.0)
            if not chosen.any():
                continue
            area = splat(triangles[chosen], origin, voxel, shape, open_air)
            # Slanted sheets hold more area per column than level ones, so the measure is the area seen along the axis.
            seen = splat(triangles[chosen], origin, voxel, shape, open_air, np.abs(along[chosen]))
            sheets = ndimage.convolve1d(seen, np.ones(3), axis=grid_axis, mode="constant")
            across = [0.0 if a == grid_axis else 1.0 for a in range(3)]  # evens out the sampling noise
            sheets = ndimage.gaussian_filter(sheets, across, mode="nearest")
            total += area / np.maximum(sheets, 1.0)
    return total


def splat(
    triangles: np.ndarray,
    origin: np.ndarray,
    voxel: float,
    shape: tuple[int, ...],
    open_air: np.ndarray | None = None,
    scale: np.ndarray | None = None,
) -> np.ndarray:
    """Surface area per voxel, in units of voxel faces (a flat sheet sums to 1 across its thickness). Each
    triangle is sampled at about three points per voxel side and each point's share of the area is spread
    trilinearly over its eight voxels, so a surface counts the same wherever it falls on the grid. With
    ``open_air``, a point counts only if open air lies within two voxels of it along its triangle's normal,
    on either side. ``scale`` multiplies each triangle's area."""
    grid = np.zeros(math.prod(shape), dtype=np.float64)
    if len(triangles) == 0:
        return grid.reshape(shape)
    a, b, c = triangles[:, 0].astype(np.float64), triangles[:, 1].astype(np.float64), triangles[:, 2].astype(np.float64)
    areas = 0.5 * np.linalg.norm(np.cross(b - a, c - a), axis=1)
    spacing = voxel / 3.0
    counts = np.clip(np.ceil(areas / (spacing * spacing)).astype(np.int64), 1, 200_000)
    rng = np.random.default_rng(0)  # fixed: the same scene gives the same bytes
    owner = np.repeat(np.arange(len(triangles)), counts)
    u, v = rng.random(len(owner)), rng.random(len(owner))
    fold = u + v > 1.0
    u[fold], v[fold] = 1.0 - u[fold], 1.0 - v[fold]
    points = a[owner] + (b - a)[owner] * u[:, None] + (c - a)[owner] * v[:, None]
    weights = areas[owner] / counts[owner] / (voxel * voxel)
    if scale is not None:
        weights = weights * scale[owner]
    if open_air is not None:
        normals = np.cross(b - a, c - a)
        normals /= np.maximum(np.linalg.norm(normals, axis=1, keepdims=True), 1e-12)
        faces_air = np.zeros(len(points), dtype=bool)
        for reach in (-2.0, -1.0, 1.0, 2.0):
            probe = np.floor((points + normals[owner] * reach * voxel - origin) / voxel).astype(np.int64)[:, [1, 2, 0]]
            inside = np.all((probe >= 0) & (probe < np.array(shape)), axis=1)
            hit = np.zeros(len(points), dtype=bool)
            hit[inside] = open_air[tuple(probe[inside].T)]
            faces_air |= hit | ~inside  # past the box's side is open
        weights = weights * faces_air
    cell = (points - origin) / voxel - 0.5  # voxel centres sit at half steps
    xyz = cell[:, [1, 2, 0]]  # y, z, x
    base = np.floor(xyz).astype(np.int64)
    frac = xyz - base
    dims = np.array(shape)
    for corner in range(8):
        offset = np.array([(corner >> 2) & 1, (corner >> 1) & 1, corner & 1])
        index = base + offset
        share = np.prod(np.where(offset == 1, frac, 1.0 - frac), axis=1) * weights
        inside = np.all((index >= 0) & (index < dims), axis=1)
        flat_index = np.ravel_multi_index(index[inside].T, shape)
        grid += np.bincount(flat_index, weights=share[inside], minlength=grid.size)
    return grid.reshape(shape)


def sky_directions() -> list[tuple[float, float]]:
    """Per-layer (x, z) steps of the upward rays: straight up, then rings at 35 and 60 degrees off vertical."""
    directions = [(0.0, 0.0)]
    for tilt in (35.0, 60.0):
        reach = math.tan(math.radians(tilt))
        directions += [(reach * math.cos(k * math.pi / 4), reach * math.sin(k * math.pi / 4)) for k in range(8)]
    return directions


def sky_exposure(blocked: np.ndarray) -> np.ndarray:
    """Share of upward rays from each voxel that leave the grid without crossing a blocked voxel."""
    ny, nz, nx = blocked.shape
    directions = sky_directions()
    total = np.zeros(blocked.shape, dtype=np.float64)
    for dx, dz in directions:
        clear = np.ones(blocked.shape, dtype=bool)
        for k in range(1, ny):
            oz, ox = round(k * dz), round(k * dx)
            if abs(oz) >= nz or abs(ox) >= nx:
                break
            clear[: ny - k] &= ~shifted(blocked[k:], oz, ox)
            if not clear.any():
                break
        total += clear
    return total / len(directions)


def shifted(layers: np.ndarray, oz: int, ox: int) -> np.ndarray:
    """``out[y, z, x] = layers[y, z + oz, x + ox]``, False where that falls outside (open sky past the box)."""
    out = np.zeros_like(layers)
    nz, nx = layers.shape[1], layers.shape[2]
    zs, zd = (slice(oz, nz), slice(0, nz - oz)) if oz >= 0 else (slice(0, nz + oz), slice(-oz, nz))
    xs, xd = (slice(ox, nx), slice(0, nx - ox)) if ox >= 0 else (slice(0, nx + ox), slice(-ox, nx))
    out[:, zd, xd] = layers[:, zs, xs]
    return out


def flow_down(source: np.ndarray, carries: np.ndarray, keep: float) -> np.ndarray:
    """What runs down from ``source``: each layer keeps the larger of its own source and ``keep`` times the layer
    above, but only where ``carries`` (water runs along surfaces and stops where they end)."""
    flow = source.astype(np.float64).copy()
    for y in range(flow.shape[0] - 2, -1, -1):
        flow[y] = np.where(carries[y], np.maximum(flow[y], flow[y + 1] * keep), flow[y])
    return flow


def slice_grid(ny: int, nz: int, nx: int) -> tuple[int, int] | None:
    """Columns and rows of the image that holds ``ny`` slices of ``nz`` x ``nx``, no side over ``MAX_IMAGE_SIDE``; None
    if they do not fit. The fewest spare slices win, then the squarest image."""
    most_columns, most_rows = MAX_IMAGE_SIDE // nx, MAX_IMAGE_SIDE // nz
    grids = [(columns, math.ceil(ny / columns)) for columns in range(1, min(most_columns, ny) + 1)]
    fitting = [grid for grid in grids if grid[1] <= most_rows]
    return min(fitting, key=lambda g: (g[0] * g[1], max(g[0] * nx, g[1] * nz)), default=None)


def write(volume: np.ndarray, target: Path) -> None:
    """The slices as one PNG (Y layers from the bottom up, in a grid read row by row) and its import file. Godot reads
    every cell of the grid as a layer, so spare cells repeat the top layer. ``AaaWearVolume`` takes its extent from the
    texture, so they lie above the box and move nothing."""
    ny, nz, nx, _ = volume.shape
    grid = slice_grid(ny, nz, nx)
    if grid is None:
        raise AaaError("too_large", f"{ny} slices of {nx} x {nz} do not fit an image of {MAX_IMAGE_SIDE} px a side.")
    columns, rows = grid
    layers = np.concatenate([volume, np.repeat(volume[-1:], columns * rows - ny, axis=0)])
    sheet = layers.reshape(rows, columns, nz, nx, 4).transpose(0, 2, 1, 3, 4).reshape(rows * nz, columns * nx, 4)
    png = target.with_name(target.name + ".png")  # not with_suffix: a prefix may have a dot ("hall.scn_wear")
    png.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(sheet, "RGBA").save(png)
    settings = png.with_name(png.name + ".import")
    if settings.is_file():  # keep Godot's uid and paths; only the slice counts can change
        text = settings.read_text(encoding="utf-8")
        text = re.sub(r"(?m)^slices/horizontal=\d+$", f"slices/horizontal={columns}", text)
        text = re.sub(r"(?m)^slices/vertical=\d+$", f"slices/vertical={rows}", text)
        settings.write_text(text, encoding="utf-8")
    else:
        settings.write_text(IMPORT.format(columns=columns, rows=rows), encoding="utf-8")
