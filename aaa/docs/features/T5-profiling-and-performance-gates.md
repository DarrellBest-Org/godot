# T5 Profiling and performance gates

**Rating: 45 / 100.** Goal: 100. Knowing what everything costs, and failing builds that get slower.

## What 100 looks like

Unreal Insights, PIX, Razor; per-scene budgets enforced in CI at every studio.

## Sub-features a 100 requires

- Per-pass GPU timings
- Budgets per scene in the gate
- Long-session tests
- Reference hardware runs

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A 10% regression fails the gate on Thor

## Evidence that proves it

- Perf reports

## Where we are

- **Stock Godot 4.7.2:** GPU and visual profilers, monitors.
- **Ours:** `--perf` runs (median, p95, p99, VRAM) on RTX 3080.
- **Gap to 100:** Budgets, Thor, per-pass.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Thor numbers
2. Budget gate
