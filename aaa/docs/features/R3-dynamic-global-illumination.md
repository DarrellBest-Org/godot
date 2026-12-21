# R3 Dynamic global illumination

**Rating: 28 / 100.** Goal: 100. Bounce light that updates live when the sun moves, lights switch or walls are destroyed.

## What 100 looks like

Lumen in Unreal Engine 5: screen probes over a surface cache with hardware ray tracing; [UE 5.6](https://www.unrealengine.com/en-US/news/unreal-engine-5-6-is-now-available) made hardware-RT Lumen run at 60 fps on current consoles, and [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) adds Lumen Lite (irradiance fields with probe occlusion, twice as fast as Lumen High, 60 fps on Switch 2). [Doom: The Dark Ages, id Tech 8](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) ships ray-traced GI as a requirement and path-traced GI on PC. [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) Radiance Caching is an ML GI cache.

## Sub-features a 100 requires

- A scalable family: probe GI (LOW), screen-space plus probe (MEDIUM), hardware RT (HIGH)
- Surface cache or radiance cache that survives camera motion
- Emissive surfaces as light sources
- Correct indoors: no sky leak through walls, fast response when a wall breaks
- Temporal stability under motion and TAA or an upscaler
- An ML radiance cache option where the GPU supports it

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Destroy a wall in the pool: GI settles in under 0.5 s with no flicker
- Within 1 stop of the baked reference (R2) on every pool view without a bake
- Under 2.5 ms GPU at 1440p HIGH on RTX 3080; under 4 ms at 800p LOW on Steam Deck
- No light leak greater than 0.5 stop through a 30 cm wall

## Evidence that proves it

- Video: sun sweep and wall destruction with GI on and off
- `aaa reference` sheet with the bake off
- GPU cost table on RTX 3080 and Thor

## Where we are

- **Stock Godot 4.7.2:** SDFGI (large scenes; leaks and blotches indoors) and VoxelGI (small volumes, baked voxelization). Neither uses ray tracing.
- **Ours:** Nothing.
- **Gap to 100:** The whole feature. CONA's destructible buildings make baked light go stale, so this matters more for us than for most games.

## How it gets built

- **Engine or add-on:** Engine C++ on `aaa/4.7`: renderer internals.
- **Depends on:** [R4](R4-probe-gi-volumes.md), [R7](R7-hardware-ray-tracing.md), [P11](P11-denoising.md), [R1](R1-core-renderer.md)

Next steps, in order:

1. Measure SDFGI and VoxelGI against `aaa reference` in the pool
2. Probe volume with runtime relight (R4) as the LOW tier
3. Screen-space probes plus radiance cache (MEDIUM)
4. Hardware RT tier with a denoiser (R7, P11)
