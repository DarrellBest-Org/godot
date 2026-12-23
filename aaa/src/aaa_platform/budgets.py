"""Memory, load-time and frame-time budgets (T13): per-scene ``*.budget.toml`` gates, Theil-Sen soak leak detection,
and noise-aware run diffs. No Godot needed here.

Budget file layout (``<scene>.budget.toml`` beside the scene)::

    schema = 1
    scene = "res://slices/pool/pool.tscn"
    default_tier = "rtx_3080"

    [tiers.rtx_3080]
    match = ["RTX 3080"]

    [tiers.rtx_3080.high]
    vram_mb = 2048.0
    vram_textures_mb = 1024.0
    vram_buffers_mb = 256.0
    vram_render_targets_mb = 512.0
    ram_mb = 1024.0
    load_ms = 2000.0
    frame_p50_ms = 12.0
    frame_p95_ms = 15.0
    frame_p99_ms = 16.6
    frame_worst_ms = 25.0
    draw_calls = 1500
    primitives = 2000000
    objects = 2000
    nodes = 2500
    orphan_nodes = 0
"""

from __future__ import annotations

import itertools
import json
import math
import re
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
import numpy.typing as npt
from scipy.stats import norm

from aaa_platform.errors import AaaError

MIB = 1024.0 * 1024.0
SCHEMA_VERSION = 1
DEFAULT_MARGIN_PCT = 10.0
DEFAULT_WARMUP_FRACTION = 0.15
DEFAULT_MAX_GROWTH_PCT = 1.0
DEFAULT_CONFIDENCE = 0.95
DEFAULT_NOISE_PCT = 1.0
MAX_EXACT_SOAK_SAMPLES = 1000
SOAK_BINS = 500
TOP_HOLDERS = 5

# Asymptotic standard-error multipliers for normal quantiles: sqrt(q*(1-q)) / phi(Phi^-1(q)).
_QUANTILE_SE_FACTOR = {"p50": 1.253314, "p95": 2.113989, "p99": 3.733018, "worst": 3.733018}


@dataclass(frozen=True)
class MetricSpec:
    """One budgeted or diffed metric: its key, display label, unit, integer flag and default scalar noise share."""

    key: str
    label: str
    unit: str
    is_int: bool = False
    kind: str = "timing"  # "memory", "timing", or "count"


METRICS: tuple[MetricSpec, ...] = (
    MetricSpec("vram_mb", "VRAM total", "MB", kind="memory"),
    MetricSpec("vram_textures_mb", "VRAM textures", "MB", kind="memory"),
    MetricSpec("vram_buffers_mb", "VRAM buffers", "MB", kind="memory"),
    MetricSpec("vram_render_targets_mb", "VRAM render targets", "MB", kind="memory"),
    MetricSpec("vram_allocator_overhead_mb", "VRAM allocator overhead", "MB", kind="memory"),
    MetricSpec("ram_mb", "RAM static", "MB", kind="memory"),
    MetricSpec("ram_peak_mb", "RAM peak", "MB", kind="memory"),
    MetricSpec("load_ms", "Load time", "ms", kind="timing"),
    MetricSpec("frame_p50_ms", "Frame p50", "ms", kind="timing"),
    MetricSpec("frame_p95_ms", "Frame p95", "ms", kind="timing"),
    MetricSpec("frame_p99_ms", "Frame p99", "ms", kind="timing"),
    MetricSpec("frame_worst_ms", "Frame worst", "ms", kind="timing"),
    MetricSpec("gpu_p50_ms", "GPU p50", "ms", kind="timing"),
    MetricSpec("cpu_p50_ms", "CPU p50", "ms", kind="timing"),
    MetricSpec("draw_calls", "Draw calls", "", is_int=True, kind="count"),
    MetricSpec("primitives", "Primitives", "", is_int=True, kind="count"),
    MetricSpec("objects", "Objects", "", is_int=True, kind="count"),
    MetricSpec("nodes", "Nodes", "", is_int=True, kind="count"),
    MetricSpec("orphan_nodes", "Orphan nodes", "", is_int=True, kind="count"),
    MetricSpec("resources", "Resources", "", is_int=True, kind="count"),
)
METRIC_BY_KEY: dict[str, MetricSpec] = {spec.key: spec for spec in METRICS}

# Default keys written by `aaa budget init` (all required budget dimensions, in stable order).
INIT_KEYS: tuple[str, ...] = (
    "vram_mb",
    "vram_textures_mb",
    "vram_buffers_mb",
    "vram_render_targets_mb",
    "ram_mb",
    "load_ms",
    "frame_p50_ms",
    "frame_p95_ms",
    "frame_p99_ms",
    "frame_worst_ms",
    "draw_calls",
    "primitives",
    "objects",
    "nodes",
    "orphan_nodes",
)


# --- loading perf reports and budget files -------------------------------------------------------------------------


def load_json_file(path: Path) -> dict[str, Any]:
    if not path.is_file():
        raise AaaError("not_found", f"No JSON file at {path}.")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise AaaError("bad_json", f"Cannot read JSON from {path}: {error}.") from None
    if not isinstance(data, dict):
        raise AaaError("bad_json", f"Expected a JSON object in {path}.")
    return data


def _as_dict(parent: dict[str, Any], key: str) -> dict[str, Any]:
    val = parent.get(key)
    return val if isinstance(val, dict) else {}


def unpack_perf(report: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
    """Extracts ``(run_meta, perf_summary)`` from a ``perf.json``, a playtest ``result.json``, or a bare perf dict."""
    run = _as_dict(report, "run")
    if isinstance(report.get("perf"), dict):
        return run, report["perf"]
    if isinstance(report.get("steps"), list):
        for step in report["steps"]:
            if isinstance(step, dict) and step.get("step") == "perf":
                return run, step
    if any(k in report for k in ("frame_ms", "memory", "scene")):
        return run, report
    raise AaaError("bad_perf", "No perf summary found in report (expected a perf.json or a playtest with --perf).")


def extract_metrics(report: dict[str, Any]) -> dict[str, float]:
    """Pulls every available budget metric from a perf report, converting byte fields to MiB."""
    run, perf = unpack_perf(report)
    memory = _as_dict(perf, "memory")
    scene = _as_dict(perf, "scene")
    frame = _as_dict(perf, "frame_ms")
    gpu = _as_dict(perf, "render_gpu_ms")
    cpu = _as_dict(perf, "render_cpu_ms")

    values: dict[str, float] = {}

    def put(key: str, raw: Any, scale: float = 1.0) -> None:
        if isinstance(raw, int | float) and not isinstance(raw, bool) and math.isfinite(float(raw)):
            values[key] = float(raw) * scale

    put("vram_mb", memory.get("video_bytes"), 1.0 / MIB)
    put("vram_textures_mb", memory.get("texture_bytes"), 1.0 / MIB)
    put("vram_buffers_mb", memory.get("buffer_bytes"), 1.0 / MIB)
    # Render-target bytes come directly from active viewports and shadow atlases (never video - texture - buffer,
    # because Godot 4.7 counts RD render targets inside RENDER_TEXTURE_MEM_USED while the residual is VMA overhead).
    put("vram_render_targets_mb", memory.get("render_target_bytes"), 1.0 / MIB)
    put("vram_allocator_overhead_mb", memory.get("allocator_overhead_bytes"), 1.0 / MIB)
    put("ram_mb", memory.get("static_bytes"), 1.0 / MIB)
    put("ram_peak_mb", memory.get("static_peak_bytes"), 1.0 / MIB)

    load_ms = perf.get("load_ms") if "load_ms" in perf else run.get("load_ms")
    put("load_ms", load_ms)
    put("frame_p50_ms", frame.get("median"))
    put("frame_p95_ms", frame.get("p95"))
    put("frame_p99_ms", frame.get("p99"))
    put("frame_worst_ms", frame.get("max"))
    put("gpu_p50_ms", gpu.get("median"))
    put("cpu_p50_ms", cpu.get("median"))

    put("draw_calls", scene.get("draw_calls"))
    put("primitives", scene.get("primitives"))
    put("objects", scene.get("objects"))
    put("nodes", scene.get("nodes"))
    put("orphan_nodes", scene.get("orphan_nodes"))
    put("resources", scene.get("resources"))
    return values


def extract_holders(report: dict[str, Any], limit: int = TOP_HOLDERS) -> list[dict[str, Any]]:
    """Returns the top ``limit`` memory holders (textures, meshes, audio) from a perf report, largest first."""
    _, perf = unpack_perf(report)
    memory = _as_dict(perf, "memory")
    raw = memory.get("holders") if isinstance(memory.get("holders"), dict) else perf.get("holders")
    items: list[dict[str, Any]] = []
    if isinstance(raw, dict):
        if isinstance(raw.get("largest"), list):
            items = [row for row in raw["largest"] if isinstance(row, dict)]
        else:
            for kind in ("textures", "meshes", "audio"):
                rows = raw.get(kind)
                if isinstance(rows, list):
                    for row in rows:
                        if isinstance(row, dict):
                            items.append({"kind": kind.rstrip("s"), **row})
    elif isinstance(raw, list):
        items = [row for row in raw if isinstance(row, dict)]

    cleaned: list[dict[str, Any]] = []
    for row in items:
        size = row.get("bytes")
        if (
            not isinstance(size, int | float)
            or isinstance(size, bool)
            or not math.isfinite(float(size))
            or float(size) < 0.0
        ):
            continue
        entry: dict[str, Any] = {
            "kind": str(row.get("kind", "unknown")),
            "path": str(row.get("path", "")),
            "bytes": int(size),
            "mb": round(float(size) / MIB, 3),
        }
        if row.get("detail"):
            entry["detail"] = str(row["detail"])
        if isinstance(row.get("users"), int):
            entry["users"] = int(row["users"])
        cleaned.append(entry)
    cleaned.sort(key=lambda r: (-int(r["bytes"]), str(r["path"])))
    return cleaned[:limit]


def budget_path_for_scene(project: Path, scene: str) -> Path:
    """Default budget file beside a scene (``res://a/b.tscn`` -> ``<project>/a/b.budget.toml``)."""
    rel = scene.removeprefix("res://")
    if not rel:
        raise AaaError("no_budget", "Cannot find a scene budget file: the perf report has no scene path.")
    return (project / rel).with_suffix(".budget.toml")


def load_budget_file(path: Path) -> dict[str, Any]:
    if not path.is_file():
        raise AaaError("no_budget", f"No budget file at {path}.")
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as error:
        raise AaaError("bad_budget", f"Cannot parse budget file {path}: {error}.") from None
    schema = data.get("schema", SCHEMA_VERSION)
    if schema != SCHEMA_VERSION:
        raise AaaError("bad_budget", f"Unsupported budget schema {schema!r} in {path} (expected {SCHEMA_VERSION}).")
    tiers = data.get("tiers")
    if not isinstance(tiers, dict) or not tiers:
        raise AaaError("bad_budget", f"Budget file {path} has no [tiers.<tier>.<preset>] tables.")
    return data


def _normalize_id(text: str) -> str:
    cleaned = re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")
    return cleaned or "default"


def _select_tier_preset(
    budget: dict[str, Any], run: dict[str, Any], tier: str | None, preset: str | None
) -> tuple[str, str, dict[str, float]]:
    tiers: dict[str, Any] = budget["tiers"]
    gpu = str((run.get("hardware") or {}).get("gpu", "")) if isinstance(run.get("hardware"), dict) else ""
    gpu_low = gpu.lower()
    gpu_norm = _normalize_id(gpu) if gpu else ""

    chosen_tier: str | None = None
    if tier is not None:
        if tier not in tiers:
            raise AaaError("unknown_tier", f"No hardware tier {tier!r} in budget (have: {', '.join(sorted(tiers))}).")
        chosen_tier = tier
    else:
        for name, entry in tiers.items():
            if not isinstance(entry, dict):
                continue
            patterns = entry.get("match")
            if isinstance(patterns, list) and any(str(p).lower() in gpu_low for p in patterns if str(p)):
                chosen_tier = name
                break
        if chosen_tier is None and gpu_norm:
            for name in tiers:
                if _normalize_id(name) == gpu_norm or (len(name) >= 3 and _normalize_id(name) in gpu_norm):
                    chosen_tier = name
                    break
        if chosen_tier is None:
            default_tier = budget.get("default_tier")
            if isinstance(default_tier, str) and default_tier in tiers:
                chosen_tier = default_tier
            elif "default" in tiers:
                chosen_tier = "default"
            elif len(tiers) == 1:
                chosen_tier = next(iter(tiers))
            else:
                raise AaaError(
                    "unknown_tier",
                    f"No tier matches GPU {gpu!r}; pass --tier (have: {', '.join(sorted(tiers))}).",
                )

    tier_table = tiers[chosen_tier]
    if not isinstance(tier_table, dict):
        raise AaaError("bad_budget", f"Tier {chosen_tier!r} must be a TOML table.")
    presets = {k: v for k, v in tier_table.items() if isinstance(v, dict)}
    if not presets:
        raise AaaError(
            "bad_budget", f"Tier {chosen_tier!r} defines no preset tables (e.g. [tiers.{chosen_tier}.high])."
        )

    wanted_preset = preset or str(run.get("quality") or "medium")
    if wanted_preset in presets:
        chosen_preset = wanted_preset
    elif preset is None and "default" in presets:
        chosen_preset = "default"
    elif preset is None and len(presets) == 1:
        chosen_preset = next(iter(presets))
    else:
        raise AaaError(
            "unknown_preset",
            f"No preset {wanted_preset!r} under tier {chosen_tier!r} (have: {', '.join(sorted(presets))}).",
        )

    limits: dict[str, float] = {}
    for key, raw in presets[chosen_preset].items():
        if key not in METRIC_BY_KEY:
            raise AaaError("bad_budget", f"Unknown budget metric {key!r} in [tiers.{chosen_tier}.{chosen_preset}].")
        if not isinstance(raw, int | float) or isinstance(raw, bool) or not math.isfinite(float(raw)) or float(raw) < 0:
            raise AaaError("bad_budget", f"Budget {key!r} must be a non-negative number, got {raw!r}.")
        limits[key] = float(raw)
    if not limits:
        raise AaaError("bad_budget", f"Budget table [tiers.{chosen_tier}.{chosen_preset}] defines no metrics.")
    return chosen_tier, chosen_preset, limits


# --- formatting helpers --------------------------------------------------------------------------------------------


def _fmt_value(value: float | None, spec: MetricSpec) -> str:
    if value is None:
        return "missing"
    number = str(round(value)) if spec.is_int else f"{value:.2f}"
    return f"{number} {spec.unit}".strip()


def _format_table(headers: list[str], rows: list[list[str]], right_align: set[int]) -> str:
    widths = [len(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], len(cell))

    def fmt_row(cells: list[str]) -> str:
        return "  ".join(
            cell.rjust(widths[i]) if i in right_align else cell.ljust(widths[i]) for i, cell in enumerate(cells)
        ).rstrip()

    lines = [fmt_row(headers), "  ".join("-" * w for w in widths)]
    lines.extend(fmt_row(row) for row in rows)
    return "\n".join(lines)


def _format_holders_block(holders: list[dict[str, Any]]) -> str:
    if not holders:
        return "Largest holders: none recorded in report."
    rows = [
        [str(i + 1), h["kind"], f"{h['mb']:.2f} MB", h["path"], str(h.get("detail", ""))] for i, h in enumerate(holders)
    ]
    return "Largest holders:\n" + _format_table(["#", "Kind", "Size", "Path", "Detail"], rows, {0, 2})


# --- 1. budget check -----------------------------------------------------------------------------------------------


def check_budget(
    report: dict[str, Any],
    budget_file: Path,
    *,
    tier: str | None = None,
    preset: str | None = None,
) -> dict[str, Any]:
    """Checks a perf report against a ``*.budget.toml`` file. Returns structured rows, violations, top 5 holders
    and a readable table."""
    run, _ = unpack_perf(report)
    budget = load_budget_file(budget_file)
    chosen_tier, chosen_preset, limits = _select_tier_preset(budget, run, tier, preset)
    measured = extract_metrics(report)
    holders = extract_holders(report, TOP_HOLDERS)

    checks: list[dict[str, Any]] = []
    violations: list[dict[str, Any]] = []
    table_rows: list[list[str]] = []

    for spec in METRICS:
        if spec.key not in limits:
            continue
        limit = limits[spec.key]
        actual = measured.get(spec.key)
        if actual is None:
            row: dict[str, Any] = {
                "metric": spec.key,
                "label": spec.label,
                "unit": spec.unit,
                "actual": None,
                "budget": round(limit) if spec.is_int else round(limit, 3),
                "over": None,
                "over_pct": None,
                "status": "missing",
                "passed": False,
            }
            checks.append(row)
            violations.append(row)
            table_rows.append([spec.label, "missing", _fmt_value(limit, spec), "-", "MISSING"])
            continue

        over = actual - limit
        passed = actual <= limit + 1e-9
        over_pct: float | None
        if limit > 0:
            over_pct = round(over / limit * 100.0, 2)
        elif over <= 0:
            over_pct = 0.0
        else:
            over_pct = None
        row = {
            "metric": spec.key,
            "label": spec.label,
            "unit": spec.unit,
            "actual": round(actual) if spec.is_int else round(actual, 3),
            "budget": round(limit) if spec.is_int else round(limit, 3),
            "over": round(over) if spec.is_int else round(over, 3),
            "over_pct": over_pct,
            "status": "pass" if passed else "over",
            "passed": passed,
        }
        checks.append(row)
        if not passed:
            violations.append(row)
        if passed:
            delta_text = f"{over:+.0f}" if spec.is_int else f"{over:+.2f} {spec.unit}".strip()
        else:
            pct_text = f" ({over_pct:+.1f}%)" if over_pct is not None else ""
            delta_text = (f"+{over:.0f}" if spec.is_int else f"+{over:.2f} {spec.unit}".strip()) + pct_text
        table_rows.append(
            [
                spec.label,
                _fmt_value(actual, spec),
                _fmt_value(limit, spec),
                delta_text,
                "PASS" if passed else "OVER",
            ]
        )

    all_passed = not violations
    header = (
        f"Budget check [{chosen_tier}.{chosen_preset}] ({budget_file.name}): "
        f"{'PASS' if all_passed else f'FAIL ({len(violations)} over)'}"
    )
    table = "\n\n".join(
        [
            header,
            _format_table(["Metric", "Actual", "Budget", "Delta", "Status"], table_rows, {1, 2, 3}),
            _format_holders_block(holders),
        ]
    )
    return {
        "ok": True,
        "status": "pass" if all_passed else "fail",
        "passed": all_passed,
        "budget_file": str(budget_file),
        "tier": chosen_tier,
        "preset": chosen_preset,
        "checks": checks,
        "violations": violations,
        "largest_holders": holders,
        "table": table,
    }


# --- 2. budget init ------------------------------------------------------------------------------------------------


def _toml_string(value: str) -> str:
    # JSON string escaping (\n, \r, \t, \uXXXX, \\, \") produces valid TOML 1.0 basic strings.
    return json.dumps(value, ensure_ascii=False)


def _toml_key(segment: str) -> str:
    return segment if re.fullmatch(r"[A-Za-z0-9_-]+", segment) else _toml_string(segment)


def _serialize_budget_toml(data: dict[str, Any]) -> str:
    lines = [
        "# Memory, load-time and frame-time budgets (units: MB = MiB, ms, counts).",
        f"schema = {int(data.get('schema', SCHEMA_VERSION))}",
    ]
    if data.get("scene"):
        lines.append(f"scene = {_toml_string(str(data['scene']))}")
    if data.get("default_tier"):
        lines.append(f"default_tier = {_toml_string(str(data['default_tier']))}")

    tiers: dict[str, Any] = data.get("tiers", {})
    for tier_name in sorted(tiers):
        tier_entry = tiers[tier_name]
        if not isinstance(tier_entry, dict):
            continue
        tier_key = _toml_key(tier_name)
        matches = tier_entry.get("match")
        if isinstance(matches, list) and matches:
            rendered = ", ".join(_toml_string(str(m)) for m in matches)
            lines.extend(["", f"[tiers.{tier_key}]", f"match = [{rendered}]"])
        for preset_name in sorted(k for k, v in tier_entry.items() if isinstance(v, dict)):
            section = tier_entry[preset_name]
            lines.extend(["", f"[tiers.{tier_key}.{_toml_key(preset_name)}]"])
            ordered = [spec.key for spec in METRICS if spec.key in section]
            for key in ordered:
                spec = METRIC_BY_KEY[key]
                val = section[key]
                formatted = str(int(val)) if spec.is_int else f"{float(val):.2f}"
                lines.append(f"{key} = {formatted}")
    return "\n".join(lines) + "\n"


def init_budget(
    report: dict[str, Any],
    out: Path,
    *,
    margin_pct: float = DEFAULT_MARGIN_PCT,
    tier: str | None = None,
    preset: str | None = None,
) -> dict[str, Any]:
    """Writes (or updates a tier/preset section in) a ``*.budget.toml`` from a perf report plus ``margin_pct``."""
    if not math.isfinite(margin_pct) or margin_pct < 0.0:
        raise AaaError("bad_request", f"margin_pct must be 0 or more, got {margin_pct}.")
    run, _ = unpack_perf(report)
    measured = extract_metrics(report)
    if not measured:
        raise AaaError("bad_perf", "The perf report contains no measurable metrics to initialise a budget from.")

    gpu = str((run.get("hardware") or {}).get("gpu", "")) if isinstance(run.get("hardware"), dict) else ""
    chosen_tier = _normalize_id(tier or gpu or "default")
    chosen_preset = _normalize_id(preset or str(run.get("quality") or "medium"))
    factor = 1.0 + margin_pct / 100.0

    new_limits: dict[str, int | float] = {}
    for key in INIT_KEYS:
        if key not in measured:
            continue
        spec = METRIC_BY_KEY[key]
        raw = measured[key]
        if key == "orphan_nodes":
            new_limits[key] = round(raw)
        elif spec.is_int:
            new_limits[key] = math.ceil(raw * factor)
        else:
            new_limits[key] = round(raw * factor, 2)

    existing: dict[str, Any] = load_budget_file(out) if out.is_file() else {"schema": SCHEMA_VERSION, "tiers": {}}
    if run.get("scene") and not existing.get("scene"):
        existing["scene"] = str(run["scene"])
    if not existing.get("default_tier"):
        existing["default_tier"] = chosen_tier
    tiers = existing.setdefault("tiers", {})
    tier_entry = tiers.setdefault(chosen_tier, {})
    if gpu and "match" not in tier_entry:
        tier_entry["match"] = [gpu]
    tier_entry[chosen_preset] = new_limits

    text = _serialize_budget_toml(existing)
    tomllib.loads(text)  # self-check valid TOML before touching disk
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(text, encoding="utf-8")
    return {
        "ok": True,
        "budget_file": str(out),
        "tier": chosen_tier,
        "preset": chosen_preset,
        "margin_pct": margin_pct,
        "budgets": new_limits,
    }


# --- 3. soak leak analysis (Theil-Sen + Sen CI) --------------------------------------------------------------------


def theil_sen_slope(
    times_hours: npt.NDArray[np.float64],
    values: npt.NDArray[np.float64],
    confidence: float = DEFAULT_CONFIDENCE,
) -> tuple[float, float, float, float]:
    """Theil-Sen median pairwise slope and Sen (1968) distribution-free confidence interval.

    Returns ``(slope_per_hour, ci_low_per_hour, ci_high_per_hour, baseline_at_t0)``.
    For runs longer than ``MAX_EXACT_SOAK_SAMPLES``, sequential equal-count bins are reduced by median so memory
    stays bounded (O(SOAK_BINS^2) <= 1 MB) while preserving linear trends and outlier resistance.
    """
    if times_hours.size < 4 or times_hours.size != values.size:
        raise AaaError("bad_soak", "Need at least 4 post-warmup samples to estimate a soak trend.")
    if not (np.all(np.isfinite(times_hours)) and np.all(np.isfinite(values))):
        raise AaaError("bad_soak", "Soak timestamps and metric values must be finite numbers.")
    if not 0.5 <= confidence < 1.0:
        raise AaaError("bad_request", f"confidence must be in [0.5, 1.0), got {confidence}.")

    order = np.argsort(times_hours, kind="mergesort")
    x = times_hours[order].astype(np.float64)
    y = values[order].astype(np.float64)
    if x.size > MAX_EXACT_SOAK_SAMPLES:
        edges = np.linspace(0, x.size, SOAK_BINS + 1, dtype=np.intp)
        x = np.array([float(np.median(x[a:b])) for a, b in itertools.pairwise(edges)], dtype=np.float64)
        y = np.array([float(np.median(y[a:b])) for a, b in itertools.pairwise(edges)], dtype=np.float64)

    n = int(x.size)
    if x[-1] <= x[0]:
        raise AaaError("bad_soak", "Soak samples do not span positive time.")

    idx_i, idx_j = np.triu_indices(n, k=1)
    dx = x[idx_j] - x[idx_i]
    valid = dx > 0.0
    if not np.any(valid):
        raise AaaError("bad_soak", "Soak samples have no distinct timestamps.")
    slopes = np.sort((y[idx_j[valid]] - y[idx_i[valid]]) / dx[valid])
    pair_count = int(slopes.size)
    slope = float(np.median(slopes))

    # Exact variance of Kendall's S with tie correction on x (Sen 1968, eq. 2.7).
    _, counts = np.unique(x, return_counts=True)
    tie_term = int(np.sum(counts * (counts - 1) * (2 * counts + 5)))
    var_s = (n * (n - 1) * (2 * n + 5) - tie_term) / 18.0
    z = float(norm.ppf(1.0 - (1.0 - confidence) / 2.0))
    c_alpha = z * math.sqrt(max(var_s, 0.0))

    lo_idx = max(0, min(pair_count - 1, math.floor((pair_count - c_alpha) / 2.0)))
    hi_idx = max(lo_idx, min(pair_count - 1, math.ceil((pair_count + c_alpha) / 2.0) - 1))
    ci_low = float(slopes[lo_idx])
    ci_high = float(slopes[hi_idx])
    baseline = float(np.median(y - slope * (x - x[0])))
    return slope, ci_low, ci_high, baseline


def _to_float_array(raw: Any, label: str, *, error_code: str = "bad_soak") -> npt.NDArray[np.float64]:
    if not isinstance(raw, list):
        raise AaaError(error_code, f"Expected a list of numbers for {label}.")
    if any(type(item) is bool for item in raw):
        raise AaaError(error_code, f"Boolean entry not allowed in {label}.")
    try:
        arr = np.asarray(raw)
    except ValueError:
        raise AaaError(error_code, f"Malformed array in {label}.") from None
    if arr.size == 0:
        return np.empty(0, dtype=np.float64)
    if arr.dtype.kind not in ("i", "u", "f"):
        raise AaaError(error_code, f"Non-numeric entry in {label}.")
    out = arr.astype(np.float64, copy=False)
    if not np.all(np.isfinite(out)):
        raise AaaError(error_code, f"Non-finite value in {label}.")
    return out


def _extract_soak_series(run: dict[str, Any]) -> tuple[npt.NDArray[np.float64], dict[str, npt.NDArray[np.float64]]]:
    """Reads soak time series from ``perf.json`` (``perf.soak``), a standalone soak file, or ``world-stream``'s run."""
    # Case 1: perf.json ({"perf": {"soak": {"t_s": [...], "ram_bytes": [...], ...}}}) or top-level columnar.
    source = run.get("perf", {}).get("soak") if isinstance(run.get("perf"), dict) else None
    if source is None and isinstance(run.get("soak"), dict):
        source = run["soak"]
    if source is None and "t_s" in run:
        source = run

    if isinstance(source, dict) and isinstance(source.get("t_s"), list):
        times = _to_float_array(source["t_s"], "t_s")
        mapping = {
            "ram": ("ram_bytes", "ram_mb", "static_bytes", "memory_mb"),
            "vram": ("vram_bytes", "vram_mb", "video_bytes"),
            "nodes": ("nodes",),
            "resources": ("resources",),
        }
        series: dict[str, npt.NDArray[np.float64]] = {}
        for metric, keys in mapping.items():
            for key in keys:
                if key in source:
                    arr = _to_float_array(source[key], key)
                    if arr.size != times.size:
                        raise AaaError(
                            "bad_soak", f"Soak series {key!r} length ({arr.size}) does not match t_s ({times.size})."
                        )
                    series[metric] = arr
                    break
        if series:
            return times, series

    # Case 2: row-oriented {"samples": [{"t_s": ..., "ram_bytes": ..., ...}]}
    rows = run.get("samples")
    if isinstance(rows, list) and rows and isinstance(rows[0], dict):
        t_key = next((k for k in ("t_s", "t", "time_s", "seconds") if k in rows[0]), None)
        if t_key is not None:
            for idx, row in enumerate(rows):
                if not isinstance(row, dict) or t_key not in row:
                    raise AaaError("bad_soak", f"Soak sample {idx} is missing timestamp key {t_key!r}.")
            times = _to_float_array([r[t_key] for r in rows], f"samples.{t_key}")
            series = {}
            for metric, keys in (
                ("ram", ("ram_bytes", "ram_mb", "static_bytes", "memory_mb")),
                ("vram", ("vram_bytes", "vram_mb", "video_bytes")),
                ("nodes", ("nodes",)),
                ("resources", ("resources",)),
            ):
                chosen = next((k for k in keys if k in rows[0]), None)
                if chosen is not None:
                    for idx, row in enumerate(rows):
                        if chosen not in row:
                            raise AaaError("bad_soak", f"Soak sample {idx} is missing {chosen!r}.")
                    series[metric] = _to_float_array([r[chosen] for r in rows], f"samples.{chosen}")
            if series:
                return times, series

    # Case 3: world-stream run.json ({"columns": [...], "frames": [[...]]})
    if isinstance(run.get("columns"), list) and isinstance(run.get("frames"), list) and run["frames"]:
        cols = [str(c) for c in run["columns"]]
        width = len(cols)
        if width == 0:
            raise AaaError("bad_soak", "Soak frames table has no columns.")
        for idx, row in enumerate(run["frames"]):
            if not isinstance(row, list) or len(row) != width:
                raise AaaError("bad_soak", f"Soak frame row {idx} has wrong length (expected {width}).")
        flat = _to_float_array([cell for row in run["frames"] for cell in row], "frames")
        table = flat.reshape(-1, width)
        col_map = {name: table[:, i] for i, name in enumerate(cols)}
        if "t" in col_map:
            series = {}
            if "memory_mb" in col_map:
                series["ram"] = col_map["memory_mb"]
            if "objects" in col_map:
                series["nodes"] = col_map["objects"]
            if series:
                return col_map["t"], series

    raise AaaError(
        "bad_soak",
        "No soak time series found (expected perf.soak, samples list with t_s, or columns/frames).",
    )


def analyze_soak(
    run: dict[str, Any],
    *,
    warmup_seconds: float | None = None,
    warmup_fraction: float = DEFAULT_WARMUP_FRACTION,
    max_growth_pct: float = DEFAULT_MAX_GROWTH_PCT,
    confidence: float = DEFAULT_CONFIDENCE,
) -> dict[str, Any]:
    """Robust Theil-Sen leak detector over RAM, VRAM, nodes and resources after warm-up.

    A metric fails when growth is statistically positive (``ci_low > 0``) AND the upper CI bound reaches
    ``max_growth_pct`` %/hour: zero-mean noise has ``ci_low <= 0`` so it does not fail, benign drift well below
    the limit has ``ci_high < max_growth_pct`` so it passes as ``drift``, and a real leak of ``max_growth_pct``
    %/hour fails reliably even when sampling noise nudges the point estimate slightly below the threshold.
    """
    if warmup_seconds is not None and (not math.isfinite(warmup_seconds) or warmup_seconds < 0.0):
        raise AaaError("bad_request", f"warmup_seconds must be 0 or more, got {warmup_seconds}.")
    if not math.isfinite(warmup_fraction) or not 0.0 <= warmup_fraction < 0.9:
        raise AaaError("bad_request", f"warmup_fraction must be in [0, 0.9), got {warmup_fraction}.")
    if not math.isfinite(max_growth_pct) or max_growth_pct < 0.0:
        raise AaaError("bad_request", f"max_growth_pct must be 0 or more, got {max_growth_pct}.")

    times_s, series = _extract_soak_series(run)
    if times_s.size < 4:
        raise AaaError("bad_soak", f"Need at least 4 samples for soak analysis, got {times_s.size}.")

    t_start = float(np.min(times_s))
    duration_s = float(np.max(times_s) - t_start)
    if duration_s <= 0.0:
        raise AaaError("bad_soak", "Soak timestamps do not advance.")
    cutoff = t_start + (warmup_seconds if warmup_seconds is not None else duration_s * warmup_fraction)
    mask = times_s >= cutoff - 1e-9
    kept_times = times_s[mask]
    if kept_times.size < 4:
        raise AaaError(
            "bad_soak",
            f"Only {kept_times.size} sample(s) left after {cutoff - t_start:.1f} s warm-up (need at least 4).",
        )
    t_min = float(np.min(kept_times))
    t_max = float(np.max(kept_times))
    analyzed_hours = (t_max - t_min) / 3600.0
    if analyzed_hours <= 0.0:
        raise AaaError("bad_soak", "Post-warmup soak samples do not span positive time.")
    times_hours = (kept_times - t_min) / 3600.0

    results: dict[str, dict[str, Any]] = {}
    leaks: list[str] = []
    table_rows: list[list[str]] = []

    for name in ("ram", "vram", "nodes", "resources"):
        if name not in series:
            continue
        vals = series[name][mask]
        slope, ci_low, ci_high, baseline = theil_sen_slope(times_hours, vals, confidence=confidence)
        if baseline > 0.0:
            growth_pct = slope / baseline * 100.0
            ci_low_pct = ci_low / baseline * 100.0
            ci_high_pct = ci_high / baseline * 100.0
        else:
            growth_pct = 0.0 if slope <= 0.0 else float("inf")
            ci_low_pct = 0.0 if ci_low <= 0.0 else float("inf")
            ci_high_pct = 0.0 if ci_high <= 0.0 else float("inf")

        significant = ci_low_pct > 0.0
        leaked = significant and ci_high_pct >= max_growth_pct - 1e-9
        if leaked:
            leaks.append(name)
        status = "leak" if leaked else ("drift" if significant else "pass")
        results[name] = {
            "baseline": round(baseline, 3),
            "slope_per_hour": round(slope, 4),
            "growth_pct_per_hour": round(growth_pct, 4) if math.isfinite(growth_pct) else None,
            "ci_low_pct_per_hour": round(ci_low_pct, 4) if math.isfinite(ci_low_pct) else None,
            "ci_high_pct_per_hour": round(ci_high_pct, 4) if math.isfinite(ci_high_pct) else None,
            "significant": significant,
            "leaked": leaked,
            "status": status,
        }
        g_str = f"{growth_pct:+.3f}%/h" if math.isfinite(growth_pct) else "+inf"
        ci_str = (
            f"[{ci_low_pct:+.3f}, {ci_high_pct:+.3f}]%/h"
            if math.isfinite(ci_low_pct) and math.isfinite(ci_high_pct)
            else "[+inf, +inf]"
        )
        table_rows.append([name.upper(), g_str, ci_str, status.upper()])

    passed = not leaks
    verdict = "PASS" if passed else f"FAIL ({', '.join(leaks)})"
    header = (
        f"Soak leak check ({int(kept_times.size)} samples over {analyzed_hours * 60.0:.1f} min, "
        f"limit {max_growth_pct:g}%/h, {round(confidence * 100)}% CI): {verdict}"
    )
    table = header + "\n\n" + _format_table(["Metric", "Growth", "CI", "Status"], table_rows, {1, 2})
    return {
        "ok": True,
        "status": "pass" if passed else "fail",
        "passed": passed,
        "samples_total": int(times_s.size),
        "samples_analyzed": int(kept_times.size),
        "warmup_seconds": round(cutoff - t_start, 2),
        "duration_hours": round(analyzed_hours, 4),
        "max_growth_pct_per_hour": max_growth_pct,
        "confidence": confidence,
        "metrics": results,
        "leaks": leaks,
        "table": table,
    }


# --- 4. noise-aware diff between two runs --------------------------------------------------------------------------


def _robust_scale(values: npt.NDArray[np.float64]) -> float:
    """Scale estimator immune to single-frame spikes: max of MAD*1.4826 and IQR/1.349."""
    if values.size < 2:
        return 0.0
    med = float(np.median(values))
    mad = float(np.median(np.abs(values - med))) * 1.4826
    q75, q25 = np.percentile(values, [75, 25])
    iqr = float(q75 - q25) / 1.34898
    return max(mad, iqr)


def _sample_array(report: dict[str, Any], key: str) -> tuple[npt.NDArray[np.float64] | None, str]:
    """Finds per-frame or soak samples backing ``key``, plus its quantile kind ('p50', 'p95', 'p99', 'worst')."""
    _, perf = unpack_perf(report)
    samples = _as_dict(perf, "samples")
    frame_map = {
        "frame_p50_ms": ("frame_ms", "p50"),
        "frame_p95_ms": ("frame_ms", "p95"),
        "frame_p99_ms": ("frame_ms", "p99"),
        "frame_worst_ms": ("frame_ms", "worst"),
        "gpu_p50_ms": ("render_gpu_ms", "p50"),
        "cpu_p50_ms": ("render_cpu_ms", "p50"),
    }
    if key in frame_map:
        field, qkind = frame_map[key]
        raw = samples.get(field)
        if isinstance(raw, list) and len(raw) >= 4:
            return _to_float_array(raw, f"samples.{field}", error_code="bad_perf"), qkind
    soak = _as_dict(perf, "soak")
    soak_map = {
        "ram_mb": ("ram_bytes", 1.0 / MIB),
        "vram_mb": ("vram_bytes", 1.0 / MIB),
        "nodes": ("nodes", 1.0),
        "resources": ("resources", 1.0),
    }
    if key in soak_map:
        field, scale = soak_map[key]
        raw = soak.get(field)
        if isinstance(raw, list) and len(raw) >= 4:
            return _to_float_array(raw, f"soak.{field}", error_code="bad_perf") * scale, "p50"
    return None, "p50"


def _noise_band(
    spec: MetricSpec,
    a_val: float,
    b_val: float,
    a_samples: npt.NDArray[np.float64] | None,
    b_samples: npt.NDArray[np.float64] | None,
    qkind: str,
    *,
    noise_pct: float,
    z: float,
) -> float:
    """Noise half-width for ``b_val - a_val`` combining within-run sample dispersion and the fallback relative floor."""
    rel_floor = 0.0
    if spec.kind == "timing":
        rel_floor = abs(a_val) * (noise_pct / 100.0)
    elif spec.kind == "memory":
        rel_floor = abs(a_val) * (noise_pct / 200.0)  # tighter floor for memory than frame timing

    sample_band = 0.0
    if a_samples is not None and b_samples is not None:
        sa, sb = _robust_scale(a_samples), _robust_scale(b_samples)
        factor = _QUANTILE_SE_FACTOR[qkind]
        se = factor * math.sqrt((sa * sa) / a_samples.size + (sb * sb) / b_samples.size)
        sample_band = z * se
        if qkind == "worst":
            sample_band = max(sample_band, 0.5 * max(sa, sb))
    return max(sample_band, rel_floor)


def diff_runs(
    report_a: dict[str, Any],
    report_b: dict[str, Any],
    *,
    noise_pct: float = DEFAULT_NOISE_PCT,
    confidence: float = DEFAULT_CONFIDENCE,
    fail_on_growth: bool = False,
) -> dict[str, Any]:
    """Compares run B against baseline run A, separating significant growth from within-run noise."""
    if not math.isfinite(noise_pct) or noise_pct < 0.0:
        raise AaaError("bad_request", f"noise_pct must be 0 or more, got {noise_pct}.")
    if not 0.5 <= confidence < 1.0:
        raise AaaError("bad_request", f"confidence must be in [0.5, 1.0), got {confidence}.")

    metrics_a = extract_metrics(report_a)
    metrics_b = extract_metrics(report_b)
    z = float(norm.ppf(1.0 - (1.0 - confidence) / 2.0))

    changes: list[dict[str, Any]] = []
    grew: list[dict[str, Any]] = []
    shrank: list[dict[str, Any]] = []
    within_noise: list[dict[str, Any]] = []
    table_rows: list[list[str]] = []

    for spec in METRICS:
        if spec.key not in metrics_a or spec.key not in metrics_b:
            continue
        a_val, b_val = metrics_a[spec.key], metrics_b[spec.key]
        delta = b_val - a_val
        delta_pct = round(delta / a_val * 100.0, 2) if a_val > 0.0 else (0.0 if delta == 0.0 else None)
        a_samp, qkind = _sample_array(report_a, spec.key)
        b_samp, _ = _sample_array(report_b, spec.key)
        noise = _noise_band(spec, a_val, b_val, a_samp, b_samp, qkind, noise_pct=noise_pct, z=z)

        if abs(delta) <= 1e-9:
            direction = "same"
        elif abs(delta) <= noise + 1e-9:
            direction = "noise"
        elif delta > 0.0:
            direction = "grew"
        else:
            direction = "shrank"

        row: dict[str, Any] = {
            "metric": spec.key,
            "label": spec.label,
            "unit": spec.unit,
            "a": round(a_val) if spec.is_int else round(a_val, 3),
            "b": round(b_val) if spec.is_int else round(b_val, 3),
            "delta": round(delta) if spec.is_int else round(delta, 3),
            "delta_pct": delta_pct,
            "noise": round(noise, 3),
            "significant": direction in ("grew", "shrank"),
            "direction": direction,
        }
        changes.append(row)
        if direction == "grew":
            grew.append(row)
        elif direction == "shrank":
            shrank.append(row)
        elif direction == "noise":
            within_noise.append(row)

        delta_str = f"{delta:+.0f}" if spec.is_int else f"{delta:+.2f} {spec.unit}".strip()
        if delta_pct is not None and delta != 0:
            delta_str += f" ({delta_pct:+.1f}%)"
        noise_str = f"+-{noise:.2f}" if not spec.is_int else f"+-{noise:.0f}"
        table_rows.append(
            [
                spec.label,
                _fmt_value(a_val, spec),
                _fmt_value(b_val, spec),
                delta_str,
                noise_str,
                direction.upper(),
            ]
        )

    # Compare memory holders if present in either report.
    holders_a = {(h["kind"], h["path"]): h["bytes"] for h in extract_holders(report_a, limit=50)}
    holders_b = {(h["kind"], h["path"]): h["bytes"] for h in extract_holders(report_b, limit=50)}
    holders_grew: list[dict[str, Any]] = []
    for (kind, path), b_bytes in holders_b.items():
        a_bytes = holders_a.get((kind, path), 0)
        if b_bytes > a_bytes:
            holders_grew.append(
                {
                    "kind": kind,
                    "path": path,
                    "a_mb": round(a_bytes / MIB, 3),
                    "b_mb": round(b_bytes / MIB, 3),
                    "delta_mb": round((b_bytes - a_bytes) / MIB, 3),
                }
            )
    holders_grew.sort(key=lambda h: -float(h["delta_mb"]))
    holders_grew = holders_grew[:TOP_HOLDERS]

    passed = (not grew) if fail_on_growth else True
    header = (
        f"Budget diff: {len(grew)} grew, {len(shrank)} shrank, {len(within_noise)} within noise "
        f"({round(confidence * 100)}% CI, floor {noise_pct:g}%)"
    )
    parts = [
        header,
        _format_table(["Metric", "A", "B", "Delta", "Noise", "Result"], table_rows, {1, 2, 3, 4}),
    ]
    if holders_grew:
        h_rows = [
            [h["kind"], f"{h['a_mb']:.2f} MB", f"{h['b_mb']:.2f} MB", f"+{h['delta_mb']:.2f} MB", h["path"]]
            for h in holders_grew
        ]
        parts.append("Holders that grew:\n" + _format_table(["Kind", "A", "B", "Delta", "Path"], h_rows, {1, 2, 3}))

    return {
        "ok": True,
        "status": "pass" if passed else "fail",
        "passed": passed,
        "confidence": confidence,
        "noise_pct": noise_pct,
        "changes": changes,
        "grew": grew,
        "shrank": shrank,
        "within_noise": within_noise,
        "holders_grew": holders_grew,
        "table": "\n\n".join(parts),
    }
