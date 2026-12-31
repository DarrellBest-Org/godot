"""The performance gate: finished ``--perf`` runs held to a scene's budget and to its approved baseline.

Files, kept with the game: ``<project>/perf/budgets/<scene>.toml`` (or ``.json``), written by hand, and
``<project>/perf/baselines/<scene>/<profile>.json``, written by ``approve``. The profile is the one of the visual
baselines (renderer, GPU, quality, resolution). ``perf/`` carries a ``.gdignore``.

How the noise is handled. The unit is the run, never the frame: frames of one run share its luck (clock speed, memory
layout, what else the machine did), so thousands of them do not make up for a second run. Each run gives one number
per metric (its median, its p95); the measured value is the median of those.

- **Budget**: the interval is a pair of order statistics of the runs, which holds the true median with a chance
  known exactly (the sign test's interval): each end is wrong at most 5 % of the time. All of it within the limit is
  a pass, all of it over is a fail, a limit inside it is "cannot tell". Five runs are the fewest that can give one.
- **Baseline**: the change is the median of all differences between a new run and a baseline run (Hodges-Lehmann),
  with the exact interval of the rank-sum test. Not a bootstrap: that needs a seed, and with five runs a side it was
  wrong 0.7 to 0.8 % of the time where 0.5 % was asked for (3,000 simulated comparisons); this one keeps its promise.
  **Fail**: the interval is all above zero and the change is at least ``tolerance_percent`` (what two sessions on one
  machine differ by without a cause). Its lower end is held to 5 % divided by the number of comparisons, so a gate of
  many lines raises no more false alarms than a gate of one.
  **Pass**: the interval's upper end is below ``detect_percent`` (a slowdown that big is ruled out, 95 % sure) and the
  interval is no wider than that. A few slow runs in an uneven baseline pull the upper end down and the lower end down
  much further: such runs would not have shown the slowdown, so their silence proves nothing.
  **Cannot tell**: neither. The runs are too few or too noisy; it is never reported as a pass.

Every comparison also states the smallest slowdown it would catch with these runs (``catches_percent``).
"""

from __future__ import annotations

import difflib
import fnmatch
import functools
import json
import math
import re
import statistics
import time
import tomllib
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from aaa_platform import perf_chart
from aaa_platform.baselines import BaselineStore, profile, scene_key
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError

ALPHA = 0.05  # how often each end of an interval may be wrong
MIN_RUNS = 5  # fewer cannot give an interval at ALPHA: four runs all under a limit happen by chance 1 time in 16
DEFAULT_REPEATS = 7
DEFAULT_BASELINE_REPEATS = 10
TOLERANCE_PERCENT = 3.0
DETECT_PERCENT = 10.0
# A percentile of fewer frames than this is only the worst frame or two.
MIN_FRAMES = {"median": 5, "p95": 40, "p99": 200}
MB = 1024 * 1024

PASS, FAIL, CANNOT_TELL, NOT_CHECKED = "pass", "fail", "cannot_tell", "not_checked"

# Godot 4.7.2's timestamp names (RENDER_TIMESTAMP in servers/), a number at their end written as 0: a pass a budget
# may name although the runs at hand did not draw it. Names the runs report count as well (other builds, add-ons).
GODOT_PASSES = frozenset(
    """Auto exposure|Average SDFGI Probes|Clear Separate Specular (Canvas Background Mode)|Copy Depth Texture
Copy Final Framebuffer (SSIL/SSR)|Copy Screen Texture|Cull 2D Lights|Cull 3D Scene
Cull AreaLight3D Shadow Paraboloid|Cull CanvasItem Tree|Cull DirectionalLight3D, Split 0|Cull LightOccluder2Ds
Cull OmniLight3D Shadow Cube, Side 0|Cull OmniLight3D Shadow Paraboloid, Half 0|Cull SpotLight3D Shadow
Depth of Field|FSR2|Filter Fog|Frame Begin|GI + Render Depth Pre-Pass (Parallel)|Glow|Integrate Fog|Merge Specular
Pack 3D Cluster Elements|Post-Process ReflectionProbe, Step 0|Pre Opaque Render|Prepare 3D Scene
Prepare Depth for SSAO/SSIL|Prepare Render Frame|Process Post Opaque Compositor Effects
Process Post Sky Compositor Effects|Process Post Transparent Compositor Effects
Process Pre Opaque Compositor Effects|Process Pre Transparent Compositor Effects|Process SSAO|Process SSCS
Process SSIL|Process SSR|Render 3D Cluster Elements|Render 3D Material|Render 3D Scene|Render 3D Transparent Pass
Render CanvasItems|Render Collider Heightfield|Render Depth Pre-Pass|Render Directional/SpotLight Shadows
Render Empty 3D Scene|Render Fog|Render FogVolumes|Render GI
Render GI + Render Directional/SpotLight Shadows (Parallel)|Render Motion Pass|Render Motion Vectors
Render OmniLight Shadows|Render Opaque|Render Opaque + Transparent|Render Opaque + Transparent + Tonemap
Render Opaque Pass|Render PointLight2D Shadow|Render ReflectionProbe, Face 0|Render ReflectionProbes|Render SDFGI
Render Shadows|Render Sky|Render Transparent|Render VoxelGI|Resolve|Resolve Color|Resolve Depth
Resolve Depth Pre-Pass (MSAA)|Resolve MSAA|Resolve Velocity Buffer|SDFGI Jump Flood (Full-Size)
SDFGI Jump Flood (Half-Size)|SDFGI Jump Flood Optimized (Full-Size)|SDFGI Jump Flood Optimized (Half-Size)
SDFGI Occlusion|SDFGI Scroll SDF|SDFGI Store|SMAA|Setup 3D Scene|Setup GPUParticlesCollisionHeightField3D
Setup Rendering 3D Material|Setup Rendering UV2|Setup Shadows|Setup Sky|Setup Sky Resolution Buffers
Sub-Surface Scattering|TAA|Tonemap|Update GPUParticles|Update Occlusion Buffer|Update Visibility Dependencies
Update Volumetric Fog|vp_end""".replace("\n", "|").split("|")
)
PLACES = ("main", "other", "frame")


# --- what is measured ------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Metric:
    label: str
    unit: str
    group: str  # "gpu", "frame" (holds the GPU's work), "render_cpu", "cpu", "load", "memory" or "count"
    floor: float  # a change smaller than this is never a slowdown, whatever its share: timer steps, housekeeping
    read: Callable[[dict[str, Any]], float | None]  # from a run's perf summary


def _stat(key: str, stat: str) -> Callable[[dict[str, Any]], float | None]:
    def read(perf: dict[str, Any]) -> float | None:
        value = (perf.get(key) or {}).get(stat)
        counted = {"physics_ms": "physics_frames", "gpu_total_ms": "gpu_frames"}.get(key, "frames")
        frames = perf.get(counted, perf["frames"])
        return None if value is None or frames < MIN_FRAMES[stat] else float(value)

    return read


def _at(outer: str, key: str, scale: float = 1.0) -> Callable[[dict[str, Any]], float | None]:
    def read(perf: dict[str, Any]) -> float | None:
        value = (perf.get(outer) or {}).get(key)
        return None if value is None else float(value) / scale

    return read


def _first_frame(perf: dict[str, Any]) -> float | None:
    value = perf.get("first_frame_ms")
    return float(value) if value else None


METRICS: dict[str, Metric] = {
    f"{name}_{stat}_ms": Metric(f"{label} {stat}", "ms", group, 0.05, _stat(key, stat))
    for name, key, label, group in (
        ("frame", "frame_ms", "frame time", "frame"),
        ("gpu", "gpu_total_ms", "GPU, all passes", "gpu"),
        ("render_cpu", "render_cpu_ms", "render CPU", "render_cpu"),
        ("process", "process_ms", "main thread, scripts and nodes", "cpu"),
        ("physics", "physics_ms", "physics step", "cpu"),
    )
    for stat in ("median", "p95", "p99")
} | {
    "main_thread_cpu_ms": Metric(
        "main thread on the CPU, a frame",
        "ms",
        "cpu",
        0.05,
        _at("threads", "main_ms_per_frame"),
    ),
    "all_threads_cpu_ms": Metric(
        "all threads on the CPU, a frame",
        "ms",
        "frame",
        0.05,
        _at("threads", "all_ms_per_frame"),
    ),
    "load_ms": Metric("load, process start to first frame", "ms", "load", 100.0, _first_frame),
    "video_memory_mb": Metric("video memory, peak", "MB", "memory", 1.0, _at("memory", "video_peak_bytes", MB)),
    "texture_memory_mb": Metric("texture memory, peak", "MB", "memory", 1.0, _at("memory", "texture_peak_bytes", MB)),
    "draw_calls": Metric("draw calls, most in a frame", "", "count", 1.0, _at("scene", "draw_calls_max")),
}
# What a baseline is compared on unless the budget says otherwise, with every pass the budget names.
BASELINE_METRICS = (
    "frame_median_ms",
    "frame_p95_ms",
    "gpu_median_ms",
    "render_cpu_median_ms",
    "process_median_ms",
    "physics_median_ms",
    "main_thread_cpu_ms",
    "load_ms",
    "video_memory_mb",
    "texture_memory_mb",
    "draw_calls",
)


@dataclass(frozen=True)
class PassLimit:
    """A limit on the GPU time of one or more passes together. A pass is ``Name`` (the main viewport's),
    ``other/Name`` (the other viewports': mirrors, SubViewports), ``frame/Name`` (outside any viewport: particles,
    reflection probes) or ``all/Name``; a ``*`` in the name stands for any text."""

    name: str
    limit_ms: float
    passes: tuple[str, ...]


@dataclass(frozen=True)
class Budget:
    path: Path
    limits: dict[str, float] = field(default_factory=dict)
    passes: tuple[PassLimit, ...] = ()
    hitches: tuple[tuple[float, float], ...] = ()  # (over_ms, at most)
    quality: str = ""
    resolution: tuple[int, int] | None = None
    gpu: str = ""
    tolerance_percent: float = TOLERANCE_PERCENT
    detect_percent: float = DETECT_PERCENT
    baseline_metrics: tuple[str, ...] = BASELINE_METRICS


# --- the budget file -------------------------------------------------------------------------------------------------


def _closest(name: str, known: list[str]) -> str:
    folded = {item.lower(): item for item in known}
    match = difflib.get_close_matches(name.lower(), list(folded), n=1, cutoff=0.0)
    return folded[match[0]] if match else ""


def _keys(table: dict[str, Any], known: list[str], where: str) -> None:
    for key in table:
        if key not in known:
            raise AaaError(
                "bad_budget", f"{where}: unknown key {key!r}. Closest: {_closest(key, known)!r}.", known=known
            )


def _table(value: Any, where: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        raise AaaError("bad_budget", f"{where} must be a table, not {value!r}.")
    return value


def _number(value: Any, where: str, *, zero: bool = False) -> float:
    if isinstance(value, bool) or not isinstance(value, int | float) or not math.isfinite(value):
        raise AaaError("bad_budget", f"{where} must be a number, not {value!r}.")
    if value < 0 or (value == 0 and not zero):
        raise AaaError("bad_budget", f"{where} must be above zero, not {value!r}.")
    return float(value)


def load_budget(path: Path) -> Budget:
    """Reads a budget file, refusing anything it does not understand: a limit misspelt is a limit not held."""
    try:
        text = path.read_text(encoding="utf-8")
        data = json.loads(text) if path.suffix == ".json" else tomllib.loads(text)
    except (OSError, ValueError) as error:  # both parsers' errors are ValueErrors
        raise AaaError("bad_budget", f"Cannot read the budget {path}: {error}.") from None
    where = path.name
    data = _table(data, where)
    _keys(data, ["for", "limits", "passes", "hitches", "baseline"], where)

    target = _table(data.get("for", {}), f"{where} [for]")
    _keys(target, ["quality", "resolution", "gpu"], f"{where} [for]")
    if bad := [key for key, value in target.items() if not isinstance(value, str)]:
        raise AaaError("bad_budget", f"{where} [for]: {bad[0]} must be text.")
    resolution = None
    if "resolution" in target:
        size = re.fullmatch(r"(\d+)x(\d+)", target["resolution"])
        if size is None:
            raise AaaError("bad_budget", f"{where} [for]: resolution is WIDTHxHEIGHT, not {target['resolution']!r}.")
        resolution = (int(size[1]), int(size[2]))

    limits = _table(data.get("limits", {}), f"{where} [limits]")
    _keys(limits, list(METRICS), f"{where} [limits]")

    passes = []
    for name, row in _table(data.get("passes", {}), f"{where} [passes]").items():
        here = f"{where} [passes] {name!r}"
        if not isinstance(row, dict):  # "Glow" = 0.5: a limit on the pass of that name
            passes.append(PassLimit(name, _number(row, here), (name,)))
            continue
        _keys(row, ["limit_ms", "passes"], here)
        names = row.get("passes")
        if not isinstance(names, list) or not names or not all(isinstance(item, str) for item in names):
            raise AaaError("bad_budget", f"{here}: passes must be a list of pass names.")
        passes.append(PassLimit(name, _number(row.get("limit_ms"), f"{here} limit_ms"), tuple(names)))

    hitches = []
    rows = data.get("hitches", [])
    if not isinstance(rows, list):
        raise AaaError("bad_budget", f"{where}: write each hitch limit as [[hitches]] with over_ms and max.")
    for row in rows:
        row = _table(row, f"{where} [[hitches]]")
        _keys(row, ["over_ms", "max"], f"{where} [[hitches]]")
        over = _number(row.get("over_ms"), f"{where} [[hitches]] over_ms")
        hitches.append((over, _number(row.get("max"), f"{where} [[hitches]] max", zero=True)))

    rules = _table(data.get("baseline", {}), f"{where} [baseline]")
    _keys(rules, ["tolerance_percent", "detect_percent", "metrics"], f"{where} [baseline]")
    tolerance = _number(rules.get("tolerance_percent", TOLERANCE_PERCENT), f"{where} [baseline] tolerance_percent")
    detect = _number(rules.get("detect_percent", DETECT_PERCENT), f"{where} [baseline] detect_percent")
    if detect <= tolerance:
        raise AaaError("bad_budget", f"{where} [baseline]: detect_percent must be above tolerance_percent.")
    metrics = rules.get("metrics", list(BASELINE_METRICS))
    if not isinstance(metrics, list) or not all(isinstance(item, str) for item in metrics):
        raise AaaError("bad_budget", f"{where} [baseline]: metrics must be a list of limit names.")
    _keys(dict.fromkeys(metrics), list(METRICS), f"{where} [baseline] metrics")

    if not limits and not passes and not hitches:
        raise AaaError("bad_budget", f"{where} sets no limit: give [limits], [passes] or [[hitches]].")
    return Budget(
        path=path,
        limits={key: _number(value, f"{where} [limits] {key}") for key, value in limits.items()},
        passes=tuple(passes),
        hitches=tuple(hitches),
        quality=target.get("quality", ""),
        resolution=resolution,
        gpu=target.get("gpu", ""),
        tolerance_percent=tolerance,
        detect_percent=detect,
        baseline_metrics=tuple(metrics),
    )


def _split(pass_name: str) -> tuple[str, str]:
    """A budget's pass as (scope, name). Godot's own names hold slashes ("Render Directional/SpotLight Shadows")."""
    scope, slash, rest = pass_name.partition("/")
    return (scope, rest) if slash and scope in (*PLACES, "all") else ("main", pass_name)


def check_pass_names(budget: Budget, seen: set[str]) -> None:
    """Refuses a budget naming a pass that neither the runs nor Godot have."""
    known = GODOT_PASSES | seen
    for limit in budget.passes:
        for name in limit.passes:
            bare = _split(name)[1]
            if not fnmatch.filter(known, bare) and re.sub(r"\d+$", "0", bare) not in known:
                raise AaaError(
                    "unknown_pass",
                    f"{budget.path.name} [passes] {limit.name!r}: no render pass is named {bare!r}. "
                    f"Closest: {_closest(bare, sorted(known))!r}.",
                    seen=sorted(seen),
                )


# --- runs ------------------------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Record:
    """What the gate keeps of one run: where and how it ran, and one number per metric."""

    run_id: str
    identity: dict[str, Any]  # two runs that differ here are not comparable
    environment: dict[str, Any]  # these are reported when they differ
    software: bool
    headless: bool
    capped: str  # what holds the frame rate down ("vsync", "max_fps 60"), or ""
    values: dict[str, float]
    passes: dict[str, dict[str, float]]  # by PLACES -> pass -> its median ms ({} without timestamps)
    frames_ms: list[float] = field(default_factory=list)

    def pass_ms(self, limit: PassLimit) -> float | None:
        """The passes' medians summed: 0 for one that did not run, None for a run without timestamps."""
        if not self.passes:
            return None
        chosen: set[tuple[str, str]] = set()  # a set: a pass that two of the names mean counts once
        for name in limit.passes:
            scope, bare = _split(name)
            for place in PLACES if scope == "all" else (scope,):
                chosen |= {(place, row) for row in fnmatch.filter(self.passes.get(place, {}), bare)}
        return sum(self.passes[place][row] for place, row in chosen)

    def to_dict(self) -> dict[str, Any]:
        kept = ("run_id", "identity", "environment", "software", "headless", "capped", "values", "passes")
        return {key: getattr(self, key) for key in kept}


MAX_RECEIPT_BYTES = 16 * MB
MAX_RECEIPT_PASSES = 8192
# RenderingDevice backends that can supply the harness's captured GPU timestamps.
_NATIVE_RENDERING_DRIVERS = frozenset({"vulkan", "d3d12", "metal"})
_VIEWPORT = r"viewport [0-9]+"
_SCOPED_PASS = re.compile(rf"(frame|{_VIEWPORT})/(\S(?:.*\S)?)")
_SOFTWARE_GPU = re.compile(r"llvmpipe|lavapipe|softpipe|swiftshader|software|basic render driver|\bwarp\b", re.I)


def validate_receipt(path: Path, required_passes: list[str]) -> dict[str, Any]:
    """Validate one existing --perf artifact without starting Godot or judging a budget."""

    def require(valid: bool, message: str) -> None:
        if not valid:
            raise AaaError("bad_perf_receipt", message)

    def object_field(data: dict[str, Any], key: str) -> dict[str, Any]:
        value = data.get(key)
        if not isinstance(value, dict):
            raise AaaError("bad_perf_receipt", f"{key} must be a JSON object.")
        return value

    def text(value: Any) -> bool:
        return isinstance(value, str) and value.strip().casefold() not in {"", "unknown", "none", "n/a"}

    def count(value: Any, minimum: int = 1) -> bool:
        return type(value) is int and value >= minimum

    def timing(value: Any) -> bool:
        return type(value) in (int, float) and 0 <= value < math.inf

    try:
        require(path.is_file(), f"Cannot read {path}: expected a regular perf.json file.")
        with path.open("rb") as stream:
            payload = stream.read(MAX_RECEIPT_BYTES + 1)
        require(len(payload) <= MAX_RECEIPT_BYTES, "perf.json exceeds the 16 MiB receipt limit.")
        data = json.loads(payload)
    except OSError as error:
        raise AaaError("bad_perf_receipt", f"Cannot read {path}: {error}.") from None
    except (ValueError, RecursionError):
        raise AaaError("bad_perf_receipt", "perf.json requires valid JSON within the receipt limits.") from None

    require(isinstance(data, dict), "A receipt must be a JSON object with run and perf fields.")
    run, perf = object_field(data, "run"), object_field(data, "perf")
    hardware = object_field(run, "hardware")
    settings = object_field(perf, "conditions")
    require(perf.get("ok") is True, "The receipt must describe a successful perf step.")
    require(text(run.get("display_server")), "Missing or invalid run.display_server provenance.")
    require(
        run["display_server"].strip().casefold() != "headless",
        "Native GPU timings are unavailable in a headless run.",
    )
    for key in ("run_id", "engine", "scene", "quality", "rendering_driver", "renderer"):
        require(text(run.get(key)), f"Missing or invalid run.{key} provenance.")
    require(
        run["rendering_driver"].strip().casefold() in _NATIVE_RENDERING_DRIVERS,
        "run.rendering_driver must be a native timestamp backend: Vulkan, D3D12 or Metal.",
    )
    for key, pattern in (
        ("engine_hash", r"[0-9a-f]{7,40}"),
        ("engine_sha256", r"[0-9a-f]{64}"),
        ("revision", r"[0-9a-f]{12,40}"),
    ):
        value = run.get(key)
        require(
            isinstance(value, str) and re.fullmatch(pattern, value) is not None,
            f"Missing or invalid run.{key} provenance (use a clean project revision).",
        )
    require(type(run.get("debug_build")) is bool, "Missing run.debug_build provenance.")
    size = run.get("render_size")
    require(
        isinstance(size, list) and len(size) == 2 and all(count(axis) for axis in size),
        "run.render_size must give the actual render width and height.",
    )
    require(text(hardware.get("gpu")) and text(hardware.get("gpu_api")), "Missing GPU name or API version.")
    require(type(hardware.get("gpu_is_software")) is bool, "Missing hardware.gpu_is_software provenance.")
    require(
        not hardware["gpu_is_software"] and not _SOFTWARE_GPU.search(f"{hardware['gpu']} {run['renderer']}"),
        "Native GPU timings are unavailable on a software renderer.",
    )
    driver: Any = hardware.get("gpu_driver")
    require(
        isinstance(driver, list) and len(driver) == 2 and all(text(part) for part in driver),
        "hardware.gpu_driver must give the detected driver name and version.",
    )
    require(not _SOFTWARE_GPU.search(driver[0]), "Native GPU timings are unavailable on a software driver.")

    during = settings.get("during")
    require(
        during in ("route", "idle") and perf.get("during") == during,
        "perf.during and conditions.during must agree on route or idle.",
    )
    requested_route = settings.get("route")
    require(isinstance(requested_route, str), "Missing or invalid conditions.route.")
    require(isinstance(settings.get("spot"), str), "Missing conditions.spot.")
    overrides = settings.get("overrides")
    require(
        isinstance(overrides, list) and all(isinstance(item, str) for item in overrides),
        "conditions.overrides must list the run's setting overrides.",
    )
    require(
        type(settings.get("vsync")) is bool and count(settings.get("max_fps"), minimum=0),
        "conditions must give vsync and max_fps.",
    )
    seconds: Any = settings.get("seconds")
    require(timing(seconds) and seconds > 0, "conditions.seconds must be positive and finite.")
    if during == "route":
        actual_route = settings.get("route_actual")
        require(
            settings.get("route_ok") is True and text(actual_route), "A route receipt needs a successful, named route."
        )
        require(
            requested_route == "" or requested_route == actual_route,
            "conditions.route must match the actual route when a route is explicitly requested.",
        )
    else:
        require(
            requested_route == "" and "route_ok" not in settings and "route_actual" not in settings,
            "An idle receipt cannot carry a route request or result.",
        )

    frames: Any = perf.get("frames")
    gpu_frames: Any = perf.get("gpu_frames")
    require(
        count(frames) and count(gpu_frames) and gpu_frames <= frames,
        "perf.frames and perf.gpu_frames must give positive and consistent sample counts.",
    )
    if "samples" in perf:
        raw = object_field(perf, "samples")
        # The recorder samples render CPU/GPU once per frame and physics on its own count.
        counts = {"frame_ms": frames, "gpu_total_ms": gpu_frames}
        counts.update({key: frames for key in ("render_cpu_ms", "render_gpu_ms") if key in raw})
        if "physics_ms" in raw:
            physics_frames = perf.get("physics_frames")
            require(count(physics_frames, minimum=0), "Missing or invalid perf.physics_frames for samples.physics_ms.")
            counts["physics_ms"] = physics_frames
        for key, expected in counts.items():
            values = raw.get(key)
            if not isinstance(values, list) or len(values) != expected or not all(timing(value) for value in values):
                raise AaaError("bad_perf_receipt", f"samples.{key} must contain {expected} finite nonnegative timings.")
            if key in ("frame_ms", "gpu_total_ms"):
                require(any(value > 0 for value in values), f"samples.{key} must contain positive measured time.")
    main = perf.get("main_viewport")
    require(
        isinstance(main, str) and re.fullmatch(_VIEWPORT, main) is not None, "Missing or invalid perf.main_viewport."
    )
    rows = perf.get("passes_gpu_ms")
    if not isinstance(rows, list) or not 0 < len(rows) <= MAX_RECEIPT_PASSES:
        raise AaaError(
            "bad_perf_receipt", f"perf.passes_gpu_ms must contain 1 to {MAX_RECEIPT_PASSES} named pass rows."
        )
    seen: set[str] = set()
    measured_main = False
    passes = []
    for index, row in enumerate(rows):
        label = f"passes_gpu_ms[{index}]"
        name = row.get("pass") if isinstance(row, dict) else None
        if not isinstance(name, str) or (match := _SCOPED_PASS.fullmatch(name)) is None:
            raise AaaError("bad_perf_receipt", f"{label}.pass must be a viewport or frame scope and a pass name.")
        require(name not in seen, f"{label}.pass duplicates a previous row.")
        seen.add(name)
        median, p95, samples = row.get("median"), row.get("p95"), row.get("frames")
        require(timing(median), f"{label}.median must be finite nonnegative GPU milliseconds.")
        require(timing(p95) and p95 >= median, f"{label}.p95 must be finite and at least the median.")
        require(count(samples) and samples <= gpu_frames, f"{label}.frames must be between 1 and gpu_frames.")
        require(samples != 1 or median == p95, f"{label} with one sample must have the same median and p95.")
        measured_main |= match[1] == main and p95 > 0
        passes.append({"pass": name, "median": median, "p95": p95, "frames": samples})
    require(measured_main, "perf.main_viewport must have at least one pass with positive measured GPU time.")
    for name in required_passes:
        require(name in seen, f"Missing required pass: {name!r}.")

    provenance = (
        "run_id",
        "revision",
        "engine",
        "engine_hash",
        "engine_sha256",
        "debug_build",
        "scene",
        "quality",
        "renderer",
        "rendering_driver",
        "display_server",
        "render_size",
    )
    condition_keys = ("during", "route", "route_actual", "seconds", "spot", "overrides", "vsync", "max_fps")
    return {
        "ok": True,
        "status": PASS,
        "run": {key: run[key] for key in provenance}
        | {"hardware": {key: hardware[key] for key in ("gpu", "gpu_api", "gpu_driver", "gpu_is_software")}},
        "conditions": {
            key: settings[key]
            for key in condition_keys
            if key in settings and (key != "route_actual" or during == "route")
        },
        "frames": frames,
        "gpu_frames": gpu_frames,
        "main_viewport": main,
        "passes_gpu_ms": passes,
    }


def read_record(run: dict[str, Any], perf: dict[str, Any]) -> Record:
    """A run's record from its description (``run``) and its perf summary, as in the run's perf.json."""
    hardware = run.get("hardware", {})
    conditions = perf.get("conditions")
    if not perf.get("frames") or conditions is None:
        raise AaaError(
            "no_perf", f"Run {run.get('run_id')} recorded no frames, or its harness is too old for the gate."
        )
    headless = not hardware.get("gpu")
    main = perf.get("main_viewport", "")
    passes: dict[str, dict[str, float]] = {}
    for row in perf.get("passes_gpu_ms", []):
        scope, _, name = str(row["pass"]).partition("/")
        rows = passes.setdefault("main" if scope == main else "frame" if scope == "frame" else "other", {})
        rows[name] = rows.get(name, 0.0) + float(row["median"])
    width, height = run.get("render_size") or run.get("resolution", [0, 0])
    capped = "vsync" if conditions["vsync"] else f"max_fps {conditions['max_fps']}" if conditions["max_fps"] else ""
    return Record(
        run_id=str(run["run_id"]),
        identity={
            "scene": run.get("scene", ""),
            "profile": profile(run),
            "quality": run.get("quality", ""),
            "resolution": f"{width}x{height}",
            "gpu": "none (headless)" if headless else re.sub(r"\s*\(.*?\)", "", str(hardware["gpu"])),
            "cpu": f"{hardware.get('cpu', '')}, {hardware.get('cpu_threads', 0)} threads",
            "system": str(hardware.get("os", "")).split(" ", 1)[0],
            "engine build": f"{run.get('engine', '')} {run.get('engine_hash', '')[:12]} "
            + ("debug" if run.get("debug_build") else "release"),
            **{key: conditions[key] for key in ("during", "route", "spot", "overrides")},
            "seconds": conditions["seconds"] if conditions["during"] == "idle" else None,  # a route has its own length
            "frame cap": capped,
        },
        environment={
            "renderer": run.get("renderer", ""),
            "gpu_api": hardware.get("gpu_api", ""),
            "os": hardware.get("os"),
        },
        software=bool(hardware.get("gpu_is_software")),
        headless=headless,
        capped=capped,
        values={key: value for key, metric in METRICS.items() if (value := metric.read(perf)) is not None},
        passes=passes,
        frames_ms=list((perf.get("samples") or {}).get("frame_ms", [])),
    )


def require_same(first: Record, other: Record, what: str, hint: str = "") -> None:
    """Refuses to compare two runs that differ in anything but the game."""
    keys = [key for key in first.identity if first.identity[key] != other.identity.get(key)]
    if not keys:
        return
    if len(keys) > 1 and "profile" in keys:  # it only repeats the renderer, the GPU, the preset or the size
        keys.remove("profile")
    pairs = "; ".join(f"{key}: {first.identity[key]!r} against {other.identity.get(key)!r}" for key in keys)
    message = f"Not comparable, {what} differ in {pairs}.{' ' + hint if hint else ''}"
    raise AaaError("perf_mismatch", message, differs=keys)


# --- statistics ------------------------------------------------------------------------------------------------------


def order_interval(values: list[float], alpha: float = ALPHA) -> tuple[float, float] | None:
    """The interval of order statistics that holds the median, each end wrong at most ``alpha`` of the time (exact,
    whatever the distribution), or None when there are too few values for one."""
    count, rank, chance = len(values), 0, 0.0
    while rank < count and (chance := chance + math.comb(count, rank) / 2**count) <= alpha:
        rank += 1
    ordered = sorted(values)
    return (ordered[rank - 1], ordered[count - rank]) if rank else None


@functools.lru_cache(maxsize=256)
def _rank_sum_tail(n: int, m: int) -> tuple[float, ...]:
    """P(U <= u) for u = 0, 1, ... of the Mann-Whitney statistic of n against m values, nothing having changed."""
    # Ways to give n of the n + m ranks a sum of u above the least: the Gaussian binomial's coefficients.
    ways = [1] + [0] * (n * m)
    for i in range(1, n + 1):
        for u in range(n * m, m + i - 1, -1):
            ways[u] -= ways[u - m - i]
        for u in range(i, n * m + 1):
            ways[u] += ways[u - i]
    total, running, tail = math.comb(n + m, n), 0, []
    for count in ways:
        running += count
        tail.append(running / total)
    return tuple(tail)


@dataclass(frozen=True)
class Shift:
    change: float
    low: float | None  # None: too few runs for an end that sure
    high: float | None


def shift(new: list[float], old: list[float], low_alpha: float = ALPHA, high_alpha: float = ALPHA) -> Shift:
    """How much ``new`` lies above ``old``: the Hodges-Lehmann estimate and the exact rank-sum interval."""
    differences = sorted(a - b for a in new for b in old)
    tail = _rank_sum_tail(len(new), len(old))

    def rank(alpha: float) -> int:
        return sum(1 for chance in tail if chance <= alpha)

    low, high = rank(low_alpha), rank(high_alpha)
    return Shift(
        statistics.median(differences),
        differences[low - 1] if low else None,
        differences[len(differences) - high] if high else None,
    )


# --- judging ---------------------------------------------------------------------------------------------------------


def judge(
    records: list[Record],
    budget: Budget | None,
    baseline: list[Record] | None,
) -> dict[str, Any]:
    """One line per limit, and the verdict of them all. The runs, and the baseline's, must be comparable."""
    first = records[0]
    for other in records[1:]:
        require_same(first, other, "the runs")
    ids = [record.run_id for record in records]
    if len(set(ids)) < len(ids):
        raise AaaError("bad_request", "The same run is given twice: a repeat is a run of its own.")
    if baseline is not None:
        require_same(baseline[0], first, "the baseline and the runs", "Approve a baseline for these runs' setup.")
        for other in baseline[1:]:
            require_same(baseline[0], other, "the baseline's runs")
        if both := sorted({record.run_id for record in baseline} & set(ids)):
            raise AaaError("bad_request", f"{both[0]} is a run of the baseline too: it cannot be judged by itself.")
    lines: list[dict[str, Any]] = []
    if budget is not None:
        _check_target(budget, first)
        everyone = [*records, *(baseline or [])]
        check_pass_names(budget, {name for r in everyone for rows in r.passes.values() for name in rows})
        lines += _budget_lines(records, budget)
    if baseline is not None:
        lines += _baseline_lines(records, baseline, budget)
    statuses = [line["status"] for line in lines]
    status = PASS
    if FAIL in statuses:
        status = FAIL
    elif CANNOT_TELL in statuses or PASS not in statuses:
        status = CANNOT_TELL
    return {
        "status": status,
        "lines": lines,
        "counts": {s: statuses.count(s) for s in (PASS, FAIL, CANNOT_TELL, NOT_CHECKED)},
    }


def _check_target(budget: Budget, record: Record) -> None:
    differs = {}
    if budget.quality and budget.quality != record.identity["quality"]:
        differs["quality"] = (budget.quality, record.identity["quality"])
    if (
        budget.resolution
        and not record.headless
        and f"{budget.resolution[0]}x{budget.resolution[1]}" != (record.identity["resolution"])
    ):
        differs["resolution"] = (f"{budget.resolution[0]}x{budget.resolution[1]}", record.identity["resolution"])
    if budget.gpu and not record.software and not record.headless and not _same_gpu(budget, record):
        differs["gpu"] = (budget.gpu, record.identity["gpu"])
    if differs:
        pairs = "; ".join(f"{key}: {want!r} against the runs' {got!r}" for key, (want, got) in differs.items())
        raise AaaError("perf_mismatch", f"{budget.path.name} is for another setup, {pairs}.", differs=list(differs))


def _same_gpu(budget: Budget, record: Record) -> bool:
    return budget.gpu.lower() in str(record.identity["gpu"]).lower()


def _why_not(group: str, record: Record, budget: Budget | None) -> str:
    """Why this machine's number says nothing about a limit of this kind, or "". ``budget`` None: the limit is the
    same machine's own baseline."""
    if record.headless and group in ("gpu", "frame", "render_cpu", "memory", "count"):
        return "headless run: nothing was drawn"
    if record.software and group == "gpu":
        return "software renderer: says nothing about GPU speed"
    if budget is not None and record.software and group == "frame":
        return "software renderer: the CPU drew the frame"
    if budget is not None and budget.gpu and group not in ("memory", "count") and not _same_gpu(budget, record):
        return f"the limit is for {budget.gpu}'s machine, this one has {record.identity['gpu']}"
    if budget is None and record.capped and group == "frame":
        return f"the frame rate is capped ({record.capped}): a slowdown would not show"
    return ""


def _line(kind: str, name: str, label: str, unit: str, limit: float | None, **rest: Any) -> dict[str, Any]:
    return {
        "kind": kind,
        "name": name,
        "label": label,
        "unit": unit,
        "limit": limit,
        "measured": None,
        "low": None,
        "high": None,
        "headroom": None,
        "headroom_percent": None,
        "status": NOT_CHECKED,
        "note": "",
        **rest,
    }


def _measured(line: dict[str, Any], value: float, low: float | None, high: float | None) -> None:
    limit = line["limit"]
    line |= {"measured": value, "low": low, "high": high, "headroom": limit - value}
    line["headroom_percent"] = (limit - value) / limit * 100.0 if limit else None


def _few(have: int) -> str:
    return f"{have} run{'s' if have != 1 else ''}, {MIN_RUNS} needed"


def _budget_lines(records: list[Record], budget: Budget) -> list[dict[str, Any]]:
    first = records[0]
    wanted: list[tuple[str, dict[str, Any], list[float | None]]] = []  # group, line, one value per run
    for key, limit in budget.limits.items():
        metric = METRICS[key]
        line = _line("budget", key, metric.label, metric.unit, limit)
        wanted.append((metric.group, line, [record.values.get(key) for record in records]))
    for row in budget.passes:
        line = _line("budget", f"pass:{row.name}", f"pass: {row.name}", "ms", row.limit_ms)
        wanted.append(("gpu", line, [record.pass_ms(row) for record in records]))
    for over, most in budget.hitches:
        line = _line("budget", f"hitches:{over:g}", f"hitches over {over:g} ms", "frames", most)
        counts: list[float | None] = [
            float(sum(ms > over for ms in record.frames_ms)) if record.frames_ms else None for record in records
        ]
        wanted.append(("frame", line, counts))
    lines = []
    for group, line, values in wanted:
        lines.append(line)
        got = [value for value in values if value is not None]
        reason = _why_not(group, first, budget)
        if got:
            interval = order_interval(got)
            _measured(line, statistics.median(got), *(interval or (None, None)))
        if reason:  # the number is shown, never set against the limit
            line |= {"note": reason, "headroom": None, "headroom_percent": None}
        elif not got:
            line["note"], line["status"] = _unrecorded(line["name"], records)
        elif interval is None or len(got) < len(records):
            line["status"] = CANNOT_TELL
            line["note"] = _few(len(got)) if interval is None else f"{len(records) - len(got)} runs did not record it"
        elif interval[0] > line["limit"]:
            line["status"] = FAIL
        elif interval[1] <= line["limit"]:
            line["status"] = PASS
        else:
            line["status"] = CANNOT_TELL
            line["note"] = "too close to the limit for these runs"
        if line["name"].startswith("pass:") and got and not max(got):
            line["note"] = line["note"] or "did not run"
    return lines


def _unrecorded(name: str, records: list[Record]) -> tuple[str, str]:
    for stat, least in MIN_FRAMES.items():
        if f"_{stat}_" in name and stat != "median" and name.replace(stat, "median") in records[0].values:
            return f"a {stat} needs {least} frames a run: record longer", CANNOT_TELL
    if name in ("main_thread_cpu_ms", "all_threads_cpu_ms"):
        return "this system does not report threads", NOT_CHECKED
    if name.startswith("physics"):
        return "no physics step ran", NOT_CHECKED
    return "the runs did not record it", CANNOT_TELL


def _least_change(was: float, percent: float, floor: float) -> float:
    return max(was * percent / 100.0, floor)


def _catches(found: Shift) -> float | None:
    """The smallest slowdown the runs behind ``found`` would show, or None if they are too few for any."""
    return None if found.low is None or found.high is None else found.high - found.low


def _spread(new: list[float], old: list[float]) -> float:
    """How far apart the runs leave the change: the interval's width with both ends at ALPHA. The lower end that a
    fail needs is surer, for the many lines of a gate, which has no bearing on how even the runs are."""
    catches = _catches(shift(new, old))
    return math.inf if catches is None else catches


def uneven_metrics(records: list[Record]) -> list[str]:
    """What a baseline of ``records`` is too uneven to judge: even set against runs just like its own, it could not
    show a slowdown of ``DETECT_PERCENT``."""
    metrics = [
        (metric, [record.values[key] for record in records])
        for key in BASELINE_METRICS
        if not _why_not((metric := METRICS[key]).group, records[0], None)
        and all(key in record.values for record in records)
    ]
    found = []
    for metric, values in metrics:
        was = statistics.median(values)
        catches = _spread(values, values)
        if catches > _least_change(was, DETECT_PERCENT, 2.0 * metric.floor):
            low, high = _show(min(values)), _show(max(values))
            catch = f"would catch {catches / was * 100:.0f} %" if was else "catches nothing"
            found.append(f"{metric.label}: {low} to {high} {metric.unit}".rstrip() + f", {catch}")
    return found


def _baseline_lines(records: list[Record], baseline: list[Record], budget: Budget | None) -> list[dict[str, Any]]:
    tolerance = budget.tolerance_percent if budget else TOLERANCE_PERCENT
    detect = budget.detect_percent if budget else DETECT_PERCENT
    wanted: list[tuple[str, float, dict[str, Any], list[float | None], list[float | None]]] = []
    for key in budget.baseline_metrics if budget else BASELINE_METRICS:
        metric = METRICS[key]
        line = _line("baseline", key, metric.label, metric.unit, None)
        new, old = ([record.values.get(key) for record in group] for group in (records, baseline))
        wanted.append((metric.group, metric.floor, line, new, old))
    for row in budget.passes if budget else ():
        line = _line("baseline", f"pass:{row.name}", f"pass: {row.name}", "ms", None)
        new, old = ([record.pass_ms(row) for record in group] for group in (records, baseline))
        wanted.append(("gpu", 0.05, line, new, old))
    judged = []
    lines = []
    for group, floor, line, some_new, some_old in wanted:
        after = [value for value in some_new if value is not None]
        before = [value for value in some_old if value is not None]
        if not before and not after and not line["name"].startswith("pass:"):
            continue  # neither has it: a game without physics, a system that does not report threads
        lines.append(line)
        reason = _why_not(group, records[0], None)
        if reason:
            line["note"] = reason
        elif not before or not after:
            line["status"], line["note"] = CANNOT_TELL, f"the {'baseline' if not before else 'runs'} did not record it"
        else:
            judged.append((line, floor, after, before))
    # Only the lines with something to compare share the 5 % of false alarms.
    for line, floor, after, before in judged:
        was = statistics.median(before)
        least = _least_change(was, tolerance, floor)
        most = _least_change(was, detect, 2.0 * floor)
        found = shift(after, before, ALPHA / len(judged), ALPHA)
        line["limit"] = was + least
        # The interval is of the change: put around the baseline's own value so it reads in the metric's unit.
        _measured(line, was + found.change, *(None if end is None else was + end for end in (found.low, found.high)))
        percent = [
            None if end is None or not was else end / was * 100.0 for end in (found.change, found.low, found.high)
        ]
        line |= dict(zip(("change_percent", "change_low_percent", "change_high_percent"), percent, strict=True))
        line["baseline"] = was
        catches = _catches(found)
        line["catches_percent"] = max(catches, least) / was * 100.0 if catches is not None and was else None
        if min(len(after), len(before)) < MIN_RUNS:
            line["status"], line["note"] = CANNOT_TELL, _few(min(len(after), len(before)))
        elif found.low is not None and found.low > 0 and found.change >= least:
            line["status"] = FAIL
            line["note"] = "slower than the baseline" if line["unit"] == "ms" else "more than the baseline"
        elif found.high is not None and found.high < most and _spread(after, before) <= most:
            line["status"] = PASS
            if found.change > least:  # over the limit shown, which alone would read as a fail
                line |= {
                    "note": "over the tolerance, but not surely slower",
                    "headroom": None,
                    "headroom_percent": None,
                }
        else:
            line["status"] = CANNOT_TELL
            line["note"] = "too noisy" if found.low is not None else "too few runs"
            if was:
                line["note"] += f" to rule out {most / was * 100:+.0f} %"
    return lines


# --- the report ------------------------------------------------------------------------------------------------------

WORDS = {PASS: "PASS", FAIL: "FAIL", CANNOT_TELL: "CANNOT TELL", NOT_CHECKED: "not checked"}


def _show(value: float | None) -> str:
    if value is None:
        return "-"
    size = abs(value)
    return f"{value:,.0f}" if size >= 1000 or value == int(value) else f"{value:.1f}" if size >= 100 else f"{value:.2f}"


def _notes(line: dict[str, Any]) -> str:
    parts = []
    if line.get("change_percent") is not None and line["status"] != NOT_CHECKED:
        part = f"{line['change_percent']:+.1f} %"
        low, high = line["change_low_percent"], line["change_high_percent"]
        if low is not None and high is not None:
            part += f" ({low:+.1f} to {high:+.1f})"
        if line["catches_percent"] is not None:
            part += f", catches {line['catches_percent']:.1f} %"
        parts.append(part)
    elif line["low"] is not None and line["status"] != NOT_CHECKED and line["low"] != line["high"]:
        parts.append(f"{_show(line['low'])} to {_show(line['high'])}")
    if line["note"]:
        parts.append(line["note"])
    return "; ".join(parts)


def render_text(report: dict[str, Any]) -> str:
    """The report a person reads: the verdict, then one line per limit."""
    setup = report["setup"]
    counts = report["counts"]
    summary = [f"{counts[key]} {WORDS[key].lower()}" for key in (FAIL, CANNOT_TELL, PASS, NOT_CHECKED) if counts[key]]
    out = [f"PERF GATE: {WORDS[report['status']]}   ({', '.join(summary) or 'no limits'})", ""]
    out.append(f"scene     {setup['scene']}, {setup['quality']}, {setup['resolution']}, {setup['during']}")
    out.append(f"machine   {setup['gpu']}; {setup['cpu']}; {setup['system']}")
    out.append(f"engine    {setup['engine build']}")
    out.append(f"runs      {len(report['runs'])}, revision {report['revision']}")
    out.append(f"budget    {report['budget'] or 'none'}")
    out.append(f"baseline  {report['baseline']['text']}")
    out += [f"NOTE      {note}" for note in report["notes"]]
    for kind, title in (("budget", "Budget"), ("baseline", "Against the baseline (limit: baseline plus tolerance)")):
        lines = [line for line in report["lines"] if line["kind"] == kind]
        if not lines:
            continue
        rows = [("", title, "measured", "limit", "headroom", "", "")]
        for line in lines:
            share = "" if line["headroom_percent"] is None else f"{line['headroom_percent']:+.0f} %"
            unit = f" {line['unit']}" if line["unit"] else ""
            limit = _show(line["limit"]) + (unit if line["limit"] is not None else "")
            numbers = (_show(line["measured"]), limit, _show(line["headroom"]), share)
            rows.append((WORDS[line["status"]], line["label"], *numbers, _notes(line)))
        widths = [max(len(row[i]) for row in rows) for i in range(6)]
        out.append("")
        for row in rows:
            cells = [row[0].ljust(widths[0]), row[1].ljust(widths[1])]
            cells += [row[i].rjust(widths[i]) for i in range(2, 6)]
            out.append("  ".join([*cells, row[6]]).rstrip())
    return "\n".join(out) + "\n"


# --- the operations --------------------------------------------------------------------------------------------------


class PerfGate:
    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self.runs = BaselineStore(settings)  # finds a finished run by its id
        self.root = settings.project / "perf"

    def record(self, run_id: str) -> tuple[Record, dict[str, Any]]:
        result = self.runs.load_run(run_id)
        path = Path(result["artifacts"]) / "perf.json"
        if not path.is_file():
            raise AaaError("no_perf", f"Run {run_id} recorded no perf: start it with --perf SECONDS.")
        data = json.loads(path.read_text(encoding="utf-8"))
        return read_record(data["run"], data["perf"]), result

    def baseline_path(self, record: Record) -> Path:
        scene = scene_key({"scene": record.identity["scene"]})
        return self.root / "baselines" / scene / f"{record.identity['profile']}.json"

    def find_budget(self, scene: str) -> Path | None:
        stem = self.root / "budgets" / scene_key({"scene": scene})
        return next((path for suffix in (".toml", ".json") if (path := Path(f"{stem}{suffix}")).is_file()), None)

    def approve(self, run_ids: list[str], note: str = "") -> dict[str, Any]:
        """Makes runs the baseline of their scene and profile. Refuses runs that failed, too few and mixed ones."""
        found = [self.record(run_id) for run_id in run_ids]
        if len(set(run_ids)) < MIN_RUNS:
            raise AaaError(
                "too_few_runs", f"A baseline needs {MIN_RUNS} runs or more, {DEFAULT_BASELINE_REPEATS} is better."
            )
        if failed := [record.run_id for record, result in found if result.get("status") != "pass"]:
            raise AaaError("run_has_errors", "A run that failed cannot become a baseline.", runs=failed)
        records = [record for record, _ in found]
        for other in records[1:]:
            require_same(records[0], other, "the runs")
        if len(revisions := {_revision(result) for _, result in found}) > 1:
            raise AaaError("perf_mismatch", f"The runs are of different revisions: {', '.join(sorted(revisions))}.")
        path = self.baseline_path(records[0])
        path.parent.mkdir(parents=True, exist_ok=True)
        (self.root / ".gdignore").touch()
        data = {
            "approved_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            "note": note,
            "revision": revisions.pop(),
            "software": records[0].software,
            "runs": [record.to_dict() for record in records],
        }
        replaced = path.is_file()
        path.write_text(json.dumps(data, indent=1) + "\n", encoding="utf-8")
        warnings = [
            f"uneven baseline, {found}: the gate will mostly say it cannot tell. Approve runs from a quiet machine."
            for found in uneven_metrics(records)
        ]
        return {
            "ok": True,
            "baseline": str(path),
            "runs": len(records),
            "replaced": replaced,
            "warnings": warnings,
        }

    def load_baseline(self, record: Record) -> tuple[list[Record] | None, dict[str, Any]]:
        path = self.baseline_path(record)
        if not path.is_file():
            others = sorted(other.stem for other in path.parent.glob("*.json"))
            if others:
                raise AaaError(
                    "perf_mismatch",
                    f"No baseline is approved for {path.stem}, only for {', '.join(others)}: another renderer, GPU, "
                    "preset or resolution is never compared. Approve one for this setup, or judge the budget alone.",
                    approved=others,
                )
            return None, {"text": "none approved for this scene", "path": None}
        data = json.loads(path.read_text(encoding="utf-8"))
        records = [Record(**row) for row in data["runs"]]
        text = f"{len(records)} runs, revision {data['revision']}, approved {data['approved_utc']}"
        return records, {"text": text, "path": str(path)}

    def check(
        self,
        run_ids: list[str],
        *,
        budget: Path | None = None,
        against: list[str] | None = None,
        use_baseline: bool = True,
        out: Path | None = None,
    ) -> dict[str, Any]:
        """Judges finished runs of one setup. ``budget``: a budget file (default: the scene's, if there is one).
        ``against``: runs to compare with in place of the approved baseline, such as those from before a change."""
        found = [self.record(run_id) for run_id in run_ids]
        if not found:
            raise AaaError("bad_request", "Give one finished run or more.")
        records = [record for record, _ in found]
        first = records[0]
        for other in records[1:]:
            require_same(first, other, "the runs")
        if len(revisions := sorted({_revision(result) for _, result in found})) > 1:
            raise AaaError("perf_mismatch", f"The runs are of different revisions: {', '.join(revisions)}.")
        path = budget or self.find_budget(str(first.identity["scene"]))
        limits = load_budget(path) if path else None
        baseline, source = None, {"text": "not asked for", "path": None}
        if against:
            baseline = [self.record(run_id)[0] for run_id in against]
            source = {"text": f"{len(baseline)} given runs ({baseline[0].run_id}, ...)", "path": None}
        elif use_baseline:
            baseline, source = self.load_baseline(first)
        if limits is None and baseline is None:
            raise AaaError(
                "no_budget",
                f"Nothing to hold the runs to: no budget at {self.root / 'budgets'} for {first.identity['scene']} and "
                "no baseline.",
            )
        verdict = judge(records, limits, baseline)
        notes = []
        if first.software:
            notes.append(
                "software renderer: GPU limits are not checked; frame times are the CPU drawing, not GPU speed"
            )
        if first.headless:
            notes.append("headless runs: only the main thread's work and the load time are checked")
        if use_baseline and baseline is None:
            notes.append("no baseline is approved, so slowdowns cannot be told: approve one, or judge the budget alone")
            if verdict["status"] == PASS:
                verdict["status"] = CANNOT_TELL
        if baseline and (changed := [k for k, v in first.environment.items() if baseline[0].environment.get(k) != v]):
            notes.append(f"changed since the baseline: {', '.join(changed)}; a slowdown may come from that")
        failed = [record.run_id for record, result in found if result.get("status") != "pass"]
        if failed:  # a run that crashed or logged errors is not a good game that was fast
            notes.append(f"{len(failed)} of the runs failed (errors, a crash): {', '.join(failed)}")
            verdict["status"] = FAIL
        report: dict[str, Any] = {
            "ok": True,
            **verdict,
            "software_renderer": first.software,
            "setup": first.identity,
            "revision": revisions[0],
            "runs": run_ids,
            "runs_failed": failed,
            "budget": str(path) if path else None,
            "baseline": source,
            "notes": notes,
        }
        folder = out or self.settings.artifacts / "perf_gate" / run_ids[-1]
        folder.mkdir(parents=True, exist_ok=True)
        text = render_text(report)
        (folder / "report.txt").write_text(text, encoding="utf-8")
        perf_chart.draw(report, folder / "chart.png")
        report["files"] = {name: str(folder / name) for name in ("report.txt", "report.json", "chart.png")}
        (folder / "report.json").write_text(json.dumps(report, indent=1), encoding="utf-8")
        return {**report, "report": text.splitlines()}


def _revision(result: dict[str, Any]) -> str:
    return str(result.get("run", {}).get("revision", ""))
