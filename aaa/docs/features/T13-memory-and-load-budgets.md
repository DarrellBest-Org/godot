# T13 Memory and load budgets (added 2026-12-21)

**Rating: 25 / 100.** Goal: 100. Staying inside memory and loading fast.

## What 100 looks like

Budgets per platform enforced in CI.

## Sub-features a 100 requires

- VRAM and RAM budgets
- Load-time targets
- Leak tests

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Pool loads under 2 s on RTX 3080 (today 2.0 s)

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
