# R19 Real-time path tracing (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. A full path-traced lighting mode for the highest preset.

## What 100 looks like

Cyberpunk 2077's Overdrive, Alan Wake 2 and [Doom: The Dark Ages, id Tech 8](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) ship path tracing; EA SEED's [SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/) ORCA radiance cache speeds it up without temporal history; NVIDIA's [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) carries ReSTIR PT.

## Sub-features a 100 requires

- ReSTIR PT sampling
- Radiance cache
- ML denoising (P11)
- All materials supported

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Pool path-traced at 30 fps at 1440p with an upscaler on RTX 3080
- Matches the Cycles reference within 0.3 stop

## Evidence that proves it

- Path traced vs raster vs Cycles sheet

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa reference` uses Cycles offline as ground truth.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md)

Next steps, in order:

1. After R7 and P11
