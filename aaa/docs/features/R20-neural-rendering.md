# R20 Neural rendering (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Machine-learned parts of the renderer: textures, materials, radiance caches and final-image passes.

## What 100 looks like

NVIDIA's [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities): Neural Texture Compression 0.10 beta, Neural Shading 1.4, and DLSS 5, a final neural pass guided by the engine's buffers, shipping in NBA 2K27 on RTX 50 GPUs. [AMD FSR Redstone](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) Radiance Caching is in preview.

## Sub-features a 100 requires

- Neural texture compression
- Neural materials
- ML radiance cache
- Neural final pass (DLSS 5 class) with engine masks

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Texture memory cut at least 4x with no visible loss on the material sheet
- A fallback for GPUs without tensor cores

## Evidence that proves it

- Memory table and material sheet with and without

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything; needs RTX 40/50 or RX 9000 hardware we do not have in the loop.

## How it gets built

- **Engine or add-on:** Engine C++ plus vendor SDKs.
- **Depends on:** [R1](R1-core-renderer.md), [G5](G5-texture-streaming.md), [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Track vendor SDK licences and Linux support before starting
