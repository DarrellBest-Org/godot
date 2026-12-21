# R7 Hardware ray tracing

**Rating: 5 / 100.** Goal: 100. Using the GPU's ray-tracing hardware for lighting effects.

## What 100 looks like

[Doom: The Dark Ages, id Tech 8](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) requires ray tracing and added path tracing, with Opacity Micro-Maps and Shader Execution Reordering. Activision's [SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/) talk on variable rate ray tracing in Call of Duty sets per-pixel ray budgets.

## Sub-features a 100 requires

- BVH build and refit for static, skinned and destructible geometry
- RT reflections, shadows, AO and GI with raster fallbacks
- Opacity micro-maps for foliage
- Shader execution reordering where supported
- Variable rate ray tracing with a fixed ray budget
- Inline ray queries from compute and material shaders

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- BVH refit under 1 ms per frame for a pool-sized scene on RTX 3080
- RT effects at 60 fps at 1440p with an upscaler on RTX 3080
- Every RT effect has a raster fallback that matches within 1 stop
- Works on Vulkan and D3D12

## Evidence that proves it

- RT on/off frames from the same camera
- BVH timing table
- Video under motion

## Where we are

- **Stock Godot 4.7.2:** The RenderingDevice drivers create acceleration structures; the renderer uses none of it.
- **Ours:** Nothing.
- **Gap to 100:** The whole feature.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [P11](P11-denoising.md)

Next steps, in order:

1. Scene BVH manager
2. RT reflections
3. RT shadows
4. RT GI tier for R3
