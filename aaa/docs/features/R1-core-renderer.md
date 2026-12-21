# R1 Core renderer

**Rating: 60 / 100.** Goal: 100. The frame itself: how geometry is submitted, culled, lit and shaded, and how the GPU is kept busy.

**Rating basis:** Stock credit: Forward+ with clustered lighting is a sound modern base on Vulkan, D3D12 and Metal; we have added nothing. It loses points for having no GPU-driven submission, no frame graph, no mesh shaders and no async compute plan.

## What 100 looks like

GPU-driven frame-graph renderers. Unreal Engine 5 builds its own draw work on the GPU (Nanite visibility buffer) and schedules passes through its render graph (RDG). [Doom: The Dark Ages (id Tech 8)](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) is GPU-driven with ray tracing required. Infinity Ward's Call of Duty engine budgets rays per pixel ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)). D3D12 work graphs let the GPU launch its own work without a CPU round trip.

## Sub-features a 100 requires

1. Render graph: passes declare reads and writes, the graph orders them, inserts barriers and aliases transient memory (Unreal RDG, Frostbite FrameGraph). Target: barriers and transient allocations generated for 100% of passes; transient VRAM cut 25% vs today (VRAM).
2. GPU-driven culling: frustum and Hi-Z occlusion in compute, writing indirect draw arguments (Unreal, Assassin's Creed Unity's pipeline). Target: CPU render thread under 2 ms with 1 million instances (CPU-MS).
3. Indirect and multi-draw-indirect submission for static meshes and MultiMesh. Target: draw calls per frame from the CPU under 500 in the city (COUNT).
4. Mesh shaders (amplification plus mesh stages) for cluster culling where the GPU supports them, with a compute fallback (Alan Wake 2 ships mesh shaders). Target: 20% less geometry time on the dense pool scene (PASS-MS).
5. Visibility buffer path for very dense geometry, alongside Forward+ (Nanite's VisBuffer). Target: shading cost flat as triangle count grows 10x (PASS-MS).
6. Async compute: SSAO, volumetrics, GI and post overlap the main graphics queue (every current-gen AAA renderer). Target: 1.5 ms of GPU saved at 1440p HIGH (GPU-MS).
7. Bindless resources: one descriptor heap for all textures and buffers (id Tech, Frostbite). Target: material count no longer limits batching; 2,000 materials in a stress scene with no CPU growth (CPU-MS).
8. Work graphs (D3D12) for GPU-generated work such as culling and procedural geometry: see R23.
9. Per-pass GPU timestamps exported by every perf run. Target: every pass listed with median and p95 (PASS-MS, to build).
10. Quality presets LOW, MEDIUM, HIGH, ULTRA with a cost table per pass. Target: each preset fits its budget in the README on its reference machine (PASS-MS).
11. Shader and pipeline warm-up integrated with P10. Target: no first-use hitch (HITCH).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Pool at 1440p HIGH: GPU-MS median 14 ms or less, p95 16 ms or less on RTX 3080; at 800p LOW, 30 ms or less on Steam Deck (`aaa playtest --route --perf`).
- Stress scene with 1 million instances and 10,000 objects: CPU-MS render thread 4 ms or less (`--perf`).
- PASS-MS reported for every pass in every perf run (to build).
- Zero Vulkan validation errors over a full route with `--gpu-validation` (COUNT, log grep in a pytest).
- Baseline SSIM 0.98 or higher against the pre-change frames for every view: the renderer change alters cost, not the picture (`aaa baseline check`).

## Evidence that proves it

- Per-pass cost table before and after, on RTX 3080 and Thor
- Stress-scene video with the timing overlay
- RenderDoc capture showing async compute overlap

## Where we are

- **Stock Godot 4.7.2:** Forward+ (clustered), Mobile and Compatibility renderers on Vulkan, D3D12 and Metal; RenderingDevice exposes compute. [Godot 4.7](https://godotengine.org/releases/4.7/) added per-pass environment uniform buffers. No render graph, no GPU-driven submission, no mesh shaders.
- **Ours:** Nothing beyond stock. Real-GPU numbers exist for the pool only (RTX 3080, PRs 7, 10, 25).
- **Gap to 100:** Everything that makes renderers scale: GPU-driven submission, mesh shaders, a frame graph, async compute, per-pass timings.

## How it gets built

- **Engine or add-on:** Engine C++ on `aaa/4.7`: renderer internals.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md), [T8](T8-engine-c-changes.md), [R23](R23-gpu-work-graphs.md)

Next steps, in order:

1. Per-pass GPU timestamps in `--perf` (T5)
2. GPU-driven MultiMesh culling in compute
3. Indirect draws for static meshes
4. Async compute for SSAO and volumetrics
5. Mesh shader cluster path
