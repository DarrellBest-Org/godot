# P9 High resolution and 4K

**Rating: 60 / 100.** Goal: 100. Native and reconstructed 4K.

## What 100 looks like

4K output at 60 fps with dynamic resolution on mid-high GPUs.

## Sub-features a 100 requires

- Dynamic resolution with a frame-time target
- Native 4K captures
- UI scaling

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 4K at 60 fps with an upscaler on RTX 3080 in the pool
- Dynamic resolution holds 16.6 ms on the route

## Evidence that proves it

- 4K crops
- Frame-time graphs

## Where we are

- **Stock Godot 4.7.2:** Render scale at any size.
- **Ours:** Runs render the asked size; pool route at 4K: 10.1 ms GPU on RTX 3080 (PR 25, open).
- **Gap to 100:** Dynamic resolution, Thor numbers.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md), [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Merge PR 25
2. Dynamic resolution controller
