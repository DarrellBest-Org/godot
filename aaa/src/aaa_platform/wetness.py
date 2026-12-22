"""Standing water: where rain collects on a scene's level floors, so puddles sit in real low spots.

``aaa wetness <res:// scene>`` dumps the scene's triangles (``gdscripts/wear_dump.gd``, shared with ``aaa wear``) and
solves one map per ``AaaWetnessMap`` node (``addons/aaa_water/wetness_map.gd``), each a level floor area:

1. **Floor**: the height of the near-level triangles within 0.15 m of the plane, plus settlement (seeded smooth noise;
   real slabs undulate by millimetres, modelled ones are flat) and the fall towards a drain. Every cell is floor, wall
   (solid geometry crossing 5 cm above the plane) or void (no floor: a pool's edge). Walls hold water, voids drain it.
2. **Rain**: the share of the sky each cell sees past roofs and walls, plus a small base for drips and splashes.
3. **Standing water**: every cell drains to a depression; depressions form a tree by the saddles between them (the
   fill-spill-merge scheme of Barnes, Callaghan and Wickert, 2021, on basins instead of cells). Each fills with the
   rain that reaches it, and what does not fit spills over the lowest saddle into the next one or over an open edge.
   Volume is conserved. ``rainfall`` 1 brings as much water as all depressions hold.

The map is RGBA8, one texel per cell, columns world X and rows world Z:

- **R, fine clearance**: water level minus floor height, -8..+8 mm as 0..1.
- **G, coarse clearance**: the same, -40..+120 mm as 0..1.
- **B, soak**: how much rain falls or splashes here, standing water or not.
- **A, silt**: settled mud, where water stands deepest and along walls and obstacles.

Clearance is positive under water, 0 at the shoreline and never positive on dry floor. Outside a puddle it follows the
nearest puddle's level and falls off further away, so shaders get damp edges and tide rings from it.

Deterministic: the same scene and seed give the same bytes. Output: ``<out>_<node_name>.png`` per node with its
``.import`` (lossless, mipmaps) and one ``<out>.json``.
"""

from __future__ import annotations

import json
import math
import re
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any

import numpy as np
from PIL import Image
from scipy import ndimage

from aaa_platform import wear
from aaa_platform.errors import AaaError

if TYPE_CHECKING:
    from aaa_platform.godot import Godot

FLOOR, WALL, VOID = 0, 1, 2
# Clearance ranges of the R and G channels, meters at 0 and at 1 (wetness_map.gd holds the same numbers).
FINE_RANGE_M = (-0.008, 0.008)
COARSE_RANGE_M = (-0.04, 0.12)
FLOOR_BAND_M = 0.15  # surfaces this close to the plane are its floor
FLOOR_MIN_NORMAL_Y = 0.7  # and no steeper than 45 degrees
# Steep surfaces crossing this height above the plane are walls and obstacles; lower ones are bumps in the floor.
# Not a round number, so the cut does not run through modelled vertices.
WALL_CUT_M = 0.0503
SOLID_MAX_HALF_WIDTH_M = 1.0  # an outline wider than this around a floor is a room, not a solid object
SEAM_M = 0.04  # gaps up to about twice this between floor modules, or floor and wall, are not drains
MARGIN_M = 0.3  # solved around the area too, to see what lies just past its border
SKY_VOXEL_M = 0.15
SKY_MARGIN_M = 6.0
SKY_TILTS_DEG = (15.0, 30.0, 45.0, 60.0, 72.0)
SKY_AZIMUTHS = 16
BASE_RAIN = 0.05  # reaches every cell, on the scale where open sky is 1: drips, splashes, seepage
SPLASH_SIGMA_M = 0.25
# Water shallower than this at its deepest, or on less floor than this, is a film: it dampens, it is no puddle.
FILM_DEPTH_M = 0.0003
FILM_AREA_M2 = 0.004
# Past the shoreline clearance is at most -SHORE_FALL times the distance, and beyond DAMP_REACH_M it also loses
# DRY_FALL per meter (meters per meter).
SHORE_FALL = 0.002
DAMP_REACH_M = 0.5
DRY_FALL = 0.004
LEVEL_BLEND_STEPS = 100
SILT_DEPTH_M = 0.006
SILT_WALL_M = 0.06
MAX_CELLS = 6_000_000
MAX_SKY_VOXELS = 8_000_000

IMPORT = """[remap]

importer="texture"
type="CompressedTexture2D"

[params]

compress/mode=0
compress/high_quality=false
compress/lossy_quality=0.7
compress/hdr_compression=1
compress/normal_map=0
compress/channel_pack=0
mipmaps/generate=true
mipmaps/limit=-1
roughness/mode=0
process/fix_alpha_border=false
process/premult_alpha=false
process/normal_map_invert_y=false
process/hdr_as_srgb=false
process/size_limit=0
detect_3d/compress_to=0
"""


@dataclass(frozen=True)
class Area:
    """One level floor to solve: an AaaWetnessMap's settings. ``centre`` lies on the floor plane."""

    centre: tuple[float, float, float]
    size: tuple[float, float]
    cell: float = 0.02
    settlement_mm: float = 9.0
    settlement_scale_m: float = 2.6
    fall: tuple[float, float] = (0.0, 0.0)
    rainfall: float = 0.6
    seed: int = 0

    def check(self) -> None:
        numbers = (*self.centre, *self.size, self.cell, self.settlement_mm, self.settlement_scale_m, *self.fall)
        if not all(math.isfinite(n) for n in (*numbers, self.rainfall)):
            raise AaaError("bad_argument", "The wetness area's numbers must be finite.")
        if min(self.size) <= 0.0 or self.cell <= 0.0 or self.settlement_scale_m <= 0.0:
            raise AaaError("bad_argument", "size, cell and settlement_scale_m must be positive.")
        if self.settlement_mm < 0.0:
            raise AaaError("bad_argument", "settlement_mm must not be negative.")
        if not 0.0 <= self.rainfall <= 1.5:
            raise AaaError("bad_argument", f"rainfall must be 0..1.5, got {self.rainfall}.")
        if self.seed < 0:
            raise AaaError("bad_argument", "seed must not be negative.")
        nz, nx = self.shape
        if nz * nx > MAX_CELLS or max(nz, nx) > 8192:
            raise AaaError("too_large", f"A {self.cell} m cell gives a {nx} x {nz} map; use a larger cell.")

    @property
    def shape(self) -> tuple[int, int]:
        """Rows (Z) and columns (X). An area a rounding error over whole cells does not get an extra one."""
        return (
            max(1, math.ceil(self.size[1] / self.cell - 1e-4)),
            max(1, math.ceil(self.size[0] / self.cell - 1e-4)),
        )


@dataclass(frozen=True)
class Water:
    """A solved floor. ``level`` is the water surface's height per cell (-inf where dry), ``puddle`` numbers the
    connected pools from 1 (0 dry). Volumes are in height units times cells: rain on the floor, what stands and what
    ran off over open edges."""

    level: np.ndarray
    puddle: np.ndarray
    rained: float
    standing: float
    drained: float


def bake(godot: Godot, scene: str, out: str | None = None) -> dict[str, Any]:
    """Solves every AaaWetnessMap of ``scene`` to ``out`` (a res:// prefix; default the scene's path +
    ``_wetness``)."""
    settings = godot.settings
    settings.inside_project(scene)
    prefix = out or scene.removesuffix(".tscn") + "_wetness"
    if not prefix.startswith("res://"):
        raise AaaError("bad_path", f"The wetness map prefix must be a res:// path, got {prefix!r}.")
    target = settings.inside_project(prefix)
    work = settings.artifacts / "wetness" / target.name
    work.mkdir(parents=True, exist_ok=True)
    result = godot.run_tool("wear_dump", [scene, str(work)])
    line = next((line for line in result["lines"] if line.startswith("BUILD WEAR ")), None)
    if line is None:
        raise AaaError(
            "wetness_failed", f"The triangle dump of {scene} failed.", errors=result["errors"][:20], log=result["log"]
        )
    nodes: list[dict[str, Any]] = json.loads(line[len("BUILD WEAR ") :])["wetness_maps"]
    if not nodes:
        raise AaaError("no_wetness_map", f"{scene} has no AaaWetnessMap node to say which floor to solve.")
    names = [snake_case(node["name"]) for node in nodes]
    if len(set(names)) != len(names):
        raise AaaError("bad_scene", f"The AaaWetnessMap nodes of {scene} need different names, got {names}.")
    areas = []
    for node in nodes:
        if not node["level"]:
            raise AaaError("bad_scene", f"AaaWetnessMap {node['node']} is rotated or scaled; it must not be.")
        x, y, z = node["centre"]
        areas.append(
            Area(
                centre=(x, y, z),
                size=(node["size"][0], node["size"][1]),
                cell=node["cell"],
                settlement_mm=node["settlement_mm"],
                settlement_scale_m=node["settlement_scale_m"],
                fall=(node["fall"][0], node["fall"][1]),
                rainfall=node["rainfall"],
                seed=int(node["seed"]),
            )
        )
        areas[-1].check()  # all of them, before the first one is written
    triangles = np.fromfile(work / "triangles.f32", dtype=np.float32).reshape(-1, 3, 3)
    classes = np.fromfile(work / "classes.u8", dtype=np.uint8)
    mirrored = np.fromfile(work / "mirrored.u8", dtype=np.uint8) != 0
    maps = {}
    for node, name, area in zip(nodes, names, areas, strict=True):
        image, stats = compute(triangles, classes, area, mirrored)
        write(image, target.with_name(f"{target.name}_{name}.png"))
        maps[name] = {
            "node": node["node"],
            "texture": f"{prefix}_{name}.png",
            "centre": list(area.centre),
            "size": list(area.size),
            "cell": area.cell,
            "shape_xz": [image.shape[1], image.shape[0]],
            "settlement_mm": area.settlement_mm,
            "settlement_scale_m": area.settlement_scale_m,
            "fall": list(area.fall),
            "rainfall": area.rainfall,
            "seed": area.seed,
            **stats,
        }
    sidecar = {"scene": scene, "maps": maps}
    target.with_name(target.name + ".json").write_text(json.dumps(sidecar, indent=2) + "\n", encoding="utf-8")
    return {**sidecar, "log": result["log"]}


def snake_case(name: str) -> str:
    """``DeckMap2`` to ``deck_map2``; anything else than letters and digits becomes an underscore."""
    split = re.sub(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", "_", name)
    return re.sub(r"[^a-z0-9]+", "_", split.lower()).strip("_") or "map"


def compute(
    triangles: np.ndarray, classes: np.ndarray, area: Area, mirrored: np.ndarray | None = None
) -> tuple[np.ndarray, dict[str, Any]]:
    """The map as uint8 [z, x, rgba] and its stats. Pure numpy: tests call it on synthetic geometry."""
    area.check()
    solid = classes != wear.SEE_THROUGH
    height, state = floor_of(
        triangles[solid], area, mirrored[solid] if mirrored is not None else np.zeros(int(solid.sum()), dtype=bool)
    )
    pad = _margin(area)
    inner = (slice(pad, height.shape[0] - pad), slice(pad, height.shape[1] - pad))
    # Floor that only exists in the margin (the slab showing behind a wall) is not this map's business.
    labels, count = ndimage.label(state == FLOOR)
    kept = np.zeros(count + 1, dtype=bool)
    kept[np.unique(labels[inner])] = True
    state[(state == FLOOR) & ~kept[labels]] = WALL
    floor = state == FLOOR
    if not floor.any():
        raise AaaError("no_floor", f"No floor within {FLOOR_BAND_M} m of the plane y = {area.centre[1]:g} in the area.")

    z, x = _cell_centres(area, height.shape)
    height = height + settlement(x, z, area) - (area.fall[0] * x + area.fall[1] * z)
    open_sky = sky_openness(triangles[solid], classes[solid], area, height.shape)
    soak = _blur_within(1.0 - (1.0 - open_sky) ** 2, floor, SPLASH_SIGMA_M / area.cell)
    water = solve(height, state, BASE_RAIN + open_sky, area.rainfall)
    clearance = clearance_of(height, state, water, area.cell)
    silt = silt_of(state, clearance, soak, area.cell)

    clearance, soak, silt = clearance[inner], soak[inner], silt[inner]
    floor, puddle = floor[inner], water.puddle[inner]
    image = np.stack(
        [_byte(clearance, *FINE_RANGE_M), _byte(clearance, *COARSE_RANGE_M), _byte(soak, 0, 1), _byte(silt, 0, 1)],
        axis=-1,
    )
    wet = (clearance > 0.0) & floor
    liters = area.cell**2 * 1000.0
    stats = {
        "floor_share": round(float(floor.mean()), 4),
        "puddles": len(np.unique(puddle[wet])),
        "wet_share": round(float(wet.sum() / max(1, floor.sum())), 4),
        "deepest_mm": round(float(clearance[wet].max()) * 1000.0 if wet.any() else 0.0, 2),
        "mean_soak": round(float(soak[floor].mean()) if floor.any() else 0.0, 4),
        "rained_l": round(water.rained * liters, 3),
        "standing_l": round(water.standing * liters, 3),
        "drained_l": round(water.drained * liters, 3),
    }
    return image, stats


def decode_clearance(image: np.ndarray) -> np.ndarray:
    """Clearance in meters from a map's bytes: the fine channel where it is in range, the coarse one elsewhere."""
    fine = image[..., 0].astype(np.float64) / 255.0
    coarse = image[..., 1].astype(np.float64) / 255.0
    lo, hi = FINE_RANGE_M
    coarse_lo, coarse_hi = COARSE_RANGE_M
    in_range = (image[..., 0] > 0) & (image[..., 0] < 255)
    out: np.ndarray = np.where(in_range, lo + fine * (hi - lo), coarse_lo + coarse * (coarse_hi - coarse_lo))
    return out


def _byte(values: np.ndarray, lo: float, hi: float) -> np.ndarray:
    out: np.ndarray = np.round(np.clip((values - lo) / (hi - lo), 0.0, 1.0) * 255.0).astype(np.uint8)
    return out


def _margin(area: Area) -> int:
    return math.ceil(MARGIN_M / area.cell)


def _cell_centres(area: Area, shape: tuple[int, ...]) -> tuple[np.ndarray, np.ndarray]:
    """Z (as a column) and X (as a row) of the padded grid's cell centres, meters from the area's centre."""
    pad = _margin(area)
    z = (np.arange(shape[0]) - pad + 0.5) * area.cell - area.size[1] / 2.0
    x = (np.arange(shape[1]) - pad + 0.5) * area.cell - area.size[0] / 2.0
    return z[:, None], x[None, :]


# --- the floor ---------------------------------------------------------------------------------------------------


def floor_of(triangles: np.ndarray, area: Area, mirrored: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Height above the plane (meters, 0 where there is none) and FLOOR, WALL or VOID per cell of the area plus its
    margin."""
    pad = _margin(area)
    shape = (area.shape[0] + 2 * pad, area.shape[1] + 2 * pad)
    corner = np.array(
        [
            area.centre[0] - area.size[0] / 2.0 - pad * area.cell,
            area.centre[1],
            area.centre[2] - area.size[1] / 2.0 - pad * area.cell,
        ]
    )
    local = triangles.astype(np.float64) - corner  # x and z in meters from the padded grid's corner, y from the plane
    normals = np.cross(local[:, 1] - local[:, 0], local[:, 2] - local[:, 0])
    normals[mirrored] *= -1.0
    length = np.linalg.norm(normals, axis=1)
    level = np.abs(normals[:, 1]) >= FLOOR_MIN_NORMAL_Y * length
    level &= length > 0.0
    low, high = local[:, :, 1].min(axis=1), local[:, :, 1].max(axis=1)

    height = _top_surface(local[level & (low <= FLOOR_BAND_M) & (high >= -FLOOR_BAND_M)], area.cell, shape)
    cut = ~level & (low < WALL_CUT_M) & (high > WALL_CUT_M)
    solid = _solids(local[cut], normals[cut], np.isfinite(height), area.cell, shape)

    reach = max(1, round(SEAM_M / area.cell))
    known = np.isfinite(height)
    seams = _closed(known, reach) & ~known & ~solid
    if seams.any():
        nearest = ndimage.distance_transform_edt(~known, return_distances=False, return_indices=True)
        height[seams] = height[tuple(nearest)][seams]
        known |= seams
    solid |= _closed(known | solid, reach) & ~known  # a crack between the floor's end and the wall's face
    state = np.where(solid, WALL, np.where(known, FLOOR, VOID)).astype(np.uint8)
    # Rounded to a micrometer: float32 corners make pits below that in a flat floor.
    return np.where(known, np.round(height, 6), 0.0), state


def _closed(mask: np.ndarray, reach: int) -> np.ndarray:
    """Binary closing by a square, with nothing past the border."""
    square = np.ones((3, 3), dtype=bool)
    grown = ndimage.binary_dilation(np.pad(mask, reach), square, iterations=reach)
    out: np.ndarray = mask | ndimage.binary_erosion(grown, square, iterations=reach)[reach:-reach, reach:-reach]
    return out


def _top_surface(triangles: np.ndarray, cell: float, shape: tuple[int, int]) -> np.ndarray:
    """The highest surface within the floor band at each cell centre, -inf where none covers it."""
    out = np.full(shape[0] * shape[1], -np.inf)
    a, b, c = triangles[:, 0], triangles[:, 1], triangles[:, 2]
    det = (b[:, 0] - a[:, 0]) * (c[:, 2] - a[:, 2]) - (c[:, 0] - a[:, 0]) * (b[:, 2] - a[:, 2])
    first = np.ceil(triangles[:, :, [2, 0]].min(axis=1) / cell - 0.5 - 1e-6)
    last = np.floor(triangles[:, :, [2, 0]].max(axis=1) / cell - 0.5 + 1e-6)
    first = np.clip(first, 0, None).astype(np.int64)
    last = np.minimum(last, np.array(shape) - 1).astype(np.int64)
    spans = last - first + 1
    used = np.flatnonzero((spans > 0).all(axis=1) & (np.abs(det) > 1e-12))
    counts = spans[used, 0] * spans[used, 1]
    batch = np.cumsum(counts) // 2_000_000  # so a scene of large triangles does not need all its cells in memory
    for part in np.unique(batch):
        members, size = used[batch == part], counts[batch == part]
        owner = np.repeat(members, size)
        step = np.arange(len(owner)) - np.repeat(np.cumsum(size) - size, size)
        row = first[owner, 0] + step // spans[owner, 1]
        col = first[owner, 1] + step % spans[owner, 1]
        dx, dz = (col + 0.5) * cell - a[owner, 0], (row + 0.5) * cell - a[owner, 2]
        u = (dx * (c - a)[owner, 2] - dz * (c - a)[owner, 0]) / det[owner]
        v = (dz * (b - a)[owner, 0] - dx * (b - a)[owner, 2]) / det[owner]
        y = a[owner, 1] + u * (b - a)[owner, 1] + v * (c - a)[owner, 1]
        hit = (u >= -1e-6) & (v >= -1e-6) & (u + v <= 1.0 + 1e-6) & (np.abs(y) <= FLOOR_BAND_M)
        np.maximum.at(out, row[hit] * shape[1] + col[hit], y[hit])
    return out.reshape(shape)


def _solids(
    triangles: np.ndarray, normals: np.ndarray, has_floor: np.ndarray, cell: float, shape: tuple[int, int]
) -> np.ndarray:
    """Cells inside walls, columns and objects: the outlines where steep surfaces cross the cut height, and what
    they enclose when it is the inside of something (its faces point away from it) rather than a room."""
    lines = np.zeros(shape, dtype=bool)
    if len(triangles) == 0:
        return lines
    ends = _cut_segments(triangles, WALL_CUT_M) / cell  # [n, 2 ends, (x, z)]
    counts = np.ceil(np.abs(ends[:, 1] - ends[:, 0]).max(axis=1) * 4.0).astype(np.int64) + 1
    owner = np.repeat(np.arange(len(ends)), counts)
    along = (np.arange(len(owner)) - np.repeat(np.cumsum(counts) - counts, counts)) / np.maximum(counts[owner] - 1, 1)
    points = np.floor(ends[owner, 0] + (ends[owner, 1] - ends[owner, 0]) * along[:, None]).astype(np.int64)
    inside = (points >= 0).all(axis=1) & (points[:, 0] < shape[1]) & (points[:, 1] < shape[0])
    lines[points[inside, 1], points[inside, 0]] = True

    # How many outlines surround each cell, counted along its row: +1 where a row enters a solid, -1 where it leaves.
    # Godot's front faces run clockwise, so the cross product of a triangle's edges points into the solid.
    z0, z1 = ends[:, :, 1].min(axis=1), ends[:, :, 1].max(axis=1)
    first = np.clip(np.ceil(z0 - 0.5), 0, shape[0]).astype(np.int64)
    end = np.clip(np.ceil(z1 - 0.5), 0, shape[0]).astype(np.int64)
    rows = np.maximum(end - first, 0)
    owner = np.repeat(np.arange(len(ends)), rows)
    row = first[owner] + np.arange(len(owner)) - np.repeat(np.cumsum(rows) - rows, rows)
    t = (row + 0.5 - ends[owner, 0, 1]) / (ends[owner, 1, 1] - ends[owner, 0, 1])
    crossing = ends[owner, 0, 0] + t * (ends[owner, 1, 0] - ends[owner, 0, 0])
    col = np.clip(np.ceil(crossing - 0.5), 0, shape[1]).astype(np.int64)
    winding = np.zeros((shape[0], shape[1] + 1))
    np.add.at(winding, (row, col), np.sign(normals[owner, 0]))
    winding = np.cumsum(winding, axis=1)[:, :-1]

    # Decided per enclosed region by its mean, so an open mesh's stray row does not count.
    labels, count = ndimage.label(~lines)
    if count == 0:
        return lines
    index = np.arange(1, count + 1)
    half_width = ndimage.maximum(ndimage.distance_transform_edt(np.pad(~lines, 1))[1:-1, 1:-1], labels, index) * cell
    surrounded = np.asarray(ndimage.mean(winding, labels, index)) > 0.5
    floored = np.asarray(ndimage.mean(has_floor, labels, index)) > 0.5
    border = np.unique(np.concatenate([labels[[0, -1]].ravel(), labels[:, [0, -1]].ravel()]))
    pocket = half_width <= 2.0 * cell
    pocket[border[border > 0] - 1] = False
    filled = np.concatenate([[False], (surrounded & ((half_width <= SOLID_MAX_HALF_WIDTH_M) | ~floored)) | pocket])
    out: np.ndarray = lines | filled[labels]
    return out


def _cut_segments(triangles: np.ndarray, height: float) -> np.ndarray:
    """Where each triangle crosses the level ``height``, as [n, 2, (x, z)]. Every triangle must cross it."""
    y = triangles[:, :, 1]
    above = y > height
    # The corner alone on its side, then the two edges that leave it.
    lone_above = above.sum(axis=1) == 1
    alone = np.where(lone_above, np.argmax(above, axis=1), np.argmin(above, axis=1))
    rows = np.arange(len(triangles))
    ends = []
    for other in (1, 2):
        p, q = triangles[rows, alone], triangles[rows, (alone + other) % 3]
        t = (height - p[:, 1]) / (q[:, 1] - p[:, 1])
        ends.append(p[:, [0, 2]] + (q - p)[:, [0, 2]] * t[:, None])
    return np.stack(ends, axis=1)


def settlement(x: np.ndarray, z: np.ndarray, area: Area) -> np.ndarray:
    """Smooth seeded undulation in meters, about ``settlement_mm`` peak to peak. It depends on the place, not the
    grid: another cell size or area size gives the same hollows."""
    shape = np.broadcast_shapes(x.shape, z.shape)
    total = np.zeros(shape)
    if area.settlement_mm <= 0.0:
        return total
    octaves = ((1.0, 1.0), (0.5, 0.45), (0.25, 0.2), (0.11, 0.06))
    for number, (scale, weight) in enumerate(octaves):
        rng = np.random.default_rng([area.seed, number])
        lattice = rng.standard_normal((256, 256))
        turn = rng.uniform(0.0, 2.0 * math.pi)  # no octave's lattice lines up with the floor or another octave
        # Smooth noise on a lattice repeats its hills every two to three nodes.
        spacing = area.settlement_scale_m * scale / 2.4
        u = (x * math.cos(turn) - z * math.sin(turn)) / spacing
        v = (x * math.sin(turn) + z * math.cos(turn)) / spacing
        coordinates = np.stack([np.broadcast_to(u, shape), np.broadcast_to(v, shape)])
        total += weight * ndimage.map_coordinates(lattice, coordinates, order=3, mode="grid-wrap", prefilter=False)
    # A cubic B-spline over unit noise has a deviation of 151/315; four deviations are about peak to peak.
    deviation = 151.0 / 315.0 * math.sqrt(sum(weight**2 for _, weight in octaves))
    return total * (area.settlement_mm / 1000.0 / (4.0 * deviation))


# --- the rain ----------------------------------------------------------------------------------------------------


def sky_openness(triangles: np.ndarray, classes: np.ndarray, area: Area, shape: tuple[int, ...]) -> np.ndarray:
    """Share of the sky seen from each cell of the padded grid (0..1, steep rays count more, as rain falls), on a
    coarser voxel grid around the area. Past that grid the sky is open; see-through surfaces do not block."""
    pad = _margin(area)
    reach = SKY_MARGIN_M
    x0, z0 = area.centre[0] - area.size[0] / 2.0 - reach, area.centre[2] - area.size[1] / 2.0 - reach
    x1, z1 = x0 + area.size[0] + 2.0 * reach, z0 + area.size[1] + 2.0 * reach
    y0 = area.centre[1] + FLOOR_BAND_M
    low, high = triangles.min(axis=1), triangles.max(axis=1)
    near = (high[:, 1] > y0) & (high[:, 0] > x0) & (low[:, 0] < x1) & (high[:, 2] > z0) & (low[:, 2] < z1)
    if not near.any():
        return np.ones(shape)
    top = min(float(high[near, 1].max()), y0 + 60.0)
    size = np.array([x1 - x0, max(top - y0, SKY_VOXEL_M), z1 - z0])
    voxel = max(SKY_VOXEL_M, float((size.prod() / MAX_SKY_VOXELS) ** (1.0 / 3.0)))
    grid = tuple(math.ceil(float(s) / voxel) + 1 for s in (size[1], size[2], size[0]))  # y, z, x
    blocked = wear.splat(triangles[near], np.array([x0, y0, z0]), voxel, grid) > 0.15

    seen, total = np.zeros(grid[1:]), 0.0
    rays = [(0.0, 0.0)] + [
        (math.radians(tilt), 2.0 * math.pi * k / SKY_AZIMUTHS) for tilt in SKY_TILTS_DEG for k in range(SKY_AZIMUTHS)
    ]
    for tilt, azimuth in rays:
        weight = 1.0 if tilt == 0.0 else math.cos(tilt) * math.sin(tilt) * 4.0
        up, out = math.cos(tilt), math.sin(tilt)
        clear = np.ones(grid[1:], dtype=bool)
        done = set()
        for step in range(math.ceil(grid[0] / up / 0.9) + 1):  # under a voxel a step: no wall is stepped over
            along = step * 0.9
            layer = round(along * up)
            oz, ox = round(along * out * math.sin(azimuth)), round(along * out * math.cos(azimuth))
            if layer >= grid[0] or abs(oz) >= grid[1] or abs(ox) >= grid[2]:
                break
            if (layer, oz, ox) in done:
                continue
            done.add((layer, oz, ox))
            clear &= ~wear.shifted(blocked[layer : layer + 1], oz, ox)[0]
        seen += weight * clear
        total += weight
    seen /= total
    row = ((np.arange(shape[0]) - pad + 0.5) * area.cell + reach) / voxel - 0.5
    col = ((np.arange(shape[1]) - pad + 0.5) * area.cell + reach) / voxel - 0.5
    fine = ndimage.map_coordinates(seen, np.stack(np.meshgrid(row, col, indexing="ij")), order=1, mode="nearest")
    openness: np.ndarray = np.clip(fine, 0.0, 1.0)
    return openness


def _blur_within(values: np.ndarray, mask: np.ndarray, sigma: float) -> np.ndarray:
    """A Gaussian blur of the values inside ``mask`` only; outside it, what the inside nearby averages to."""
    weight = ndimage.gaussian_filter(mask.astype(np.float64), sigma)
    total = ndimage.gaussian_filter(np.where(mask, values, 0.0), sigma)
    return np.where(weight > 1e-6, total / np.maximum(weight, 1e-6), 0.0)


# --- the water ---------------------------------------------------------------------------------------------------


def solve(height: np.ndarray, state: np.ndarray, rain: np.ndarray, rainfall: float) -> Water:
    """Fills the floor's depressions with rain. ``rain`` is relative: its share that falls where water can collect is
    scaled to ``rainfall`` times what all depressions hold. A closed floor (no void next to it) overflows somewhere
    in reality, so it gets an outlet at its median height. ``height`` may be in any unit."""
    floor = state == FLOOR
    level = np.full(height.shape, -np.inf)
    puddle = np.zeros(height.shape, dtype=np.int64)
    if not floor.any():
        return Water(level, puddle, 0.0, 0.0, 0.0)
    basin, count = _basins(height, floor, state == VOID)
    drain = count  # the last basin number: water that left the floor
    low, high, saddle = _saddles(height, floor, basin, count)
    low, high, saddle = _with_outlets(height, floor, basin, count, low, high, saddle)
    tree = _merge(count, low, high, saddle)

    cells = np.flatnonzero(floor)
    h, leaf = height.ravel()[cells], basin.ravel()[cells]
    capacity = _capacities(tree, h, leaf, drain)
    held = float(capacity[tree.roots].sum())
    collecting = leaf != drain
    weights = rain.ravel()[cells]
    into = float(weights[collecting].sum())
    scale = rainfall * held / into if into > 0.0 else 0.0
    inflow = np.bincount(leaf, weights=weights * scale, minlength=count + 1)
    rained = float(inflow.sum())
    levels, drained = _pour(tree, capacity, inflow, drain)

    # Every basin's topmost node with water: its level, or the volume to find the level from.
    top = levels.top[leaf]
    wet = np.flatnonzero(top >= 0)
    if len(wet) == 0:
        return Water(level, puddle, rained, 0.0, drained)
    order = wet[np.lexsort((h[wet], top[wet]))]
    starts = np.flatnonzero(np.diff(top[order], prepend=-1))
    flat_level, flat_puddle = level.ravel(), puddle.ravel()
    standing = 0.0
    for number, (start, end) in enumerate(zip(starts, [*starts[1:], len(order)], strict=True), start=1):
        members = order[start:end]
        node = int(top[members[0]])
        rising = h[members]
        surface = _level_for(rising, float(levels.volume[node]), float(tree.spill[node]))
        under = members[: int(np.searchsorted(rising, surface, side="left"))]
        flat_level[cells[under]] = surface
        flat_puddle[cells[under]] = number
        standing += float((surface - h[under]).sum())
    return Water(level, puddle, rained, standing, drained)


@dataclass(frozen=True)
class _Tree:
    """Depressions, leaves (basins) first, then the merged ones. ``spill`` is the height a depression overflows at,
    ``sibling`` what it overflows into (-1: out of its tree), at the leaf ``target``. ``roots`` in the order they
    joined drained ground, so each overflows into an earlier one or the drain."""

    parent: np.ndarray
    sibling: np.ndarray
    children: np.ndarray
    spill: np.ndarray
    target: np.ndarray
    root_of: np.ndarray
    roots: np.ndarray


@dataclass(frozen=True)
class _Fill:
    """Per node the volume it holds (children included), and per basin the topmost node with water of its own."""

    volume: np.ndarray
    top: np.ndarray


def _basins(height: np.ndarray, floor: np.ndarray, void: np.ndarray) -> tuple[np.ndarray, int]:
    """The basin each floor cell drains to (-1 off the floor), and how many there are; a cell that drains over an open
    edge gets that number itself. Cells run to their lowest neighbour; equal heights are ordered by index, so a flat
    has one bottom."""
    size = height.size
    cells = np.flatnonzero(floor)
    rank = np.full(size + 1, size + 1, dtype=np.int64)  # one extra entry stands for the open edges
    rank[cells[np.argsort(height.ravel()[cells], kind="stable")]] = np.arange(len(cells)) + 1
    grid = np.pad(rank[:-1].reshape(height.shape), 1, constant_values=size + 1)
    index = np.pad(np.arange(size).reshape(height.shape), 1)
    best, to = grid[1:-1, 1:-1].copy(), index[1:-1, 1:-1].copy()
    by_edge = np.zeros(height.shape, dtype=bool)
    edge = np.pad(void, 1)
    for rows, cols in ((slice(0, -2), slice(1, -1)), (slice(2, None), slice(1, -1))):
        for part in ((rows, cols), (cols, rows)):
            lower = grid[part] < best
            best[lower], to[lower] = grid[part][lower], index[part][lower]
            by_edge |= edge[part]
    pointer = np.append(np.where(by_edge, size, to).ravel(), size)
    while True:
        further = pointer[pointer]
        if np.array_equal(further, pointer):
            break
        pointer = further
    ends = pointer[cells]
    bottoms = np.unique(ends[ends < size])
    basin = np.full(size, -1, dtype=np.int64)
    basin[cells] = np.where(ends == size, len(bottoms), np.searchsorted(bottoms, ends))
    return basin.reshape(height.shape), len(bottoms)


def _saddles(
    height: np.ndarray, floor: np.ndarray, basin: np.ndarray, count: int
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """The lowest pass between each pair of touching basins."""
    pairs, passes = [], []
    for here, there in (
        ((slice(None), slice(0, -1)), (slice(None), slice(1, None))),
        ((slice(0, -1), slice(None)), (slice(1, None), slice(None))),
    ):
        border = floor[here] & floor[there] & (basin[here] != basin[there])
        a, b = basin[here][border], basin[there][border]
        pairs.append(np.minimum(a, b) * (count + 1) + np.maximum(a, b))
        passes.append(np.maximum(height[here][border], height[there][border]))
    key, saddle = np.concatenate(pairs), np.concatenate(passes)
    order = np.lexsort((saddle, key))
    key, saddle = key[order], saddle[order]
    first = np.flatnonzero(np.diff(key, prepend=-1))
    return key[first] // (count + 1), key[first] % (count + 1), saddle[first]


def _with_outlets(
    height: np.ndarray,
    floor: np.ndarray,
    basin: np.ndarray,
    count: int,
    low: np.ndarray,
    high: np.ndarray,
    saddle: np.ndarray,
) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Adds an outlet from the lowest basin of every closed stretch of floor, at that stretch's median height."""
    labels, stretches = ndimage.label(floor)
    index = np.arange(1, stretches + 1)
    closed = np.asarray(ndimage.maximum(basin, labels, index)) < count
    if not closed.any():
        return low, high, saddle
    medians = np.asarray(ndimage.median(height, labels, index))[closed]
    spots = ndimage.minimum_position(height, labels, index[closed])
    lowest = np.array([basin[spot] for spot in spots])
    return (
        np.concatenate([low, lowest]),
        np.concatenate([high, np.full(len(lowest), count)]),
        np.concatenate([saddle, medians]),
    )


def _merge(count: int, low: np.ndarray, high: np.ndarray, saddle: np.ndarray) -> _Tree:
    """Joins basins over their passes, lowest first, into binary trees that end where they reach drained ground."""
    order = np.lexsort((high, low, saddle))
    total = 2 * count + 1
    drain = count
    parent, sibling = np.full(total, -1, dtype=np.int64), np.full(total, -1, dtype=np.int64)
    children = np.full((total, 2), -1, dtype=np.int64)
    spill, target = np.full(total, np.inf), np.full(total, drain, dtype=np.int64)
    group = list(range(total))  # union-find over nodes; every drained basin is in the drain's group

    def find(node: int) -> int:
        while group[node] != node:
            group[node] = group[group[node]]
            node = group[node]
        return node

    roots: list[int] = []
    following = count + 1  # merged depressions are numbered after the drain
    for a, b, height in zip(low[order].tolist(), high[order].tolist(), saddle[order].tolist(), strict=True):
        ra, rb = find(a), find(b)
        if ra == rb:
            continue
        if drain in (ra, rb):
            full, into = (rb, a) if ra == drain else (ra, b)
            spill[full], target[full] = height, into
            roots.append(full)
            group[full] = drain
            continue
        spill[ra], target[ra], sibling[ra], parent[ra] = height, b, rb, following
        spill[rb], target[rb], sibling[rb], parent[rb] = height, a, ra, following
        children[following] = (ra, rb)
        group[ra] = group[rb] = following
        following += 1
    root_of = np.arange(total)
    for node in range(following - 1, -1, -1):  # parents have higher numbers than their children
        if parent[node] >= 0:
            root_of[node] = root_of[parent[node]]
    used = slice(0, following)
    return _Tree(
        parent[used],
        sibling[used],
        children[used],
        spill[used],
        target[used],
        root_of[used],
        np.array(roots, dtype=np.int64),
    )


def _capacities(tree: _Tree, h: np.ndarray, leaf: np.ndarray, drain: int) -> np.ndarray:
    """What each depression holds when full. A cell counts in the first depression up its branch that covers it, and
    in all above that: found for all cells at once by doubling steps up the tree."""
    nodes = len(tree.parent)
    capacity = np.zeros(nodes)
    held = leaf != drain
    h, at = h[held], leaf[held]
    jumps = [np.where(tree.parent < 0, nodes, tree.parent)]
    jumps[0] = np.append(jumps[0], nodes)
    while not (jumps[-1][:-1] == nodes).all():
        jumps.append(jumps[-1][jumps[-1]])
    spill = np.append(tree.spill, np.inf)
    dry = h >= spill[at]
    for jump in reversed(jumps):
        further = jump[at]
        move = dry & (further < nodes) & (h >= spill[further])
        at = np.where(move, further, at)
    at = np.where(dry, jumps[0][at], at)
    counts = np.bincount(at, minlength=nodes + 1)[:nodes].astype(np.float64)
    sums = np.bincount(at, weights=h, minlength=nodes + 1)[:nodes]
    for node in range(nodes):  # children come before their parents
        up = tree.parent[node]
        if up >= 0:
            counts[up] += counts[node]
            sums[up] += sums[node]
    filled = counts > 0
    capacity[filled] = np.maximum(tree.spill[filled] * counts[filled] - sums[filled], 0.0)
    return capacity


def _pour(tree: _Tree, capacity: np.ndarray, inflow: np.ndarray, drain: int) -> tuple[_Fill, float]:
    """Pours each basin's inflow in, spilling full depressions into their siblings, then into the merged depression
    above, then out of the tree. Returns what stands where and what drained away."""
    nodes = len(tree.parent)
    parent, sibling, target = tree.parent.tolist(), tree.sibling.tolist(), tree.target.tolist()
    # A merged depression only takes water of its own above its two full halves.
    room = capacity.copy()
    merged = tree.children[:, 0] >= 0
    room[merged] = np.maximum(
        capacity[merged] - capacity[tree.children[merged, 0]] - capacity[tree.children[merged, 1]], 0.0
    )
    space = room.tolist()
    opened = (~merged).tolist()  # both halves full (a basin has none), so it takes water itself
    active = list(range(nodes))  # union-find up to the depression that takes a basin's water now

    def find(node: int) -> int:
        while active[node] != node:
            active[node] = active[active[node]]
            node = active[node]
        return node

    water = inflow.tolist()
    leaves: dict[int, list[int]] = {}
    for basin in range(drain):
        leaves.setdefault(int(tree.root_of[basin]), []).append(basin)
    for root in reversed(tree.roots.tolist()):  # later trees overflow into earlier ones
        for basin in leaves[root]:
            volume, at = water[basin], basin
            while volume > 0.0:
                node = find(at)
                taken = min(volume, space[node])
                space[node] -= taken
                volume -= taken
                if volume <= 0.0:
                    break
                if parent[node] < 0:
                    water[target[node]] += volume
                    break
                other = sibling[node]
                if opened[other] and space[other] <= 0.0:
                    opened[parent[node]] = True
                    active[node] = active[other] = parent[node]
                    at = node
                else:
                    at = target[node]
    own = room - np.array(space)
    volume_held = own.copy()
    top = np.where(own > 0.0, np.arange(nodes), -1)
    for node in range(nodes):
        if parent[node] >= 0:
            volume_held[parent[node]] += volume_held[node]
    for node in range(nodes - 1, -1, -1):
        if parent[node] >= 0 and top[parent[node]] >= 0:
            top[node] = top[parent[node]]
    return _Fill(volume_held, top), float(water[drain])


def _level_for(rising: np.ndarray, volume: float, spill: float) -> float:
    """The water level that puts ``volume`` over cells of these heights (ascending), at most ``spill``."""
    counts = np.arange(1, len(rising) + 1)
    surfaces = (volume + np.cumsum(rising)) / counts
    # The level with the k lowest cells wet is right when the next cell is not below it.
    fits = np.flatnonzero(surfaces[:-1] <= rising[1:])
    return min(float(surfaces[fits[0]] if len(fits) else surfaces[-1]), spill)


def clearance_of(height: np.ndarray, state: np.ndarray, water: Water, cell: float) -> np.ndarray:
    """Water level minus floor height for every cell, in meters: positive exactly where water stands. Dry floor takes
    the level of the puddles near it in its own stretch of floor (blended where two meet), so it runs on smoothly
    from the shoreline; walls and voids repeat the floor beside them."""
    floor = state == FLOOR
    wet = _without_films(height, water, cell)
    dry = COARSE_RANGE_M[0]
    level = np.where(wet, np.where(wet, water.level, 0.0), height + dry)
    distance = np.full(height.shape, np.inf)
    labels, _ = ndimage.label(floor)
    for number, box in enumerate(ndimage.find_objects(labels), start=1):
        here = labels[box] == number
        source = wet[box] & here
        if not source.any():
            continue
        far, nearest = ndimage.distance_transform_edt(~source, return_indices=True)
        level[box][here] = level[box][tuple(nearest)][here]
        distance[box][here] = far[here] * cell

    # Where the nearest puddle changes from one to another the level jumps: relax it, puddles held fixed.
    free = floor & ~wet & np.isfinite(distance)
    if free.any():
        rows, cols = (slice(max(0, int(i.min()) - 1), int(i.max()) + 2) for i in np.nonzero(free))
        level[rows, cols] = _relaxed(level[rows, cols], floor[rows, cols], free[rows, cols])

    clearance = level - height
    off = np.where(np.isfinite(distance), distance, 0.0)
    shore = np.minimum(clearance, -SHORE_FALL * off) - DRY_FALL * np.maximum(0.0, off - DAMP_REACH_M)
    clearance = np.where(wet, clearance, np.where(np.isfinite(distance), shore, dry))
    beside = ndimage.distance_transform_edt(~floor, return_distances=False, return_indices=True)
    raised = np.maximum(height - height[tuple(beside)], 0.0)  # the top of a kerb stays above the water at its foot
    out: np.ndarray = np.where(
        floor, clearance, clearance[tuple(beside)] - np.where((state == WALL) & (raised > 0.005), raised, 0.0)
    )
    return out


def _without_films(height: np.ndarray, water: Water, cell: float) -> np.ndarray:
    """The cells of puddles deep and wide enough to be one."""
    under = water.puddle > 0
    if not under.any():
        return under
    index = np.arange(int(water.puddle.max()) + 1)
    depth = np.where(under, np.where(under, water.level, 0.0) - height, 0.0)
    deepest = np.asarray(ndimage.maximum(depth, water.puddle, index))
    area = np.bincount(water.puddle.ravel(), minlength=len(index)) * cell**2
    kept = (deepest >= FILM_DEPTH_M) & (area >= FILM_AREA_M2)
    kept[0] = False
    out: np.ndarray = kept[water.puddle]
    return out


def _relaxed(level: np.ndarray, floor: np.ndarray, free: np.ndarray) -> np.ndarray:
    """``level`` with each ``free`` cell moved to the mean of its floor neighbours, over and over."""
    mask = np.pad(floor, 1).astype(np.float64)
    count = mask[:-2, 1:-1] + mask[2:, 1:-1] + mask[1:-1, :-2] + mask[1:-1, 2:]
    moves = free & (count > 0)
    count = np.maximum(count, 1.0)
    values = np.pad(np.where(floor, level, 0.0), 1)
    for _ in range(LEVEL_BLEND_STEPS):
        mean = (values[:-2, 1:-1] + values[2:, 1:-1] + values[1:-1, :-2] + values[1:-1, 2:]) / count
        np.copyto(values[1:-1, 1:-1], mean, where=moves)
    return np.where(floor, values[1:-1, 1:-1], level)


def silt_of(state: np.ndarray, clearance: np.ndarray, soak: np.ndarray, cell: float) -> np.ndarray:
    """Mud: where water stands deepest (the last to dry), and swept up against walls and obstacles, more where rain
    reaches."""
    floor, wall = state == FLOOR, state == WALL
    settled = 1.0 - np.exp(-np.maximum(clearance, 0.0) / SILT_DEPTH_M)
    if wall.any():
        foot = np.exp(-ndimage.distance_transform_edt(~wall) * cell / SILT_WALL_M) * (0.25 + 0.35 * soak)
        settled = 1.0 - (1.0 - settled) * (1.0 - foot)
    silt: np.ndarray = np.clip(_blur_within(settled, floor, 0.02 / cell), 0.0, 1.0)
    return silt


def write(image: np.ndarray, png: Path) -> None:
    """The map and its import settings; an existing import file keeps its uid."""
    png.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(image, "RGBA").save(png)
    settings = png.with_name(png.name + ".import")
    if not settings.is_file():
        settings.write_text(IMPORT, encoding="utf-8")
