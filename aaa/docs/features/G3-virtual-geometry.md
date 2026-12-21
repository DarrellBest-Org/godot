# G3 Virtual geometry

**Rating: 0 / 100.** Goal: 100. Cluster-based LOD that renders film-quality meshes at any count.

**Rating basis:** Nothing in stock Godot or ours.

## What 100 looks like

Nanite in Unreal, with Nanite Foliage (voxels, assemblies, skinning) experimental in [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available); [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) RTX Mega Geometry 2.0 streams continuous LOD clusters for ray tracing (shown with Zorah, coming to Gears of War: E-Day).

## Sub-features a 100 requires

1. Cluster build at import: 128-triangle clusters in a DAG of simplified groups (Nanite). Target: import 1 million triangles in 10 s or less.
2. GPU cluster culling (frustum, Hi-Z occlusion). Target: culling PASS-MS 0.5 ms or less.
3. Software rasterizer for small triangles, hardware for large. Target: 30% faster than hardware-only on micro-triangles.
4. Visibility buffer and material binning (R1).
5. Cluster streaming by screen error. Target: VRAM 300 MB or less resident for 100 million source triangles.
6. Skinned and animated clusters. Target: 20 skinned high-poly characters at PASS-MS 2 ms or less.
7. Foliage via voxel and assembly representation (Nanite Foliage).
8. Virtual shadow map integration (R5).
9. Ray tracing of clusters (Mega Geometry).
10. Fallback meshes for GPUs without mesh shaders.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 100 million source triangles at GPU-MS 16.6 ms or less at 1440p on RTX 3080.
- VRAM 300 MB or less for cluster data (`--perf`).
- SSIM 0.99 vs the full-detail mesh at 1 px error.

## Evidence that proves it

- Triangle density view
- Cost table

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++; the largest engine job on the list.
- **Depends on:** [R1](R1-core-renderer.md), [G5](G5-texture-streaming.md), [G4](G4-occlusion-culling.md)

Next steps, in order:

1. After GPU-driven rendering (R1)
