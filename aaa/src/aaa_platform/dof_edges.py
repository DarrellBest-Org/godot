"""Depth of field at the edges between sharp and blurred things, against Blender Cycles (P5, ``aaa dof-edges``).

``slices/dof/dof_edges.gd`` draws the near and far cases of the depth of field scene, and
``blender_scripts/dof_render.py`` path-traces the same quads through the same lens. This module holds
``AaaDepthOfField`` to a mean FLIP in a band round each named edge. ``dof_cost.gd`` times the effect apart from that.

A band is every pixel in which the lens mixes the two sides of an edge, so neither far background nor the inside of an
object in focus dilutes the number. Each band checks itself first: the mean of many sharp pictures from points on the
lens (Godot's own scene, no effect) must pass, or the two do not show the same thing, and a picture with a halo put in
must fail, or the band would not show one. If either is wrong there is no verdict on the effect there.
"""

from __future__ import annotations

import math
import statistics
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any, TypeGuard

import numpy as np
from PIL import Image, ImageDraw
from scipy.ndimage import distance_transform_edt
from scipy.signal import fftconvolve

from aaa_platform import compare as image_compare
from aaa_platform import depth_of_field
from aaa_platform.compare import FloatImage
from aaa_platform.errors import AaaError

BLENDER_SCRIPT = Path(__file__).resolve().parent / "blender_scripts" / "dof_render.py"
PASS, FAIL, CANNOT_TELL, NOT_CHECKED = "pass", "fail", "cannot_tell", "not_checked"
CASES = ("bar", "near")  # in focus before a blurred wall; blurred before a wall in focus
NAMED = ("bar", "card")  # the quads whose edges are measured, in each case
REGIONS = tuple(f"{case}_{name}" for case in CASES for name in NAMED)
OURS, ACCUMULATION, SEEDED = "ours", "accumulation", "seeded_halo"
DEFAULT_SIZE = (1280, 720)
DEFAULT_SAMPLES = 128
DEFAULT_POINTS = 128
F_STOP = 1.4
DEFAULT_LIMIT_FLIP = 0.1
COST_SIZE = (2560, 1440)
SIDES = ("effect", "none")
DEFAULT_LIMIT_MS = 1.0
# The whole name its driver gives; docs/features/README.md, "Reference hardware and frame budget"
DEFAULT_GPU = "NVIDIA GeForce RTX 3080"
MIN_GPU_FRAMES = 20

Mask = np.ndarray


@dataclass(frozen=True)
class CostConfig:
    """How long to time the effect, and the bar it is held to."""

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


def check_request(size: tuple[int, int], samples: int, points: int, limit_flip: float) -> None:
    if size[0] * 9 != size[1] * 16 or not 360 <= size[1] <= 2160:
        raise AaaError("bad_request", f"The scene is laid out for 16:9, 640x360 to 3840x2160, got {size}.")
    if not 1 <= samples <= 4096:
        raise AaaError("bad_request", f"samples must be 1 to 4096, got {samples}.")
    if not 16 <= points <= 1024:
        raise AaaError("bad_request", f"points must be 16 to 1024, got {points}.")
    if not 0.0 < limit_flip < 1.0:
        raise AaaError("bad_request", f"limit_flip must be between 0 and 1, got {limit_flip}.")


@dataclass(frozen=True)
class Edge:
    """A named quad in the picture: its box in pixels (left, top, right, bottom), its blur radius and that of what is
    behind it."""

    box: tuple[float, float, float, float]
    own_blur: float
    blur_behind: float


def edges(info: Mapping[str, Any], case: str) -> dict[str, Edge]:
    """The named quads of a case, projected as Godot's camera at the origin sees them."""
    width, height = info["size"]
    pixels = height / (2.0 * math.tan(math.radians(info["fov_degrees"]) / 2.0))  # a metre's height at 1 m

    def blur(distance: float) -> float:
        lens = (info["focus_m"], info["focal_mm"], info["f_stop"], info["sensor_mm"], height)
        return depth_of_field.circle_of_confusion(distance, *lens) / 2.0

    quads = info["cases"][case]
    farthest = max(-corner[2] for quad in quads for corner in quad["corners"])
    found = {}
    for quad in quads:
        if quad["name"] not in NAMED:
            continue
        across = [width / 2.0 + pixels * x / -z for x, _, z in quad["corners"]]
        down = [height / 2.0 - pixels * y / -z for _, y, z in quad["corners"]]
        box = (min(across), min(down), max(across), max(down))
        found[quad["name"]] = Edge(box, blur(-quad["corners"][0][2]), blur(farthest))
    if set(found) != set(NAMED):
        raise AaaError("dof_edges_failed", f"The {case} case has no quads named {sorted(set(NAMED) - set(found))}.")
    return found


def inside(edge: Edge, size: tuple[int, int]) -> Mask:
    x, y = np.arange(size[0]) + 0.5, (np.arange(size[1]) + 0.5)[:, None]
    left, top, right, bottom = edge.box
    covered: Mask = (x > left) & (x < right) & (y > top) & (y < bottom)
    return covered


def band(edge: Edge, size: tuple[int, int]) -> Mask:
    """The pixels where the lens mixes both sides of the edge. Outwards that is as far as either side is blurred.
    Inwards only the object's own blur lets anything through; the pixel on the edge itself always counts."""
    covered = inside(edge, size)
    inwards = distance_transform_edt(covered) <= max(edge.own_blur, 1.0)
    outwards = distance_transform_edt(~covered) <= max(edge.own_blur, edge.blur_behind, 1.0)
    mixed: Mask = np.where(covered, inwards, outwards)
    return mixed


def seed_halo(sharp: FloatImage, named: Sequence[Edge]) -> FloatImage:
    """The sharp picture blurred the wrong way, with no regard for what lies in front of what. Before a blurred wall,
    the object in focus is smeared into the wall round it (the halo). An object blurred in front of the focus keeps a
    hard outline, with its blur cut off there."""
    size = (sharp.shape[1], sharp.shape[0])
    halo = sharp.copy()
    behind = max(edge.blur_behind for edge in named)
    if behind >= 1.0:
        halo = _spread(sharp, behind)
    for edge in named:
        covered = inside(edge, size)
        halo[covered] = (_spread(sharp, edge.own_blur) if edge.own_blur >= 1.0 else sharp)[covered]
    return halo


def _spread(picture: FloatImage, radius: float) -> FloatImage:
    """An even disc of ``radius`` pixels over every pixel."""
    fine, reach = 8, math.ceil(radius) + 1
    side = (np.arange((2 * reach + 1) * fine) + 0.5) / fine - reach - 0.5
    cover = (np.hypot(*np.meshgrid(side, side)) < radius).astype(float)
    disc = cover.reshape(2 * reach + 1, fine, 2 * reach + 1, fine).mean(axis=(1, 3))
    disc /= disc.sum()
    padded = np.pad(picture, ((reach, reach), (reach, reach), (0, 0)), mode="edge")
    return np.stack([fftconvolve(padded[..., i], disc, mode="valid") for i in range(3)], axis=-1)


def judge_region(flip: Mapping[str, float], limit: float) -> dict[str, Any]:
    """The verdict on the effect at one edge, from the mean FLIP of the effect and of both controls."""
    invalid = [name for name in (OURS, ACCUMULATION, SEEDED) if not _is_flip(flip.get(name))]
    if invalid:
        return {"status": CANNOT_TELL, "problems": [f"No FLIP from 0 to 1 for {', '.join(invalid)}."]}
    problems = []
    if flip[ACCUMULATION] > limit:
        problems.append(
            f"The accumulated picture is at {flip[ACCUMULATION]:.3f}, so Godot and Cycles do not show the same edge."
        )
    if flip[SEEDED] <= limit:
        problems.append(f"The seeded halo is only at {flip[SEEDED]:.3f}, so this edge would not show one.")
    status = CANNOT_TELL if problems else PASS if flip[OURS] <= limit else FAIL
    return {"status": status, "problems": problems}


def judge_regions(regions: Mapping[str, Mapping[str, Any]]) -> str:
    """One status for all named edges. A missing or unknown edge is no pass."""
    statuses = [region["status"] for region in regions.values()]
    return worst_status(statuses + ([] if set(regions) == set(REGIONS) else [CANNOT_TELL]))


def measure(folder: Path, info: Mapping[str, Any], limit: float) -> dict[str, Any]:
    """Every named edge of a run, and <case>_edges.png: the effect, Cycles, the seeded halo and the effect's FLIP."""
    size = (int(info["size"][0]), int(info["size"][1]))
    regions: dict[str, Any] = {}
    for case in CASES:
        named = edges(info, case)
        poses = folder / f"{case}_poses.rgbh"
        sharp = depth_of_field.load(folder / f"{case}_sharp.rgbh", size)
        pictures = {
            OURS: depth_of_field.load(folder / f"{case}_ours.rgbh", size),
            ACCUMULATION: depth_of_field.mean_of_poses(poses, size, int(info["points"])),
            SEEDED: seed_halo(sharp, list(named.values())),
        }
        poses.unlink()  # hundreds of megabytes
        truth = np.fromfile(folder / f"{case}_cycles.rgbf", np.float32).reshape(size[1], size[0], 3).astype(np.float64)
        # Clipped at white, a halo on a wall brighter than white cannot be seen: expose for the brightest surface.
        exposure = 1.0 / max(1.0, *(quad["light"] for quad in info["cases"][case]))
        for name, picture in {**pictures, "cycles": truth}.items():
            if not np.isfinite(picture).all():
                raise AaaError("bad_picture", f"The {case} case's {name} picture has pixels that are not numbers.")
        reference = depth_of_field.shown(truth * exposure)
        displayed = {name: depth_of_field.shown(picture * exposure) for name, picture in pictures.items()}
        errors = {name: image_compare._flip(reference, picture)[0] for name, picture in displayed.items()}
        bands = np.zeros((size[1], size[0]), bool)
        for name, edge in named.items():
            mixed, covered = band(edge, size), inside(edge, size)
            bands |= mixed
            flip = {kind: float(error[mixed].mean()) for kind, error in errors.items()}
            regions[f"{case}_{name}"] = {
                **judge_region(flip, limit),
                "flip": flip,
                "ours_outside": float(errors[OURS][mixed & ~covered].mean()),
                "ours_inside": float(errors[OURS][mixed & covered].mean()),
                "blur_radius_px": round(max(edge.own_blur, edge.blur_behind), 2),
                "pixels": int(mixed.sum()),
                "exposure": exposure,
            }
        error = np.repeat(np.where(bands, errors[OURS], 0.0)[..., None], 3, axis=2)
        _sheet(
            [
                ("AaaDepthOfField", displayed[OURS]),
                ("Cycles", reference),
                ("seeded halo", displayed[SEEDED]),
                ("FLIP of AaaDepthOfField in the measured bands", error),
            ],
            folder / f"{case}_edges.png",
        )
    return regions


def _sheet(pictures: Sequence[tuple[str, FloatImage]], path: Path) -> None:
    height, width = pictures[0][1].shape[:2]
    sheet = Image.new("RGB", (width * 2, (height + 24) * 2), "white")
    draw = ImageDraw.Draw(sheet)
    for number, (title, picture) in enumerate(pictures):
        x, y = width * (number % 2), (height + 24) * (number // 2)
        draw.text((x + 6, y + 6), title, fill="black")
        sheet.paste(Image.fromarray((np.clip(picture, 0.0, 1.0) * 255.0 + 0.5).astype(np.uint8)), (x, y + 24))
    sheet.save(path)


def judge_cost(raw: Mapping[str, Any], config: CostConfig) -> dict[str, Any]:
    """The effect's GPU time in each case: the frame with it less the frame without, per round. Only a complete
    recording from the GPU the bar is set for can pass or fail it."""
    result: dict[str, Any] = {key: value for key, value in raw.items() if key != "cases"}
    result |= {"limit_ms": config.limit_ms, "reference_gpu": config.gpu}
    gpu = raw.get("gpu")
    unsaid = [key for key in ("engine", "gpu", "vendor", "device_type", "api_version") if not _is_text(raw.get(key))]
    if unsaid or not isinstance(raw.get("software"), bool):
        reason = f"The recording does not say which engine and GPU it is from ({', '.join(unsaid) or 'software'})."
        return result | {"status": CANNOT_TELL, "reason": reason}
    if raw["software"]:
        return result | {"status": CANNOT_TELL, "reason": f"{gpu} is a software renderer: no GPU was timed."}
    driver = raw.get("driver_info")
    if not isinstance(driver, list) or len(driver) != 2 or not all(_is_text(part) for part in driver):
        reason = f"The GPU driver's name and version are unknown ({driver!r}). On Linux Godot asks lspci and modinfo."
        return result | {"status": CANNOT_TELL, "reason": reason}
    problem = _incomplete(raw, config.rounds)
    if problem:
        return result | {"status": CANNOT_TELL, "reason": problem}
    cases = {case: _case_cost(raw["cases"][case], config.limit_ms) for case in CASES}
    result["cases"] = cases
    if not _same_device(raw, config.gpu):
        return result | {
            "status": CANNOT_TELL,
            "reason": f"Timed on {gpu} ({raw['vendor']}, {raw['device_type']}), but the bar is for {config.gpu}.",
        }
    return result | {"status": worst_status([case["status"] for case in cases.values()])}


def _incomplete(raw: Mapping[str, Any], rounds: int) -> str | None:
    """What a recording lacks for a verdict."""
    if tuple(raw.get("size") or ()) != COST_SIZE:
        return f"Timed at {raw.get('size')}, but the bar is for {COST_SIZE[0]}x{COST_SIZE[1]}."
    cases = raw.get("cases") or {}
    if set(cases) != set(CASES):
        return f"Timed the cases {sorted(cases)}, not {sorted(CASES)}."
    for case, timed in cases.items():
        if len(timed) != rounds:
            return f"The {case} case has {len(timed)} rounds, not {rounds}."
        for sides in timed:
            for side in SIDES:
                numbers = sides.get(side) or {}
                milliseconds, frames = numbers.get("gpu_total_ms"), numbers.get("gpu_frames")
                if not _finite(milliseconds) or milliseconds <= 0.0:
                    return f"A round of the {case} case has no GPU time for the side '{side}'."
                if not isinstance(frames, int) or isinstance(frames, bool) or frames < MIN_GPU_FRAMES:
                    return f"A round of the {case} case has {frames} timed frames, not {MIN_GPU_FRAMES} or more."
    return None


def _case_cost(rounds: Sequence[Mapping[str, Any]], limit_ms: float) -> dict[str, Any]:
    costs = [sides["effect"]["gpu_total_ms"] - sides["none"]["gpu_total_ms"] for sides in rounds]
    result: dict[str, Any] = {
        "effect_gpu_ms": statistics.median(costs),
        "lowest_ms": min(costs),
        "highest_ms": max(costs),
    }
    if min(costs) <= 0.0:
        reason = "A round came out at zero or less, so the noise is as large as the cost."
        return result | {"status": CANNOT_TELL, "reason": reason}
    if max(costs) <= limit_ms:
        return result | {"status": PASS}
    if min(costs) > limit_ms:
        return result | {"status": FAIL, "reason": f"Every round is over {limit_ms} ms."}
    return result | {"status": CANNOT_TELL, "reason": f"The rounds lie on both sides of {limit_ms} ms."}


def _same_device(raw: Mapping[str, Any], wanted: str) -> bool:
    """Whether the recording is from exactly that model: a 3080 Ti, a laptop's 3080 or a name that only contains the
    wanted one is another GPU. The vendor id's name must agree with the device's, and it must be a card."""
    name = " ".join(raw["gpu"].split()).casefold()
    return (
        name == " ".join(wanted.split()).casefold()
        and name.startswith(raw["vendor"].strip().casefold() + " ")
        and raw["device_type"] == "discrete"
    )


def _is_text(value: object) -> bool:
    return isinstance(value, str) and value.strip().casefold() not in ("", "unknown")


def _is_flip(value: object) -> bool:
    return _finite(value) and 0.0 <= value <= 1.0


def _finite(value: object) -> TypeGuard[float]:
    return isinstance(value, int | float) and not isinstance(value, bool) and math.isfinite(value)


def worst_status(statuses: Sequence[str]) -> str:
    """Fail before cannot tell before pass. Nothing judged is not a pass."""
    if FAIL in statuses:
        return FAIL
    return CANNOT_TELL if CANNOT_TELL in statuses or PASS not in statuses else PASS
