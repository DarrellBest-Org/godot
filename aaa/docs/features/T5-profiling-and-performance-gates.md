# T5 Profiling and performance gates

**Rating: 56 / 100.** Goal: 100. Knowing what everything costs, and failing builds that get slower.

**Rating basis:** Stock profilers plus our `--perf` runs. `aaa perf-gate` (2026-12-23) holds repeated runs to a budget file and an approved baseline, and says "cannot tell" when they are too noisy: in 200 simulated trials with runs 1% apart it caught every 10% slowdown, with 1 false alarm. Feature-specific native GPU timings now exist; the native T5 gate baseline, seeded real-GPU regression and noisy-run acceptance remain unverified. 45 to 50 (2026-12-21): per-pass GPU timings in every `--perf` run (Godot's RenderingDevice timestamps, per viewport; pool 1080p: the main view's passes sum to 2.947 ms against 2.964 ms measured).

## What 100 looks like

Unreal Insights, PIX, Razor; per-scene budgets enforced in CI at every studio.

## Sub-features a 100 requires

1. Per-pass GPU timings
2. Budgets per scene in the gate
3. Long-session tests
4. Reference hardware runs

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A seeded 10% GPU-MS regression fails the perf gate on Thor (pytest).
- PASS-MS reported for every pass (to build).

## Evidence that proves it

- Perf reports

## Where we are

- **Stock Godot 4.7.2:** GPU and visual profilers, monitors.
- **Ours:** `--perf` runs (median, p95, p99, VRAM, per-pass GPU ms) on RTX 3080.
- **Gap to 100:** Native reference-hardware gate qualification: approved real-GPU baseline, seeded native slowdown and noisy-run verdict ([#443](https://github.com/DarrellBest-Org/godot/issues/443)); long-session tests and live-run pass timings.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Qualify [#443](https://github.com/DarrellBest-Org/godot/issues/443) on a quiet, pinned native reference machine, keeping hardware-specific results separate.
2. Approve the pool's real-GPU baseline and test a seeded native regression plus an inconclusive noisy run; then extend coverage to long sessions.
