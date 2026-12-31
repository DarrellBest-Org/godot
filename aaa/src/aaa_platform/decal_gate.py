"""Decal acceptance checks (R11, ``aaa decal-gate``): placements that repeat, no decal stretched or cut at a seam, and
the GPU cost of many decals that are really drawn. This module holds the verdicts; the measuring is done in Godot by
``addons/aaa_dressing/decal_check.gd`` and ``decal_cost.gd``."""

from __future__ import annotations

import math
import statistics
from collections.abc import Sequence
from dataclasses import dataclass
from typing import Any

from aaa_platform.errors import AaaError

PASS, FAIL, CANNOT_TELL, NOT_CHECKED = "pass", "fail", "cannot_tell", "not_checked"
EXPORTS = 3
DEFAULT_COUNT = 1000
MAX_COUNT = 4000  # the identity colours tell 4,095 decals apart
DEFAULT_LIMIT_MS = 1.0
DEFAULT_GPU = "RTX 3080"  # docs/features/README.md, "Reference hardware and frame budget"
DEFAULT_SIZE = (2560, 1440)
MIN_GPU_FRAMES = 20
# What each vendor's adapters are called in front of the model, by the vendor names Godot reports.
BRANDS = {
    "NVIDIA": ("NVIDIA GeForce", "NVIDIA"),
    "AMD": ("AMD Radeon", "AMD"),
    "Intel": ("Intel(R) Arc(TM)", "Intel(R)"),
}
SIDES = ("shown", "hidden")
SEAM_REACH = 2.0  # metres from the marker to the decal's centre
OPAQUE_PASS = "Render Opaque Pass"
PACK_PASS = "Pack 3D Cluster Elements"
DECAL_PASSES = (PACK_PASS, "Render 3D Cluster Elements", OPAQUE_PASS)


@dataclass(frozen=True)
class CostConfig:
    """What to draw, for how long, and the bar it is held to."""

    count: int = DEFAULT_COUNT
    size: tuple[int, int] = DEFAULT_SIZE
    rounds: int = 6
    seconds: float = 2.0
    limit_ms: float = DEFAULT_LIMIT_MS
    gpu: str = DEFAULT_GPU

    def check(self) -> None:
        if not 1 <= self.count <= MAX_COUNT:
            raise AaaError("bad_request", f"count must be 1 to {MAX_COUNT}, got {self.count}.")
        if not all(64 <= side <= 8192 for side in self.size):
            raise AaaError("bad_request", f"The picture must be 64 to 8192 pixels a side, got {self.size}.")
        if not 1 <= self.rounds <= 50:
            raise AaaError("bad_request", f"rounds must be 1 to 50, got {self.rounds}.")
        if not (math.isfinite(self.seconds) and 0.1 <= self.seconds <= 60.0):
            raise AaaError("bad_request", f"seconds must be 0.1 to 60, got {self.seconds}.")
        if not (math.isfinite(self.limit_ms) and self.limit_ms > 0.0):
            raise AaaError("bad_request", f"limit_ms must be above 0, got {self.limit_ms}.")


def judge_exports(hashes: Sequence[str]) -> dict[str, Any]:
    """The same scene and seed must be written byte for byte the same by every separate run of Godot."""
    same = len(hashes) >= 2 and len(set(hashes)) == 1
    return {"status": PASS if same else FAIL, "runs": len(hashes), "sha256": list(hashes)}


def judge_placement(audit: dict[str, Any]) -> dict[str, Any]:
    """No decal within SEAM_REACH of a named seam (an ``aaa_seam`` marker) may be stretched or cut. The others are
    counted under ``elsewhere`` and not judged: litter, vines and mouldings part most decals of a dressed level. Seams
    that no decal is near prove nothing: the built-in level fails for one, and a scene where every
    seam is bare gets no verdict."""
    seams = {seam["name"]: {"decals": 0, "stretched": 0, "cut": 0} for seam in audit["seams"]}
    elsewhere = {"decals": 0, "stretched": 0, "cut": 0}
    faults = []
    for decal in audit["decals"]:
        near = decal.get("seam_distance", math.inf) <= SEAM_REACH
        row = seams[decal["seam"]] if near else elsewhere
        row["decals"] += 1
        row["stretched"] += bool(decal["stretched"])
        row["cut"] += bool(decal["cut"])
        if near and (decal["stretched"] or decal["cut"]):
            faults.append(decal)
    empty = [name for name, row in seams.items() if row["decals"] == 0]
    result: dict[str, Any] = {
        "status": PASS,
        "decals": sum(row["decals"] for row in seams.values()),
        "stretched": sum(row["stretched"] for row in seams.values()),
        "cut": sum(row["cut"] for row in seams.values()),
        "seams": seams,
        "elsewhere": elsewhere,
        "faults": faults,
    }
    if faults:
        result["status"] = FAIL
    elif len(empty) == len(seams):
        result |= {"status": CANNOT_TELL, "reason": f"No decal is within {SEAM_REACH} m of an aaa_seam marker."}
    elif empty and not audit["scene"]:
        result |= {"status": FAIL, "reason": f"No decal near {', '.join(empty)}: nothing was tested there."}
    return result


def judge_cost(raw: dict[str, Any], config: CostConfig) -> dict[str, Any]:
    """The decals' GPU cost is the frame with them less the frame without, per round. Only a complete run that drew
    exactly the decals asked for, on the very GPU model the bar is set for, can pass or fail it: a report with a
    missing, non-finite or impossible number gets no verdict."""
    result: dict[str, Any] = {key: value for key, value in raw.items() if key != "rounds"}
    result |= {"limit_ms": config.limit_ms, "reference_gpu": config.gpu}
    broken = _broken_run(raw, config)
    if broken:
        return result | {"status": CANNOT_TELL, "reason": f"The report does not fit the run asked for: {broken}."}
    if raw["drawn"] < config.count:
        why = f"Only {raw['drawn']} of {config.count} decals were drawn"
        if raw["limit"] < config.count:
            why += (
                f": Godot drops all past rendering/limits/cluster_builder/max_clustered_elements ({raw['limit']}). "
                "Raise it in the project settings"
            )
        return result | {"status": FAIL, "reason": why + "."}
    if raw["software"]:
        return result | {"status": CANNOT_TELL, "reason": f"{raw['gpu']} is a software renderer: no GPU was timed."}
    driver = raw.get("driver_info")
    if not isinstance(driver, list) or len(driver) < 2 or not all(isinstance(x, str) and x.strip() for x in driver):
        reason = f"The GPU driver's name and version are unknown ({driver!r}). On Linux Godot asks lspci and modinfo."
        return result | {"status": CANNOT_TELL, "reason": reason}
    broken = next(filter(None, (_broken_round(pair) for pair in raw["rounds"])), None)
    if broken:
        return result | {"status": CANNOT_TELL, "reason": f"A round's timings cannot be used: {broken}."}
    frames = [pair[side]["gpu_frames"] for pair in raw["rounds"] for side in SIDES]
    if min(frames) < MIN_GPU_FRAMES:
        return result | {
            "status": CANNOT_TELL,
            "reason": f"Too few frames with GPU timestamps: {min(frames)}, at least {MIN_GPU_FRAMES} a side needed.",
        }
    costs = [pair["shown"]["gpu_total_ms"] - pair["hidden"]["gpu_total_ms"] for pair in raw["rounds"]]
    result |= {
        "decals_gpu_ms": statistics.median(costs),
        "lowest_ms": min(costs),
        "highest_ms": max(costs),
        "gpu_frames_a_side": min(frames),
        "passes_ms": {name: _pass_cost(raw["rounds"], name) for name in DECAL_PASSES},
    }
    if raw["device_type"] != "discrete" or not _is_model(raw["gpu"], raw["vendor"], config.gpu):
        reason = f"Timed on {raw['gpu']} ({raw['vendor']}, {raw['device_type']}), but the bar is for {config.gpu}."
        return result | {"status": CANNOT_TELL, "reason": reason}
    if min(costs) <= 0.0:
        reason = "A round came out at zero or less, so the noise is as large as the cost."
        return result | {"status": CANNOT_TELL, "reason": reason}
    if max(costs) <= config.limit_ms:
        return result | {"status": PASS}
    if min(costs) > config.limit_ms:
        return result | {"status": FAIL, "reason": f"Every round is over {config.limit_ms} ms."}
    return result | {"status": CANNOT_TELL, "reason": f"The rounds lie on both sides of {config.limit_ms} ms."}


def _count(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def _time(value: Any) -> bool:
    return isinstance(value, int | float) and not isinstance(value, bool) and math.isfinite(value) and value >= 0.0


def _is_model(name: str, vendor: str, model: str) -> bool:
    """Whether the adapter is this very model from a known vendor, by its whole name: an RTX 3080 Ti or a Laptop GPU
    is another card. ``model`` may be given with the vendor's brand or without."""
    names = {model, *(f"{brand} {model}" for brand in BRANDS.get(vendor, ()))}
    known = any(name.startswith(f"{brand} ") for brand in BRANDS.get(vendor, ()))
    return known and name.lower() in {full.strip().lower() for full in names}


def _broken_run(raw: dict[str, Any], config: CostConfig) -> str | None:
    """What in the report contradicts the request, or None."""
    for key in ("gpu", "vendor", "device_type", "api_version", "engine"):
        if not isinstance(raw.get(key), str) or not raw[key].strip():
            return f"no {key}"
    if not isinstance(raw.get("software"), bool) or raw["software"] != (raw["device_type"] == "cpu"):
        return f"software is {raw.get('software')!r} on a {raw['device_type']} device"
    # Godot's JSON has whole numbers as such, so a fraction here is as wrong as a missing one.
    for key in ("asked", "placed", "drawn", "limit"):
        if not _count(raw.get(key)):
            return f"{key} is {raw.get(key)!r}"
    if raw["asked"] != config.count:
        return f"asked for {raw['asked']} decals, not {config.count}"
    if raw["placed"] > config.count or raw["drawn"] > raw["placed"]:
        return f"{raw['drawn']} drawn of {raw['placed']} placed and {config.count} asked for"
    if raw["drawn"] > raw["limit"]:
        return f"{raw['drawn']} drawn, though the project allows {raw['limit']}"
    if raw.get("size") != list(config.size):
        return f"the picture is {raw.get('size')}, not {list(config.size)}"
    rounds = raw.get("rounds")
    if not isinstance(rounds, list) or len(rounds) != config.rounds:
        return f"{len(rounds) if isinstance(rounds, list) else 'no'} rounds, not {config.rounds}"
    return None


def _broken_round(pair: Any) -> str | None:
    """What makes a round's timings unusable, or None. The cluster passes run only when there is something to sort, so
    they may be missing with the decals hidden; the opaque pass always runs. Packing is work for the processor, so its
    GPU time may be 0."""
    if not isinstance(pair, dict) or set(pair) != set(SIDES):
        return "it does not have the two sides, shown and hidden"
    for name in SIDES:
        side = pair[name]
        if not _count(side.get("gpu_frames")):
            return f"gpu_frames {name} is {side.get('gpu_frames')!r}"
        if side["gpu_frames"] == 0:
            return f"no frame {name} has GPU timestamps"
        if not _time(side.get("gpu_total_ms")) or side["gpu_total_ms"] == 0.0:
            return f"gpu_total_ms {name} is {side.get('gpu_total_ms')!r}"
        passes = side.get("passes")
        if not isinstance(passes, dict):
            return f"no passes {name}"
        wrong = [key for key, ms in passes.items() if not _time(ms)]
        if wrong:
            return f"{wrong[0]} {name} is {passes[wrong[0]]!r}"
        for wanted in DECAL_PASSES if name == "shown" else (OPAQUE_PASS,):
            times = [ms for key, ms in passes.items() if key.endswith("/" + wanted)]
            if not times or (wanted != PACK_PASS and max(times) == 0.0):
                return f"no time for {wanted} {name}"
    return None


def _pass_cost(rounds: list[dict[str, Any]], name: str) -> float:
    def total(side: dict[str, Any]) -> float:
        return sum(ms for key, ms in side["passes"].items() if key.endswith("/" + name))

    return statistics.median(total(pair["shown"]) - total(pair["hidden"]) for pair in rounds)


def overall(checks: Sequence[dict[str, Any]]) -> str:
    statuses = {check["status"] for check in checks}
    return FAIL if FAIL in statuses else CANNOT_TELL if CANNOT_TELL in statuses else PASS
