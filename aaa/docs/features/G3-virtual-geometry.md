# G3 Virtual geometry

**Rating: 0 / 100.** Goal: 100. Cluster-based LOD that renders film-quality meshes at any count.

## What 100 looks like

Nanite in Unreal, now with Nanite Foliage (voxels, assemblies, skinning) in [UE 5.7](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available); NVIDIA's [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) RTX Mega Geometry 2.0 streams continuous LOD clusters for ray tracing.

## Sub-features a 100 requires

- Cluster hierarchy build at import
- GPU culling and software rasterizer for small triangles
- Streaming of clusters
- Foliage and skinned support
- Ray tracing of cluster geometry

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 100 million source triangles in the pool at 60 fps at 1440p on RTX 3080
- Streaming under 200 MB resident

## Evidence that proves it

- Triangle density view
- Cost table

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** Engine C++, the largest engine job on the list.
- **Depends on:** [R1](R1-core-renderer.md), [G5](G5-texture-streaming.md), [G4](G4-occlusion-culling.md)

Next steps, in order:

1. After GPU-driven rendering (R1)
