"""Ten materials under fixed lights, scored one by one (R10, ``aaa material-sheet``).

``addons/aaa_render/material_sheet.gd`` draws one region of each material's maps, flat and straight on, under every
light of ``LIGHTS``. Each panel is then held to SSIM 0.90 against two different references, which are never mixed:

- ``shading``: Blender Cycles path-tracing the same maps under the same light. It says whether the engine shades the
  maps correctly. It says nothing about whether the maps look like the real surface.
- ``photo``: a licensed photograph of the same patch of the same surface under one of the lights, which is R10's bar.
  A material without one is ``cannot_tell``.

``uncompressed_ssim`` is the same score with the maps as downloaded, before the import compresses them: a panel that
fails while this passes is a matter of texture compression, not of shading.

Another region of the same material is the control: it must score below the limit, or SSIM cannot tell this material
from a wrong picture and the material gets no verdict.

``judge_cost`` holds ``material_layers_cost.gd``'s timings of five layers to R10's 0.5 ms.
"""

from __future__ import annotations

import hashlib
import json
import math
import statistics
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw
from skimage.metrics import structural_similarity

from aaa_platform.assets import TARGET
from aaa_platform.compare import FloatImage, load, luminance
from aaa_platform.errors import AaaError

BLENDER_SCRIPT = Path(__file__).resolve().parent / "blender_scripts" / "material_sheet_render.py"
REPORT = "material_sheet.json"
PASS, FAIL, CANNOT_TELL, NOT_CHECKED = "pass", "fail", "cannot_tell", "not_checked"
DEFAULT_SHEET = "res://materials/reference_sheet.json"
DEFAULT_LIMIT = 0.90
DEFAULT_PANEL = 256
DEFAULT_SAMPLES = 64
MATERIALS_NEEDED = 10  # R10's bar is for ten: a shorter sheet scores its materials but cannot pass
MAPS = {"albedo": "Diffuse", "normal": "nor_gl", "arm": "arm"}  # ours: Poly Haven's
# Towards the sun, in the panel's axes (x right, y up, z out of the surface). `sun` lights a white surface facing it
# to that brightness; `sky` is the brightness of an even sky all round.
LIGHTS: dict[str, dict[str, Any]] = {
    "oblique": {"direction": [-0.5, 0.5, 0.7071], "sun": 1.0, "sky": 0.0},
    "raking": {"direction": [-0.8138, 0.4698, 0.3420], "sun": 2.0, "sky": 0.0},  # 20 degrees above the surface
    "overcast": {"direction": [0.0, 0.0, 1.0], "sun": 0.0, "sky": 0.8},
}
SHEET, CONTROL, SOURCE, CYCLES = "sheet", "control", "source", "cycles"
# u, v of the upper left corner. A material whose sheet region shows too little names its own (``region``).
REGIONS = {SHEET: (0.25, 0.25), CONTROL: (0.5, 0.5)}
SPAN = 0.25  # of the maps' width and height, for every region: the texels a pixel stay the same
PHOTO_LICENSES = ("CC0 1.0", "CC BY 2.0", "CC BY 3.0", "CC BY 4.0")

DEFAULT_LIMIT_MS = 0.5
DEFAULT_GPU = "RTX 3080"  # docs/features/README.md, "Reference hardware and frame budget"
COST_SIZE = (2560, 1440)
MIN_GPU_FRAMES = 20
MIN_LAYER_CHANGE = 0.5 / 255.0  # mean change a layer must make to the picture to count as drawn
LAYERS = ("detail", "clearcoat", "rim", "anisotropy", "subsurface")  # what the script must have timed, all five
SIDES = ("base", "layered")
COST_FILES = tuple(f"{name}.png" for name in (*SIDES, *LAYERS))
# What each vendor's adapters are called in front of the model, by the vendor names Godot reports. A card is known by
# its whole name: "RTX 3080 Ti", "RTX 3080 Laptop GPU" and "not RTX 3080" are other cards.
BRANDS = {
    "NVIDIA": ("NVIDIA GeForce", "NVIDIA"),
    "AMD": ("AMD Radeon", "AMD"),
    "Intel": ("Intel(R) Arc(TM)", "Intel(R)"),
}


@dataclass(frozen=True)
class CostConfig:
    """How long to time the layers, and the bar they are held to."""

    rounds: int = 6
    seconds: float = 2.0
    limit_ms: float = DEFAULT_LIMIT_MS
    gpu: str = DEFAULT_GPU

    def check(self) -> None:
        if not 1 <= self.rounds <= 50:
            raise AaaError("bad_request", f"rounds must be 1 to 50, got {self.rounds}.")
        if not (math.isfinite(self.seconds) and 0.1 <= self.seconds <= 60.0):
            raise AaaError("bad_request", f"seconds must be 0.1 to 60, got {self.seconds}.")
        if not (math.isfinite(self.limit_ms) and self.limit_ms > 0.0):
            raise AaaError("bad_request", f"limit_ms must be above 0, got {self.limit_ms}.")
        if not self.gpu.strip():
            raise AaaError("bad_request", "Name the GPU the limit is for.")


@dataclass(frozen=True)
class Photo:
    """A photograph of the panel's region, cropped and squared to it, under one of LIGHTS."""

    file: Path
    light: str
    license: str
    author: str
    source: str


@dataclass(frozen=True)
class Material:
    id: str
    maps: dict[str, Path]
    source: str
    license: str
    region: tuple[float, float] = REGIONS[SHEET]
    photo: Photo | None = None

    @property
    def regions(self) -> dict[str, list[float]]:
        """What the renderers draw of the maps: u, v and span."""
        return {name: [*corner, SPAN] for name, corner in (REGIONS | {SHEET: self.region}).items()}


def check_request(panel: int, samples: int, limit: float) -> None:
    if not 64 <= panel <= 2048:
        raise AaaError("bad_request", f"panel must be 64 to 2048 pixels, got {panel}.")
    if not 1 <= samples <= 4096:
        raise AaaError("bad_request", f"samples must be 1 to 4096, got {samples}.")
    if not (math.isfinite(limit) and 0.0 < limit <= 1.0):
        raise AaaError("bad_request", f"The limit is an SSIM above 0, up to 1, got {limit}.")


def read_sheet(path: Path, project: Path) -> list[Material]:
    """The sheet's materials: ``{"materials": [{"id": ..., "region": [u, v], "photo": {...}}]}``, each a Poly Haven
    material the project has fetched; ``region`` and ``photo`` are optional. A photo names its ``file`` (relative to
    the sheet), ``light``, ``license``, ``author`` and ``source``."""
    try:
        entries = json.loads(path.read_text(encoding="utf-8"))["materials"]
        materials = [_material(entry, path.parent, project) for entry in entries]
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise AaaError("bad_sheet", f"{path.name} is not a material sheet: {error!r}") from error
    ids = [material.id for material in materials]
    if not ids or len(set(ids)) < len(ids):
        raise AaaError("bad_sheet", f"{path.name} must name materials, each once.")
    return materials


def _material(entry: Mapping[str, Any], folder: Path, project: Path) -> Material:
    name = str(entry["id"])
    if not name.replace("_", "").isalnum():
        raise AaaError("bad_sheet", f"Bad material id {name!r}.")
    library = project / TARGET / name
    if not (library / "info.json").is_file():
        raise AaaError("not_fetched", f"{name} is not in the project: run `aaa assets fetch`.")
    info = json.loads((library / "info.json").read_text(encoding="utf-8"))
    by_kind = {kind: library / file for file, kind in info["files"].items()}
    lacking = [kind for kind in MAPS.values() if kind not in by_kind or not by_kind[kind].is_file()]
    if lacking:
        raise AaaError("not_fetched", f"{name} lacks its {', '.join(lacking)} map (aaa_assets.json).")
    return Material(
        id=name,
        maps={ours: by_kind[theirs] for ours, theirs in MAPS.items()},
        source=str(info["source"]),
        license=str(info["license"]),
        region=_region(name, entry["region"]) if "region" in entry else REGIONS[SHEET],
        photo=_photo(name, entry["photo"], folder) if "photo" in entry else None,
    )


def _region(name: str, corner: Sequence[Any]) -> tuple[float, float]:
    u, v = (float(value) for value in corner)
    if not all(0.0 <= value <= 1.0 - SPAN for value in (u, v)):
        raise AaaError("bad_sheet", f"The region of {name} must lie on its maps: u and v from 0 to {1.0 - SPAN}.")
    if all(abs(ours - theirs) < SPAN for ours, theirs in zip((u, v), REGIONS[CONTROL], strict=True)):
        raise AaaError("bad_sheet", f"The region of {name} overlaps its control at {REGIONS[CONTROL]}.")
    return u, v


def _photo(name: str, entry: Mapping[str, Any], folder: Path) -> Photo:
    photo = Photo(
        file=(folder / str(entry["file"])).resolve(),
        light=str(entry["light"]),
        license=str(entry["license"]),
        author=str(entry["author"]).strip(),
        source=str(entry["source"]).strip(),
    )
    if not photo.file.is_relative_to(folder.resolve()) or not photo.file.is_file():
        raise AaaError("bad_sheet", f"The photo of {name} is not a file beside the sheet.")
    if photo.light not in LIGHTS:
        raise AaaError("bad_sheet", f"The photo of {name} must be under one of {', '.join(LIGHTS)}.")
    if photo.license not in PHOTO_LICENSES or not photo.author or not photo.source:
        raise AaaError("bad_sheet", f"The photo of {name} needs an author, a source and one of {PHOTO_LICENSES}.")
    return photo


def request(materials: Sequence[Material], project: Path, panel: int) -> dict[str, Any]:
    """What both renderers draw."""
    return {
        "panel": panel,
        "source_region": SHEET,
        "lights": LIGHTS,
        "materials": {
            material.id: {
                **{map_: "res://" + path.relative_to(project).as_posix() for map_, path in material.maps.items()},
                "regions": material.regions,
                "files": {map_: str(path) for map_, path in material.maps.items()},
            }
            for material in materials
        },
    }


def panel_files(materials: Sequence[Material]) -> list[str]:
    """The pictures and the report a run writes to its folder, by name."""
    kinds = (SHEET, CONTROL, SOURCE, CYCLES)
    panels = [f"{material.id}_{light}_{kind}.png" for material in materials for light in LIGHTS for kind in kinds]
    return [*panels, "sheet.png", REPORT]


def clear(folder: Path, names: Sequence[str]) -> None:
    """Removes an earlier run's files, which must not pass for this one's, and nothing else in the folder."""
    for name in names:
        (folder / name).unlink(missing_ok=True)


def ssim(reference: FloatImage, candidate: FloatImage) -> float:
    """As ``aaa compare --mode pixel`` computes it."""
    if reference.shape != candidate.shape:
        raise AaaError("size_mismatch", f"The pictures are {reference.shape} and {candidate.shape}.")
    score: float = structural_similarity(reference, candidate, channel_axis=2, data_range=1.0)  # type: ignore[no-untyped-call]
    return float(score)


def match_exposure(photo: FloatImage, render: FloatImage) -> tuple[FloatImage, float]:
    """The photo at the render's exposure: one gain for the whole picture, in linear light. A camera's exposure is not
    a property of the surface; its colour balance and contrast are left alone."""
    linear = np.where(photo <= 0.04045, photo / 12.92, ((photo + 0.055) / 1.055) ** 2.4)
    target = np.where(render <= 0.04045, render / 12.92, ((render + 0.055) / 1.055) ** 2.4)
    mean = float(luminance(linear).mean())
    if mean <= 0.0:
        raise AaaError("bad_photo", "The photo is black.")
    gain = float(luminance(target).mean()) / mean
    linear = np.clip(linear * gain, 0.0, 1.0)
    return np.where(linear <= 0.0031308, linear * 12.92, 1.055 * linear ** (1 / 2.4) - 0.055), gain


def judge(score: float, control: float, limit: float) -> dict[str, Any]:
    """One panel's verdict: the score against the limit, if the control shows that the limit means something."""
    result: dict[str, Any] = {"ssim": score, "control_ssim": control}
    if not all(math.isfinite(value) and -1.0 <= value <= 1.0 for value in (score, control)):
        return result | {"status": CANNOT_TELL, "reason": "A score is not an SSIM."}
    if control >= limit:
        return result | {"status": CANNOT_TELL, "reason": "Another region of this material would pass too."}
    return result | {"status": PASS if score >= limit else FAIL}


def measure(folder: Path, materials: Sequence[Material], limit: float) -> dict[str, Any]:
    """Every material's scores and verdicts, and ``sheet.png``."""
    results: dict[str, Any] = {}
    for material in materials:
        shading = {}
        for light in LIGHTS:
            ours, control, source, cycles = (
                load(folder / f"{material.id}_{light}_{name}.png") for name in (SHEET, CONTROL, SOURCE, CYCLES)
            )
            shading[light] = judge(ssim(cycles, ours), ssim(cycles, control), limit) | {
                "uncompressed_ssim": ssim(cycles, source),
                "mean_abs_error": float(np.abs(cycles - ours).mean()),
                "sha256": _sha256(folder / f"{material.id}_{light}_{SHEET}.png"),
            }
        results[material.id] = {
            "shading": {"status": worst_status([str(each["status"]) for each in shading.values()]), "lights": shading},
            "photo": _photo_score(folder, material, limit),
            "source": material.source,
            "license": material.license,
            "regions": material.regions,
            "maps": {map_: {"file": path.name, "sha256": _sha256(path)} for map_, path in material.maps.items()},
        }
    _sheet(folder, results)
    return results


def _photo_score(folder: Path, material: Material, limit: float) -> dict[str, Any]:
    if material.photo is None:
        return {"status": CANNOT_TELL, "reason": "There is no licensed photo of this patch of this surface."}
    photo = material.photo
    ours, control = (load(folder / f"{material.id}_{photo.light}_{name}.png") for name in (SHEET, CONTROL))
    picture = load(photo.file, (ours.shape[1], ours.shape[0]))
    matched, gain = match_exposure(picture, ours)
    return judge(ssim(matched, ours), ssim(match_exposure(picture, control)[0], control), limit) | {
        "light": photo.light,
        "exposure_gain": gain,
        "author": photo.author,
        "license": photo.license,
        "source": photo.source,
        "sha256": _sha256(photo.file),
    }


def verdict(results: Mapping[str, Mapping[str, Any]], reference: str) -> dict[str, Any]:
    """All materials against one reference (``shading`` or ``photo``). R10 asks for ten: fewer can fail, not pass."""
    statuses = [result[reference]["status"] for result in results.values()]
    summary: dict[str, Any] = {"status": worst_status(statuses)}
    summary |= {name: statuses.count(name) for name in (PASS, FAIL, CANNOT_TELL)}
    if summary["status"] == PASS and len(statuses) < MATERIALS_NEEDED:
        reason = f"{len(statuses)} materials, but the bar is for {MATERIALS_NEEDED}."
        return summary | {"status": CANNOT_TELL, "reason": reason}
    return summary


def _sheet(folder: Path, results: Mapping[str, Mapping[str, Any]], side: int = 256) -> None:
    """A row per material: each light in Godot and in Cycles, with the score."""
    gap, header = 4, 20
    sheet = Image.new("RGB", (len(LIGHTS) * 2 * (side + gap), len(results) * (side + header)), "white")
    draw = ImageDraw.Draw(sheet)
    for row, (name, result) in enumerate(results.items()):
        y = row * (side + header)
        for column, light in enumerate(LIGHTS):
            x = column * 2 * (side + gap)
            scored = result["shading"]["lights"][light]
            draw.text((x + 4, y + 4), f"{name}, {light}: Godot | Cycles, SSIM {scored['ssim']:.3f}", fill="black")
            for offset, kind in ((0, SHEET), (side + gap, CYCLES)):
                with Image.open(folder / f"{name}_{light}_{kind}.png") as image:
                    small = image.convert("RGB").resize((side, side), Image.Resampling.LANCZOS)
                sheet.paste(small, (x + offset, y + header))
    sheet.save(folder / "sheet.png")


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


# --- the price of layers ---------------------------------------------------------------------------------------


def layer_changes(folder: Path) -> dict[str, float]:
    """How much each layer alone changes the picture, as a mean over its pixels."""
    base = load(folder / "base.png")
    return {layer: float(np.abs(load(folder / f"{layer}.png") - base).mean()) for layer in LAYERS}


def judge_cost(raw: Mapping[str, Any], changes: Mapping[str, float], config: CostConfig) -> dict[str, Any]:
    """The layered surface's GPU time less the plain one's, per round. Only a complete run on the GPU and at the size
    the bar is set for can pass or fail."""
    result: dict[str, Any] = dict(raw) | {
        "layer_changes": dict(changes),
        "limit_ms": config.limit_ms,
        "reference_gpu": config.gpu,
        "reference_size": list(COST_SIZE),
    }
    problem = _device_problem(raw, config) or _run_problem(raw, changes, config)
    if problem:
        return result | {"status": CANNOT_TELL, "reason": problem}
    costs = [sides["layered"]["gpu_total_ms"] - sides["base"]["gpu_total_ms"] for sides in raw["rounds"]]
    result |= {"layers_gpu_ms": statistics.median(costs), "lowest_ms": min(costs), "highest_ms": max(costs)}
    if min(costs) <= 0.0:
        reason = "A round came out at zero or less, so the noise is as large as the cost."
        return result | {"status": CANNOT_TELL, "reason": reason}
    if max(costs) <= config.limit_ms:
        return result | {"status": PASS}
    if min(costs) > config.limit_ms:
        return result | {"status": FAIL, "reason": f"Every round is over {config.limit_ms} ms."}
    return result | {"status": CANNOT_TELL, "reason": f"The rounds lie on both sides of {config.limit_ms} ms."}


def _run_problem(raw: Mapping[str, Any], changes: Mapping[str, float], config: CostConfig) -> str | None:
    """Why the timings cannot be used at all: not every layer, round or sample, or a number that is none."""
    if raw.get("layers") != list(LAYERS):
        return f"The run must time the layers {', '.join(LAYERS)}, got {raw.get('layers')!r}."
    for layer in LAYERS:
        change = _positive(changes.get(layer))
        if change is None or change < MIN_LAYER_CHANGE:
            return f"The layer {layer} does not show in the picture, so its cost was not timed."
    rounds = raw.get("rounds")
    if not isinstance(rounds, list) or len(rounds) != config.rounds:
        return f"The run does not have the {config.rounds} rounds asked for."
    for number, sides in enumerate(rounds, 1):
        for side in SIDES:
            sample = sides.get(side) if isinstance(sides, dict) else None
            if not isinstance(sample, dict):
                return f"Round {number}, {side}: there is no sample."
            if _positive(sample.get("gpu_total_ms")) is None:
                return f"Round {number}, {side}: the GPU time is missing, zero or not a number."
            frames = sample.get("gpu_frames")
            if not isinstance(frames, int) or isinstance(frames, bool) or frames < MIN_GPU_FRAMES:
                return f"Round {number}, {side}: {frames!r} frames with GPU timestamps, {MIN_GPU_FRAMES} are needed."
    return None


def _device_problem(raw: Mapping[str, Any], config: CostConfig) -> str | None:
    """Why good timings say nothing about the bar: an unknown source, another card or another picture size."""
    for key in ("engine", "gpu", "vendor", "device_type", "api_version"):
        if not _known(raw.get(key)):
            return f"The run does not name its {key}."
    if raw["device_type"] != "discrete" or not _is_model(raw["gpu"], raw["vendor"], config.gpu):
        return f"Timed on {raw['gpu']} ({raw['vendor']}, {raw['device_type']}), but the bar is for {config.gpu}."
    driver = raw.get("driver_info")
    if not isinstance(driver, list) or len(driver) < 2 or not all(_known(part) for part in driver):
        return f"The GPU driver's name and version are unknown ({driver!r}). On Linux Godot asks lspci and modinfo."
    if raw.get("size") != list(COST_SIZE):
        return f"Timed at {raw.get('size')}, but the bar is for {COST_SIZE[0]}x{COST_SIZE[1]}."
    return None


def _positive(value: object) -> float | None:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value) if math.isfinite(value) and value > 0.0 else None


def _known(value: object) -> bool:
    return isinstance(value, str) and value.strip().lower() not in ("", "unknown")


def _is_model(name: str, vendor: str, model: str) -> bool:
    """Whether the adapter is this very model from a known vendor, by its whole name."""
    brands = BRANDS.get(vendor, ())
    known = any(name.startswith(f"{brand} ") for brand in brands)
    names = {model, *(f"{brand} {model}" for brand in brands)}
    return known and name.lower() in {full.strip().lower() for full in names}


def worst_status(statuses: Sequence[str]) -> str:
    """Fail before cannot tell before pass. Nothing judged is not a pass."""
    if FAIL in statuses:
        return FAIL
    return CANNOT_TELL if CANNOT_TELL in statuses or PASS not in statuses else PASS
