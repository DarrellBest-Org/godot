# T3 Lighting reference

**Rating: 65 / 100.** Goal: 100. Path-traced ground truth for the game's light.

## What 100 looks like

Unreal's built-in path tracer as reference.

## Sub-features a 100 requires

- In-engine path tracer
- Gap per region in stops
- Clay and full material modes

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Every view's gap measured with exposure stated

## Evidence that proves it

- Evidence sheets

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa reference` with Cycles (merged); fixes (PRs 18, 20, open).
- **Gap to 100:** In-engine tracer (R19).

## How it gets built

- **Engine or add-on:** Tools; in-engine needs R19.
- **Depends on:** [R19](R19-real-time-path-tracing.md)

Next steps, in order:

1. Merge PRs 18, 20
