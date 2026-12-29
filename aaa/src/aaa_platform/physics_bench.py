"""60 Hz 3D physics benchmark (G13, ``aaa physics-bench``): request validation, result analysis and Markdown
table formatting for ``addons/aaa_harness/physics_bench.gd``. Pure Python, no Godot required."""

from __future__ import annotations

import math
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from aaa_platform import recording
from aaa_platform.errors import AaaError

SCENES: tuple[str, ...] = ("falling_boxes", "stacked_wall", "ragdolls", "characters", "ray_casts")
DEFAULT_COUNTS: dict[str, int] = {
    "falling_boxes": 5000,
    "stacked_wall": 500,
    "ragdolls": 50,
    "characters": 200,
    "ray_casts": 2000,
}
DEFAULT_SEED = 42
DEFAULT_WARMUP_STEPS = 15
DEFAULT_STEPS = 60
DEFAULT_LIMIT_MS = 4.0
DEFAULT_LIMIT_BODIES = 5000
RAGDOLL_BODIES = 10
RAGDOLL_JOINTS = 9
MAX_COUNT = 50_000


@dataclass(frozen=True)
class BenchConfig:
    """Validated parameters for a physics benchmark run."""

    scenes: tuple[str, ...] = SCENES
    counts: tuple[int, ...] | None = None
    seed: int = DEFAULT_SEED
    warmup_steps: int = DEFAULT_WARMUP_STEPS
    steps: int = DEFAULT_STEPS
    limit_ms: float = DEFAULT_LIMIT_MS
    limit_bodies: int = DEFAULT_LIMIT_BODIES
    rendered: bool = False
    record_fps: int | None = None

    def check(self) -> None:
        if not self.scenes:
            raise AaaError("bad_request", "At least one scene is required.")
        for name in self.scenes:
            if name not in SCENES:
                raise AaaError("bad_request", f"Unknown physics scene {name!r}; expected one of {', '.join(SCENES)}.")
        if self.counts is not None:
            if not self.counts:
                raise AaaError("bad_request", "counts must not be empty.")
            for count in self.counts:
                if not isinstance(count, int) or isinstance(count, bool) or not 1 <= count <= MAX_COUNT:
                    raise AaaError("bad_request", f"count must be an integer from 1 to {MAX_COUNT}, got {count!r}.")
        if not 0 <= self.warmup_steps <= 600:
            raise AaaError("bad_request", f"warmup_steps must be 0 to 600, got {self.warmup_steps}.")
        if not 5 <= self.steps <= 1800:
            raise AaaError("bad_request", f"steps must be 5 to 1800, got {self.steps}.")
        if not math.isfinite(self.limit_ms) or not 0.0 < self.limit_ms <= 1000.0:
            raise AaaError("bad_request", f"limit_ms must be between 0 and 1000 ms, got {self.limit_ms}.")
        if not 1 <= self.limit_bodies <= MAX_COUNT:
            raise AaaError("bad_request", f"limit_bodies must be 1 to {MAX_COUNT}, got {self.limit_bodies}.")
        if self.record_fps is not None:
            recording.check_fps(self.record_fps)

    def runs(self) -> list[dict[str, Any]]:
        self.check()
        items: list[dict[str, Any]] = []
        for scene in self.scenes:
            scene_counts: Sequence[int] = self.counts if self.counts is not None else (DEFAULT_COUNTS[scene],)
            for count in scene_counts:
                items.append({"scene": scene, "count": int(count)})
        return items

    def request(self, out_path: Path) -> dict[str, Any]:
        return {
            "runs": self.runs(),
            "seed": int(self.seed),
            "warmup_steps": int(self.warmup_steps),
            "steps": int(self.steps),
            "limit_ms": float(self.limit_ms),
            "limit_bodies": int(self.limit_bodies),
            "recording": self.record_fps is not None,
            "out": str(out_path),
        }


def expected_bodies(scene: str, count: int) -> int:
    """Active physics body count expected for a given scene and unit count."""
    if scene == "ragdolls":
        return count * RAGDOLL_BODIES
    if scene == "ray_casts":
        return 0
    return count


def _count_ok(row: dict[str, Any]) -> bool:
    scene = str(row["scene"])
    count = int(row["count"])
    if scene == "ray_casts":
        return int(row.get("rays_per_step", 0)) == count and int(row.get("ray_hits_per_step", 0)) > 0
    want = expected_bodies(scene, count)
    if int(row.get("requested_bodies", -1)) != want or int(row.get("active_bodies", -1)) != want:
        return False
    if scene == "characters" and int(row.get("characters_pillar_overlaps", 0)) != 0:
        return False
    return not ("moved_bodies" in row and int(row["moved_bodies"]) <= 0)


def _within_limit(step: dict[str, Any], limit_ms: float) -> bool:
    # Compare before formatting. A fast median must not hide a slow tail.
    return 0.0 <= float(step["median"]) <= float(step["p95"]) <= limit_ms


def _passes_headline(row: dict[str, Any], limit_ms: float, physics_hz: int) -> bool:
    return (
        physics_hz == 60
        and _count_ok(row)
        and row.get("active_bodies_min") == int(row["requested_bodies"])
        and _within_limit(row["step_ms"], limit_ms)
    )


def evaluate_limit(
    results: Sequence[dict[str, Any]],
    *,
    limit_bodies: int = DEFAULT_LIMIT_BODIES,
    limit_ms: float = DEFAULT_LIMIT_MS,
    physics_hz: int = 0,
    recording_mode: bool = False,
) -> dict[str, Any]:
    """Evaluates the G13 5,000-active-body 4 ms/step @ 60 Hz gate against raw scene results.
    Reports the truth (pass or fail) without altering numbers."""
    candidates = [
        row
        for row in results
        if str(row.get("scene")) == "falling_boxes" and int(row.get("requested_bodies", 0)) >= limit_bodies
    ]
    if recording_mode or not candidates:
        return {
            "measured": False,
            "scene": "falling_boxes",
            "target_bodies": limit_bodies,
            "active_bodies": None,
            "limit_ms": limit_ms,
            "hz": physics_hz,
            "measured_ms": None,
            "p95_ms": None,
            "passed": None,
        }
    chosen = min(candidates, key=lambda row: int(row["requested_bodies"]))
    step_ms = chosen["step_ms"]
    median_ms = float(step_ms["median"])
    p95_ms = float(step_ms["p95"])
    active = int(chosen["active_bodies"])
    return {
        "measured": True,
        "scene": "falling_boxes",
        "target_bodies": limit_bodies,
        "active_bodies": active,
        "limit_ms": limit_ms,
        "hz": physics_hz,
        "measured_ms": median_ms,
        "p95_ms": p95_ms,
        "passed": _passes_headline(chosen, limit_ms, physics_hz),
    }


def format_table(
    results: Sequence[dict[str, Any]],
    *,
    limit_ms: float = DEFAULT_LIMIT_MS,
    limit_bodies: int = DEFAULT_LIMIT_BODIES,
    physics_hz: int = 0,
    recording_mode: bool = False,
) -> str:
    """Markdown table per scene and count for PR proofs and SUMMARY.md."""
    lines = [
        "| Scene | Count | Active bodies | Median ms | p95 ms | Max ms | Memory MB | Setup ms | Verdict |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---|",
    ]
    for row in results:
        scene = str(row["scene"])
        count = int(row["count"])
        unit = str(row.get("unit", "bodies"))
        active = int(row.get("active_bodies", 0))
        step = row["step_ms"]
        mem_mb = float(row.get("memory_bytes", 0)) / 1_048_576.0
        setup_ms = float(row.get("setup_ms", 0.0))
        median_ms = float(step["median"])
        count_ok = bool(row.get("count_ok", _count_ok(row)))
        if not count_ok:
            verdict = "FAIL (count)"
        elif recording_mode:
            verdict = "RECORDING"
        elif scene == "falling_boxes" and int(row.get("requested_bodies", 0)) >= limit_bodies:
            verdict = "PASS" if _passes_headline(row, limit_ms, physics_hz) else "FAIL"
        else:
            verdict = "SAMPLE" if _within_limit(step, limit_ms) else "OVER LIMIT"
        lines.append(
            f"| `{scene}` | {count:,} {unit} | {active:,} | {median_ms:.3f} | {float(step['p95']):.3f} "
            f"| {float(step['max']):.3f} | {mem_mb:.2f} | {setup_ms:.1f} | {verdict} |"
        )
    return "\n".join(lines)


def summarise(
    raw: dict[str, Any],
    *,
    limit_ms: float = DEFAULT_LIMIT_MS,
    limit_bodies: int = DEFAULT_LIMIT_BODIES,
) -> dict[str, Any]:
    """Validates and enriches raw JSON from ``physics_bench.gd`` with per-row checks, limit verdict and table."""
    raw_results = raw.get("results")
    if not isinstance(raw_results, list) or not raw_results:
        raise AaaError("physics_bench_failed", "physics_bench.gd reported no scene results.")
    hz = raw.get("physics_hz")
    physics_hz = hz if isinstance(hz, int) else 0
    recording_mode = raw.get("timing_mode") != "per_step"
    enriched: list[dict[str, Any]] = []
    for entry in raw_results:
        row = dict(entry)
        row["count_ok"] = _count_ok(row)
        row["within_limit"] = None if recording_mode else _within_limit(row["step_ms"], limit_ms)
        enriched.append(row)

    limit_check = evaluate_limit(
        enriched, limit_bodies=limit_bodies, limit_ms=limit_ms, physics_hz=physics_hz, recording_mode=recording_mode
    )
    all_counts_ok = all(bool(row["count_ok"]) for row in enriched)
    passed = limit_check["passed"] if all_counts_ok else False
    table = format_table(
        enriched, limit_ms=limit_ms, limit_bodies=limit_bodies, physics_hz=physics_hz, recording_mode=recording_mode
    )

    if limit_check["measured"]:
        cpu_ms = float(limit_check["measured_ms"])
    else:
        cpu_ms = max(float(row["step_ms"]["median"]) for row in enriched)

    thread_count = int(raw.get("thread_count", 0))
    worker_threads = int(raw.get("worker_threads", -1))
    if worker_threads <= 0:
        worker_threads = thread_count

    return {
        "ok": True,
        "passed": passed,
        "counts_ok": all_counts_ok,
        "timing_mode": raw.get("timing_mode", "unknown"),
        "engine": str(raw.get("engine", "")),
        "physics_engine": str(raw.get("physics_engine", "")),
        "physics_hz": physics_hz,
        "processor": str(raw.get("processor", "")),
        "thread_count": thread_count,
        "worker_threads": worker_threads,
        "os": str(raw.get("os", "")),
        "renderer": str(raw.get("renderer", "")),
        "seed": int(raw.get("seed", DEFAULT_SEED)),
        "warmup_steps": int(raw.get("warmup_steps", DEFAULT_WARMUP_STEPS)),
        "steps": int(raw.get("steps", DEFAULT_STEPS)),
        "cpu_ms": round(cpu_ms, 3),
        "load_ms": round(float(raw.get("load_ms", 0.0)), 3),
        "memory_bytes": int(raw.get("memory_bytes", 0)),
        "peak_memory_bytes": int(raw.get("peak_memory_bytes", 0)),
        "orphans_after": int(raw.get("orphans_after", 0)),
        "results": enriched,
        "limit_check": limit_check,
        "table": table,
    }


def summary_markdown(report: dict[str, Any]) -> str:
    """Full Markdown summary written beside ``physics_bench.json``."""
    lc = report["limit_check"]
    if lc["measured"]:
        gate = (
            f"**{'PASS' if lc['passed'] else 'FAIL'}** — {lc['active_bodies']:,} active bodies at "
            f"{lc['measured_ms']:.6f} ms median (p95 {lc['p95_ms']:.6f} ms) per {lc['hz']} Hz step "
            f"(limit: {lc['limit_ms']:g} ms)."
        )
    elif report["timing_mode"] != "per_step":
        gate = "Unmeasured. Recorded or unspecified frame timing cannot certify individual physics steps."
    else:
        gate = f"Not measured (no `falling_boxes` run with >= {lc['target_bodies']:,} bodies)."
    return "\n".join(
        [
            "# Physics Benchmark (G13)",
            "",
            f"- **Engine:** {report['engine']} ({report['physics_engine']}, {report['physics_hz']} Hz)",
            f"- **Processor:** {report['processor']} ({report['thread_count']} threads, "
            f"worker pool {report['worker_threads']})",
            f"- **OS / Renderer:** {report['os']} / {report['renderer']}",
            f"- **Seed / Steps:** seed={report['seed']}, warmup={report['warmup_steps']}, measured={report['steps']}",
            f"- **Limit check:** {gate}",
            "The 60 Hz gate checks the unrounded median and p95, with all requested bodies awake at both samples.",
            "The elapsed interval excludes sync and flush_queries before the first physics callback.",
            "",
            report["table"],
            "",
        ]
    )
