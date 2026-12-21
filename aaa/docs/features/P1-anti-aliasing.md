# P1 Anti-aliasing

**Rating: 55 / 100.** Goal: 100. Removing jaggies and shimmer without blurring the picture.

## What 100 looks like

Temporal super resolution (Unreal TSR) and ML anti-aliasing (DLAA, FSR ML); Sony's [SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/) talk on the reworked PSSR shows where console AA is going.

## Sub-features a 100 requires

- TAA without ghosting on thin geometry and particles
- A TSR-class temporal upscaler as the default
- Reactive and transparency masks
- Sharpening tuned per preset

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Ghosting test (rubble, wires, rain) under the threshold in the harness
- No shimmer on the walk route (temporal metric)
- Under 1 ms at 1440p

## Evidence that proves it

- Crop sheet with each AA mode
- Walk video

## Where we are

- **Stock Godot 4.7.2:** TAA, SMAA, FXAA, MSAA.
- **Ours:** Nothing.
- **Gap to 100:** A TSR-class upscaler, ghosting fixes.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Ghosting test in the harness
2. TAA reactive masks
