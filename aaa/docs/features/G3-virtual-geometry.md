# G3 Virtual geometry

**Rating: 49 / 100.** Goal: 100. Cluster-based LOD that renders film-quality meshes at any count.

**Rating basis:** 0 to 20 (2026-12-22, engine PR 72 on `aaa/4.7`): sub-feature 1 is in: `modules/virtual_geometry` builds a Nanite-style cluster DAG (128-triangle clusters, groups of about 8 simplified to half with locked borders, monotonic errors and spheres) and `VirtualMeshInstance3D` draws a crack-free cut at 1 px error each frame. A 1.26M-triangle scan builds in 2.7 s (target 1M in 10 s) and draws 558k / 427k triangles close up and mid-range where stock auto-LOD draws all 1.26M, within 0.004 SSIM of the full mesh. Held at 20 by the reviewer: the cut is picked on the CPU with no culling, each instance copies the vertices, no GPU numbers.

20 to 30 (2026-12-22, engine PR 82 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): sub-feature 2 is partly in. `VirtualMultiMeshInstance3D` picks the cut on the GPU for any number of copies of a mesh (one shared vertex buffer, one index pool, one indirect draw per copy, per-cluster frustum culling, a triangle budget that coarsens the cut instead of leaving holes). 36 copies of the 1.26M-triangle scan (45.4M source triangles) draw 3.03M triangles; the reviewer reproduced it on software Vulkan: SSIM against stock auto-LOD 0.951 at the 2.83 px the 4M budget settles at (0.980 at 1 px, which needs 7.43M triangles). Held at 30: no Hi-Z occlusion, no GPU timings (software rasterizer only; Thor's card is out until a reboot), Direct3D 12 and Compatibility draw the coarsest cut, the cost grows with copies times clusters, the whole node changes level together (neighbouring levels differ by about 0.985 SSIM, no hysteresis), and `Viewport` render info reports the whole pool (144M primitives for the 36-rock field).

30 to 38 (2026-12-22, engine PR 107 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): sub-feature 2 is in except timings. Two-phase GPU occlusion culling: the early pass tests clusters against the frustum and last frame's Hi-Z pyramid, the late pass retests rejects against the current depth prepass and draws them, so camera cuts and moving occluders cannot lose geometry. Level changes use 1/6-octave steps with hysteresis. Shadows, probes and other viewports draw the full cut. The reviewer compared culling on against off on software Vulkan: a wall hiding the rocks (987k drawn triangles visible, 59k hidden), rocks racing out from behind a wall, a camera spinning every frame, the author's jump script, a second viewport, and MSAA with render scale 0.6 all gave 0 differing pixels. Held at 38: no GPU timings (Thor's card is out until a reboot), Direct3D 12 and Compatibility draw the root cut, Mobile culls to the frustum only, 32,767 copies per node, no compute raster, no streaming.

38 to 42 (2026-12-22, engine PR 118 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): virtual geometry is usable from import. A checkbox in the 3D scene import settings (`Meshes > Virtual Geometry`, off by default, minimum 10,000 triangles) turns detailed static meshes into `VirtualMultiMeshInstance3D` nodes, one per surface for models with several materials, with vertices shared between surfaces locked so surfaces do not crack. Skinned, blend-shape, scripted and animated meshes stay ordinary. The reviewer imported quiver_tree_01 (150k triangles, 2 materials) both ways: stock 150,124 triangles, virtual 9,131 / 52,041 / 20,697 at near / mid / far, SSIM 0.996 / 0.986 / 0.989, no cracks. Held at 42: the author's jacaranda near view (3.86M triangles, 3 materials) reaches only SSIM 0.922 against stock (leaves under a pixel; the target is 0.99), the converted scene file grows from 119 MB to 157 MB and loads in 1.7 to 1.9 s instead of 1.2 s, no GPU timings, no compute raster for micro-triangles (step 3b), no streaming, no skinned clusters, Direct3D 12 and Compatibility draw the root cut, light bakes leave these nodes out.

42 to 46 (2026-12-22, engine PR 130 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): sub-feature 5 is partly in. `VirtualMultiMeshInstance3D.streaming_memory_mb` keeps only the clusters the camera needs in video memory. Clusters are packed into pages of up to 4,096 vertices, the GPU cut reports how much each page is wanted, and coarser clusters stand in for a missing page, so nothing cracks. The 1.26M-triangle scan takes 17.6 MB instead of 47.8 MB with identical far and mid views and SSIM 0.996 close up. The reviewer's own scenes at a 12 MB limit matched everything loaded in 19 of 20 views, culling on against off was identical with streaming on, and 40 random changes under heap checking were clean. Held at 46: the limit is per node with no shared budget; it is not a hard cap (13.6 MB in use at a 12 MB limit); pages come from system memory, which holds the mesh twice; the 3.86M-triangle jacaranda falls to SSIM 0.70 close up at 64 MB per material (the author's number, not reproduced); the 100 million triangle target is not measured; no GPU timings.

46 to 49 (2026-12-22, engine PR 148 on `aaa/4.7`, reviewed by a second agent who rebuilt and tested it in their own harness): pages come from disk. The importer writes the clusters to `.vpages` files; opening one reads the tables and the coarsest pages, worker threads read the rest as the camera asks, and video memory grows with what is loaded. The author measured the files of the 3.86M-triangle jacaranda opening in 33 to 59 ms instead of 801 to 843 ms, with process memory up by 400 MB instead of 825 MB (not re-measured by the reviewer). The reviewer found 0 differing pixels between whole and paged in five views of their own mesh once loaded, and damaged files, frees and quits during reads were clean. Held at 49: the first frames show only the coarsest pages (a nearly bare tree) and a game can't tell when the detail has arrived; the jacaranda's files are 34% larger; close up without a limit it takes more video memory than unpaged (261.8 MB against 203.5 MB at 1280x720); the limit is still per node; the 100 million triangle target is not measured; no GPU timings.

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
- **Ours:** cluster DAG builder, `VirtualMesh`, `VirtualMeshInstance3D` with a CPU cut by screen error, `RenderingServer.mesh_surface_set_index_draw_count` (engine PR 72 on `aaa/4.7`); `VirtualMultiMeshInstance3D`, a GPU cut per copy with frustum culling, a triangle budget, multi-draw indirect and a writable index buffer (engine PR 82); two-phase occlusion culling (PR 107); import option and several materials (PR 118); page streaming within a memory limit per node (PR 130); pages read from disk (PR 148). Evidence: project files `godot-aaa/virtual-geometry/`.
- **Gap to 100:** GPU timings, a streaming budget shared by all nodes, Direct3D 12 and Compatibility paths, software raster for micro-triangles, visibility buffer, skinned clusters, foliage, VSM and ray tracing integration, mesh-shader path, GPU numbers.

## How it gets built

- **Engine or add-on:** Engine C++; the largest engine job on the list.
- **Depends on:** [R1](R1-core-renderer.md), [G5](G5-texture-streaming.md), [G4](G4-occlusion-culling.md)

Next steps, in order:

1. One streaming budget for all nodes, and a way for a game to know that the detail has arrived
2. GPU pass times on Thor
3. Compute rasterizer for micro-triangles, once Thor can time it
