# R16 Many lights (added 2026-12-21)

**Rating: 45 / 100.** Goal: 100. Hundreds of shadowed dynamic lights at once.

**Rating basis:** Fork PR 272 (aaa/4.7, merged 2026-12-23, reviewed by a second agent) lights opaque surfaces with every omni, spot and area light in one screen pass, with 2 denoised shadow rays per pixel and no shadow maps. A [street with 500 shadowed lights](../images/many-lights-street.jpg) is at FLIP 0.018 from a 64 ray reference (shadow atlas: 0.081), a [hall with 247 tube lights](../images/many-lights-hall.jpg) at 0.017. TSTAB is 0.9998 and 0.9996. Verified on lavapipe only. No GPU timings and no shadows on transparent surfaces, so 45.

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
- **Ours:** `rendering/ray_tracing/many_lights/enabled` on `aaa/4.7`. Sub-features 2, 4, 5 and 6 work. 1 and 3 are partial: lights are picked by their exact unshadowed light and by which reached the tile lately, without ReSTIR reservoirs, and only the shadows are reused over time. Checks: [aaa/engine/many_lights](../../engine/many_lights/README.md).
- **Gap to 100:** GPU timings, a cost that does not grow with the lamps that overlap a pixel, transparent surfaces, memory (about 104 bytes per pixel), the faint pattern left where many shadows overlap.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. GPU-MS of the street at 1440p on the RTX 3080 (goal 16.6 ms).
2. If the unshadowed sum is what costs: sample it too, with reservoirs reused between pixels and frames (ReSTIR DI).
3. Shadows on transparent surfaces and in volumetric fog without shadow maps.
4. Better sample patterns against the leftover pattern, and less memory.
