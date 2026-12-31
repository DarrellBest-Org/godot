"""How far pictures of the test room are from the Cycles reference, region by region.

    python3 report.py REFERENCE_FOLDER OUT_FOLDER PICTURE.png...

REFERENCE_FOLDER comes from `cycles_room.py`, and `room.gd` writes PICTURE.json beside each picture. Writes report.json,
sheet.png (the pictures, and their error as colour) and crops.png (every region from every picture), and prints a table.
Exits with 1 when something could not be measured, not when a method misses a limit: a miss is a result.

Stops are measured as `aaa reference` does (the mean log2 ratio of a region), but nothing is scaled to match: both
sides render the same light at exposure 1 with a linear tonemapper, so a picture that is too dark everywhere fails.
"""

from __future__ import annotations

import hashlib
import json
import math
import sys
from pathlib import Path
from typing import Any

import numpy as np
from measure import LUMA, linear
from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).resolve().parent
FLOOR = 1e-3  # As in aaa_platform.reference.
LIMITS = {"medium": 1.0, "high": 0.5}  # Stops, from aaa/docs/features/R3-dynamic-global-illumination.md.
CLIP = 0.97  # Brighter than this in the reference, a picture of 8 bits cannot follow it.
SUNLIT_EDGE = 5  # Pixels left out around sunlight: shadow edges are the shadow map's business.
LEAST_LEFT = 0.2  # A region with less than this share of its pixels left is not judged.
MOST_NOISE = 0.05  # Stops. A region that moves by more with half the reference's samples is not judged.
BUDGET_MS = 2.5
BUDGET_SIZE = [2560, 1440]
BUDGET_CARD = "NVIDIA GeForce RTX 3080"
LEAST_FRAMES = 30
CPU_ADAPTER = 4  # RenderingDevice.DEVICE_TYPE_CPU
# What the names of passes that only bounce light needs contain.
GI_PASSES = ("GI", "Final Gather", "Ray Tracing Scene")
# Settings that belong to a way of bouncing light. Runs must agree on every other one before their times are compared.
METHOD_SETTINGS = {"GI_GATHER", "GI_INSET", "GI_MARGIN", "ray_tracing"}
CONDITIONS = {"GI_SUN", "GI_FRAMES", "GI_SKY_LINEAR", "GI_PERF", "vsync", "renderer"}  # Every run has to record these.

Report = dict[str, Any]


class Reference:
    def __init__(self, folder: Path) -> None:
        self.receipt: Report = json.loads((folder / "reference.json").read_text(encoding="utf-8"))
        file = folder / "reference.npy"
        if hashlib.sha256(file.read_bytes()).hexdigest() != self.receipt["sha256"]:
            raise SystemExit(f"{file} is not the one its receipt describes. Render it again.")
        self.light = np.load(file).astype(np.float64)
        self.luma = self.light @ LUMA
        self.halves = [(self.light + sign * np.load(folder / "noise.npy")) @ LUMA for sign in (1, -1)]
        sunlit = np.load(folder / "direct.npy").max(axis=2) > 0
        self.usable = ~(_grown(sunlit, SUNLIT_EDGE) | (self.light.max(axis=2) >= CLIP))


def _grown(mask: np.ndarray, by: int) -> np.ndarray:
    """The mask and everything within ``by`` pixels of it, along each axis."""
    padded = np.pad(mask, by)
    grown = np.zeros_like(mask)
    height, width = mask.shape
    for y in range(2 * by + 1):
        for x in range(2 * by + 1):
            grown |= padded[y : y + height, x : x + width]
    return grown


def _window(box: list[float], shape: tuple[int, ...]) -> tuple[slice, slice]:
    x0, y0, x1, y1 = box
    height, width = shape[:2]
    return slice(round(y0 * height), round(y1 * height)), slice(round(x0 * width), round(x1 * width))


def _stops(picture: np.ndarray, reference: np.ndarray) -> np.ndarray:
    result: np.ndarray = np.log2((picture + FLOOR) / (reference + FLOOR))
    return result


def measure_region(picture: np.ndarray, reference: Reference, box: list[float]) -> Report:
    """``stops`` is positive where the picture is too bright. It is None, with a reason, where nothing can be said."""
    window = _window(box, picture.shape)
    usable = reference.usable[window]
    result: Report = {"used": round(float(usable.mean()), 3), "stops": None}
    if usable.mean() < LEAST_LEFT:
        return {**result, "reason": "mostly sunlit or clipped"}
    noise = max(abs(float(_stops(half, reference.luma)[window][usable].mean())) for half in reference.halves)
    result["reference_noise"] = round(noise, 4)
    if result["reference_noise"] > MOST_NOISE:
        return {**result, "reason": "the reference is too noisy, use more samples"}
    error = _stops(picture[window] @ LUMA, reference.luma[window])[usable]
    return {**result, "stops": float(error.mean()), "mean_abs_stops": round(float(np.abs(error).mean()), 3)}


def verdict(regions: dict[str, Report], limit: float) -> str:
    """``fail`` as soon as one region misses the limit, ``unavailable`` when the rest cannot all be judged."""
    values = [region["stops"] for region in regions.values()]
    if any(value is not None and abs(value) > limit for value in values):
        return "fail"
    return "pass" if values and None not in values else "unavailable"


def _faulty(values: Any) -> bool:
    """Whether a list of times holds anything that is not a time."""
    if not isinstance(values, list):
        return True
    return any(type(v) not in (int, float) or not math.isfinite(v) or v < 0 for v in values)


def _frame_ms(run: Report) -> tuple[float, str | None]:
    """The median GPU time of a run's frames, or why its recording cannot be used."""
    perf = run.get("perf")
    if not perf:
        return 0.0, "no times recorded (GI_PERF)"
    samples = perf.get("samples", {}).get("render_gpu_ms")
    if _faulty(samples):
        return 0.0, "its frame times are missing, or not all finite and at least 0"
    # Godot answers 0 until the first measured frame is back.
    if sum(v > 0 for v in samples) < LEAST_FRAMES:
        return 0.0, f"fewer than {LEAST_FRAMES} frames were timed"
    median = float(np.median(samples))
    return median, None if median > 0 else "most frames have no time"


def _differences(run: Report, other: Report) -> list[str]:
    """What two runs do not share, apart from the bounce light itself. Something neither recorded counts too."""
    settings, others = run.get("settings", {}), other.get("settings", {})
    unlike = [key for key in ("room", "size", "engine", "adapter") if not run.get(key) or run[key] != other.get(key)]
    shared = (settings.keys() | others.keys() | CONDITIONS) - METHOD_SETTINGS
    return unlike + sorted(key for key in shared if settings.get(key) is None or settings[key] != others.get(key))


def gi_time(run: Report, baselines: dict[str, Report]) -> Report:
    """What the bounce light costs: the frame's GPU time less that of the same frame without any (GI_METHOD=none).

    Named passes alone would miss the relighting of the probes, which has no timestamp of its own. They are listed too.
    Two runs are only compared when they share every condition, and a difference that is not above 0 is noise or a
    fault, not a pass. Only the reference card at the reference size is held against the budget.
    """

    def unavailable(reason: str) -> Report:
        return {"verdict": "unavailable", "reason": reason}

    if run["method"] == "none":
        return unavailable("this is the frame without bounce light")
    adapter = run["adapter"]
    if adapter["type"] == CPU_ADAPTER:
        return unavailable(f"{adapter['name']} is a software renderer")
    whole, fault = _frame_ms(run)
    if fault:
        return unavailable(fault)
    differences = {name: _differences(run, other) for name, other in baselines.items()}
    matching = [name for name, unlike in differences.items() if not unlike]
    if len(matching) != 1:
        return {**unavailable(f"{len(matching)} frames without bounce light match, not 1"), "differences": differences}
    name = matching[0]
    without, fault = _frame_ms(baselines[name])
    if fault:
        return unavailable(f"{name}: {fault}")
    passes = run["perf"].get("passes_gpu_ms")
    if not passes or _faulty([row.get(key) for row in passes for key in ("median", "p95")]):
        return unavailable("the pass times are missing, or not all finite and at least 0 (--gpu-profile)")
    cost = whole - without
    result = {
        "adapter": adapter["name"],
        "size": run["size"],
        "frame_ms": round(whole, 3),
        "baseline": {"name": name, "frame_ms": round(without, 3), "settings": baselines[name]["settings"]},
        "gi_ms": round(cost, 3),
        "passes": [row for row in passes if any(part in row["pass"] for part in GI_PASSES)],
    }
    if cost <= 0:
        return {**result, **unavailable("the frame took no longer than the one without bounce light")}
    if adapter["name"] != BUDGET_CARD or run["size"] != BUDGET_SIZE:
        wanted = f"{BUDGET_CARD} at {BUDGET_SIZE[0]}x{BUDGET_SIZE[1]}"
        return {**result, **unavailable(f"the budget is for {wanted}")}
    return {**result, "verdict": "pass" if cost <= BUDGET_MS else "fail"}


def _load(picture: Path, reference: Reference) -> tuple[Report, np.ndarray]:
    run: Report = json.loads(picture.with_suffix(".json").read_text(encoding="utf-8"))
    for key in ("room", "size"):
        if run[key] != reference.receipt[key]:
            raise SystemExit(f"{picture} and the reference differ in {key}. Render the reference again.")
    light = linear(str(picture))
    if light.shape != reference.light.shape:
        raise SystemExit(f"{picture} has another size than its receipt says.")
    return run, light


def build(reference: Reference, pictures: list[Path], regions: dict[str, Any]) -> tuple[Report, dict[str, np.ndarray]]:
    loaded = {path.stem: _load(path, reference) for path in pictures}
    without = {name: run for name, (run, _) in loaded.items() if run["method"] == "none"}
    methods: Report = {}
    for path in pictures:
        run, light = loaded[path.stem]
        measured = {name: measure_region(light, reference, region["box"]) for name, region in regions.items()}
        methods[path.stem] = {
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "run_sha256": hashlib.sha256(path.with_suffix(".json").read_bytes()).hexdigest(),
            "engine": run["engine"],
            "adapter": run["adapter"],
            "settings": run["settings"],
            # Judged before rounding: 0.5004 misses a limit of 0.5.
            "stops": {tier: {"limit": limit, "verdict": verdict(measured, limit)} for tier, limit in LIMITS.items()},
            "regions": {name: _rounded(region) for name, region in measured.items()},
            "time": {"budget_ms": BUDGET_MS, **gi_time(run, without)},
        }
    receipt = {key: value for key, value in reference.receipt.items() if key != "room"}
    return {"reference": receipt, "regions": regions, "methods": methods}, {k: v[1] for k, v in loaded.items()}


def _rounded(region: Report) -> Report:
    return region if region["stops"] is None else {**region, "stops": round(region["stops"], 3)}


def _to_image(light: np.ndarray) -> Image.Image:
    light = light.clip(0.0, 1.0)
    srgb = np.where(light <= 0.0031308, light * 12.92, 1.055 * np.maximum(light, 0.0031308) ** (1 / 2.4) - 0.055)
    return Image.fromarray((srgb * 255 + 0.5).astype(np.uint8))


def _error_image(picture: np.ndarray, reference: Reference) -> Image.Image:
    """Red is too bright, blue too dark, full colour from 2 stops; grey is left out."""
    stops = (_stops(picture @ LUMA, reference.luma) / 2).clip(-1, 1)[..., None]
    red, blue = np.array([0.85, 0.1, 0.05]), np.array([0.05, 0.25, 0.9])
    colour = 1 - np.abs(stops) * (1 - np.where(stops > 0, red, blue))
    return Image.fromarray((np.where(reference.usable[..., None], colour, 0.45) * 255).astype(np.uint8))


def _text(canvas: Image.Image, at: tuple[int, int], text: str, size: int = 16) -> None:
    ImageDraw.Draw(canvas).text(at, text, fill="white", font=ImageFont.load_default(size=size))


def draw_sheet(reference: Reference, lights: dict[str, np.ndarray], report: Report, target: Path) -> None:
    """One row a picture: the picture, the reference with the regions marked, the error."""
    width, row = 640, 392
    height = row - 32
    marked = _to_image(reference.light)
    pen = ImageDraw.Draw(marked)
    for region in report["regions"].values():
        rows, columns = _window(region["box"], reference.light.shape)
        pen.rectangle((columns.start, rows.start, columns.stop, rows.stop), outline="yellow", width=2)
    canvas = Image.new("RGB", (width * 3, row * len(lights)), "black")
    for index, (name, light) in enumerate(lights.items()):
        images = (_to_image(light), marked, _error_image(light, reference))
        for column, image in enumerate(images):
            canvas.paste(image.resize((width, height), Image.Resampling.LANCZOS), (column * width, index * row + 32))
        method = report["methods"][name]
        stops = method["stops"]
        judged = ", ".join(f"{tier} (within {stops[tier]['limit']:g}): {stops[tier]['verdict']}" for tier in stops)
        top = index * row + 6
        _text(canvas, (8, top), f"{name} · {method['engine']['string']}")
        _text(canvas, (width + 8, top), "Cycles, with the measured regions")
        _text(canvas, (2 * width + 8, top), f"Error, red too bright, full at 2 stops. {judged}")
    canvas.save(target)


def draw_crops(reference: Reference, lights: dict[str, np.ndarray], report: Report, target: Path) -> None:
    """One row a region, with the same pixels from the reference and every picture."""
    cell, label, row = 220, 150, 146
    height = row - 26
    canvas = Image.new("RGB", (label + cell * (len(lights) + 1), 28 + row * len(report["regions"])), "black")
    for column, name in enumerate(["cycles", *lights]):
        _text(canvas, (label + column * cell + 4, 6), name)
    for index, (region, about) in enumerate(report["regions"].items()):
        top = 28 + index * row
        _text(canvas, (6, top + 24), region)
        window = _window(about["box"], reference.light.shape)
        for column, light in enumerate([reference.light, *lights.values()]):
            crop = _to_image(light[window])
            crop.thumbnail((cell - 6, height))
            if crop.height < height and crop.width < cell - 6:
                scale = min((cell - 6) / crop.width, height / crop.height)
                crop = crop.resize((round(crop.width * scale), round(crop.height * scale)), Image.Resampling.NEAREST)
            canvas.paste(crop, (label + column * cell, top + 24))
        for column, name in enumerate(lights, start=1):
            stops = report["methods"][name]["regions"][region]["stops"]
            text = "not judged" if stops is None else f"{stops:+.2f} stops"
            _text(canvas, (label + column * cell, top + 3), text, 14)
    canvas.save(target)


def print_table(report: Report) -> None:
    methods = report["methods"]
    print("| Region | " + " | ".join(methods) + " |\n|" + "---|" * (len(methods) + 1))
    for region in report["regions"]:
        values = [method["regions"][region]["stops"] for method in methods.values()]
        print(f"| {region} | " + " | ".join("n/a" if v is None else f"{v:+.2f}" for v in values) + " |")
    for tier, limit in LIMITS.items():
        verdicts = (method["stops"][tier]["verdict"] for method in methods.values())
        print(f"| {tier}, within {limit:g} | " + " | ".join(verdicts) + " |")
    print("| GI ms | " + " | ".join(str(m["time"].get("gi_ms", m["time"]["verdict"])) for m in methods.values()) + " |")


def main() -> None:
    if len(sys.argv) < 4:
        raise SystemExit(__doc__)
    folder, out, pictures = Path(sys.argv[1]), Path(sys.argv[2]), [Path(name) for name in sys.argv[3:]]
    reference = Reference(folder)
    regions = json.loads((HERE / "regions.json").read_text(encoding="utf-8"))
    report, lights = build(reference, pictures, regions)
    out.mkdir(parents=True, exist_ok=True)
    (out / "report.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    draw_sheet(reference, lights, report, out / "sheet.png")
    draw_crops(reference, lights, report, out / "crops.png")
    print_table(report)
    if any(region["stops"] is None for method in report["methods"].values() for region in method["regions"].values()):
        raise SystemExit("Some regions could not be judged, see report.json.")


if __name__ == "__main__":
    main()
