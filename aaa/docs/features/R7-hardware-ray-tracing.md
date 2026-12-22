# R7 Hardware ray tracing

**Rating: 3 / 100.** Goal: 100. Using the GPU's ray-tracing hardware for lighting effects.

**Rating basis:** Stock drivers can create acceleration structures, but nothing uses them. We have built nothing.

## What 100 looks like

[Doom: The Dark Ages (id Tech 8)](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) requires ray tracing and added path tracing, with Opacity Micro-Maps and Shader Execution Reordering; BVH refits up to 10x faster than rebuilds. Infinity Ward's variable rate ray tracing ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)) fixes a ray budget per frame. [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) Mega Geometry 2.0 streams cluster LOD into the BVH.

## Sub-features a 100 requires

1. Scene BVH manager: TLAS per frame, BLAS per mesh, compaction. Target: BVH VRAM 300 MB or less for the pool.
2. Refit vs rebuild policy for skinned and destructible meshes (id Tech 8 advice). Target: BVH update 1 ms or less per frame.
3. Inline ray queries from compute and fragment shaders. Target: available in the shading language (pytest).
4. RT reflections (R6), shadows (R5), AO and GI (R3) as consumers.
5. Opacity micro-maps for alpha-tested foliage. Target: 30% faster foliage traces (PASS-MS).
6. Shader execution reordering where supported. Target: 15% faster hit shading on RTX 40 or later.
7. Variable rate ray tracing: per-pixel ray budget with a fixed total (P12). Target: total rays constant within 5% per frame.
8. Cluster BVH for virtual geometry (Mega Geometry). Target: G3 meshes traceable.
9. Raster fallback for every RT effect. Target: STOPS within 1.0 of the RT result.
10. Vulkan and D3D12 parity. Target: same picture within SSIM 0.98.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- BVH update 1 ms or less per frame for the pool on RTX 3080 (PASS-MS).
- RT effects at 60 fps at 1440p with an upscaler on RTX 3080 (GPU-MS median 16.6 ms or less).
- Raster fallback within 1.0 STOPS of the RT result (`aaa reference`).
- SSIM 0.98 or higher between Vulkan and D3D12 frames (`aaa compare`).

## Evidence that proves it

- RT on/off frames from the same camera
- BVH timing table
- Motion video

## Where we are

- **Stock Godot 4.7.2:** The RenderingDevice drivers create acceleration structures; the renderer uses none of it.
- **Ours:** Nothing.
- **Gap to 100:** The whole feature.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [P11](P11-denoising.md)

Next steps, in order:

1. Scene BVH manager
2. RT shadows (simplest consumer)
3. RT reflections
4. RT GI tier
