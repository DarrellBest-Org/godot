# T4 Lighting A/B

**Rating: 45 / 100.** Goal: 100. Seeing what each lighting feature adds and costs.

## What 100 looks like

Per-feature toggles with cost readouts in profiling tools.

## Sub-features a 100 requires

- A/B for every lighting feature
- Cost beside each

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- One command makes the sheet for all features

## Evidence that proves it

- A/B sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Sky-only vs baked (PR 24, open).
- **Gap to 100:** Coverage.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Merge PR 24
