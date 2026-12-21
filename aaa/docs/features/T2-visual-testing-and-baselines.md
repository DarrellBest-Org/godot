# T2 Visual testing and baselines

**Rating: 58 / 100.** Goal: 100. Proving a picture is right.

## What 100 looks like

Studios gate builds on image baselines per GPU (Frostbite, Unity Graphics tests).

## Sub-features a 100 requires

- Pixel and perceptual compares (LPIPS, DINOv2)
- Baselines per GPU
- Street-photo survey for CONA

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Baselines on Thor and RTX 3080 for every slice
- A 1-stop lighting regression fails the gate

## Evidence that proves it

- Baseline reports

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Compares, `aaa baseline`, seam test (merged); RTX 3080 baselines (PR 10, open).
- **Gap to 100:** Perceptual scores, Thor baselines.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Merge PR 10
2. Thor baselines
