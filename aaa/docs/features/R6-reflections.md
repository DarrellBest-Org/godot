# R6 Reflections

**Rating: 51 / 100.** Goal: 100. Mirror and glossy reflections on floors, water, glass and metal.

**Rating basis:** Stock SSR and probes, plus our planar puddle mirror (merged) that now clips at its plane with the fork engine's oblique near plane (sub-feature 3 built: error vs the layer method 38.76 unclipped, 0.15 clipped, llvmpipe; no GPU numbers yet). No RT, probes leak sun indoors.

## What 100 looks like

Ray-traced reflections with screen-space and probe fallbacks (Cyberpunk 2077, Spider-Man 2, Lumen reflections); planar mirrors where needed; DLSS Ray Reconstruction or Ray Regeneration to denoise.

## Sub-features a 100 requires

1. Hardware RT reflections with hit lighting from the GI cache. Target: STOPS 0.5 or less vs Cycles on a mirror.
2. SSR with hierarchical tracing and probe fallback at MEDIUM. Target: PASS-MS 1 ms or less.
3. Planar reflections on any floor, with an oblique near plane (T8). Target: deck puddles correct with geometry below.
4. Box-projected probes with blending and no sun leak indoors. Target: 0 sun pixels in indoor reflections (COUNT on a test view).
5. Rough reflections stable under TAA and upscalers. Target: TSTAB 0.97 or higher.
6. Reflections of transparent objects and particles. Target: present in a test view (pytest).
7. Denoising for RT reflections (P11). Target: 1 ray per pixel looks clean (FLIP 0.1 or less vs 64 spp).
8. Water and wet-surface reflections (R13, R18).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Reflection PASS-MS 1 ms or less (SSR plus probes) and 2 ms or less (RT plus denoise) at 1440p on RTX 3080.
- FLIP 0.1 or less vs a Cycles mirror reference (to build).
- 0 sun pixels in the indoor reflection test (COUNT).
- TSTAB 0.97 or higher on rough floors (to build).

## Evidence that proves it

- Floor puddles before and after from the same camera
- Leak test frames
- Cost table

## Where we are

- **Stock Godot 4.7.2:** SSR, reflection probes (box projection), sky.
- **Ours:** `AaaPlanarReflection` for puddles (merged); on the fork engine it clips at the plane with Camera3D's oblique near plane, on stock Godot the receiver must sit on a layer the mirror skips.
- **Gap to 100:** RT reflections, probe blending without leaks, PASS-MS and TSTAB numbers on the RTX 3080 for the mirror.

## How it gets built

- **Engine or add-on:** Engine C++ (oblique near plane, RT); probe tooling as an add-on.
- **Depends on:** [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [T8](T8-engine-c-changes.md)

Next steps, in order:

1. Probe blending without leaks
2. RT reflections
3. Mirror PASS-MS and TSTAB on Thor
