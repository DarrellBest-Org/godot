# P11 Denoising (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Cleaning noisy ray-traced results.

## What 100 looks like

DLSS Ray Reconstruction (id Tech 8, Cyberpunk 2077), [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) Ray Regeneration, NVIDIA's ReLAX/ReBLUR (NRD).

## Sub-features a 100 requires

- Spatio-temporal denoiser for shadows, reflections and GI
- ML denoisers where available
- Fallback for all GPUs

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 1-sample-per-pixel RT reflections look clean at 1440p
- Under 1.5 ms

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
