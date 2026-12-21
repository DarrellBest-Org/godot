# R16 Many lights (added 2026-12-21)

**Rating: 35 / 100.** Goal: 100. Hundreds of shadowed dynamic lights at once.

## What 100 looks like

Unreal's MegaLights went production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available): stochastic direct lighting with ray-traced shadows for a magnitude more shadow-casting lights, at 60 fps on current consoles.

## Sub-features a 100 requires

- Stochastic light sampling (ReSTIR DI class)
- Ray-traced or virtual-shadow-map shadows per light
- Denoising
- Area and textured lights

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 500 shadowed lights at 60 fps at 1440p on RTX 3080 with an upscaler
- No visible noise after denoising

## Evidence that proves it

- Night street with 500 lights, video

## Where we are

- **Stock Godot 4.7.2:** Clustered lights with a shadow atlas; area lights in 4.7.
- **Ours:** Nothing.
- **Gap to 100:** Stochastic lighting and denoising.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. ReSTIR DI prototype
2. Denoiser (P11)
