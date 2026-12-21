# R16 Many lights (added 2026-12-21)

**Rating: 25 / 100.** Goal: 100. Hundreds of shadowed dynamic lights at once.

**Rating basis:** Stock clustered lighting handles many unshadowed lights; shadowed lights are limited by the atlas. Nothing built.

## What 100 looks like

Unreal's MegaLights, production-ready in [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available): a vast number of dynamic and shadowed area lights with reduced noise, targeting 60 fps on current consoles. ReSTIR DI is the research base.

## Sub-features a 100 requires

1. Stochastic light sampling with reservoirs (ReSTIR DI)
2. Per-pixel shadow rays or virtual shadow maps
3. Temporal and spatial reuse
4. Denoising (P11)
5. Area and textured lights
6. Fallback to clustered lighting

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 500 shadowed lights at GPU-MS 16.6 ms or less at 1440p with an upscaler on RTX 3080.
- FLIP 0.1 or less vs a 64-sample reference (to build).
- TSTAB 0.97 or higher (to build).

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
