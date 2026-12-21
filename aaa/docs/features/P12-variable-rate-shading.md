# P12 Variable rate shading (added 2026-12-21)

**Rating: 10 / 100.** Goal: 100. Spending shading and rays where the eye looks.

## What 100 looks like

Activision's [SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/) variable rate ray tracing in Call of Duty: per-pixel ray budgets with a fixed total; VRS tier 2 in Gears and Doom.

## Sub-features a 100 requires

- VRS from contrast and motion
- Foveated rendering for XR
- Variable rate ray tracing

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 10% GPU saving with no visible loss on the route

## Evidence that proves it

- VRS mask frames and cost table

## Where we are

- **Stock Godot 4.7.2:** Foveated rendering (Vulkan subsampled images) on the Mobile renderer, VRS images for XR.
- **Ours:** Nothing.
- **Gap to 100:** Contrast-adaptive VRS, ray budgets.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [R7](R7-hardware-ray-tracing.md)

Next steps, in order:

1. Contrast-adaptive VRS on Forward+
