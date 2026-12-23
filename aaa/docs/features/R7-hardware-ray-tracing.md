# R7 Hardware ray tracing

**Rating: 34 / 100.** Goal: 100. Using the GPU's ray-tracing hardware for lighting effects.

**Rating basis:** Fork PR 76 (aaa/4.7, merged 2026-12-22, reviewed by a second agent) turns on `VK_KHR_ray_query`, builds a BLAS per triangle surface and a TLAS per scenario every frame, and traces it from a compute debug view (raster vs ray traced in [the pool image](../images/rt-scene-pool-raster-vs-rt.jpg)). Sub-feature 1 is partial (no compaction, no refit; pool BVH heaps 54.5 MB against the 300 MB budget) and 3 is partial (works in compute; no pytest yet). Fork PR 91 (merged 2026-12-22, reviewed by a second agent) adds the material surface cache, MultiMesh items, alpha cutouts and a first consumer, reflections (sub-feature 4 is partial: R6 only). The traced pool now shows its real materials ([raster vs ray traced](../images/rt-step2-pool-view5.jpg)). Fork PR 120 (merged 2026-12-22, reviewed by a second agent) adds the second consumer, soft sun shadows ([R5](R5-shadows.md)), and the first denoiser. Fork PR 134 (merged 2026-12-22, reviewed by a second agent) adds the third, `ProbeGIVolume` ([R4](R4-probe-gi-volumes.md)), and lights ray hits from the probes. Fork PR 201 (merged 2026-12-22, reviewed by a second agent) adds the fourth, a per-pixel final gather ([R3](R3-dynamic-global-illumination.md)). Fork PR 218 (merged 2026-12-22, reviewed by a second agent) traces skinned and blend-shaped meshes in their real pose, with a refit per update and a rebuild every 64 ([before and after](../images/rt-skinning.jpg)), so sub-feature 2 is partial. Fork PR 222 (merged 2026-12-22, reviewed by a second agent) follows material changes and shrinks the heaps after a peak ([before and after](../images/rt-upkeep.jpg)). Fork PR 227 (merged 2026-12-22, reviewed by a second agent) adds the fallback for the gather, so sub-feature 9 is partial. Verified on lavapipe only; no GPU timings, so 34.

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

- **Stock Godot 4.7.2:** The RenderingDevice drivers create acceleration structures; the renderer uses none of it, and the Vulkan driver never enabled ray queries.
- **Ours (PR 76):** `rendering/ray_tracing/enabled`; `RayTracingScene` (shared geometry heaps, BLAS per surface, TLAS per scenario per frame, instance records); `Viewport.DEBUG_DRAW_RAY_TRACING` with lit, albedo, normal and instance views. Rendering is byte-identical with it off.
- **Ours (PR 91):** `RayTracingSurfaceCache` draws each mesh and material set once from six sides, so custom shaders trace with their real albedo and emission (2048 atlas; cards unused for 60 frames give up their room when it is full). Alpha cutouts and MultiMesh items are traced; hits are lit by the sun, lightmaps, lightmap probes or the sky. Reflections where SSR misses ([test room](../images/rt-step2-mirror-room.jpg)). Pool: 252 geometries, 675,381 triangles, 57,794 instances in view 5, 121 card sets, atlas 38% used. A material that writes something view-dependent into `EMISSION` must skip it when `PROJECTION_MATRIX[3][3]` is not 0.
- **Ours (PR 120):** Ray traced sun shadows for opaque surfaces, denoised over time and space; pixels are byte-identical with ray tracing off.
- **Ours (PR 134):** Probe rays use the scene and its surface cache; glass and instances with GI mode Disabled let them through. A hit is lit by its lightmap, then lightmap probes, then the probe volumes around it, then the environment. With one grey on every custom material the software and hardware traces look nearly the same ([comparison](../images/rt-step5-clay-software-vs-hardware.jpg)).
- **Ours (PR 218):** Each deformed surface has its own vertices and BLAS, refit when its pose changes, within `rendering/ray_tracing/deformed_triangles_per_frame`. The traced silhouette differs from the raster one in 1 of 14,612 pixels.
- **Ours (PR 222):** Changed materials are captured again, a few per frame. Heaps shrink when no more than a quarter has been in use for 240 frames (109 to 27 MB in the test).
- **Gap to 100:** Particles, decals and GPU-written MultiMeshes in the TLAS, BLAS compaction and TLAS refit, a denoiser that holds up on moving objects, GPU timings on Thor.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [P11](P11-denoising.md)

Next steps, in order:

1. Scene BVH manager
2. RT shadows (sun in PR 120; local lights open)
3. RT reflections (first version in PR 91)
4. RT GI tier
