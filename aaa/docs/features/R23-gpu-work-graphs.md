# R23 GPU work graphs (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Letting the GPU launch its own work: culling, procedural geometry, material binning.

**Rating basis:** Not in stock Godot or ours.

## What 100 looks like

D3D12 work graphs (shipped in the Agility SDK, mesh nodes in preview) let shaders enqueue other shaders without CPU round trips; AMD and NVIDIA have shown procedural geometry and culling with them.

## Sub-features a 100 requires

1. Work-graph backend in RenderingDevice (D3D12; Vulkan when an extension exists)
2. GPU culling as a work graph
3. Procedural geometry nodes (rubble, foliage)
4. Material binning for the visibility buffer
5. Fallback to indirect compute

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Culling via work graphs saves 20% PASS-MS vs the compute version on a D3D12 GPU.
- Fallback path matches within SSIM 0.99.

## Evidence that proves it

- Cost table, both paths

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything; Vulkan has no equivalent yet, so it is D3D12-only for now.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md)

Next steps, in order:

1. After GPU-driven culling in R1
