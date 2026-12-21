# T13 Memory and load budgets (added 2026-12-21)

**Rating: 25 / 100.** Goal: 100. Staying inside memory and loading fast.

**Rating basis:** `--perf` reports VRAM and load time; no budgets enforced.

## What 100 looks like

Budgets per platform enforced in CI.

## Sub-features a 100 requires

1. VRAM and RAM budgets
2. Load-time targets
3. Leak tests

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- LOAD 2 s or less for the pool on RTX 3080 (today 2.0 s, `--perf`).
- VRAM within the scene budget file (to build); 0 leaks over a 1 h soak (RAM growth 1% or less).

## Evidence that proves it

- Budget report

## Where we are

- **Stock Godot 4.7.2:** Monitors.
- **Ours:** VRAM and load time in perf runs.
- **Gap to 100:** Budgets in the gate.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Budget file per scene
