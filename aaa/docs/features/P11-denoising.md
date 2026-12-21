# P11 Denoising (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Cleaning noisy ray-traced results.

**Rating basis:** Nothing in stock or ours.

## What 100 looks like

DLSS Ray Reconstruction (id Tech 8, Cyberpunk 2077); [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) Ray Regeneration; NVIDIA's open NRD (ReLAX, ReBLUR, SIGMA).

## Sub-features a 100 requires

1. Spatio-temporal denoisers for shadows, reflections, GI
2. ML denoisers where available
3. Hit-distance-aware filtering
4. Fallback for all GPUs

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 1-sample RT reflections FLIP 0.1 or less vs a 64-sample reference (to build).
- Denoise PASS-MS 1.5 ms or less at 1440p.

## Evidence that proves it

- Noisy vs denoised sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++ plus vendor SDKs.
- **Depends on:** [R7](R7-hardware-ray-tracing.md)

Next steps, in order:

1. Integrate NRD (MIT licence)
