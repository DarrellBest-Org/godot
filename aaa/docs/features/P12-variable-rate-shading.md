# P12 Variable rate shading (added 2026-12-21)

**Rating: 8 / 100.** Goal: 100. Spending shading and rays where they matter.

**Rating basis:** Stock VRS images and foveation for XR only.

## What 100 looks like

Infinity Ward's variable rate ray tracing ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)): per-pixel ray budgets with a constant total; VRS tier 2 in Gears and Doom.

## Sub-features a 100 requires

1. Contrast- and motion-adaptive VRS images
2. Foveated rendering for XR
3. Variable rate ray tracing with a temporal gradient pre-pass
4. GPU scheduler keeping total rays constant
5. Per-material VRS opt-out for text and UI

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 10% GPU-MS saving with SSIM 0.98 or higher vs VRS off on the route.

## Evidence that proves it

- VRS mask frames and cost table

## Where we are

- **Stock Godot 4.7.2:** VRS images for XR, Vulkan subsampled images (Mobile renderer, 4.7).
- **Ours:** Nothing.
- **Gap to 100:** Adaptive VRS, ray budgets.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [R7](R7-hardware-ray-tracing.md)

Next steps, in order:

1. Contrast-adaptive VRS on Forward+
