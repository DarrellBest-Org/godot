"""Leaf atlases for foliage cards, cut out of scanned plant textures.

A scanned plant's texture sheet holds its leaves at any angle and scale. A foliage shader wants the opposite: a
grid of cells, each one leaf, stalk at the bottom centre, tip up. A JSON recipe says where each leaf is on its
sheet (tip and end of stalk, in thousandths of the sheet) and which cell it goes to; ``build`` cuts, turns and
scales it there, turns its normals with it, removes what is not that leaf, and bleeds the colour past the edge so
mip levels never fringe. Sheets come from Poly Haven by id (downloaded to the asset cache, MD5 checked, never
committed) or from files next to the recipe.

    {"size": 2048, "grid": [4, 4], "normal_size": 1024,
     "sources": {"shrub": {"polyhaven": "shrub_03", "resolution": "4k",
                           "albedo": "Diffuse", "alpha": "Alpha", "normal": "nor_gl"},
                 "local": {"albedo": "leaf.png", "alpha": "leaf_alpha.png", "normal": "leaf_normal.png"}},
     "leaves": [{"source": "shrub", "cell": [0, 0], "tip": [165, 313], "stalk": [190, 645],
                 "mirror": false, "fill": 0.94, "dry": 0.0, "gain": [1, 1, 1]}]}

``dry`` ages a leaf: green goes to brown from the rim and between the veins, keeping the scan's own detail. All
normals are OpenGL style (green up), as Godot reads them.
"""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

from aaa_platform.assets import API, AssetLibrary, _get_json, cache_dir
from aaa_platform.errors import AaaError

BROWN = np.array([0.40, 0.285, 0.155], np.float32)
SHEETS = {"albedo": ("Diffuse", "jpg"), "alpha": ("Alpha", "png"), "normal": ("nor_gl", "jpg")}  # name and file type
BOTTOM = 0.985  # where the stalk ends in its cell, from the top


def build(recipe: Path, out: Path) -> dict[str, Any]:
    """Builds ``<out>_albedo.png`` (RGBA) and ``<out>_normal.png`` from a recipe."""
    plan = _read(recipe)
    size, (columns, rows) = plan["size"], plan["grid"]
    cell = (size // columns, size // rows)
    albedo = Image.new("RGBA", (size, size))
    normal = Image.new("RGB", (size, size), (128, 128, 255))
    sheets: dict[str, tuple[Image.Image, Image.Image, Image.Image]] = {}
    report = []
    for index, leaf in enumerate(plan["leaves"]):
        name = leaf["source"]
        if name not in sheets:
            sheets[name] = _sheets(plan["sources"][name], recipe.parent)
        colour, turned, covered = _cut(sheets[name], leaf, cell, index)
        at = (leaf["cell"][0] * cell[0], leaf["cell"][1] * cell[1])
        albedo.paste(colour, at)
        normal.paste(turned, at)
        report.append({"cell": leaf["cell"], "source": name, "coverage": round(covered, 3)})
    out.parent.mkdir(parents=True, exist_ok=True)
    paths = [out.with_name(f"{out.name}_{kind}.png") for kind in ("albedo", "normal")]
    albedo.save(paths[0])
    if plan["normal_size"] != size:
        normal = normal.resize((plan["normal_size"],) * 2, Image.Resampling.BOX)
    normal.save(paths[1])
    return {
        "ok": True,
        "albedo": str(paths[0]),
        "normal": str(paths[1]),
        "size": size,
        "grid": [columns, rows],
        "leaves": report,
    }


def _read(recipe: Path) -> dict[str, Any]:
    try:
        plan = json.loads(recipe.read_text(encoding="utf-8"))
        size = int(plan.get("size", 2048))
        grid = [int(n) for n in plan["grid"]]
        plan.update(size=size, grid=grid, normal_size=int(plan.get("normal_size", size)))
        leaves, sources = plan["leaves"], plan["sources"]
        cells = [tuple(leaf["cell"]) for leaf in leaves]
        bad = (
            len(grid) != 2
            or not all(1 <= n <= 16 for n in grid)
            or not 64 <= size <= 8192
            or not 32 <= plan["normal_size"] <= size
            or any(size % n for n in grid)
            or not leaves
            or any(leaf["source"] not in sources or leaf["tip"] == leaf["stalk"] for leaf in leaves)
            or any(not (0 <= x < grid[0] and 0 <= y < grid[1]) for x, y in cells)
            or len(set(cells)) != len(cells)
        )
    except FileNotFoundError as error:
        raise AaaError("not_found", f"No recipe at {recipe}.") from error
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise AaaError("bad_recipe", f"{recipe.name} is not a leaf atlas recipe: {error!r}") from error
    if bad:
        raise AaaError(
            "bad_recipe",
            f"{recipe.name}: sizes 64..8192 divisible by the grid, one leaf per cell inside the grid, "
            "each with a known source and a tip apart from its stalk.",
        )
    return dict(plan)


def _sheets(source: dict[str, Any], folder: Path) -> tuple[Image.Image, Image.Image, Image.Image]:
    if "polyhaven" in source:
        paths = poly_haven(source)
    else:
        paths = []
        for kind in ("albedo", "alpha", "normal"):
            path = (folder / str(source.get(kind, ""))).resolve()
            if not path.is_relative_to(folder.resolve()) or not path.is_file():
                raise AaaError("bad_recipe", f"No {kind} sheet {source.get(kind)!r} beside the recipe.")
            paths.append(path)
    colour, alpha, normal = (Image.open(path).copy() for path in paths)
    if alpha.mode.startswith("I"):  # 16 bit
        alpha = Image.fromarray((np.asarray(alpha, np.uint32) >> 8).astype(np.uint8))
    colour = colour.convert("RGB")
    return colour, alpha.convert("L").resize(colour.size), normal.convert("RGB").resize(colour.size)


def poly_haven(source: dict[str, Any], kinds: tuple[str, ...] = ("albedo", "alpha", "normal")) -> list[Path]:
    """Sheets of a Poly Haven asset (those of SHEETS in ``kinds``), from the cache (downloaded, MD5 checked)."""
    asset, resolution = str(source["polyhaven"]), str(source.get("resolution", "4k"))
    if not asset.replace("_", "").isalnum():
        raise AaaError("bad_recipe", f"Bad Poly Haven id {asset!r}.")
    files = _get_json(f"{API}/files/{asset}")
    folder = cache_dir() / asset
    paths = []
    for kind in kinds:
        default, form = SHEETS[kind]
        name = str(source.get(kind, default))
        try:
            spec = files[name][resolution][form]
        except KeyError as error:
            raise AaaError("not_found", f"Poly Haven has no {name} {resolution} {form} for {asset}.") from error
        file = str(spec["url"]).rsplit("/", 1)[-1]
        AssetLibrary._place(asset, folder, file, str(spec["url"]), str(spec["md5"]))
        paths.append(folder / file)
    return paths


def _cut(
    sheets: tuple[Image.Image, Image.Image, Image.Image], leaf: dict[str, Any], cell: tuple[int, int], index: int
) -> tuple[Image.Image, Image.Image, float]:
    colour, alpha, normal = sheets
    scale_x, scale_y = colour.width / 1000, colour.height / 1000
    tip = np.array([leaf["tip"][0] * scale_x, leaf["tip"][1] * scale_y])
    stalk = np.array([leaf["stalk"][0] * scale_x, leaf["stalk"][1] * scale_y])
    axis = tip - stalk
    length = float(np.hypot(*axis))
    up = axis / length
    right = np.array([-up[1], up[0]]) * (-1.0 if leaf.get("mirror") else 1.0)
    # Sheet pixels per cell pixel: the leaf's length fills `fill` of the cell. A leaf wider than its cell is cut
    # square at the sides, so the recipe lowers fill for it (reported as an error below).
    step = length / (cell[1] * float(leaf.get("fill", 0.94)))
    x0 = stalk - right * step * cell[0] / 2 + up * step * cell[1] * BOTTOM
    matrix = (right[0] * step, -up[0] * step, x0[0], right[1] * step, -up[1] * step, x0[1])
    work = [
        _sample(image, matrix, cell, step, fill)
        for image, fill in ((colour, (0, 0, 0)), (alpha, 0), (normal, (128, 128, 255)))
    ]
    mask = _isolate(work[1], cell)
    edges = np.concatenate([mask[:, 0], mask[:, -1], mask[0]])
    if (edges > 128).sum() > 2:
        raise AaaError("bad_recipe", f"Leaf {index} (cell {leaf['cell']}) runs out of its cell: lower its fill.")
    rgb = np.asarray(work[0], np.float32) / 255 * np.array(leaf.get("gain", [1, 1, 1]), np.float32)
    dry = float(leaf.get("dry", 0.0))
    if dry > 0:
        rgb = _dry(rgb, mask, dry, index)
    rgb = _bleed(np.clip(rgb, 0, 1), mask)
    out = np.dstack([(rgb * 255 + 0.5).astype(np.uint8), mask])

    # The normal's tangent plane turns (and mirrors) with the picture.
    n = np.asarray(work[2], np.float32) / 127.5 - 1.0
    sheet = np.dstack([n[..., 0], -n[..., 1]])  # image axes: y down
    turned = np.dstack([sheet @ right.astype(np.float32), sheet @ up.astype(np.float32), n[..., 2]])
    inside = mask[..., None] > 128
    turned = np.where(inside, turned, np.array([0, 0, 1], np.float32))
    turned /= np.maximum(np.linalg.norm(turned, axis=2, keepdims=True), 1e-4)
    packed = ((turned * 0.5 + 0.5) * 255 + 0.5).astype(np.uint8)
    return Image.fromarray(out), Image.fromarray(packed), float((mask > 128).mean())


def _sample(
    image: Image.Image, matrix: tuple[float, ...], cell: tuple[int, int], step: float, fill: Any
) -> Image.Image:
    """The cell's picture of the sheet, supersampled when the sheet is finer than the cell."""
    more = max(1, math.ceil(step))
    a, b, c, d, e, f = matrix
    big = image.transform(
        (cell[0] * more, cell[1] * more),
        Image.Transform.AFFINE,
        (a / more, b / more, c, d / more, e / more, f),
        Image.Resampling.BICUBIC,
        fillcolor=fill,
    )
    return big.resize(cell, Image.Resampling.BOX) if more > 1 else big


def _isolate(alpha: Image.Image, cell: tuple[int, int]) -> np.ndarray:
    """The alpha of the one leaf on the cell's axis: neighbours and the faint streaks scans leave go."""
    hard = alpha.point(lambda v: 255 if v > 150 else 0)
    seed = next(
        ((cell[0] // 2, y) for y in range(cell[1] // 2, cell[1]) if hard.getpixel((cell[0] // 2, y)) == 255), None
    )
    if seed is None:
        raise AaaError("bad_recipe", "No leaf between a recipe's tip and stalk.")
    # A thin opening cuts streaks off the blade, a flood fill from the midrib keeps the blade, and a dilation gives its
    # rim back; the stalk is thinner than the opening, so it comes from a narrow column under the blade.
    opened = hard.filter(ImageFilter.MinFilter(5)).filter(ImageFilter.MaxFilter(5))
    middle = next(
        ((cell[0] // 2, y) for y in range(cell[1] // 2, 0, -1) if opened.getpixel((cell[0] // 2, y)) == 255), seed
    )
    ImageDraw.floodfill(opened, middle, 100)
    blade = opened.point(lambda v: 255 if v == 100 else 0).filter(ImageFilter.MaxFilter(5))
    keep = np.asarray(blade) > 0
    column = np.zeros_like(keep)
    column[cell[1] // 2 :, int(cell[0] * 0.45) : int(cell[0] * 0.55)] = True
    # The scans' streaks are half transparent: harden the edge above them.
    hardened = np.clip((np.asarray(alpha, np.float32) - 120) * 2.0, 0, 255)
    return np.where(keep | column, hardened, 0).astype(np.uint8)


def _bleed(rgb: np.ndarray, mask: np.ndarray) -> np.ndarray:
    """Fills everything outside the leaf with the nearest leaf colours, wider and wider."""
    solid = (mask > 200).astype(np.float32)
    out = rgb * solid[..., None]
    known = solid
    for radius in (1.5, 4, 12, 40, 120):
        weight = _blur(known, radius)
        spread = np.dstack([_blur(out[..., i], radius) for i in range(3)]) / np.maximum(weight, 1e-3)[..., None]
        fresh = (known < 0.5) & (weight > 0.02)
        out = np.where(fresh[..., None], spread, out)
        known = np.maximum(known, fresh.astype(np.float32))
    mean = (rgb * solid[..., None]).sum((0, 1)) / max(float(solid.sum()), 1.0)
    filled: np.ndarray = np.where(known[..., None] > 0.5, out, mean)
    return filled


def _blur(field: np.ndarray, radius: float) -> np.ndarray:
    image = Image.fromarray((np.clip(field, 0, 1) * 255 + 0.5).astype(np.uint8))
    return np.asarray(image.filter(ImageFilter.GaussianBlur(radius)), np.float32) / 255


def _dry(rgb: np.ndarray, mask: np.ndarray, amount: float, seed: int) -> np.ndarray:
    luma = rgb @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    height, width = mask.shape
    rng = np.random.default_rng(seed)
    noise = np.zeros((height, width), np.float32)
    for cells, share in ((5, 0.5), (14, 0.3), (45, 0.2)):
        coarse = Image.fromarray((rng.random((cells, cells)) * 255).astype(np.uint8))
        noise += np.asarray(coarse.resize((width, height), Image.Resampling.BICUBIC), np.float32) / 255 * share
    rim = 1.0 - _blur((mask > 128).astype(np.float32), width * 0.06)
    # Veins are paler than the blade around them and dry last.
    vein = np.clip((luma - _blur(luma, width * 0.02)) * 9, 0, 1)
    field = np.clip((noise - 0.5) * 1.3 + rim * 0.9 + amount * 1.9 - 0.75 - vein * 0.25, 0, 1)[..., None]
    grain = (luma / max(float(luma[mask > 128].mean()), 0.02))[..., None]
    brown = BROWN * np.clip(grain, 0.4, 1.7) * (0.7 + 0.55 * noise[..., None])
    dried: np.ndarray = rgb * (1 - field) + brown * field
    return dried
