# R1 Core renderer

**Rating: 60 / 100.** Goal: 100. The frame itself: how geometry is submitted, lit and shaded, and how the GPU is kept busy.

## What 100 looks like

Frame-graph renderers that let the GPU build its own work: Nanite's visibility buffer in Unreal Engine 5, id Tech 8's GPU-driven pipeline in [Doom: The Dark Ages, id Tech 8](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages), Activision's IW engine. Async compute overlaps shadows, GI and post with the main passes. Scenes hold millions of instances and thousands of shadowed lights at 60 fps on a current console.

## Sub-features a 100 requires

- Render graph with automatic barriers and transient memory aliasing
- GPU-driven culling and draw submission (indirect draws, mesh shaders where supported)
- Visibility buffer or deferred path for dense geometry, alongside Forward+
- Async compute scheduling across shadows, GI, volumetrics and post
- Bindless resources and a material system that scales to thousands of materials
- Quality presets (LOW, MEDIUM, HIGH, ULTRA) with a per-pass GPU cost table

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Pool slice at 1440p HIGH: under 14 ms GPU on RTX 3080, under 30 ms at 800p LOW on Steam Deck
- 1 million instances and 10,000 draws in a stress scene: CPU render thread under 4 ms
- Per-pass GPU timings exported by every perf run
- No validation-layer errors on Vulkan and D3D12 in a full route

## Evidence that proves it

- Stress-scene video with the GPU timing overlay on
- Per-pass cost table from `aaa playtest --perf` on RTX 3080 and Thor, before and after each change
- RenderDoc capture showing async compute overlap

## Where we are

- **Stock Godot 4.7.2:** Forward+ (clustered), Mobile and Compatibility renderers on Vulkan, D3D12 and Metal. RenderingDevice exposes compute. [Godot 4.7](https://godotengine.org/releases/4.7/) added per-pass environment uniform buffers. No render graph, no GPU-driven submission, no visibility buffer.
- **Ours:** Nothing beyond stock. Real-GPU numbers exist for the pool only (RTX 3080, PRs 7, 10, 25).
- **Gap to 100:** Everything that makes renderers scale: GPU-driven submission, a frame graph, async compute.

## How it gets built

- **Engine or add-on:** Engine C++ on `aaa/4.7`: renderer internals.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md), [T8](T8-engine-c-changes.md)

Next steps, in order:

1. Per-pass GPU timings in the perf run (T5)
2. GPU-driven instance culling for MultiMesh
3. Indirect draw path for static meshes
4. Async compute for volumetrics and SSAO
