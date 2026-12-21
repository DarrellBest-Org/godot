# R19 Real-time path tracing (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. A full path-traced lighting mode for the highest preset.

**Rating basis:** Nothing exists in stock or ours. `aaa reference` uses Cycles offline as a reference only.

## What 100 looks like

Cyberpunk 2077 Overdrive, Alan Wake 2 and [Doom: The Dark Ages (id Tech 8)](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) ship path tracing; EA SEED's ORCA radiance cache speeds it up without temporal history ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)); [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) carries ReSTIR PT improvements.

## Sub-features a 100 requires

1. ReSTIR PT sampling
2. Radiance cache (ORCA or neural)
3. ML denoising (P11)
4. All materials in the path tracer
5. Opacity micro-maps, SER
6. Fallback to R3

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Pool at GPU-MS 33 ms or less at 1440p with an upscaler on RTX 3080.
- STOPS 0.3 or less vs Cycles (`aaa reference`).

## Evidence that proves it

- Path traced vs raster vs Cycles sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing in engine.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md)

Next steps, in order:

1. After R7 and P11
