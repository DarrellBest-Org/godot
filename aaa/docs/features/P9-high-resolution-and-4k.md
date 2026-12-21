# P9 High resolution and 4K

**Rating: 58 / 100.** Goal: 100. Native and reconstructed 4K.

**Rating basis:** Stock render scale plus our exact-size capture and a 4K route measurement (PR 25, merged). Re-scored 55 to 58 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out.

## What 100 looks like

4K output at 60 fps with dynamic resolution on mid-high GPUs.

## Sub-features a 100 requires

1. Dynamic resolution with a frame-time target
2. Exact-size captures on any screen
3. UI scaling
4. 4K texture and LOD budgets

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- GPU-MS p95 16.6 ms or less at 4K output with an upscaler on RTX 3080 in the pool.
- Dynamic resolution keeps p95 within 5% of target on the route.

## Evidence that proves it

- 4K crops
- Frame-time graphs

## Where we are

- **Stock Godot 4.7.2:** Render scale at any size.
- **Ours:** Pool route at 4K: 10.1 ms GPU on RTX 3080 (PR 25, merged).
- **Gap to 100:** Dynamic resolution, Thor numbers.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md), [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Merge PR 25
2. Dynamic resolution controller
